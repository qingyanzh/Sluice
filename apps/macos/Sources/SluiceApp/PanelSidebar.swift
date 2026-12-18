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

/// When the sidebar fits beside the table and, while it shows, the inspector: by the width of the
/// window's content, which the panel measures itself. Narrower, the column folds by itself and
/// comes back as the window widens, keeping people's choice; showing it where it does not fit
/// widens the window, as the system's sidebars do. Below this the window laid the columns out
/// wider than itself and pushed the inspector past its edge (VM 12-17). The split view's own width
/// is no measure: in a narrow window the system squeezes the inspector (680 pt measured 600 pt).
enum PanelSidebarRoom {
    /// The narrowest the request table stays readable beside the sidebar: time, client and URL.
    static let table: CGFloat = 420
    static func needed(inspector: Bool) -> CGFloat {
        DS.sidebarWidth + table + (inspector ? DS.inspectorWidth : 0)
    }
    static func fits(windowWidth: CGFloat, inspector: Bool) -> Bool {
        windowWidth >= needed(inspector: inspector)
    }
    /// The frame that gives the sidebar its room: wider by what is missing, kept on the screen
    /// (moved left where the right edge would leave it).
    static func widened(_ frame: NSRect, windowWidth: CGFloat, inspector: Bool, screen: NSRect?) -> NSRect {
        let missing = needed(inspector: inspector) - windowWidth
        guard missing > 0 else { return frame }
        var out = frame
        out.size.width += missing.rounded(.up)
        if let screen {
            out.size.width = min(out.size.width, screen.width)
            if out.maxX > screen.maxX { out.origin.x = max(screen.minX, screen.maxX - out.width) }
        }
        return out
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
                // Clear of the sidebar's rounded foot: level with the table's status line it sat in
                // the corner, cramped against the window's edge (user 12-17).
                .padding(.bottom, 8)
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
