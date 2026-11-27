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
    let regionCode: String?
    let city: String?
    let isp: String?
    let policy: String
    let provider: String
    var translatedRegion: String? = nil
    enum CodingKeys: String, CodingKey { case ip, country, region, city, isp, policy, provider; case countryCode = "country_code"; case regionCode = "region_code" }
    var location: String { location(english: Localization.isEnglish) }
    /// Chinese mode keeps province and city for China (HK/MO/TW included). Elsewhere ipwho.is
    /// city names are often missing, traditional or English, so only the state/province is shown,
    /// and only when it has a Chinese name. City-states show the country alone.
    func location(english: Bool) -> String {
        let code = isTaiwan ? "TW" : countryCode?.uppercased() ?? ""
        let countryName = code.isEmpty ? country : localizedCountry(code, english: english) ?? country
        let places: [String?]
        if english || Self.chinaCodes.contains(code) { places = [region, city] }
        else if Self.cityStates.contains(code) { places = [] }
        else {
            let name = chineseRegion(countryCode: code)
            places = [name.flatMap { Self.hasHan($0) ? $0 : nil }]
        }
        var seen = Set<String>()
        return ([countryName] + places).compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .map { english ? $0 : Self.simplified($0) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: " · ")
    }
    var flag: String? {
        let code = isTaiwan ? "CN" : countryCode?.uppercased()
        guard let code, code.count == 2,
              code.unicodeScalars.allSatisfy({ (65...90).contains($0.value) }),
              Self.supportedCountryCodes.contains(code) else { return nil }
        return String(String.UnicodeScalarView(code.unicodeScalars.compactMap { UnicodeScalar(127397 + $0.value) }))
    }

    private var isTaiwan: Bool {
        countryCode?.uppercased() == "TW" || country?.localizedCaseInsensitiveContains("taiwan") == true
            || country?.contains("台湾") == true || country?.contains("臺灣") == true
    }

    private static let chinaCodes: Set<String> = ["CN", "HK", "MO", "TW"]
    private static let cityStates: Set<String> = ["SG", "MC", "VA"]

    /// ipwho.is mixes traditional and Japanese forms into zh-CN names (昆士蘭州, 聖荷西, 東京都).
    static func simplified(_ text: String) -> String {
        // ICU's default mapping turns 大阪 into 大坂. 阪 is part of the proper name,
        // so exclude it from conversion while still simplifying the remaining characters.
        text.applyingTransform(StringTransform("[^阪] Hant-Hans"), reverse: false) ?? text
    }

    private func chineseRegion(countryCode: String) -> String? {
        if let name = standardRegion(countryCode: countryCode) { return Self.simplified(name) }
        if let translatedRegion { return translatedRegion }
        // Compatibility with older cores and providers that omit the subdivision code.
        guard let region else { return nil }
        let name = Self.simplified(region.trimmingCharacters(in: .whitespacesAndNewlines))
        guard countryCode == "US" else { return name }
        let state = name.hasSuffix("州") ? String(name.dropLast()) : name
        return Self.usRegionAliases[state] ?? name
    }

    private func standardRegion(countryCode: String) -> String? {
        if countryCode.count == 2, let regionCode {
            let code = regionCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            // Accept both MA and US-MA. A qualified code for a different country must not match.
            let key = code.contains("-") ? code : "\(countryCode)-\(code)"
            if key.hasPrefix(countryCode + "-"), let name = IPRegionNames.chinese[key] {
                return name
            }
        }
        return nil
    }

    var regionTranslationRequest: IPRegionTranslationRequest? {
        let code = countryCode?.uppercased() ?? ""
        guard Self.supportedCountryCodes.contains(code), !Self.chinaCodes.contains(code), !Self.cityStates.contains(code),
              standardRegion(countryCode: code) == nil, translatedRegion == nil,
              let region = region?.trimmingCharacters(in: .whitespacesAndNewlines), !region.isEmpty,
              !Self.hasHan(region), let countryName = localizedCountry(code, english: true) else { return nil }
        return IPRegionTranslationRequest(countryCode: code, countryName: countryName, regionCode: regionCode, region: region)
    }

    // Character conversion cannot resolve regional translations such as 麻薩諸塞 → 马萨诸塞.
    // Scope aliases to US states and match the whole name, never country/city substrings.
    // Mainland names: https://www.fmprc.gov.cn/gjhdq_676201/gj_676203/bmz_679954/1206_680528/1206x0_680530/
    private static let usRegionAliases = [
        "麻萨诸塞": "马萨诸塞州", "康乃狄克": "康涅狄格州", "爱荷华": "艾奥瓦州",
        "乔治亚": "佐治亚州", "德克萨斯": "得克萨斯州", "罗德岛": "罗得岛州",
        "维吉尼亚": "弗吉尼亚州", "西维吉尼亚": "西弗吉尼亚州", "威斯康辛": "威斯康星州",
        "奥克拉荷马": "俄克拉何马州",
    ]

    private static func hasHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
    }

    private static let supportedCountryCodes = Set(Locale.Region.isoRegions.map(\.identifier)).union(["TW", "XK"])

    private func localizedCountry(_ code: String, english: Bool) -> String? {
        if code == "TW" { return english ? "Taiwan" : "中国台湾" }
        return Locale(identifier: english ? "en" : "zh_Hans").localizedString(forRegionCode: code)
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

/// Pure content shared by the live homepage and layout regression checks: an inset list, one
/// two-line row per address family (the address, then where it is and who runs it), then this
/// Mac's own addresses.
struct IPInfoContent: View {
    let addresses: [IPFamily: PublicIPInfo]
    let errors: [IPFamily: String]
    let loading: Set<IPFamily>
    let ipv6Enabled: Bool
    let local: [LocalIPAddress]
    var direct = false
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(IPFamily.allCases) { family in
                IPAddressRow(family: family, info: addresses[family], error: errors[family], loading: loading.contains(family),
                             disabled: family == .ipv6 && !ipv6Enabled,
                             missingLocalIPv6: direct && family == .ipv6 && !local.contains { $0.family == .ipv6 })
                Rectangle().fill(DS.hairline).frame(height: 1).padding(.leading, 56)
            }
            localRow
        }
        .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
    }

    private var interfaceNames: [String] { Array(Swift.Set<String>(local.map { $0.interface })).sorted() }

    private var localRow: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: local.first?.interfaceSymbol ?? "network").font(DS.label).foregroundStyle(DS.ink3)
                .frame(width: 32, alignment: .center).padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(local.first.map { L("本机 · \($0.displayName)") } ?? L("本机")).font(DS.labelStrong)
                if local.isEmpty {
                    Text("未找到活动网卡地址").font(DS.small).foregroundStyle(DS.ink3)
                }
                ForEach(interfaceNames, id: \.self) { name in
                    ForEach(local.filter { $0.interface == name }) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(item.family.title).font(DS.caption).foregroundStyle(DS.ink3).frame(width: 34, alignment: .leading)
                            Text(item.address).font(DS.code).foregroundStyle(DS.ink2).textSelection(.enabled)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .appHelp(L("网络接口：\(name)"))
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
    }
}

