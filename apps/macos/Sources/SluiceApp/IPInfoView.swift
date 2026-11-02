import SwiftUI
import Darwin
import SystemConfiguration

enum IPFamily: Int, CaseIterable, Identifiable, Sendable {
    case ipv4 = 4, ipv6 = 6
    var id: Int { rawValue }
    var title: String { "IPv\(rawValue)" }
    func matches(_ address: String) -> Bool {
        if self == .ipv6 { var ip = in6_addr(); return address.withCString { inet_pton(AF_INET6, $0, &ip) } == 1 }
        var ip = in_addr(); return address.withCString { inet_pton(AF_INET, $0, &ip) } == 1
    }
}

enum IPLookupFreshness {
    static func needsRefresh(last: Date?, failed: Bool, now: Date = Date()) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= (failed ? 30 : 300)
    }
}

struct PublicIPInfo: Decodable, Sendable {
    let ip: String
    let country: String?
    let countryCode: String?
    let region: String?
    let city: String?
    let isp: String?
    let policy: String
    let provider: String
    enum CodingKeys: String, CodingKey { case ip, country, region, city, isp, policy, provider; case countryCode = "country_code" }
    var location: String { location(english: Localization.isEnglish) }
    func location(english: Bool) -> String {
        let code = countryCode?.uppercased() ?? ""
        let countryName = code.isEmpty ? country : Locale(identifier: english ? "en" : "zh_Hans").localizedString(forRegionCode: code) ?? country
        var seen = Set<String>()
        return [countryName, region, city].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: " · ")
    }
    var flag: String? {
        guard let code = countryCode?.uppercased(), code.count == 2,
              code.unicodeScalars.allSatisfy({ (65...90).contains($0.value) }),
              Locale.Region.isoRegions.contains(where: { $0.identifier == code }) else { return nil }
        return String(String.UnicodeScalarView(code.unicodeScalars.compactMap { UnicodeScalar(127397 + $0.value) }))
    }
}

