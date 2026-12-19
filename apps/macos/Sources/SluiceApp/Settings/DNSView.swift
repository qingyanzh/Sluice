import SwiftUI

/// The DNS page holds the profile's DNS settings (configuration); the resolver's cache is
/// something to watch, so it is the panel's DNS view (`DNSCacheView`), one job per surface.
struct DNSView: View {
    var body: some View { DNSSettingsView() }
}

/// The resolver's cache: the panel's DNS view.
struct DNSCacheView: View {
    @Environment(Core.self) private var core
    @Environment(\.pageActive) private var pageActive
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    /// The panel's view switch, at the left of this view's toolbar.
    let view: Binding<RequestsViewKind>
    @State private var search = ""
    /// The columns people chose from the header menu (7.2 第 2 条).
    @AppStorage("panel.dns.columns") private var savedColumns = Data()
    @State private var entries: [DNSCacheEntry] = []
    @State private var loaded = false
    @State private var working = false
    @State private var loadError: String?
    @State private var feedback: String?
    @State private var flushFailed = false
    @State private var flushRequested = false
    @State private var requestID = UUID()
    @State private var batch = TableBatch()
    @State private var selected: DNSCacheEntry.ID?
    /// The record type chosen in the panel's sidebar; nil lists every type.
    @State private var type: String?
    @State private var typeList = RequestSources()
    @State private var inspected = PanelSelection<DNSCacheEntry>()

    /// Changing the pane's API, running state, or action cancels the previous request loop.
    private struct RefreshContext: Equatable {
        let running: Bool
        let active: Bool
        let port: Int?
        let requestID: UUID
    }

    private var flat: Bool {
        return true
    }

    /// The search field shortens first, then the five views fold into a menu (measured in the
    /// running window, macOS 27).
    static let searchFits = ToolbarFit(iconsOnly: 660, withText: 760)
    static let viewFits = ToolbarFit(iconsOnly: 780, withText: 780)

