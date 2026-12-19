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

    /// The edited values that differ from `saved`, as the page's draft keeps them.
    func draft(over saved: LanSettings) -> [String: String] {
        var out: [String: String] = [:]
        if allowLan != saved.allowLan { out["allow-lan"] = allowLan ? "true" : "false" }
        if gatewayMode != saved.gatewayMode { out["gateway-mode"] = gatewayMode ? "true" : "false" }
        if user != saved.user { out["user"] = user }
        if password != saved.password { out["password"] = password }
        if allowedIPs != saved.allowedIPs { out["lan-allowed-ips"] = allowedIPs }
        return out
    }
    init(draft: [String: String], over saved: LanSettings) {
        self = saved
        if let on = draft["allow-lan"] { allowLan = on == "true" }
        if let on = draft["gateway-mode"] { gatewayMode = on == "true" }
        if let user = draft["user"] { self.user = user }
        if let password = draft["password"] { self.password = password }
        if let ranges = draft["lan-allowed-ips"] { allowedIPs = ranges }
    }

    /// Problems that the core would refuse, in the words the sheet shows.
    var problem: String? {
        if user.isEmpty != password.isEmpty { return L("用户名和密码须同时填写或同时留空") }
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
}
