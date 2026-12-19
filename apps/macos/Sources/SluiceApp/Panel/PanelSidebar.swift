import AppKit
import SluiceMenuKit
import SwiftUI

// The panel's sidebar: its six views and nothing else, the same system list as the main window's.
// For a day (12-18) the app or host list and the outcome filter were in it too: two lists with two
// selections in one column, the last rows drawn through the filter at its foot (user 12-19:
// “面板侧栏不能这样设计”). What narrows a table is now above that table (`RequestFilterBar`).

/// The panel's sidebar column: the search at the top, the six views as rows.
struct PanelSidebarColumn: View {
    let selection: Binding<RequestsViewKind>
    @Environment(\.windowSearch) private var search

    var body: some View {
        let current = selection.wrappedValue
        SidebarList(selection: Binding(get: { selection.wrappedValue }, set: { if let new = $0 { selection.wrappedValue = new } })) {
            ForEach(RequestsViewKind.allCases) { kind in
                SidebarRow(icon: kind.icon, title: kind.title, selected: current == kind)
                    .appHelp(kind.destinationTitle)
                    .sidebarListRow(kind)
            }
        }
        .safeAreaBar(edge: .top, spacing: 0) {
            if let search { SidebarSearchField(search: search) }
        }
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
    /// Unchanged state is not set again: each set redraws the bar.
    func update(_ new: State) { if state != new { state = new } }
}

/// The filters of a request view, in one row above its table: whose requests (an app or a host,
/// from a list with counts) at the left, which outcomes at the right.
struct RequestFilterBar: View {
    let model: RequestSources
    @State private var choosing = false

    var body: some View {
        let state = model.state
        let chosen = state.selected.map { key in state.entries.first { $0.id == key } ?? .init(id: key, title: key, process: nil, count: 0, failing: false) }
        HStack(spacing: DS.inline) {
            Button { choosing = true } label: {
                HStack(spacing: 4) {
                    if let process = chosen?.process {
                        Image(nsImage: AppNames.icon(process)).resizable().interpolation(.high).frame(width: 16, height: 16)
                    }
                    Text(verbatim: chosen?.title ?? L("全部来源")).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(DS.footnote).foregroundStyle(DS.ink2).accessibilityHidden(true)
                }
            }
            // As wide as its words; in the narrowest panel the words are cut, never the bar pushed
            // out of its column.
            .actionHelp("按应用或主机筛选", detail: "选择一个应用或主机，只看它的请求")
            .solidPopover(isPresented: $choosing, arrowEdge: .bottom) {
                RequestSourcesList(model: model) { choosing = false }
            }
            // First to its room: the segments beside it need no more than their own words.
            .layoutPriority(1)
            if chosen != nil {
                Button { model.change(.select(nil)) } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless).foregroundStyle(DS.ink2)
                    .actionHelp("显示全部", detail: "取消按应用或主机筛选")
                    .accessibilityLabel(L("显示全部"))
            }
            Spacer(minLength: DS.inline)
            GlassSegmented(options: [(PanelView.OutboundKind.all, L("全部"), nil), (.proxy, L("代理"), nil), (.direct, L("直连"), nil), (.reject, L("拒绝"), nil)],
                           selection: Binding(get: { state.kind }, set: { model.change(.kind($0)) }))
                .controlSize(.small).fixedSize().frame(maxWidth: 200, alignment: .trailing)
                .actionHelp("按处理结果筛选", detail: "全部、经代理、直连或被拒绝的请求")
        }
        .padding(.horizontal, DS.gutter).padding(.vertical, DS.inline)
    }
}

/// The apps or hosts to choose from, in the filter bar's popover: a search, the app/host switch,
/// then all requests and each app or host with its count, a red dot only where a connection
/// failed. Names keep one order so live updates never reshuffle them.
struct RequestSourcesList: View {
    let model: RequestSources
    var chosen: () -> Void = {}
    @State private var query = ""

    var body: some View {
        let state = model.state
        let byApp = state.grouping == .application
        let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries = wanted.isEmpty ? state.entries : state.entries.filter { $0.title.localizedCaseInsensitiveContains(wanted) }
        VStack(spacing: 0) {
            VStack(spacing: DS.inline) {
                GlassSegmented(options: [(RequestSources.Grouping.application, L("应用"), nil), (.host, L("主机"), nil)],
                               selection: Binding(get: { state.grouping }, set: { model.change(.grouping($0)) }))
                    .frame(maxWidth: .infinity)
                SearchField(prompt: byApp ? L("搜索应用") : L("搜索主机"), text: $query, width: nil)
            }
            .padding(12)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    if wanted.isEmpty {
                        row(state.active ? L("全部连接") : L("全部请求"), icon: "tray.full", count: state.total, failing: false, key: nil)
                    }
                    ForEach(entries) { entry in
                        row(entry.title, icon: byApp ? nil : "globe", process: entry.process, count: entry.count,
                            failing: entry.failing, cut: byApp ? .tail : .head, key: entry.id)
                    }
                    if entries.isEmpty, !wanted.isEmpty {
                        Text(L("无匹配的结果")).font(DS.body).foregroundStyle(DS.ink2).padding(.vertical, 24)
                    }
                }
                .padding(8)
            }
        }
        .frame(width: 300, height: 420)
    }

    private func row(_ title: String, icon: String? = nil, process: String? = nil, count: Int, failing: Bool,
                     cut: Text.TruncationMode = .tail, key: String?) -> some View {
        Button { model.change(.select(key)); chosen() } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(DS.footnote.weight(.semibold)).foregroundStyle(.tint)
                    .opacity(model.state.selected == key ? 1 : 0)
                Group {
                    if let process { Image(nsImage: AppNames.icon(process)).resizable().interpolation(.high) }
                    else if let icon { Image(systemName: icon).foregroundStyle(DS.ink2) }
                }
                .frame(width: 16, height: 16)
                Text(verbatim: title).foregroundStyle(DS.ink).lineLimit(1).truncationMode(cut)
                Spacer(minLength: 4)
                if failing {
                    Circle().fill(Verdict.problem.color).frame(width: 6, height: 6).accessibilityLabel(L("有连接失败的请求"))
                }
                Text(DisplayFormat.count(count)).monospacedDigit().foregroundStyle(DS.ink2)
            }
            .font(DS.body).padding(.horizontal, 8).frame(height: DS.tableRowHeight).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .appHelp(failing ? title + L("：有连接失败的请求") : title)
        .accessibilityAddTraits(model.state.selected == key ? .isSelected : [])
    }
}