    /// The sidebar's list: each record type with how many names it holds.
    static func types(_ entries: [DNSCacheEntry], selected: String?) -> RequestSources.State {
        let counts = Dictionary(grouping: entries, by: \.type).mapValues(\.count)
        let entries = counts.keys.sorted().map { type in
            RequestSources.Entry(id: type, title: type, process: nil, count: counts[type] ?? 0, failing: false, symbol: "tag")
        }
        return RequestSources.State(entries: entries, total: counts.values.reduce(0, +), selected: selected,
                                    allTitle: L("全部记录"), groups: false)
    }

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = entries.filter { $0.matches(query) && (type == nil || $0.type == type) }.sorted {
            ($0.name, $0.type) < ($1.name, $1.type)
        }
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
                .modifier(PanelToolbar(owner: .dns, selection: view,
                                       expanded: Self.viewFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText),
                                       items: toolbarItems))
                // The page's search, in the field at the top of the sidebar.
                .background(PageSearch(id: "panel.dns", prompt: "域名、类型或解析结果", text: $search))
                // Its part of the panel's fixed toolbar: clearing the cache, in more.
                .panelCommands(.dns, signature: AnyHashable([core.state == .running && !working && !entries.isEmpty ? 1 : 0]),
                               more: [.init(title: "清空缓存", symbol: "trash", enabled: core.state == .running && !working && !entries.isEmpty, destructive: true) {
                                   flushRequested = true
                                   requestID = UUID()
                               }])
            if let loadError, !entries.isEmpty {
                ErrorText(raw: loadError)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, DS.gutter).padding(.bottom, 12)
            }
            Table(rows, selection: $selected, columnCustomization: StoredColumns.binding($savedColumns)) {
                TableColumn("域名") { entry in
                    Text(entry.name).font(DS.body).textSelection(.enabled).appHelp(entry.name)
                        .contextMenu { ContextCommands([.command(.copyDomain)], CommandSet.one(.copyDomain) { copyText(entry.name) }) }
                }
                .width(min: 160, ideal: 240).customizationID("domain").disabledCustomizationBehavior(.visibility)
                TableColumn("类型") { entry in
                    Text(entry.type).font(DS.footnote.monospaced()).foregroundStyle(DS.ink2)
                }
                .width(min: 54, ideal: 70, max: 240).customizationID("type")
                TableColumn("解析结果") { entry in
                    let answers = entry.answers.joined(separator: ", ")
                    Text(answers).font(DS.body).textSelection(.enabled).appHelp(answers)
                        .contextMenu { ContextCommands([.command(.copyAnswers)], CommandSet.one(.copyAnswers) { copyText(answers) }) }
                }
                .width(min: 160, ideal: 300).customizationID("answers").disabledCustomizationBehavior(.visibility)
                TableColumn("剩余 TTL") { entry in
                    Text("\(entry.ttl) 秒").font(DS.body.monospacedDigit()).foregroundStyle(DS.ink2)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 85, ideal: 100).customizationID("ttl")
            }
            .frame(maxHeight: .infinity)
            .alternatingRowBackgrounds(TableStripes.shown(rows.count))
            .id(batch.number(for: rows.map(\.id)))
            .opacity(rows.isEmpty ? 0 : 1)
            .animation(DS.highlight, value: rows.isEmpty)
            .overlay {
                if core.state != .running {
                    if core.state == .starting {
                        EmptyState(icon: "network", title: "Sluice 正在启动", detail: "Sluice 运行后自动加载 DNS 缓存")
                    } else {
                        EmptyState(icon: "network", title: "Sluice 未运行",
                                   detail: "Sluice 运行后可查看和清空 DNS 缓存",
                                   action: ("开启系统代理", { core.setSystemProxy(true) }))
                    }
                } else if !loaded && loadError == nil {
                    LoadingRows(label: "正在加载 DNS 缓存…", columns: [0.45, 0.35, 0.20])
                        .frame(maxHeight: .infinity, alignment: .top).padding(.top, 32).transition(.opacity)
                } else if rows.isEmpty {
                    if let loadError {
                        EmptyState(icon: "exclamationmark.triangle", title: "无法读取 DNS 缓存",
                                   detail: NoticeCatalog.explain(loadError).reason ?? L("稍后重试"), action: ("重试", { requestID = UUID() }))
                    } else if !query.isEmpty {
                        EmptyState(icon: "magnifyingglass", title: "无匹配的缓存",
                                   detail: "尝试其他域名、类型或解析结果", action: ("清除筛选", { search = "" }))
                    } else {
                        EmptyState(icon: "network", title: "暂无 DNS 缓存",
                                   detail: "域名解析后，缓存记录将显示在此处",
                                   action: ("刷新", { requestID = UUID() }))
                    }
                }
            }
            .modifier(DNSCacheSurface(card: !flat))
            .padding(.horizontal, flat ? 0 : DS.gutter)
            if flat { Divider() }
            HStack(spacing: 8) {
                if let feedback {
                    Label(feedback, systemImage: flushFailed ? "exclamationmark.triangle" : "checkmark.circle")
                        .foregroundStyle((flushFailed ? Verdict.problem : .ok).color)
                } else {
                    // “显示 n / N” only while a search leaves fewer (7.2 第 5 条).
                    if rows.count == entries.count { Text("\(entries.count) 条缓存") }
                    else { Text("显示 \(rows.count) / \(entries.count) 条缓存") }
                }
                Spacer(minLength: 12)
                Text(core.state == .running ? "每秒自动刷新" : "Sluice 未运行，暂停刷新")
            }
            .font(flat ? DS.footnote : DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
            .padding(.horizontal, DS.gutter).padding(.vertical, flat ? 8 : 12)
        }
        .panelSources(.dns, model: typeList, state: Self.types(entries, selected: type)) { type = $0 }
        .panelInspector(.dns, help: "在右侧显示选中记录的解析结果", shownKey: "panel.dns.inspector") {
            DNSInspectorPane(model: inspected)
        }
        .onChange(of: entries.first { $0.id == selected }?.answers, initial: true) {
            inspected.row = entries.first { $0.id == selected }
        }
        .onChange(of: selected) { inspected.row = entries.first { $0.id == selected } }
        // Read only while the view is shown: one cache, polled once a second.
        .task(id: RefreshContext(running: core.state == .running, active: pageActive, port: core.summary.apiPort, requestID: requestID)) {
            await poll()
        }

    }

    @ViewBuilder private var toolbarItems: some View {
        // The cache refreshes itself every second, so no refresh item.
        PageItem("panel.dns.flush") {
            Button {
                flushRequested = true
                requestID = UUID()
            } label: { Label("清空缓存", systemImage: "trash") }
                .actionHelp("清空缓存", detail: "清空内核 DNS 缓存，下次访问时重新解析")
                .disabled(core.state != .running || working || entries.isEmpty)
        }
    }

    @MainActor
    private func poll() async {
        working = false
        // Hidden behind another view: keep what was read, read again when shown.
        guard pageActive else { return }
        guard core.state == .running, let api = core.api else {
            entries = []
            loaded = false
            loadError = core.state == .running ? "未配置控制 API" : nil
            feedback = nil
            flushRequested = false
            return
        }
        working = true
        if flushRequested {
            flushRequested = false
            feedback = nil
            do {
                let result = try await api.flushDNS()
                guard !Task.isCancelled else { return }
                // Keep the visible snapshot until the next successful read.
                feedback = "已清空 \(result.flushed) 条缓存"
                flushFailed = false
            } catch {
                guard !Task.isCancelled else { return }
                feedback = "清空缓存失败：\(error.localizedDescription)"
                flushFailed = true
            }
        }
        while !Task.isCancelled {
            do {
                let cache = try await api.dns()
                guard !Task.isCancelled else { return }
                entries = cache.entries
                loaded = true
                loadError = nil
            } catch {
                guard !Task.isCancelled else { return }
                loadError = "读取 DNS 缓存失败：\(error.localizedDescription)"
            }
            working = false
            do { try await Task.sleep(for: .seconds(1)) }
            catch { return }
        }
    }
}

private struct DNSCacheSurface: ViewModifier {
    let card: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if card { content.glass() } else { content }
    }
}
