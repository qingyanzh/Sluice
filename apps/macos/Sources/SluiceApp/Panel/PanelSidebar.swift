import AppKit
import SluiceMenuKit
import SwiftUI

// The panel's sidebar: whose requests to show, the apps (or hosts) of 最近 and 活动 with their
// counts, as before 12-18 (user 12-19: “面板侧边栏不如原来放在顶部 应用放在侧边栏的设计”). The six
// views are the toolbar's segments, as Activity Monitor's; a view with no such list folds the
// sidebar.

/// The request view on screen lends its sources to the window's sidebar column.
@Observable @MainActor final class PanelSourcesSlot {
    private(set) var owner: String?
    private(set) var model: RequestSources?
    func attach(_ owner: String, _ model: RequestSources) {
        if self.owner != owner { self.owner = owner; self.model = model }
    }
    func detach(_ owner: String) {
        guard self.owner == owner else { return }
        self.owner = nil; model = nil
    }
}

extension EnvironmentValues {
    @Entry var panelSources: PanelSourcesSlot? = nil
}

/// The panel's sidebar column: by app or by host, then all requests and each source with its
/// count; a red dot where a connection failed. Names keep one order, so live updates never
/// reshuffle the rows under the pointer.
struct PanelSourcesColumn: View {
    let model: RequestSources
    private static let all = "\u{1F}all"

    var body: some View {
        let state = model.state
        let byApp = state.grouping == .application
        SidebarList(selection: Binding(get: { state.selected ?? Self.all },
                                       set: { new in model.change(.select(new == Self.all ? nil : new)) })) {
            Section {
                row(state.allTitle ?? (state.active ? L("全部连接") : L("全部请求")), symbol: "tray.full", process: nil, count: state.total, failing: false)
                    .sidebarListRow(Self.all)
                ForEach(state.entries) { entry in
                    row(entry.title, symbol: entry.symbol ?? (byApp ? nil : "globe"), process: entry.process, count: entry.count, failing: entry.failing,
                        cut: byApp ? .tail : .head)
                        .sidebarListRow(entry.id)
                }
            }
        }
        .safeAreaBar(edge: .top, spacing: 0) {
            if state.groups {
            GlassSegmented(options: [(RequestSources.Grouping.application, L("应用"), nil), (.host, L("主机"), nil)],
                           selection: Binding(get: { state.grouping }, set: { model.change(.grouping($0)) }))
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12).padding(.bottom, 8)
                .actionHelp("按应用或主机", detail: "侧栏按应用或按主机列出请求")
            }
        }
    }

    private func row(_ title: String, symbol: String?, process: String?, count: Int, failing: Bool,
                     cut: Text.TruncationMode = .tail) -> some View {
        Label {
            HStack(spacing: 8) {
                Text(verbatim: title).lineLimit(1).truncationMode(cut)
                Spacer(minLength: 4)
                if failing {
                    Circle().fill(Verdict.problem.fill).frame(width: 6, height: 6).accessibilityLabel(L("有连接失败的请求"))
                }
                Text(DisplayFormat.count(count)).monospacedDigit().foregroundStyle(.secondary)
            }
        } icon: {
            if let process {
                Image(nsImage: AppNames.icon(process)).resizable().interpolation(.high).frame(width: 16, height: 16)
            } else if let symbol {
                Image(systemName: symbol).font(DS.body).imageScale(.medium)
            }
        }
        .listItemTint(.monochrome)
        .appHelp(failing ? title + L("：有连接失败的请求") : title)
    }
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

/// What a request view can be narrowed to, kept by the view and read by its filter bar
/// (`RequestFilterBar`): the view's filters stay the view's; the bar only shows them and asks for
/// changes.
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
        /// A symbol for an entry that is no app (a record type, a log kind, a kind of client).
        var symbol: String? = nil
    }
    struct State: Equatable {
        var active = false
        var grouping = Grouping.application
        var entries: [Entry] = []
        var total = 0
        var selected: String?
        var kind = PanelView.OutboundKind.all
        /// The first row's name; nil says 全部请求 or 全部连接.
        var allTitle: String? = nil
        /// The app/host switch above the list (the request views only).
        var groups = true
    }
    enum Change { case grouping(Grouping), select(String?), kind(PanelView.OutboundKind) }
    private(set) var state = State()
    @ObservationIgnored var change: (Change) -> Void = { _ in }
    /// Unchanged state is not set again: each set redraws the bar.
    func update(_ new: State) { if state != new { state = new } }
}

extension View {
    /// The view's list in the panel's sidebar while it shows (`PanelSourcesColumn`): `state` is
    /// what it lists, `select` what a row chosen there does.
    func panelSources(_ owner: RequestsViewKind, model: RequestSources, state: RequestSources.State,
                      select: @escaping (String?) -> Void) -> some View {
        modifier(PanelSourcesAttach(owner: "panel.\(owner.rawValue)", model: model, state: state, select: select))
    }
}

private struct PanelSourcesAttach: ViewModifier {
    let owner: String
    let model: RequestSources
    let state: RequestSources.State
    let select: (String?) -> Void
    @Environment(\.panelSources) private var slot
    @Environment(\.pageActive) private var active
    func body(content: Content) -> some View {
        content
            .onChange(of: state, initial: true) { _, new in model.update(new) }
            .onChange(of: active, initial: true) { _, shown in
                model.change = { change in if case .select(let key) = change { select(key) } }
                if shown { slot?.attach(owner, model) } else { slot?.detach(owner) }
            }
    }
}
