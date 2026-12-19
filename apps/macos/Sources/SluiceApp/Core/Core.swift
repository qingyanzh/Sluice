import Combine
import AppKit
import Foundation
import SluiceMenuKit
import NetworkExtension
import ServiceManagement
import SwiftUI

/// State that changes many times a second while the core is busy. Views that show
/// it wrap their body in `LiveScope`; everything else observes `Core` only.
@MainActor
final class LiveFeed: ObservableObject {
    @Published var logs: [LogLine] = []
    @Published var connections: [Connection] = []
    @Published fileprivate(set) var activeConnections: [ActiveConnection] = []
    @Published fileprivate(set) var displayedConnectionRates: [UInt64: DisplayedRates] = [:]
    @Published fileprivate(set) var displayedRates = DisplayedRates()
    @Published fileprivate(set) var traffic: Traffic?
    @Published fileprivate(set) var rateHistory: [TrafficRatePoint] = []
    @Published fileprivate(set) var stats: TrafficStats?
    @Published fileprivate(set) var statsHistory: [TrafficRatePoint] = []
}

/// Redraws its content when the live feed changes, as well as when `Core` does.
struct LiveScope<Content: View>: View {
    private let live: LiveFeed
    private let content: () -> Content
    @StateObject private var gate = LiveGate()
    init(_ live: LiveFeed, @ViewBuilder content: @escaping () -> Content) { self.live = live; self.content = content }
    var body: some View {
        let _ = gate.attach(live)
        // Visibility is read by a small view beside the page, never by this body: hiding or
        // showing a kept page must not rebuild the whole page.
        content().background(PageActiveReader(gate: gate))
    }
}

private struct PageActiveReader: View {
    let gate: LiveGate
    @Environment(\.pageActive) private var active
    var body: some View {
        Color.clear.allowsHitTesting(false).accessibilityHidden(true)
            .onAppear { gate.setActive(active) }
            .onChange(of: active) { _, now in gate.setActive(now) }
    }
}

/// Forwards `LiveFeed` changes to a page only while the page is shown (`pageActive`); a page
/// kept alive behind another one stays still, and catches up once when it is shown again.
@MainActor final class LiveGate: ObservableObject {
    private var subscription: AnyCancellable?
    private var active = true
    private var missed = false
    /// At most one redraw per `interval`: the feed changes on every connection that opens or
    /// closes, dozens of times a second under traffic, and each change made the requests table
    /// and the activity page diff and lay out again — a window kept busy laying out (56% CPU for
    /// minutes on 3.0.3-test1, user's Mac 12-17). The first change shows at once; changes within
    /// the interval are folded into one redraw at its end, so the last state is never lost.
    static let interval: TimeInterval = 0.5
    private var lastSent = Date.distantPast
    private var pending = false
    func attach(_ live: LiveFeed) {
        guard subscription == nil else { return }
        subscription = live.objectWillChange.sink { [weak self] _ in
            guard let self else { return }
            if self.active { self.request() } else { self.missed = true }
        }
    }
    private func request() {
        guard !pending else { return }
        let wait = Self.interval - Date().timeIntervalSince(lastSent)
        if wait <= 0 { send(); return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.pending = false
            if self.active { self.send() } else { self.missed = true }
        }
    }
    private func send() {
        lastSent = Date()
        objectWillChange.send()
    }
    func setActive(_ now: Bool) {
        guard now != active else { return }
        active = now
        if now && missed { missed = false; send() }
    }
}

private struct PageActiveKey: EnvironmentKey { static let defaultValue = true }
private struct OverlayShownKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// False for a page kept alive while another page is shown.
    var pageActive: Bool {
        get { self[PageActiveKey.self] }
        set { self[PageActiveKey.self] = newValue }
    }
    /// An overlay over the page (the command palette) is open: Esc and the like are its.
    var overlayShown: Bool {
        get { self[OverlayShownKey.self] }
        set { self[OverlayShownKey.self] = newValue }
    }
}

/// Calls `change(true)` when a page is shown and `change(false)` when it is hidden, whether it
/// is shown by appearing or by becoming the active page of those kept alive.
private struct PageVisibility: ViewModifier {
    @Environment(\.pageActive) private var active
    @State private var appeared = false
    let change: (Bool) -> Void
    func body(content: Content) -> some View {
        content
            .onAppear { appeared = true; if active { change(true) } }
            .onDisappear { appeared = false; if active { change(false) } }
            .onChange(of: active) { _, now in if appeared { change(now) } }
    }
}
extension View {
    func onPageVisibility(_ change: @escaping (Bool) -> Void) -> some View { modifier(PageVisibility(change: change)) }
}

/// Runs the Sluice core as a child process and mirrors its state for the UI.
@MainActor
@Observable
final class Core {
    var updatingProxyChain = false
    var exportingDiagnostics = false
    enum State: Equatable {
        case stopped, starting, running
        case failed(String)

        var isFailed: Bool { if case .failed = self { true } else { false } }

        var label: String {
            switch self {
            case .stopped: "已停止"
            case .starting: "正在启动…"
            case .running: "运行中"
            case .failed: "出错"
            }
        }
    }

