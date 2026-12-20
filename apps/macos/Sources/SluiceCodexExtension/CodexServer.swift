import AppKit
import Foundation
import SluiceCodexShared

/// Foundation Process creates a fresh group for every child. These account servers
/// must instead stay in the worker's owned group so host cancellation reaches them.
final class CodexServerProcess {
    private let lock = NSLock()
    private(set) var processIdentifier: pid_t = 0
    private var reaped = false

    func run(binary: URL, arguments: [String], environment: [String: String], home: URL,
             input: FileHandle, output: FileHandle) throws {
        var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw CodexFailure("无法启动账号接口") }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw CodexFailure("无法启动账号接口") }
        defer { posix_spawnattr_destroy(&attributes) }
        for (source, destination) in [(input.fileDescriptor, STDIN_FILENO), (output.fileDescriptor, STDOUT_FILENO)] {
            guard posix_spawn_file_actions_adddup2(&actions, source, destination) == 0 else { throw CodexFailure("无法连接账号接口") }
        }
        guard posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 else { throw CodexFailure("无法连接账号接口") }
        guard posix_spawn_file_actions_addchdir(&actions, home.path) == 0,
              posix_spawnattr_setpgroup(&attributes, getpgrp()) == 0,
              posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else {
            throw CodexFailure("无法启动账号接口")
        }
        let argv = ([binary.path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for value in argv + envp { free(value) } }
        let result = argv.withUnsafeBufferPointer { args in
            envp.withUnsafeBufferPointer { env in
                posix_spawn(&processIdentifier, binary.path, &actions, &attributes,
                            UnsafeMutablePointer(mutating: args.baseAddress!), UnsafeMutablePointer(mutating: env.baseAddress!))
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        guard processIdentifier > 0, !reaped else { return false }
        var status: Int32 = 0
        let result = waitpid(processIdentifier, &status, WNOHANG)
        if result == processIdentifier || (result < 0 && errno == ECHILD) { reaped = true }
        return !reaped
    }
    func terminate() { if isRunning { kill(processIdentifier, SIGTERM) } }
    func waitUntilExit() {
        lock.lock(); defer { lock.unlock() }
        guard processIdentifier > 0, !reaped else { return }
        var status: Int32 = 0
        while waitpid(processIdentifier, &status, 0) < 0 && errno == EINTR { }
        reaped = true
    }
}

/// Processes Codex starts for a private run outlive its app-server: the plugin sync runs
/// `git fetch` inside the run's folder, reparents to launchd when the server exits, ignores
/// SIGTERM, and spins at full CPU for days once the folder is deleted. Before a run's folder
/// goes, every process of this user whose command line names it is killed.
enum CodexStragglers {
    /// Kills this user's processes (never this one) whose command line contains `path`.
    /// `path` ends with a separator or a name prefix, so a sibling folder never matches.
    @discardableResult
    static func kill(under path: String) -> [pid_t] {
        let killed = matching(path, in: listing())
        for pid in killed { Darwin.kill(pid, SIGKILL) }
        return killed
    }

    /// `ps -axww -o pid=,uid=,command=` lines → the pids to kill.
    static func matching(_ path: String, in listing: String, uid: uid_t = getuid(), own: pid_t = getpid()) -> [pid_t] {
        guard !path.isEmpty else { return [] }
        return listing.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3, let pid = pid_t(fields[0]), let owner = uid_t(fields[1]),
                  owner == uid, pid != own, pid > 1, fields[2].contains(path) else { return nil }
            return pid
        }
    }

    private static func listing() -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axww", "-o", "pid=,uid=,command="]
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Private, short-lived app-server used for auth/account RPCs. Never starts a thread or a turn.
final class CodexAccountServer {
    private let process = CodexServerProcess()
    private let home: URL
    private var stopped = false
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private var nextID = 0
    private var timer: DispatchSourceTimer?

    init(binary: URL, home: URL, timeout: TimeInterval = 45) throws {
        self.home = home
        let arguments = ["app-server", "--listen", "stdio://", "-c", "cli_auth_credentials_store=\"file\""]
        var env = ProcessInfo.processInfo.environment
        for key in ["OPENAI_API_KEY", "CODEX_API_KEY", "OPENAI_BASE_URL", "CODEX_HOME"] { env.removeValue(forKey: key) }
        env["CODEX_HOME"] = home.path
        do { try process.run(binary: binary, arguments: arguments, environment: env, home: home,
                             input: input.fileHandleForReading, output: output.fileHandleForWriting) } catch { throw CodexFailure("无法启动 Codex 的账号接口，更新 Codex 后重试") }
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { [weak process] in if let process { Self.terminateAndReap(process) } }
        timer.resume(); self.timer = timer
        do {
            _ = try request("initialize", params: ["clientInfo": ["name": "sluice_accounts", "title": "Sluice", "version": "1"],
                                                   "capabilities": ["experimentalApi": true]])
            try send(["method": "initialized"])
        } catch { stop(); throw error }
    }

    deinit { stop() }
    func stop() {
        timer?.cancel(); timer = nil
        try? input.fileHandleForWriting.close()
        Self.terminateAndReap(process)
        try? output.fileHandleForReading.close()
        // What the server started in its folder (the plugin sync's git) goes with it.
        if !stopped { stopped = true; CodexStragglers.kill(under: home.path + "/") }
    }

    private static func terminateAndReap(_ process: CodexServerProcess) {
        if process.isRunning { process.terminate() }
        let deadline = ContinuousClock.now + .milliseconds(250)
        while process.isRunning && ContinuousClock.now < deadline { usleep(10_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }

    private func send(_ value: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: value); data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    private func receive() throws -> [String: Any] {
        while true {
            if let end = buffer.firstIndex(of: 10) {
                let line = buffer[..<end]; buffer.removeSubrange(...end)
                if line.isEmpty { continue }
                guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    throw CodexFailure("Codex 账号接口返回了不兼容的数据，更新扩展")
                }
                if message["method"] as? String == "account/chatgptAuthTokens/refresh" {
                    if let id = message["id"] { try send(["id": id, "error": ["code": -32000, "message": "Reauthentication required"]]) }
                    throw CodexFailure("账号授权已过期，重新登录；当前桌面登录信息保持不变")
                }
                return message
            }
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty, buffer.count + chunk.count <= 8_388_608 else {
                throw CodexFailure("Codex 账号接口已退出或超时，稍后重试")
            }
            buffer.append(chunk)
        }
    }

    @discardableResult
    func request(_ method: String, params: [String: Any] = [:]) throws -> [String: Any] {
        nextID += 1; let id = nextID
        try send(["id": id, "method": method, "params": params])
        while true {
            let message = try receive()
            guard message["id"] as? Int == id else { continue }
            guard message["error"] == nil, let result = message["result"] as? [String: Any] else {
                throw CodexFailure("Codex 无法完成账号请求，检查授权、网络和客户端版本")
            }
            return result
        }
    }

    func login(open: (URL) throws -> Void) throws {
        let result = try request("account/login/start", params: ["type": "chatgpt"])
        guard let raw = result["authUrl"] as? String, let url = URL(string: raw),
              url.scheme == "https", ["chatgpt.com", "auth.openai.com"].contains(url.host ?? "") else {
            throw CodexFailure("Codex 未返回有效的官方登录地址")
        }
        try open(url)
        while true {
            let message = try receive()
            guard message["method"] as? String == "account/login/completed", let params = message["params"] as? [String: Any] else { continue }
            guard params["success"] as? Bool == true else { throw CodexFailure("登录未完成，可重试") }
            return
        }
    }

    func useReadOnlyToken(_ credential: CodexCredential) throws {
        guard !credential.usesAPIKey else { throw CodexFailure("API 按量计费，无五小时或周额度") }
        var params: [String: Any] = ["type": "chatgptAuthTokens", "accessToken": credential.accessToken, "chatgptAccountId": credential.accountID]
        if let plan = credential.plan { params["chatgptPlanType"] = plan }
        try request("account/login/start", params: params)
    }

    static func quotas(_ result: [String: Any]) throws -> [CodexQuota] {
        let buckets: [(String, [String: Any])]
        if let map = result["rateLimitsByLimitId"] as? [String: [String: Any]], !map.isEmpty {
            buckets = map.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        } else if let single = result["rateLimits"] as? [String: Any] {
            buckets = [(single["limitId"] as? String ?? "codex", single)]
        } else { throw CodexFailure("服务未提供该账号的用量数据") }
        return buckets.flatMap { name, bucket in
            ["primary", "secondary"].compactMap { key -> CodexQuota? in
                guard let window = bucket[key] as? [String: Any],
                      let used = number(window["usedPercent"]), used.isFinite, (0...100).contains(used) else { return nil }
                let minutes = number(window["windowDurationMins"]).flatMap { value -> Int? in
                    value.isFinite && value > 0 && value < Double(Int.max) && value.rounded() == value ? Int(value) : nil
                }
                let meter = (window["meter"] ?? bucket["meter"] ?? result["meter"]) as? [String: Any]
                func threshold(_ key: String) -> Double? {
                    number(meter?[key]).flatMap { (0...100).contains($0) ? $0 : nil }
                }
                return CodexQuota(name: (bucket["limitName"] as? String ?? name) + " · " + key,
                                  usedPercent: used, windowMinutes: minutes,
                                  resetsAt: number(window["resetsAt"]).flatMap { (0...4_102_444_800).contains($0) ? Date(timeIntervalSince1970: $0) : nil },
                                  warning: threshold("warning"), critical: threshold("critical"))
            }
        }
    }
    static func resetCredits(_ result: [String: Any], now: Date = .now) -> CodexResetCredits? {
        guard let summary = result["rateLimitResetCredits"] as? [String: Any],
              let count = summary["availableCount"] as? Int, count >= 0 else { return nil }
        let cards = (summary["credits"] as? [[String: Any]])?.compactMap { item -> CodexResetCredits.Card? in
            guard item["status"] as? String == "available" else { return nil }
            let expiry = number(item["expiresAt"]).flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
            guard expiry == nil || expiry! > now else { return nil }
            return .init(type: item["resetType"] as? String ?? "unknown", title: item["title"] as? String,
                         expiresAt: expiry, noExpiry: item["expiresAt"] is NSNull)
        }
        return .init(availableCount: count, cards: cards)
    }
    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }
}

enum CodexDesktop {
    static func application() -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex")
    }
    static func binary() throws -> URL {
        let applications = [application(), URL(fileURLWithPath: "/Applications/Codex.app"), URL(fileURLWithPath: "/Applications/ChatGPT.app")].compactMap { $0 }
        for app in applications {
            for relative in ["Contents/Resources/codex", "Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"] {
                let path = app.appendingPathComponent(relative)
                if FileManager.default.isExecutableFile(atPath: path.path) { return path }
            }
        }
        throw CodexFailure("未找到 Codex 桌面应用内的命令行组件，先安装或更新 Codex")
    }
    static func isRunning() -> Bool {
        if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").isEmpty { return true }
        // Block CLI sessions too: the default CLI shares the desktop's credential file.
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps"); process.arguments = ["-axo", "comm="]
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
            guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return true }
            return text.components(separatedBy: .newlines).contains {
                let name = URL(fileURLWithPath: $0.trimmingCharacters(in: .whitespaces)).lastPathComponent
                return name == "codex" || name.hasPrefix("codex-")
            }
        } catch { return true }
    }
}
