import AppKit
import SluiceMenuKit
import SwiftUI

// The panel's sidebar (design-system.md 3.3): the system's sidebar column at the window's root,
// as the main window's, so it has the same glass, reaches the window's top edge under the window
// buttons and folds with the system's switch. The request views (最近, 活动) fill it with their
// app or host list, as they fill the inspector column (`WindowInspector`, the same object: who
// owns it, its content, whether people keep it open). The other four views have none.
//
// User, 12-16: “面板侧边栏现在还没有修好” (its look differed from the main window's sidebar; it
// hid itself in narrow windows). It was the views' own list under the toolbar until 12-17. The
// two tries on 12-15 failed because the split view reported its content's ideal width as the
// window's minimum; the panel's minimum is its own since 12-16 (`PanelMinimumSize`), which the
// test VM confirmed for this structure on 12-17 (680 pt with the sidebar shown or folded, also
// after 1640 pt).

private struct PanelSidebarKey: EnvironmentKey { static let defaultValue: WindowInspector? = nil }
extension EnvironmentValues {
    /// The view's own sidebar, which the panel shows in its sidebar column while the view is on
    /// screen (nil outside the panel).
    var panelSidebar: WindowInspector? {
        get { self[PanelSidebarKey.self] }
        set { self[PanelSidebarKey.self] = newValue }
    }
}

/// The panel's sidebar column (design-system.md 3.3): its band (window buttons, the switch at the
/// right edge) and the search at the top, the six views as rows, and under them the list the view
/// on screen gives (最近 and 活动: apps or hosts).
struct PanelSidebarColumn: View {
    let selection: Binding<RequestsViewKind>
    /// Each view's own list (`RequestSourcesList`), empty for the views without one. Every list
    /// once shown stays in the column and is only shown or hidden: swapping one in on each switch
    /// put its table back in the window and laid the column out again (profiled 12-18: most of a
    /// 200–260 ms switch to 最近 or 活动).
    let sources: [RequestsViewKind: WindowInspector]
    @Environment(\.windowSidebar) private var sidebar
    @Environment(\.windowSearch) private var search