/// One address family: a family badge, the address and its state on the first line, where it is
/// and who runs it on the second. Loading, switched off and failed say so in the same place.
private struct IPAddressRow: View {
    let family: IPFamily
    let info: PublicIPInfo?
    let error: String?
    let loading: Bool
    let disabled: Bool
    var missingLocalIPv6: Bool
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(family == .ipv4 ? "v4" : "v6").font(DS.captionStrong).foregroundStyle(info == nil ? DS.ink3 : DS.accent)
                .frame(width: 32, height: 22)
                .background(RoundedRectangle(cornerRadius: DS.controlRadius - 4, style: .continuous).fill((info == nil ? DS.ink3 : DS.accent).opacity(0.1)))
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(info?.ip ?? (disabled ? L("已关闭") : loading ? L("正在检测…") : L("未检测到地址")))
                        .font(info == nil ? DS.label : DS.codeStrong).foregroundStyle(info == nil ? DS.ink3 : DS.ink)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled).appHelp(error ?? "")
                    Spacer(minLength: 8)
                    state
                }
                if let info {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if let flag = info.flag { Text(flag).font(DS.small) }
                        Text(info.location.ifEmpty("归属地暂不可用")).font(DS.small).foregroundStyle(DS.ink2).lineLimit(1)
                        if let isp = info.isp, !isp.isEmpty {
                            Text("· \(isp)").font(DS.small).foregroundStyle(DS.ink3).lineLimit(1).truncationMode(.tail).textSelection(.enabled)
                        }
                    }
                } else {
                    Text(disabled ? "当前配置关闭了 IPv6（[General] ipv6）" : loading ? "正在获取出口地址与归属地" : missingLocalIPv6 ? "本机网络未分配 IPv6 地址" : "检测未完成，可点击刷新重试")
                        .font(DS.small).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var state: some View {
        if loading { ProgressView().controlSize(.small) }
        else if info != nil {
            Image(systemName: error == nil ? "checkmark.circle.fill" : "clock").font(DS.small).foregroundStyle(error == nil ? DS.ok : DS.ink3)
                .appHelp(error == nil ? L("已连接") : L("上次结果"))
        }
    }
}

