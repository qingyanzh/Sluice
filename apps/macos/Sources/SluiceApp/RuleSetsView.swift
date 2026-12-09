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

    func updateRuleSets() async -> String? {
        guard state == .running, let api else { return L("规则集在代理运行时更新") }
        do {
            let result = try await api.updateRuleSets()
            return result.failed.isEmpty ? nil : result.failed.joined(separator: "\n")
        } catch { return error.localizedDescription }
    }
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
    private var elsewhere: [(kind: String, source: String, profiles: [String])] {
        var out: [(kind: String, source: String, profiles: [String])] = []
        for (profile, text) in core.profileTexts() where profile != core.activeProfileName {
            for item in RuleSetSources.sources(in: text) {
                if let i = out.firstIndex(where: { $0.kind == item.kind && $0.source == item.source }) { out[i].profiles.append(profile) }
                else { out.append((item.kind, item.source, [profile])) }
            }
        }
        return out
    }

    private var stoppedSources: [(kind: String, source: String)] { RuleSetSources.sources(in: core.readConfig()) }

    private func matches(_ text: String) -> Bool { filter.isEmpty || text.localizedCaseInsensitiveContains(filter) }

    @State private var selection: Set<RuleSetRowModel.ID> = []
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
    private var rows: [RuleSetRowModel] {
        var out: [RuleSetRowModel] = []
        let current = L("当前配置")
        if core.state == .running {
            for set in sets where matches(set.source) || matches(set.label) || set.rules.contains(where: { matches($0.policy) }) {
                let uses = set.rules.first.map { first in
                    String(format: L("第 %lld 条 → %@"), first.index, first.policy) + (set.rules.count > 1 ? String(format: L(" 等 %lld 条"), set.rules.count) : "")
                } ?? L("仅用于 DNS 规则")
                out.append(RuleSetRowModel(id: "c|" + set.id, kind: set.label, source: set.source, origin: RuleSetLabel.origin(set.source, from: set.from),
                                           entries: set.entries, hits: set.hits,
                                           updated: set.updated_at.map { SubscriptionFormat.relative(Date(timeIntervalSince1970: TimeInterval($0))) } ?? L("未载入"),
                                           failure: set.error, uses: uses, profiles: current))
            }
        } else {
            for item in stoppedSources where matches(item.source) {
                out.append(RuleSetRowModel(id: "s|\(item.kind)|\(item.source)", kind: item.kind, source: item.source,
                                           origin: RuleSetLabel.origin(item.source, from: nil), profiles: current))
            }
        }
        for item in elsewhere where matches(item.source) {
            out.append(RuleSetRowModel(id: "o|\(item.kind)|\(item.source)", kind: item.kind, source: item.source,
                                       origin: RuleSetLabel.origin(item.source, from: nil), profiles: item.profiles.joined(separator: L("、"))))
        }
        return out
    }

    var body: some View {
        let rows = rows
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
                if core.state != .running { Text(L("代理运行时显示每个规则集的条目数、更新时间和命中次数")) }
                Spacer()
                Text(verbatim: String(format: L("%lld 个规则集"), rows.count)).monospacedDigit()
            }
            .font(DS.footnote).foregroundStyle(DS.ink2)
            .padding(.horizontal, DS.gutter).frame(height: DashboardRequestsView.edgeHeight)
        }
        .paneHeader {
            PaneHeader(title: Pane.ruleSets.title, inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems))
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)") { await load() }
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
        .init(id: "updated", ideal: 100),
        .init(id: "uses", ideal: 200, hide: 3),
        .init(id: "profiles", ideal: 110, hide: 1),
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

    private func table(_ rows: [RuleSetRowModel]) -> some View {
        Table(rows, selection: $selection, columnCustomization: columnCustomization) {
            TableColumn("规则集") { row in
                HStack(spacing: 8) {
                    RuleTypeTag(type: row.kind)
                    Text(RuleSetLabel.file(row.source)).cellForeground(DS.ink).lineLimit(1).truncationMode(.middle)
                }
                .appHelp(row.source)
            }
            .width(min: 180, ideal: fittedColumns.filling("name", in: Self.columns, width: tableWidth))
            .customizationID("name").disabledCustomizationBehavior(.visibility)
            TableColumn("来源") { row in
                Text(row.origin).cellForeground(DS.ink2, soft: true).lineLimit(1).truncationMode(.middle)
            }
            .width(min: 80, ideal: Self.ideal("origin"), max: 240).customizationID("origin")
            TableColumn("条目") { row in
                Text(row.entries.map { DisplayFormat.count($0) } ?? DisplayFormat.none).monospacedDigit().cellForeground(DS.ink)
            }
            .width(min: 56, ideal: Self.ideal("entries"), max: 110).alignment(.trailing).customizationID("entries")
            TableColumn("命中") { row in
                Text(row.hits.map { DisplayFormat.count($0) } ?? DisplayFormat.none).monospacedDigit()
                    .cellForeground((row.hits ?? 0) > 0 ? DS.ink : DS.ink2, soft: true)
            }
            .width(min: 48, ideal: Self.ideal("hits"), max: 100).alignment(.trailing).customizationID("hits")
            TableColumn("更新") { row in
                if let failure = row.failure {
                    Label(L("更新失败"), systemImage: "exclamationmark.triangle.fill").cellForeground(Verdict.problem.color)
                        .lineLimit(1).appHelp(failure)
                } else {
                    Text(row.updated ?? DisplayFormat.none).cellForeground(DS.ink2, soft: true).lineLimit(1)
                }
            }
            .width(min: 72, ideal: Self.ideal("updated"), max: 160).customizationID("updated")
            TableColumn("规则与策略") { row in
                Text(row.uses ?? DisplayFormat.none).cellForeground(DS.ink).lineLimit(1).truncationMode(.tail)
            }
            .width(min: 120, ideal: Self.ideal("uses"), max: 360).customizationID("uses")
            TableColumn("配置") { row in
                Text(row.profiles).cellForeground(DS.ink2, soft: true).lineLimit(1)
            }
            .width(min: 72, ideal: Self.ideal("profiles"), max: 220).customizationID("profiles")
        }
        .contextMenu(forSelectionType: RuleSetRowModel.ID.self) { ids in
            let sources = rows.filter { ids.contains($0.id) }.map(\.source)
            ContextCommands([.command(.copyRuleSetAddress)],
                            CommandSet.one(.copyRuleSetAddress) { copyText(sources.joined(separator: "\n")) })
        }
        .font(DS.body)
        .environment(\.defaultMinListRowHeight, DS.tableRowHeight)
        .alternatingRowBackgrounds(rows.isEmpty ? .disabled : .enabled)
        .overlay {
            if rows.isEmpty {
                EmptyState(icon: "list.bullet.rectangle", title: filter.isEmpty ? L("暂无规则集") : L("没有匹配的规则集"),
                           detail: filter.isEmpty ? L("规则里的 RULE-SET、DOMAIN-SET、GEOSITE 等会列在这里") : L("尝试其他关键词"))
            }
        }
        // A new set of fitted columns builds a new table (see `DashboardRequestsView.table`).
        .id(TableIdentity(fitted: fitted, generation: tableGeneration))
    }

    @ToolbarContentBuilder private var toolbarItems: some CustomizableToolbarContent {
        PageItem("ruleSets.update") {
            Button {
                updating = true
                Task {
                    error = await core.updateRuleSets()
                    await load()
                    updating = false
                }
            } label: { Label("全部更新", systemImage: "arrow.triangle.2.circlepath") }
                .actionHelp("全部更新", detail: updating ? "正在更新…" : "立即下载当前配置的全部远程规则集，失败时保留原有内容")
                .disabled(updating || core.state != .running)
        }
        PageSearch(id: "ruleSets", prompt: "搜索规则集", text: $filter,
                   full: ToolbarFit(iconsOnly: 760, withText: 860).fits(pageWidth: pageWidth, showsText: toolbarShowsText))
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
    let profiles: String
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
