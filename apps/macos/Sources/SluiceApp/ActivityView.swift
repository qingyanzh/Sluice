import SluiceMenuKit
import Charts
import SwiftUI

/// The activity page (`docs/design-system.md` 7.4, 2026-12-09): is it working (the status band),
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
    /// show problems that earlier fixtures left in the shared core (12-14).
    private let events: AppEvents?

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
                        selection: $selection, inspection: inspection, live: live)
        .paneHeader { PaneHeader(title: "活动", inToolbar: true) {} trailing: {} }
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

/// The page's layout (`design-system.md` 7.4, 2026-12-09): the status band, the exit flow, and a
/// row of three facts (this Mac's network, the subscriptions, this run's traffic), cards on the
/// window's background; details are in the window's inspector.
struct ActivityColumns: View {
    @Environment(Core.self) private var core
    @ObservedObject var events: AppEvents
    @Binding var pane: Pane?
    @Binding var nodesIntent: NodesIntent?
    let connections: [ActiveConnection]
    let stats: TrafficStats?
    @Binding var selection: ActivitySelection?
    let inspection: ActivityInspection
    var live = true

    var body: some View {
        // Two cards on the window's background (design-system.md 7.4, 2026-12-09): the status
        // band and the exit flow. Details of what is selected (and of the default exit) are in
        // the window's inspector, not in more groups down the page.
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ActivityConclusion(events: events, pane: $pane, nodesIntent: $nodesIntent, failing: inspection.failing, part: .card,
                                   readings: readings)
                ActivityExitFlowSection(selection: $selection, inspection: inspection, live: live)
                ActivityGlanceRow(stats: stats)
            }
            .padding(20)
            .frame(maxWidth: 1320)
            .frame(maxWidth: .infinity)
        }
        // The cards pass under the toolbar behind the same hard edge the Form pages get on their
        // own (a bare ScrollView here got none: cards and the title overlapped, 12-10 in the VM).
        .scrollEdgeEffectStyle(.hard, for: .top)
        .pageScroll()
        .background(Self.pageBackground)
    }

    /// The page under the cards: the system's under-page grey in light mode, the window's black in
    /// dark mode, so the cards stand out in both (macOS 27: the window and content backgrounds are
    /// one colour, measured 2026-12-09).
    /// A card: the content background in light mode; a step lighter than the page in dark mode,
    /// as System Settings lifts its groups.
    static let cardBackground = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.055) : .controlBackgroundColor
    })

    static let pageBackground = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .windowBackgroundColor : .underPageBackgroundColor
    })

    /// The rates and apps from the exit flow's tracker (its smoothed readings), so the band, the
    /// rows and the cards say the same; read from the open connections of one moment, the total
    /// fell to nearly zero each time connections were rebuilt. The connection count is the
    /// connections' own.
    private var readings: ActivityReadings? {
        guard core.state == .running || !connections.isEmpty else { return nil }
        let takeover = core.takeoverDescription
        // Not taken over: the conclusion already says so; no takeover reading.
        let shown = takeover.on || takeover.problem != nil
        let coverage: String = takeover.problem ?? (core.displayedEnhancedModeOn ? L("全部流量经 Sluice") : L("仅接管读取系统代理的应用"))
        // REJECT is a policy action, not traffic that leaves: counted as the exit flow counts.
        let leaving = connections.filter { !Outbound.isReject($0.outbound) }
        let rates = inspection.model.rates.values
        return ActivityReadings(down: Double(rates.reduce(UInt64(0)) { $0 &+ $1.rateDown }),
                                up: Double(rates.reduce(UInt64(0)) { $0 &+ $1.rateUp }),
                                // Moving real traffic (as a row needs, 1 KB/s): a reconnect's few bytes are not activity.
                                apps: rates.filter { Double($0.rate) >= ExitFlowTracker.runBytes }.count, connections: leaving.count,
                                takeover: shown ? takeover.title : nil, coverage: coverage)
    }
}

/// A section's title: the category's coloured line symbol and the name, in the system's section
/// header style (`design-system.md` 7: the coloured line icons stay; no filled tiles), with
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

struct DashboardCard<Content: View>: View {
    let title: String
    let icon: String
    var tint: Color?
    var note = ""
    var action: (title: String, icon: String, perform: () -> Void)? = nil
    var actionEnabled = true
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                CardTitle(text: title, icon: icon, tint: tint)
                Spacer(minLength: 8)
                if !note.isEmpty { Text(note).font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink3)
                    .fixedSize(horizontal: false, vertical: true) }
                if let action {
                    Button(L(action.title), systemImage: action.icon, action: action.perform)
                        .inlineLink()
                        .disabled(!actionEnabled).fixedSize().appHelp(action.title)
                }
            }
            // Content sits in the middle of the space under the title, so a short card has even
            // margins above and below instead of an empty band at the bottom.
            VStack(alignment: .leading, spacing: 12) { content }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .modifier(DashboardSurface())
    }
}

/// A dashboard block's surface: a card, or on a flat page a block under a hairline.
private struct DashboardSurface: ViewModifier {
    @Environment(\.flatSurfaces) private var flat
    func body(content: Content) -> some View {
        if flat {
            content.frame(minWidth: 0, maxWidth: .infinity)
                .frame(height: DS.dashboardCardHeight - DS.cardPadding, alignment: .topLeading)
                .flatBlock()
        } else {
            content.padding(DS.cardPadding)
                .frame(minWidth: 0, maxWidth: .infinity)
                .frame(height: DS.dashboardCardHeight, alignment: .topLeading)
                .glass()
        }
    }
}



extension View {
    /// A card of the activity page (7.4): the system's content background on the window's,
    /// 12 pt corners and a hairline edge; no glass, shadow or gradient (0.3).
    func activityCard() -> some View {
        background(ActivityColumns.cardBackground, in: RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DS.radius, style: .continuous).strokeBorder(DS.stroke.opacity(0.5), lineWidth: 0.5))
    }
}
