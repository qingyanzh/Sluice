import AppKit
import SluiceMenuKit
import SwiftUI

// The inspectors of the panel's 流量, DNS, 客户端 and 日志 views: each view's selected row in the
// window's inspector column, as 最近 and 活动 show a request (user 12-19: “你怎么把检查器砍了”).

/// What a panel view's inspector shows: kept by the view, read by the pane in the column.
@Observable @MainActor final class PanelSelection<Row: Equatable> {
    var row: Row?
}

extension View {
    /// Fills the window's inspector column with `pane` while this panel view is on screen; people's
    /// choice to show or hide it is kept under `key`.
    func panelInspector(_ owner: RequestsViewKind, help: String, shownKey: String, @ViewBuilder pane: @escaping () -> some View) -> some View {
        modifier(PanelInspectorAttach(owner: "panel.\(owner.rawValue)", help: help, shownKey: shownKey, pane: { AnyView(pane()) }))
    }
}

private struct PanelInspectorAttach: ViewModifier {
    let owner: String
    let help: String
    let shownKey: String
    let pane: () -> AnyView
    @Environment(\.windowInspector) private var inspector
    @Environment(\.pageActive) private var active
    func body(content: Content) -> some View {
        content.onChange(of: active, initial: true) { _, shown in
            guard shown, let inspector, inspector.owner != owner else { return }
            let defaults = UserDefaults.standard
            let open = defaults.object(forKey: shownKey) as? Bool ?? true
            inspector.attach(owner, shown: open, help: L(help)) { defaults.set($0, forKey: shownKey) }
            inspector.show(owner, pane())
        }
    }
}

/// The inspector's words where nothing is selected.
struct PanelNothingSelected: View {
    let title: String
    let detail: String
    var body: some View {
        ContentUnavailableView {
            EmptyLabel(L(title), "sidebar.right")
        } description: {
            Text(L(detail)).foregroundStyle(DS.ink2)
        }
    }
}

// MARK: 流量

/// An app's traffic: what it moved, through which exits, whose traffic.
struct TrafficInspectorPane: View {
    let model: PanelSelection<AppTraffic>
    @Environment(Core.self) private var core
    var body: some View {
        if let row = model.row {
            Form {
                Section {
                    HStack(spacing: 12) {
                        Image(nsImage: AppNames.icon(row.app)).resizable().interpolation(.high).frame(width: 40, height: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            let name = row.app.map { ApplicationRequestFilter.name($0) } ?? L("未识别的应用")
                            Text(verbatim: name).font(DS.toolbarTitle).lineLimit(2).truncationMode(.middle)
                            Text(verbatim: readingLine([Localization.count("%lld 个连接", row.connections),
                                                        row.rateDown + row.rateUp == 0 ? L("当前无流量") : flowReading(row.rateDown, row.rateUp)]))
                                .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section(L("流量")) {
                    LabeledContent(L("下载"), value: DisplayFormat.bytes(unsigned: row.down, precision: .detail)).monospacedDigit()
                    LabeledContent(L("上传"), value: DisplayFormat.bytes(unsigned: row.up, precision: .detail)).monospacedDigit()
                }
                Section {
                    ForEach(row.children ?? [row]) { exit in
                        LabeledContent {
                            Text(verbatim: DisplayFormat.bytes(unsigned: ByteCount.adding(exit.up, exit.down))).monospacedDigit().foregroundStyle(DS.ink2)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: exit.exit.map { Outbound.title($0) } ?? DisplayFormat.none).lineLimit(1)
                                Text(verbatim: readingLine([exit.policy.map { Outbound.isBuiltIn($0) ? Outbound.title($0) : subscriptionShortLabel($0) }, exit.source].compactMap { $0 }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }))
                                    .font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                            }
                        }
                    }
                } header: {
                    InspectorSectionHeader(title: L("出口")) { Button(L("查看请求")) { core.showPanel(.recent) } }
                }
            }
            .formStyle(.cards)
            .id(row.id)
        } else {
            PanelNothingSelected(title: "未选择应用", detail: "选择一行，查看应用的流量与出口")
        }
    }
}

