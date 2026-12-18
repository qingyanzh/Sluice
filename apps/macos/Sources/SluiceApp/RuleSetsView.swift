import AppKit
import SluiceMenuKit
import SwiftUI

/// A rule set the running core uses (`GET /v1/rulesets`).
struct RuleSetStatus: Decodable, Identifiable {
    struct Use: Decodable, Hashable {
        let index: Int
        let rule: String
        let policy: String
    }
    let source: String
    let kind: String
    var geosite: String?
    var remote: Bool { remoteFlag ?? false }
    var entries: Int { entryCount ?? 0 }
    var updated_at: Int?
    var from: String?
    var error: String?
    var hits: Int { hitCount ?? 0 }
    var rules: [Use] { uses ?? [] }
    private var remoteFlag: Bool?
    private var entryCount: Int?
    private var hitCount: Int?
    private var uses: [Use]?

    enum CodingKeys: String, CodingKey {
        case source, kind, geosite, updated_at, from, error
        case remoteFlag = "remote", entryCount = "entries", hitCount = "hits", uses = "rules"
    }
    var id: String { "\(kind)|\(geosite ?? "")|\(source)" }
    /// What the rule writes: `GEOSITE,cn` reads one category of the database.
    var label: String { geosite.map { "GEOSITE \($0)" } ?? kind }
}

/// Rule sets a profile names, read from its text (for profiles that are not running).
enum RuleSetSources {
    static let kinds = ["RULE-SET", "DOMAIN-SET", "CIDR-SET", "SRS-SET", "MRS-SET", "GEOIP-DAT"]

    /// `(kind, source)` of each rule set in `[Rule]`, nested ones included, once each.
    static func sources(in text: String) -> [(kind: String, source: String)] {
        var out: [(String, String)] = []
        for line in ConfigText.lines(of: "Rule", in: text) {
            for kind in kinds {
                var rest = Substring(line)
                while let range = rest.range(of: "\(kind),", options: .caseInsensitive) {
                    let after = rest[range.upperBound...]
                    let end = after.firstIndex(where: { $0 == "," || $0 == ")" }) ?? after.endIndex
                    let source = String(after[..<end]).trimmingCharacters(in: .whitespaces)
                    // `MRS-SET,<url>|<policy>`: the part after | is where it downloads through.
                    let plain = source.split(separator: "|").first.map(String.init) ?? source
                    if !plain.isEmpty, !out.contains(where: { $0.0 == kind && $0.1 == plain }) { out.append((kind, plain)) }
                    rest = after[end...]
                }
            }
        }
        return out.map { (kind: $0.0, source: $0.1) }
    }
}

extension Core {
    func ruleSetStatus() async throws -> [RuleSetStatus] {
        guard state == .running, let api else { return [] }
        return try await api.ruleSets()
    }

    func updateRuleSets(source: String? = nil) async -> String? {
        guard state == .running, let api else { return L("规则集在内核运行时更新") }
        do {
            let result = try await api.updateRuleSets(source: source)
            return result.failed.isEmpty ? nil : result.failed.joined(separator: "\n")
        } catch { return error.localizedDescription }
    }
}

/// A rule set another profile names, and the profiles that name it.
struct RuleSetElsewhere: Sendable {
    let kind: String
    let source: String
    var profiles: [String]
}

struct RuleSetsView: View {
    @Environment(Core.self) var core
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    @State private var sets: [RuleSetStatus] = []
    @State private var error: String?
    @State private var updating = false
    @State private var filter = ""

    /// Rule sets other profiles name, with the profiles that name them.
    /// Read off the main thread when the page opens and when the profiles change (`loadElsewhere`):
    /// read in the body, every profile file was opened and parsed on each render, twice per page
    /// switch (test VM 12-17).
    @State private var elsewhere: [RuleSetElsewhere] = []
    @State private var stoppedSources: [(kind: String, source: String)] = []

