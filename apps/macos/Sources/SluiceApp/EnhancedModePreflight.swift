import Foundation

/// Check the requested TUN address before touching a working core or system proxy.
enum EnhancedModePreflight {
    static func check(_ text: String) async throws {
        let (status, output) = await runTool("/sbin/ifconfig", ["-a"], timeout: 3)
        guard status == 0 else { throw APIError(message: "无法检查增强模式地址，请稍后重试") }
        if let (ip, name) = conflictingInterface(config: text, interfaces: output) {
            let message = conflictMessage(ip: ip, name: name)
            throw APIError(message: message, problem: CoreProblem(code: NoticeCode.tunConflict.rawValue, other: name, raw: message))
        }
    }

    static func conflict(config: String, interfaces: String) -> String? {
        conflictingInterface(config: config, interfaces: interfaces).map { conflictMessage(ip: $0.ip, name: $0.name) }
    }

    private static func conflictMessage(ip: String, name: String) -> String {
        "\(ip) is already used by \(name), probably another proxy app's TUN. Quit it first, or pick another fake-ip-range"
    }

    /// The tunnel address the profile would use, and the interface that already has it.
    static func conflictingInterface(config: String, interfaces: String) -> (ip: String, name: String)? {
        var section = ""
        var range = "198.18.0.0/15"
        for raw in config.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") || line.hasPrefix("//") { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                section = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                continue
            }
            guard section == "General", let eq = line.firstIndex(of: "="),
                  line[..<eq].trimmingCharacters(in: .whitespaces) == "fake-ip-range" else { continue }
            range = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        }
        let parts = range.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let prefix = UInt32(parts[1]), (8...24).contains(prefix) else { return nil }
        let components = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 4 else { return nil }
        let octets = components.compactMap { UInt8($0) }
        guard octets.count == 4 else { return nil }
        let address = octets.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let tunAddress = (address & (UInt32.max << (32 - prefix))) + 1
        let ip = [24, 16, 8, 0].map { String((tunAddress >> $0) & 255) }.joined(separator: ".")
        var name = ""
        for line in interfaces.split(separator: "\n") {
            if !line.hasPrefix("\t") && !line.hasPrefix(" ") { name = String(line.prefix { $0 != ":" }) }
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count >= 2, fields[0] == "inet", fields[1] == ip {
                return (ip, name)
            }
        }
        return nil
    }
}