// MARK: DNS

/// A cached name: what it resolved to and for how long.
struct DNSInspectorPane: View {
    let model: PanelSelection<DNSCacheEntry>
    var body: some View {
        if let entry = model.row {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: entry.name).font(DS.toolbarTitle).lineLimit(3).textSelection(.enabled)
                        Text(verbatim: readingLine([entry.type, String(format: L("剩余 %lld 秒"), entry.ttl)]))
                            .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
                    }
                    .padding(.vertical, 4)
                }
                Section {
                    if entry.answers.isEmpty { Text(L("无解析结果")).foregroundStyle(DS.ink2) }
                    ForEach(entry.answers, id: \.self) { answer in
                        HStack {
                            Text(verbatim: answer).monospacedDigit().textSelection(.enabled)
                            Spacer(minLength: 8)
                            CopyValueButton(help: "拷贝", value: answer)
                        }
                    }
                } header: {
                    InspectorSectionHeader(title: L("解析结果")) {
                        HStack(spacing: 12) {
                            Button(L("拷贝域名")) { copyText(entry.name) }
                            if entry.answers.count > 1 { Button(L("拷贝全部")) { copyText(entry.answers.joined(separator: "\n")) } }
                        }
                    }
                }

            }
            .formStyle(.cards)
            .id(entry.id)
        } else {
            PanelNothingSelected(title: "未选择记录", detail: "选择一行，查看域名的解析结果")
        }
    }
}

// MARK: 客户端

/// A source of connections: this Mac or a device on the network, and its apps.
struct ClientInspectorPane: View {
    let model: PanelSelection<String>
    @Environment(Core.self) private var core
    var body: some View {
        if let address = model.row {
            let mine = core.activeConnections.filter { DashboardRequest.clientAddress($0.src) == address }
            let up = mine.reduce(UInt64(0)) { ByteCount.adding($0, $1.up) }
            let down = mine.reduce(UInt64(0)) { ByteCount.adding($0, $1.down) }
            let apps = Dictionary(grouping: mine, by: { $0.process ?? "" }).map { ($0.key, $0.value.count) }.sorted { ($0.1, $1.0) > ($1.1, $0.0) }
            Form {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: ["127.0.0.1", "::1", "—"].contains(address) ? "laptopcomputer" : "desktopcomputer")
                            .font(DS.display).foregroundStyle(DS.ink2).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: address).font(DS.toolbarTitle).lineLimit(1).textSelection(.enabled)
                            Text(verbatim: Localization.count("%lld 个连接", mine.count)).font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section(L("流量")) {
                    LabeledContent(L("下载"), value: DisplayFormat.bytes(unsigned: down, precision: .detail)).monospacedDigit()
                    LabeledContent(L("上传"), value: DisplayFormat.bytes(unsigned: up, precision: .detail)).monospacedDigit()
                }
                if !apps.isEmpty {
                    Section(L("应用")) {
                        ForEach(apps.prefix(8), id: \.0) { app, count in
                            LabeledContent {
                                Text(verbatim: Localization.count("%lld 个连接", count)).monospacedDigit().foregroundStyle(DS.ink2)
                            } label: {
                                ClientCell(process: app.isEmpty ? nil : app)
                            }
                        }
                    }
                }
            }
            .formStyle(.cards)
            .id(address)
        } else {
            PanelNothingSelected(title: "未选择来源", detail: "选择一行，查看来源的连接与应用")
        }
    }
}


// MARK: 日志

/// What the log inspector says of one line besides its words: a routing line taken apart, how
/// often the same thing appears among the lines kept, and the lines around it. Worked out from the
/// lines as shown (masked as the table shows them), so it never reveals a hidden value.
struct LogLineFacts: Equatable {
    let routing: RoutingLog?
    /// How many kept lines name the same target (a routing line) or say the same words (any other).
    let occurrences: Int
    let firstTime: String?
    let lastTime: String?
    /// Up to `around` lines before and after it, in order, the line itself among them.
    let neighbours: [LogLine]

