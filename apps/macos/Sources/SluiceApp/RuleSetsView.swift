import AppKit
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

    private var flat: Bool {
        if #available(macOS 26.1, *) { true } else { false }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.gap) {
                if let error { ErrorText(raw: error).padding(.horizontal, flat ? DS.gutter : 0) }
                SectionTitle(text: String(format: L("当前配置（%@）"), core.activeProfileName ?? ""))
                    .padding(.horizontal, flat ? DS.gutter : 0)
                if core.state == .running {
                    let shown = sets.filter { matches($0.source) || matches($0.label) || $0.rules.contains { matches($0.policy) } }
                    if shown.isEmpty {
                        EmptyState(icon: "list.bullet.rectangle", title: sets.isEmpty ? L("暂无规则集") : L("没有匹配的规则集"),
                                   detail: sets.isEmpty ? L("规则里的 RULE-SET、DOMAIN-SET、GEOSITE 等会列在这里") : L("尝试其他关键词"),
                                   action: nil).frame(height: 160).modifier(RuleSetSurface(card: !flat))
                    }
                    if !shown.isEmpty { RuleSetTable(sets: shown, flat: flat) }
                } else {
                    let sources = stoppedSources.filter { matches($0.source) }
                    if sources.isEmpty {
                        EmptyState(icon: "list.bullet.rectangle", title: L("暂无规则集"), detail: L("规则里的 RULE-SET、DOMAIN-SET、GEOSITE 等会列在这里"), action: nil)
                            .frame(height: 160).modifier(RuleSetSurface(card: !flat))
                    }
                    if !sources.isEmpty { SourceTable(items: sources.map { ($0.kind, $0.source, []) }, flat: flat) }
                    PageFootnote(text: "代理运行时显示每个规则集的条目数、更新时间和命中次数")
                        .padding(.horizontal, flat ? DS.gutter : 0)
                }
                let others = elsewhere.filter { matches($0.source) }
                if !others.isEmpty {
                    SectionTitle(text: L("其他配置用到的规则集"))
                        .padding(.horizontal, flat ? DS.gutter : 0)
                    SourceTable(items: others, flat: flat)
                }
            }
            .padding(.horizontal, flat ? 0 : DS.gutter).padding(.bottom, flat ? 0 : DS.gutter)
            .pageScrollContent()
        }
        .paneHeader {
            if #available(macOS 26.1, *) {
                PaneHeader(title: Pane.ruleSets.title, inToolbar: true) {} trailing: {}
                    .modifier(PageToolbar(items: toolbarItems, advanced: true))
            } else {
                PaneHeader(title: Pane.ruleSets.title, subtitle: Pane.ruleSets.subtitle) {
                    SearchField(prompt: L("搜索规则集"), text: $filter)
                } trailing: {
                    Button {
                        updating = true
                        Task {
                            error = await core.updateRuleSets()
                            await load()
                            updating = false
                        }
                    } label: { Label(updating ? L("正在更新…") : L("全部更新"), systemImage: "arrow.triangle.2.circlepath") }
                        .glassButton().adaptiveAction(L("全部更新"), help: L("立即下载当前配置的全部远程规则集，失败时保留原有内容"))
                        .disabled(updating || core.state != .running)
                }
            }
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)") { await load() }
    }

    @available(macOS 26.1, *)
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

/// The columns of the rule set table, shared by its header and rows.
private enum RuleSetColumns {
    static let entries: CGFloat = 84
    static let hits: CGFloat = 64
    static let updated: CGFloat = 108
    static let uses: CGFloat = 190
    static let menu: CGFloat = 28
}

/// The rule sets the running profile uses, as one table: what each is, how big, how often it
/// matched, when it was read and which rules send its matches where.
private struct RuleSetTable: View {
    let sets: [RuleSetStatus]
    let flat: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("规则集").frame(maxWidth: .infinity, alignment: .leading)
                Text("条目").frame(width: RuleSetColumns.entries, alignment: .trailing)
                Text("命中").frame(width: RuleSetColumns.hits, alignment: .trailing)
                Text("更新").frame(width: RuleSetColumns.updated, alignment: .leading).padding(.leading, 12)
                Text("规则与策略").frame(width: RuleSetColumns.uses, alignment: .leading)
                Color.clear.frame(width: RuleSetColumns.menu, height: 1)
            }
            .font(DS.captionStrong).foregroundStyle(DS.ink3)
            .padding(.horizontal, 12).padding(.vertical, 12)
            Divider()
            ForEach(Array(sets.enumerated()), id: \.element.id) { index, set in
                if index > 0 { Divider().padding(.leading, 12) }
                RuleSetRow(set: set)
            }
        }
        .modifier(RuleSetSurface(card: !flat))
    }
}

