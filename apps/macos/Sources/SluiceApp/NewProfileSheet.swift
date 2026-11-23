import SwiftUI

/// How a new profile gets its groups and rules.
enum NewProfileMode: Hashable {
    /// The profile's own groups and rules (the professional default).
    case custom
    /// Groups and rules managed by a Sluice template (for beginners).
    case smart
}

/// The Sluice template a smart profile follows, or a custom profile starts from.
enum SmartTemplate: String, CaseIterable, Hashable {
    case cn = "smart-cn", global = "smart-global"
    var title: String { self == .cn ? "中国大陆" : "其他地区" }
    var detail: String {
        self == .cn ? "中国大陆的网站和地址直连，其余按服务分组走代理" : "不按中国大陆分流，按服务分组走代理"
    }
    /// Mainland China by region, otherwise elsewhere.
    static var suggested: SmartTemplate { Locale.current.region?.identifier == "CN" ? .cn : .global }
}

/// "新建配置": a custom profile (default), blank or started from a copy of Sluice's rules,
/// or a smart profile for beginners. Nodes are never part of a profile: they come from
/// the node library, which every profile shares.
struct NewProfileSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    @State private var mode = NewProfileMode.custom
    @State private var name = ""
    @State private var subscriptions = ""
    @State private var template = SmartTemplate.suggested
    /// For a custom profile: nil is blank, otherwise the template whose rules it copies.
    @State private var startFrom: SmartTemplate?
    @State private var busy = false
    @State private var error: String?
    @State private var libraryNodes = 0

    private var addresses: [String] {
        subscriptions.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "doc.badge.plus", title: "新建配置",
                        detail: mode == .custom ? L("策略组、规则、DNS 等自己编写；节点来自节点库，所有配置共用") : L("给新手：分流规则由 Sluice 托管并随模板更新，可以随时取消托管自行修改"))
            GlassSegmented(options: [(NewProfileMode.custom, "自定义配置", "square.and.pencil"), (.smart, "智能配置（新手）", "sparkles")], selection: $mode)
            SheetField(label: "配置名称", prompt: "例如 工作、旅行", text: $name)
            if mode == .custom {
                VStack(alignment: .leading, spacing: 8) {
                    SheetLabel("起点")
                    GlassSegmented(options: [(SmartTemplate?.none, "空白", nil), (.some(.cn), "Sluice 规则 · 中国大陆", nil), (.some(.global), "Sluice 规则 · 其他地区", nil)], selection: $startFrom)
                    Text(startFrom == nil
                         ? L("只有一个使用全部节点的“默认出口”组和 FINAL 规则，其余自己编写")
                         : L("复制一份 Sluice 的策略组和规则作为这份配置自己的内容，不随模板更新，之后可以自由修改"))
                        .font(DS.small).foregroundStyle(DS.ink2)
                }
            } else {
                SheetField(label: libraryNodes > 0 ? "再添加订阅（可选）" : "订阅地址",
                           prompt: libraryNodes > 0 ? String(format: L("节点库已有 %lld 个订阅或节点，可以留空"), libraryNodes) : L("https://…，可填写多个，每行一个"),
                           text: $subscriptions, multiline: true)
                VStack(alignment: .leading, spacing: 8) {
                    SheetLabel("分流方式")
                    GlassSegmented(options: SmartTemplate.allCases.map { ($0, $0.title, nil) }, selection: $template)
                    Text(L(template.detail)).font(DS.small).foregroundStyle(DS.ink2)
                }
                VStack(alignment: .leading, spacing: 6) {
                    point("square.stack.3d.up", "按地区生成策略组，只显示有节点的地区；高倍率节点不参与自动选择")
                    point("sparkles", "AI、Telegram、流媒体、Google 等服务各有一组，AI 默认不经香港")
                    point("arrow.triangle.2.circlepath", "规则随模板更新；可以在策略页调整使用哪些节点，或取消托管自行修改")
                }
            }
            SheetFooter(error: error, primary: busy ? "创建中…" : "创建配置",
                        enabled: !busy && !name.trimmingCharacters(in: .whitespaces).isEmpty && (mode == .custom || libraryNodes > 0 || !addresses.isEmpty),
                        cancel: { dismiss() }, action: submit)
        }
        .padding(28).fittedSheet(width: 640).disabled(busy).interactiveDismissDisabled(busy)
        .onChange(of: mode) { error = nil }
        .onAppear {
            let library = NodeLibrary.contents(of: core.nodeLibrary.read())
            libraryNodes = library.subscriptions.count + library.nodes.count
        }
    }

    private func point(_ icon: String, _ text: String) -> some View {
        Label { Text(L(text)).font(DS.small).foregroundStyle(DS.ink2) } icon: {
            Image(systemName: icon).foregroundStyle(DS.accent).frame(width: 16)
        }
    }

    private func submit() {
        busy = true; error = nil
        let name = name.trimmingCharacters(in: .whitespaces)
        Task {
            defer { busy = false }
            do {
                try ProfileStore.validateName(name)
                switch mode {
                case .smart: try await core.createSmartProfile(name: name, template: template, addresses: addresses)
                case .custom: try await core.createCustomProfile(name: name, start: startFrom.map(Core.CustomStart.sluiceRules) ?? .blank)
                }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
