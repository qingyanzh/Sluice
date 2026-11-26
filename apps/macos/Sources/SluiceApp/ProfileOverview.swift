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
    @EnvironmentObject var core: Core
    let text: String
    let scope: () -> Void
    let detach: () -> Void

    private var name: String { core.activeProfileName ?? "" }
    private var kind: ProfileKind { core.profileKinds[name] ?? .custom }

    var body: some View {
        let nodeScope = NodeScope.read(text)
        HStack(alignment: .top, spacing: 18) {
            ProfileBadge(kind: kind, size: 40)
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(DS.heading).lineLimit(1)
                    Text(headline).font(DS.small).heroSecondary().fixedSize(horizontal: false, vertical: true)
                }
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 8) {
                    GridRow {
                        Text("规则").font(DS.captionStrong).heroSecondary()
                        Text(rules).font(DS.small)
                    }
                    GridRow {
                        Text("节点").font(DS.captionStrong).heroSecondary()
                        Text(nodes(nodeScope)).font(DS.small)
                    }
                }
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                Button("调整节点…", action: scope).glassButton().disabled(!core.canChangeProfile)
                switch kind {
                case .smart:
                    Button(core.updatingSubscriptions ? "正在检查…" : "检查模板更新") {
                        Task { if let error = await core.updateSubscriptions() { core.lastActionError = error } }
                    }
                    .glassButton().disabled(core.updatingSubscriptions)
                    .appHelp("模板每 6 小时自动检查一次；这里立即检查，同时更新订阅")
                    Button("取消托管…", action: detach).glassButton().disabled(!core.canChangeProfile)
                        .appHelp("把 Sluice 维护的策略组和规则复制成这份配置自己的内容，之后自由修改，不再自动更新")
                case .managed: Button("停止跟随来源…", action: detach).glassButton().disabled(!core.canChangeProfile)
                case .custom: Button("编辑规则") { core.requestedPane = .rule }.glassButton()
                }
            }
        }
        .heroCard(.violet)
    }

    private var headline: String {
        switch kind {
        case .smart: L("智能配置：策略组和规则由 Sluice 托管，模板更新后自动生效，你只需选择节点")
        case .managed: L("完整导入：策略组和规则跟随来源更新")
        case .custom: L("自定义配置：策略组、规则、DNS 等都由这份配置自己决定")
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
        case .managed(let sources): return String(format: L("跟随 %@"), sources.joined(separator: "、"))
        case .custom:
            let config = StructuredConfig(text)
            return String(format: L("本配置自己编写 · %lld 个策略组 · %lld 条规则"), config.groups.count, config.rules.count)
        }
    }

    private func nodes(_ scope: NodeScope?) -> String {
        guard let scope else { return L("全部节点，以后添加的自动加入") }
        var parts: [String] = []
        if !scope.subscriptions.isEmpty { parts.append(String(format: L("订阅 %@"), scope.subscriptions.map(subscriptionNodeLabel).joined(separator: "、"))) }
        if !scope.nodes.isEmpty { parts.append(String(format: L("另选 %lld 个节点"), scope.nodes.count)) }
        return parts.joined(separator: " · ")
    }
}
