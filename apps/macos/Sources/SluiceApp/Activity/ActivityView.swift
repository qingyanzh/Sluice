import SluiceMenuKit
import Charts
import SwiftUI

/// The activity page: is it working (the status band),
/// and which apps leave through which exit (the exit flow); the selected exit or app, or the
/// default exit, in the window's inspector.
struct ActivityView: View {
    @Environment(Core.self) var core
    @Binding var pane: Pane?
    @Binding var nodesIntent: NodesIntent?
    @Environment(\.windowInspector) private var windowInspector
    @Environment(\.pageActive) private var pageActive
    @AppStorage("activity.inspector") private var showInspector = true
    @State private var selection: ActivitySelection? = ActivityView.startingSelection
    /// Set only by the window review, to render the inspector with a row selected.
    static var startingSelection: ActivitySelection?
    @State private var inspection: ActivityInspection
    /// False draws `inspection` as given: no once-a-second read of the core, no moving dots.
    /// Snapshots pass a prepared inspection (`ActivityInspection.update` with fixed inputs), so
    /// the picture does not depend on when the first reads land.
    private let live: Bool
    /// The page's events; nil reads the core's. Snapshots pass their own, so a fixture does not
    /// show problems that earlier fixtures left in the shared core.
    private let events: AppEvents?
    @State private var filter = ""

    init(pane: Binding<Pane?>, nodesIntent: Binding<NodesIntent?>, inspection: ActivityInspection? = nil, live: Bool = true,
         events: AppEvents? = nil) {
        _pane = pane
        _nodesIntent = nodesIntent
        // Seeded from the guard's state as known now, so the hint under the flow does not
        // show for the first second on a page that has a guard.
        _inspection = State(initialValue: inspection ?? ActivityInspection(guarded: EgressGuardState.shared.status.map { !$0.guards.isEmpty }))
        self.live = live
        self.events = events
    }

    var body: some View {
        LiveScope(core.live) { liveBody }
            // What is selected in the exit flow (or, with nothing selected, the default exit) in
            // the window's inspector, as the nodes page does: one view for as long as the page shows.
            .onChange(of: pageActive, initial: true) { _, active in
                guard let inspector = windowInspector else { return }
                guard active else { inspector.detach("activity"); return }
                if inspector.owner != "activity" {
                    inspector.attach("activity", shown: showInspector, help: L("在右侧显示选中出口或应用的详情")) { showInspector = $0 }
                    inspector.show("activity", ActivityInspectorPane(inspection: inspection, pane: $pane))
                }
            }
            .onChange(of: selection, initial: true) { _, new in inspection.selection = new }
            // Failing rows belong to one run of the core: a stop, start or restart clears them at
            // once, between the once-a-second reads and while the page is hidden (it stays alive).
            .onChange(of: core.state) {
                if live { inspection.coreStateChanged() }
                // Another core may know what this one did not (service checks, a preset).
                core.serviceChecks.coreChanged(control: core.controlGeneration)
            }
    }
    @ViewBuilder private var liveBody: some View {
        // The live feed is read here, inside `LiveScope`, and handed down: a section reading it
        // itself would not redraw when it changes.
        // The failing targets come with the flow's once-a-second read, held as rows
        // (`ActivityInspection.failing`): read here on every live change, they came and went.
        ActivityColumns(events: events ?? core.events, pane: $pane, nodesIntent: $nodesIntent,
                        connections: core.activeConnections, stats: core.stats,
                        selection: $selection, inspection: inspection, filter: filter, live: live)
        .background(PageSearch(id: "activity", prompt: "筛选应用或出口", text: $filter))
        .paneHeader { PaneHeader(title: "活动", inToolbar: true, column: ActivityColumns.widest) {} trailing: {} }
        // The exit flow reads live per-connection speeds: without this the core was never asked
        // for them here, and they stayed at zero.
        .onPageVisibility { visible in core.observeActiveConnections(visible, source: "activity") }
        // Each time the page appears: the core's exit check alone while the exit is unknown (K1,
        // design rule 5; `Core.demandExitCheck` keeps it to once in two minutes).
        // K3 too: the services without a recent result for this network (never while hidden).
        .task(id: pageActive) {
            guard live, pageActive else { return }
            await core.demandExitCheck()
            await core.checkServices(.appeared)
        }
    }
}

