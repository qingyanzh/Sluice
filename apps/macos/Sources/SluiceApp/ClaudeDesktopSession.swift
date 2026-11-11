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
              let support = try? applicationSupport() else { return nil }
        let pid = app.processIdentifier
        let candidates = ids.map { (Optional($0), managedDirectory($0, support: support)) }
            + [(nil, support.appendingPathComponent("Claude", isDirectory: true))]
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
        guard let url = AccountTool.claude.applicationURL else {
            throw Failure(message: "请先安装 Claude 桌面端")
        }
        let profile = try id.map { try profileDirectory($0) }
        if replacingCurrent { try await quitAndWait() }

        let configuration = NSWorkspace.OpenConfiguration()
        if let profile {
            guard applications.isEmpty else { throw Failure(message: "Claude 仍在运行，请退出后重试") }
            configuration.arguments = ["--user-data-dir=\(profile.path)"]
            configuration.createsNewApplicationInstance = true
            configuration.activates = false
        }
        let app: NSRunningApplication
        do {
            app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        } catch {
            throw Failure(message: "启动失败，请从「应用程序」打开 Claude")
        }
        if let profile {
            guard try await usesProfile(app, directory: profile) else {
                if !app.isTerminated { _ = app.terminate() }
                throw Failure(message: "无法确认 Claude 已打开目标账户，请重试")
            }
            _ = app.activate()
        }
    }

    private static func profileDirectory(_ id: UUID) throws -> URL {
        let fm = FileManager.default
        let directory = managedDirectory(id, support: try applicationSupport())
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return directory.resolvingSymlinksInPath()
    }

    private static func applicationSupport() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
    }

    private static func managedDirectory(_ id: UUID, support: URL) -> URL {
        support.appendingPathComponent("Sluice/ClaudeDesktop", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func dataDirectory(profile id: UUID?) throws -> URL {
        let support = try applicationSupport()
        return id.map { managedDirectory($0, support: support) }
            ?? support.appendingPathComponent("Claude", isDirectory: true)
    }

    private nonisolated static func storageLock(_ directory: URL) -> URL {
        directory.appendingPathComponent("Local Storage/leveldb/LOCK")
    }

    private static func quitAndWait() async throws {
        for app in applications where !app.terminate() && !app.isTerminated {
            throw Failure(message: "Claude 未退出，请保存工作后重试")
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while !applications.isEmpty {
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
            guard !app.isTerminated else { return false }
            if await Task.detached(priority: .utility, operation: {
                locks.contains { holdsLock(pid: pid, at: $0) }
            }).value {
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
