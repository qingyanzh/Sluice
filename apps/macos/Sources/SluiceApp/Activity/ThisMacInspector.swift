import SluiceMenuKit
import SwiftUI

struct ThisMacInspector: View {
    @Environment(Core.self) private var core
    @ObservedObject private var guardState = EgressGuardState.shared
    let stats: TrafficStats?
    @Binding var pane: Pane?

    var body: some View {
        Section {
            InspectorHeader(symbol: "laptopcomputer", title: L("这台 Mac"), detail: "")
        }
        // K2 while the core runs: read on showing, then every 10 s while the window shows; the
        // task ends with this inspector (the page hidden, another selection). On the header,
        // which is always drawn: the DNS group itself is empty until the first read.
        .task(id: "\(core.state == .running)\(core.controlGeneration)") {
            while !Task.isCancelled, core.state == .running {
                if core.windowVisible { await core.refreshDNSPrivacy() }
                try? await Task.sleep(for: .seconds(10))
            }
        }
        routeSection
        PublicExitSection(title: L("公网出口"), v4: core.publicIPAddresses[.ipv4], v6: core.publicIPAddresses[.ipv6],
                          unchecked: core.networkVerdict.conclusion == .exitFailed ? L("节点不可达，未检测") : nil,
                          v4Error: core.ipInfoErrors[.ipv4], v6Error: core.summary.ipv6Enabled ? core.ipInfoErrors[.ipv6] : L("配置已关闭 IPv6"),
                          at: core.ipInfoLoadedAt[.ipv4], loading: core.loadingIPInfo) {
            Task { await core.refreshIPInfo(force: true) }
        }
        // Looked up again when the route, the IPv6 setting or this Mac's own addresses change: only
        // on showing, the address of the node left behind stayed. The task ends with
        // this inspector; `refreshIPInfo` asks the network only when its answer is due.
        .task(id: "\(core.ipInfoRouteKey)\(core.summary.ipv6Enabled)") {
            var local = core.localAddresses()
            await core.refreshIPInfo()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard core.windowVisible else { continue }
                let now = core.localAddresses()
                await core.refreshIPInfo(force: now != local)
                local = now
            }
        }
        localNetworkSection
        takeoverSection
        DNSPrivacySection(fakeIPRange: core.summary.fakeIPRange)
        ServicesSection()
        // No 配置 group: the profile is the sidebar's 配置 row and its page (one fact once).
    }

    /// This Mac's own network, here with the rest of “这台 Mac” (12-18: a card of its own on the
    /// page said the same kind of facts as this inspector, in two places). Addresses in the body
    /// face with even digits, not the code face (visual direction 6).
    @State private var local: [LocalIPAddress]?
    /// The verdict's colour only when the network is not fine.
    static func tone(_ severity: NetworkVerdictPresentation.Severity) -> Color {
        switch severity {
        case .normal, .confirming: DS.ink2
        case .waiting: Verdict.attention.color
        case .exitProblem: Verdict.problem.color
        }
    }
    /// "HTTP 6152 · SOCKS 6153": the listeners' ports.
    static func ports(_ summary: ConfigSummary) -> String? {
        func port(_ listen: String) -> String { listen.split(separator: ":").last.map(String.init) ?? listen }
        let parts = [summary.httpListen.map { "HTTP " + port($0) }, summary.socksListen.map { "SOCKS " + port($0) }].compactMap { $0 }
        return parts.isEmpty ? nil : readingLine(parts)
    }
    @ViewBuilder private var localNetworkSection: some View {
        let local = local ?? []
        let v4 = local.first { $0.family == .ipv4 }
        let v6 = local.first { $0.family == .ipv6 }
        Section(L("本机网络")) {
            LabeledContent(L("网络")) {
                Text(verbatim: core.networkVerdict.title).foregroundStyle(Self.tone(core.networkVerdict.severity))
            }
            LabeledContent(L("接口"), value: v4?.displayName ?? DisplayFormat.none)
            LabeledContent(L("本机 IPv4")) { Text(verbatim: v4?.address ?? DisplayFormat.none).monospacedDigit().textSelection(.enabled) }
            LabeledContent(L("本机 IPv6")) {
                Text(verbatim: v6?.address ?? L("无")).monospacedDigit().lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            if let ports = Self.ports(core.summary) {
                LabeledContent(L("代理端口")) { Text(verbatim: ports).monospacedDigit() }
            }
        }
        // Addresses change only with the network: read on showing and every half minute.
        .task {
            while !Task.isCancelled {
                self.local = core.localAddresses()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    @ViewBuilder private var routeSection: some View {
        let running = core.state == .running
        let policy = core.currentPolicyReference
        let latency = core.networkLatency
        Section(L("默认线路")) {
            LabeledContent(L("出站模式"), value: running ? OutboundMode(rawValue: core.mode).map { L($0.title) } ?? core.mode : L("未运行"))
            if running, !policy.isEmpty, policy != "DIRECT" {
                // A route that ends direct has no node to measure: no latency, no verdict dot.
                let latency = core.defaultRouteEndsDirect ? nil : latency
                let kind = core.groupFacts(named: policy)?.kind
                LabeledContent(L("策略组"), value: [subscriptionNodeLabel(policy), kind].compactMap { $0 }.joined(separator: " · "))
                LabeledContent(Localization.isEnglish ? "Node" : "节点") {
                    HStack(spacing: 4) {
                        if let verdict = Verdict.latency(latency)?.verdict { Circle().fill(verdict.latencyFill).frame(width: 6, height: 6) }
                        // The reading as everywhere (`LatencyReading`): "香港 01 · 82 ms", "香港 01 · 失败".
                        Text(verbatim: core.activityExit + (latency.map { " · " + LatencyReading(milliseconds: $0).text } ?? ""))
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                // K1 under the node, by the group's entry (the core resolves it to the node in use);
                // none where the route ends direct.
                if !core.defaultRouteEndsDirect, let quality = stats?.quality?[policy] ?? stats?.quality?[core.currentOutboundReference] {
                    ConnectionQualityRow(reading: ConnectionQualityReading(quality: quality, judged: core.networkVerdict.networkWorks))
                }
            }
        }
    }

    /// The running core's version and start, read when the core starts running here.
    @State private var coreRun: (version: String, started: Date)?

    @ViewBuilder private var takeoverSection: some View {
        let takeover = core.takeoverDescription
        Section(L("接管")) {
            // No method or coverage: the page's lead says both, on or off (one fact once).
            let _ = takeover
            // A state, not the button "关闭" (Close): 开启 / 未开启 read On / Off.
            LabeledContent(L("断网保护"), value: guardState.killSwitchOn ? L("开启") : L("未开启"))
            // The running core's version and how long it has run (`GET /v1/status`, the inspector of 无 selection).
            if let run = coreRun {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    LabeledContent(L("内核")) {
                        Text(verbatim: String(format: L("%@ · 已运行 %@"), run.version,
                                              DisplayFormat.remaining(context.date.timeIntervalSince(run.started))))
                            .monospacedDigit()
                    }
                }
            }
        }
        .task(id: core.state) {
            guard core.state == .running, let api = core.api, let status = try? await api.status(),
                  let version = status.version, let started = status.startedMs else { coreRun = nil; return }
            coreRun = (version, Date(timeIntervalSince1970: Double(started) / 1000))
        }
    }
}

/// An exit's addresses with where they are and whose network: IPv4, IPv6, place, provider,
/// when checked, and 重新检测 in the header.
struct PublicExitSection: View {
    @PrivacySetting private var privacy
    let title: String
    let v4: PublicIPInfo?
    let v6: PublicIPInfo?
    var fallback: [String] = []
    /// Where `fallback` came from (“出口守护的检测”) and when it was checked, said in the 来源 and
    /// 检测于 rows for the family it stands in for.
    var fallbackSource: String? = nil
    var fallbackAt: Date? = nil
    /// Why nothing was looked up ("节点不可达，未检测"): said under each address instead of an error.
    var unchecked: String?
    let v4Error: String?
    let v6Error: String?
    let at: Date?
    let loading: Bool
    let refresh: () -> Void

    var body: some View {
        let info = v4 ?? v6
        let v4Address = v4?.ip ?? fallback.first { !$0.contains(":") }
        let v6Address = v6?.ip ?? fallback.first { $0.contains(":") }
        Section {
            address("IPv4", v4Address, error: v4Error)
            address("IPv6", v6Address, error: v6Error)
            // Two checks can read an exit (12-12 同源 audit): which one each family's address is.
            let told = Self.provenance(looked: (v4 != nil, v6 != nil),
                                       fell: (v4 == nil && v4Address != nil, v6 == nil && v6Address != nil),
                                       fallbackSource: fallbackSource, at: at, fallbackAt: fallbackAt)
            if let source = told.source { LabeledContent(L("来源"), value: source) }
            if let info {
                let place = [info.flag, info.location].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
                if !place.isEmpty { LabeledContent(L("位置"), value: place) }
                if let isp = info.isp, !isp.isEmpty { LabeledContent(L("运营商"), value: isp) }
            }
            // “检测于 正在检测” read badly: the row names the state while a check runs.
            LabeledContent(L(loading ? "检测" : "检测于")) {
                Text(verbatim: loading ? L("正在检测…") : told.checked ?? DisplayFormat.none).monospacedDigit()
            }
        } header: {
            HStack {
                Text(verbatim: title)
                Spacer()
                PrivacyEyeButton(kind: .exitIP)
                Button(L("重新检测"), action: refresh).controlSize(.small).disabled(loading)
            }
        }
    }

    /// Where the addresses came from and when they were checked, decided per family: this
    /// section's own exit check (“出口检测”) or the check that stands in for it (`fallback`,
    /// its own time). One source reads once; two read “IPv4 出口检测 · IPv6 出口守护的检测”.
    static func provenance(looked: (v4: Bool, v6: Bool), fell: (v4: Bool, v6: Bool), fallbackSource: String?,
                           at: Date?, fallbackAt: Date?) -> (source: String?, checked: String?) {
        func family(_ looked: Bool, _ fell: Bool) -> (source: String, at: Date?)? {
            looked ? (L("出口检测"), at) : fell ? fallbackSource.map { ($0, fallbackAt) } : nil
        }
        let told = [("IPv4", family(looked.v4, fell.v4)), ("IPv6", family(looked.v6, fell.v6))]
            .compactMap { name, read in read.map { (name: name, source: $0.source, at: $0.at) } }
        guard let first = told.first else { return (nil, at.map { DisplayFormat.moment($0) }) }
        if told.allSatisfy({ $0.source == first.source }) { return (first.source, first.at.map { DisplayFormat.moment($0) }) }
        return (told.map { "\($0.name) \($0.source)" }.joined(separator: " · "),
                told.map { "\($0.name) \($0.at.map { DisplayFormat.moment($0) } ?? DisplayFormat.none)" }.joined(separator: " · "))
    }

    @ViewBuilder private func address(_ name: String, _ ip: String?, error: String?) -> some View {
        LabeledContent {
            if let ip {
                HStack(spacing: 4) {
                    // Masked while 出口 IP is hidden; the copy then is off and says so (`PrivacyDisplay`).
                    Text(verbatim: privacy.exitIP(ip)).monospacedDigit().lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    PrivacyCopyControl(kind: .exitIP, value: ip) { Image(systemName: "doc.on.doc").font(DS.footnote) }
                        .buttonStyle(.borderless).foregroundStyle(DS.ink2)
                        .actionHelp("拷贝", detail: privacy.exitIP(ip))
                }
            } else {
                // A failed check is no reading ("—"), its reason under the name, not "无".
                Text(verbatim: loading ? L("正在检测") : DisplayFormat.none).foregroundStyle(DS.ink2).appHelp(error ?? "")
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                if ip == nil, !loading, let reason = unchecked ?? error.map(CoreErrorSummary.text) {
                    Text(verbatim: reason).font(DS.footnote).foregroundStyle(DS.ink2)
                }
            }
        }
    }
}

// MARK: An exit
