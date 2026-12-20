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

/// A log line in full: when, how serious, what kind, and its whole message to read and copy.
struct LogInspectorPane: View {
    let model: PanelSelection<LogLine>
    var body: some View {
        if let line = model.row {
            let level = LogLevel(line.level)
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: level.label).font(DS.toolbarTitle)
                            .foregroundStyle(level == .error ? Verdict.problem.color : level == .warning ? Verdict.attention.color : DS.ink)
                        Text(verbatim: readingLine([line.time, RoutingLog(line.message) != nil ? L("路由") : L("系统")]))
                            .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
                    }
                    .padding(.vertical, 4)
                }
                Section {
                    Text(verbatim: line.message).font(DS.code).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    InspectorSectionHeader(title: L("内容")) { Button(L("拷贝")) { copyText(line.message) } }
                }
            }
            .formStyle(.cards)
            .id(line.id)
        } else {
            PanelNothingSelected(title: "未选择日志", detail: "选择一行，查看日志的完整内容")
        }
    }
}
