import SluiceMenuKit
import SwiftUI

/// What the activity page's inspector shows: the page sets it, the one
/// inspector view reads it, so the column's view is never swapped (its width stays put). The
/// model is the one the exit flow drew: worked out once per refresh, not again here.
@Observable @MainActor final class ActivityInspection {
    var selection: ActivitySelection?
    private(set) var model = ExitFlowModel()
    /// Exits drawn lately: a selected exit that has left the cards keeps its inspector.
    private(set) var known: [String: ExitFlowModel.Exit] = [:]
    /// The status band's failing targets, held as rows (`ActivityFacts.FailingHold`), read on
    /// the same second as the flow.
    private(set) var failing = ActivityFacts.FailingHold.Shown()
    /// Whether any exit guard is set up, from the same read as the flow: the hint under the flow
    /// shows without one. Nil until the first read (or the guard's state given at creation), so
    /// the hint never shows for a moment on a page that has a guard.
    private(set) var guarded: Bool?
    /// The monotonic clock the failing rows are held on (tests give their own).
    @ObservationIgnored var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    @ObservationIgnored private var tracker = ExitFlowTracker()
    @ObservationIgnored private var failingHold = ActivityFacts.FailingHold()
    /// What the person chose to show. Kept here, not read from the page's view: the loop that
    /// updates every second runs in a task that captured the view as it was when the page
    /// appeared, and read the choices of that moment (a new choice lasted one second).
    @ObservationIgnored var display = (mode: ExitFlowModel.Mode.automatic, pinned: Set<String>(), hidden: Set<String>())

    /// `guarded`: whether a guard is set up, when known as the page is made (the guard's state).
    init(guarded: Bool? = nil) { self.guarded = guarded }

    /// The page went out of sight (see `ExitFlowTracker.pause`).
    func pause() { tracker.pause() }

    /// The core started, stopped or restarted: the failing rows are of the run that was, and go
    /// at once, between the once-a-second reads and while the page is hidden too.
    func coreStateChanged() {
        failingHold.reset()
        if !failing.isEmpty { failing = failingHold.shown }
    }

    /// One second's input. A change of structure (a row or card comes, goes or moves) is the one
    /// thing animated; readings change in place.
    /// `failing`: the targets failing now (`ActivityFacts.failingTargets`), nil while the core
    /// is not running.
    func update(_ input: ExitFlowTracker.Input, failing current: [ActivityFacts.FailingTarget]? = nil, animated: Bool) {
        let rows = failingHold.update(current, uptime: uptime())
        if rows != failing { failing = rows }
        if guarded != !input.guards.isEmpty { guarded = !input.guards.isEmpty }
        let next = tracker.update(input)
        for exit in next.exits { known[exit.id] = exit }
        // Back on the page, the picture it left stays until real readings come again (a second
        // or two): the first read is only a starting point, and drawing it showed zeros
        // everywhere and moved the rows.
        guard tracker.hasReadings || model.structure.isEmpty else { return }
        guard next != model else { return }
        if animated, next.structure != model.structure, !model.structure.isEmpty {
            withAnimation(.easeOut(duration: 0.25)) { model = next }
        } else {
            model = next
        }
    }
}

/// Exits other than the default one, looked up through their own node when selected (the
/// core's `/v1/ip-info?policy=`), kept for the session: a selection never repeats a lookup
/// unless the user asks (重新检测).
@Observable @MainActor final class ExitLookups {
    static let shared = ExitLookups()
    struct Entry { var v4: PublicIPInfo?; var v6: PublicIPInfo?; var v4Error: String?; var v6Error: String?; var at: Date?; var loading = false }
    private(set) var entries: [String: Entry] = [:]

    func load(_ policy: String, core: Core, force: Bool = false) async {
        guard core.state == .running, let api = core.api else { return }
        if !force, let entry = entries[policy], entry.loading || entry.at != nil { return }
        entries[policy, default: Entry()].loading = true
        let language = Localization.isEnglish ? "en" : "zh-CN"
        async let v4 = IPLookupDeadline.run(seconds: 12) { try await api.ipInfo(policy: policy, family: .ipv4, language: language) }
        async let v6 = IPLookupDeadline.run(seconds: 12) { try await api.ipInfo(policy: policy, family: .ipv6, language: language) }
        var entry = Entry()
        do { entry.v4 = try await v4 } catch { entry.v4Error = error.localizedDescription }
        do { entry.v6 = try await v6 } catch { entry.v6Error = error.localizedDescription }
        entry.at = Date()
        entries[policy] = entry
    }
}

/// The activity page's inspector (7.4): the selected exit's or app's full account, or with
/// nothing selected this Mac's (the default route and exits, the takeover, DNS, the profile).
struct ActivityInspectorPane: View {
    @Environment(Core.self) private var core
    let inspection: ActivityInspection
    @Binding var pane: Pane?

    var body: some View {
        // The live feed is read inside `LiveScope`, as the page reads it.
        LiveScope(core.live) {
            ActivityInspectorContent(selection: inspection.selection, model: inspection.model, known: inspection.known,
                                     connections: core.activeConnections, stats: core.stats, pane: $pane)
        }
    }
}

