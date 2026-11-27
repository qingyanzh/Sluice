import AppKit
import SwiftUI

/// Other devices using Sluice (LAN sharing or gateway mode), gathered from the recent and open
/// connections by client address: how many requests, how much traffic, when last seen, where
/// they go. Names and MAC addresses are looked up in the background.
struct LANDevice: Identifiable, Equatable {
    let address: String
    var requests = 0
    var open = 0
    var up: UInt64 = 0
    var down: UInt64 = 0
    /// Unix ms of the latest request.
    var lastSeenMs: Int64 = 0
    /// The most requested targets, most first.
    var topTargets: [String] = []
    var id: String { address }

    /// Pure: `recent` and `open` may hold the same connection (by id); it counts once.
    static func summarize(recent: [Connection], open: [ActiveConnection], device: (String?) -> String? = AppNames.remoteDevice) -> [LANDevice] {
        var devices: [String: LANDevice] = [:]
        var targets: [String: [String: Int]] = [:]
        let openIDs = Set(open.map { Int($0.id) })
        func add(_ address: String, target: String, up: UInt64, down: UInt64, at ms: Int64, isOpen: Bool) {
            var d = devices[address] ?? LANDevice(address: address)
            d.requests += 1
            if isOpen { d.open += 1 }
            d.up += up; d.down += down
            d.lastSeenMs = max(d.lastSeenMs, ms)
            devices[address] = d
            let host = target.split(separator: ":").dropLast().joined(separator: ":")
            targets[address, default: [:]][host.isEmpty ? target : host, default: 0] += 1
        }
        for c in recent where !openIDs.contains(c.id) {
            guard let address = device(c.src) else { continue }
            add(address, target: c.target, up: c.up ?? 0, down: c.down ?? 0, at: c.endMs ?? c.startMs, isOpen: false)
        }
        for c in open {
            guard let address = device(c.src) else { continue }
            add(address, target: c.target, up: c.up, down: c.down, at: Int64(Date().timeIntervalSince1970 * 1000), isOpen: true)
        }
        return devices.values.map { d in
            var d = d
            d.topTargets = (targets[d.address] ?? [:]).sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(3).map(\.key)
            return d
        }.sorted { $0.lastSeenMs != $1.lastSeenMs ? $0.lastSeenMs > $1.lastSeenMs : $0.address < $1.address }
    }
}

/// Host names (reverse lookup, which includes Bonjour `.local` names) and MAC addresses (the
/// ARP and neighbour tables) of LAN devices, looked up off the main thread and cached.
@MainActor final class LANDeviceNames: ObservableObject {
    static let shared = LANDeviceNames()
    @Published private(set) var names: [String: String] = [:]
    @Published private(set) var macs: [String: String] = [:]
    private var asked: [String: Date] = [:]

    func lookUp(_ addresses: [String]) {
        let now = Date()
        let fresh = addresses.filter { asked[$0].map { now.timeIntervalSince($0) > 600 } ?? true }
        guard !fresh.isEmpty else { return }
        for address in fresh { asked[address] = now }
        Task.detached(priority: .utility) {
            let macs = Self.neighbourTable()
            let names = fresh.reduce(into: [String: String]()) { found, address in
                if let name = Self.reverseName(address) { found[address] = name }
            }
            await MainActor.run {
                for (address, name) in names { self.names[address] = name }
                for address in fresh { if let mac = macs[address] { self.macs[address] = mac } }
            }
        }
    }

