import Darwin
import Foundation
import SluiceHelperShared

/// Opt-in local diagnostic. Exercises the installed privileged helper and the
/// real core without changing system proxy settings, DNS or TUN routes.
enum HelperLiveCheck {
    private static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw APIError(message: "cannot reserve diagnostic port") }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard result == 0 else { throw APIError(message: "cannot bind diagnostic port") }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) } }
        guard named == 0 else { throw APIError(message: "cannot read diagnostic port") }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    static func run() async throws {
        guard CompatibilityHelper.installed else { throw APIError(message: "root-owned compatibility installation not recognized") }
        try await HelperClient.checkReady()
        guard try await HelperClient.status() == 0 else { throw APIError(message: "core is already running; diagnostic will not interrupt it") }
        print("PASS installed root-only files and authenticated helper")
        do {
            try await SystemProxy.set(enabled: true, http: nil, socks: nil)
            throw APIError(message: "helper accepted invalid proxy settings")
        } catch {
            guard error.localizedDescription.contains(HelperReply.noProxyPort) else { throw error }
        }
        print("PASS production proxy RPC reached helper validation without registration or network changes")

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let port = try freePort()
        let file = folder.appendingPathComponent("diagnostic.conf")
        try "[General]\napi-listen = 127.0.0.1:\(port)\nenhanced-mode = false\n[Rule]\nFINAL,DIRECT\n".write(to: file, atomically: true, encoding: .utf8)
        let api = APIClient(port: port)
        for cycle in 1...2 {
            do {
                let (pid, _) = try await HelperClient.start(config: file.path)
                var ready = false
                let deadline = ContinuousClock.now + .seconds(8)
                while ContinuousClock.now < deadline {
                    if let status = try? await api.status(), status.pid == pid && status.uid == 0 && !status.enhancedMode { ready = true; break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard ready else { throw APIError(message: "root core did not become ready") }
                try await HelperClient.stop()
                guard try await HelperClient.status() == 0 else { throw APIError(message: "root core did not stop") }
                if (try? await api.status()) != nil { throw APIError(message: "diagnostic port is still listening") }
                print("PASS real root core start/stop cycle \(cycle), port released; TUN disabled")
            } catch {
                try? await HelperClient.stop()
                throw error
            }
        }
    }
}