struct ActivityInspectorContent: View {
    @Environment(Core.self) private var core
    let selection: ActivitySelection?
    let model: ExitFlowModel
    var known: [String: ExitFlowModel.Exit] = [:]
    let connections: [ActiveConnection]
    let stats: TrafficStats?
    @Binding var pane: Pane?

    var body: some View {
        Form {
            switch selection {
            case .app(let id)?:
                AppInspector(id: id, model: model, connections: connections, pane: $pane)
            case .exit(let id)?:
                if let exit = model.exits.first(where: { $0.id == id }) ?? known[id] {
                    ExitInspector(exit: exit, model: model, connections: connections, stats: stats, pane: $pane)
                } else {
                    ThisMacInspector(stats: stats, pane: $pane)
                }
            case nil:
                ThisMacInspector(stats: stats, pane: $pane)
            }
        }
        .formStyle(.cards)
        // A new selection starts at the top, not where the last one was scrolled to.
        .id(selection)
        // Under the inspector's own toolbar section, the same edge as the page's (12-10 in the VM:
        // none by default in this column).
        .scrollEdgeEffectStyle(.hard, for: .top)
    }

    // MARK: Shared pieces

    struct ExitShare { let exit: String; let down: UInt64; let up: UInt64; var rate: UInt64 { down &+ up } }

    /// An app's traffic by the exit it takes, busiest first.
    static func byExit(_ connections: [ActiveConnection]) -> [ExitShare] {
        var shares: [String: ExitShare] = [:]
        for c in connections {
            let old = shares[c.outbound] ?? ExitShare(exit: c.outbound, down: 0, up: 0)
            shares[c.outbound] = ExitShare(exit: c.outbound, down: old.down &+ c.rateDown, up: old.up &+ c.rateUp)
        }
        return shares.values.sorted { $0.rate != $1.rate ? $0.rate > $1.rate : $0.exit < $1.exit }
    }

    struct RuleUse { let rule: String; let policy: String; let count: Int }

    /// Which rules sent the app's connections where, most used first.
    static func rules(_ connections: [ActiveConnection]) -> [RuleUse] {
        var uses: [String: RuleUse] = [:]
        for c in connections {
            let key = c.rule + "\u{0}" + c.policy
            uses[key] = RuleUse(rule: c.rule, policy: c.policy, count: (uses[key]?.count ?? 0) + 1)
        }
        return uses.values.sorted { $0.count != $1.count ? $0.count > $1.count : $0.rule < $1.rule }
    }

    /// "↓ 1.3 MB/s · ↑ 46 KB/s", the inspector's one way to write a pair of rates.
    static func rates(_ down: UInt64, _ up: UInt64) -> String {
        down == 0 && up == 0 ? L("无流量") : readingLine(["↓ " + DisplayFormat.rate(Double(down)), "↑ " + DisplayFormat.rate(Double(up))])
    }
    /// Totals in the inspector carry one decimal (6.7: the detail column, "1.3 GB", not "1 GB").
    static func bytes(_ down: UInt64, _ up: UInt64) -> String {
        down == 0 && up == 0 ? L("无流量")
            : readingLine(["↓ " + DisplayFormat.bytes(unsigned: down, precision: .detail), "↑ " + DisplayFormat.bytes(unsigned: up, precision: .detail)])
    }
}

// MARK: Nothing selected: this Mac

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
        // on showing (until 12-19), the address of the node left behind stayed. The task ends with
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
        // No 配置 group: the profile is the sidebar's 配置 row and its page (one fact once, 12-18).
    }

    /// This Mac's own network, here with the rest of “这台 Mac” (12-18: a card of its own on the
    /// page said the same kind of facts as this inspector, in two places). Addresses in the body
    /// face with even digits, not the code face (visual direction 6).
    @State private var local: [LocalIPAddress]?
    /// The verdict's colour only when the network is not fine (6.4).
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
                        // The reading as everywhere (`LatencyReading`): "香港 01 · 82 ms", "香港 01 · 失败" (4.2).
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
            // No method or coverage: the page's lead says both, on or off (one fact once, 12-18).
            let _ = takeover
            // A state, not the button "关闭" (Close): 开启 / 未开启 read On / Off.
            LabeledContent(L("断网保护"), value: guardState.killSwitchOn ? L("开启") : L("未开启"))
            // The running core's version and how long it has run (`GET /v1/status`; 7.4, the inspector of 无 selection).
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
            // “检测于 正在检测” read badly: the row names the state while a check runs (VM 12-15).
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
    /// section's own exit check (“出口检测”, 7.4) or the check that stands in for it (`fallback`,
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

struct ExitInspector: View {
    @Environment(Core.self) private var core
    @PrivacySetting private var privacy
    @ObservedObject private var guardState = EgressGuardState.shared
    @ObservedObject private var quality = NodeTestHistory.shared
    @State private var lookups = ExitLookups.shared
    @State private var groupRules: [RuleRow] = []
    /// A hand-added node (the profile's [Proxy] or the node library), from Core's one lookup.
    private var manual: NodeRecord? { node == nil ? core.nodeRecords[exit.node] : nil }
    let exit: ExitFlowModel.Exit
    let model: ExitFlowModel
    let connections: [ActiveConnection]
    let stats: TrafficStats?
    @Binding var pane: Pane?

