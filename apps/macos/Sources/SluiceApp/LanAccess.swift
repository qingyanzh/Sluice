import Darwin
import SwiftUI

/// The `[General]` keys that open this Mac's proxy to its network:
/// `allow-lan`, `lan-auth = user:password`, `lan-allowed-ips` and `gateway-mode`.
struct LanSettings: Equatable {
    var allowLan = false
    var user = ""
    var password = ""
    /// Comma-separated ranges; empty means private addresses.
    var allowedIPs = ""
    var gatewayMode = false

    static let keys = ["allow-lan", "lan-auth", "lan-allowed-ips", "gateway-mode"]

    init() {}

    init(text: String) {
        for line in ConfigText.lines(of: "General", in: text) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "allow-lan": allowLan = ["true", "1"].contains(value)
            case "gateway-mode": gatewayMode = ["true", "1"].contains(value)
            case "lan-allowed-ips": allowedIPs = value
            case "lan-auth":
                let parts = value.split(separator: ":", maxSplits: 1).map(String.init)
                user = parts.first ?? ""; password = parts.count > 1 ? parts[1] : ""
            default: break
            }
        }
    }

    /// Problems that the core would refuse, in the words the sheet shows.
    var problem: String? {
        if user.isEmpty != password.isEmpty { return L("用户名和密码要一起填写，或都留空") }
        if user.contains(where: { $0.isNewline || ":\r\n".contains($0) }) || password.contains(where: { $0.isNewline || "\r\n".contains($0) }) { return L("用户名不能包含冒号或换行，密码不能包含换行") }
        if allowedIPs.contains(where: \.isNewline) { return L("允许的地址不能包含换行") }
        return nil
    }

    /// `text` with these settings; keys left at their defaults are removed.
    func writing(into text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        var section = ""
        lines.removeAll { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") { section = line; return false }
            guard section == "[General]", let eq = line.firstIndex(of: "=") else { return false }
            return Self.keys.contains(line[..<eq].trimmingCharacters(in: .whitespaces))
        }
        var out = lines.joined(separator: "\n")
        if allowLan { out = ConfigText.setGeneral("allow-lan", "true", in: out) }
        if !user.isEmpty { out = ConfigText.setGeneral("lan-auth", "\(user):\(password)", in: out) }
        let ranges = allowedIPs.trimmingCharacters(in: .whitespaces)
        if !ranges.isEmpty { out = ConfigText.setGeneral("lan-allowed-ips", ranges, in: out) }
        if gatewayMode { out = ConfigText.setGeneral("gateway-mode", "true", in: out) }
        return out
    }

    /// This Mac's IPv4 addresses on its Wi-Fi and Ethernet interfaces.
    static func localAddresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var out: [String] = []
        var cursor = list
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let pointer = entry.pointee.ifa_addr, pointer.pointee.sa_family == UInt8(AF_INET),
                  String(cString: entry.pointee.ifa_name).hasPrefix("en"), entry.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(pointer, socklen_t(pointer.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let address = String(cString: host)
            if !address.hasPrefix("169.254."), !out.contains(address) { out.append(address) }
        }
        return out
    }
}
