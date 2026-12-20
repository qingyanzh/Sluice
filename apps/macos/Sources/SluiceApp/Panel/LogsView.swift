import AppKit
import SwiftUI

/// The core's log: the panel's 日志 view, with its own filter, follow, more and search as the
/// view's toolbar items.
struct LogsView: View {
    @Environment(Core.self) var core
    @State private var filter = ""
    @State private var follow = true
    @State private var kind = Kind.all
    @AppStorage("logs.wrap") private var wrap = true
    @PrivacySetting private var privacy

    /// Which lines to show: everything, one routing decision per connection, the core's
    /// other messages, or only warnings and errors.
    @State private var kindList = RequestSources()
    @State private var inspected = PanelSelection<LogLine>()

    /// Which lines are routing decisions, read once a line (`RoutingLog` is a regular
    /// expression): the sidebar's counts and the list's filter asked it of all 2,000 kept lines
    /// four times on every evaluation of this view (12-20, the largest part of a panel switch).
    @State private var routing = LogRouting()

    /// The sidebar's list: routing, system and problem lines, with how many of each.
    static func kinds(_ logs: [LogLine], selected: Kind, routing: LogRouting = LogRouting()) -> RequestSources.State {
        let symbols: [Kind: String] = [.routing: "arrow.triangle.branch", .system: "gearshape", .problems: "exclamationmark.triangle"]
        let routed = logs.reduce(0) { $0 + (routing.isRouting($1) ? 1 : 0) }
        let problems = logs.reduce(0) { $0 + (LogSeverity(level: $1.level) != .normal ? 1 : 0) }
        let counts: [Kind: Int] = [.routing: routed, .system: logs.count - routed, .problems: problems]
        let entries = [Kind.routing, .system, .problems].map { kind in
            RequestSources.Entry(id: String(describing: kind), title: L(kind.title), process: nil,
                                 count: counts[kind] ?? 0, failing: false, symbol: symbols[kind])
        }
        return RequestSources.State(entries: entries, total: logs.count, selected: selected == .all ? nil : String(describing: selected),
                                    allTitle: L("全部日志"), groups: false)
    }

    enum Kind: Hashable, CaseIterable { case all, routing, system, problems
        var title: String {
            switch self { case .all: "全部"; case .routing: "路由"; case .system: "系统"; case .problems: "问题" }
        }
        func admits(_ line: LogLine) -> Bool { admits(line, routing: LogRouting()) }
        func admits(_ line: LogLine, routing: LogRouting) -> Bool {
            switch self {
            case .all: true
            case .routing: routing.isRouting(line)
            case .system: !routing.isRouting(line)
            case .problems: LogSeverity(level: line.level) != .normal
            }
        }
    }

    var body: some View {
        LiveScope(core.live) { liveBody } 
    }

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
        // The kept lines' kinds first, from their own words (a hidden value masked does not change
        // whether a line is a routing decision); the shown lines are then found by their ids.
        let _ = routing.keep(core.logs)
        let chosen = kind, routing = routing
        let lines = Self.shown(core.logs, privacy: privacy, filter: filter).filter { chosen.admits($0, routing: routing) }
        VStack(spacing: 0) {
            // The controls are the window's toolbar items, as Finder's. The count of problems is a state and goes to the status line.
            Color.clear.frame(height: 0)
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
                .panelSources(.logs, model: kindList, state: Self.kinds(core.logs, selected: kind, routing: routing)) { id in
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

/// Whether each log line is a routing decision (`RoutingLog`), worked out once a line and kept
/// by its id while the line is kept. A cache, not state people see: never observed.
final class LogRouting {
    private var known: [Int: Bool] = [:]
    func isRouting(_ line: LogLine) -> Bool {
        if let known = known[line.id] { return known }
        let routing = RoutingLog(line.message) != nil
        known[line.id] = routing
        return routing
    }
    /// Classifies `lines` and forgets lines no longer kept (the log keeps 2,000).
    func keep(_ lines: [LogLine]) {
        for line in lines where known[line.id] == nil { known[line.id] = RoutingLog(line.message) != nil }
        if known.count > lines.count * 2 {
            let ids = Set(lines.map(\.id))
            known = known.filter { ids.contains($0.key) }
        }
    }
}