    /// Rule sets the other profiles name, with the profiles that name them; the active profile's
    /// own, for when the core is not running.
    private func loadElsewhere() async {
        let files = ((try? core.profiles().profileFiles()) ?? [])
        let active = core.activeProfileName
        let configPath = core.configPath
        let (others, own) = await Task.detached(priority: .userInitiated) { () -> ([RuleSetElsewhere], [(kind: String, source: String)]) in
            var out: [RuleSetElsewhere] = []
            var seen = Set<String>()
            for file in files {
                let profile = file.deletingPathExtension().lastPathComponent
                guard profile != active, seen.insert(profile).inserted,
                      let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                for item in RuleSetSources.sources(in: text) {
                    if let i = out.firstIndex(where: { $0.kind == item.kind && $0.source == item.source }) { out[i].profiles.append(profile) }
                    else { out.append(RuleSetElsewhere(kind: item.kind, source: item.source, profiles: [profile])) }
                }
            }
            let own = RuleSetSources.sources(in: (try? String(contentsOfFile: configPath, encoding: .utf8)) ?? "")
            return (out, own)
        }.value
        elsewhere = others
        stoppedSources = own
    }

    private func matches(_ text: String) -> Bool { filter.isEmpty || text.localizedCaseInsensitiveContains(filter) }

    @State private var selection: Set<RuleSetRowModel.ID> = []
    /// The selected sets in the window's inspector (`RuleSetsInspectorPane`).
    @State private var inspection = RuleSetsInspection()
    /// A set another page asked to show, until the page has read it.
    @State private var pendingReveal: String?
    @AppStorage("ruleSets.inspector") private var showInspector = true
    @Environment(\.windowInspector) private var windowInspector
    @Environment(\.pageActive) private var pageActive
    /// The columns people chose from the header menu, their order and widths (7.2 table pages).
    @AppStorage("ruleSets.columns") private var savedColumns = Data()
    @AppStorage("ruleSets.columns.width") private var savedColumnsWidth = 0.0
    /// The columns the window is too narrow for (`TableColumnFit`).
    @State private var fitted: Set<String> = []
    @State private var tableWidth: CGFloat = 0
    /// While the table is rebuilt for a new set of columns (see `DashboardRequestsView`).
    @State private var settling = false
    /// Bumped to build the table again from the ideal widths (`dropStaleWidths`).
    @State private var tableGeneration = 0

    /// One flat table (docs/design-system.md 7.3, the table page): the running profile's sets
    /// with their numbers, the stopped profile's by name, then those only other profiles name.
    private var rows: [RuleSetRowModel] { allRows.filter(\.shown) }

    /// Every row, each marked whether the search leaves it (the status line counts both).
    private var allRows: [RuleSetRowModel] {
        var out: [RuleSetRowModel] = []
        let current = L("当前配置")
        if core.state == .running {
            for set in sets {
                let uses = set.rules.first.map { first in
                    String(format: L("第 %lld 条 → %@"), first.index, subscriptionShortLabel(first.policy)) + (set.rules.count > 1 ? String(format: L(" 等 %lld 条"), set.rules.count) : "")
                } ?? L("仅用于 DNS 规则")
                out.append(RuleSetRowModel(id: "c|" + set.id, kind: set.label, source: set.source, origin: RuleSetLabel.origin(set.source, from: set.from),
                                           entries: set.entries, hits: set.hits,
                                           updated: set.updated_at.map { SubscriptionFormat.relative(Date(timeIntervalSince1970: TimeInterval($0))) } ?? L("未载入"),
                                           failure: set.error, uses: uses, profiles: current,
                                           shown: matches(set.source) || matches(set.label) || set.rules.contains(where: { matches($0.policy) }),
                                           hasContent: set.updated_at != nil))
            }
        } else {
            for item in stoppedSources {
                out.append(RuleSetRowModel(id: "s|\(item.kind)|\(item.source)", kind: item.kind, source: item.source,
                                           origin: RuleSetLabel.origin(item.source, from: nil), profiles: current, shown: matches(item.source)))
            }
        }
        for item in elsewhere {
            // A set this profile also uses is one row whose 配置 names every profile: a second row
            // for it read as a duplicate once the 配置 column gave way (VM 12-12).
            if let i = out.firstIndex(where: { $0.source == item.source && !$0.id.hasPrefix("o|") }) {
                out[i].profiles += L("、") + item.profiles.joined(separator: L("、"))
                continue
            }
            out.append(RuleSetRowModel(id: "o|\(item.kind)|\(item.source)", kind: item.kind, source: item.source,
                                       origin: RuleSetLabel.origin(item.source, from: nil), profiles: item.profiles.joined(separator: L("、")),
                                       shown: matches(item.source)))
        }
        return out
    }

