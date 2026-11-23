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

extension Core {
    func saveLanSettings(_ settings: LanSettings) async -> String? {
        guard canChangeProfile else { return L("内核正在应用配置，请稍后再试") }
        if let problem = settings.problem { return problem }
        let text = readConfig()
        let updated = settings.writing(into: text)
        guard updated != text else { return nil }
        return Core.explain(await saveConfig(updated, expected: text), as: "局域网设置没有保存，配置没有改动")
    }
}

struct LanAccessCard: View {
    @EnvironmentObject var core: Core
    @State private var editing = false
    @State private var error: String?

    private var settings: LanSettings { LanSettings(text: core.readConfig()) }
    private var ports: [String] {
        [core.summary.httpListen, core.summary.socksListen].compactMap { $0?.split(separator: ":").last.map(String.init) }
    }

    var body: some View {
        let current = settings
        let addresses = LanSettings.localAddresses()
        FeatureCard(icon: "wifi", title: L("局域网连接"),
                    detail: current.gatewayMode
                        ? L("其他设备可以把本机设为路由器和 DNS，或使用本机的 HTTP、SOCKS5 代理")
                        : L("同一网络的其他设备可以使用本机的 HTTP、SOCKS5 代理；只接受局域网地址"),
                    isOn: Binding(get: { current.allowLan }, set: { on in
                        var next = current
                        next.allowLan = on
                        if !on { next.gatewayMode = false }
                        Task { error = await core.saveLanSettings(next) }
                    }),
                    status: error ?? (current.allowLan
                        ? (addresses.first.map { address in ports.map { "\(address):\($0)" }.joined(separator: " · ") } ?? L("没有局域网地址"))
                        : L("只允许本机")),
                    statusOn: current.allowLan && error == nil,
                    statusTone: error == nil ? nil : DS.fail,
                    accessory: AnyView(Button(L("设置…")) { editing = true }.glassButton().disabled(!core.canChangeProfile)))
            .sheet(isPresented: $editing) { LanSettingsSheet(initial: current) }
    }
}

private struct LanSettingsSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    let initial: LanSettings
    @State private var settings = LanSettings()
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "wifi", title: L("局域网连接"), detail: L("这些设置写在当前配置的 [General] 里，切换配置时一起切换"))
            Toggle(L("允许局域网设备连接"), isOn: $settings.allowLan).toggleStyle(.switch)
            HStack(spacing: 12) {
                SheetField(label: "用户名（可选）", prompt: L("留空则不需要认证"), text: $settings.user)
                SheetField(label: "密码", prompt: "", text: $settings.password)
            }
            Text("填写后，局域网设备要用这组用户名和密码连接（HTTP 代理认证或 SOCKS5 用户名密码）；本机的连接不需要").font(DS.small).foregroundStyle(DS.ink2)
            SheetField(label: "允许的地址（可选）", prompt: "192.168.1.0/24, 10.0.0.0/8", text: $settings.allowedIPs)
            Text("留空时接受私有地址（10/8、172.16/12、192.168/16、100.64/10 和链路本地地址），拒绝公网地址").font(DS.small).foregroundStyle(DS.ink2)
            Divider()
            Toggle(L("网关模式"), isOn: $settings.gatewayMode).toggleStyle(.switch).disabled(!settings.allowLan)
            Text("在增强模式运行、并由辅助程序（Helper）接管时生效；系统扩展做不了。生效时本机转发其他设备的流量并在 53 端口回答它们的 DNS：在那台设备上把路由器和 DNS 都设为本机的局域网地址即可。关闭增强模式或退出时恢复转发设置。").font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            SheetFooter(error: error, primary: busy ? L("正在保存…") : L("保存"), enabled: !busy && settings != initial, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.saveLanSettings(settings)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }
        .padding(DS.sheetInset).fittedSheet(width: 560).disabled(busy)
        .onAppear { settings = initial }
    }
}