/// The page's layout (docs/design/activity/README.md): is it working, what moves now, where it
/// leaves, and what this run came to. Each fact is written once; details of what is selected are
/// the window's inspector.
struct ActivityColumns: View {
    @Environment(Core.self) private var core
    @ObservedObject var events: AppEvents
    @Binding var pane: Pane?
    @Binding var nodesIntent: NodesIntent?
    let connections: [ActiveConnection]
    let stats: TrafficStats?
    @Binding var selection: ActivitySelection?
    let inspection: ActivityInspection
    /// The page's search: an app or an exit.
    var filter = ""
    var live = true
    /// The page's own width: the scroll view's, which its content cannot widen.
    @State private var width: CGFloat = 0
    /// The page's narrowest (beside the inspector) takes the tighter margin.
    private var margin: CGFloat { DS.pageMargin(width) }
    @AppStorage("activity.chart.span") private var spanRaw = TrafficSpan.minute.rawValue

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ActivityConclusion(events: events, pane: $pane, nodesIntent: $nodesIntent, failing: inspection.failing,
                                   takeover: readings?.takeover)
                if let readings {
                    TrafficHero(readings: readings, chart: chart, chosen: chosen, span: span)
                }
                VStack(alignment: .leading, spacing: 0) {
                    ActivityCardHead(title: Localization.isEnglish ? "Exits" : "出口", note: exitsNote, link: (L("策略页"), { pane = .policy })) { ExitListOptions() }
                    ActivityExitFlowSection(selection: $selection, inspection: inspection, stats: stats, filter: filter, live: live)
                }
                .activityCard()
                if readings != nil { RunCard(stats: stats, filter: filter) }
            }
            .environment(\.activityCardWidth, max(0, min(width, Self.widest) - margin * 2))
            .padding(.horizontal, margin).padding(.top, 8).padding(.bottom, 16)
            .frame(maxWidth: Self.widest)
            .frame(maxWidth: .infinity)
        }
        // The cards pass under the toolbar behind the same hard edge the Form pages get on their
        // own (a bare ScrollView here got none: cards and the title overlapped).
        .scrollEdgeEffectStyle(.hard, for: .top)
        .pageScroll()
        // The first at once, later ones once the layout that made them is over (`onTableWidthChange`):
        // taken within it, the cards and the split view laid each other out in turn for six seconds
        // as the sidebar came back.
        .onTableWidthChange { width = $0 }
        .background(PageSurface())
    }

    static let widest: CGFloat = 1320

    private var span: Binding<TrafficSpan> {
        Binding { TrafficSpan(rawValue: spanRaw) ?? .minute } set: { spanRaw = $0.rawValue }
    }

    private var chosenExit: ExitFlowModel.Exit? {
        guard case .exit(let id)? = selection else { return nil }
        return inspection.model.exits.first { $0.id == id }
    }

    private var chart: TrafficChartModel {
        .make(span.wrappedValue, history: stats?.history ?? [], run: stats?.run ?? [], chosen: chosenExit.map { Set(ExitReading.nodes($0)) })
    }

    private var chosen: (name: String, share: Double)? {
        guard let exit = chosenExit else { return nil }
        let down = inspection.model.exits.reduce(UInt64(0)) { $0 &+ $1.rateDown }
        return (ExitReading.title(exit), down > 0 ? Double(exit.rateDown) / Double(down) : 0)
    }

    private var exitsNote: String {
        let exits = inspection.model.exits.count
        guard exits > 0 else { return "" }
        let count = Localization.count("共 %lld 个", exits)
        guard let apps = readings?.apps, apps > 0 else { return count }
        return count + L("，") + Localization.count("%lld 个应用在联网", apps)
    }

    /// The rates and apps from the exit flow's tracker (its smoothed readings), so the figure, the
    /// rows and the shares say the same; read from the open connections of one moment, the total
    /// fell to nearly zero each time connections were rebuilt. The connection count is the
    /// connections' own.
    private var readings: ActivityReadings? {
        guard core.state == .running || !connections.isEmpty else { return nil }
        let takeover = core.takeoverDescription
        // Not taken over: the conclusion already says so; no takeover reading.
        let shown = takeover.on || takeover.problem != nil
        // REJECT is a policy action, not traffic that leaves: counted as the exit flow counts.
        let leaving = connections.filter { !Outbound.isReject($0.outbound) }
        let rates = inspection.model.rates.values
        return ActivityReadings(down: Double(rates.reduce(UInt64(0)) { $0 &+ $1.rateDown }),
                                up: Double(rates.reduce(UInt64(0)) { $0 &+ $1.rateUp }),
                                total: ByteCount.adding(stats?.up ?? 0, stats?.down ?? 0),
                                // Moving real traffic (as a row needs, 1 KB/s): a reconnect's few bytes are not activity.
                                apps: rates.filter { Double($0.rate) >= ExitFlowTracker.runBytes }.count, connections: leaving.count,
                                takeover: shown ? takeover.title : nil)
    }
}

/// A section's title: the category's coloured line symbol and the name, in the system's section
/// header style, with
/// the section's one action on the right.
struct FormSectionTitle<Trailing: View>: View {
    let text: String
    let icon: String
    var tint: Color
    var trailing: Trailing

    init(text: String, icon: String, tint: Color, @ViewBuilder trailing: () -> Trailing) {
        self.text = text; self.icon = icon; self.tint = tint; self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 8) {
            Label {
                Text(L(text))
            } icon: {
                Image(systemName: icon).foregroundStyle(tint).frame(width: 18)
            }
            Spacer(minLength: 8)
            trailing
        }
    }
}

extension FormSectionTitle where Trailing == EmptyView {
    init(text: String, icon: String, tint: Color) {
        self.text = text; self.icon = icon; self.tint = tint; self.trailing = EmptyView()
    }
}