    var state: State = .stopped {
        didSet { if oldValue == .running, state != .running { coreLeftRunning() } }
    }
    var groups: [PolicyGroup] = []
    /// The link (layer 1) for when no core reading speaks for it: the system's report (NWPath)
    /// while no core reports the network, otherwise the core's last link layer, so a core that
    /// stops leaves the link it last saw. Only the link: the network's conclusion is
    /// `networkVerdict` (the core's verdict), never this.
    var linkUp: Bool?
    /// The system's own link report (NWPath), kept even while the core reports the network:
    /// when the core stops, the link is this (the core's last link layer may be old by then).
    var systemLink: Bool?
    /// The network itself (layers 1–3) was down since it last worked: kept while the core is
    /// still confirming it, so its working again rechecks the guard (`receiveCoreNetwork`).
    var networkWasDown = false
    var networkChecking = false
    var networkSleeping = false
    /// When the activity page last asked the core for its exit check, and whether this core has none.
    @ObservationIgnored var exitCheckDemand = ExitCheckDemand()
    /// The exit check alone, injected by tests; nil asks the running core (`APIClient.checkExit`).
    @ObservationIgnored var exitCheckOverride: ExitCheckRequest?
    /// The core's DNS account (K2), read while this Mac's inspector shows (`refreshDNSPrivacy`).
    var dnsPrivacy: DNSPrivacyRead?
    /// The core that answered 404 for the DNS account: not asked again until another core runs.
    @ObservationIgnored var dnsPrivacyUnsupported: UUID?
    /// The DNS account's read, injected by tests; nil asks the running core.
    @ObservationIgnored var dnsPrivacyOverride: (() async throws -> DNSPrivacy?)?
    /// K3: the services the activity page checks and the core's last answers (`ServiceChecks`).
    @ObservationIgnored let serviceChecks = ServiceChecks()
    /// The service check, injected by tests; nil asks the running core (`APIClient.checkServices`).
    @ObservationIgnored var serviceCheckOverride: (([ServiceCheckRequest]) async throws -> [ServiceCheckResult]?)?
    /// The core's account of the network at the last reading (`netstate`), while it runs.
    var coreNetworkEpoch: CoreNetworkEpoch?
    var coreConnectivity: CoreConnectivity?
    /// The core's network path and verdict at the last reading; nil without one.
    var corePath: CoreNetworkPath?
    /// What a network reading led to. Tests record it here instead of running takeover
    /// recovery or the guard's recheck.
    /// `announce`: whether the guard's recheck says so itself (“网络已变化，正在复查守护出口”);
    /// not when a network notice is out, whose “网络已恢复” says it once the network works.
    enum NetworkReaction: Equatable { case newGeneration(announce: Bool), recovered }
    var networkReactionOverride: ((NetworkReaction) -> Void)?
    /// When the Mac last woke (`systemDidWake`): notices wait a little longer then.
    var lastWakeAt: Date?
    /// The notice that the network is unavailable is out (after its grace period).
    var networkNoticeOut = false
    var networkNoticeTask: Task<Void, Never>?
    /// Tests set the grace period (`NetworkNoticeGrace`) instead of waiting for it.
    var networkNoticeGraceOverride: Double?
    /// Logs, connections and traffic samples. Kept apart from `Core`'s own
    /// publisher so pages that do not show them are not redrawn on every sample.
    let live = LiveFeed()
    struct LocalProxyNames {
        struct Stamp: Equatable { let path: String; let modified: Date?; let size: Int64? }
        let stamp: Stamp
        let names: [String]
        let scope: NodeScope?
    }
    var localProxyNamesCache: LocalProxyNames?
    struct PendingSelection { let option: String; let previous: String; let token: UUID }
    /// Selections shown in the interface before the core has confirmed them.
    var pendingSelections: [String: PendingSelection] = [:]
    var logs: [LogLine] { get { live.logs } _modify { yield &live.logs } }
    var connections: [Connection] { get { live.connections } _modify { yield &live.connections } }
    var activeConnections: [ActiveConnection] { get { live.activeConnections } _modify { yield &live.activeConnections } }
    #if DEBUG
    /// Snapshot fixtures only: draw the pages as if the core were in `state`, without starting
    /// one (`ActivityVerdictCompareTests` renders the activity page in each network verdict).
    func previewState(_ state: State) { self.state = state }
    #endif
    var activeConnectionsError: String?
    /// When the status menu last asked for its readings (`refreshForMenu`).
    @ObservationIgnored var menuReadAt = Date.distantPast
    var activeConnectionsLoaded = false
    var connectionsLoaded = false
    var policiesLoaded = false
    var displayedConnectionRates: [UInt64: DisplayedRates] { get { live.displayedConnectionRates } set { live.displayedConnectionRates = newValue } }
    var eventsConnected = false
    var testingNodes: Set<String> = []
    /// Progress of "确认出口地区": nodes checked and the total, while it runs.
    var confirmingRegions: (done: Int, total: Int)?
    var nodeTests: [String: NodeTestResult] = [:]
    var nodeLatencies: [String: Int] = [:]
    var catalogNodes: [SubscriptionNode] = []
    /// Every node a policy group or a connection can name, by the name it is written with: a
    /// subscription's by its reference and its name, the profile's [Proxy] and the node
    /// library's by their name. Built with the catalog; the one lookup every page uses (the
    /// catalog alone holds only subscription nodes, so a profile's own node read as unknown).
    var nodeRecords: [String: NodeRecord] = [:]
    /// The profile's own definitions of its policy groups (sources, filter, members), by name,
    /// read with the catalog: what a group was meant to hold, against what it resolved to.
    var groupDefinitions: [String: StructuredConfig.Group] = [:]
    /// Nodes a smart profile's scope names that its sources no longer have.
    var scopeMissing = 0
    /// What loading each `[Module]` line did, from the running core or the catalog.
    var scriptStatus: [ScriptStatus] = []
    var scriptingEnabled = true
    var moduleStatus: [ModuleStatus] = []
    var catalogGroups: [PolicyGroup] = []
    var catalogError: String?
    /// The problems the catalog read that set `catalogError` reported (same read, same moment).
    var catalogProblems: [CoreProblem] = []
    var loadingCatalog = false
    /// Subscription usage and the latest node change, from the core or the catalog tool.
    var subscriptions: [SubscriptionStatus] = [] {
        // The addresses a log line or a raw error may name, for `PrivacyDisplay.redact`.
        didSet { KnownServers.setSubscriptions(subscriptions.map(\.url)) }
    }
    /// Node changes not yet dismissed on the subscription page, newest first.
    var subscriptionNotices: [SubscriptionNotice] = []
    /// Subscriptions deleted here that the running core may still report until its reload has
    /// finished: left out of `subscriptions` until the core stops naming them (`forgetSubscription`).
    @ObservationIgnored var removedSubscriptions: Set<String> = []
    /// `path|from|to` of template renames already applied to local group versions this launch.
    var templateRenamesTried: Set<String> = []
    var updatingSubscriptions = false
    /// Bytes per subscription per day, from the core's per-node totals.
    var subscriptionTraffic = SubscriptionTrafficLedger()
    var resettingSubscriptionTraffic = false
    var subscriptionTrafficRevision = UUID()
    var subscriptionTrafficRun: String {
        (process?.processIdentifier ?? rootPID).map { "pid:\($0)" } ?? "\(monitoringID)"
    }
    var pendingLogs: [LogLine] = []
    var logFlushTask: Task<Void, Never>?
    var lastSubscriptionPoll = Date.distantPast
    var lastProblemPoll = Date.distantPast
    var catalogRevision = UUID()
    var nodeTestTokens: [String: UUID] = [:]
    var groupTestTasks: [String: Task<Void, Never>] = [:]
    var groupTestTokens: [String: UUID] = [:]
    var groupPendingOptions: [String: Set<String>] = [:]
    /// Each running group test's count as the core last reported it (`GroupTestEvent.result`).
    var groupTestCounts: [String: LatencyTestProgress] = [:]
    /// Nodes of a batch test not started yet, last one first; started as earlier tests finish.
    var batchQueue: [String] = []
    var batchPath = ""
    var batchPendingNodes: Set<String> = []
    /// How many nodes the running batch started with, for "正在测试 9/24".
    var batchTotal = 0
    /// Node test results waiting to be applied together (see `flushNodeResults`).
    var pendingNodeResults: [NodeResultEntry] = []
    var nodeResultFlush: Task<Void, Never>?
    private(set) var publicIPAddresses: [IPFamily: PublicIPInfo] = [:]
    private(set) var loadingIPFamilies: Set<IPFamily> = []
    private(set) var ipInfoErrors: [IPFamily: String] = [:]
    var loadingIPInfo: Bool { !loadingIPFamilies.isEmpty }
    private var ipInfoGenerations: [IPFamily: UUID] = [:]
    private var ipInfoLoadedKey = ""
    /// When each family's exit address was last looked up (the activity page says how old it is).
    private(set) var ipInfoLoadedAt: [IPFamily: Date] = [:]
    private var ipRegionTranslationTasks: [IPFamily: Task<Void, Never>] = [:]
    var ipInfoRouteKey: String {
        [configPath, state == .running ? "running" : "stopped", mode, currentPolicyReference,
         Localization.isEnglish ? "en" : "zh-CN",
         policyGroups.map { $0.group + "=" + $0.selected }.joined(separator: "|")].joined(separator: "\n")
    }
    /// Where the IP card gets its answers: the network (nil), or a fixed source for isolated
    /// runs (page snapshots), which must not depend on this Mac's network or its timing.
    /// `mitmSettings` as last read, with the config file's identity then (the toolbar reads it
    /// on every live redraw).
    @ObservationIgnored var mitmCache: (stamp: FileStamp, settings: MitmSettings)?
    @ObservationIgnored var ipLookup: (@Sendable (IPFamily) async throws -> PublicIPInfo)?
    /// When a lookup counts as done (shown as “N 分钟前”); fixed for isolated runs, as `ipLookup`.
    @ObservationIgnored var ipLookupTime: () -> Date = Date.init
    /// This Mac's own addresses for the IP card; fixed for isolated runs, as `ipLookup`.
    @ObservationIgnored var localAddresses: () -> [LocalIPAddress] = LocalIPAddress.current
    /// Measures one node without a running core (`sluice probe`); tests give their own.
    @ObservationIgnored var nodeProbe: @Sendable (URL, String, String, String?) async throws -> NodeTestResult = { binary, config, node, url in
        try await Core.probe(binary: binary, config: config, node: node, url: url)
    }
    /// How the system proxy is read: this Mac's settings, or a fixed answer for isolated runs.
    @ObservationIgnored var systemProxyStatus: (String?, String?, Bool) async -> SystemProxy.Status = { http, socks, running in
        await SystemProxy.status(http: http, socks: socks, coreRunning: running)
    }