    static let around = 3

    init(_ line: LogLine, in lines: [LogLine]) {
        let routing = RoutingLog(line.message)
        self.routing = routing
        let same: [LogLine] = if let routing {
            lines.filter { RoutingLog($0.message)?.target == routing.target }
        } else {
            lines.filter { $0.message == line.message }
        }
        occurrences = max(1, same.count)
        firstTime = same.first?.time
        lastTime = same.last?.time
        if let index = lines.firstIndex(where: { $0.id == line.id }) {
            neighbours = Array(lines[max(0, index - Self.around)...min(lines.count - 1, index + Self.around)])
        } else {
            neighbours = [line]
        }
    }
}

/// A log line in full: when, how serious, what kind, a routing line's parts, how often it recurs,
/// the lines around it, and its whole message to read and copy (user 12-19: the level, the time
/// and the words alone left the inspector empty).
struct LogInspectorPane: View {
    let model: PanelSelection<LogLine>
    /// The lines as the table shows them, for the recurrence and the lines around the chosen one.
    var lines: [LogLine] = []
    var body: some View {
        if let line = model.row {
            let level = LogLevel(line.level)
            let facts = LogLineFacts(line, in: lines)
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: level.label).font(DS.toolbarTitle)
                            .foregroundStyle(level == .error ? Verdict.problem.color : level == .warning ? Verdict.attention.color : DS.ink)
                        Text(verbatim: readingLine([line.time, facts.routing != nil ? L("路由") : L("系统")]))
                            .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
                    }
                    .padding(.vertical, 4)
                }
                if let routing = facts.routing {
                    Section {
                        LabeledContent(L("目标")) { Text(verbatim: routing.target).font(DS.code).textSelection(.enabled).lineLimit(2).truncationMode(.middle) }
                        if let network = routing.network { LabeledContent(L("网络"), value: network) }
                        if let process = routing.process { LabeledContent(L("应用"), value: process) }
                        LabeledContent(L("规则")) {
                            Text(verbatim: routing.ruleValue.isEmpty ? routing.ruleType : routing.ruleType + " · " + routing.ruleValue)
                                .textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                        }
                        LabeledContent(L("策略"), value: subscriptionShortLabel(routing.policy))
                        LabeledContent(L("出站"), value: subscriptionNodeLabel(routing.outbound))
                    } header: {
                        InspectorSectionHeader(title: L("路由")) { Button(L("拷贝目标")) { copyText(routing.target) } }
                    }
                }
                Section(L("出现")) {
                    LabeledContent(facts.routing != nil ? L("同一目标") : L("相同内容"), value: Localization.count("%lld 条", facts.occurrences))
                    if facts.occurrences > 1, let first = facts.firstTime, let last = facts.lastTime {
                        LabeledContent(L("首次"), value: first).monospacedDigit()
                        LabeledContent(L("最近"), value: last).monospacedDigit()
                    }
                }
                Section {
                    Text(verbatim: line.message).font(DS.code).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    InspectorSectionHeader(title: L("内容")) { Button(L("拷贝")) { copyText(line.message) } }
                }
                if facts.neighbours.count > 1 {
                    Section(L("前后日志")) {
                        ForEach(facts.neighbours) { near in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: readingLine([near.time, LogLevel(near.level).label]))
                                    .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
                                Text(verbatim: near.message).font(DS.footnote)
                                    .foregroundStyle(near.id == line.id ? DS.ink : DS.ink2)
                                    .fontWeight(near.id == line.id ? .semibold : .regular)
                                    .lineLimit(2).truncationMode(.tail)
                            }
                        }
                    }
                }
            }
            .formStyle(.cards)
            .id(line.id)
        } else {
            PanelNothingSelected(title: "未选择日志", detail: "选择一行，查看日志的完整内容")
        }
    }
}
