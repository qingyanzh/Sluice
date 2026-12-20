import AppKit
import SwiftUI

/// The core's log: the panel's 日志 view, with its own filter, follow, more and search as the
/// view's toolbar items.
struct LogsView: View {
    @Environment(Core.self) var core
    /// The panel's view switch, at the left of this view's toolbar.
    let view: Binding<RequestsViewKind>
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    @State private var filter = ""
    @State private var follow = true
    @State private var kind = Kind.all
    @AppStorage("logs.wrap") private var wrap = true
    @PrivacySetting private var privacy

    /// Which lines to show: everything, one routing decision per connection, the core's
    /// other messages, or only warnings and errors.
    @State private var kindList = RequestSources()
    @State private var inspected = PanelSelection<LogLine>()

    /// The sidebar's list: routing, system and problem lines, with how many of each.
    static func kinds(_ logs: [LogLine], selected: Kind) -> RequestSources.State {
        let symbols: [Kind: String] = [.routing: "arrow.triangle.branch", .system: "gearshape", .problems: "exclamationmark.triangle"]
        let entries = [Kind.routing, .system, .problems].map { kind in
            RequestSources.Entry(id: String(describing: kind), title: L(kind.title), process: nil,
                                 count: logs.filter(kind.admits).count, failing: false, symbol: symbols[kind])
        }
        return RequestSources.State(entries: entries, total: logs.count, selected: selected == .all ? nil : String(describing: selected),
                                    allTitle: L("全部日志"), groups: false)
    }

    enum Kind: Hashable, CaseIterable { case all, routing, system, problems
        var title: String {
            switch self { case .all: "全部"; case .routing: "路由"; case .system: "系统"; case .problems: "问题" }
        }
        func admits(_ line: LogLine) -> Bool {
            switch self {
            case .all: true
            case .routing: RoutingLog(line.message) != nil
            case .system: RoutingLog(line.message) == nil
            case .problems: LogSeverity(level: line.level) != .normal
            }
        }
    }

    var body: some View { LiveScope(core.live) { liveBody } }