    func refreshIPInfo(force: Bool = false, lookup: (@Sendable (IPFamily) async throws -> PublicIPInfo)? = nil,
                       translate: (@Sendable (IPRegionTranslationRequest) async -> String?)? = nil) async {
        let lookup = lookup ?? ipLookup
        guard attachment == nil || state == .running else { return }
        let key = ipInfoRouteKey
        if key != ipInfoLoadedKey {
            ipRegionTranslationTasks.values.forEach { $0.cancel() }; ipRegionTranslationTasks = [:]
            publicIPAddresses = [:]; ipInfoErrors = [:]; ipInfoLoadedAt = [:]
            ipInfoGenerations = [:]; loadingIPFamilies = []
        }
        ipInfoLoadedKey = key
        if !summary.ipv6Enabled {
            // Only what is there: assigning a published value notifies every observer even when
            // it was already empty, and each notice redrew the whole activity page.
            ipRegionTranslationTasks.removeValue(forKey: .ipv6)?.cancel()
            if publicIPAddresses[.ipv6] != nil { publicIPAddresses[.ipv6] = nil }
            if ipInfoErrors[.ipv6] != nil { ipInfoErrors[.ipv6] = nil }
            if ipInfoLoadedAt[.ipv6] != nil { ipInfoLoadedAt[.ipv6] = nil }
            if ipInfoGenerations[.ipv6] != nil { ipInfoGenerations[.ipv6] = nil }
            if loadingIPFamilies.contains(.ipv6) { loadingIPFamilies.remove(.ipv6) }
        }
        let families = IPFamily.allCases.filter { family in
            (family != .ipv6 || summary.ipv6Enabled) && (force || (!loadingIPFamilies.contains(family) && IPLookupFreshness.needsRefresh(last: ipInfoLoadedAt[family], failed: ipInfoErrors[family] != nil)))
        }
        guard !families.isEmpty else { return }
        let generation = UUID()
        for family in families { ipInfoGenerations[family] = generation; loadingIPFamilies.insert(family) }
        let api = state == .running ? self.api : nil, binary = coreBinary
        let policy = state == .running ? currentPolicyReference : "DIRECT", language = Localization.isEnglish ? "en" : "zh-CN"
        let allowDirectFallback = attachment == nil
        defer {
            for family in families where ipInfoGenerations[family] == generation {
                ipInfoGenerations[family] = nil; loadingIPFamilies.remove(family)
            }
        }
        await withTaskGroup(of: (IPFamily, PublicIPInfo?, String?).self) { tasks in
            for family in families {
                tasks.addTask {
                    do {
                        // A route without IPv6 can leave the lookup waiting; say so after a while.
                        let info: PublicIPInfo = try await IPLookupDeadline.run(seconds: 20) {
                        if let lookup { return try await lookup(family) }
                        else if let api {
                            do { return try await api.ipInfo(policy: policy, family: family, language: language) }
                            catch {
                                // An older helper can still be running after an app update.
                                // Only DIRECT may use a direct standalone fallback.
                                guard policy == "DIRECT", allowDirectFallback else { throw error }
                                return try await Self.directIPInfo(binary: binary, family: family, language: language)
                            }
                        } else { return try await Self.directIPInfo(binary: binary, family: family, language: language) }
                        }
                        guard family.matches(info.ip) else { throw APIError(message: "返回的 IP 地址类型不匹配，重启新版代理服务后重试") }
                        return (family, info, nil)
                    } catch { return (family, nil, error.localizedDescription) }
                }
            }
            for await (family, info, error) in tasks {
                guard generation == ipInfoGenerations[family], ipInfoRouteKey == key, !Task.isCancelled,
                      family != .ipv6 || summary.ipv6Enabled else { continue }
                if let info {
                    publicIPAddresses[family] = info
                    ipRegionTranslationTasks.removeValue(forKey: family)?.cancel()
                    if (translate != nil || !Localization.isEnglish), let request = info.regionTranslationRequest {
                        ipRegionTranslationTasks[family] = Task { [weak self] in
                            let name: String?
                            if let translate { name = await translate(request) }
                            else { name = await IPRegionTranslator.shared.translate(request) }
                            guard !Task.isCancelled, let self, self.ipInfoRouteKey == key,
                                  self.publicIPAddresses[family]?.ip == info.ip,
                                  self.publicIPAddresses[family]?.regionTranslationRequest == request else { return }
                            if let name {
                                var translated = info; translated.translatedRegion = name
                                self.publicIPAddresses[family] = translated
                            }
                            self.ipRegionTranslationTasks[family] = nil
                        }
                    }
                }
                ipInfoErrors[family] = error
                ipInfoLoadedAt[family] = ipLookupTime()
                loadingIPFamilies.remove(family)
            }
        }
    }