    private var isNode: Bool { exit.id != ExitFlowModel.directID && exit.id != ExitFlowModel.foldedExitsID }
    /// The catalog keys a subscription's node by its reference (`@source/name`), as the core does.
    private var node: SubscriptionNode? { core.catalogNodes.first { $0.id == exit.node || $0.name == exit.node } }
    private var isFolded: Bool { exit.id == ExitFlowModel.foldedExitsID }
    /// The connections this card stands for: the folded card's are those of every exit in it.
    private func mine() -> [ActiveConnection] {
        isFolded ? connections.filter { exit.foldedIDs.contains($0.outbound) } : connections.filter { $0.outbound == exit.id }
    }
    private var policy: PolicyGroup? { exit.group.flatMap { group in core.policyGroups.first { $0.group == group } } }
    private var guarded: GuardStatus.Guard? {
        guard case .guarded(let name, _) = exit.kind else { return nil }
        return guardState.status?.guards.first { $0.name == name }
    }

    var body: some View {
        let mine = mine()
        header(mine)
        if isFolded { foldedSection(mine) } else { exitAddresses }
        if let guarded { guardSection(guarded) }
        appsSection
        // K3: the services whose last check went through this node.
        if isNode { ServicesSection(node: exit.node) }
        if isNode {
            nodeSection
                .task(id: "\(exit.node)\u{1F}\(core.latencyRevision)\u{1F}\(core.state == .running)") { await quality.load(exit.node, core: core) }
        }
        if let policy { groupSection(policy) }
        if isNode, let node, let subscription = core.subscriptions.first(where: { $0.group == node.source }) {
            Section(String(format: L("来源订阅 %@"), subscriptionShortLabel(subscription.group))) { GlanceSubscription(status: subscription, titled: false) }
        }
    }

