import SwiftUI

extension SmartTemplate {
    /// The Sluice template a smart profile's text follows (`policy-path="sluice:template/smart-cn"`).
    static func of(_ text: String) -> SmartTemplate? {
        for line in ConfigText.lines(of: "Subscription", in: text) where line.contains("template=true") {
            for template in SmartTemplate.allCases where line.contains("sluice:template/\(template.rawValue)") { return template }
        }
        return nil
    }
}

/// The active profile in three lines, above its text on the "配置" page: what kind it is,
/// where its rules come from (Sluice's template, kept up to date, or its own), and which
/// nodes it draws on — with the actions each one allows.
struct ProfileOverviewCard: View {
    @Environment(Core.self) var core
    let text: String
    let scope: () -> Void
    let detach: () -> Void

    private var name: String { core.activeProfileName ?? "" }
    private var kind: ProfileKind { core.profileKinds[name] ?? .custom }

    var body: some View {
        let nodeScope = NodeScope.read(text)
        // A group of the page's form: the profile and what kind it is, where its rules come from,
        // which nodes it draws on, and the actions those allow.
        Section {
            HStack(spacing: 16) {
                ProfileBadge(kind: kind, size: LeadMark.width)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(DS.display).lineLimit(1)
                    Text(headline).font(DS.body).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 4)
            LabeledContent("规则") { Text(rules).multilineTextAlignment(.trailing) }
            LabeledContent("节点") { Text(nodes(nodeScope)).multilineTextAlignment(.trailing) }
            HStack(spacing: 8) {
                Spacer()
                Button("调整节点…", action: scope).disabled(!core.canChangeProfile)
                switch kind {
                case .smart:
                    Button(core.updatingSubscriptions ? "正在检查…" : "检查模板更新") {
                        Task { if let error = await core.updateSubscriptions() { core.fail(L("更新订阅"), message: error) } }
                    }
                    .disabled(core.updatingSubscriptions)
                    .appHelp("模板每 6 小时自动检查一次；此处立即检查并同时更新订阅")
                    Button("取消托管…", action: detach).disabled(!core.canChangeProfile)
                        .appHelp("将 Sluice 维护的策略组和规则复制到此配置，之后可自由编辑，不再自动更新")
                case .custom: Button("编辑规则") { core.requestedPane = .rule }
                }
            }
        }
    }

    private var headline: String {
        switch kind {
        case .smart: L("智能配置：策略组和规则由 Sluice 托管，随模板自动更新，只需选择节点")
        case .custom: L("自定义配置：策略组、规则与 DNS 由此配置定义")
        }
    }

    private var rules: String {
        switch kind {
        case .smart:
            let template = SmartTemplate.of(text)
            let groups = core.catalogGroups.count
            let loaded = core.subscriptions.lazy.compactMap(\.template).first
            return [template.map { String(format: L("Sluice 模板 · %@"), L($0.title)) } ?? L("Sluice 模板"),
                    loaded.map { String(format: L("版本 %@"), $0.versionText) },
                    loaded.map(\.sourceText) ?? L("自动更新"),
                    groups > 0 ? String(format: L("%lld 个策略组"), groups) : nil].compactMap { $0 }.joined(separator: " · ")
        case .custom:
            let config = StructuredConfig(text)
            return String(format: L("自定义 · %lld 个策略组 · %lld 条规则"), config.groups.count, config.rules.count)
        }
    }

    private func nodes(_ scope: NodeScope?) -> String {
        guard let scope else { return L("全部节点，之后添加的节点自动加入") }
        var parts: [String] = []
        if !scope.subscriptions.isEmpty { parts.append(String(format: L("订阅 %@"), scope.subscriptions.map(subscriptionNodeLabel).joined(separator: "、"))) }
        if !scope.nodes.isEmpty { parts.append(String(format: L("另选 %lld 个节点"), scope.nodes.count)) }
        return parts.joined(separator: " · ")
    }
}