    nonisolated static func directIPInfo(binary: URL?, family: IPFamily, language: String) async throws -> PublicIPInfo {
        guard let binary else { throw APIError(message: "找不到 Sluice 内核") }
        let (status, output) = await runTool(binary.path, ["ip-info", "--direct", "--family", String(family.rawValue), "--lang", language], timeout: 14)
        guard status == 0 else { throw APIError(message: output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return try JSONDecoder().decode(PublicIPInfo.self, from: Data(output.utf8))
    }

    private(set) var summary = ConfigSummary(text: "")
    /// The latest failed action's message (state for the menu and tests). Setting it no longer
    /// reports anything: `fail` reports the failure as a notice and records it here.
    var lastActionError: String?
    var problemNotice: ProblemNotice?
    /// The core's current problems (`/v1/problems`, or the catalog when it is not running).
    var coreProblems: [CoreProblem] = []
    let events: AppEvents
    var requestedEvents = false
    var recentProblems: [String: Date] = [:]

    /// An action the person started did not complete: the core's classification, when the
    /// error carries one, words it.
    func fail(_ action: String, _ error: Error, now: Date = Date()) {
        lastActionError = error.localizedDescription
        report(NoticeCatalog.actionFailed(action, error), now: now)
    }

    /// As `fail(_:_:)` for a failure the app words itself (its first line is the reason).
    func fail(_ action: String, message: String, now: Date = Date()) {
        lastActionError = message
        report(NoticeCatalog.actionFailed(action, raw: message), now: now)
    }

    /// Posts a notice; a critical one (network settings left changed) also opens a dialog,
    /// once a minute at most, never while the Mac sleeps.
    func report(_ notice: AppNotice, action: AppEventAction? = nil, now: Date = Date()) {
        events.post(notice, action: action, now: now)
        guard notice.level == .critical, !systemSleeping else { return }
        if problemNotice?.notice.key != notice.key,
           let previous = recentProblems[notice.key], now.timeIntervalSince(previous) < 60 { return }
        if problemNotice?.notice == notice { return }
        recentProblems = recentProblems.filter { now.timeIntervalSince($0.value) < 60 }
        recentProblems[notice.key] = now
        problemNotice = ProblemNotice(id: problemNotice?.id ?? UUID(), notice: notice)
    }

    /// Carries out a notice's standard action.
    func perform(_ action: NoticeAction) {
        switch action {
        case .editSubscription(let name):
            UserDefaults.standard.set("sub:" + name, forKey: "nodes.source")
            requestedPane = .nodes
        case .showSubscriptions:
            requestedPane = .nodes
        case .updateSubscriptions:
            Task { if let error = await updateSubscriptions() { fail(L("更新订阅"), message: error) } }
        case .showRuleSets: requestedPane = .ruleSets
        case .showModules: requestedPane = .modules
        // The button names an editor, so it opens that editor (it used to stop at the page).
        case .editGroup(let name): requestedGroupEdit = name; requestedPane = .policy
        case .editNodeScope: requestedNodeScope = true; requestedPane = .nodes
        case .openProfile, .chooseProfile: requestedPane = .profile
        case .showRules: requestedPane = .rule
        case .showProxyService: requestedPane = .service
        case .showLogs: showPanel(.logs)
        case .showEgressGuard: requestedPane = .egressGuard
        case .showAccounts: AppWindows.showPane?(.accounts)
        case .useSystemProxy: requestOrdinaryProxy()
        case .repairHelper: HelperPrompt.ask(.failed(""), retry: { [weak self] in self?.start() })
        case .copyFileIntoSluice(let subscription):
            Task {
                guard let path = librarySubscriptionFile(named: subscription) else { return }
                if let error = await copySubscriptionFileIntoSluice(path: path) { fail(L("复制订阅文件"), message: error) }
            }
        }
    }

    /// The core cannot run: the state says so, and the notice says why.
    func failStart(_ notice: AppNotice, action: AppEventAction? = nil) {
        state = .failed(notice.title)
        report(notice, action: action)
    }

    var systemProxyOn = false
    var settingSystemProxy = false
    var settingEnhancedMode = false
    var takeoverProgress: String?
    var pendingTakeover: PendingTakeover?
    var takeoverWorker: Task<Void, Never>?
    var requestedTakeoverActions: TakeoverActions?
    var requestedTakeoverSystem: TakeoverSystem?
    /// How this model changes the Mac's proxy settings: the Helper, or a test's stand-in. Every
    /// path that writes the system proxy (takeover, profile switch, recovery) goes through it,
    /// so a test that sets it cannot reach the real Helper.
    var takeoverSystemOverride: TakeoverSystem?
    var takeoverSystem: TakeoverSystem { takeoverSystemOverride ?? .live }
    var takeoverBusy: Bool { pendingTakeover != nil || settingSystemProxy || settingEnhancedMode }
    var canBeginTakeover: Bool { !discovering && !settingSystemProxy && !settingEnhancedMode && !restarting && !reloading && !validatingStart && state != .starting && !updatingProxyChain && !changingMode && !changingGlobalRoute && switchingProfile == nil }
    var canToggleTakeover: Bool { canBeginTakeover && pendingTakeover == nil }
    var canRequestTakeover: Bool { attachment == nil && (takeoverWorker != nil || canToggleTakeover) }
    var enhancedModeOn: Bool { state == .running && (runningSummary ?? summary).enhancedMode && privileged && systemProxyOn }
    var displayedSystemProxyOn: Bool { pendingTakeover.map { $0.target != .off } ?? systemProxyOn }
    var displayedEnhancedModeOn: Bool { pendingTakeover.map { $0.target == .enhanced } ?? enhancedModeOn }
    var displayedCoreState: State {
        guard let pendingTakeover else { return state }
        return pendingTakeover.target == .off && !pendingTakeover.keepCoreOnDisable ? .stopped : .running
    }
    var validatingStart = false
    var otherSystemProxy: String?
    var privileged = false
    /// Smoothed display values. Charts below retain the accepted raw samples.
    var displayedRates: DisplayedRates { get { live.displayedRates } set { live.displayedRates = newValue } }
    var traffic: Traffic? { get { live.traffic } set { live.traffic = newValue } }
    /// Last 60 raw per-second samples, oldest first, with stable timestamp IDs.
    var rateHistory: [TrafficRatePoint] { get { live.rateHistory } set { live.rateHistory = newValue } }
    var stats: TrafficStats? { get { live.stats } set { live.stats = newValue } }
    var statsFallback = false
    var statsHistory: [TrafficRatePoint] { get { live.statsHistory } set { live.statsHistory = newValue } }
    var statsError: String?
    /// Connections that closed lately, as their close events gave them (final byte totals), oldest
    /// first. Read by the activity page's exit flow; not observed (nothing is drawn from it directly).
    @ObservationIgnored var closedConnections: [ActiveConnection] = []
    /// When `activeConnections` last came from the core (the byte totals in it are of that moment).
    @ObservationIgnored var activeConnectionsAt: Date?
    /// Outbound mode reported by the core: "rule", "direct" or "global".
    var mode = "rule"
    var globalRoute: GlobalRoute?
    var switchingProfile: String?
    var changingMode = false
    var changingGlobalRoute = false
    var canChangeRouting: Bool {
        !changingMode && !changingGlobalRoute && switchingProfile == nil && state != .starting
            && !validatingStart && !reloading && !restarting && !takeoverBusy && !updatingProxyChain
    }
    var automaticLatencyRemaining = 0
    var automaticLatencyTotal = 0
    /// The automatic run in progress was asked for (测试全部), not a quiet background retest.
    var automaticLatencyUserStarted = false
    /// A test the person started is running: the toolbar, status bar and menus show it and hold
    /// their test buttons. Background retests do not count.
    var isMeasuringLatency: Bool { (automaticLatencyTotal > 0 && automaticLatencyUserStarted) || !testingGroups.isEmpty || !testingNodes.isEmpty }
    var automaticLatencyEnabled = false
    var automaticLatencyTask: Task<Void, Never>?
    var automaticLatencyGeneration = UUID()
    var automaticTestingNames: Set<String> = []
    var automaticMeasuredAt: [String: Date] = [:]
    var catalogLoadedAt: Date?
    /// The catalog refresh a subscription edit leaves running after it returns, so whoever
    /// needs its result (tests) awaits it instead of polling against a clock.
    @ObservationIgnored var subscriptionEditRefresh: Task<Void, Never>?
    var validatedConfigs: [String: Date] = [:]
    struct Presentation {
        let groups: [PolicyGroup]; let catalogGroups: [PolicyGroup]; let nodes: [SubscriptionNode]
        let latencies: [String: Int]; let tests: [String: NodeTestResult]; let measuredAt: [String: Date]
        let subscriptions: [SubscriptionStatus]; let global: GlobalRoute?; let mode: String
    }
    var presentations: [String: Presentation] = [:]
    var testingGroups: Set<String> = []
    var testingTotal = 0
    var reloading = false
    var restarting = false
    /// Enhanced mode's core ended without being asked to (a crash, or the core stopping itself
    /// when it lost netops or a guarded descriptor was closed, `src/fdguard.rs`). Network
    /// recovery starts it again even without the system proxy (`NetworkRecoveryGate.recovers`);
    /// any start clears it.
    var enhancedEndedUnexpectedly = false
    var profileNames: [String] = []
    /// Where each profile's groups and rules come from, read with the list.
    var profileKinds: [String: ProfileKind] = [:]
    /// A menu bar shortcut to a pane, consumed when the main window appears.
    var requestedPane: Pane?
    /// The last deletion, which the window offers to undo for a few seconds (`UndoToast`).
    var undoOffer: UndoOffer?
    /// The last offer taken back, from the toast or 编辑 → 撤销: neither runs it twice.
    var undoneOffer: UUID?
    /// Bumped when an undo writes the profile back, so pages that show it read it again.
    var configRevision = 0
    /// A rule (`TYPE,value` as the core reports it) the rules page should show and mark.
    var focusedRule: String?
    /// A profile sheet another part of the app asks the sidebar's profile switcher to open.
    var requestedProfileSheet: ProfileSheetRequest?
    /// A main-menu or ⌘K command that opens a page's sheet (`requestPageAction`), consumed by that page.
    var requestedPageAction: PageAction?
    /// A notice's “编辑策略组”: the policy page opens this group's editor, not just the page.
    var requestedGroupEdit: String?
    /// A policy group to select on the policy page (a node inspector's 所属策略组 link).
    var requestedPolicyGroup: String?
    /// ⌘K from another window (the panel): the main window comes forward with its palette open.
    var requestedPalette = false
    /// A guarded service the egress guard page should select (a guard rule's link).
    var requestedGuardService: String?
    /// Status reads an attached core did not answer, in a row (`poll`).
    var attachedMisses = 0
    /// Settings pages' unsaved values by page and profile (`formDraft`).
    var formDrafts: [String: [String: String]] = [:]
    /// A rule set (`RuleSetStatus.id`) the rule sets page should select: a rule's 在规则集页查看.
    var requestedRuleSet: String?
    /// A node (its record id, `NodeRecord.id`) the nodes page should select and scroll to:
    /// “在节点页查看” on the policy page, whose members are nodes it does not describe again.
    var requestedNodeReveal: String?
    /// A notice's “编辑节点范围”: the nodes page opens the active profile's node scope sheet.
    var requestedNodeScope = false
    /// A request to select in the panel's recent requests, consumed when that view shows it.
    var requestFocus: RequestFocus?
    /// A view of the panel another part of the app asks for (`showPanel`), consumed when shown.
    var requestedPanelView: RequestsViewKind?
    var autoStart: Bool {
        didSet { defaults.set(autoStart, forKey: "autoStart") }
    }
    var configPath: String {
        didSet { defaults.set(configPath, forKey: "configPath") }
    }

    var preferences: UserDefaults { defaults }
    let defaults: UserDefaults
    let attachment: E2ELaunch?
    var process: Process?
    var profileStore: ProfileStore?
    private var profileDirectoryMonitor: ProfileDirectoryMonitor?
    /// Root core (enhanced mode), started by the helper or the admin prompt; followed via its log file.
    var rootPID: Int32?
    var rootViaHelper = false
    var rootLog = Core.logDir.appendingPathComponent("core.log").path
    var logTail = CoreLogTail()
    var logReadID: UUID?
    var logReadTask: Task<Void, Never>?
    var logSessionID = UUID()
    var stopping = false
    /// The core is stopped only to start again (a switch that restarts it): the kill switch
    /// stays on in between, so apps cannot open direct connections in that gap.
    var holdKillSwitchThroughStop = false
    var pollTask: Task<Void, Never>?
    var networkRecoveryTask: Task<Void, Never>?
    var networkRecoveryID = UUID()
    var lastNetworkChangeAt = Date.distantPast
    var recoveryGate = NetworkRecoveryGate()
    var systemSleeping = false
    var sleepingNow: Bool { systemSleeping }
    /// Attached to another app's core (screenshot instance): never changes this Mac's network.
    var attachedToOtherCore: Bool { attachment != nil }
    /// The running core's configuration, else the selected one.
    var effectiveSummary: ConfigSummary { runningSummary ?? summary }
    /// Whether the user wants Sluice holding the system proxy (a switch to the system proxy or
    /// enhanced mode took effect; off or stopping ends it). nil until known: a launch that finds
    /// the proxy already Sluice's takes that as wanted. `TakeoverKeeper.swift` acts on it.
    var proxyClaimed: Bool?
    var systemProxyWatch: SystemProxyWatch?
    var proxyReclaimTask: Task<Void, Never>?
    /// The settings changed again while a reclaim ran: check once more when it ends.
    var proxyReclaimAgain = false
    var proxyReclaimPacer = ProxyReclaimPacer()
    var resumeAfterWake: TakeoverMode? = nil
    /// Whether macOS pointed at Sluice when the Mac went to sleep: only then is a missing
    /// system proxy after wake something to put back.
    var proxyBeforeSleep = false
    /// Remains set across retry backoff until recovery succeeds or the user acts.
    var wakeRecoveryPending = false
    /// Automatic (silent) takeover failures must not raise the problem sheet.
    var suppressProblemPopup = false
    var eventTask: Task<Void, Never>?
    var eventRefreshTask: Task<Void, Never>?
    /// The policy refresh a `policies` event asked for; events arriving meanwhile share it.
    var policyEventTask: Task<Void, Never>?
    /// The poll loop's wait while events flow; ended early when the event stream drops.
    var pollNap: Task<Void, Never>?
    /// How long the poll loop waits between rounds while events carry the live state.
    static let eventPollInterval: Duration = .seconds(5)
    var monitoringID = UUID()
    var controlGeneration: UUID { monitoringID }
    func acceptsControlReply(path: String, generation: UUID) -> Bool {
        !Task.isCancelled && state == .running && configPath == path && monitoringID == generation
    }
    var systemProxyRefreshID = UUID()
    var activeConnectionObservers: Set<String> = []
    var observingActiveConnections: Bool { !activeConnectionObservers.isEmpty }
    /// Request tables showing recent requests: while one is visible and a request in it is
    /// still open, the recent list is read with every traffic tick so its rates stay current.
    var recentRateObservers: Set<String> = []
    var visibleWindows: Set<String> = ["main"]
    var windowVisible = true
    var runningSummary: ConfigSummary?
    var requestsDirty = true
    var latencyRevision = 0
    var outputLines = CoreLogLines()
    var nextID = 0
    let maxLines = 2000
    // Prefer the API until the core explicitly reports 404.
    var usesConnectionAPI = true
    var clearedConnectionIDs: Set<Connection.ID> = []
    var rateSource = LiveRateSource()
    var trafficPollTask: Task<Traffic, Error>?
    var pollHistory = TrafficHistory()
    var lastEventTimeMs: UInt64?
    var policyRateHistory: [TrafficStatsSample] = []
    var connectionRatesSampleAt: Date?
    var activeSnapshotChanges: Set<UInt64> = []
    var activeRefreshInFlight = false
    var activeRefreshID = UUID()
    var connectionsRefreshID = UUID()

    static let defaultConfigPath: String = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Sluice", isDirectory: true)
        return dir.appendingPathComponent("sluice.conf").path
    }()

    static let profilesDirectory = URL(fileURLWithPath: defaultConfigPath)
        .deletingLastPathComponent().appendingPathComponent("profiles", isDirectory: true)

    var activeProfileName: String? { profileStore?.activeName }
    var canChangeProfile: Bool { state != .starting && !validatingStart && !reloading && !restarting && !takeoverBusy && !updatingProxyChain && !changingMode && !changingGlobalRoute }

    static let starterConfig = """
        # Sluice config created by the app. Edit it, then press Reload.
        [General]
        http-listen = 127.0.0.1:6252
        socks5-listen = 127.0.0.1:6253
        api-listen = 127.0.0.1:6170
        loglevel = info
        geoip-db = builtin:cn

        [Proxy]
        # HK = ss, hk.example.com, 8388, encrypt-method=aes-256-gcm, password=change-me

        [Proxy Group]
        Proxy = select, DIRECT

        [Rule]
        DOMAIN-SUFFIX,local,DIRECT
        IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
        IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
        IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
        IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
        IP-CIDR,169.254.0.0/16,DIRECT,no-resolve
        IP-CIDR6,fc00::/7,DIRECT,no-resolve
        IP-CIDR6,fe80::/10,DIRECT,no-resolve
        GEOIP,CN,DIRECT
        # Optional CN domains (downloads a remote rule set when enabled):
        # RULE-SET,https://example.com/rules/direct.list,DIRECT
        FINAL,Proxy
        """

    /// The environment the core runs with; nil inherits the app's.
    let coreEnvironment: [String: String]?

    // Only the application's root instance opts into reconciling local processes.
    // Models created for tests or previews must not stop the user's running core
    // or replace the application's license-expiry handler.
    init(defaults: UserDefaults = .standard, profilesDirectory: URL? = nil, attachment: E2ELaunch? = nil, discoverExisting: Bool = false) {
        var loadFailure: Error?
        // A model given its own profiles (tests, previews) keeps its core away from this
        // Mac's: the log and capability files go beside those profiles, and the core does not
        // read or probe this Mac's network.
        coreEnvironment = profilesDirectory.map {
            ProcessInfo.processInfo.environment.merging(
                ["SLUICE_LOG_DIR": $0.deletingLastPathComponent().appendingPathComponent("logs").path, "SLUICE_NETSTATE": "off"]
            ) { _, new in new }
        }
        self.attachment = attachment
        events = attachment == nil && discoverExisting ? .shared : AppEvents()
        let defaults = attachment?.preferences() ?? defaults
        self.defaults = defaults
        // The app's own model: what is hidden is read from its store, the windows' too.
        if discoverExisting { PrivacyDisplay.store = defaults }
        // Before any view reads the default Claude account's two keys.
        if discoverExisting { ClaudeDefaultAccount.migrate(defaults) }
        if let data = defaults.data(forKey: "subscriptionTraffic.v1"),
           let ledger = try? JSONDecoder().decode(SubscriptionTrafficLedger.self, from: data) { subscriptionTraffic = ledger }
        configPath = defaults.string(forKey: "configPath") ?? Core.defaultConfigPath
        autoStart = defaults.bool(forKey: "autoStart")
        ensureConfigExists()
        do {
            let store = try ProfileStore(baseDirectory: attachment?.config.deletingLastPathComponent() ?? profilesDirectory ?? Self.profilesDirectory, defaults: defaults,
                                         seed: URL(fileURLWithPath: configPath))
            profileStore = store
            profileNames = try store.names()
            profileKinds = Dictionary(uniqueKeysWithValues: profileNames.map { ($0, ((try? store.read($0)).map(ProfileKind.of)) ?? .custom) })
            configPath = store.url(for: store.activeName).path
            profileDirectoryMonitor = ProfileDirectoryMonitor(directory: store.baseDirectory) { [weak self] in
                self?.refreshProfilesInBackground()
            }
        } catch {
            lastActionError = error.localizedDescription
            loadFailure = error
        }
        events.perform = { [weak self] action in self?.perform(action) }
        if let loadFailure { fail(L("载入配置列表"), loadFailure) }
        refreshSummary()
        if attachment == nil && discoverExisting {
            // An expired or revoked license turns the proxy off.
            LicenseManager.shared.onLapse = { [weak self] in
                guard let self, self.isActive || self.displayedSystemProxyOn || self.displayedEnhancedModeOn else { return }
                _ = self.requestTakeover(.off, control: .systemProxy)
            }
        }
        if attachment == nil && discoverExisting {
            // Discovery has its own flag and prevents launching until reconciliation
            // finishes. It is not a start/apply operation: idle profiles remain editable.
            Task { await self.reconcileExistingCore() }
        } else { discovering = false }
        if let attachment {
            requestedPane = attachment.pane
            runningSummary = summary
            state = .starting
            if let file = attachment.nodeTests, let data = try? Data(contentsOf: file),
               let results = try? JSONDecoder().decode([NodeTestResult].self, from: data) {
                for result in results {
                    nodeTests[result.node] = result
                    nodeLatencies[result.node] = result.shownLatency
                }
            }
            appendLog(level: "APP", message: "attached to existing core at \(attachment.host):\(attachment.port)")
            events.post(NoticeCatalog.coreAttached)
            // There is no child stdout/log file in attach mode. Subscribe immediately;
            // the shared monitor reconnects this stream and consumes its log events.
            pollTask = Task { await self.poll() }
            Task {
                if let api, let status = try? await api.status() { privileged = status.uid == 0 }
            }
        }
    }

    /// Reconcile an orphan before reporting stopped or launching another process.
    private func reconcileExistingCore() async {
        defer {
            discovering = false
            startIfAutoStart()
            if !autoStart && !isActive { networkEnvironmentChanged() }
        }
        if (try? await NetworkExtensionController.shared.adoptConnected()) == true {
            networkExtensionActive = true; privileged = true; runningSummary = summary
            watchNetworkExtension()
            state = .running; pollTask = Task { await self.poll() }; return
        }
        let helperPID = (try? await HelperClient.status()) ?? 0
        // A core the previous app instance left running (it crashed or was force-quit) keeps the
        // proxy the user turned on: take it over instead of restarting it, when it runs this
        // profile and answers on its control API.
        if helperPID > 0, await adoptHelperCore(pid: helperPID) { return }
        if helperPID > 0 {
            rootPID = helperPID
            rootViaHelper = true
            privileged = true
            do { try await Core.stopRoot(pid: helperPID, viaHelper: true) }
            catch {
                failStart(NoticeCatalog.actionFailed(L("停止现有内核"), error))
                runningSummary = summary
                pollTask = Task { await self.poll() }
                return
            }
            rootPID = nil
            privileged = false
        }
        if let port = summary.apiPort {
            let client = APIClient(port: port)
            if let status = try? await client.status() {
                runningSummary = ConfigSummary(text: (try? String(contentsOfFile: status.config, encoding: .utf8)) ?? "")
                runningSummary?.enhancedMode = status.enhancedMode
                rootPID = status.pid
                privileged = status.uid == 0
                rootViaHelper = false
                do {
                    try await client.shutdown()
                    try await Core.waitForExit(pid: status.pid)
                    rootPID = nil
                    privileged = false
                    runningSummary = nil
                } catch {
                    state = .running
                    fail(L("停止现有内核"), error)
                    pollTask = Task { await self.poll() }
                    return
                }
            } else if (try? await client.policies()) != nil {
                // Older cores lack /v1/status. Identify the actual listener rather
                // than treating a 404 as proof that no core is running.
                let owners = ListenConflict.parseOwners(await ListenConflict.output(port: port))
                if let owner = owners.first(where: { $0.process == "sluice" }), let pid = Int32(exactly: owner.pid) {
                    rootPID = pid
                    privileged = true
                    rootViaHelper = false
                    do {
                        try await Core.stopRoot(pid: pid, viaHelper: false)
                        rootPID = nil
                        privileged = false
                    } catch {
                        failStart(NoticeCatalog.actionFailed(L("停止现有内核"), error))
                        pollTask = Task { await self.poll() }
                        return
                    }
                } else {
                    failStart(NoticeCatalog.actionFailed(L("停止现有内核"), raw: L("检测到运行中的内核，但无法确定其进程号")))
                    return
                }
            }
        }
        let pidFile = Core.logDir.appendingPathComponent("core.pid")
        if let text = try? String(contentsOf: pidFile, encoding: .utf8),
           let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0, Core.alive(pid) {
            let (_, command) = await runTool("/bin/ps", ["-p", String(pid), "-o", "comm="])
            if URL(fileURLWithPath: command.trimmingCharacters(in: .whitespacesAndNewlines)).lastPathComponent == "sluice" {
                rootPID = pid
                rootViaHelper = false
                privileged = true
                do {
                    try await Core.stopRoot(pid: pid, viaHelper: false)
                    rootPID = nil
                    privileged = false
                } catch {
                    failStart(NoticeCatalog.actionFailed(L("停止现有内核"), error))
                    pollTask = Task { await self.poll() }
                    return
                }
            }
        }
        state = .stopped
    }

    var api: APIClient? {
        if let attachment { return APIClient(port: attachment.port, host: attachment.host) }
        return (isActive ? (runningSummary ?? summary) : summary).apiPort.map { APIClient(port: $0) }
    }

    /// The core binary: bundled in the app, or else `developmentCore`.
    var coreBinary: URL? { findCore() }
    /// Where the core program is; none for isolated runs (window tests), where even reading the
    /// node list downloads what the profile's rules name.
    @ObservationIgnored var findCore: () -> URL? = {
        Bundle.main.url(forResource: "sluice", withExtension: nil) ?? Core.developmentCore
    }

    /// The core outside an app bundle (`swift run`, tests): $SLUICE_CORE, or else the newer
    /// of the repository's release and debug builds, so a stale build is never used over a
    /// fresh one.
    nonisolated static var developmentCore: URL? {
        if let env = ProcessInfo.processInfo.environment["SLUICE_CORE"], !env.isEmpty { return URL(fileURLWithPath: env) }
        // The repository is the nearest folder above this file with the core's Cargo.toml, so
        // moving this file between source folders never loses the core.
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while root.path != "/", !FileManager.default.fileExists(atPath: root.appendingPathComponent("Cargo.toml").path) {
            root.deleteLastPathComponent()
        }
        let target = root.appendingPathComponent("target")
        let modified = { (url: URL) in (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        return ["release", "debug"].map { target.appendingPathComponent("\($0)/sluice") }
            .filter { FileManager.default.isExecutableFile(atPath: $0.path) }
            .max { modified($0) < modified($1) }
    }

    private func ensureConfigExists() {
        guard configPath == Core.defaultConfigPath, !FileManager.default.fileExists(atPath: configPath) else { return }
        let url = URL(fileURLWithPath: configPath)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Core.starterConfig.write(to: url, atomically: true, encoding: .utf8)
    }

    func refreshSummary() {
        summary = ConfigSummary(text: (try? String(contentsOfFile: configPath, encoding: .utf8)) ?? "")
        let library = NodeLibrary.contents(of: nodeLibrary.read())
        let libraryHasNodes = !library.subscriptions.isEmpty || !library.nodes.isEmpty || !library.chains.isEmpty
        if hasNodes != (summary.hasNodes || libraryHasNodes) { hasNodes = summary.hasNodes || libraryHasNodes }
        refreshSystemProxy()
    }

    /// Whether any node is available to this profile: its own (older profiles) or the shared
    /// node library's, which is where custom profiles get theirs now.
    private(set) var hasNodes = false

    // Stored state the extensions in Core+*.swift read and write.
    var autoStarted = false
    private(set) var discovering = true
    var networkExtensionActive = false
    /// Chosen when quitting: leave the kill switch on, so guarded apps stay offline until Sluice runs again.
    var keepKillSwitchAfterQuit = true
    var startupError: String?
    /// The notice for why the core ended: its own `@problem` line, or a tunnel closed outside.
    var startupNotice: AppNotice?
    var fatalProblem: CoreProblem?
}
