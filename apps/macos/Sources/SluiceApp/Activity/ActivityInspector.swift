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

/// The activity page's inspector: the selected exit's or app's full account, or with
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
    /// Totals in the inspector carry one decimal (the detail column, "1.3 GB", not "1 GB").
    static func bytes(_ down: UInt64, _ up: UInt64) -> String {
        down == 0 && up == 0 ? L("无流量")
            : readingLine(["↓ " + DisplayFormat.bytes(unsigned: down, precision: .detail), "↑ " + DisplayFormat.bytes(unsigned: up, precision: .detail)])
    }
}

// MARK: Nothing selected: this Mac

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
                // The core's own words only on hover; the reason in a few words here.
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

/// A core error in a few words: the reason, not the core's English sentence, which stays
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
