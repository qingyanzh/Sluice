import SluiceMenuKit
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

/// Pure content shared by the live homepage and layout regression checks.
struct IPInfoContent: View {
    let addresses: [IPFamily: PublicIPInfo]
    let errors: [IPFamily: String]
    let loading: Set<IPFamily>
    let ipv6Enabled: Bool
    let local: [LocalIPAddress]
    var direct = false
    /// The interfaces; left out where the route above already names the only one.
    var showsLocal = true
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            IPFamilyLayout { tiles }
            if showsLocal { localSection }
        }
    }

    private var localSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider().overlay(DS.ink3.opacity(0.08))
            VStack(alignment: .leading, spacing: DS.gap) {
                Text("本机网络").font(DS.bodyStrong).foregroundStyle(DS.ink2)
                VStack(alignment: .leading, spacing: DS.gap) {
                    ForEach(interfaceNames, id: \.self) { name in
                        let items = local.filter { $0.interface == name }
                        if let first = items.first {
                            HStack(alignment: .top, spacing: 12) {
                                Label(first.displayName, systemImage: first.interfaceSymbol).font(DS.body).foregroundStyle(DS.ink2)
                                    .appHelp(L("网络接口：\(name)")).frame(minWidth: 80, alignment: .leading)
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(items) { item in
                                        HStack(alignment: .firstTextBaseline, spacing: DS.gap) {
                                            Text(item.family.title).font(DS.footnote).foregroundStyle(DS.ink3).frame(width: 38, alignment: .leading)
                                            Text(item.address).font(DS.codeStrong).foregroundStyle(DS.ink2).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if local.isEmpty { Text("未找到活动网卡地址").font(DS.body).foregroundStyle(DS.ink3) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
    private var interfaceNames: [String] { Array(Swift.Set<String>(local.map { $0.interface })).sorted() }
    private var tiles: some View {
        ForEach(IPFamily.allCases) { family in
            IPAddressTile(family: family, info: addresses[family], error: errors[family], loading: loading.contains(family), disabled: family == .ipv6 && !ipv6Enabled, missingLocalIPv6: direct && family == .ipv6 && !local.contains { $0.family == .ipv6 })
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
    var missingLocalIPv6: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(family.title).font(DS.bodyStrong).foregroundStyle(DS.ink)
                Spacer(minLength: 8)
                if loading { ProgressView().controlSize(.small) }
                else if info != nil { Label(error == nil ? "已连接" : "上次结果", systemImage: error == nil ? "checkmark.circle.fill" : "clock").font(DS.footnote).foregroundStyle(error == nil ? DS.ok : DS.ink3) }
            }
            Text(info?.ip ?? (disabled ? L("已关闭") : loading ? L("正在检测…") : L("未检测到地址")))
                .font(info == nil ? DS.body : DS.bodyStrong.monospaced()).foregroundStyle(info == nil ? DS.ink3 : DS.ink)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true).appHelp(error ?? "")
            if let info {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let flag = info.flag { Text(flag).font(DS.body) }
                    Text(info.location.ifEmpty("归属地暂不可用")).font(DS.body).foregroundStyle(DS.ink2)
                }
                if let isp = info.isp, !isp.isEmpty { Text(isp).font(DS.body).foregroundStyle(DS.ink3).textSelection(.enabled) }
            } else {
                Text(disabled ? "当前配置关闭了 IPv6（[General] ipv6）" : loading ? "正在获取出口地址与归属地" : missingLocalIPv6 ? "本机网络未分配 IPv6 地址" : "检测未完成，可点击刷新重试")
                    .font(DS.body).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(.vertical, 4)
        // Side by side, both take the taller one's height. No frame of their own: they sit inside
        // the route card, one surface per block (design-system.md 4.7).
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The activity page's default route and exit (`design-system.md` 9.4): the route as one row
/// (outbound mode › group › node, the node's measurement under it), the IPv4 and IPv6 exits,
/// and what the takeover covers. One 重新检测 for the whole page; nothing folded away.
struct ExitRouteCard: View {
    @Environment(\.pageActive) private var pageActive
    @Environment(Core.self) var core
    @Binding var pane: Pane?
    @State private var local: [LocalIPAddress] = []

    init(pane: Binding<Pane?>) {
        _pane = pane
    }

    private var direct: Bool { core.state != .running || core.currentPolicyReference == "DIRECT" }
    /// The exit lookup leaves without a node: Sluice not running, or the route ending in DIRECT
    /// (a group set to it, too), so a failure is the direct path's and is worded so.
    private var exitDirect: Bool { direct || core.defaultRouteEndsDirect }

    private var running: Bool { core.state == .running }
    private var mode: OutboundMode? { OutboundMode(rawValue: core.mode) }

    /// The route the default traffic takes (FINAL): the outbound mode, the group, the node with
    /// its last measurement. Services that rules send elsewhere have their own rows below.
    /// The network's state comes only from the verdict (`network`): while layers 1–3 are down
    /// the route still shows (it is the configured intent, not a measurement) but the node's
    /// line is empty, the conclusion having said why once (user 2026-12-06); a broken exit marks
    /// the node red with the core's reason.
    private func steps(_ network: NetworkVerdictPresentation) -> [RouteStep] {
        var steps = [RouteStep(label: L("出站模式"), value: running ? (mode?.title ?? core.mode) : L("未运行"),
                               icon: mode?.icon ?? "arrow.triangle.branch", dimmed: !running) { pane = .policy }]
        guard running, !direct else { return steps }
        let policy = core.currentPolicyReference
        let node = core.currentOutboundReference
        if policy != node {
            let kind = core.policyGroups.first { $0.group == policy }.map { L(PolicyGroupKind.label($0.type)) }
            steps.append(RouteStep(label: L("策略组"), value: subscriptionNodeLabel(policy), detail: kind,
                                   icon: "square.stack") { pane = .policy })
        }
        let latency = core.networkLatency
        var judged = Verdict.latency(latency)?.verdict
        var detail: String? = L("未测速")
        if core.defaultRouteEndsDirect {
            // DIRECT is a policy action, not a node (6.4): no latency judged, no colour.
            detail = nil; judged = nil
        } else if network.networkDown {
            // Below the node the network is down: no measurement says anything about the node.
            detail = nil; judged = nil
        } else if network.severity == .confirming {
            // 9.4 确认中: the last reading stays, unjudged, marked 检测中.
            if let latency, latency >= 0 { detail = String(format: L("测速 %lld ms · %@"), latency, L("检测中")) }
            else { detail = L("检测中") }
            judged = nil
        } else if network.severity == .exitProblem {
            // The conclusion names the exit's failure; the node's link says only its reason.
            detail = network.exitReason ?? network.title; judged = .problem
        } else if let word = Verdict.latency(latency)?.word {
            // "测速 120 ms · 正常"; a timeout has no figure, only its word: "测速超时".
            if let latency, latency >= 0 { detail = String(format: L("测速 %lld ms · %@"), latency, word) }
            else { detail = String(format: L("测速%@"), word) }
        }
        steps.append(RouteStep(label: L("节点"), value: core.activityExit, detail: detail,
                               icon: "server.rack", open: { pane = .policy }, verdict: judged))
        return steps
    }

    /// The section's name says what the route stands for (9.4): in rule mode only the traffic
    /// no other rule matched.
    private var title: String {
        switch mode {
        case .global: L("全局线路与出口")
        case .direct: L("直连出口")
        default: L("默认线路与出口")
        }
    }

    var body: some View {
        let takeover = core.takeoverDescription
        let network = core.networkVerdict
        Section {
            routeRow(steps(network))
            addressRow(.ipv4, network)
            if core.summary.ipv6Enabled { addressRow(.ipv6, network) }
            if running && takeover.on {
                // The way traffic is taken over as the value, what it covers under the name, the
                // way the address rows read: the coverage sentence is the row's point and must not
                // be cut to make room for the button (12-08, narrow window).
                LabeledContent {
                    HStack(spacing: 8) {
                        Text(takeover.title).font(DS.body).foregroundStyle(DS.ink2)
                        if !core.displayedEnhancedModeOn {
                            Button("改用增强模式") { core.requestEnhancedMode(true) }.glassButton().disabled(!core.canRequestTakeover)
                        }
                    }
                } label: {
                    Text("接管范围")
                    Text(core.displayedEnhancedModeOn ? L("接管全部流量") : L("只接管读取系统代理的应用，UDP 不经 Sluice"))
                }
            }
        } header: {
            FormSectionTitle(text: title, icon: "point.topleft.down.to.point.bottomright.curvepath", tint: DS.Hue.sapphire.color) {
                Button("重新检测") { refresh() }
                    .glassButton()
                    .actionHelp("重新检测", detail: "重新查询线路与出口 IP")
                    .disabled(core.loadingIPInfo)
            }
        }
        .task(id: "\(pageActive)|\(core.ipInfoRouteKey)") {
            guard pageActive else { return }
            local = core.localAddresses()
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
                let next = core.localAddresses()
                let changed = next != local
                local = next
                await core.refreshIPInfo(force: changed)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard pageActive else { return }
            let next = core.localAddresses(), changed = next != local
            local = next
            Task { await core.refreshIPInfo(force: changed) }
        }
    }

    /// The route as one form row (9.4): the outbound mode › the group › the node, the node's last
    /// measurement under it; only a judged exception colours its value. The row opens the
    /// policy page, where each link is set.
    @ViewBuilder private func routeRow(_ steps: [RouteStep]) -> some View {
        Button { pane = .policy } label: {
            LabeledContent {
                HStack(spacing: 8) {
                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(spacing: 4) {
                            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                                if index > 0 {
                                    Image(systemName: "chevron.forward").font(DS.footnote.weight(.semibold)).foregroundStyle(DS.ink3)
                                }
                                Text(step.value).font(DS.body).lineLimit(1)
                                    .foregroundStyle(step.dimmed ? DS.ink3 : step.verdict == .problem || step.verdict == .attention ? step.verdict!.color : DS.ink)
                            }
                        }
                        if let detail = steps.last?.detail, steps.count > 1 {
                            Text(detail).font(DS.footnote).foregroundStyle(DS.ink2)
                        }
                    }
                    Image(systemName: "chevron.right").font(DS.footnote.weight(.semibold)).foregroundStyle(DS.ink3)
                }
            } label: {
                Text("线路")
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(steps.map { "\($0.label)：\($0.value)" }.joined(separator: "\n"))
    }

    /// An exit address (9.4): the address in code type, selectable, copy on the right; its place
    /// and provider under the name; how old the reading is. While a new check runs the old value
    /// stays, dimmed, so nothing jumps. The name is only the field's; a state goes under it
    /// (“未经 Sluice”, why there is no address). While layers 1–3 are down there is no exit: only
    /// “—”, the conclusion having said why once (9.4). Behind a broken exit node the address is
    /// not checked: “—” and “节点不可达，未检测”.
    @ViewBuilder private func addressRow(_ family: IPFamily, _ network: NetworkVerdictPresentation) -> some View {
        let down = network.networkDown, unreachable = network.severity == .exitProblem
        let info = down || unreachable ? nil : core.publicIPAddresses[family]
        // While the running core is still confirming the network (9.4 确认中; a stopped core gives
        // no verdict, which also reads as unconfirmed, and its direct lookup stands) the last reading stays,
        // dimmed, marked 检测中, as during a lookup.
        let checking = !down && !unreachable && (core.loadingIPFamilies.contains(family) || running && network.severity == .confirming)
        let failure = core.ipInfoErrors[family]
        let name = family == .ipv4 ? L("IPv4 出口") : L("IPv6 出口")
        LabeledContent {
            HStack(spacing: 8) {
                if let info {
                    // An old reading while a new one is taken: the hint colour, not transparency (6.2).
                    Text(info.ip).font(DS.code).foregroundStyle(checking ? DS.ink3 : DS.ink).textSelection(.enabled)
                    Button { copyText(info.ip) } label: { Image(systemName: "doc.on.doc").font(DS.footnote).foregroundStyle(DS.ink2) }
                        .buttonStyle(InlineIconStyle()).actionHelp("拷贝", detail: info.ip)
                } else {
                    Text(verbatim: "—").font(DS.body).foregroundStyle(DS.ink2)
                }
                // 检测中 in one place and one style, with or without an old reading.
                if checking {
                    Text("检测中").font(DS.footnote).foregroundStyle(DS.ink3)
                } else if info != nil, let at = core.ipInfoLoadedAt[family] {
                    // A past moment as a time, never a ticking “3 分钟前” (6.7).
                    Text(DisplayFormat.moment(at)).font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink3)
                        .help(DisplayFormat.dateTime(at))
                }
            }
        } label: {
            Text(name)
            if down {
                EmptyView()
            } else if unreachable {
                Text("节点不可达，未检测")
            } else if let info {
                let place = [info.flag, info.location].compactMap { $0 }.joined(separator: " ")
                // Sluice not running: the Mac's own exit, and the line says so (9.4).
                Text(([running ? nil : L("未经 Sluice"), place, info.isp] as [String?]).compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
            } else if let failure, !checking {
                Text(Self.lookupFailure(failure, direct: exitDirect)).help(failure)
            }
        }
    }

    /// Why an exit has no address, with its subject (9.4: “—” and a reason, never a bare
    /// “操作未完成”). Through a node the cause is the node, judged once in the route; direct, the
    /// explained reason when there is one, never the core's raw line (that stays in the help).
    static func lookupFailure(_ failure: String, direct: Bool) -> String {
        guard direct else { return L("经节点检测失败") }
        let explained = NoticeCatalog.explain(failure)
        guard explained.code != .failed else { return L("直连检测失败") }
        let reason = explained.title.trimmingCharacters(in: CharacterSet(charactersIn: "。."))
        return String(format: L("直连检测失败：%@"), reason)
    }

    private func refresh() {
        local = core.localAddresses()
        Task { await core.refreshIPInfo(force: true) }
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