    var body: some View {
        let all = allRows
        let rows = all.filter(\.shown)
        VStack(spacing: 0) {
            if let error { ErrorText(raw: error).padding(.horizontal, DS.gutter).padding(.vertical, 8) }
            // Built once its width is known, with only the columns that fit (7.2 table pages).
            Group {
                if tableWidth > 0 { table(rows) } else { Color.clear }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onTableWidthChange { width in tableWidth = width; refit() }
            // Once the width has settled: widths the table recorded at another width are rebuilt.
            .task(id: tableWidth) { try? await Task.sleep(for: .milliseconds(400)); if !Task.isCancelled { dropStaleWidths() } }
            .onChange(of: savedColumns) { refit() }
            Divider()
            HStack {
                if updating {
                    ProgressView().controlSize(.mini)
                    Text(L("正在更新规则集"))
                }
                Spacer()
                Text(verbatim: Self.statusLine(shown: rows.count, all: all, searching: !filter.isEmpty)).monospacedDigit()
            }
            .font(DS.footnote).foregroundStyle(DS.ink2)
            .padding(.horizontal, DS.gutter).frame(height: DashboardRequestsView.edgeHeight)
        }
        .paneHeader {
            PaneHeader(title: Pane.ruleSets.title, inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems))
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)") { await load() }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.profileNames)") { await loadElsewhere() }
        // A rule's 在规则集页查看: that set selected and in view, the search cleared.
        // Taken as pending, then answered once the core's sets have loaded with that row: the
        // request comes before the page has read them (VM 12-12: nothing was selected).
        .onChange(of: core.requestedRuleSet, initial: true) { _, id in
            guard let id else { return }
            filter = ""
            pendingReveal = "c|" + id
            core.requestedRuleSet = nil
            revealPending(all)
        }
        .onChange(of: all.map(\.id)) { revealPending(all) }
        // The selected sets in the window's inspector: one view while the page shows.
        .onChange(of: RuleSetsInspectorKey(active: pageActive, selection: selection, rows: all, running: core.state == .running,
                                           updating: updating), initial: true) { _, key in
            guard let inspector = windowInspector else { return }
            guard key.active else { inspector.detach("ruleSets"); return }
            if inspector.owner != "ruleSets" {
                inspector.attach("ruleSets", shown: showInspector, help: "在右侧显示选中规则集的内容、来源与引用") { showInspector = $0 }
                inspector.show("ruleSets", RuleSetsInspectorPane(model: inspection))
            }
            if !selection.isSubset(of: Set(key.rows.map(\.id))) { selection = selection.intersection(key.rows.map(\.id)) }
            inspection.rows = key.rows.filter { selection.contains($0.id) }
            inspection.hasRows = !key.rows.isEmpty
            inspection.statuses = Dictionary(sets.map { ("c|" + $0.id, $0) }, uniquingKeysWith: { a, _ in a })
            inspection.updating = updating
            inspection.update = updateAll
            inspection.commands = { commands($0) }
        }
        .onDisappear { windowInspector?.detach("ruleSets") }
        .escapeClearsSelection(!selection.isEmpty) { selection = [] }
    }

    private func revealPending(_ rows: [RuleSetRowModel]) {
        guard let id = pendingReveal, rows.contains(where: { $0.id == id }) else { return }
        selection = [id]
        pendingReveal = nil
    }

    /// “12 个规则集 · 1 个更新未完成”; while searching “显示 3 / 12 个规则集”.
    /// The current profile's sets are the count; those only other profiles name are counted apart
    /// (VM round 13: “4 个规则集” for a profile with one).
    static func statusLine(shown: Int, all: [RuleSetRowModel], searching: Bool) -> String {
        let mine = all.filter { !$0.otherProfiles }
        let others = all.count - mine.count
        var line = searching && shown != all.count
            ? String(format: L("显示 %@ / %@ 个规则集"), DisplayFormat.count(shown), DisplayFormat.count(all.count))
            : Localization.count("%lld 个规则集", mine.count)
        if !searching, mine.isEmpty, others > 0 {
            // All of them are other profiles' (“0 个规则集 · 其他配置 4 个” read as a contradiction).
            line = String(format: L("%@ 个规则集，均来自其他配置"), DisplayFormat.count(others))
        } else if !searching || shown == all.count, others > 0 {
            line += " · " + String(format: L("其他配置 %@ 个"), DisplayFormat.count(others))
        }
        // Counted by the rows' own words (`FetchHealth`): a set never downloaded is not “更新未完成”.
        if let failed = FetchHealth.counts(all.map(\.health)) { line += " · " + failed }
        return line
    }

    private func updateAll() {
        guard !updating, core.state == .running else { return }
        updating = true
        Task {
            error = await core.updateRuleSets()
            await load()
            updating = false
        }
    }

    /// The columns and the order they give way (design-system.md 7.2): the profiles first, then the
    /// origin, the rules that use the set and the entry count; the set, its hits and its update
    /// (where a failure shows) never hide. The four that stay fit the narrowest window (about
    /// 680 pt of table); the set's name takes what a wider window adds.
    static let columns = TableColumnFit(columns: [
        .init(id: "name", ideal: 280),
        .init(id: "origin", ideal: 140, hide: 2),
        .init(id: "entries", ideal: 76, hide: 4),
        .init(id: "hits", ideal: 64),
        .init(id: "updated", ideal: 112),
        .init(id: "uses", ideal: 160, hide: 3),
        // Profile names whole (cut at 1792 beside a wide column of “—”, VM 12-15).
        .init(id: "profiles", ideal: 180, hide: 1),
    ])
    private static func ideal(_ id: String) -> CGFloat { columns.columns.first { $0.id == id }?.ideal ?? 60 }

    private var fittedColumns: FittedColumns<RuleSetRowModel> {
        FittedColumns(stored: FittedColumns.decode(savedColumns), fitted: fitted)
    }
    /// The table's customization: people's, with what does not fit hidden.
    private var columnCustomization: Binding<TableColumnCustomization<RuleSetRowModel>> {
        Binding(get: { fittedColumns.shown },
                set: { if !settling { savedColumns = FittedColumns.encode(fittedColumns.receiving($0)); savedColumnsWidth = tableWidth } })
    }
    /// Widths recorded at another table width no longer fill it (`FittedColumns.isStale`).
    private func dropStaleWidths() {
        guard tableWidth > 0, FittedColumns<RuleSetRowModel>.isStale(recordedAt: savedColumnsWidth, width: tableWidth) else { return }
        settling = true
        savedColumns = FittedColumns.encode(FittedColumns.visibilityOnly(FittedColumns<RuleSetRowModel>.decode(savedColumns), ids: Self.columns.columns.map(\.id)))
        savedColumnsWidth = tableWidth
        tableGeneration += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settling = false }
    }
    private func refit() {
        guard tableWidth > 0 else { return }
        let stored = FittedColumns<RuleSetRowModel>.decode(savedColumns)
        let next = Self.columns.hidden(width: tableWidth) { stored[visibility: $0] }
        guard next != fitted else { return }
        settling = true
        savedColumns = FittedColumns.encode(FittedColumns.visibilityOnly(stored, ids: Self.columns.columns.map(\.id)))
        fitted = next
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settling = false }
    }

    private func nameMinimum(_ rows: [RuleSetRowModel]) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let widest = rows.map { row in
            (RuleSetLabel.file(row.source) as NSString).size(withAttributes: [.font: font]).width + (row.otherProfiles ? 150 : 90)
        }.max() ?? 180
        let room = tableWidth - Self.columns.columns.filter { $0.id != "name" && !fitted.contains($0.id) }.reduce(0) { $0 + $1.ideal } - 60
        return max(180, min(widest.rounded(.up), room))
    }

    private func table(_ rows: [RuleSetRowModel]) -> some View {
        Table(rows, selection: $selection, columnCustomization: columnCustomization) {
            TableColumn("规则集") { row in
                HStack(spacing: 8) {
                    RuleTypeTag(type: row.kind)
                    Text(RuleSetLabel.file(row.source)).cellForeground(row.otherProfiles ? DS.ink2 : DS.ink).lineLimit(1).truncationMode(.middle)
                    // A set only other profiles use says whose it is in the column that never
                    // hides (VM round 13: it read “—” with no label once 配置 gave way).
                    // Words, not a rule type: the small grey label without the code face and capitals
                    // (“OTHER PROFILES” in English, VM 12-15).
                    if row.otherProfiles {
                        Text(L("其他配置")).font(DS.footnote).cellForeground(DS.ink2, soft: true).lineLimit(1).fixedSize()
                    }
                }
                .appHelp(row.otherProfiles ? [row.source, String(format: L("用于配置：%@"), row.profiles)].joined(separator: "\n") : row.source)
            }
            // Its minimum follows the longest name (with its tags) while the other columns keep
            // theirs: a table reads the ideal width only when built, and kept long names cut at
            // full width (VM 12-15).
            .width(min: nameMinimum(rows), ideal: fittedColumns.filling("name", in: Self.columns, width: tableWidth))
            .customizationID("name").disabledCustomizationBehavior(.visibility)
            TableColumn("来源") { row in
                Text(row.origin).cellForeground(DS.ink2, soft: true).lineLimit(1).truncationMode(.middle)
            }
            .width(min: 80, ideal: Self.ideal("origin"), max: 240).customizationID("origin")
            TableColumn("条目") { row in
                Text(row.entries.map { DisplayFormat.count($0) } ?? DisplayFormat.none).monospacedDigit()
                    .cellForeground(row.entries == nil ? DS.inkFaint : DS.ink2)
            }
            .width(min: 56, ideal: Self.ideal("entries"), max: 110).alignment(.trailing).customizationID("entries")
            TableColumn("命中") { row in
                Text(row.hits.map { DisplayFormat.count($0) } ?? DisplayFormat.none).monospacedDigit()
                    .cellForeground(row.hits == nil ? DS.inkFaint : (row.hits ?? 0) > 0 ? DS.ink : DS.ink2, soft: true)
            }
            .width(min: 48, ideal: Self.ideal("hits"), max: 100).alignment(.trailing).customizationID("hits")
            TableColumn("更新") { row in
                if let word = row.health.word {
                    // The old content still in use is attention; none at all is a problem (6.4).
                    HStack(spacing: 4) {
                        Circle().fill(row.health.verdict.color).frame(width: 7, height: 7)
                        Text(word).cellForeground(DS.ink).lineLimit(1)
                    }
                    .padding(.leading, 12)
                    .appHelp(row.health.reason ?? "")
                } else {
                    Text(row.updated ?? DisplayFormat.none).cellForeground(row.updated == nil ? DS.inkFaint : DS.ink2, soft: true).lineLimit(1).padding(.leading, 12)
                }
            }
            // A gap after the right-aligned 命中 figures (they touched the update word, VM 12-15).
            .width(min: 108, ideal: Self.ideal("updated") + 12, max: 172).customizationID("updated")
            TableColumn("规则与策略") { row in
                Text(row.uses ?? DisplayFormat.none).cellForeground(row.uses == nil ? DS.inkFaint : DS.ink).lineLimit(1).truncationMode(.tail)
            }
            .width(min: 120, ideal: Self.ideal("uses"), max: 360).customizationID("uses")
            TableColumn("配置") { row in
                Text(row.profiles).cellForeground(DS.ink2, soft: true).lineLimit(1)
            }
            .width(min: 72, ideal: Self.ideal("profiles"), max: 320).customizationID("profiles")
        }
        .contextMenu(forSelectionType: RuleSetRowModel.ID.self) { ids in
            if !ids.isEmpty {
                ContextCommands(Self.rowMenu, commands(rows.filter { ids.contains($0.id) }))
            }
        }
        .font(DS.body)
        .environment(\.defaultMinListRowHeight, DS.tableRowHeight)
        .alternatingRowBackgrounds(TableStripes.shown(rows.count))
        .overlay {
            if rows.isEmpty {
                if filter.isEmpty {
                    ContentUnavailableView {
                        Label(L("暂无规则集"), systemImage: "list.bullet.rectangle")
                    } description: {
                        Text(L("规则中的 RULE-SET、DOMAIN-SET、GEOSITE 等将列于此处"))
                    }
                } else {
                    ContentUnavailableView {
                        Label(L("暂无匹配的规则集"), systemImage: "magnifyingglass")
                    } description: {
                        Text(L("尝试其他关键词，或清除搜索"))
                    } actions: {
                        Button(L("清除搜索")) { filter = "" }
                    }
                }
            }
        }
        // A new set of fitted columns builds a new table (see `DashboardRequestsView.table`).
        .id(TableIdentity(fitted: fitted, generation: tableGeneration))
    }

    @ToolbarContentBuilder private var toolbarItems: some CustomizableToolbarContent {
        PageItem("ruleSets.update") {
            Button(action: updateAll) { Label("全部更新", systemImage: "arrow.triangle.2.circlepath") }
                .actionHelp("全部更新", detail: updating ? "正在更新…" : core.state != .running ? "内核运行时才能更新规则集"
                            : "立即下载当前配置的全部远程规则集，失败时保留原有内容")
                .disabled(updating || core.state != .running)
        }
        PageSearch(id: "ruleSets", prompt: "搜索规则集", text: $filter,
                   full: ToolbarFit(iconsOnly: 760, withText: 860).fits(pageWidth: pageWidth, showsText: toolbarShowsText))
    }

    /// A rule set's menu: its address, and the rule that reads it on the rules page.
    static let rowMenu: [CommandEntry] = [.command(.updateNow), .separator, .command(.copyRuleSetAddress), .command(.showRule)]

    /// What a set's menu and the inspector can do with `chosen` (the system gives a row's menu
    /// the selection when the row is in it, else the row alone).
    private func commands(_ chosen: [RuleSetRowModel]) -> CommandSet {
        var set = CommandSet()
        let sources = chosen.map(\.source)
        // The remote ones the running core uses, each on its own (a failed one keeps its copy).
        let remote = chosen.filter { !$0.otherProfiles && ($0.source.hasPrefix("http://") || $0.source.hasPrefix("https://")) }.map(\.source)
        set.set(.updateNow, enabled: core.state == .running && !updating && !remote.isEmpty && remote.count == chosen.count,
                title: chosen.count > 1 ? String(format: L("立即更新 %lld 个规则集"), chosen.count)
                    : remote.isEmpty ? L("立即更新（本地文件每次重载时读取）") : nil) {
            updating = true
            Task {
                var failures: [String] = []
                for source in remote { if let failure = await core.updateRuleSets(source: source) { failures.append(failure) } }
                error = failures.isEmpty ? nil : failures.joined(separator: "\n")
                updating = false
                await load()
            }
        }
        set.set(.copyRuleSetAddress, title: chosen.count > 1 ? String(format: L("拷贝 %lld 个规则集地址"), chosen.count) : nil) {
            copyText(sources.joined(separator: "\n"))
        }
        let firstUse = chosen.count == 1 ? sets.first(where: { "c|" + $0.id == chosen[0].id })?.rules.first : nil
        set.set(.showRule, enabled: firstUse != nil, title: firstUse == nil ? L("在规则页查看（只在运行中的当前配置里可查）") : nil) {
            if let rule = firstUse?.rule { core.focusedRule = rule; core.requestedPane = .rule }
        }
        return set
    }

    private func load() async {
        let path = core.configPath, generation = core.controlGeneration
        do {
            let fresh = try await core.ruleSetStatus()
            guard !Task.isCancelled, core.configPath == path, core.controlGeneration == generation else { return }
            sets = fresh
            if core.state == .running { error = nil }
        } catch {
            guard !Task.isCancelled, core.configPath == path, core.controlGeneration == generation else { return }
            self.error = error.localizedDescription
        }
    }
}