private struct RuleSetRow: View {
    let set: RuleSetStatus
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            HStack(spacing: 12) {
                RuleTypeTag(type: set.label)
                VStack(alignment: .leading, spacing: 2) {
                    Text(RuleSetLabel.file(set.source)).font(DS.labelStrong).lineLimit(1).truncationMode(.middle)
                    Text(RuleSetLabel.origin(set.source, from: set.from)).font(DS.caption).foregroundStyle(DS.ink3)
                        .lineLimit(1).truncationMode(.middle)
                }
                .appHelp(set.source)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(set.entries.formatted()).font(DS.label.monospacedDigit())
                .frame(width: RuleSetColumns.entries, alignment: .trailing)
            Text(set.hits.formatted()).font(DS.label.monospacedDigit()).foregroundStyle(set.hits > 0 ? DS.ink : DS.ink3)
                .frame(width: RuleSetColumns.hits, alignment: .trailing)
            Group {
                if set.error != nil {
                    Label("更新失败", systemImage: "exclamationmark.triangle.fill").foregroundStyle(DS.fail)
                        .appHelp(set.error ?? "")
                } else {
                    Text(set.updated_at.map { SubscriptionFormat.relative(Date(timeIntervalSince1970: TimeInterval($0))) } ?? L("未载入"))
                        .foregroundStyle(DS.ink2)
                }
            }
            .font(DS.small).lineLimit(1)
            .frame(width: RuleSetColumns.updated, alignment: .leading).padding(.leading, 12)
            VStack(alignment: .leading, spacing: 4) {
                if set.rules.isEmpty {
                    Text("仅用于 DNS 规则").font(DS.small).foregroundStyle(DS.ink3)
                }
                ForEach(set.rules.prefix(3), id: \.self) { use in
                    HStack(spacing: 8) {
                        Text(String(format: L("第 %lld 条"), use.index)).font(DS.small.monospacedDigit()).foregroundStyle(DS.ink3)
                        Image(systemName: "arrow.right").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink3)
                        Text(use.policy).font(DS.smallStrong).foregroundStyle(Semantic.outbound(use.policy)).lineLimit(1)
                    }
                }
                if set.rules.count > 3 {
                    Text(String(format: L("另有 %lld 条规则"), set.rules.count - 3)).font(DS.caption).foregroundStyle(DS.ink3)
                }
            }
            .frame(width: RuleSetColumns.uses, alignment: .leading)
            Menu {
                Button("复制地址") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(set.source, forType: .string) }
            } label: { Image(systemName: "ellipsis") }
                .roundMenu().actionHelp("更多操作", detail: "复制规则集地址")
                .frame(width: RuleSetColumns.menu)
                .opacity(hovering ? 1 : 0.5)
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
        .background(hovering ? DS.selection : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// Rule sets of profiles that are not running, with the profiles that name them.
private struct SourceTable: View {
    let items: [(kind: String, source: String, profiles: [String])]
    let flat: Bool

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                if index > 0 { Divider().padding(.leading, 12) }
                HStack(spacing: 12) {
                    RuleTypeTag(type: item.kind)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(RuleSetLabel.file(item.source)).font(DS.labelStrong).lineLimit(1).truncationMode(.middle)
                        Text(RuleSetLabel.origin(item.source, from: nil)).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1)
                    }
                    .appHelp(item.source)
                    Spacer(minLength: 12)
                    if !item.profiles.isEmpty {
                        Label(item.profiles.joined(separator: L("、")), systemImage: "doc.text")
                            .font(DS.small).foregroundStyle(DS.ink2).lineLimit(1)
                            .appHelp(L("使用此规则集的配置"))
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 12)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(RuleSetSurface(card: !flat))
    }
}

private struct RuleSetSurface: ViewModifier {
    let card: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if card { content.glass() } else { content }
    }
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