    nonisolated private static func reverseName(_ address: String) -> String? {
        var hints = addrinfo(ai_flags: AI_NUMERICHOST, ai_family: AF_UNSPEC, ai_socktype: 0, ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, nil, &hints, &result) == 0, let info = result else { return nil }
        defer { freeaddrinfo(result) }
        var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen, &name, socklen_t(name.count), nil, 0, NI_NAMEREQD) == 0 else { return nil }
        let text = String(cString: name)
        return text == address ? nil : text.hasSuffix(".") ? String(text.dropLast()) : text
    }

    /// `arp -an` and `ndp -an`: IP → MAC, without name lookups.
    nonisolated static func neighbourTable() -> [String: String] {
        var table: [String: String] = [:]
        for (tool, arguments) in [("/usr/sbin/arp", ["-an"]), ("/usr/sbin/ndp", ["-an"])] {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { continue }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            table.merge(parseNeighbours(String(decoding: data, as: UTF8.self)), uniquingKeysWith: { first, _ in first })
        }
        return table
    }

    /// `? (192.168.1.5) at aa:bb:cc:dd:ee:ff on en0 …` (arp) and `fe80::1%en0  aa:bb:… en0 …` (ndp).
    nonisolated static func parseNeighbours(_ text: String) -> [String: String] {
        var table: [String: String] = [:]
        let mac = { (s: Substring) -> String? in
            let parts = s.split(separator: ":")
            guard parts.count == 6, parts.allSatisfy({ (1...2).contains($0.count) && $0.allSatisfy(\.isHexDigit) }) else { return nil }
            return parts.map { $0.count == 1 ? "0" + $0 : String($0) }.joined(separator: ":").lowercased()
        }
        for line in text.split(separator: "\n") {
            let words = line.split(separator: " ", omittingEmptySubsequences: true)
            if let open = line.firstIndex(of: "("), let close = line.firstIndex(of: ")"), open < close,
               let at = words.firstIndex(of: "at"), at + 1 < words.count, let address = mac(words[at + 1]) {
                table[String(line[line.index(after: open)..<close])] = address
            } else if words.count >= 2, words[0].contains(":"), let address = mac(words[1]) {
                table[String(words[0].split(separator: "%").first ?? words[0])] = address
            }
        }
        return table
    }
}

/// The “局域网设备” group on the proxy-service page.
struct LANDevicesSection: View {
    @EnvironmentObject var core: Core
    @ObservedObject private var names = LANDeviceNames.shared
    @State private var error: String?
    @State private var busy = false

    var body: some View { LiveScope(core.live) { content } }

    private var content: some View {
        let devices = LANDevice.summarize(recent: core.live.connections, open: core.live.activeConnections)
        return SettingsGroup(title: L("局域网设备")) {
            if devices.isEmpty {
                SettingsRow(icon: "iphone.and.arrow.forward", title: L("还没有其他设备的请求"),
                            detail: L("其他设备经本机代理或网关上网后，会按地址列在这里")) { EmptyView() }
            }
            if let error { ErrorText(raw: error).padding(.leading, 44) }
            ForEach(devices) { device in
                SettingsRow(icon: "desktopcomputer", title: names.names[device.address] ?? device.address, detail: detail(device)) {
                    HStack(spacing: 8) {
                        if device.open > 0 { StatusBadge(text: String(format: L("%lld 条连接"), device.open), tone: DS.ok) }
                        Text("↑\(SubscriptionFormat.bytes(device.up)) ↓\(SubscriptionFormat.bytes(device.down))").font(DS.small).monospacedDigit().foregroundStyle(DS.ink2)
                        Menu {
                            Section(L("这台设备的连接都走")) {
                                ForEach(core.policyGroups.map(\.group), id: \.self) { group in
                                    Button(group) { route(device.address, to: group) }
                                }
                                Button(L("直接连接")) { route(device.address, to: "DIRECT") }
                                Button(L("拒绝")) { route(device.address, to: "REJECT") }
                            }
                            Divider()
                            Button(L("复制地址")) { copy(device.address) }
                        } label: { Image(systemName: "arrow.triangle.branch") }
                            .glassMenu().disabled(busy || !core.canChangeProfile)
                            .actionHelp("设备分流", detail: "为这台设备单独分流：在规则最前面加一条 SRC-IP 规则")
                    }
                }
            }
        }
        .onAppear { names.lookUp(devices.map(\.address)) }
        .onChange(of: devices.map(\.address)) { _, addresses in names.lookUp(addresses) }
    }

    private func detail(_ device: LANDevice) -> String {
        var parts: [String] = []
        if names.names[device.address] != nil { parts.append(device.address) }
        if let mac = names.macs[device.address] { parts.append(mac) }
        parts.append(String(format: L("最近 %lld 个请求"), device.requests))
        if !device.topTargets.isEmpty { parts.append(device.topTargets.joined(separator: L("，"))) }
        return parts.joined(separator: " · ")
    }

    /// `SRC-IP,<address>,<policy>` at the top of the rules (or the policy of an existing rule
    /// for this device changed), through the same checked save as rules made from requests.
    private func route(_ address: String, to policy: String) {
        busy = true
        Task {
            defer { busy = false }
            error = await core.addRequestRule(type: "SRC-IP", value: address, policy: policy)
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