/// One row of the rule set table.
struct RuleSetRowModel: Identifiable, Hashable {
    let id: String
    let kind: String
    let source: String
    let origin: String
    var entries: Int?
    var hits: Int?
    var updated: String?
    var failure: String?
    var uses: String?
    var profiles: String
    /// Whether the search leaves it.
    var shown = true
    /// Only other profiles name it: it is not in effect here (no numbers), and the page says so.
    var otherProfiles: Bool { id.hasPrefix("o|") }
    /// A copy was loaded once, so a failed update still leaves content in use.
    var hasContent = true
    /// The last update as every page words it (`FetchHealth`).
    var health: FetchHealth { FetchHealth(failure: failure, hasContent: hasContent) }
}

enum RuleSetLabel {
    /// The file a rule set reads: the last part of its address or path.
    static func file(_ source: String) -> String {
        if let url = URL(string: source), url.host != nil {
            let file = url.lastPathComponent
            return file.isEmpty || file == "/" ? url.host! : file
        }
        return URL(fileURLWithPath: source).lastPathComponent
    }

    /// Where it comes from: the host of a remote set, "本地文件" for a path, and whether the
    /// copy in use came from the network, the cache or the GeoSite database.
    static func origin(_ source: String, from: String?) -> String {
        let place = URL(string: source)?.host ?? L("本地文件")
        let read: String? = switch from {
        case "database": L("GeoSite 数据库")
        case "cache": L("本地缓存")
        case "network": L("已下载")
        case "signed": L("签名镜像")
        case "builtin": L("内置")
        case "file": nil
        case let other?: other
        case nil: nil
        }
        return read.map { "\(place) · \($0)" } ?? place
    }

