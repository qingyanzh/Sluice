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
    @State private var search = ""
    /// The columns people chose from the header menu.
    @StoredData("panel.dns.columns") private var savedColumns
    @State private var entries: [DNSCacheEntry] = []
    @State private var loaded = false
    @State private var working = false
    @State private var loadError: String?
    @State private var feedback: String?
    @State private var flushFailed = false
    @State private var flushRequested = false
    @State private var requestID = UUID()
    @State private var selected: Set<DNSCacheEntry.ID> = []
    @State private var sortKey = "domain"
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

    init(preview: [DNSCacheEntry]? = nil) { self.preview = preview }
    /// Records to draw without a core (snapshots).
    private let preview: [DNSCacheEntry]?
    private var running: Bool { core.state == .running || preview != nil }

    /// The rows in the order of a column; names that tie keep the order of their names.
    nonisolated static func sorted(_ entries: [DNSCacheEntry], by key: String) -> [DNSCacheEntry] {
        let named = entries.sorted { ($0.name, $0.type) < ($1.name, $1.type) }
        switch key {
        case "domain-desc": return named.reversed()
        case "type": return named.sorted(using: KeyPathComparator(\.type))
        case "type-desc": return named.sorted(using: KeyPathComparator(\.type, order: .reverse))
        case "ttl": return named.sorted(using: KeyPathComparator(\.ttl))
        case "ttl-desc": return named.sorted(using: KeyPathComparator(\.ttl, order: .reverse))
        default: return named
        }
    }

    private static let columns: [CardColumn<DNSCacheEntry>] = [
        CardColumn("domain", "域名", width: 240, min: 140, fills: true, sorts: true) { entry in
            Text(verbatim: entry.name).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle).appHelp(entry.name)
        },
        CardColumn("type", "类型", width: 72, min: 56, max: 120, hide: 2, sorts: true) { entry in
            Text(verbatim: entry.type).foregroundStyle(DS.ink2).lineLimit(1)
        },
        CardColumn("answers", "解析结果", width: 220, min: 120, max: 600) { entry in
            let answers = entry.answers.joined(separator: ", ")
            Text(verbatim: answers).monospacedDigit().foregroundStyle(DS.ink).lineLimit(1).appHelp(answers)
        },
        CardColumn("ttl", "剩余 TTL", width: 92, min: 80, max: 140, trailing: true, hide: 1, sorts: true) { entry in
            Text("\(entry.ttl) 秒").monospacedDigit().foregroundStyle(DS.ink2).lineLimit(1)
        },
    ]
    /// The one record the inspector shows; none while several are selected.
    private var inspectedEntry: DNSCacheEntry? { selected.count == 1 ? entries.first { selected.contains($0.id) } : nil }
    /// 编辑 → 拷贝: a record a line, its answers after its name.
    private static func lines(_ rows: [DNSCacheEntry]) -> String { rows.map { ([$0.name, $0.type] + $0.answers).joined(separator: "\t") }.joined(separator: "\n") }
    private static let menu: [CommandEntry] = [.command(.copyDomain), .command(.copyAnswers)]
    private static func commands(_ rows: [DNSCacheEntry]) -> CommandSet {
        var set = CommandSet.one(.copyDomain) { copyText(rows.map(\.name).joined(separator: "\n")) }
        set.set(.copyAnswers) { copyText(rows.flatMap(\.answers).joined(separator: "\n")) }
        return set
    }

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
        let rows = Self.sorted(entries.filter { $0.matches(query) && (type == nil || $0.type == type) }, by: sortKey)
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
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
            CardTable(name: "dns", rows: rows, columns: Self.columns, selection: $selected, savedColumns: $savedColumns,
                      rowHeight: DS.panelRowHeight, sortKey: $sortKey,
                      typeSelect: \.name,
                      menu: { ids in ids.isEmpty ? nil : (Self.menu, Self.commands(rows.filter { ids.contains($0.id) })) },
                      copy: { Self.lines(rows.filter { selected.contains($0.id) }) })
            .overlay {
                if !running {
                    EmptyState.notRunning(core, detail: "Sluice 运行后可查看和清空 DNS 缓存")
                } else if !loaded && loadError == nil {
                    LoadingRows(label: "正在加载 DNS 缓存…", rowHeight: DS.panelRowHeight, columns: [0.45, 0.35, 0.20])
                        .frame(maxHeight: .infinity, alignment: .top).padding(.top, 32).transition(.opacity)
                } else if rows.isEmpty {
                    if let loadError {
                        EmptyState(icon: "exclamationmark.triangle", title: "无法读取 DNS 缓存",
                                   detail: NoticeCatalog.explain(loadError).reason ?? L("稍后重试"), action: ("重试", { requestID = UUID() }))
                    } else if !entries.isEmpty {
                        EmptyState(icon: "magnifyingglass", title: "无匹配的缓存",
                                   detail: "尝试其他域名、类型或解析结果", action: ("清除筛选", { search = ""; type = nil }))
                    } else {
                        EmptyState(icon: "network", title: "暂无 DNS 缓存",
                                   detail: "域名解析后，缓存记录将显示在此处",
                                   action: ("刷新", { requestID = UUID() }))
                    }
                }
            }
            PanelStatusLine {
                if let feedback {
                    Label(feedback, systemImage: flushFailed ? "exclamationmark.triangle" : "checkmark.circle")
                        .foregroundStyle((flushFailed ? Verdict.problem : .ok).color)
                } else {
                    Text(L(running ? "每秒自动刷新" : "Sluice 未运行，暂停刷新"))
                }
            } trailing: {
                // “显示 n / N” only while a search or a type leaves fewer.
                Text(rows.count == entries.count ? L("\(entries.count) 条缓存") : L("显示 \(rows.count) / \(entries.count) 条缓存"))
            }
        }
        .panelSources(.dns, model: typeList, state: Self.types(entries, selected: type)) { type = $0 }
        .panelInspector(.dns, help: "在右侧显示选中记录的解析结果", shownKey: "panel.dns.inspector") {
            DNSInspectorPane(model: inspected)
        }
        .onChange(of: inspectedEntry, initial: true) { _, entry in inspected.row = entry }
        // Read only while the view is shown: one cache, polled once a second.
        .task(id: RefreshContext(running: core.state == .running, active: pageActive, port: core.summary.apiPort, requestID: requestID)) {
            await poll()
        }
    }

    @MainActor
    private func poll() async {
        if let preview { entries = preview; loaded = true; return }
        working = false
        // Hidden behind another view: keep what was read, read again when shown.
        guard pageActive else { return }
        guard core.state == .running, let api = core.api else {
            entries = []
            loaded = false
            loadError = core.state == .running ? L("未配置控制 API") : nil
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
                feedback = L("已清空 \(result.flushed) 条缓存")
                flushFailed = false
            } catch {
                guard !Task.isCancelled else { return }
                feedback = L("清空缓存失败：\(error.localizedDescription)")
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
                loadError = L("读取 DNS 缓存失败：\(error.localizedDescription)")
            }
            working = false
            do { try await Task.sleep(for: .seconds(1)) }
            catch { return }
        }
    }
}
