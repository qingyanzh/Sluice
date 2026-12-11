import AppKit
import Foundation
import SluiceClaudeShared

@MainActor
enum ClaudeDesktopSession {
    struct Failure: Error { let message: String }

    private static var applications: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.anthropic.claudefordesktop")
            .filter { !$0.isTerminated }
    }
    static var runningPID: pid_t? { applications.first?.processIdentifier }

    static func focusRunningApplication() -> Bool {
        applications.first?.activate() == true
    }

    static func activeProfile(_ ids: [UUID]) async -> (id: UUID?, pid: pid_t)? {
        guard let app = applications.first, applications.count == 1,
              let layout = try? layout() else { return nil }
        let pid = app.processIdentifier
        let candidates = ids.map { (Optional($0), layout.directory($0)) } + [(nil, layout.directory(nil))]
        let match = await Task.detached(priority: .utility) {
            let locks = candidates.map { id, directory in
                (id, ClaudeDesktopPaths.storageDirectories(for: directory).map { storageLock($0.resolvingSymlinksInPath()) })
            }
            let open = openLocks(pid: pid, paths: locks.flatMap { $0.1 })
            return locks.first { _, paths in paths.contains { open.contains($0.path) } }
        }.value
        guard let match, !app.isTerminated else { return nil }
        return (match.0, pid)
    }

    static func open(profile id: UUID?, replacingCurrent: Bool) async throws {
        try Task.checkCancellation()
        guard let url = AccountTool.claude.applicationURL else {
            throw Failure(message: "请先安装 Claude 桌面端")
        }
        if replacingCurrent { try await quitAndWait() }
        try Task.checkCancellation()
        let layout = try layout()
        if !applications.isEmpty {
            // Already open on this account: bring it forward. Another account needs Claude closed.
            guard layout.current == id else { throw Failure(message: "Claude 仍在运行，请退出后重试") }
            _ = focusRunningApplication()
            return
        }
        // This account's folders move into Claude's own place, so Claude opened any way later
        // (Dock, Spotlight, at login) comes up on it too.
        var arguments: [String] = []
        var opening = layout.claude
        do {
            try await activate(id, in: layout)
        } catch let failure as ClaudeDataLayout.Failure {
            // Nothing moved: open this once by argument instead.
            AppEvents.shared.post(NoticeCatalog.claudeFolderKept(L(Self.explain(failure))))
            let directory = layout.directory(id)
            if directory != layout.claude {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                arguments = ["--user-data-dir=\(directory.resolvingSymlinksInPath().path)"]
                opening = directory
            }
        }
        // Every account's Code sessions then move into the folder Claude opens, so a session
        // left when one account ran out continues on this one.
        await gatherCodeSessions(into: opening, in: layout)
        try Task.checkCancellation()
        let configuration = NSWorkspace.OpenConfiguration()
        if !arguments.isEmpty {
            configuration.arguments = arguments
            configuration.createsNewApplicationInstance = true
            configuration.activates = false
        }
        let app: NSRunningApplication
        do {
            app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        } catch {
            throw Failure(message: "启动失败，请从「应用程序」打开 Claude")
        }
        // The storage lock shows which folder Claude really opened.
        guard try await usesProfile(app, directory: layout.directory(id).resolvingSymlinksInPath()) else {
            if !app.isTerminated { _ = app.terminate() }
            throw Failure(message: "无法确认 Claude 已打开目标账号，请重试")
        }
        try Task.checkCancellation()
        _ = app.activate()
    }

    /// Moves the one list of Code sessions into the folder Claude opens next (see
    /// `ClaudeCodeSessions`); nothing when turned off. Only
    /// while Claude is closed; a failure leaves the switch going and is retried next time. Checks
    /// the folders as moving them does (nothing runs from them), waiting up to 10 s for what
    /// Claude started to exit.
    private static func gatherCodeSessions(into folder: URL, in layout: ClaudeDataLayout) async {
        guard !Task.isCancelled, applications.isEmpty, ClaudeCodeSessions.enabled else { return }
        let folders = layout.accountFolders
        let sessions = ClaudeCodeSessions(support: layout.support)
        // Claude's helpers and the Claude Code it started may take a moment to exit after it quits.
        var outcome: Result<ClaudeCodeSessions.Result, Error> = .success(.init())
        for attempt in 0..<20 {
            guard !Task.isCancelled else { return }
            let task = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                return Result { try sessions.gather(into: folder, from: folders) }
            }
            do { outcome = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() }) }
            catch { return }
            guard !Task.isCancelled else { return }
            guard case .failure(ClaudeDataLayout.Failure.inUse) = outcome, attempt < 19, applications.isEmpty else { break }
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        }
        switch outcome {
        case .success(let result):
            if result.setAside > 0 { AppEvents.shared.post(NoticeCatalog.claudeSessionsSetAside(result.setAside)) }
        case .failure(let error):
            AppEvents.shared.post(NoticeCatalog.claudeSessionsShareFailed(raw: error.localizedDescription))
        }
    }

    /// Moves `id`'s folders into Claude's place, waiting a little for Claude's helpers and the
    /// Claude Code it started to exit after Claude quits.
    private static func activate(_ id: UUID?, in layout: ClaudeDataLayout) async throws {
        for attempt in 0..<20 {
            try Task.checkCancellation()
            // The checks before moving run `ps` and `lsof`: off the main thread, or the whole
            // app stops while they run (up to 20 times).
            let task = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                return Result { try layout.activate(id) }
            }
            let outcome = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            try Task.checkCancellation()
            do { return try outcome.get() }
            catch ClaudeDataLayout.Failure.inUse where attempt < 19 { try await Task.sleep(for: .milliseconds(500)) }
        }
    }

    static func explain(_ failure: ClaudeDataLayout.Failure) -> String {
        switch failure {
        case .inUse: "Claude 或其启动的 Claude Code 仍在运行；本次通过启动参数打开所选账号，从程序坞打开仍为原账号"
        case .conflict: "目标位置已有同名文件夹，为避免覆盖未移动；本次通过启动参数打开所选账号"
        case .otherVolume: "账号文件夹不在同一磁盘，为避免长时间复制未移动；本次通过启动参数打开所选账号"
        }
    }

    private static func applicationSupport() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
    }

    private static func layout() throws -> ClaudeDataLayout { ClaudeDataLayout(support: try applicationSupport()) }

    /// An account's folder as it is now (see `ClaudeDataLayout.directory`).
    static func dataDirectory(profile id: UUID?) throws -> URL {
        try layout().directory(id)
    }

    /// With Claude closed, moves `id`'s folders (nil: the original login) into Claude's place, so
    /// the next ordinary launch opens it. False when Claude or its helpers are running or the
    /// folders could not be moved (nothing moved then).
    @discardableResult
    static func makeDefault(_ id: UUID?) async -> Bool {
        guard !Task.isCancelled, applications.isEmpty, let layout = try? layout() else { return false }
        let moved: Bool
        do { try await activate(id, in: layout); moved = true } catch { moved = false }
        guard !Task.isCancelled else { return false }
        await gatherCodeSessions(into: layout.claude, in: layout)
        return moved
    }

    /// Whether an ordinary launch opens `id` (its folders are in Claude's place).
    static func defaultOpens(_ id: UUID?) -> Bool {
        (try? layout())?.current == id
    }

    private nonisolated static func storageLock(_ directory: URL) -> URL {
        directory.appendingPathComponent("Local Storage/leveldb/LOCK")
    }

    private static func quitAndWait() async throws {
        try Task.checkCancellation()
        for app in applications where !app.terminate() && !app.isTerminated {
            throw Failure(message: "Claude 未退出，请保存工作后重试")
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while !applications.isEmpty {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw Failure(message: "仍在等待 Claude 退出，请检查确认窗口")
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    private static func usesProfile(_ app: NSRunningApplication, directory: URL) async throws -> Bool {
        // A live storage lock identifies the profile on both fresh and previously used directories.
        // Checking for files on disk alone would accept an old profile even if the flag was ignored.
        let locks = ClaudeDesktopPaths.storageDirectories(for: directory).map(storageLock)
        let pid = app.processIdentifier
        for _ in 0..<10 {
            try Task.checkCancellation()
            guard !app.isTerminated else { return false }
            if await Task.detached(priority: .utility, operation: {
                locks.contains { holdsLock(pid: pid, at: $0) }
            }).value {
                try Task.checkCancellation()
                return !app.isTerminated
            }
            try await Task.sleep(for: .seconds(1))
        }
        return false
    }

    private nonisolated static func holdsLock(pid: pid_t, at lock: URL) -> Bool {
        openLocks(pid: pid, paths: [lock]).contains(lock.path)
    }

    private nonisolated static func openLocks(pid: pid_t, paths: [URL]) -> Set<String> {
        let existing = paths.map(\.path).filter { FileManager.default.fileExists(atPath: $0) }
        guard !existing.isEmpty else { return [] }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-a", "-p", String(pid), "-Fn", "--"] + existing
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return [] }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Set(String(decoding: data, as: UTF8.self).split(separator: "\n")
            .filter { $0.first == "n" }.map { String($0.dropFirst()) })
    }
}