    /// The exits the folded card stands for, each with its rate and connections.
    @ViewBuilder private func foldedSection(_ mine: [ActiveConnection]) -> some View {
        Section(L("合并的出口")) {
            ForEach(exit.foldedIDs, id: \.self) { id in
                let theirs = mine.filter { $0.outbound == id }
                // Two lines: the name whole, then its rate and connections.
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: core.catalogNodes.first { $0.id == id }?.name ?? subscriptionShortLabel(id))
                        .fixedSize(horizontal: false, vertical: true)
                    // Each reading whole: a narrow column breaks only at the dot, never inside
                    // “12 connections”.
                    Text(verbatim: readingLine([flowReading(theirs.reduce(0) { $0 &+ $1.rateDown }, theirs.reduce(0) { $0 &+ $1.rateUp }),
                                                Localization.count("%lld 个连接", theirs.count)]))
                        .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
                }
            }
        }
    }

    @ViewBuilder private func header(_ mine: [ActiveConnection]) -> some View {
        // The node by name (the list says its region), under it the group that chose it and where
        // it comes from: "AI 策略组 · 来自订阅“魔戒”".
        let source = [exit.group.map { String(format: L("%@ 策略组"), subscriptionShortLabel($0)) },
                      node.map { String(format: L("来自订阅“%@”"), subscriptionShortLabel($0.source)) }]
            .compactMap { $0 }.joined(separator: " · ")
        let total = RunTraffic.bytes(ExitReading.nodes(exit), in: stats)
        Section {
            InspectorHeader(flag: ExitReading.flag(exit), symbol: ExitReading.symbol(exit), title: isNode ? ExitReading.nodeName(exit) : ExitReading.title(exit),
                            detail: isNode ? source : ExitReading.line(exit), tag: ExitReading.tag(exit))
            HStack(spacing: 8) {
                InspectorFigure(label: L("下载"), value: DisplayFormat.rate(Double(exit.rateDown)))
                InspectorFigure(label: L("上传"), value: DisplayFormat.rate(Double(exit.rateUp)))
                InspectorFigure(label: L("本次"), value: total == 0 ? DisplayFormat.none : DisplayFormat.bytes(unsigned: total, precision: .detail))
            }
        }
    }

    /// A node's name without the flag it starts with ("🇺🇸 美国 02" → "美国 02").
    static func withoutFlag(_ name: String) -> String {
        let scalars = name.unicodeScalars.drop { (0x1F1E6...0x1F1FF).contains($0.value) }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
    }

    /// The default exit reads the page's own lookups; any other is looked up through its node
    /// when selected. The guard's checked addresses stand in until then.
    @ViewBuilder private var exitAddresses: some View {
        let lookupPolicy = exit.id == ExitFlowModel.directID ? "DIRECT" : exit.node
        // The guard's checked addresses stand in until the lookup answers (the card shows those).
        let guardNode = guarded?.nodes.first { $0.node == exit.node }
        let checked = guardNode?.ips
        let fallback = checked ?? exit.ip.map { [$0] } ?? []
        let fallbackSource = checked?.isEmpty == false ? L("出口守护的检测") : nil
        let fallbackAt = checked?.isEmpty == false ? guardNode?.checkedMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } : nil
        if exit.isDefault {
            PublicExitSection(title: L("出口"), v4: core.publicIPAddresses[.ipv4], v6: core.publicIPAddresses[.ipv6], fallback: fallback,
                              fallbackSource: fallbackSource, fallbackAt: fallbackAt,
                              unchecked: exit.problem != nil ? L("节点不可达，未检测") : nil,
                              v4Error: core.ipInfoErrors[.ipv4], v6Error: core.ipInfoErrors[.ipv6],
                              at: core.ipInfoLoadedAt[.ipv4], loading: core.loadingIPInfo) {
                Task { await core.refreshIPInfo(force: true) }
            }
        } else {
            let entry = lookups.entries[lookupPolicy]
            PublicExitSection(title: L("出口"), v4: entry?.v4, v6: entry?.v6, fallback: fallback, fallbackSource: fallbackSource, fallbackAt: fallbackAt,
                              unchecked: exit.problem != nil ? L("节点不可达，未检测") : nil, v4Error: entry?.v4Error, v6Error: entry?.v6Error,
                              at: entry?.at, loading: entry?.loading ?? false) {
                Task { await lookups.load(lookupPolicy, core: core, force: true) }
            }
            .task(id: lookupPolicy) { await lookups.load(lookupPolicy, core: core) }
        }
    }

    @ViewBuilder private func guardSection(_ guarded: GuardStatus.Guard) -> some View {
        let checked = guarded.nodes.first { $0.node == exit.node }
        let entry = core.guardSettings.entries.first { $0.name == guarded.name }
        Section(L("出口守护")) {
            LabeledContent(L("状态")) {
                if exit.checkFailed {
                    // The check itself failed: no address was read, so nothing says the exit is wrong.
                    Text(verbatim: exit.checkError.map { String(format: L("检测失败：%@"), CoreErrorSummary.text($0)) } ?? L("检测失败"))
                        .foregroundStyle(Verdict.attention.color).appHelp(exit.checkError ?? "")
                } else {
                    // The header tag's word for the state and its colour (`Exit.guardWord`).
                    let state = exit.guardWord
                    Text(verbatim: state?.word ?? L("检测中"))
                        .foregroundStyle(state.map { $0.verdict == .problem || $0.verdict == .attention ? $0.verdict.color : DS.ink2 } ?? DS.ink2)
                        .appHelp(state?.consequence ?? "")
                }
            }
            LabeledContent(L("允许的出口")) {
                Text(verbatim: guarded.expect.joined(separator: "\n")).font(DS.code).multilineTextAlignment(.trailing)
            }
            if let entry { GuardEntryRows(entry: entry) }
            if checked?.dualStack == true {
                LabeledContent(L("双栈")) { Text(L("服务器有 IPv4 与 IPv6 两个出口")).foregroundStyle(Verdict.attention.color) }
            }
            if let at = checked?.checkedMs {
                LabeledContent(L("检测于"), value: DisplayFormat.moment(Date(timeIntervalSince1970: Double(at) / 1000)))
            }
            // Refused and held since the core started: the card's figure, the same count.
            LabeledContent(L("本次拦截")) { Text(String(format: L("%lld 次"), Int(clamping: guarded.refusals))).monospacedDigit() }
                .appHelp(GuardStatus.heldDetail(guarded.held) ?? "")
            ForEach(guarded.recent.prefix(3)) { block in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: block.host).font(DS.code).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: [block.time, block.appName, L(block.short)].compactMap { $0 }.joined(separator: " · "))
                        .font(DS.footnote).foregroundStyle(DS.ink2)
                }
            }
        }
    }

    @ViewBuilder private var nodeSection: some View {
        let day = quality.ledger.summary(exit.node, hours: 24, now: Date())
        let test = core.nodeTests[exit.node]
        // One node: "Node" in English (the key 节点 is the page's name, "Nodes").
        let latency = core.latencyLookup.latency(exit.node)
        Section {
            LabeledContent(L("延迟")) {
                HStack(spacing: 4) {
                    if let verdict = Verdict.latency(latency)?.verdict { Circle().fill(verdict.latencyFill).frame(width: 6, height: 6) }
                    Text(verbatim: LatencyReading(milliseconds: latency).text).monospacedDigit()
                }
            }
            if let node {
                if let server = node.server {
                    LabeledContent(L("服务器")) {
                        Text(verbatim: privacy.server(server + (node.port.map { ":\($0)" } ?? ""))).font(DS.code).lineLimit(1).truncationMode(.head).textSelection(.enabled)
                    }
                }
                if let kind = node.kind { LabeledContent(L("协议"), value: NodeProtocolName.display(kind)) }
                LabeledContent(L("来源"), value: subscriptionShortLabel(node.source))
            }
            // K1: this node's real connections, beside the node tests' availability (kept apart).
            if let quality = stats?.quality?[exit.node] {
                ConnectionQualityRow(reading: ConnectionQualityReading(quality: quality, judged: core.networkVerdict.networkWorks))
            }
            if let availability = day.availability {
                LabeledContent(L("近 24 小时可用")) {
                    Text(verbatim: DisplayFormat.percent(availability, rounding: .down) + " · " + String(format: L("测试 %lld 次"), day.samples))
                        .foregroundStyle(day.verdict == .neutral ? DS.ink2 : day.verdict.color).monospacedDigit()
                }
                .appHelp(L("节点测试的结果，与真实连接分开统计"))
            }
            if let test { NodeTestRow(test: test) }
            if node == nil, let manual {
                LabeledContent(L("服务器")) {
                    Text(verbatim: privacy.server(manual.endpoint)).font(DS.code).lineLimit(1).truncationMode(.head).textSelection(.enabled)
                }
                LabeledContent(L("协议"), value: NodeProtocolName.display(manual.kind))
                // The nodes page's words for the same fact (手动添加 = in the library, 仅此配置 =
                // only in this profile's text); it said 手动添加 for a profile's own node (VM 12-15).
                LabeledContent(L("来源"), value: manual.inLibrary ? L("手动添加") : L("仅此配置"))
            }
            if node == nil && manual == nil && test == nil && day.availability == nil {
                Text(L("节点不在当前节点库中")).foregroundStyle(DS.ink2)
            }
        } header: {
            // The node's one action beside its title, where it acts (user 12-19: a row of buttons
            // at the inspector's foot, far from what they act on).
            InspectorSectionHeader(title: Localization.isEnglish ? "Node" : "节点") {
                if isNode { Button(L("测试延迟")) { core.test(node: exit.node) }.disabled(!core.canTestNodes) }
            }
        }
    }

    /// The exit's group, from its facts (`PolicyGroupFacts`): its choice and its members read as
    /// on the policy page (the members by verdict are that page's own section).
    @ViewBuilder private func groupSection(_ group: PolicyGroup) -> some View {
        let facts = core.groupContext().facts(group)
        let hits = groupRules.filter { $0.policy == group.group }
        Section {
            LabeledContent(L("方式"), value: facts.kind)
            if facts.isSelectable && core.state == .running {
                let lookup = core.latencyLookup
                ThemePicker(title: L("当前"), label: true,
                            selection: Binding(get: { group.selected }, set: { core.select(group: group.group, option: $0) }),
                            choices: group.options.map { ThemeChoice(value: $0.name, title: PolicyGroupFacts.choice($0.name, lookup: lookup, labels: core.groupLabels)) },
                            placeholder: PolicyGroupFacts.choice(group.selected, lookup: lookup, labels: core.groupLabels))
            } else {
                LabeledContent(L("当前"), value: facts.current)
            }
            if let first = hits.first {
                LabeledContent(L("命中的规则")) {
                    let title = RuleReading(rule: first.matchKey, position: nil, guardTitles: RuleReading.guardTitles(core)).title
                    Text(verbatim: hits.count > 1 ? String(format: L("%@ 等 %lld 条"), title, hits.count) : title)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
        } header: {
            InspectorSectionHeader(title: String(format: L("策略组 %@"), facts.title)) {
                Button(L("在策略页打开")) { pane = .policy }
            }
        }
        .task(id: group.group) {
            groupRules = (try? await core.loadedRulesAndGroups(path: core.configPath).rules) ?? []
        }
        PolicyGroupMembersSection(facts: facts)
    }

    @ViewBuilder private var appsSection: some View {
        // Every app that used the exit lately, by name (an app folded on the page too), from the
        // tracker the diagram is drawn from: the same rates, and a list that does not change with
        // what the page folds. By rate; the refused after, the idle last.
        let uses = model.uses[exit.id] ?? []
        let refused = model.flows.filter { $0.exit == exit.id && $0.blocked }.map(\.app).filter { app in !uses.contains { $0.app == app } }
        let sum = uses.reduce(UInt64(0)) { $0 &+ $1.rate }
        Section(L("经此出口的应用")) {
            if uses.isEmpty && refused.isEmpty { Text(L("暂无")).foregroundStyle(DS.ink2) }
            // In the tracker's steady order (by rate, with hysteresis).
            ForEach(uses, id: \.app) { use in
                LabeledContent {
                    Text(verbatim: use.rate == 0 ? L("无流量") : readingLine([flowReading(use.rateDown, use.rateUp),
                         sum > 0 ? DisplayFormat.percent(Double(use.rate) / Double(sum), rounding: .down) : nil]))
                        .monospacedDigit().foregroundStyle(use.rate == 0 ? DS.ink2 : DS.ink)
                } label: {
                    InspectorApp(id: use.app)
                }
            }
            ForEach(refused, id: \.self) { app in
                LabeledContent { Text(L("已拦截")).foregroundStyle(Verdict.problem.color) } label: { InspectorApp(id: app) }
            }
        }
    }

}

/// A section's title with the one action that belongs to it at its right, as a link: the
/// inspector's actions sit where they act, not in a block at its foot.
struct InspectorSectionHeader<Action: View>: View {
    let title: String
    @ViewBuilder var action: Action
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(verbatim: title)
            Spacer(minLength: 8)
            action.buttonStyle(.link).font(DS.footnote).foregroundStyle(AccentRole.link.color)
        }
    }
}