    /// Lines as shown, copied and searched: what the person hid stays hidden (emails, node
    /// servers, exit IPs the core writes, `PrivacyDisplay.redact`), and the search reads the
    /// masked words, so it never finds a hidden value (VM round 17: 89 hits for a hidden server).
    static func shown(_ logs: [LogLine], privacy: PrivacyDisplay, filter: String) -> [LogLine] {
        let all = privacy.hidden.isEmpty ? logs
            : logs.map { LogLine(id: $0.id, time: $0.time, level: $0.level, message: privacy.redact($0.message)) }
        guard !filter.isEmpty else { return all }
        return all.filter {
            $0.message.localizedCaseInsensitiveContains(filter) || $0.level.localizedCaseInsensitiveContains(filter)
                || LogLevel($0.level).label.localizedCaseInsensitiveContains(filter)
        }
    }
    @ViewBuilder private var liveBody: some View {
        let problems = core.logs.filter { LogSeverity(level: $0.level) != .normal }.count
        let lines = Self.shown(core.logs, privacy: privacy, filter: filter).filter(kind.admits)
        VStack(spacing: 0) {
            // The controls are the window's toolbar items, as Finder's. The count of problems is a state and goes to the status line.
            Color.clear.frame(height: 0)
                .modifier(PanelToolbar(owner: .logs, selection: view,
                                       expanded: Self.viewFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText),
                                       items: toolbarItems(lines)))
                .background(PageSearch(id: "panel.logs", prompt: "搜索日志", text: $filter))
                // Its part of the panel's fixed toolbar: which lines, following the newest, more.
                .panelCommands(.logs, signature: AnyHashable([Kind.allCases.firstIndex(of: kind) ?? 0, follow ? 1 : 0, wrap ? 1 : 0, lines.isEmpty ? 1 : 0]),
                               toggle: .init(title: "跟随最新", symbol: "arrow.down.to.line", on: follow,
                                             help: follow ? "正在跟随最新日志；点按停止自动滚动" : "已暂停跟随；点按自动滚动到最新日志") { follow.toggle() },
                               more: [
                                .init(title: "导出…", symbol: "square.and.arrow.up", enabled: !lines.isEmpty) { exportLogs(lines) },
                                .init(title: "自动换行", symbol: "text.word.spacing", checked: wrap) { wrap.toggle() },
                                .init(title: "清除日志", symbol: "trash", destructive: true, dividerBefore: true) {
                                    Confirmation.ask(.init(title: L("清除日志"), message: L("将清除窗口中显示的日志，磁盘上的日志文件不受影响。此操作无法撤销"), button: L("清除"))) { core.clearLogs() }
                                },
                               ])
            NativeLogTable(lines: lines, follow: follow, wrap: wrap, onSelect: { inspected.row = $0 })
                // Which lines, in the panel's sidebar with their counts (the toolbar's filter before).
                .panelSources(.logs, model: kindList, state: Self.kinds(core.logs, selected: kind)) { id in
                    kind = Kind.allCases.first { String(describing: $0) == id } ?? .all
                }
                // The chosen line whole, as the other five views show their row (review 12-19).
                .panelInspector(.logs, help: "在右侧显示选中日志的完整内容", shownKey: "panel.logs.inspector") {
                    LogInspectorPane(model: inspected, lines: lines)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if lines.isEmpty {
                        EmptyState(icon: "doc.text.magnifyingglass", title: core.logs.isEmpty ? "暂无日志" : "无匹配的日志",
                                   detail: core.logs.isEmpty ? "内核输出和应用操作将显示在此处" : "调整搜索条件或关闭问题筛选以查看其他日志",
                                   action: core.logs.isEmpty ? nil : ("清除筛选", { filter = ""; kind = .all }))
                    }
                }
            // A status line under the list, as Finder's: it only counts.
            Divider()
            HStack {
                Text(problems == 0 ? "显示 \(lines.count) / \(core.logs.count) 条 · 无警告 · 最多保留 2000 条"
                                   : "显示 \(lines.count) / \(core.logs.count) 条 · \(problems) 条警告或错误 · 最多保留 2000 条")
                Spacer()
            }.font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2).padding(.horizontal, DS.gutter).padding(.vertical, 8)
        }
    }

    /// As the page narrows the search field shortens first; only then do the four kinds fold
    /// into one menu (measured in the running window, macOS 27).
    static let searchFits = ToolbarFit(iconsOnly: 1000, withText: 1100)
    static let kindsFit = ToolbarFit(iconsOnly: 920, withText: 1020)
    /// The panel's six views fold into a menu last (measured in the running window, macOS 27).
    static let viewFits = ToolbarFit(iconsOnly: 760, withText: 860)

    /// The same choice folded into one menu: the filter symbol, the names inside.
    private var kindMenu: some View {
        Menu {
            Picker("筛选", selection: $kind) {
                ForEach(Kind.allCases, id: \.self) { kind in
                    Text(LocalizedStringKey(kind.title)).tag(kind)
                }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            Label("筛选", systemImage: kind == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle")
        }
        .glassMenu()
        .actionHelp("筛选", detail: "全部、路由、系统或仅警告与错误")
    }

    /// Following is a state: the accent while it follows, the text colour while paused.
    private var followButton: some View {
        PageStateButton(title: "跟随最新", symbol: "arrow.down.to.line", on: follow,
                        help: follow ? "正在跟随最新日志；点按停止自动滚动" : "已暂停跟随；点按自动滚动到最新日志") { follow.toggle() }
    }

    /// Export, a view option and the destructive action, out of the way.
    @ViewBuilder private func moreMenu(_ lines: [LogLine], toolbar: Bool) -> some View {
        let menu = Menu {
            Button("导出…", systemImage: "square.and.arrow.up") { exportLogs(lines) }.disabled(lines.isEmpty)
            Toggle("自动换行", systemImage: "text.word.spacing", isOn: $wrap)
            Divider()
            Button("清除日志", systemImage: "trash", role: .destructive) {
                Confirmation.ask(.init(title: L("清除日志"), message: L("将清除窗口中显示的日志，磁盘上的日志文件不受影响。此操作无法撤销"), button: L("清除"))) { core.clearLogs() }
            }
        } label: { Label("更多", systemImage: "ellipsis") }
            .actionHelp("更多", detail: "导出、自动换行与清除日志（不删除磁盘日志文件）")
        // A toolbar item drawn by the toolbar; the round icon before macOS 26.1.
        if toolbar { menu.toolbarMenu(indicator: false) } else { menu.roundMenu() }
    }

    /// The page's items in Finder's order: filter, follow, more, then the search field; each
    /// its own capsule (a `ToolbarSpacer` between).
    @ViewBuilder private func toolbarItems(_ lines: [LogLine]) -> some View {
        PageChoice(id: "panel.logs.kind", title: "筛选", options: Kind.allCases.map { ($0, $0.title) }, selection: $kind,
                   expanded: Self.kindsFit.fits(pageWidth: pageWidth, showsText: toolbarShowsText),
                   help: "全部、路由、系统或仅警告与错误")
        PageItem("panel.logs.follow") { followButton }
        PageItem("panel.logs.more") { moreMenu(lines, toolbar: true) }
    }

    private func exportLogs(_ lines: [LogLine]) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Sluice.log"
        panel.message = L("导出当前显示的 \(lines.count) 条日志")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try lines.map { "[\($0.time)] \($0.level) \($0.message)" }.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch { core.fail(L("导出日志"), error) }
    }

}

/// The system's search field (`NSSearchField`), drawn by the system wherever it is placed.
