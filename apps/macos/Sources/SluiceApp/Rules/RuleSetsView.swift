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
    /// Lines of the list that are not used.
    var skipped: Int?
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
        case source, kind, geosite, skipped, updated_at, from, error
        case remoteFlag = "remote", entryCount = "entries", hitCount = "hits", uses = "rules"
    }
    var id: String { "\(kind)|\(geosite ?? "")|\(source)" }
    /// What the rule writes: `GEOSITE,cn` reads one category of the database.
    var label: String { geosite.map { "GEOSITE \($0)" } ?? kind }
}

/// Rule sets a profile names, read from its text (for profiles that are not running).
enum RuleSetSources {
    static let kinds = ["RULE-SET", "DOMAIN-SET", "CIDR-SET", "SRS-SET", "MRS-SET", "GEOIP-DAT"]

    /// The names of the `[Ruleset <name>]` sections: sets written in the profile, no file or address.
    static func inlineNames(in text: String) -> Set<String> {
        Set(text.components(separatedBy: "\n").compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("[Ruleset "), line.hasSuffix("]") else { return nil }
            return line.dropFirst(9).dropLast().trimmingCharacters(in: .whitespaces)
        })
    }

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
    @State private var sets: [RuleSetStatus] = []
    @State private var error: String?
    @State private var updating = false
    @State private var filter = ""

    /// Rule sets other profiles name, with the profiles that name them.
    /// Read off the main thread when the page opens and when the profiles change (`loadElsewhere`):
    /// read in the body, every profile file was opened and parsed on each render, twice per page
    /// switch (test VM).
    @State private var elsewhere: [RuleSetElsewhere] = []
    @State private var stoppedSources: [(kind: String, source: String)] = []
    @State private var stoppedInline: Set<String> = []

    /// Rule sets the other profiles name, with the profiles that name them; the active profile's
    /// own, for when the core is not running.
    private func loadElsewhere() async {
        let files = ((try? core.profiles().profileFiles()) ?? [])
        let active = core.activeProfileName
        let configPath = core.configPath
        let (others, own, inline) = await Task.detached(priority: .userInitiated) { () -> ([RuleSetElsewhere], [(kind: String, source: String)], Set<String>) in
            var out: [RuleSetElsewhere] = []
            var seen = Set<String>()
            for file in files {
                let profile = file.deletingPathExtension().lastPathComponent
                guard profile != active, seen.insert(profile).inserted,
                      let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                // Another profile's section is its own, whatever this one calls a set.
                let inline = RuleSetSources.inlineNames(in: text)
                for item in RuleSetSources.sources(in: text) where !inline.contains(item.source) {
                    if let i = out.firstIndex(where: { $0.kind == item.kind && $0.source == item.source }) { out[i].profiles.append(profile) }
                    else { out.append(RuleSetElsewhere(kind: item.kind, source: item.source, profiles: [profile])) }
                }
            }
            let text = (try? String(contentsOfFile: configPath, encoding: .utf8)) ?? ""
            return (out, RuleSetSources.sources(in: text), RuleSetSources.inlineNames(in: text))
        }.value
        elsewhere = others
        stoppedSources = own
        stoppedInline = inline
    }

    private func matches(_ text: String) -> Bool { filter.isEmpty || text.localizedCaseInsensitiveContains(filter) }

    @State private var selection: Set<RuleSetRowModel.ID> = []
    /// The selected sets in the window's inspector (`RuleSetsInspectorPane`).
    @State private var inspection = RuleSetsInspection()
    /// A set another page asked to show, until the page has read it.
    @State private var pendingReveal: String?
    @State private var scrollTarget: RuleSetRowModel.ID?
    @AppStorage("ruleSets.inspector") private var showInspector = true
    @Environment(\.windowInspector) private var windowInspector
    @Environment(\.pageActive) private var pageActive
    /// The columns people chose from the header menu, their order and widths.
    @StoredData("ruleSets.columns") private var savedColumns

    /// One flat table: the running profile's sets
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
                                           hasContent: set.updated_at != nil, skipped: set.skipped ?? 0))
            }
        } else {
            for item in stoppedSources {
                out.append(RuleSetRowModel(id: "s|\(item.kind)|\(item.source)", kind: item.kind, source: item.source,
                                           origin: RuleSetLabel.origin(item.source, from: stoppedInline.contains(item.source) ? "inline" : nil), profiles: current, shown: matches(item.source)))
            }
        }
        for item in elsewhere {
            // A set this profile also uses is one row whose 配置 names every profile: a second row
            // for it read as a duplicate once the 配置 column gave way.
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
            if let error { ErrorText(raw: error).padding(.horizontal, DS.pageMargin).padding(.vertical, DS.gap) }
            table(rows, elsewhere: all.allSatisfy(\.otherProfiles))
                .overlay { if rows.isEmpty { emptyState } }
                .tablePage {
                    if updating {
                        ProgressView().controlSize(.mini)
                        Text(L("正在更新规则集"))
                    }
                } count: { Text(verbatim: Self.statusLine(shown: rows.count, all: all, searching: !filter.isEmpty)) }
        }
        .background(PageSurface())
        .paneHeader {
            PaneHeader(title: Pane.ruleSets.title, inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems))
                // The page's search, in the field at the top of the sidebar.
                .background(PageSearch(id: "ruleSets", prompt: "搜索规则集", text: $filter))
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)") { await load() }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.profileNames)") { await loadElsewhere() }
        // A rule's 在规则集页查看: that set selected and in view, the search cleared.
        // Taken as pending, then answered once the core's sets have loaded with that row: the
        // request comes before the page has read them (nothing was selected).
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
            guard key.active, !key.rows.isEmpty else { inspector.detach("ruleSets"); return }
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
        scrollTarget = id
        pendingReveal = nil
    }

    /// “12 个规则集 · 1 个更新未完成”; while searching “显示 3 / 12 个规则集”.
    /// The current profile's sets are the count; those only other profiles name are counted apart
    /// (“4 个规则集” for a profile with one).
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

    /// The columns; on a narrow page the profiles go first, then the origin, the rules that use the
    /// set, the entry count and the type; the set, its hits and its update (where a failure shows)
    /// never do. `elsewhere`: every set is another profile's, which the status line says once.
    private static func columns(elsewhere: Bool) -> [CardColumn<RuleSetRowModel>] { [
        CardColumn("name", "规则集", width: 260, min: 200, fills: true) { row in
            HStack(spacing: 8) {
                Text(RuleSetLabel.file(row.source)).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                // A set only other profiles use says whose it is in the column that never hides, in
                // words, not as a rule type (“OTHER PROFILES” in English).
                if row.otherProfiles, !elsewhere { Text(L("其他配置")).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).fixedSize() }
            }
            .appHelp(row.otherProfiles ? [row.source, String(format: L("用于配置：%@"), row.profiles)].joined(separator: "\n") : row.source)
        },
        CardColumn("kind", "类型", width: 110, min: 96, max: 160, hide: 5) { row in RuleTypeTag(type: row.kind) },
        CardColumn("origin", "来源", width: 140, min: 80, max: 240, hide: 2) { row in
            Text(row.origin).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
        },
        CardColumn("entries", "条目", width: 72, min: 64, max: 120, trailing: true, hide: 4) { row in
            Text(row.entries.map { DisplayFormat.count($0) } ?? DisplayFormat.none).monospacedDigit().foregroundStyle(row.entries == nil ? DS.inkFaint : DS.ink2).lineLimit(1)
        },
        CardColumn("hits", "命中", width: 64, min: 56, max: 110, trailing: true) { row in
            Text(row.hits.map { DisplayFormat.count($0) } ?? DisplayFormat.none).monospacedDigit()
                .foregroundStyle(row.hits == nil ? DS.inkFaint : (row.hits ?? 0) > 0 ? DS.ink : DS.ink2).lineLimit(1)
        },
        CardColumn("updated", "状态", width: 124, min: 112, max: 180) { row in
            if let word = row.health.word {
                // The old content still in use is attention; none at all is a problem.
                HStack(spacing: 4) {
                    Circle().fill(row.health.verdict.fill).frame(width: 7, height: 7)
                    Text(word).foregroundStyle(DS.ink).lineLimit(1)
                }
                .appHelp(row.health.reason ?? "")
            } else {
                // Without figures this column, which never hides, says why: “—” alone could be a set
                // that did not load.
                Text(row.updated ?? row.absence.word).foregroundStyle(DS.ink2).lineLimit(1).appHelp(row.updated == nil ? row.absence.reason : "")
            }
        },
        CardColumn("uses", "规则与策略", width: 160, min: 120, max: 360, hide: 3) { row in
            Text(row.uses ?? DisplayFormat.none).foregroundStyle(row.uses == nil ? DS.inkFaint : DS.ink).lineLimit(1).truncationMode(.tail)
        },
        // Profile names whole (cut at 1792 beside a wide column of “—”).
        CardColumn("profiles", "配置", width: 180, min: 72, max: 320, hide: 1) { row in
            Text(row.profiles).foregroundStyle(DS.ink2).lineLimit(1)
        },
    ] }

    private func table(_ rows: [RuleSetRowModel], elsewhere: Bool) -> some View {
        CardTable(name: "ruleSets", label: "规则集", rows: rows, columns: Self.columns(elsewhere: elsewhere), selection: $selection, savedColumns: $savedColumns, active: pageActive, scrollTarget: $scrollTarget,
                  typeSelect: { RuleSetLabel.file($0.source) },
                  menu: { ids in ids.isEmpty ? nil : (Self.rowMenu, commands(rows.filter { ids.contains($0.id) })) })
    }

    @ViewBuilder private var emptyState: some View {
        if filter.isEmpty {
            EmptyState(icon: Pane.ruleSets.icon, title: "暂无规则集", detail: "规则中的 RULE-SET、DOMAIN-SET、GEOSITE 等将列于此处")
        } else {
            EmptyState.noSearchMatch("无匹配的规则集") { filter = "" }
        }
    }

    @ViewBuilder private var toolbarItems: some View {
        PageItem("ruleSets.update") {
            Button(action: updateAll) { Label("全部更新", systemImage: Symbols.refresh) }
                .actionHelp("全部更新", detail: updating ? "正在更新…" : core.state != .running ? "内核运行时才能更新规则集"
                            : "立即下载当前配置的全部远程规则集，失败时保留原有内容")
                .disabled(updating || core.state != .running)
        }
    }

    /// A rule set's menu: its address, and the rule that reads it on the rules page.
    static let rowMenu: [CommandEntry] = [.command(.updateNow), .separator, .command(.showRule), .separator, .command(.copyRuleSetAddress)]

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
    /// Why it has no figures: another profile's, or the core that would count them does not run.
    var absence: (word: String, reason: String) {
        otherProfiles ? (L("未使用"), L("当前配置未使用此规则集，没有载入，也不统计命中"))
            : (L("未运行"), L("Sluice 未运行，启动后载入并统计命中"))
    }
    /// A copy was loaded once, so a failed update still leaves content in use.
    var hasContent = true
    /// Lines of the list that are not used: a type Sluice does not support, or not a rule.
    var skipped = 0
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
        if from == "inline" { return L("写在配置中") }
        if from == "builtin" || (from == nil && ["LAN", "SYSTEM"].contains(source)) { return L("内置") }
        let place = URL(string: source)?.host ?? L("本地文件")
        let read: String? = switch from {
        case "database": L("GeoSite 数据库")
        case "cache": L("本地缓存")
        case "network": L("已下载")
        case "signed": L("签名镜像")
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
            // The page's own empty state is enough (two empty states side by side).
            Color.clear
        } else {
            EmptyState.noSelection("未选择规则集", detail: "选择规则集以查看内容、来源与引用")
        }
    }

    private func single(_ row: RuleSetRowModel, status: RuleSetStatus?, commands: CommandSet) -> some View {
        Form {
            Section {
                HStack(spacing: DS.gap) {
                    ObjectSymbol(symbol: Symbols.ruleSet, header: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: RuleSetLabel.file(row.source)).font(DS.display).foregroundStyle(DS.ink).lineLimit(2).truncationMode(.middle)
                        Text(verbatim: row.kind).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                        if row.entries == nil {
                            Text(verbatim: row.absence.reason).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.vertical, 4)
                if let failure = row.failure, let word = row.health.word {
                    // The catalogue's short reason; the core's raw text (an HTML error page
                    // at times) only on hover.
                    VStack(alignment: .leading, spacing: 4) {
                        Label(word, systemImage: row.health.verdict.mark)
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
                if row.skipped > 0 {
                    LabeledContent("不支持的行", value: L("\(DisplayFormat.count(row.skipped)) 条"))
                        .appHelp(L("这些行的规则类型不受支持或格式有误，已跳过，其余条目照常匹配"))
                }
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