struct LocalIPAddress: Identifiable, Equatable {
    let interface: String
    let address: String
    var interfaceName: String? = nil
    var interfaceSymbol: String = "network"
    var id: String { interface + address }
    var displayName: String { interfaceName ?? L("网络接口") }
    var family: IPFamily { address.contains(":") ? .ipv6 : .ipv4 }
    var isPublic: Bool {
        if family == .ipv6 {
            var ip = in6_addr()
            guard address.withCString({ inet_pton(AF_INET6, $0, &ip) }) == 1 else { return false }
            return withUnsafeBytes(of: ip) { $0[0] & 0xe0 == 0x20 }
        }
        let octets = address.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4 else { return false }
        return !(octets[0] == 0 || octets[0] == 10 || octets[0] == 127 || octets[0] >= 224
                 || (octets[0] == 172 && (16...31).contains(octets[1]))
                 || (octets[0] == 192 && octets[1] == 168)
                 || (octets[0] == 169 && octets[1] == 254)
                 || (octets[0] == 100 && (64...127).contains(octets[1]))
                 || (octets[0] == 198 && (18...19).contains(octets[1])))
    }
    static func current() -> [Self] {
        // BSD identifiers are not a reliable device type: en0 can be either Wi-Fi
        // or Ethernet. Read the actual interface metadata instead of guessing.
        let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        var names: [String: (String, String)] = [:]
        for item in interfaces {
            guard let bsd = SCNetworkInterfaceGetBSDName(item) as String? else { continue }
            let type = SCNetworkInterfaceGetInterfaceType(item)
            if type == kSCNetworkInterfaceTypeIEEE80211 { names[bsd] = ("Wi-Fi", "wifi") }
            else if type == kSCNetworkInterfaceTypeEthernet { names[bsd] = (L("以太网"), "cable.connector") }
            else { names[bsd] = (SCNetworkInterfaceGetLocalizedDisplayName(item) as String? ?? L("网络接口"), "network") }
        }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var result: [Self] = []
        var cursor = list
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let pointer = entry.pointee.ifa_addr else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            guard name.hasPrefix("en"), entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  [AF_INET, AF_INET6].contains(Int32(pointer.pointee.sa_family)) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(pointer, socklen_t(pointer.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let address = String(cString: host)
            if address.hasPrefix("fe80:") { continue }
            result.append(Self(interface: name, address: address, interfaceName: names[name]?.0, interfaceSymbol: names[name]?.1 ?? "network"))
        }
        return result.sorted { $0.id < $1.id }
    }
}

/// Pure content shared by the live homepage and layout regression checks.
struct IPInfoContent: View {
    let addresses: [IPFamily: PublicIPInfo]
    let errors: [IPFamily: String]
    let loading: Set<IPFamily>
    let ipv6Enabled: Bool
    let local: [LocalIPAddress]
    var localLocations: [String: String] = [:]
    var ipv6Switch: Binding<Bool>? = nil
    var switchingIPv6 = false
    var canSwitchIPv6 = true
    var direct = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            IPFamilyLayout { tiles }
            Divider().overlay(DS.ink3.opacity(0.08))
            VStack(alignment: .leading, spacing: 10) {
                Text("本机网络").font(DS.small.weight(.medium)).foregroundStyle(DS.ink2)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(interfaceNames, id: \.self) { name in
                        let items = local.filter { $0.interface == name }
                        if let first = items.first {
                            HStack(alignment: .top, spacing: 12) {
                                Label(first.displayName, systemImage: first.interfaceSymbol).font(DS.small).foregroundStyle(DS.ink2)
                                    .help(L("网络接口：\(name)")).frame(minWidth: 80, alignment: .leading)
                                VStack(alignment: .leading, spacing: 5) {
                                    ForEach(items) { item in
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                                Text(item.family.title).font(DS.caption).foregroundStyle(DS.ink3).frame(width: 38, alignment: .leading)
                                                Text(item.address).font(DS.code).foregroundStyle(DS.ink2).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                            }
                                            Text(item.isPublic ? (localLocations[item.address] ?? L("正在查询归属地…")) : L("内网地址"))
                                                .font(DS.caption).foregroundStyle(DS.ink3).textSelection(.enabled)
                                                .padding(.leading, 48)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if local.isEmpty { Text("未找到活动网卡地址").font(DS.small).foregroundStyle(DS.ink3) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
    private var interfaceNames: [String] { Array(Swift.Set<String>(local.map { $0.interface })).sorted() }
    private var tiles: some View {
        ForEach(IPFamily.allCases) { family in
            IPAddressTile(family: family, info: addresses[family], error: errors[family], loading: loading.contains(family), disabled: family == .ipv6 && !ipv6Enabled, ipv6Switch: family == .ipv6 ? ipv6Switch : nil, switchingIPv6: switchingIPv6, canSwitchIPv6: canSwitchIPv6, missingLocalIPv6: direct && family == .ipv6 && !local.contains { $0.family == .ipv6 })
        }
    }
}

/// Choose columns from the offered width without imposing a 680-point minimum
/// on the window. Each tile receives its actual width before height is measured.
private struct IPFamilyLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 320
        let horizontal = width >= 680
        let itemWidth = horizontal ? (width - 14) / 2 : width
        let sizes = subviews.map { $0.sizeThatFits(ProposedViewSize(width: itemWidth, height: nil)) }
        return CGSize(width: width, height: horizontal ? sizes.map(\.height).max() ?? 0 : sizes.reduce(0) { $0 + $1.height } + CGFloat(max(0, sizes.count - 1)) * 12)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let horizontal = bounds.width >= 680
        let width = horizontal ? (bounds.width - 14) / 2 : bounds.width
        var y = bounds.minY
        for (index, item) in subviews.enumerated() {
            let size = item.sizeThatFits(ProposedViewSize(width: width, height: nil))
            item.place(at: CGPoint(x: bounds.minX + (horizontal ? CGFloat(index) * (width + 14) : 0), y: y), anchor: .topLeading, proposal: ProposedViewSize(width: width, height: horizontal ? bounds.height : size.height))
            if !horizontal { y += size.height + 12 }
        }
    }
}

private struct IPAddressTile: View {
    let family: IPFamily
    let info: PublicIPInfo?
    let error: String?
    let loading: Bool
    let disabled: Bool
    var ipv6Switch: Binding<Bool>?
    var switchingIPv6: Bool
    var canSwitchIPv6: Bool
    var missingLocalIPv6: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text(family.title).font(DS.label.weight(.semibold)).foregroundStyle(DS.ink)
                Spacer(minLength: 8)
                if loading { ProgressView().controlSize(.small) }
                else if info != nil { Label(error == nil ? "已连接" : "上次结果", systemImage: error == nil ? "checkmark.circle.fill" : "clock").font(DS.caption).foregroundStyle(error == nil ? DS.ok : DS.ink3) }
                if let ipv6Switch {
                    Toggle("启用 IPv6", isOn: ipv6Switch).labelsHidden().toggleStyle(.switch).controlSize(.small).tint(DS.accent)
                        .disabled(switchingIPv6 || !canSwitchIPv6).help("允许 IPv6 解析和出站连接")
                }
            }
            Text(info?.ip ?? (disabled ? L("已关闭") : loading ? L("正在检测…") : L("未检测到地址")))
                .font(info == nil ? DS.label : family == .ipv6 ? DS.label.monospaced().weight(.semibold) : DS.heading.monospaced()).foregroundStyle(info == nil ? DS.ink3 : DS.ink)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true).help(error ?? "")
            if let info {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let flag = info.flag { Text(flag).font(DS.label) }
                    Text(info.location.ifEmpty("归属地暂不可用")).font(DS.small).foregroundStyle(DS.ink2)
                }
                if let isp = info.isp, !isp.isEmpty { Text(isp).font(DS.small).foregroundStyle(DS.ink3).textSelection(.enabled) }
            } else {
                Text(disabled ? "打开上方开关以检测 IPv6" : loading ? "正在获取出口地址与归属地" : missingLocalIPv6 ? "本机网络未分配 IPv6 地址" : "检测未完成，可点击刷新重试")
                    .font(DS.small).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
        .padding(.horizontal, 16).padding(.vertical, 12)
        .overlay(RoundedRectangle(cornerRadius: DS.smallRadius).strokeBorder(DS.stroke.opacity(0.7), lineWidth: 1))
    }
}

struct IPInfoCard: View {
    @EnvironmentObject var core: Core
    @State private var local: [LocalIPAddress] = []
    @State private var localLocations: [String: String] = [:]
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "globe").foregroundStyle(DS.accent).font(DS.heading)
                VStack(alignment: .leading, spacing: 3) {
                    Text("IP 与归属地").font(DS.heading)
                    Text(core.state == .running && core.currentPolicyReference != "DIRECT" ? "默认代理出口" : "当前网络出口").font(DS.caption).foregroundStyle(DS.ink3)
                }
                Spacer()
                Button("刷新", systemImage: "arrow.clockwise") {
                    local = LocalIPAddress.current()
                    Task { await core.refreshIPInfo(force: true) }
                }.glassButton().disabled(core.loadingIPInfo)
            }
            IPInfoContent(addresses: core.publicIPAddresses, errors: core.ipInfoErrors, loading: core.loadingIPFamilies, ipv6Enabled: core.summary.ipv6Enabled, local: local, localLocations: localLocations,
                          ipv6Switch: Binding(get: { core.summary.ipv6Enabled }, set: { enabled in
                              Task { if let error = await core.setIPv6(enabled) { core.lastActionError = error } }
                          }), switchingIPv6: core.settingIPv6, canSwitchIPv6: core.canChangeProfile && !core.updatingProxyChain,
                          direct: core.state != .running || core.currentPolicyReference == "DIRECT")
        }.card()
        .task(id: core.ipInfoRouteKey) { local = LocalIPAddress.current(); await core.refreshIPInfo() }
        .onChange(of: core.summary.ipv6Enabled) { _, _ in
            Task { await core.refreshIPInfo() }
        }
        .task(id: local.map(\.id).joined(separator: "|") + (Localization.isEnglish ? "en" : "zh-CN")) {
            localLocations = [:]
            let language = Localization.isEnglish ? "en" : "zh-CN"
            await withTaskGroup(of: (String, String).self) { tasks in
                for address in Set(local.filter(\.isPublic).map(\.address)) {
                    tasks.addTask {
                        do {
                            let url = URL(string: "https://ipwho.is/\(address)?fields=ip,success,country,country_code,region,city,connection.isp&lang=\(language)")!
                            let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 8))
                            guard (response as? HTTPURLResponse)?.statusCode == 200,
                                  var json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                                  json["success"] as? Bool == true, json["ip"] as? String == address else { throw URLError(.badServerResponse) }
                            json["isp"] = (json["connection"] as? [String: Any])?["isp"]
                            json["policy"] = "DIRECT"; json["provider"] = "ipwho.is"
                            let info = try JSONDecoder().decode(PublicIPInfo.self, from: JSONSerialization.data(withJSONObject: json))
                            let details = [info.location(english: language == "en"), info.isp ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
                            return (address, details.isEmpty ? L("归属地暂不可用") : details)
                        } catch { return (address, L("归属地暂不可用")) }
                    }
                }
                for await (address, details) in tasks {
                    guard !Task.isCancelled else { continue }
                    localLocations[address] = details
                }
            }
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                let next = LocalIPAddress.current()
                let changed = next != local
                local = next
                await core.refreshIPInfo(force: changed)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            let next = LocalIPAddress.current(), changed = next != local
            local = next
            Task { await core.refreshIPInfo(force: changed) }
        }
    }
}