/// A guard's own settings: the services it guards and how it treats UDP.
struct GuardEntryRows: View {
    let entry: EgressGuardSettings.Entry
    var body: some View {
        let apps = GuardApps(entry.apps)
        let names = apps.installed.map(\.name) + apps.tools.map(\.name)
        if !names.isEmpty || !apps.missing.isEmpty {
            // What is installed by name; the rest counted, as the guard page counts them.
            let text = names.joined(separator: "、") + (apps.missing.isEmpty ? "" : (names.isEmpty ? "" : " · ") + String(format: L("%lld 个未安装"), apps.missing.count))
            LabeledContent(L("守护的服务")) { Text(verbatim: text).multilineTextAlignment(.trailing).lineLimit(3) }
        }
        LabeledContent("UDP / QUIC", value: entry.udpMode.title)
    }
}

/// A node's last test: the time until the node took the request and until the first response
/// (the latency shown beside it is the round trip), or why it failed.
struct NodeTestRow: View {
    let test: NodeTestResult
    var body: some View {
        LabeledContent(L("最近测试")) {
            if let error = test.error {
                // The core's own words only on hover (8.1); the reason in a few words here.
                // The nodes page's reading of the same failure (`NodeTestFailure`, one owner).
                Text(verbatim: NodeTestFailure.reason(error)).foregroundStyle(Verdict.problem.color).lineLimit(2).multilineTextAlignment(.trailing)
                    .appHelp(readableNodeReferences(in: error))
            } else {
                let connect = test.connectMs.map { String(format: L("建连 %@"), DisplayFormat.latency(milliseconds: Int(clamping: $0))) }
                let response = (test.firstResponseMs ?? test.latencyMs).map { String(format: L("首次响应 %@"), DisplayFormat.latency(milliseconds: $0)) }
                Text(verbatim: [connect, response].compactMap { $0 }.joined(separator: " · ")).monospacedDigit()
            }
        }
    }
}