struct IPInfoCard: View {
    @Environment(\.pageActive) private var pageActive
    @EnvironmentObject var core: Core
    @State private var local: [LocalIPAddress] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                CardTitle(text: "出口 IP", icon: "globe", tint: DS.Hue.sapphire.color)
                Text(core.state == .running && core.currentPolicyReference != "DIRECT" ? "默认代理出口" : "当前网络出口").font(DS.caption).foregroundStyle(DS.ink3)
                Spacer()
                Button {
                    local = LocalIPAddress.current()
                    Task { await core.refreshIPInfo(force: true) }
                } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(RoundIconStyle())
                    .actionHelp("刷新", detail: "重新检测出口地址与归属地")
                    .disabled(core.loadingIPInfo)
            }
            IPInfoContent(addresses: core.publicIPAddresses, errors: core.ipInfoErrors, loading: core.loadingIPFamilies, ipv6Enabled: core.summary.ipv6Enabled, local: local,
                          direct: core.state != .running || core.currentPolicyReference == "DIRECT")
        }.card()
        .task(id: "\(pageActive)|\(core.ipInfoRouteKey)") {
            guard pageActive else { return }
            local = LocalIPAddress.current()
            await core.refreshIPInfo()
        }
        .onChange(of: core.summary.ipv6Enabled) { _, _ in
            guard pageActive else { return }
            Task { await core.refreshIPInfo() }
        }
        .task(id: pageActive) {
            guard pageActive else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                let next = LocalIPAddress.current()
                let changed = next != local
                local = next
                await core.refreshIPInfo(force: changed)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard pageActive else { return }
            let next = LocalIPAddress.current(), changed = next != local
            local = next
            Task { await core.refreshIPInfo(force: changed) }
        }
    }
}


/// Runs an IP lookup with an upper bound, so a route that never answers (no IPv6 behind the
/// node) ends as an error the card can show instead of an endless 正在检测.
enum IPLookupDeadline {
    struct TimedOut: LocalizedError { var errorDescription: String? { L("检测超时：当前出口可能不支持这个地址类型") } }
    static func run<T: Sendable>(seconds: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask { try await Task.sleep(for: .seconds(seconds)); throw TimedOut() }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw TimedOut() }
            return first
        }
    }
}
