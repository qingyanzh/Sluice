import Foundation

/// This privileged endpoint executes one fixed system tool with separate arguments.
/// A client cannot provide a command, remote proxy, service name or executable.
enum HelperSystemProxy {
    struct Failure: LocalizedError { let errorDescription: String? }
    static func commands(enabled: Bool, httpHost: String, httpPort: Int, socksHost: String, socksPort: Int,
                         services: [String]) throws -> [[String]] {
        func validate(_ host: String, _ port: Int) throws {
            guard (host.isEmpty && port == 0) || (["127.0.0.1", "::1"].contains(host) && (1...65535).contains(port)) else {
                throw Failure(errorDescription: "系统代理只允许本机回环地址和有效端口。")
            }
        }
        try validate(httpHost, httpPort); try validate(socksHost, socksPort)
        guard !enabled || httpPort != 0 || socksPort != 0 else { throw Failure(errorDescription: "没有可用的代理监听端口。") }
        return services.flatMap { service in
            var args: [[String]] = []
            for (kind, host, port) in [("web", httpHost, httpPort), ("secureweb", httpHost, httpPort), ("socksfirewall", socksHost, socksPort)] {
                if enabled, port != 0 { args.append(["-set\(kind)proxy", service, host, String(port)]) }
                args.append(["-set\(kind)proxystate", service, enabled && port != 0 ? "on" : "off"])
            }
            return args
        }
    }

    static func apply(enabled: Bool, httpHost: String, httpPort: Int, socksHost: String, socksPort: Int,
                      run: ([String]) throws -> String = runTool) throws {
        // Validate before executing even the read-only command.
        _ = try commands(enabled: enabled, httpHost: httpHost, httpPort: httpPort, socksHost: socksHost, socksPort: socksPort, services: [])
        let output = try run(["-listallnetworkservices"])
        let services = output.split(separator: "\n").dropFirst().map(String.init).filter { !$0.hasPrefix("*") && !$0.isEmpty }
        guard !services.isEmpty else { throw Failure(errorDescription: "没有可设置系统代理的网络服务。") }
        let deadline = ContinuousClock.now + .seconds(20)
        for command in try commands(enabled: enabled, httpHost: httpHost, httpPort: httpPort, socksHost: socksHost, socksPort: socksPort, services: services) {
            guard ContinuousClock.now < deadline else { throw Failure(errorDescription: "设置系统代理超时，请检查网络服务后重试。") }
            _ = try run(command)
        }
    }

    private static func runTool(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        process.arguments = arguments
        let pipe = Pipe(); process.standardOutput = pipe; process.standardError = pipe
        try process.run()
        let watchdog = DispatchWorkItem {
            if process.isRunning { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: watchdog)
        defer { watchdog.cancel() }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure(errorDescription: "networksetup: " + output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return output
    }
}