// MARK: An app

struct AppInspector: View {
    @Environment(Core.self) private var core
    @AppStorage("activity.flow.pinned") private var pinnedRaw = ""
    @AppStorage("activity.flow.hidden") private var hiddenRaw = ""
    let id: String
    let model: ExitFlowModel
    let connections: [ActiveConnection]
    @Binding var pane: Pane?

    var body: some View {
        // Its exits from the tracker (every exit it used lately, folded on the page or not, short
        // connections included, at the rates the diagram draws); the open connections only for
        // what they alone know (rules, targets, path).
        let mine = connections.filter { ($0.process ?? ExitFlowModel.unknownApp) == id && !Outbound.isReject($0.outbound) }
        let tracked = Self.trackedShares(id, in: model)
        let shares = tracked.isEmpty ? ActivityInspectorContent.byExit(mine) : tracked
        header(mine, shares)
        exitsSection(shares)
        rulesSection(mine)
        targetsSection(mine)
        appSection(mine)
    }

    @ViewBuilder private func header(_ mine: [ActiveConnection], _ shares: [ActivityInspectorContent.ExitShare]) -> some View {
        // The rates the diagram draws (the tracker's, smoothed), so the two never disagree; the
        // connections' own sum only for an app the tracker does not know.
        let tracked = model.rates[id]
        let down = tracked?.rateDown ?? shares.reduce(UInt64(0)) { $0 &+ $1.down }
        let up = tracked?.rateUp ?? shares.reduce(UInt64(0)) { $0 &+ $1.up }
        Section {
            HStack(spacing: 12) {
                Image(nsImage: AppNames.icon(id == ExitFlowModel.unknownApp ? nil : id)).resizable().frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    let name = id == ExitFlowModel.unknownApp ? L("未知应用") : AppNames.display(id)
                    Text(verbatim: name).font(DS.toolbarTitle).lineLimit(2).truncationMode(.middle).help(name)
                    Text(verbatim: readingLine([ActivityInspectorContent.rates(down, up), Localization.count("%lld 个连接", mine.count)]))
                        .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder private func appSection(_ mine: [ActiveConnection]) -> some View {
        let executable = mine.lazy.compactMap { RequestFacts($0).executableName }.first
        Section {
            if let path = mine.first?.processPath {
                LabeledContent(L("路径")) {
                    Text(verbatim: path).font(DS.code).lineLimit(2).truncationMode(.head).multilineTextAlignment(.trailing).textSelection(.enabled)
                }
            }
            if id != ExitFlowModel.unknownApp {
                let choices = [L("自动"), L("始终显示"), L("不再显示")]
                ThemePicker(title: L("在出口列表中"), label: true, selection: display,
                            choices: choices.indices.map { ThemeChoice(value: $0, title: choices[$0]) }, placeholder: choices[0])
            }
        } header: {
            // Its actions beside its title (user 12-19: buttons stacked at the inspector's foot).
            InspectorSectionHeader(title: L("应用")) {
                HStack(spacing: 12) {
                    Button(L("查看连接")) { core.showPanel(.active) }
                    if let executable {
                        Menu(L("新建规则")) {
                            ForEach(core.policyGroups.map(\.group), id: \.self) { policy in
                                Button(subscriptionNodeLabel(policy)) { addRule(executable, policy) }
                            }
                            Divider()
                            Button(L("直接连接")) { addRule(executable, "DIRECT") }
                            Button(L("拒绝")) { addRule(executable, "REJECT") }
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .disabled(!core.canChangeProfile)
                        .help(String(format: L("新建 PROCESS-NAME,%@ 规则，添加到规则开头"), executable))
                    }
                }
            }
        }
    }

    private func addRule(_ executable: String, _ policy: String) {
        Task {
            if let error = await core.addRequestRule(type: "PROCESS-NAME", value: executable, policy: policy) {
                core.fail(L("新建规则"), message: error)
            }
        }
    }

    /// 0 automatic, 1 always shown (pinned), 2 never shown (hidden): the flow's own two lists.
    private var display: Binding<Int> {
        Binding(get: {
            ActivityExitFlowSection.set(pinnedRaw).contains(id) ? 1 : ActivityExitFlowSection.set(hiddenRaw).contains(id) ? 2 : 0
        }, set: { value in
            var pinned = ActivityExitFlowSection.set(pinnedRaw), hidden = ActivityExitFlowSection.set(hiddenRaw)
            pinned.remove(id); hidden.remove(id)
            if value == 1 { pinned.insert(id) } else if value == 2 { hidden.insert(id) }
            pinnedRaw = pinned.sorted().joined(separator: "\n"); hiddenRaw = hidden.sorted().joined(separator: "\n")
        })
    }

    @ViewBuilder private func exitsSection(_ shares: [ActivityInspectorContent.ExitShare]) -> some View {
        let total = shares.reduce(UInt64(0)) { $0 &+ $1.rate }
        let refused = model.flows.filter { $0.app == id && $0.blocked }
        Section(L("出口")) {
            if shares.isEmpty && refused.isEmpty { Text(L("已无连接")).foregroundStyle(DS.ink2) }
            ForEach(shares, id: \.exit) { share in
                AppExitShareRow(share: share, total: total, guarded: Self.isGuarded(share.exit, in: model),
                                name: core.catalogNodes.first { $0.id == share.exit }?.name)
            }
            ForEach(refused) { flow in
                LabeledContent {
                    Text(L("已拦截")).foregroundStyle(Verdict.problem.color)
                } label: {
                    let name = ExitInspector.withoutFlag(core.catalogNodes.first { $0.id == flow.exit }?.name ?? subscriptionShortLabel(flow.exit))
                    Text(verbatim: name).lineLimit(2).truncationMode(.middle).help(name)
                }
            }
        }
    }

    /// The app's exits as the tracker knows them, busiest first.
    static func trackedShares(_ app: String, in model: ExitFlowModel) -> [ActivityInspectorContent.ExitShare] {
        var out: [ActivityInspectorContent.ExitShare] = []
        for (exit, uses) in model.uses where exit != ExitFlowModel.foldedExitsID {
            if let use = uses.first(where: { $0.app == app }) {
                out.append(ActivityInspectorContent.ExitShare(exit: exit, down: use.rateDown, up: use.rateUp))
            }
        }
        return out.sorted { $0.rate != $1.rate ? $0.rate > $1.rate : $0.exit < $1.exit }
    }

    static func isGuarded(_ exit: String, in model: ExitFlowModel) -> Bool {
        if case .guarded? = model.exits.first(where: { $0.id == exit })?.kind { return true }
        return false
    }

    @ViewBuilder private func rulesSection(_ mine: [ActiveConnection]) -> some View {
        // Which rules sent it where: the decision behind each line.
        let rules = ActivityInspectorContent.rules(mine)
        if !rules.isEmpty {
            Section(L("命中的规则")) {
                ForEach(rules.prefix(5), id: \.rule) { item in
                    // What it matches first, its kind under it; the rule's text on hover (7.2 item 9).
                    let reading = RuleReading(rule: item.rule, position: nil, guardTitles: RuleReading.guardTitles(core))
                    // What it matches and its kind on the left; where it sent them and how many on the right.
                    LabeledContent {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(verbatim: "→ " + subscriptionShortLabel(item.policy)).foregroundStyle(DS.ink2).lineLimit(1)
                            Text(verbatim: Localization.count("%lld 个连接", item.count)).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                        }
                    } label: {
                        Text(verbatim: reading.title).lineLimit(1).truncationMode(.middle)
                        if let detail = reading.detail {
                            Text(verbatim: detail).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(2)
                        }
                    }
                    .help(item.rule)
                }
            }
        }
    }

    @ViewBuilder private func targetsSection(_ mine: [ActiveConnection]) -> some View {
        let targets = Array(mine.sorted { ($0.rateDown &+ $0.rateUp) > ($1.rateDown &+ $1.rateUp) }.prefix(5))
        if !targets.isEmpty {
            Section(L("流量最大的目标")) {
                ForEach(targets) { connection in
                    LabeledContent {
                        Text(verbatim: flowReading(connection.rateDown, connection.rateUp)).monospacedDigit()
                    } label: {
                        Text(verbatim: RequestFacts.split(connection.target).host).font(DS.code).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
        }
    }
}

/// One exit an app takes: its name, 守护 when guarded, its share as a bar.
struct AppExitShareRow: View {
    let share: ActivityInspectorContent.ExitShare
    let total: UInt64
    let guarded: Bool
    /// The node's own name (the catalog's), where the exit is a subscription's node.
    var name: String?
    var body: some View {
        // Name and what goes through it now, as a list row: an empty bar and a dash under a
        // single exit said nothing (user 12-19).
        LabeledContent {
            Text(verbatim: share.rate > 0 ? ActivityInspectorContent.rates(share.down, share.up) : L("无流量"))
                .monospacedDigit().foregroundStyle(DS.ink2).fixedSize()
        } label: {
            HStack(spacing: 8) {
                let title = share.exit == ExitFlowModel.directID ? L("直连") : ExitInspector.withoutFlag(name ?? subscriptionShortLabel(share.exit))
                Text(verbatim: title).lineLimit(2).truncationMode(.middle).help(title)
                if guarded { Text(L("守护")).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize() }
            }
        }
    }
}

/// The inspector's first row: where the exit is (or what the app is) and what it is.
struct InspectorHeader: View {
    var flag: String?
    var symbol: String?
    let title: String
    let detail: String
    var tag: (String, Color)?
    var body: some View {
        HStack(spacing: 12) {
            if let flag { Text(verbatim: flag).font(DS.display) }
            if let symbol { Image(systemName: symbol).font(DS.display).foregroundStyle(DS.ink2).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: title).font(DS.toolbarTitle).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if let tag { Text(verbatim: tag.0).font(DS.footnote).foregroundStyle(tag.1).lineLimit(1).fixedSize() }
                }
                if !detail.isEmpty { Text(verbatim: detail).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(2) }
            }
        }
        .padding(.vertical, 4)
    }
}

/// One of the inspector's three figures: a label and a reading, the verdict's dot when judged
/// (only a latency is judged here, so the dot is in the latency colours).
struct InspectorFigure: View {
    let label: String
    let value: String
    var verdict: Verdict?
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: label).font(DS.footnote).foregroundStyle(DS.ink2)
            HStack(spacing: 4) {
                if let verdict { Circle().fill(verdict.latencyFill).frame(width: 6, height: 6) }
                Text(verbatim: value).font(DS.bodyStrong.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// An app in a list: its icon and name.
struct InspectorApp: View {
    let id: String
    var body: some View {
        HStack(spacing: 8) {
            if id == ExitFlowModel.foldedAppsID {
                Text(L("其他应用"))
            } else {
                Image(nsImage: AppNames.icon(id == ExitFlowModel.unknownApp ? nil : id)).resizable().frame(width: 18, height: 18)
                // Long English names (“Google Chrome Helper (Renderer)”) wrap once, then give way
                // in the middle; the whole name on hover.
                let name = id == ExitFlowModel.unknownApp ? L("未知应用") : AppNames.display(id)
                Text(verbatim: name).lineLimit(2).truncationMode(.middle).help(name)
            }
        }
    }
}

/// A core error in a few words (8.1): the reason, not the core's English sentence, which stays
/// on hover and in a copy. Unrecognised text reads as a plain failure.
enum CoreErrorSummary {
    static func text(_ error: String) -> String {
        let e = error.lowercased()
        if e.contains("timed out") || e.contains("timeout") || e.contains("deadline") { return L("连接超时") }
        if e.contains("refused") { return L("连接被拒绝") }
        if e.contains("tls") || e.contains("handshake") || e.contains("certificate") || e.contains("corrupt message") { return L("TLS 握手失败") }
        if e.contains("auth") || e.contains("password") || e.contains("407") { return L("认证失败") }
        if e.contains("dns") || e.contains("resolve") || e.contains("lookup") || e.contains("no such host") { return L("域名解析失败") }
        if e.contains("unreachable") || e.contains("no route") { return L("地址不可达") }
        if e.contains("reset") || e.contains("broken pipe") || e.contains("closed") { return L("连接被断开") }
        return L("连接失败")
    }
}

/// The inspector's buttons in one row, or one under another where the row does not fit (English
/// titles are longer): never cut to "Test Lat…".
struct InspectorButtons<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { content() }.fixedSize()
            VStack(alignment: .leading, spacing: 8) { content() }
        }
    }
}

/// A subscription's traffic: used of total as a bar, what is left, when it ends.
struct GlanceSubscription: View {
    let status: SubscriptionStatus
    /// The name first; off where the section's title already says it (the inspector).
    var titled = true
    var body: some View {
        let health = SubscriptionHealth(status)
        let remaining = status.remainingFraction
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                if titled {
                    Text(verbatim: subscriptionShortLabel(status.group)).font(DS.body).foregroundStyle(DS.ink).lineLimit(1)
                }
                Text(Localization.count("%lld 个节点", status.nodeCount)).font(titled ? DS.footnote : DS.body).foregroundStyle(DS.ink2)
                Spacer(minLength: 8)
                if health.verdict != .ok {
                    Text(verbatim: health.word).font(DS.footnote).foregroundStyle(health.verdict.color)
                } else if let date = status.expiryDate {
                    Text(verbatim: SubscriptionHealth.expiryText(date)).font(DS.footnote).foregroundStyle(DS.ink2)
                }
            }
            if let remaining {
                QuotaBar(remaining: remaining, label: subscriptionShortLabel(status.group), fillsUsed: true)
                HStack {
                    Text(verbatim: DisplayFormat.bytes(unsigned: status.used ?? 0) + " / " + DisplayFormat.bytes(unsigned: status.total ?? 0))
                    Spacer()
                    Text(String(format: L("剩余 %@"), status.remainingPercent))
                }
                .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
            } else {
                Text(L("订阅未提供流量信息")).font(DS.footnote).foregroundStyle(DS.ink2)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
