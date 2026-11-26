import AppKit
import SwiftUI

struct LogsView: View {
    @EnvironmentObject var core: Core
    var compact = false
    @State private var filter = ""
    @State private var follow = true
    @State private var kind = Kind.all
    @AppStorage("logs.wrap") private var wrap = true

    /// Which lines to show: everything, one routing decision per connection, the core's
    /// other messages, or only warnings and errors.
    enum Kind: Hashable { case all, routing, system, problems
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
    @ViewBuilder private var liveBody: some View {
        let problems = core.logs.filter { LogSeverity(level: $0.level) != .normal }.count
        let lines = core.logs.filter {
            kind.admits($0)
                && (filter.isEmpty || $0.message.localizedCaseInsensitiveContains(filter) || $0.level.localizedCaseInsensitiveContains(filter)
                    || LogLevel($0.level).label.localizedCaseInsensitiveContains(filter))
        }
        VStack(spacing: 0) {
            PaneHeader(title: "日志", subtitle: problems == 0 ? "内核输出 · 没有警告" : "内核输出 · \(problems) 条警告或错误", compact: compact) {
                GlassSegmented(options: [(Kind.all, "全部", nil), (.routing, "路由", nil), (.system, "系统", nil),
                                         (.problems, "问题", nil)], selection: $kind)
                    .frame(width: 216)
                SearchField(prompt: "搜索日志", text: $filter, width: 170)
            } trailing: {
                Toggle(isOn: $follow) { Label("跟随最新", systemImage: "arrow.down.to.line") }.toggleStyle(.button)
                    .adaptiveAction("跟随最新", help: follow ? "正在跟随最新日志" : "自动滚动到最新日志")
                Button { exportLogs(lines) } label: { Label("导出", systemImage: "square.and.arrow.up") }
                    .adaptiveAction("导出", help: "导出当前筛选的日志").disabled(lines.isEmpty)
                // A view option and the destructive action, out of the way.
                Menu {
                    Toggle("自动换行", systemImage: "text.word.spacing", isOn: $wrap)
                    Divider()
                    Button("清除日志", systemImage: "trash", role: .destructive) { core.clearLogs() }
                } label: { Image(systemName: "ellipsis") }
                    .roundMenu()
                    .actionHelp("更多", detail: "自动换行与清除日志（不删除磁盘日志文件）")
            }
            NativeLogTable(lines: lines, follow: follow, wrap: wrap)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if lines.isEmpty {
                        EmptyState(icon: "doc.text.magnifyingglass", title: core.logs.isEmpty ? "还没有日志" : "没有匹配的日志",
                                   detail: core.logs.isEmpty ? "内核输出和应用操作会显示在这里" : "调整搜索或关闭问题筛选查看其他日志",
                                   action: core.logs.isEmpty ? nil : ("清除筛选", { filter = ""; kind = .all }))
                    }
                }
                .glassPanel()
            HStack {
                Text("显示 \(lines.count) / \(core.logs.count) 条 · 最多保留 2000 条")
                Spacer()
                Text(follow ? "跟随最新" : "自由浏览")
            }.font(DS.caption).monospacedDigit().foregroundStyle(DS.ink2).padding(.horizontal, DS.gutter).padding(.bottom, 12)
        }
    }

    private func exportLogs(_ lines: [LogLine]) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Sluice.log"
        panel.message = "导出当前显示的 \(lines.count) 条日志"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try lines.map { "[\($0.time)] \($0.level) \($0.message)" }.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch { core.lastActionError = "日志导出失败：\(error.localizedDescription)" }
    }


}

// MARK: profile
