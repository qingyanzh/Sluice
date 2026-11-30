import Darwin
import Foundation
import NetworkExtension

struct TunnelSettings {
    var general: [String: String] = [:]
    var dnsServers: [String] { list("dns-server").filter { value in
        var a4 = in_addr(); var a6 = in6_addr()
        return value.withCString { inet_pton(AF_INET, $0, &a4) == 1 || inet_pton(AF_INET6, $0, &a6) == 1 }
    } }
    init(text: String) throws {
        var section = ""
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") { section = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces); continue }
            guard section == "General", !line.hasPrefix("#"), !line.hasPrefix(";"), let equal = line.firstIndex(of: "=") else { continue }
            general[String(line[..<equal]).trimmingCharacters(in: .whitespaces)] = String(line[line.index(after: equal)...]).trimmingCharacters(in: .whitespaces)
        }
        let range = (general["fake-ip-range"] ?? "198.18.0.0/15").split(separator: "/", omittingEmptySubsequences: false)
        var parsed = in_addr()
        guard range.count == 2, let prefix = Int(range[1]), (8...24).contains(prefix),
              String(range[0]).withCString({ inet_pton(AF_INET, $0, &parsed) }) == 1 else {
            throw NSError(domain: "SluiceTunnel", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid IPv4 fake-ip-range; prefix must be /8 through /24"])
        }
        if let value = general["tun-mtu"], Int(value).map({ (1280...9000).contains($0) }) != true {
            throw NSError(domain: "SluiceTunnel", code: 1, userInfo: [NSLocalizedDescriptionKey: "tun-mtu must be 1280 through 9000"])
        }
        for cidr in list("tun-included-routes") + list("tun-excluded-routes") {
            guard v4(cidr) != nil || v6(cidr) != nil else { throw NSError(domain: "SluiceTunnel", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid tunnel route: \(cidr)"]) }
        }
    }
    private func list(_ name: String) -> [String] { (general[name] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    private func v4(_ cidr: String) -> NEIPv4Route? {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2, let prefix = Int(parts[1]), (0...32).contains(prefix), !parts[0].contains(":") else { return nil }
        var parsed = in_addr()
        guard String(parts[0]).withCString({ inet_pton(AF_INET, $0, &parsed) }) == 1 else { return nil }
        let mask = prefix == 0 ? UInt32(0) : UInt32.max << (32 - prefix)
        let maskString = (0..<4).map { String((mask >> (24 - $0 * 8)) & 255) }.joined(separator: ".")
        return NEIPv4Route(destinationAddress: String(parts[0]), subnetMask: maskString)
    }
    private func v6(_ cidr: String) -> NEIPv6Route? {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2, let prefix = Int(parts[1]), (0...128).contains(prefix), parts[0].contains(":") else { return nil }
        var parsed = in6_addr()
        guard String(parts[0]).withCString({ inet_pton(AF_INET6, $0, &parsed) }) == 1 else { return nil }
        return NEIPv6Route(destinationAddress: String(parts[0]), networkPrefixLength: NSNumber(value: prefix))
    }
    /// Whether the profile lets the tunnel carry IPv6 at all (`ipv6 = false` turns it off).
    var allowsIPv6: Bool { general["ipv6"] != "false" && general["ipv6"] != "0" }
    /// The tunnel's settings. `ipv6` is whether the physical network has usable IPv6 now
    /// (`sluice_ipv6_reach`): without it the tunnel claims no IPv6, so apps fall back to IPv4 at
    /// once as on the network itself, instead of trying IPv6 through the tunnel and being refused.
    func networkSettings(ipv6 capture: Bool) -> NEPacketTunnelNetworkSettings {
        let cidr = general["fake-ip-range"] ?? "198.18.0.0/15"
        let address = String(cidr.split(separator: "/")[0])
        let octets = address.split(separator: ".").compactMap { UInt32($0) }
        let value = octets.reduce(UInt32(0)) { ($0 << 8) | $1 }
        let prefix = Int(cidr.split(separator: "/")[1])!
        let network = value & (UInt32.max << (32 - prefix))
        func ip(_ offset: UInt32) -> String { (0..<4).map { String(((network + offset) >> (24 - $0 * 8)) & 255) }.joined(separator: ".") }
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.mtu = NSNumber(value: Int(general["tun-mtu"] ?? "1500") ?? 1500)
        let ipv4 = NEIPv4Settings(addresses: [ip(1)], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = [NEIPv4Route.default()] + list("tun-included-routes").compactMap(v4)
        ipv4.excludedRoutes = list("tun-excluded-routes").compactMap(v4)
        settings.ipv4Settings = ipv4
        if allowsIPv6 && capture {
            let ipv6 = NEIPv6Settings(addresses: ["fdfe:dcba:9876::1"], networkPrefixLengths: [64])
            ipv6.includedRoutes = [NEIPv6Route.default()] + list("tun-included-routes").compactMap(v6)
            ipv6.excludedRoutes = list("tun-excluded-routes").compactMap(v6)
            settings.ipv6Settings = ipv6
        }
        let dns = NEDNSSettings(servers: [ip(2)])
        dns.matchDomains = [""]; dns.matchDomainsNoSearch = true
        settings.dnsSettings = dns
        return settings
    }
}
