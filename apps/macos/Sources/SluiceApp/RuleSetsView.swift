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
    @EnvironmentObject var core: Core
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.gap) {
                if let error { ErrorText(raw: error) }
                SectionTitle(text: String(format: L("当前配置（%@）"), core.activeProfileName ?? ""))
                if core.state == .running {
                    let shown = sets.filter { matches($0.source) || matches($0.label) || $0.rules.contains { matches($0.policy) } }
                    if shown.isEmpty {
                        EmptyState(icon: "list.bullet.rectangle", title: sets.isEmpty ? L("没有规则集") : L("没有匹配的规则集"),
                                   detail: sets.isEmpty ? L("规则里的 RULE-SET、DOMAIN-SET、GEOSITE 等会列在这里") : L("试试其他关键词"),
                                   action: nil).frame(height: 160).glass()
                    }
                    ForEach(shown) { set in RuleSetCard(set: set) }
                } else {
                    GuideStrip(icon: "info.circle", text: L("代理运行时显示每个规则集的条目数、更新时间和命中次数"))
                    let sources = stoppedSources.filter { matches($0.source) }
                    if sources.isEmpty {
                        EmptyState(icon: "list.bullet.rectangle", title: L("没有规则集"), detail: L("规则里的 RULE-SET、DOMAIN-SET、GEOSITE 等会列在这里"), action: nil)
                            .frame(height: 160).glass()
                    }
                    ForEach(sources, id: \.source) { item in SourceRow(kind: item.kind, source: item.source, profiles: []) }
                }
                let others = elsewhere.filter { matches($0.source) }
                if !others.isEmpty {
                    SectionTitle(text: L("其他配置用到的规则集"))
                    ForEach(others, id: \.source) { item in SourceRow(kind: item.kind, source: item.source, profiles: item.profiles) }
                }
            }
            .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
            .pageScrollContent()
        }
        .paneHeader {
            PaneHeader(title: L("规则"), subtitle: L("规则用到的规则集：更新状态和命中次数")) {
                RulesPageSwitch()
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
                    .glassButton().adaptiveAction(L("全部更新"), help: L("立即下载当前配置的所有远程规则集；下载失败时保留原来的内容"))
                    .disabled(updating || core.state != .running)
            }
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)") { await load() }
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

private struct RuleSetCard: View {
    let set: RuleSetStatus
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                RuleTypeTag(type: set.label)
                Text(RuleSetLabel.short(set.source)).font(DS.labelStrong).lineLimit(1).truncationMode(.middle)
                    .appHelp(set.source)
                Spacer(minLength: 12)
                if set.error != nil { StatusBadge(text: L("更新失败"), tone: DS.fail) }
                Menu {
                    Button("复制地址") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(set.source, forType: .string) }
                } label: { Image(systemName: "ellipsis") }
                    .roundMenu().actionHelp("更多操作", detail: "复制规则集地址")
            }
            HStack(spacing: 18) {
                fact(L("条目"), "\(set.entries)")
                fact(L("命中"), "\(set.hits)")
                fact(L("更新"), set.updated_at.map { SubscriptionFormat.relative(Date(timeIntervalSince1970: TimeInterval($0))) } ?? L("未载入"))
                if let from = set.from { fact(L("来源"), from) }
            }
            if !set.rules.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(set.rules, id: \.self) { use in
                        HStack(spacing: 8) {
                            Text(String(format: L("第 %lld 条"), use.index)).font(DS.codeSmall).foregroundStyle(DS.ink3).frame(width: 64, alignment: .leading)
                            Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(DS.ink3)
                            Text(use.policy).font(DS.small).foregroundStyle(Semantic.outbound(use.policy))
                        }
                    }
                }
            } else {
                Text("只用于 DNS 规则").font(DS.small).foregroundStyle(DS.ink3)
            }
            if let error = set.error {
                Text(error).font(DS.small).foregroundStyle(DS.ink2).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(DS.cardPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .glass(highlighted: hovering)
        .onHover { hovering = $0 }
    }

    private func fact(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(DS.caption).foregroundStyle(DS.ink3)
            Text(value).font(DS.smallStrong).lineLimit(1)
        }
    }
}

private struct SourceRow: View {
    let kind: String
    let source: String
    let profiles: [String]
    var body: some View {
        HStack(spacing: 12) {
            RuleTypeTag(type: kind)
            Text(RuleSetLabel.short(source)).font(DS.label).lineLimit(1).truncationMode(.middle).appHelp(source)
            Spacer(minLength: 12)
            if !profiles.isEmpty { Text(profiles.joined(separator: L("、"))).font(DS.small).foregroundStyle(DS.ink2).lineLimit(1) }
        }
        .padding(.vertical, 12).padding(.horizontal, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass()
    }
}

enum RuleSetLabel {
    /// `host / file` for an address, the file name for a path.
    static func short(_ source: String) -> String {
        if let url = URL(string: source), let host = url.host {
            let file = url.lastPathComponent
            return file.isEmpty || file == "/" ? host : "\(host) / \(file)"
        }
        return URL(fileURLWithPath: source).lastPathComponent
    }
}
