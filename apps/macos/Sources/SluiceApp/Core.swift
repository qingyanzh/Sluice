import Combine
import AppKit
import Foundation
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
    func attach(_ live: LiveFeed) {
        guard subscription == nil else { return }
        subscription = live.objectWillChange.sink { [weak self] _ in
            guard let self else { return }
            if self.active { self.objectWillChange.send() } else { self.missed = true }
        }
    }
    func setActive(_ now: Bool) {
        guard now != active else { return }
        active = now
        if now && missed { missed = false; objectWillChange.send() }
    }
}

private struct PageActiveKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    /// False for a page kept alive while another page is shown.
    var pageActive: Bool {
        get { self[PageActiveKey.self] }
        set { self[PageActiveKey.self] = newValue }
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

    private(set) var state: State = .stopped {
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
    private var localProxyNamesCache: LocalProxyNames?
    struct PendingSelection { let option: String; let previous: String; let token: UUID }
    /// Selections shown in the interface before the core has confirmed them.
    var pendingSelections: [String: PendingSelection] = [:]
    var logs: [LogLine] { get { live.logs } set { live.logs = newValue } }
    var connections: [Connection] { get { live.connections } set { live.connections = newValue } }
    private(set) var activeConnections: [ActiveConnection] { get { live.activeConnections } set { live.activeConnections = newValue } }
    #if DEBUG
    /// Snapshot fixtures only: draw the pages as if the core were in `state`, without starting
    /// one (`ActivityVerdictCompareTests` renders the activity page in each network verdict).
    func previewState(_ state: State) { self.state = state }
    #endif
    private(set) var activeConnectionsError: String?
    private(set) var activeConnectionsLoaded = false
    var connectionsLoaded = false
    private(set) var policiesLoaded = false
    private(set) var displayedConnectionRates: [UInt64: DisplayedRates] { get { live.displayedConnectionRates } set { live.displayedConnectionRates = newValue } }
    private(set) var eventsConnected = false
    var testingNodes: Set<String> = []
    /// Progress of "确认出口地区": nodes checked and the total, while it runs.
    private(set) var confirmingRegions: (done: Int, total: Int)?
    var nodeTests: [String: NodeTestResult] = [:]
    var nodeLatencies: [String: Int] = [:]
    var catalogNodes: [SubscriptionNode] = []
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
    var subscriptions: [SubscriptionStatus] = []
    /// Node changes not yet dismissed on the subscription page, newest first.
    var subscriptionNotices: [SubscriptionNotice] = []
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
    private var lastSubscriptionPoll = Date.distantPast
    private var lastProblemPoll = Date.distantPast
    var catalogRevision = UUID()
    var nodeTestTokens: [String: UUID] = [:]
    var groupTestTasks: [String: Task<Void, Never>] = [:]
    var groupTestTokens: [String: UUID] = [:]
    var groupPendingOptions: [String: Set<String>] = [:]
    /// Nodes of a batch test not started yet, last one first; started as earlier tests finish.
    private var batchQueue: [String] = []
    private var batchPath = ""
    private(set) var batchPendingNodes: Set<String> = []
    /// Node test results waiting to be applied together (see `flushNodeResults`).
    private var pendingNodeResults: [NodeResultEntry] = []
    private var nodeResultFlush: Task<Void, Never>?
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
                        guard family.matches(info.ip) else { throw APIError(message: "返回的 IP 地址类型不匹配，请重启新版代理服务后重试") }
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
        case .showAccounts: AppWindows.showSettings?(.features)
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
    private(set) var privileged = false
    /// Smoothed display values. Charts below retain the accepted raw samples.
    private(set) var displayedRates: DisplayedRates { get { live.displayedRates } set { live.displayedRates = newValue } }
    private(set) var traffic: Traffic? { get { live.traffic } set { live.traffic = newValue } }
    /// Last 60 raw per-second samples, oldest first, with stable timestamp IDs.
    private(set) var rateHistory: [TrafficRatePoint] { get { live.rateHistory } set { live.rateHistory = newValue } }
    private(set) var stats: TrafficStats? { get { live.stats } set { live.stats = newValue } }
    private(set) var statsFallback = false
    private(set) var statsHistory: [TrafficRatePoint] { get { live.statsHistory } set { live.statsHistory = newValue } }
    private(set) var statsError: String?
    /// Outbound mode reported by the core: "rule", "direct" or "global".
    var mode = "rule"
    var globalRoute: GlobalRoute?
    var switchingProfile: String?
    private(set) var changingMode = false
    private(set) var changingGlobalRoute = false
    var canChangeRouting: Bool {
        !changingMode && !changingGlobalRoute && switchingProfile == nil && state != .starting
            && !validatingStart && !reloading && !restarting && !takeoverBusy && !updatingProxyChain
    }
    private(set) var automaticLatencyRemaining = 0
    private(set) var automaticLatencyTotal = 0
    var isMeasuringLatency: Bool { automaticLatencyTotal > 0 || !testingGroups.isEmpty || !testingNodes.isEmpty }
    var automaticLatencyEnabled = false
    private var automaticLatencyTask: Task<Void, Never>?
    private var automaticLatencyGeneration = UUID()
    private var automaticTestingNames: Set<String> = []
    var automaticMeasuredAt: [String: Date] = [:]
    var catalogLoadedAt: Date?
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
    private(set) var restarting = false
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
    /// A notice's “编辑节点范围”: the nodes page opens the active profile's node scope sheet.
    var requestedNodeScope = false
    /// The control the getting-started guide points at (`guideAnchor`), until it is used.
    var guideFocus: GuideAnchor?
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
    private let defaults: UserDefaults
    let attachment: E2ELaunch?
    private var process: Process?
    var profileStore: ProfileStore?
    private var profileDirectoryMonitor: ProfileDirectoryMonitor?
    /// Root core (enhanced mode), started by the helper or the admin prompt; followed via its log file.
    private var rootPID: Int32?
    private var rootViaHelper = false
    private var rootLog = Core.logDir.appendingPathComponent("core.log").path
    private var logTail = CoreLogTail()
    private var logReadID: UUID?
    private var logReadTask: Task<Void, Never>?
    private var logSessionID = UUID()
    var stopping = false
    /// The core is stopped only to start again (a switch that restarts it): the kill switch
    /// stays on in between, so apps cannot open direct connections in that gap.
    var holdKillSwitchThroughStop = false
    private var pollTask: Task<Void, Never>?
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
    private var eventTask: Task<Void, Never>?
    private var eventRefreshTask: Task<Void, Never>?
    /// The policy refresh a `policies` event asked for; events arriving meanwhile share it.
    private var policyEventTask: Task<Void, Never>?
    /// The poll loop's wait while events flow; ended early when the event stream drops.
    private var pollNap: Task<Void, Never>?
    /// How long the poll loop waits between rounds while events carry the live state.
    static let eventPollInterval: Duration = .seconds(5)
    var monitoringID = UUID()
    var controlGeneration: UUID { monitoringID }
    func acceptsControlReply(path: String, generation: UUID) -> Bool {
        !Task.isCancelled && state == .running && configPath == path && monitoringID == generation
    }
    var systemProxyRefreshID = UUID()
    private var activeConnectionObservers: Set<String> = []
    private var observingActiveConnections: Bool { !activeConnectionObservers.isEmpty }
    /// Request tables showing recent requests: while one is visible and a request in it is
    /// still open, the recent list is read with every traffic tick so its rates stay current.
    private var recentRateObservers: Set<String> = []
    private var visibleWindows: Set<String> = ["main"]
    private(set) var windowVisible = true
    var runningSummary: ConfigSummary?
    private var requestsDirty = true
    private var latencyRevision = 0
    private var outputLines = CoreLogLines()
    private var nextID = 0
    private let maxLines = 2000
    // Prefer the API until the core explicitly reports 404.
    var usesConnectionAPI = true
    var clearedConnectionIDs: Set<Connection.ID> = []
    private var rateSource = LiveRateSource()
    private var trafficPollTask: Task<Traffic, Error>?
    private var pollHistory = TrafficHistory()
    private var lastEventTimeMs: UInt64?
    private var policyRateHistory: [TrafficStatsSample] = []
    private var connectionRatesSampleAt: Date?
    private var activeSnapshotChanges: Set<UInt64> = []
    private var activeRefreshInFlight = false
    private var activeRefreshID = UUID()
    private var connectionsRefreshID = UUID()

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
                self?.refreshProfiles()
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
                    nodeLatencies[result.node] = result.ok ? (result.latencyMs ?? -1) : -1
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
    var coreBinary: URL? {
        if let bundled = Bundle.main.url(forResource: "sluice", withExtension: nil) { return bundled }
        return Self.developmentCore
    }

    /// The core outside an app bundle (`swift run`, tests): $SLUICE_CORE, or else the newer
    /// of the repository's release and debug builds, so a stale build is never used over a
    /// fresh one.
    nonisolated static var developmentCore: URL? {
        if let env = ProcessInfo.processInfo.environment["SLUICE_CORE"], !env.isEmpty { return URL(fileURLWithPath: env) }
        let target = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("target")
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

    // MARK: lifecycle

    var autoStarted = false
    private(set) var discovering = true

    /// Auto-start uses the same complete takeover action as the two UI switches.
    func startIfAutoStart() { requestAutoStart() }

    var networkExtensionActive = false
    /// Chosen when quitting: leave the kill switch on, so guarded apps stay offline until Sluice runs again.
    var keepKillSwitchAfterQuit = true
    /// The Network Extension backend carries enhanced mode (it has its own kill switch).
    var networkExtensionUsed: Bool { networkExtensionActive }
    var isActive: Bool { networkExtensionActive || attachment != nil || process != nil || rootPID != nil }

    nonisolated static let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Sluice")

    func start(resetProblemHistory: Bool = true) {
        guard !discovering, !isActive else { return }
        if resetProblemHistory { resetProblemsForUserAction() }
        refreshSummary()
        guard FileManager.default.fileExists(atPath: configPath) else {
            failStart(NoticeCatalog.notice(for: CoreProblem(code: NoticeCode.configMissing.rawValue, raw: configPath)))
            return
        }
        guard summary.apiPort != nil else {
            failStart(NoticeCatalog.apiListenMissing)
            return
        }
        guard let binary = coreBinary else {
            failStart(NoticeCatalog.coreMissing)
            return
        }

        usesConnectionAPI = true
        outputLines = CoreLogLines()
        startupError = nil
        startupNotice = nil
        fatalProblem = nil
        enhancedEndedUnexpectedly = false
        resetStats()
        runningSummary = summary

        if summary.enhancedMode, summary.networkExtension {
            startNetworkExtension()
            return
        }
        if summary.enhancedMode {
            startPrivileged()
            return
        }
        let p = Process()
        p.executableURL = binary
        p.arguments = ["run", configPath]
        p.environment = coreEnvironment
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
        } catch {
            failStart(NoticeCatalog.actionFailed(L("启动内核"), error))
            return
        }
        process = p
        // A core run without the helper reaches the protected log store through the app.
        let forwarder = ProtectedLogForwarder.shared
        forwarder.append(.core, Data("\n=== Sluice started the core at \(ISO8601DateFormatter().string(from: Date())) ===\n".utf8))
        // Read through EOF before reporting exit, so short-lived startup errors are
        // always ingested before the failure is presented. The main queue preserves order.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            while true {
                let data = pipe.fileHandleForReading.availableData
                if data.isEmpty { break }
                forwarder.append(.core, data)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.process === p else { return }
                    self.ingest(data)
                }
            }
            p.waitUntilExit()
            let code = p.terminationStatus
            DispatchQueue.main.async { [weak self] in
                guard let self, self.process === p else { return }
                self.exited(code: code)
            }
        }
        stopping = false
        state = .starting
        appendLog(level: "APP", message: "started core \(binary.path) with \(configPath)")
        events.post(NoticeCatalog.coreStarted)
        pollTask = Task { await self.poll() }
    }

    /// macOS's own kill switch for the system tunnel (`includeAllNetworks`): strict mode with
    /// the kill switch on and something to guard. Read only when the tunnel connects.
    var networkExtensionIncludesAll: Bool {
        let guards = guardSettings
        return KillSwitchPolicy.networkExtensionIncludesAll(blockIPv6Bypass: guards.blockIPv6Bypass,
            strict: guards.strict, killSwitch: guards.killSwitch, hasGuards: !guards.entries.isEmpty)
    }

    private func startNetworkExtension() {
        state = .starting; stopping = false; networkExtensionActive = true; privileged = true
        watchNetworkExtension()
        Task {
            do {
                try await EnhancedModePreflight.check(readConfig())
                try await NetworkExtensionController.shared.start(path: configPath, includeAllNetworks: networkExtensionIncludesAll)
                pollTask = Task { await self.poll() }
            } catch {
                networkExtensionActive = false; privileged = false
                lastActionError = error.localizedDescription
                failStart(NoticeCatalog.actionFailed(L("启动增强模式"), error))
            }
        }
    }

    /// The tunnel can end without Sluice: turned off in System Settings, replaced by another
    /// VPN, or the extension exiting. The app must not keep showing it as running.
    private func watchNetworkExtension() {
        NetworkExtensionController.shared.onStatusChange = { [weak self] status in
            guard let self else { return }
            guard NetworkExtensionLiveness.ended(status: status, active: self.networkExtensionActive,
                                                 stopping: self.stopping, running: self.state == .running) else { return }
            self.startupNotice = NoticeCatalog.tunnelDisconnected
            self.appendLog(level: "WARN", message: "network extension tunnel disconnected outside Sluice")
            self.exited(code: 1)
        }
    }

    /// Strict mode or the kill switch changed while the system tunnel runs: macOS reads
    /// `includeAllNetworks` only when the tunnel connects, so it is restarted with the new value.
    func reconfigureNetworkExtensionIfNeeded() {
        guard networkExtensionActive, state == .running, !stopping, !restarting,
              let started = NetworkExtensionController.shared.startedIncludeAllNetworks,
              started != networkExtensionIncludesAll else { return }
        appendLog(level: "APP", message: "restarting the system tunnel: includeAllNetworks \(started) → \(!started)")
        restart()
    }

    /// Only the once-approved helper may start a privileged core. Do not silently
    /// fall back to a fresh administrator password prompt on every attempt.
    private func startPrivileged() {
        state = .starting
        stopping = false
        logTail = CoreLogTail(); logSessionID = UUID()
        Task {
            do {
                // The kill switch goes on before anything can fail, so a start that fails
                // (preflight, helper, the core itself) leaves guarded traffic held back.
                try await HelperClient.checkReady()
                await engageKillSwitchIfWanted()
                try await EnhancedModePreflight.check(readConfig())
                let (pid, log) = try await HelperClient.start(config: configPath)
                rootStarted(pid: pid, log: log, viaHelper: true)
            } catch {
                let message = "增强模式启动失败：\(error.localizedDescription)"
                appendLog(level: "ERROR", message: message)
                announceHeldKillSwitch()
                if !suppressProblemPopup, HelperPrompt.handle(error, retry: { self.start() }) { state = .stopped; return }
                lastActionError = message
                failStart(NoticeCatalog.actionFailed(L("启动增强模式"), error))
            }
        }
    }

    /// Adopts the helper's running core: same PID on the control API, same profile, and the
    /// helper hands over its ownership. Anything else falls back to stopping it.
    private func adoptHelperCore(pid: Int32) async -> Bool {
        guard attachment == nil, let port = summary.apiPort else { return false }
        guard let status = try? await APIClient(port: port).status(), status.pid == pid,
              URL(fileURLWithPath: status.config).standardizedFileURL == URL(fileURLWithPath: configPath).standardizedFileURL,
              (try? await HelperClient.adopt()) == pid else { return false }
        runningSummary = summary
        runningSummary?.enhancedMode = status.enhancedMode
        logTail = CoreLogTail(); logSessionID = UUID()
        state = .starting
        rootStarted(pid: pid, log: HelperClient.coreLogPath, viaHelper: true)
        appendLog(level: "APP", message: "took over core \(pid) that kept running after the app ended")
        events.post(NoticeCatalog.coreAttached)
        return true
    }

    private func rootStarted(pid: Int32, log: String, viaHelper: Bool) {
        rootPID = pid
        rootLog = log
        rootViaHelper = viaHelper
        privileged = true
        appendLog(level: "APP", message: "started core as root (pid \(pid)\(viaHelper ? ", via helper" : "")) with \(configPath)")
        events.post(NoticeCatalog.coreStartedPrivileged)
        pollTask = Task { await self.poll() }
    }

    /// Asks whoever started the root core to stop it. Nonisolated: `stopForQuit` blocks the
    /// main thread waiting for it, so it must never need the main actor.
    nonisolated static func stopRoot(pid: Int32, viaHelper: Bool) async throws {
        // An invalid PID must not stop the helper's current core (or signal a
        // process group through the administrator-prompt fallback).
        guard pid > 0 else { throw APIError(message: "invalid core PID: \(pid)") }
        if viaHelper {
            try await HelperClient.stop()
        } else {
            _ = try await Privileged.run("kill -INT \(pid)")
        }
        try await waitForExit(pid: pid)
    }

    /// A shutdown response only acknowledges the request. Keep ownership until
    /// the actual core exits and releases its listeners, including during restart.
    nonisolated static func waitForExit(pid: Int32, timeout: Duration = .seconds(12)) async throws {
        guard pid > 0 else { throw APIError(message: "invalid core PID: \(pid)") }
        let deadline = ContinuousClock.now + timeout
        while alive(pid), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard !alive(pid) else { throw APIError(message: "内核停止超时 (pid \(pid))") }
    }

    /// Read and split a bounded tail away from the MainActor. A stale read can
    /// never append one process's output to the replacement process's session.
    private func followLog(flush: Bool = false) async {
        guard let pid = rootPID else { return }
        let path = rootLog, session = logSessionID
        while let inFlight = logReadTask {
            await inFlight.value
            // Stopping must read again after an earlier poll, so the final error
            // and partial line are not lost when those two callers overlap.
            guard flush else { return }
        }
        guard rootPID == pid, logSessionID == session else { return }
        let cursor = logTail, readID = UUID()
        logReadID = readID
        let task = Task {
            defer {
                if logReadID == readID { logReadID = nil; logReadTask = nil }
            }
            let (next, result) = await Task.detached(priority: .utility) {
                var next = cursor
                let result = next.read(path: path, flush: flush)
                return (next, result)
            }.value
            guard rootPID == pid, rootLog == path, logSessionID == session else { return }
            logTail = next
            if result.skipped { appendLog(level: "INFO", message: "日志已轮转或积压过多，已从最近的日志继续") }
            for line in result.lines { parse(line) }
        }
        logReadTask = task
        await task.value
    }

    /// kill(pid, 0) on a root process from a user process fails with EPERM while it lives.
    nonisolated private static func alive(_ pid: Int32) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    func stop() {
        guard attachment == nil, !stopping else { return }
        if networkExtensionActive {
            stopping = true
            Task {
                do { try await NetworkExtensionController.shared.waitUntilStopped(); networkExtensionActive = false; exited(code: 0) }
                catch { stopping = false; fail(L("停止系统隧道"), error) }
            }
            return
        }
        if let pid = rootPID {
            stopping = true
            let viaHelper = rootViaHelper
            Task {
                do {
                    if !viaHelper, let api, (try? await api.status())?.pid == pid {
                        try await api.shutdown()
                        try await Core.waitForExit(pid: pid)
                    } else {
                        try await Core.stopRoot(pid: pid, viaHelper: viaHelper)
                    }
                    if rootPID == pid {
                        await followLog(flush: true)
                        if rootPID == pid { exited(code: 0) }
                    }
                } catch {
                    guard rootPID == pid else { return }
                    stopping = false
                    fail(L("停止"), error)
                }
            }
            return
        }
        guard let p = process else { return }
        stopping = true
        p.interrupt()
        Task {
            let deadline = ContinuousClock.now + .seconds(3)
            while p.isRunning && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(100)) }
            if p.isRunning { p.terminate() }
            do { try await Core.waitForExit(pid: p.processIdentifier) }
            catch {
                guard process === p else { return }
                stopping = false
                fail(L("停止"), error)
            }
        }
    }

    func restart() {
        guard attachment == nil else { return }
        guard !restarting else { return }
        guard isActive else { return start() }
        restarting = true
        // The system proxy names the listener ports: after a restart that may have moved them,
        // point it at the new ones, or macOS keeps sending traffic to ports nobody listens on.
        let proxyWasOn = systemProxyOn
        stop()
        Task {
            defer { restarting = false }
            let deadline = Date().addingTimeInterval(20)
            while isActive && Date() < deadline { try? await Task.sleep(for: .milliseconds(100)) }
            guard !isActive else { lastActionError = L("内核停止超时"); report(NoticeCatalog.coreStopTimeout); return }
            start()
            guard proxyWasOn else { return }
            let ready = Date().addingTimeInterval(30)
            while state == .starting && Date() < ready { try? await Task.sleep(for: .milliseconds(100)) }
            await restoreSystemProxyAfterRestart()
        }
    }

    private func restoreSystemProxyAfterRestart() async {
        guard state == .running, !networkExtensionActive, pendingTakeover == nil else { return }
        do {
            try await HelperClient.ensureReady()
            try await writeSystemProxy(true, using: takeoverSystem)
            refreshSystemProxy()
        } catch {
            if !HelperPrompt.handle(error, retry: { [weak self] in Task { await self?.restoreSystemProxyAfterRestart() } }) {
                fail(L("重启后恢复系统代理"), error)
            }
        }
    }

    /// Synchronous stop used when the app quits, so the child never outlives it.
    func stopForQuit() {
        if let attachment {
            defaults.removePersistentDomain(forName: attachment.preferenceDomain)
            pollTask?.cancel()
            trafficPollTask?.cancel()
            eventTask?.cancel()
            eventRefreshTask?.cancel()
            return
        }
        HelperClient.restoreSystemProxySynchronously(ifNeeded: systemProxyOn)
        if EgressGuardState.shared.killSwitchOn, !keepKillSwitchAfterQuit { HelperClient.setKillSwitchSynchronously(enabled: false, tunnelSource: tunnelSource) }
        if networkExtensionActive { NetworkExtensionController.shared.stop(); return }
        if let pid = rootPID {
            if rootViaHelper {
                HelperClient.stopSynchronously()
                return
            }
            let sema = DispatchSemaphore(value: 0)
            let viaHelper = rootViaHelper
            Task.detached {
                try? await Core.stopRoot(pid: pid, viaHelper: viaHelper)
                sema.signal()
            }
            // Quitting must stay quick even if the root core hangs: give it 8 s, then go.
            _ = sema.wait(timeout: .now() + 8)
            return
        }
        guard let p = process else { return }
        stopping = true
        p.interrupt()
        let deadline = Date().addingTimeInterval(2)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { p.terminate() }
        // SIGINT 2 s, SIGTERM 3 s, SIGKILL: quitting never waits more than ~7 s on a stuck core.
        let termDeadline = Date().addingTimeInterval(3)
        while p.isRunning && Date() < termDeadline { usleep(50_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        let killDeadline = Date().addingTimeInterval(2)
        while p.isRunning && Date() < killDeadline { usleep(50_000) }
        if !p.isRunning { p.waitUntilExit() }
    }

    private func exited(code: Int32, statusKnown: Bool = true) {
        let wasStopping = stopping
        enhancedEndedUnexpectedly = !wasStopping && code != 0 && rootPID != nil && attachment == nil
        if let last = outputLines.finish() { parse(last) }
        pollTask?.cancel()
        eventTask?.cancel()
        eventTask = nil
        eventRefreshTask?.cancel()
        eventRefreshTask = nil
        runningSummary = nil
        setEventsConnected(false)
        activeConnections = []
        activeConnectionsError = nil
        savePresentation()
        cancelAutomaticLatencyTests()
        process = nil
        networkExtensionActive = false
        rootPID = nil
        privileged = false
        stopping = false
        traffic = nil
        rateHistory = []
        displayedRates = DisplayedRates()
        resetStats()
        appendLog(level: "APP", message: statusKnown ? "core exited with status \(code)" : "core process ended; exit status unavailable")
        if wasStopping || code == 0 {
            state = .stopped
            if !wasStopping { events.post(NoticeCatalog.coreStopped) }
        } else {
            // What the core said as it ended (`@problem`), else that it exited.
            var notice = startupNotice ?? NoticeCatalog.coreExited(status: statusKnown ? code : nil)
            if startupNotice == nil { notice.raw = startupError }
            if attachment == nil {
                ReportCenter.shared.coreExited(status: statusKnown ? code : nil, reason: startupError)
                announceHeldKillSwitch()
            }
            if notice.code == .listenInUse, let port = fatalProblem?.port {
                // Names the program that holds the port before saying so.
                state = .failed(notice.title)
                Task {
                    if let owner = ListenConflict.parseOwners(await ListenConflict.output(port: port)).first {
                        notice.reason = L("占用进程：\(owner.process)（\(owner.pid)）")
                    }
                    report(notice)
                }
            } else {
                failStart(notice)
            }
        }
        refreshSystemProxy()
        if !wasStopping { networkEnvironmentChanged() }
        // A crash or an outside shutdown keeps the kill switch on; only a stop the user
        // asked for (not a restart) lifts it.
        if wasStopping, !restarting, !holdKillSwitchThroughStop {
            Task { await releaseKillSwitch() }
            // A stop the user asked for: the system proxy is no longer Sluice's to keep.
            proxyClaimed = false
        }
    }

    private func resetStats() {
        setEventsConnected(false)
        stats = nil
        statsFallback = false
        statsHistory = []
        statsError = nil
        trafficPollTask?.cancel()
        trafficPollTask = nil
        pollHistory = TrafficHistory()
        lastEventTimeMs = nil
        policyRateHistory = []
        displayedRates = DisplayedRates()
        displayedConnectionRates = [:]
        connectionRatesSampleAt = nil
        activeConnectionsLoaded = false
        connectionsLoaded = false
        policiesLoaded = false
    }

    private func setEventsConnected(_ connected: Bool) {
        guard rateSource.connected != connected else { return }
        rateSource.setConnected(connected)
        eventsConnected = connected
        // The poll loop waits longer while events flow; it takes over again at once.
        if !connected { pollNap?.cancel() }
        // Never derive a rate across a source handoff or a core counter reset.
        pollHistory = TrafficHistory()
        if connected {
            trafficPollTask?.cancel()
            trafficPollTask = nil
        }
    }

    private func sampleTraffic(_ api: APIClient) async {
        guard let lease = rateSource.lease(for: .poll) else { return }
        let generation = monitoringID
        let task = Task { try await api.traffic() }
        trafficPollTask = task
        defer { if rateSource.accepts(lease) { trafficPollTask = nil } }
        guard let now = try? await task.value, !Task.isCancelled,
              monitoringID == generation, rateSource.accepts(lease) else { return }
        let time = Date()
        let reset = traffic.map { now.up < $0.up || now.down < $0.down } ?? false
        pollHistory.record(now, at: time)
        if reset {
            rateHistory = []; statsHistory = []; policyRateHistory = []
            displayedRates = DisplayedRates()
        }
        if let sample = pollHistory.samples.last, sample.time == time {
            recordRates(up: sample.up, down: sample.down, traffic: now, at: time)
            statsHistory = pollHistory.samples
        }
        traffic = now
    }

    /// All live rates, counts and histories pass through the selected source.
    private func recordRates(up: Double, down: Double, traffic: Traffic, at time: Date,
                             statsSample: TrafficStatsSample? = nil) {
        self.traffic = traffic
        displayedRates.update(up: up, down: down)
        rateHistory.append(TrafficRatePoint(time: time, up: up, down: down))
        rateHistory = Array(rateHistory.suffix(60))
        statsHistory.append(TrafficRatePoint(time: time, up: up, down: down))
        statsHistory = Array(statsHistory.filter { time.timeIntervalSince($0.time) < 600 }.suffix(600))
        if let statsSample {
            policyRateHistory = Array((policyRateHistory.filter { $0.timeMs < statsSample.timeMs } + [statsSample]).suffix(600))
        }
        if let stats {
            self.stats = TrafficStats(up: traffic.up, down: traffic.down, active: traffic.active,
                                      policies: stats.policies, nodes: stats.nodes, history: policyRateHistory)
        }
    }

    private func sampleStats(_ api: APIClient) async {
        guard !statsFallback else { return }
        let generation = monitoringID
        let trafficRevision = subscriptionTrafficRevision
        // Stats polls supply policy/node totals. They must never rewind live
        // counters or overwrite the history assembled from accepted traffic ticks.
        let lease = rateSource.lease(for: .poll)
        do {
            let fresh = try await api.stats()
            guard !Task.isCancelled, monitoringID == generation else { return }
            statsFallback = fresh == nil
            if let fresh {
                if let lease, rateSource.accepts(lease) {
                    // The core's raw policy history is authoritative while polling.
                    // A response crossing either handoff can supply metadata only.
                    policyRateHistory = Array(fresh.history.suffix(600))
                }
                stats = TrafficStats(up: traffic?.up ?? 0, down: traffic?.down ?? 0,
                                     active: traffic?.active ?? 0,
                                     policies: fresh.policies, nodes: fresh.nodes, history: policyRateHistory)
                if !resettingSubscriptionTraffic, trafficRevision == subscriptionTrafficRevision {
                    var ledger = subscriptionTraffic
                    ledger.record(nodes: fresh.nodes, run: subscriptionTrafficRun)
                    if ledger != subscriptionTraffic { subscriptionTraffic = ledger; saveSubscriptionTraffic() }
                }
            }
            statsError = nil
        } catch {
            guard !Task.isCancelled, monitoringID == generation else { return }
            statsError = "统计刷新失败：\(error.localizedDescription)"
        }
    }

    private func refreshConnections(_ api: APIClient) async {
        guard usesConnectionAPI else { return }
        let generation = monitoringID
        let refreshID = UUID()
        connectionsRefreshID = refreshID
        do {
            let fresh = try await api.connections()
            guard !Task.isCancelled, state == .running, monitoringID == generation,
                  connectionsRefreshID == refreshID else { return }
            if let fresh {
                let next = Self.mergedConnections(old: connections, fresh: fresh.filter { !clearedConnectionIDs.contains($0.id) }, limit: maxLines)
                if connections != next { connections = next }
            } else {
                usesConnectionAPI = false
                connections = logs.compactMap { connection(from: $0) }
            }
            if !connectionsLoaded { connectionsLoaded = true }
        } catch { /* Preserve the last good snapshot on a transient failure. */ }
    }

    private func refreshActiveConnections(_ api: APIClient) async {
        let generation = monitoringID
        let refreshID = UUID()
        activeRefreshID = refreshID
        activeSnapshotChanges = []
        activeRefreshInFlight = true
        defer {
            if activeRefreshID == refreshID {
                activeRefreshInFlight = false
                activeSnapshotChanges = []
            }
        }
        do {
            let fresh = try await api.activeConnections()
            guard !Task.isCancelled, state == .running, monitoringID == generation,
                  activeRefreshID == refreshID else { return }
            let merged = ActiveConnection.reconcile(fresh, current: activeConnections, changedIDs: activeSnapshotChanges)
            if activeConnections != merged { activeConnections = merged }
            if !activeConnectionsLoaded { activeConnectionsLoaded = true }
            let now = Date()
            if connectionRatesSampleAt.map({ now.timeIntervalSince($0) >= 0.75 }) ?? true {
                displayedConnectionRates = Dictionary(uniqueKeysWithValues: merged.map { connection in
                    var rates = displayedConnectionRates[connection.id] ?? DisplayedRates()
                    rates.update(up: Double(connection.rateUp), down: Double(connection.rateDown))
                    return (connection.id, rates)
                })
                connectionRatesSampleAt = now
            }
            activeConnectionsError = nil
        } catch {
            guard !Task.isCancelled, state == .running, monitoringID == generation else { return }
            guard activeRefreshID == refreshID else { return }
            activeConnectionsError = "活动连接刷新失败：\(error.localizedDescription)"
        }
    }

    /// Reads the core's current problems into the event list.
    func refreshProblems(_ api: APIClient) async {
        let path = configPath, generation = controlGeneration
        guard let problems = try? await api.problems(), acceptsControlReply(path: path, generation: generation) else { return }
        receiveProblems(problems)
    }

    /// The core's problems now: kept for pages that show one beside its subject, and synced
    /// into the event list.
    func receiveProblems(_ problems: [CoreProblem]) {
        if coreProblems != problems { coreProblems = problems }
        events.sync(problems: problems)
    }

    /// Why the node catalog could not be read, for the nodes and policy pages (their empty view and
    /// status line): the catalog read's own problem for the subscription its warning names, as the
    /// core classified it (“订阅「机场 Alpha」的服务器无法连接”). Not the running core's problems:
    /// another source and another moment. Without such a problem (no core binary, the page's own
    /// read, an unclassified warning) the warning is explained as it is (test VM, 2026-12-07).
    func catalogFailureText(_ failure: String) -> String {
        let named = catalogProblems.first { problem in
            guard let subject = problem.subject, ["subscription", "template"].contains(subject.kind),
                  problem.code.hasPrefix("fetch.") || problem.code.hasPrefix("file.") else { return false }
            return failure.split(separator: "\n").contains { $0.hasPrefix(subject.name + ": ") }
        }
        return named.map { NoticeCatalog.notice(for: $0).title } ?? NoticeCatalog.explain(failure).title
    }

    /// What is wrong with a subscription (or template) by name, worded by the catalog.
    func problem(forSubscription name: String) -> AppNotice? {
        let mine = coreProblems.filter { ["subscription", "template"].contains($0.subject?.kind) && $0.subject?.name == name }
        return (mine.first { $0.code.hasPrefix("fetch.") || $0.code.hasPrefix("file.") } ?? mine.first).map(NoticeCatalog.notice(for:))
    }

    private func followEvents(_ api: APIClient) async {
        var backoff: Double = 1
        let generation = monitoringID
        while !Task.isCancelled, monitoringID == generation,
              MonitoringPolicy.shouldFollowEvents(state: state, windowVisible: windowVisible) {
            let started = Date()
            do {
                try await api.events {
                    try Task.checkCancellation()
                    guard self.monitoringID == generation,
                          MonitoringPolicy.shouldFollowEvents(state: self.state, windowVisible: self.windowVisible) else { throw CancellationError() }
                    self.setEventsConnected(true)
                    // Reconcile events missed during a disconnect before consuming new frames.
                    await self.refreshConnections(api)
                    await self.refreshActiveConnections(api)
                    await self.refreshScriptNotifications(api)
                    await self.refreshProblems(api)
                    await self.refreshRouting(api)
                } receive: { frame in
                    guard self.monitoringID == generation,
                          MonitoringPolicy.shouldFollowEvents(state: self.state, windowVisible: self.windowVisible) else { throw CancellationError() }
                    try await self.receiveEvent(frame, api: api)
                }
            } catch {
                guard !Task.isCancelled, monitoringID == generation else { return }
                setEventsConnected(false)
                eventRefreshTask?.cancel()
                eventRefreshTask = nil
                requestsDirty = true
            }
            if Date().timeIntervalSince(started) > 30 { backoff = 1 }
            do { try await Task.sleep(for: .seconds(backoff)) } catch { return }
            backoff = min(backoff * 2, 30)
        }
    }

    private func receiveEvent(_ frame: SSEFrame, api: APIClient) async throws {
        try Task.checkCancellation()
        let data = Data(frame.data.utf8)
        let decoder = JSONDecoder()
        switch frame.event {
        case "connectivity":
            if let event = try? decoder.decode(CoreConnectivityEvent.self, from: data) { receiveCoreNetworkEvent(event) }
            await refreshCoreNetwork(api)
        case "notification":
            if let note = try ScriptNotification.decode(frame) { receiveScriptNotification(note) }
        case "script_updated":
            let value = try decoder.decode([String: String].self, from: data)
            events.post(NoticeCatalog.scriptUpdated(value["name"] ?? ""))
            Task { await refreshScripts() }
        case "traffic":
            guard rateSource.source == .events else { return }
            let event = try decoder.decode(TrafficEvent.self, from: data)
            guard lastEventTimeMs.map({ event.timeMs > $0 }) ?? true else { return }
            lastEventTimeMs = event.timeMs
            let time = Date(timeIntervalSince1970: Double(event.timeMs) / 1000)
            recordRates(up: Double(event.up), down: Double(event.down),
                        traffic: Traffic(up: event.totalUp, down: event.totalDown, active: event.active),
                        at: time, statsSample: TrafficStatsSample(timeMs: event.timeMs, up: event.up,
                                                                down: event.down, policies: event.policies))
            if !recentRateObservers.isEmpty, connections.contains(where: { $0.endMs == nil && $0.outbound != "REJECT" }) {
                requestsDirty = true
            }
            refreshEventSnapshots(api)
        case "conn_open":
            let connection = try decoder.decode(ActiveConnection.self, from: data)
            if activeRefreshInFlight { activeSnapshotChanges.insert(connection.id) }
            activeConnections.removeAll { $0.id == connection.id }
            activeConnections.append(connection)
            activeConnections.sort(by: ActiveConnection.displayOrder)
            requestsDirty = true
        case "conn_close":
            let connection = try decoder.decode(ActiveConnection.self, from: data)
            if activeRefreshInFlight { activeSnapshotChanges.insert(connection.id) }
            activeConnections.removeAll { $0.id == connection.id }
            displayedConnectionRates.removeValue(forKey: connection.id)
            requestsDirty = true
        case "guard":
            Task { await refreshGuardStatus() }
        case "takeover":
            receiveRouteTakeover(data)
        case "problems":
            receiveProblems(try decoder.decode([CoreProblem].self, from: data))
        case "policies":
            guard policyEventTask == nil else { return }
            let generation = monitoringID
            policyEventTask = Task {
                defer { if monitoringID == generation { policyEventTask = nil } }
                await refreshRouting(api)
            }
        case "log":
            let log = try decoder.decode(LogEvent.self, from: data)
            let time = Self.clock.string(from: Date(timeIntervalSince1970: Double(log.timeMs) / 1000))
            let line = appendLog(time: time, level: log.level, message: log.message, coalesce: log.level != "ERROR")
            // Routing decisions include rejected requests, which have no active event.
            // A log event invalidates the recent snapshot as well.
            requestsDirty = true
            if !usesConnectionAPI, let connection = connection(from: line) {
                connections.append(connection)
                if connections.count > maxLines { connections.removeFirst(connections.count - maxLines) }
            }
        default: break
        }
    }

    /// SSE carries counters at open/close only. While the activity tab is visible,
    /// fetch its rates after traffic events. Coalesce snapshot requests so a slow
    /// endpoint never blocks delivery of logs or connection events.
    private func refreshEventSnapshots(_ api: APIClient) {
        guard eventRefreshTask == nil, windowVisible, state == .running else { return }
        let generation = monitoringID
        let refreshRequests = requestsDirty
        requestsDirty = false
        eventRefreshTask = Task {
            defer { if monitoringID == generation { eventRefreshTask = nil } }
            if observingActiveConnections { await refreshActiveConnections(api) }
            if refreshRequests { await refreshConnections(api) }
        }
    }

    func observeRecentRates(_ observing: Bool, source: String) {
        if observing { recentRateObservers.insert(source) } else { recentRateObservers.remove(source) }
    }

    func observeActiveConnections(_ observing: Bool, source: String = "main") {
        if observing { activeConnectionObservers.insert(source) }
        else { activeConnectionObservers.remove(source) }
        if observing, windowVisible, state == .running, let api {
            Task { await refreshActiveConnections(api) }
        }
    }

    func setWindowVisible(_ visible: Bool, source: String = "main") {
        if visible { visibleWindows.insert(source) } else { visibleWindows.remove(source) }
        let anyVisible = !visibleWindows.isEmpty
        guard windowVisible != anyVisible else { return }
        windowVisible = anyVisible
        if !anyVisible {
            eventTask?.cancel()
            eventTask = nil
            eventRefreshTask?.cancel()
            eventRefreshTask = nil
            trafficPollTask?.cancel()
            setEventsConnected(false)
        }
    }

    private func poll() async {
        guard MonitoringPolicy.shouldPoll(state: state) else { return }
        let generation = UUID()
        monitoringID = generation
        var tick = 0
        var lastStatsPoll = Date.distantPast
        usesConnectionAPI = true
        clearedConnectionIDs = []
        defer {
            if monitoringID == generation {
                eventTask?.cancel()
                eventTask = nil
                eventRefreshTask?.cancel()
                eventRefreshTask = nil
                setEventsConnected(false)
            }
        }
        while !Task.isCancelled, MonitoringPolicy.shouldPoll(state: state) {
            if let pid = rootPID {
                if !eventsConnected { await followLog() }
                guard monitoringID == generation, rootPID == pid else { return }
                if !Core.alive(pid) {
                    await followLog(flush: true)
                    guard rootPID == pid else { return }
                    exited(code: stopping ? 0 : 1, statusKnown: stopping)
                    return
                }
            }
            // Keep network recovery working while all windows and the event stream are closed.
            if let api, state == .running, tick % 2 == 0 {
                await refreshCoreNetwork(api)
            }
            let maintenanceDue = MonitoringPolicy.maintenanceDue(windowVisible: windowVisible, tick: tick)
            if let api, state == .starting, let status = try? await api.status(),
               !Task.isCancelled, state == .starting, status.ready != false {
                let ownedPID = process?.processIdentifier ?? rootPID
                if networkExtensionActive || attachment != nil || ownedPID == status.pid {
                    runningSummary?.enhancedMode = status.enhancedMode
                    await restoreRoutingPreferences(api)
                    guard !Task.isCancelled, state == .starting else { return }
                    state = .running
                    let listening = runningSummary ?? summary
                    events.post(NoticeCatalog.proxyListening(http: listening.httpListen, socks: listening.socksListen))
                    await refreshProblems(api)
                    refreshSystemProxy()
                    // A kill switch kept from before (quit, reboot) must not block a run that does not want it.
                    Task { await self.refreshKillSwitchStatus(); await self.syncKillSwitch(); await self.refreshGuardStatus() }
                }
            }
            // Policies and the mode come with `policies` events while events flow.
            if let api, state == .running, maintenanceDue, !eventsConnected, tick % 2 == 0 {
                await refreshRouting(api)
            }
            guard !Task.isCancelled else { return }
            if let api, state == .running, tick % 10 == 0 {
                await refreshScriptNotifications(api)
                // Only for the profile and core it was asked of: a reply that arrives after a
                // profile switch must not overwrite the new profile's scripts.
                let path = configPath, generation = controlGeneration
                if let catalog = try? await api.scripts(), acceptsControlReply(path: path, generation: generation) {
                    scriptStatus = catalog.scripts; scriptingEnabled = catalog.enabled
                }
            }
            if let api, state == .running, maintenanceDue {
                if MonitoringPolicy.shouldFollowEvents(state: state, windowVisible: windowVisible), eventTask == nil {
                    eventTask = Task { await self.followEvents(api) }
                }
                if !eventsConnected { await sampleTraffic(api) }
                if windowVisible, !eventsConnected { await refreshConnections(api) }
                if windowVisible, !eventsConnected, observingActiveConnections { await refreshActiveConnections(api) }
                // Problems are state: read them whenever the live feed is not carrying them.
                if !eventsConnected, Date().timeIntervalSince(lastProblemPoll) >= 10 {
                    lastProblemPoll = Date()
                    await refreshProblems(api)
                }
                if Date().timeIntervalSince(lastSubscriptionPoll) >= 60 {
                    lastSubscriptionPoll = Date()
                    recheckRegionsIfDue()
                    let path = configPath, generation = controlGeneration
                    if let fresh = try? await api.subscriptions(), acceptsControlReply(path: path, generation: generation) { receiveSubscriptions(fresh) }
                }
                // Visible: live charts. Hidden: still sample, slowly, so daily totals stay complete.
                if Date().timeIntervalSince(lastStatsPoll) >= (windowVisible ? 5 : 30) {
                    await sampleStats(api)
                    lastStatsPoll = Date()
                }
            }
            tick += 1
            // Low-frequency policy/stats maintenance; live activity uses SSE. While events
            // flow the loop waits longer, and wakes at once when the stream drops.
            if eventsConnected, state == .running {
                let nap = Task { _ = try? await Task.sleep(for: Self.eventPollInterval) }
                pollNap = nap
                await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
                pollNap = nil
            } else {
                try? await Task.sleep(for: .seconds(state == .starting ? 0.1 : 1))
            }
        }
    }

    /// Reads the policy groups and the outbound mode.
    private func refreshRouting(_ api: APIClient) async {
        _ = await refreshPolicies(api)
        if !changingMode, let m = try? await api.mode(), !changingMode, mode != m { mode = m }
    }

    func refreshPolicies(_ api: APIClient) async -> Bool {
        let revision = latencyRevision
        let generation = monitoringID
        let path = configPath
        guard let fresh = try? await api.policies(), !Task.isCancelled, generation == monitoringID, configPath == path else { return false }
        updateGroups(fresh, preferTestResults: revision != latencyRevision)
        return true
    }

    func updateGroups(_ fresh: [PolicyGroup], preferTestResults: Bool = false) {
        // A request started before a test finished must not overwrite its results.
        // Keep explicit node-test measurements aligned with the detail sheet;
        // automatic group checks may measure a different URL. A group test
        // explicitly replaces those measurements for its options.
        var latencies = nodeLatencies
        let groupTestOptions = Set(fresh.filter { testingGroups.contains($0.group) }.flatMap { $0.options.map(\.name) })
        if !preferTestResults {
            for option in fresh.flatMap(\.options) {
                if !testingNodes.contains(option.name),
                   !groupTestOptions.contains(option.name),
                   nodeTests[option.name] == nil, let latency = option.latencyMs {
                    latencies[option.name] = latency
                }
            }
        }
        if nodeLatencies != latencies { nodeLatencies = latencies }
        if !policiesLoaded { policiesLoaded = true }
        let next = fresh.map { group in
            // A poll that left before the core applied a pending choice must not flash the old one back.
            let pending = pendingSelections[group.group].flatMap { choice in
                group.options.contains(where: { $0.name == choice.option }) ? choice.option : nil
            }
            return group.updated(selected: pending, options: group.options.map(measuredOption))
        }
        if groups != next { groups = next }
        scheduleAutomaticLatencyTests()
    }

    // MARK: actions

    private func perform(_ what: String, _ body: @escaping (APIClient) async throws -> Void) {
        guard let api else { return }
        Task {
            do {
                try await body(api)
                lastActionError = nil
                _ = await refreshPolicies(api)
            } catch {
                fail(what, error)
            }
        }
    }

    func select(group: String, option: String) {
        guard state == .running, !reloading, !restarting, !updatingProxyChain,
              groups.contains(where: { $0.group == group && $0.isSelectable && $0.options.contains(where: { $0.name == option }) }) else { return }
        guard let api, let index = groups.firstIndex(where: { $0.group == group }) else { return }
        // Show the choice at once; the core confirms in the background and a
        // failure restores the previous selection.
        let previous = pendingSelections[group]?.previous ?? groups[index].selected
        let token = UUID()
        pendingSelections[group] = PendingSelection(option: option, previous: previous, token: token)
        if groups[index].selected != option { groups[index].selected = option }
        let path = configPath
        Task {
            do {
                try await api.select(group: group, option: option)
                guard pendingSelections[group]?.token == token else { return }
                pendingSelections[group] = nil
                if configPath == path { lastActionError = nil }
            } catch {
                guard pendingSelections[group]?.token == token else { return }
                pendingSelections[group] = nil
                guard configPath == path else { return }
                if let index = groups.firstIndex(where: { $0.group == group }), groups[index].selected == option {
                    groups[index].selected = previous
                }
                fail(L("切换到 \(option)"), error)
            }
            _ = await refreshPolicies(api)
        }
    }

    func test(group: String) {
        guard canTestNodes else {
            appendLog(level: "INFO", message: "配置正在更新，暂不开始策略组测速")
            return
        }
        guard !testingGroups.contains(group) else { return }
        cancelAutomaticLatencyTests()
        // A foreground group test takes priority over queued automatic/batch work.
        // Already-running node probes finish before the new group request starts.
        cancelBatchNodeTest()
        let path = configPath
        let liveAPI = state == .running ? api : nil
        let token = UUID()
        let current = policyGroups.first { $0.group == group }
        let options = current?.type == "relay" ? [group] : current?.options.map(\.name) ?? []
        let optionCount = options.count
        groupTestTokens[group] = token
        groupPendingOptions[group] = Set(options)
        lastActionError = nil
        testingGroups.insert(group)
        testingTotal += 1
        let binary = coreBinary
        groupTestTasks[group] = Task.detached(priority: .userInitiated) { [self] in
            do {
                while true {
                    let readiness = await InteractiveMainActor.run {
                        (self.configPath == path && self.groupTestTokens[group] == token, self.canTestNodes, self.testingNodes.isEmpty)
                    }
                    guard readiness.0 else { return }
                    guard readiness.1 else { throw APIError(message: "配置正在更新，测试已中止，请重试") }
                    if readiness.2 { break }
                    try await Task.sleep(for: .milliseconds(50))
                }
                let receive: @Sendable (GroupTestEvent) async throws -> Void = { event in
                    let valid = await InteractiveMainActor.run {
                        guard self.configPath == path, self.groupTestTokens[group] == token else { return false }
                        if case .result(let option, let url) = event { self.receiveGroupProgress(option, url: url, group: group) }
                        return true
                    }
                    if !valid { throw CancellationError() }
                }
                let result: GroupTestResult
                if let liveAPI { result = try await liveAPI.testGroupStream(group, optionCount: optionCount, receive: receive) }
                else {
                    guard let binary else { throw APIError(message: "找不到 Sluice 内核") }
                    result = try await GroupProbeStream.run(binary: binary, config: path, group: group, receive: receive)
                }
                await InteractiveMainActor.run {
                    guard self.configPath == path, self.groupTestTokens[group] == token else { return }
                    defer { self.finishGroupTest(group, token: token) }
                    self.latencyRevision += 1
                    // Options a progress frame has not published yet; never over a newer
                    // individual retest of an option already published.
                    for option in result.results where self.groupPendingOptions[group]?.contains(option.name) == true {
                        self.recordMeasurement(NodeTestResult(node: option.name, outbound: nil, ok: option.latencyMs != nil && option.latencyMs != -1,
                                                             connectMs: nil, latencyMs: option.latencyMs, status: nil, error: option.error, testURL: result.testURL), for: option.name)
                    }
                    self.updateGroups(self.groups.map { current in
                        current.updated(selected: current.group == result.tested ? result.selected : current.selected)
                    }, preferTestResults: true)
                    self.catalogGroups = self.catalogGroups.map { current in
                        current.updated(selected: current.group == result.tested ? result.selected : current.selected)
                    }
                    self.updateCatalogMeasurements()
                    self.lastActionError = nil
                }
            } catch {
                await InteractiveMainActor.run {
                    guard self.configPath == path, self.groupTestTokens[group] == token else { return }
                    if !(error is CancellationError) {
                        self.appendLog(level: "WARN", message: "测试 \(group) 未完成：\(error.localizedDescription)")
                        for name in self.groupPendingOptions[group] ?? [] {
                            self.recordMeasurement(NodeTestResult(node: name, outbound: nil, ok: false, connectMs: nil, latencyMs: nil,
                                                                  status: (error as? APIError)?.status, error: error.localizedDescription), for: name)
                        }
                        self.updateGroups(self.groups, preferTestResults: true)
                        self.updateCatalogMeasurements()
                    }
                    self.finishGroupTest(group, token: token)
                }
            }
        }
    }

    private func finishGroupTest(_ group: String, token: UUID) {
        guard groupTestTokens[group] == token else { return }
        groupTestTasks.removeValue(forKey: group)
        testingGroups.remove(group); groupTestTokens.removeValue(forKey: group)
        groupPendingOptions.removeValue(forKey: group)
        if testingGroups.isEmpty { testingTotal = 0 }
    }

    private func receiveGroupProgress(_ option: GroupOption, url: String?, group: String) {
        guard groupPendingOptions[group]?.contains(option.name) == true else { return }
        recordMeasurement(NodeTestResult(node: option.name, outbound: nil, ok: option.latencyMs.map { $0 >= 0 } ?? false,
                                         connectMs: nil, latencyMs: option.latencyMs, status: nil, error: option.error, testURL: url), for: option.name)
        groupPendingOptions[group]?.remove(option.name)
        latencyRevision += 1
        updateGroups(groups, preferTestResults: true)
        updateCatalogMeasurements()
    }

    func isTesting(group: String, option: String) -> Bool {
        testingGroups.contains(group) && (groupPendingOptions[group]?.contains(option) ?? true)
    }

    func isTesting(node: String) -> Bool {
        testingNodes.contains(node) || policyGroups.contains { group in
            group.options.contains { $0.name == node && isTesting(group: group.group, option: $0.name) }
        }
    }

    func test(node: String) {
        cancelAutomaticLatencyTests()
        guard canTestNodes, !isTesting(node: node) else { return }
        let path = configPath
        let token = UUID()
        nodeTestTokens[node] = token
        let liveAPI = state == .running ? api : nil
        testingNodes.insert(node)
        let binary = coreBinary
        Task.detached(priority: .userInitiated) { [self] in
            do {
                let result: NodeTestResult
                // The core picks the URL (`Router::test_url`): the group's own URL, or for
                // DIRECT under the default one a site reachable without a proxy. Forcing
                // `directProbeURL` here would ignore a URL the user set on the group.
                let url: String? = nil
                if let liveAPI { result = try await liveAPI.test(node: node, url: url) }
                else {
                    guard let binary else { throw APIError(message: "找不到 Sluice 内核") }
                    result = try await Self.probe(binary: binary, config: path, node: node, url: url)
                }
                let entry = NodeResultEntry(node: node, token: token, path: path, result: result, warning: nil, date: Date())
                await InteractiveMainActor.run { self.queueNodeResult(entry) }
            } catch {
                let entry: NodeResultEntry
                if error is CancellationError {
                    entry = NodeResultEntry(node: node, token: token, path: path, result: nil, warning: nil, date: Date())
                } else {
                    entry = NodeResultEntry(node: node, token: token, path: path,
                        result: NodeTestResult(node: node, outbound: nil, ok: false, connectMs: nil, latencyMs: nil,
                                               status: (error as? APIError)?.status, error: error.localizedDescription),
                        warning: "测试 \(subscriptionNodeLabel(node)) 未完成：\(error.localizedDescription)", date: Date())
                }
                await InteractiveMainActor.run { self.queueNodeResult(entry) }
            }
        }
    }

    var canTestNodes: Bool { state != .starting && !reloading && !restarting && (state == .running || coreBinary != nil) }
    var policyGroups: [PolicyGroup] { groups.isEmpty ? catalogGroups : groups }
    var strategyGroups: [PolicyGroup] { policyGroups.filter { $0.type != "relay" } }
    var latencyLookup: PolicyLatencyLookup {
        PolicyLatencyLookup(groups: policyGroups, measurements: nodeLatencies, explicitTests: Set(nodeTests.keys))
    }
    var currentPolicyReference: String {
        switch mode {
        case "direct": "DIRECT"
        case "global": menuGlobalRoute.selected
        default: summary.finalPolicy
        }
    }
    var networkLatency: Int? { latencyLookup.latency(currentPolicyReference) }
    var currentOutboundReference: String { latencyLookup.leaf(currentPolicyReference) ?? currentPolicyReference }

    func savePresentation() {
        if presentations.count >= 16, presentations[configPath] == nil { presentations.removeValue(forKey: presentations.keys.sorted().first!) }
        presentations[configPath] = Presentation(groups: groups, catalogGroups: catalogGroups, nodes: catalogNodes,
            latencies: nodeLatencies, tests: nodeTests, measuredAt: automaticMeasuredAt, subscriptions: subscriptions, global: globalRoute, mode: mode)
    }

    func enableAutomaticLatencyTesting() {
        guard !automaticLatencyEnabled else { return }
        automaticLatencyEnabled = true
        Task { await loadNodeCatalog(); scheduleAutomaticLatencyTests() }
    }

    func cancelAutomaticLatencyTests() {
        automaticLatencyGeneration = UUID()
        automaticLatencyTask?.cancel(); automaticLatencyTask = nil
        for name in automaticTestingNames { automaticMeasuredAt.removeValue(forKey: name) }
        testingNodes.subtract(automaticTestingNames); automaticTestingNames = []
        automaticLatencyTotal = 0; automaticLatencyRemaining = 0
    }

    func scheduleAutomaticLatencyTests(force: Bool = false) {
        guard automaticLatencyEnabled, automaticLatencyTask == nil, canTestNodes, !takeoverBusy, testingGroups.isEmpty, testingNodes.isEmpty else { return }
        let path = configPath
        let preferred = [currentPolicyReference]
        let names = MenuPolicyPresentation.testCandidates(groups: policyGroups, nodes: catalogNodes, preferred: preferred).filter {
            force || Date().timeIntervalSince(automaticMeasuredAt[$0] ?? .distantPast) >= (nodeLatencies[$0] == -1 ? 60 : 300)
        }
        guard !names.isEmpty else { return }
        let liveAPI = state == .running ? api : nil
        let binary = coreBinary
        let urls = MenuPolicyPresentation.probeURLs(groups: policyGroups)
        automaticLatencyTotal = names.count; automaticLatencyRemaining = names.count
        let generation = UUID()
        automaticLatencyGeneration = generation
        automaticLatencyTask = Task {
            defer {
                if automaticLatencyGeneration == generation {
                    for name in automaticTestingNames { automaticMeasuredAt.removeValue(forKey: name) }
                    testingNodes.subtract(automaticTestingNames); automaticTestingNames = []; automaticLatencyTask = nil
                    automaticLatencyRemaining = 0; automaticLatencyTotal = 0
                }
            }
            for start in stride(from: 0, to: names.count, by: 4) {
                guard !Task.isCancelled, configPath == path, canTestNodes, !takeoverBusy else { return }
                let batch = Array(names[start..<min(start + 4, names.count)])
                for name in batch { testingNodes.insert(name); automaticTestingNames.insert(name); automaticMeasuredAt[name] = Date() }
                let results = await withTaskGroup(of: (String, NodeTestResult).self, returning: [(String, NodeTestResult)].self) { tasks in
                    for name in batch {
                        tasks.addTask {
                            do {
                                let result: NodeTestResult
                                if let liveAPI { result = try await liveAPI.test(node: name, url: urls[name]) }
                                else if let binary { result = try await Self.probe(binary: binary, config: path, node: name, url: urls[name]) }
                                else { throw APIError(message: "找不到内核") }
                                return (name, result)
                            } catch {
                                return (name, NodeTestResult(node: name, outbound: nil, ok: false, connectMs: nil, latencyMs: nil, status: nil, error: error.localizedDescription))
                            }
                        }
                    }
                    var result: [(String, NodeTestResult)] = []
                    for await value in tasks { result.append(value) }
                    return result
                }
                guard !Task.isCancelled, configPath == path, automaticLatencyGeneration == generation, !takeoverBusy else { return }
                for (name, result) in results { testingNodes.remove(name); automaticTestingNames.remove(name); recordMeasurement(result, for: name) }
                automaticLatencyRemaining = max(0, automaticLatencyRemaining - batch.count)
                latencyRevision += 1
                updateGroups(groups, preferTestResults: true); updateCatalogMeasurements(); savePresentation()
            }
        }
    }

    func recordMeasurement(_ result: NodeTestResult, for reference: String, at date: Date = Date()) {
        nodeTests[reference] = result
        automaticMeasuredAt[reference] = date
        nodeLatencies[reference] = result.ok ? (result.latencyMs ?? -1) : -1
    }

    private func measuredOption(_ option: GroupOption) -> GroupOption {
        let error: String?
        if let measurement = nodeTests[option.name] { error = measurement.error }
        else { error = option.error }
        return GroupOption(name: option.name, latencyMs: nodeLatencies[option.name] ?? option.latencyMs, error: error)
    }

    func updateCatalogMeasurements() {
        let next = catalogGroups.map { group in
            group.updated(options: group.options.map(measuredOption))
        }
        // Assigning an equal value still notifies every observer.
        if catalogGroups != next { catalogGroups = next }
    }

    nonisolated static func probe(binary: URL, config: String, node: String, url: String? = nil) async throws -> NodeTestResult {
        let args = ["probe", config, node] + (url.map { [$0] } ?? [])
        let (status, output) = await runTool(binary.path, args)
        guard status == 0 else { throw APIError(message: output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return try JSONDecoder().decode(NodeTestResult.self, from: Data(output.utf8))
    }

    var testingGlobalNodes: Bool { !batchPendingNodes.isEmpty }
    func isGlobalNodeTesting(_ name: String) -> Bool { batchPendingNodes.contains(name) || isTesting(node: name) }

    func cancelBatchNodeTest() {
        batchQueue = []
        batchPendingNodes = []
    }

    /// At most this many node tests run at once; a batch starts the next one as each finishes.
    static let concurrentNodeTests = 16

    func testNodes(_ names: [String]) {
        guard canTestNodes, testingGroups.isEmpty, batchQueue.isEmpty, batchPendingNodes.isEmpty else { return }
        cancelAutomaticLatencyTests()
        var seen = Set<String>()
        let names = names.filter { seen.insert($0).inserted }
        batchPath = configPath
        batchQueue = names.reversed()
        batchPendingNodes = Set(names)
        startQueuedNodeTests()
    }

    /// Starts queued batch tests up to the concurrency limit. Called when a batch starts and
    /// whenever results are applied, so nothing polls for a free slot.
    private func startQueuedNodeTests() {
        guard !batchQueue.isEmpty else { return }
        guard configPath == batchPath, canTestNodes else {
            // The batch no longer applies (another profile, core restarting): drop what has not started.
            batchQueue = []
            batchPendingNodes.formIntersection(testingNodes)
            return
        }
        while testingNodes.count < Self.concurrentNodeTests, let name = batchQueue.popLast() {
            test(node: name)
            if !testingNodes.contains(name) { batchPendingNodes.remove(name) }
        }
    }

    struct NodeResultEntry {
        let node: String
        let token: UUID
        let path: String
        /// Nil when the test was cancelled: the node only stops being shown as testing.
        let result: NodeTestResult?
        let warning: String?
        let date: Date
    }

    /// Queues a finished test. Each published change redraws every view observing `Core`,
    /// so results arriving together (a batch finishes up to 16 at a time) are applied in one
    /// pass rather than several writes and a full group recomputation per node.
    func queueNodeResult(_ entry: NodeResultEntry) {
        pendingNodeResults.append(entry)
        guard nodeResultFlush == nil else { return }
        nodeResultFlush = Task.detached(priority: .userInitiated) { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            await InteractiveMainActor.run { self?.flushNodeResults() }
        }
    }

    func flushNodeResults() {
        nodeResultFlush = nil
        let entries = pendingNodeResults.filter { configPath == $0.path && nodeTestTokens[$0.node] == $0.token }
        pendingNodeResults = []
        guard !entries.isEmpty else { return }
        var tests = nodeTests, measuredAt = automaticMeasuredAt, latencies = nodeLatencies
        var measured = false, succeeded = false
        for entry in entries {
            if let warning = entry.warning { appendLog(level: "WARN", message: warning) }
            guard let result = entry.result else { continue }
            measured = true
            if entry.warning == nil { succeeded = true }
            tests[entry.node] = result
            measuredAt[entry.node] = entry.date
            latencies[entry.node] = result.ok ? (result.latencyMs ?? -1) : -1
        }
        if measured {
            latencyRevision += 1
            if nodeTests != tests { nodeTests = tests }
            automaticMeasuredAt = measuredAt
            if nodeLatencies != latencies { nodeLatencies = latencies }
            updateGroups(groups, preferTestResults: true)
            updateCatalogMeasurements()
        }
        if succeeded { lastActionError = nil }
        var testing = testingNodes, pending = batchPendingNodes
        for entry in entries {
            nodeTestTokens.removeValue(forKey: entry.node)
            testing.remove(entry.node); pending.remove(entry.node)
        }
        testingNodes = testing
        if batchPendingNodes != pending { batchPendingNodes = pending }
        startQueuedNodeTests()
    }

    func closeConnection(_ id: UInt64) {
        guard state == .running, let api else { return }
        Task {
            do {
                try await api.closeConnection(id)
                if activeRefreshInFlight { activeSnapshotChanges.insert(id) }
                activeConnections.removeAll { $0.id == id }
                displayedConnectionRates.removeValue(forKey: id)
                lastActionError = nil
            } catch { fail(L("断开连接"), error) }
        }
    }

    func closeAllConnections() {
        guard state == .running, let api else { return }
        Task {
            do {
                try await api.closeAllConnections()
                await refreshActiveConnections(api)
                lastActionError = nil
            } catch { fail(L("全部断开"), error) }
        }
    }

    func testAll() {
        guard canTestNodes, testingNodes.isEmpty, testingGroups.isEmpty else { return }
        cancelAutomaticLatencyTests()
        automaticMeasuredAt = [:]
        automaticLatencyEnabled = true
        scheduleAutomaticLatencyTests(force: true)
    }

    func setMode(_ m: String) {
        guard OutboundMode(rawValue: m) != nil, canChangeRouting, mode != m else { return }
        let path = configPath
        let previous = mode
        mode = m
        preferences.set(m, forKey: "routing.mode." + configPath)
        guard state == .running, let api else { return }
        changingMode = true
        Task {
            defer { changingMode = false }
            do {
                try await api.setMode(m)
                guard configPath == path else { return }
                lastActionError = nil
                if let global = try? await api.globalRoute(), configPath == path { globalRoute = global }
            } catch {
                guard configPath == path else { return }
                mode = previous; preferences.set(previous, forKey: "routing.mode." + path)
                fail(L("切换出站模式"), error)
            }
        }
    }

    /// Node names in [Proxy]. Views ask on every redraw, so the file is parsed
    /// again only after it has changed on disk.
    private func localProxyNames() -> [String] {
        let attributes = try? FileManager.default.attributesOfItem(atPath: configPath)
        let stamp = LocalProxyNames.Stamp(path: configPath, modified: attributes?[.modificationDate] as? Date,
                                          size: (attributes?[.size] as? NSNumber)?.int64Value)
        if let cached = localProxyNamesCache, cached.stamp == stamp { return cached.names }
        let text = readConfig()
        let names = ConfigText.lines(of: "Proxy", in: text).compactMap { line in
            line.firstIndex(of: "=").map { String(line[..<$0]).trimmingCharacters(in: .whitespaces) }
        }.filter { !$0.isEmpty && $0 != "REJECT" }
        localProxyNamesCache = LocalProxyNames(stamp: stamp, names: names, scope: NodeScope.read(text))
        return names
    }

    var menuGlobalRoute: GlobalRoute {
        if state == .running, let globalRoute { return globalRoute }
        let groups = policyGroups
        let names = MenuPolicyPresentation.testCandidates(groups: groups, nodes: catalogNodes, preferred: [])
        let localNodes = localProxyNames()
        let scope = localProxyNamesCache?.scope
        let permitted = scope.map { scope in scope.picked(in: catalogNodes).union(catalogNodes.filter { scope.subscriptions.contains($0.source) }.map(\.id)) }
        let candidates = (names + localNodes).filter { permitted?.contains($0) ?? true }
        let final = summary.finalPolicy
        let finalIsPolicy = groups.contains { $0.group == final && $0.type != "relay" }
        let fallback = final == "DIRECT" || permitted == nil || permitted?.contains(final) == true || finalIsPolicy ? final : "REJECT"
        let options = Array(Set(candidates + ["DIRECT", fallback])).sorted()
        let saved = preferences.string(forKey: "routing.global." + configPath)
        return GlobalRoute(selected: saved.flatMap { options.contains($0) ? $0 : nil } ?? fallback, options: options)
    }

    func selectGlobal(_ name: String) {
        let route = menuGlobalRoute
        guard route.options.contains(name), canChangeRouting, route.selected != name else { return }
        let path = configPath
        let previous = route
        let previousPreference = preferences.string(forKey: "routing.global." + path)
        globalRoute = GlobalRoute(selected: name, options: route.options)
        preferences.set(name, forKey: "routing.global." + path)
        guard state == .running, let api else { return }
        changingGlobalRoute = true
        Task {
            defer { changingGlobalRoute = false }
            do { try await api.selectGlobal(name); if configPath == path { lastActionError = nil } }
            catch { if configPath == path { globalRoute = previous; preferences.set(previousPreference, forKey: "routing.global." + path); fail(L("切换全局出口"), error) } }
        }
    }

    func restoreRoutingPreferences(_ api: APIClient) async {
        let path = configPath
        if let global = try? await api.globalRoute() {
            guard configPath == path, !Task.isCancelled else { return }
            let saved = preferences.string(forKey: "routing.global." + path)
            if let saved, global.options.contains(saved), (try? await api.selectGlobal(saved)) != nil {
                guard configPath == path, !Task.isCancelled else { return }
                globalRoute = GlobalRoute(selected: saved, options: global.options)
            } else { globalRoute = global }
        }
        guard configPath == path, !Task.isCancelled else { return }
        let saved = preferences.string(forKey: "routing.mode." + path) ?? mode
        if OutboundMode(rawValue: saved) != nil {
            do { try await api.setMode(saved); if configPath == path { mode = saved } }
            catch { if configPath == path { appendLog(level: "ERROR", message: "恢复出站模式失败：\(error.localizedDescription)"); fail(L("恢复出站模式"), error) } }
        }
    }

    /// "每周自动复查出口地区": off unless turned on. While a smart profile runs, its exit
    /// regions are confirmed again once they are a week old, without asking.
    var autoRecheckRegions: Bool {
        get { access(keyPath: \.autoRecheckRegions); return preferences.bool(forKey: "regions.autoRecheck") }
        set { withMutation(keyPath: \.autoRecheckRegions) { preferences.set(newValue, forKey: "regions.autoRecheck") } }
    }
    nonisolated static let regionRecheckInterval: TimeInterval = 7 * 86400

    private var regionCheckKey: String { "regions.lastCheck." + configPath }

    /// Whether a weekly recheck is due now, as a pure rule for tests.
    nonisolated static func regionRecheckDue(enabled: Bool, running: Bool, smart: Bool, busy: Bool, lastCheck: Date?, now: Date = Date()) -> Bool {
        guard enabled, running, smart, !busy else { return false }
        guard let lastCheck else { return true }
        return now.timeIntervalSince(lastCheck) >= regionRecheckInterval
    }

    func recheckRegionsIfDue() {
        let smart: Bool
        if case .smart = profileKinds[activeProfileName ?? ""] ?? .custom { smart = true } else { smart = false }
        let last = preferences.object(forKey: regionCheckKey) as? Date
        guard Self.regionRecheckDue(enabled: autoRecheckRegions, running: state == .running, smart: smart, busy: confirmingRegions != nil, lastCheck: last) else { return }
        // Recorded first, so a failing recheck waits a week like a successful one.
        preferences.set(Date(), forKey: regionCheckKey)
        Task {
            let summary = await confirmNodeRegions()
            events.post(NoticeCatalog.regionsRechecked(summary))
        }
    }

    /// Asks each subscription node for its exit address (through that node, as the IP
    /// page does) and records the exit region by node identity in
    /// `<profile>.node-regions.json`, which a smart profile's region groups follow.
    /// Returns a summary, or why it could not run.
    func confirmNodeRegions() async -> String {
        guard state == .running, let api else { return L("请先启动代理，再确认出口地区") }
        guard confirmingRegions == nil else { return L("正在确认出口地区") }
        let nodes = catalogNodes.compactMap { node -> (String, String)? in
            guard let kind = node.kind, let server = node.server, let port = node.port else { return nil }
            return (node.id, "\(kind.lowercased())|\(server.lowercased())|\(port)")
        }
        guard !nodes.isEmpty else { return L("没有可确认的订阅节点") }
        let path = configPath
        let generation = monitoringID
        let checkKey = regionCheckKey
        let file = URL(fileURLWithPath: path).appendingPathExtension("node-regions.json")
        var regions = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))) ?? [:]
        confirmingRegions = (0, nodes.count)
        defer { confirmingRegions = nil }
        var confirmed = 0, failed = 0
        // A few at a time, like the core's own exit checks.
        for batch in stride(from: 0, to: nodes.count, by: 4).map({ Array(nodes[$0..<min($0 + 4, nodes.count)]) }) {
            let results = await withTaskGroup(of: (String, String?).self) { group in
                for (id, identity) in batch {
                    group.addTask { (identity, try? await api.ipInfo(policy: id, family: .ipv4, language: "en").countryCode) }
                }
                return await group.reduce(into: [(String, String?)]()) { $0.append($1) }
            }
            guard !Task.isCancelled, state == .running, configPath == path, monitoringID == generation else {
                return L("代理或配置已改变，请重新确认出口地区")
            }
            for (identity, code) in results {
                if let code, code.count == 2 { regions[identity] = code.uppercased(); confirmed += 1 } else { failed += 1 }
            }
            confirmingRegions = (min((confirmingRegions?.done ?? 0) + batch.count, nodes.count), nodes.count)
        }
        do { try JSONEncoder().encode(regions).write(to: file, options: .atomic) }
        catch { return L("无法保存出口地区：") + error.localizedDescription }
        preferences.set(Date(), forKey: checkKey)
        if confirmed > 0 { reload() }
        return failed == 0 ? String(format: L("已确认 %lld 个节点的出口地区"), confirmed)
            : String(format: L("已确认 %lld 个节点的出口地区，%lld 个节点没有查到"), confirmed, failed)
    }

    func reload() {
        guard state == .running, !reloading, !takeoverBusy else { return }
        Task {
            do { try await reloadAndWait(); lastActionError = nil }
            catch { fail(L("重载配置"), error) }
        }
    }

    func reloadAndWait() async throws {
        guard let api else { throw APIError(message: "未配置控制 API") }
        reloading = true
        defer { reloading = false }
        refreshSummary()
        if summary.requiresRestart(comparedTo: runningSummary ?? summary) {
            restart()
            return
        }
        try await api.reload()
        refreshSummary()
        if summary.requiresRestart(comparedTo: runningSummary ?? summary) { restart() }
        else { runningSummary = summary }
        _ = await refreshPolicies(api)
        if let route = try? await api.globalRoute() { globalRoute = route }
    }

    func route(_ target: String) async throws -> RouteResult {
        guard let api, state == .running else { throw APIError(message: "Sluice 未运行") }
        return try await api.route(target)
    }

    // MARK: output parsing

    private var startupError: String?
    /// The notice for why the core ended: its own `@problem` line, or a tunnel closed outside.
    private var startupNotice: AppNotice?
    private var fatalProblem: CoreProblem?

    private func ingest(_ data: Data) {
        for line in outputLines.append(data) { parse(line) }
    }

    private static let logPattern = #/^\[(\S+)\s+(\w+)\s*\]\s(.*)$/#
    private static let connPattern = #/^(UDP )?(\S+) -> (.+) \[(.*)\] via (\S+)$/#

    private func parse(_ line: String) {
        guard !line.isEmpty else { return }
        if let problem = CoreProblem.fatal(fromLine: line) {
            fatalProblem = problem
            startupNotice = NoticeCatalog.notice(for: problem)
            return
        }
        if line.hasPrefix("error:") { startupError = line }
        guard let m = line.wholeMatch(of: Core.logPattern) else {
            appendLog(level: line.hasPrefix("error:") ? "ERROR" : "OUT", message: line, coalesce: !line.hasPrefix("error:"))
            return
        }
        guard !eventsConnected else { return }
        let (time, level, message) = (String(m.1), String(m.2), String(m.3))
        let log = appendLog(time: time, level: level, message: message, coalesce: level != "ERROR")
        if !usesConnectionAPI, let connection = connection(from: log) {
            connections.append(connection)
            if connections.count > maxLines { connections.removeFirst(connections.count - maxLines) }
        }
    }

    private func connection(from log: LogLine) -> Connection? {
        guard let c = log.message.wholeMatch(of: Core.connPattern) else { return nil }
        return Connection(id: log.id, time: log.time, proto: c.1 == nil ? "TCP" : "UDP",
                          target: String(c.2), policy: String(c.3), rule: String(c.4), outbound: String(c.5),
                          process: nil, src: nil)
    }

    @discardableResult
    /// Adds a line to the log page. Logging never posts events: notices are posted where
    /// the situation is known (`events.post`, `report`, `fail`) and core problems arrive as
    /// state (`AppEvents.sync`).
    func appendLog(time: String? = nil, level: String, message: String, coalesce: Bool = false) -> LogLine {
        nextID += 1
        let t = time.map(Core.shortTime) ?? Core.clock.string(from: Date())
        let line = LogLine(id: nextID, time: t, level: level, message: message)
        pendingLogs.append(line)
        if pendingLogs.count > maxLines { pendingLogs.removeFirst(pendingLogs.count - maxLines) }
        if !coalesce { flushLogs() }
        else if logFlushTask == nil {
            logFlushTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                self?.flushLogs()
            }
        }
        return line
    }

    func requestOrdinaryProxy() {
        _ = requestTakeover(.system, control: .systemProxy)
    }

    private func flushLogs() {
        logFlushTask?.cancel(); logFlushTask = nil
        guard !pendingLogs.isEmpty else { return }
        let next = Array((logs + pendingLogs).suffix(maxLines))
        pendingLogs = []
        logs = next
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    /// `2026-10-29T15:16:02Z` -> local `HH:mm:ss`.
    private static let isoClock = ISO8601DateFormatter()
    private static func shortTime(_ iso: String) -> String {
        return isoClock.date(from: iso).map { clock.string(from: $0) } ?? iso
    }
}

/// `1536` -> "1.5 KB".
/// Byte counts start at KB: "0 KB", "0.3 KB", "12 KB", "1.4 MB".
func formatBytes(_ n: Double) -> String {
    let units = ["KB", "MB", "GB", "TB"]
    var v = max(0, n.isFinite ? n : 0) / 1024
    var i = 0
    while v >= 1024 && i < units.count - 1 { v /= 1024; i += 1 }
    return String(format: v == 0 || v >= 10 ? "%.0f %@" : "%.1f %@", v, units[i])
}