    /// `host / file` for an address, the file name for a path.
    static func short(_ source: String) -> String {
        if let url = URL(string: source), let host = url.host {
            let file = url.lastPathComponent
            return file.isEmpty || file == "/" ? host : "\(host) / \(file)"
        }
        return URL(fileURLWithPath: source).lastPathComponent
    }
}

/// What the rule sets page shows in the window's inspector. The page sets it;
/// `RuleSetsInspectorPane` reads it (one view while the selection changes).
@Observable @MainActor final class RuleSetsInspection {
    var rows: [RuleSetRowModel] = []
    var hasRows = false
    /// The running core's sets by row id (`"c|" + RuleSetStatus.id`).
    var statuses: [String: RuleSetStatus] = [:]
    var updating = false
    @ObservationIgnored var update: () -> Void = {}
    @ObservationIgnored var commands: ([RuleSetRowModel]) -> CommandSet = { _ in CommandSet() }
}

/// What the inspector follows on the rule sets page.
struct RuleSetsInspectorKey: Equatable {
    let active: Bool
    let selection: Set<String>
    let rows: [RuleSetRowModel]
    let running: Bool
    let updating: Bool
}

/// The rule sets page's inspector: one set (its content, where it is read from, which rules use
/// it), several (how many, their entries), or what to do to see one.
struct RuleSetsInspectorPane: View {
    @Environment(Core.self) private var core
    let model: RuleSetsInspection