    var body: some View {
        let current = selection.wrappedValue
        VStack(spacing: 0) {
            SidebarList(selection: Binding(get: { selection.wrappedValue }, set: { if let new = $0 { selection.wrappedValue = new } })) {
                ForEach(RequestsViewKind.allCases) { kind in
                    SidebarRow(icon: kind.icon, title: kind.title, selected: current == kind)
                        .appHelp(kind.destinationTitle)
                        .sidebarListRow(kind)
                }
            }
            .scrollDisabled(true)
            .frame(height: Self.viewsHeight)
            ZStack(alignment: .top) {
                ForEach(RequestsViewKind.allCases) { kind in
                    if let list = sources[kind], list.owner != nil, let content = list.content {
                        content
                            .opacity(kind == current ? 1 : 0)
                            .allowsHitTesting(kind == current)
                            .accessibilityHidden(kind != current)
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
        // One width whatever the view: the column took its content's width, narrower for the views
        // without a list, and the table's left edge moved on each switch (review 12-18).
        .frame(width: DS.sidebarWidth)
        .safeAreaBar(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if let sidebar { SidebarBand(sidebar: sidebar) } else { Color.clear.frame(height: DS.barHeight) }
                if let search { SidebarSearchField(search: search) }
            }
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    /// Six system sidebar rows and the list's own margins (measured, macOS 27).
    static let viewsHeight: CGFloat = CGFloat(RequestsViewKind.allCases.count) * DS.navigationRowHeight + 20
}

extension RequestsViewKind {
    /// The view's symbol in the panel's sidebar.
    var icon: String {
        switch self {
        case .recent: "clock"
        case .active: "bolt.horizontal"
        case .dns: "globe"
        case .clients: "desktopcomputer"
        case .traffic: "chart.bar"
        case .logs: "doc.plaintext"
        }
    }
}

/// Gives a SwiftUI view its window (to widen it), without keeping it alive.
final class WindowHandle {
    weak var window: NSWindow?
}

struct WindowHandleReader: NSViewRepresentable {
    let handle: WindowHandle
    func makeNSView(context: Context) -> Probe { Probe(handle: handle) }
    func updateNSView(_ nsView: Probe, context: Context) {}
    final class Probe: NSView {
        let handle: WindowHandle
        init(handle: WindowHandle) { self.handle = handle; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            handle.window = window
        }
    }
}

/// What a request view's sidebar shows, kept by the view and read by the sidebar column
/// (`RequestSourcesList`): the view's filters stay the view's; the list only shows them and asks
/// for changes.
@Observable @MainActor final class RequestSources {
    typealias Grouping = DashboardRequestFilters.Grouping
    struct Entry: Equatable, Identifiable {
        let id: String
        let title: String
        /// The app's process, for its icon (by application); nil by host.
        let process: String?
        let count: Int
        /// Some of its requests failed to connect (6.4: refusing is an action, not an exception).
        let failing: Bool
    }
    struct State: Equatable {
        var active = false
        var grouping = Grouping.application
        var entries: [Entry] = []
        var total = 0
        var selected: String?
        var kind = PanelView.OutboundKind.all
    }
    enum Change { case grouping(Grouping), select(String?), kind(PanelView.OutboundKind) }
    private(set) var state = State()
    @ObservationIgnored var change: (Change) -> Void = { _ in }
    /// Unchanged state is not set again: each set redraws the column.
    func update(_ new: State) { if state != new { state = new } }
}

/// The app or host list (the user's plan C, design-system.md 3.3): at its top the app/host switch,
/// level with the table's header; under it all requests, then each app or host with its count, a
/// red dot only where a connection failed; at its foot, level with the table's status line, which
/// outcomes to show. Names keep one order so live updates never reshuffle them.
struct RequestSourcesList: View {
    let model: RequestSources
    private enum Choice: Hashable { case all, group(String) }

    var body: some View {
        let state = model.state
        let byApp = state.grouping == .application
        List(selection: Binding<Choice?>(get: { state.selected.map(Choice.group) ?? .all }, set: { choice in
            guard let choice else { return }
            switch choice {
            case .all: model.change(.select(nil))
            case .group(let key): model.change(.select(key))
            }
        })) {
            row(state.active ? L("全部连接") : L("全部请求"), icon: "tray.full", count: state.total, failing: false)
                .tag(Choice.all)
            ForEach(state.entries) { entry in
                row(entry.title, icon: byApp ? nil : "globe", process: entry.process, count: entry.count,
                    failing: entry.failing, cut: byApp ? .tail : .head)
                    .tag(Choice.group(entry.id))
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .top, spacing: 0) {
            GlassSegmented(options: [(RequestSources.Grouping.application, L("应用"), nil), (.host, L("主机"), nil)],
                           selection: Binding(get: { state.grouping }, set: { model.change(.grouping($0)) }))
                .controlSize(.small).fixedSize()
                .frame(maxWidth: .infinity).frame(height: DashboardRequestsView.edgeHeight)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            GlassSegmented(options: [(PanelView.OutboundKind.all, L("全部"), nil), (.proxy, L("代理"), nil), (.direct, L("直连"), nil), (.reject, L("拒绝"), nil)],
                           selection: Binding(get: { state.kind }, set: { model.change(.kind($0)) }))
                .controlSize(.small).fixedSize()
                .frame(maxWidth: .infinity).frame(height: DashboardRequestsView.edgeHeight)
                // Clear of the sidebar's rounded foot and its edges (review 12-18: flush with the
                // window's corner).
                .padding(.horizontal, 12).padding(.bottom, 12)
                .actionHelp("按处理结果筛选", detail: "全部、经代理、直连或被拒绝的请求")
        }
    }

    /// A system list row: selection, focus, row height and keyboard navigation belong to List.
    private func row(_ title: String, icon: String? = nil, process: String? = nil, count: Int, failing: Bool,
                     cut: Text.TruncationMode = .tail) -> some View {
        HStack(spacing: 8) {
            if let process {
                Image(nsImage: AppNames.icon(process)).resizable().interpolation(.high).frame(width: 16, height: 16)
            } else if let icon {
                Image(systemName: icon)
            }
            Text(verbatim: title).lineLimit(1).truncationMode(cut)
            Spacer(minLength: 4)
            if failing {
                Circle().fill(Verdict.problem.color).frame(width: 6, height: 6).accessibilityLabel(L("有连接失败的请求"))
            }
            // System sidebar List: the system style turns the count white on the selected row (6.2).
            Text(DisplayFormat.count(count)).monospacedDigit().foregroundStyle(.secondary)
        }
        .appHelp(failing ? title + L("：有连接失败的请求") : title)
    }
}
