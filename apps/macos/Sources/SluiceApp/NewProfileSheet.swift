import SwiftUI

/// How a new profile gets its groups and rules.
enum NewProfileMode: Hashable {
    /// Groups and rules from a Sluice template, nodes from the subscriptions.
    case smart
    /// An empty profile, optionally with one subscription's nodes.
    case custom
}

/// The Sluice template a smart profile follows.
enum SmartTemplate: String, CaseIterable, Hashable {
    case cn = "smart-cn", global = "smart-global"
    var title: String { self == .cn ? "中国大陆" : "其他地区" }
    var detail: String {
        self == .cn ? "中国大陆的网站和地址直连，其余按服务分组走代理" : "不按中国大陆分流，按服务分组走代理"
    }
    /// Mainland China by region, otherwise elsewhere.
    static var suggested: SmartTemplate { Locale.current.region?.identifier == "CN" ? .cn : .global }
}

/// "新建配置": a smart profile (recommended) or an empty custom one. A full import of
/// another client's profile lives behind "导入完整配置…".
struct NewProfileSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    var importFull: (() -> Void)? = nil
    @State private var mode = NewProfileMode.smart
    @State private var name = ""
    @State private var subscriptions = ""
    @State private var template = SmartTemplate.suggested
    @State private var busy = false
    @State private var error: String?

    private var addresses: [String] {
        subscriptions.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "doc.badge.plus", title: "新建配置",
                        detail: mode == .smart ? L("节点来自订阅，策略组和规则由 Sluice 生成并随模板更新，可以在本机修改") : L("一份空白配置，策略组和规则自己编写"))
            GlassSegmented(options: [(NewProfileMode.smart, "智能配置", "sparkles"), (.custom, "自定义配置", "square.and.pencil")], selection: $mode)
            SheetField(label: "配置名称", prompt: "例如 工作、旅行", text: $name)
            SheetField(label: mode == .smart ? "订阅地址" : "订阅地址（可选）",
                       prompt: mode == .smart ? "https://…，可填写多个，每行一个" : "https://…，留空则不导入节点", text: $subscriptions, multiline: mode == .smart)
            let known = core.knownSubscriptions().filter { !addresses.contains($0.url) }
            if !known.isEmpty {
                Menu("使用订阅库或其他配置中的订阅") {
                    ForEach(known, id: \.url) { source in
                        Button(source.name) {
                            if mode == .custom { subscriptions = source.url }
                            else { subscriptions = (addresses + [source.url]).joined(separator: "\n") }
                        }
                    }
                }
                .glassMenu().fixedSize()
                .appHelp("智能配置的订阅会存入订阅库，多份配置共用一份地址")
            }
            if mode == .smart {
                VStack(alignment: .leading, spacing: 8) {
                    SheetLabel("分流方式")
                    GlassSegmented(options: SmartTemplate.allCases.map { ($0, $0.title, nil) }, selection: $template)
                    Text(L(template.detail)).font(DS.small).foregroundStyle(DS.ink2)
                }
                VStack(alignment: .leading, spacing: 6) {
                    point("square.stack.3d.up", "按地区生成策略组，只显示有节点的地区；高倍率节点不参与自动选择")
                    point("sparkles", "AI、Telegram、流媒体、Google 等服务各有一组，AI 默认不经香港")
                    point("arrow.triangle.2.circlepath", "模板改进时自动更新；你的修改保存在本机，也可以随时停止跟随")
                }
            }
            if let importFull {
                Button("从其他客户端导入完整配置…") { dismiss(); importFull() }.inlineLink()
                    .appHelp("沿用 Clash、Surge 等配置自带的策略组和规则")
            }
            SheetFooter(error: error, primary: busy ? "创建中…" : "创建配置",
                        enabled: !busy && !name.trimmingCharacters(in: .whitespaces).isEmpty && (mode == .custom || !addresses.isEmpty),
                        cancel: { dismiss() }, action: submit)
        }
        .padding(28).fittedSheet(width: 600).disabled(busy).interactiveDismissDisabled(busy)
        .onChange(of: mode) { error = nil }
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
                case .custom: try await core.createCustomProfile(name: name, address: addresses.first)
                }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