    var body: some View {
        if model.rows.count == 1, let row = model.rows.first {
            single(row, status: model.statuses[row.id], commands: model.commands([row]))
        } else if model.rows.count > 1 {
            several(model.rows, commands: model.commands(model.rows))
        } else if !model.hasRows {
            // The page's own empty state is enough (user 12-17: two empty states side by side).
            Color.clear
        } else {
            ContentUnavailableView {
                Label(L("未选择规则集"), systemImage: "sidebar.right")
            } description: {
                Text(L("选择规则集以查看内容、来源与引用")).foregroundStyle(DS.ink2)
            }
        }
    }

    private func single(_ row: RuleSetRowModel, status: RuleSetStatus?, commands: CommandSet) -> some View {
        Form {
            Section {
                HStack(spacing: DS.gap) {
                    ObjectSymbol(symbol: "list.bullet.rectangle", header: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: RuleSetLabel.file(row.source)).font(DS.display).foregroundStyle(DS.ink).lineLimit(2).truncationMode(.middle)
                        Text(verbatim: row.kind).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                    }
                }
                .padding(.vertical, 4)
                if let failure = row.failure, let word = row.health.word {
                    // The catalogue's short reason (8.1); the core's raw text (an HTML error page
                    // at times) only on hover.
                    VStack(alignment: .leading, spacing: 4) {
                        Label(word, systemImage: row.health.symbol)
                            .font(DS.bodyStrong).foregroundStyle(row.health.verdict.color)
                        Text(verbatim: [row.health.kind == .incomplete ? L("仍在使用上次的内容") : nil, row.health.reason].compactMap { $0 }.joined(separator: L("。")))
                            .font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                            .appHelp(failure)
                        Button(L("全部更新"), action: model.update).disabled(model.updating || core.state != .running)
                    }
                }
            }
            Section(L("条目与命中")) {
                LabeledContent("条目", value: row.entries.map { L("\(DisplayFormat.count($0)) 条") } ?? DisplayFormat.none)
                LabeledContent("命中", value: row.hits.map { DisplayFormat.count($0) } ?? DisplayFormat.none)
                    .appHelp(core.state == .running ? L("本次内核运行以来") : L("内核运行时统计"))
                LabeledContent("更新于", value: row.updated ?? DisplayFormat.none)
            }
            Section("来源") {
                LabeledContent("读取自", value: row.origin)
                LabeledContent("地址") {
                    Text(verbatim: row.source).font(DS.codeSmall).lineLimit(4).truncationMode(.middle).textSelection(.enabled)
                }
            }
            Section("引用") {
                if let status {
                    if status.rules.isEmpty {
                        Text(L("仅用于 DNS 规则")).foregroundStyle(DS.ink2)
                    }
                    ForEach(status.rules, id: \.self) { use in
                        LabeledContent {
                            Text(verbatim: subscriptionShortLabel(use.policy))
                        } label: {
                            InspectorLink(title: String(format: L("第 %@ 条规则"), DisplayFormat.count(use.index)), help: L("在规则页查看")) {
                                core.focusedRule = use.rule
                                core.requestedPane = .rule
                            }
                        }
                    }
                }
                LabeledContent("配置", value: row.profiles)
            }
            Section {
                HStack {
                    if let copy = commands[.copyRuleSetAddress] {
                        Button(L("拷贝地址")) { copy.perform() }
                    }
                    Spacer()
                    if let update = commands[.updateNow] {
                        Button(L(AppCommand.updateNow.title)) { update.perform() }.disabled(!update.enabled)
                            .appHelp(update.title ?? L("立即下载这个规则集，失败时保留原有内容"))
                    }
                }
            }
        }
        .formStyle(.cards)
    }

    private func several(_ rows: [RuleSetRowModel], commands: CommandSet) -> some View {
        let entries = rows.compactMap(\.entries)
        return Form {
            Section {
                Text(verbatim: String(format: L("已选择 %@ 个规则集"), DisplayFormat.count(rows.count))).font(DS.display).foregroundStyle(DS.ink)
                    .padding(.vertical, 4)
            }
            Section(L("条目与命中")) {
                LabeledContent("条目合计", value: entries.isEmpty ? DisplayFormat.none : L("\(DisplayFormat.count(entries.reduce(0, +))) 条"))
                let failed = rows.filter { $0.failure != nil }.count
                if failed > 0 {
                    LabeledContent("更新未完成", value: L("\(DisplayFormat.count(failed)) 个"))
                }
            }
            Section {
                HStack {
                    if let copy = commands[.copyRuleSetAddress] {
                        Button(L("拷贝地址")) { copy.perform() }
                    }
                    Spacer()
                }
            }
        }
        .formStyle(.cards)
    }
}
