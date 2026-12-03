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
        self == .cn ? "国内网站与 Apple、Microsoft 下载直连，其余经代理" : "国内网站默认直连，其余经代理，可改用中国节点"
    }
    var symbol: String { self == .cn ? "map" : "globe.asia.australia" }
    /// Mainland China by region or by time zone (many there run an English system), otherwise elsewhere.
    static var suggested: SmartTemplate { suggested(region: Locale.current.region?.identifier, timeZone: TimeZone.current.identifier) }

    static func suggested(region: String?, timeZone: String) -> SmartTemplate {
        let mainlandZones: Set<String> = ["Asia/Shanghai", "Asia/Chongqing", "Asia/Chungking", "Asia/Harbin", "Asia/Urumqi", "PRC"]
        return region == "CN" || mainlandZones.contains(timeZone) ? .cn : .global
    }
}

/// "新建配置": two kinds side by side, then the same three questions for both — a name,
/// where the rules come from, and which nodes the profile draws on. Both kinds lay out the
/// same rows, so switching kind changes words, never the sheet's height.
struct NewProfileSheet: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    var initialMode = NewProfileMode.smart
    @State private var mode = NewProfileMode.smart
    @State private var name = ""
    @State private var template = SmartTemplate.suggested
    /// For a custom profile: start blank, or from a copy of Sluice's rules.
    @State private var copyRules = true
    @State private var scope = ProfileNodeChoice()
    @State private var subscription = ""
    @State private var busy = false
    @State private var error: String?

    private var library: NodeLibrary.Contents { NodeLibrary.contents(of: core.nodeLibrary.read()) }
    private var libraryEmpty: Bool { library.subscriptions.isEmpty && library.nodes.isEmpty && library.chains.isEmpty }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    private var canCreate: Bool {
        !busy && !trimmedName.isEmpty && core.canChangeProfile
            && (libraryEmpty ? !subscription.trimmingCharacters(in: .whitespaces).isEmpty || mode == .custom : scope.isValid)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                SheetHeader(icon: "doc.badge.plus", title: "新建配置",
                            detail: "配置决定流量如何分流，节点由所有配置共用")
                HStack(spacing: 12) {
                    ProfileKindCard(symbol: "sparkles", title: "智能配置", badge: "托管",
                                    detail: "规则由 Sluice 托管，随模板自动更新",
                                    selected: mode == .smart) { withAnimation(DS.spring) { mode = .smart } }
                    ProfileKindCard(symbol: "slider.horizontal.3", title: "自定义配置", badge: nil,
                                    detail: "策略组、规则与 DNS 完全自定义",
                                    selected: mode == .custom) { withAnimation(DS.spring) { mode = .custom } }
                }
                FormSection("名称") {
                    QuietTextField(text: $name, prompt: Text(L("例如 工作、旅行")))
                        .textFieldStyle(.plain).font(DS.label)
                        .padding(.horizontal, 12).frame(height: 36)
                        .accessibilityLabel(L("配置名称"))
                }
                FormSection(mode == .smart ? "分流方式" : "规则起点", note: rulesNote) {
                    if mode == .smart {
                        ForEach(SmartTemplate.allCases, id: \.self) { item in
                            RadioRow(symbol: item.symbol, title: item.title, detail: item.detail, selected: template == item) { template = item }
                            if item != SmartTemplate.allCases.last { FormDivider() }
                        }
                    } else {
                        RadioRow(symbol: "square.dashed", title: "空白", detail: "仅含使用全部节点的“默认出口”，规则自行添加",
                                 selected: !copyRules) { copyRules = false }
                        FormDivider()
                        RadioRow(symbol: "doc.on.doc", title: "复制 Sluice 规则", detail: "复制为本地规则，不再随模板更新",
                                 selected: copyRules) { copyRules = true } trailing: {
                            CompactSegmented(options: SmartTemplate.allCases.map { ($0, L($0.title)) }, selection: $template)
                                .disabled(!copyRules).opacity(copyRules ? 1 : 0.45)
                        }
                    }
                }
                if libraryEmpty {
                    FormSection("订阅", note: "节点库为空，请先添加一个订阅，之后可在“节点”页继续添加") {
                        QuietTextField(text: $subscription, prompt: Text(verbatim: "https://…"))
                            .textFieldStyle(.plain).font(DS.codeField)
                            .padding(.horizontal, 12).frame(height: 36)
                            .accessibilityLabel(L("订阅地址"))
                    }
                } else {
                    ProfileNodeScopeSection(choice: $scope)
                }
            }
            .padding(DS.sheetInset)
            Spacer(minLength: 0)
            SheetFooter(error: error, primary: busy ? "正在创建…" : "创建并使用", enabled: canCreate, cancel: { dismiss() }, action: submit)
                .padding(.horizontal, DS.sheetInset).padding(.bottom, DS.sheetInset)
        }
        .frame(width: 620)
        .fixedSize(horizontal: false, vertical: true)
        // The app's sheet tone, not the system's neutral sheet grey (which shows in dark mode).
        .background(DS.sheet.ignoresSafeArea())
        .environment(\.onCard, true)
        .disabled(busy).interactiveDismissDisabled(busy)
        .animation(DS.spring, value: mode)
        .onAppear { mode = initialMode }
        .task { if core.catalogNodes.isEmpty { await core.loadNodeCatalog() } }
    }

    private var rulesNote: String {
        mode == .smart ? "AI、流媒体、Telegram 等服务各有独立的策略组。可随时在配置菜单中取消托管，转为自定义配置"
            : "空白和复制的规则都属于这份配置，在“规则”和“策略”页编辑"
    }

    private func submit() {
        busy = true; error = nil
        let name = trimmedName
        let address = subscription.trimmingCharacters(in: .whitespaces)
        Task {
            defer { busy = false }
            do {
                try ProfileStore.validateName(name)
                let nodeScope = libraryEmpty ? nil : scope.scope(catalog: core.catalogNodes, library: library)
                switch mode {
                case .smart:
                    try await core.createSmartProfile(name: name, template: template, addresses: address.isEmpty ? [] : [address], scope: nodeScope)
                case .custom:
                    if !address.isEmpty, libraryEmpty {
                        let added = await core.addLibrarySubscription(name: "", url: address)
                        if let failure = added.error { throw APIError(message: failure) }
                    }
                    try await core.createCustomProfile(name: name, start: copyRules ? .sluiceRules(template) : .blank, scope: nodeScope)
                }
                if core.activeProfileName != name { try await core.switchProfile(to: name) }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

// MARK: - Which nodes a profile draws on

/// The nodes a profile uses: every node, or chosen subscriptions (whole, so their new nodes
/// join) plus single nodes picked one by one.
struct ProfileNodeChoice: Equatable {
    var everything = true
    var subscriptions: Set<String> = []
    var nodes: Set<String> = []

    var isValid: Bool { everything || !subscriptions.isEmpty || !nodes.isEmpty }

    init() {}

    init(_ scope: NodeScope?, catalog: [SubscriptionNode]) {
        guard let scope else { return }
        everything = false
        subscriptions = Set(scope.subscriptions)
        nodes = scope.picked(in: catalog)
    }

    /// The `[Node Scope]` for this choice; nil is every node.
    func scope(catalog: [SubscriptionNode], library: NodeLibrary.Contents) -> NodeScope? {
        guard !everything else { return nil }
        let order = ProfileNodeChoice.sources(catalog: catalog)
        let whole = order.filter(subscriptions.contains)
        return NodeScope.from(subscriptions: whole, picked: nodes, catalog: catalog)
    }

    /// Subscriptions in the order the catalog lists them.
    static func sources(catalog: [SubscriptionNode]) -> [String] {
        var seen = Set<String>()
        return catalog.map(\.source).filter { seen.insert($0).inserted }
    }

    /// How many nodes this choice reaches.
    func count(catalog: [SubscriptionNode], library: NodeLibrary.Contents) -> Int {
        if everything { return catalog.count + library.nodes.count + library.chains.count }
        let whole = catalog.filter { subscriptions.contains($0.source) }.count
        return whole + nodes.filter { id in !catalog.contains { $0.id == id && subscriptions.contains($0.source) } }.count
    }
}

/// "使用节点" in a profile form: every node, or chosen subscriptions — each a row with its
/// node count — and single nodes picked in a list. The rows are always there (dimmed while
/// every node is used), so choosing never makes the form jump.
struct ProfileNodeScopeSection: View {
    @Environment(Core.self) var core
    @Binding var choice: ProfileNodeChoice
    @State private var picking = false
    @State private var adding = false
    @State private var known: Set<String> = []

    private var library: NodeLibrary.Contents { NodeLibrary.contents(of: core.nodeLibrary.read()) }

    var body: some View {
        let catalog = core.catalogNodes
        let sources = ProfileNodeChoice.sources(catalog: catalog)
        let extras = choice.nodes.filter { id in !catalog.contains { $0.id == id && choice.subscriptions.contains($0.source) } }.count
        FormSection("使用节点", note: choice.everything
                    ? "以后添加的订阅和节点会自动加入"
                    : "所选订阅日后新增的节点会自动加入，单独挑选的节点则不会") {
            RadioRow(symbol: "square.grid.3x3", title: "全部节点",
                     detail: String(format: L("%lld 个订阅 · %lld 个节点"), sources.count, choice.count(catalog: catalog, library: library) as Int),
                     selected: choice.everything) { choice.everything = true }
            FormDivider()
            RadioRow(symbol: "checklist", title: "指定订阅或节点",
                     detail: choice.everything ? L("只让这份配置用其中一部分")
                        : String(format: L("已选 %lld 个节点"), choice.count(catalog: catalog, library: library) as Int),
                     selected: !choice.everything) { choice.everything = false } trailing: {
                Button(extras > 0 ? String(format: L("单个节点（%lld）"), extras) : L("挑选单个节点…")) { choice.everything = false; picking = true }
                    .buttonStyle(.plain).font(DS.captionStrong).foregroundStyle(DS.accent)
            }
            ForEach(sources, id: \.self) { source in
                FormDivider(inset: 52)
                let count = catalog.filter { $0.source == source }.count
                CheckRow(title: source, detail: String(format: L("%lld 个节点"), count),
                         checked: choice.subscriptions.contains(source), enabled: !choice.everything) {
                    if choice.subscriptions.contains(source) { choice.subscriptions.remove(source) } else { choice.subscriptions.insert(source) }
                }
            }
            FormDivider()
            // A subscription added here goes to the shared node library and, when this profile
            // uses a selection, is ticked for it.
            Button { known = Set(sources); adding = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "plus.circle.fill").font(.system(size: 15)).foregroundStyle(DS.accent).frame(width: 26)
                    Text("添加订阅…").font(DS.label).foregroundStyle(DS.accent)
                    Spacer(minLength: 8)
                    Text("节点由所有配置共用").font(DS.caption).foregroundStyle(DS.ink3)
                }
                .padding(.horizontal, 12).frame(height: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .sheet(isPresented: $picking) { SingleNodePicker(choice: $choice, library: library) }
        .sheet(isPresented: $adding, onDismiss: adopt) { AddSubscriptionSheet() }
    }

    private func adopt() {
        Task {
            await core.loadNodeCatalog(force: true)
            let added = Set(ProfileNodeChoice.sources(catalog: core.catalogNodes)).subtracting(known)
            if !choice.everything { choice.subscriptions.formUnion(added) }
        }
    }
}

/// Single nodes for a profile, grouped by subscription, with manual nodes and chains.
private struct SingleNodePicker: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    @Binding var choice: ProfileNodeChoice
    let library: NodeLibrary.Contents
    @State private var picked: Set<String> = []
    @State private var whole: [String] = []

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(icon: "checklist", title: "挑选节点", detail: "勾选的节点固定按服务器识别，节点改名后仍然有效")
                .frame(maxWidth: .infinity, alignment: .leading).padding(DS.sheetInset)
            NodeChecklist(catalog: catalog, selected: $picked, prompt: "搜索节点")
            SheetFooter(error: nil, primary: "完成", enabled: true, cancel: { dismiss() }) {
                choice.nodes = picked
                dismiss()
            }.padding(DS.sheetInset)
        }
        .resizableSheet(width: 560, minWidth: 480, minHeight: 480, idealHeight: 620, inset: false)
        .onAppear { picked = choice.nodes }
    }

    private var catalog: NodeCatalog {
        var groups: [NodeCatalog.Group] = ProfileNodeChoice.sources(catalog: core.catalogNodes).map { source in
            NodeCatalog.Group(name: source, type: L("订阅"), nodes: core.catalogNodes.filter { $0.source == source }.map(\.id))
        }
        if !library.nodes.isEmpty { groups.append(NodeCatalog.Group(name: L("手动添加"), type: L("节点"), nodes: library.nodes.map(\.name))) }
        if !library.chains.isEmpty { groups.append(NodeCatalog.Group(name: L("链路"), type: L("链路"), nodes: library.chains.map(\.name))) }
        return NodeCatalog(groups: groups)
    }
}

// MARK: - Form parts (grouped, like System Settings)

/// A titled group of rows on one white card, with an optional note under it.
struct FormSection<Content: View>: View {
    let title: String
    var note: String?
    @ViewBuilder var content: Content

    init(_ title: String, note: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title; self.note = note; self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(L(title)).font(DS.captionStrong).foregroundStyle(DS.ink2).padding(.leading, 4)
            VStack(spacing: 0) { content }
                .environment(\.onCard, true)
                .background(DS.controlOnCard, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(DS.hairline, lineWidth: 0.75))
            if let note {
                Text(L(note)).font(DS.caption).foregroundStyle(DS.ink3).padding(.leading, 4)
                    .lineLimit(1).truncationMode(.tail)
                    .contentTransition(.opacity)
            }
        }
    }
}

struct FormDivider: View {
    var inset: CGFloat = 14
    var body: some View { Rectangle().fill(DS.hairline).frame(height: 0.5).padding(.leading, inset) }
}

/// A choice in a form: a coloured symbol, a title and a line of detail; a check on the
/// trailing edge when it is the one chosen.
struct RadioRow<Trailing: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let symbol: String
    let title: String
    let detail: String
    let selected: Bool
    let action: () -> Void
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            Button(action: { withAnimation(DS.spring) { action() } }) {
                HStack(spacing: 12) {
                    if (colorScheme == .dark) {
                        ThemedGlyph(symbol: symbol, size: 28)
                    } else {
                        Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                            .foregroundStyle(selected ? DS.accent : DS.ink3).frame(width: 24)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L(title)).font(DS.labelStrong).foregroundStyle(DS.ink)
                        Text(L(detail)).font(DS.caption).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.tail)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            trailing
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 15)).foregroundStyle(selected ? DS.accent : DS.ink3.opacity(0.6))
                .contentTransition(.symbolEffect(.replace))
                .onTapGesture { withAnimation(DS.spring) { action() } }
        }
        .padding(.horizontal, 12).frame(height: 46)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

extension RadioRow where Trailing == EmptyView {
    init(symbol: String, title: String, detail: String, selected: Bool, action: @escaping () -> Void) {
        self.init(symbol: symbol, title: title, detail: detail, selected: selected, action: action) { EmptyView() }
    }
}

/// A tickable row nested under a choice (a subscription in "指定订阅").
struct CheckRow: View {
    let title: String
    let detail: String
    let checked: Bool
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 13)).foregroundStyle(checked && enabled ? DS.accent : DS.ink3)
                Text(subscriptionNodeLabel(title)).font(DS.label).foregroundStyle(DS.ink).lineLimit(1)
                Spacer(minLength: 8)
                Text(detail).font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
            }
            .padding(.leading, 52).padding(.trailing, 12).frame(height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.45)
    }
}

/// One of the two profile kinds: symbol, name, a badge and one line on what it is for.
struct ProfileKindCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let symbol: String
    let title: String
    let badge: String?
    let detail: String
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false
    /// Chosen, in Aurora: drawn on its gradient.
    private var lit: Bool { false }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.smallRadius + 2, style: .continuous)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: symbol).font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(lit ? Color.white : selected ? DS.accent : DS.ink2)
                    Text(L(title)).font(DS.heading).foregroundStyle(lit ? Color.white : DS.ink)
                    if let badge {
                        Text(L(badge)).font(DS.micro).foregroundStyle(lit ? Color.white : DS.accent)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background((lit ? Color.white.opacity(0.2) : DS.accent.opacity(0.10)), in: Capsule())
                    }
                    Spacer(minLength: 0)
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 14)).foregroundStyle(lit ? Color.white : selected ? DS.accent : DS.ink3.opacity(0.5))
                        .contentTransition(.symbolEffect(.replace))
                }
                Text(L(detail)).font(DS.caption).foregroundStyle(lit ? Color.white.opacity(0.8) : DS.ink2).lineLimit(1)
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .modifier(KindCardFill(selected: selected, tone: symbol == "sparkles" ? .violet : .blue, shape: shape))
            .overlay(shape.strokeBorder(selected ? DS.accent.opacity(0.85) : (hovered ? DS.fieldHoverStroke : DS.hairline),
                                        lineWidth: selected ? 1.5 : 0.75))
            .shadow(color: .black.opacity(selected ? 0.06 : 0.02), radius: selected ? 6 : 2, y: selected ? 2 : 1)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(DS.highlight, value: hovered)
        .animation(DS.highlight, value: selected)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// A small two-or-three way switch that sits at the end of a row.
struct CompactSegmented<T: Hashable>: View {
    let options: [(T, String)]
    @Binding var selection: T

    var body: some View {
        if #available(macOS 26, *) {
            // The system's segmented control, as every other switch between views.
            Picker("", selection: $selection.animation(DS.spring)) {
                ForEach(options, id: \.0) { value, title in Text(title).tag(value) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
        } else {
            legacy
        }
    }

    private var legacy: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, title in
                let on = value == selection
                Button { withAnimation(DS.spring) { selection = value } } label: {
                    Text(title).font(on ? DS.captionStrong : DS.caption)
                        .foregroundStyle(on ? DS.ink : DS.ink2)
                        .padding(.horizontal, 10).frame(height: 24)
                        .background {
                            if on {
                                RoundedRectangle(cornerRadius: DS.tagRadius, style: .continuous).fill(DS.selectionOnCard)
                                    .overlay(RoundedRectangle(cornerRadius: DS.tagRadius, style: .continuous).strokeBorder(DS.hairline, lineWidth: 0.5))
                                    .shadow(color: .black.opacity(0.10), radius: 1.5, y: 0.5)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .overlay(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous).strokeBorder(DS.hairline, lineWidth: 0.75))
    }
}

/// The kind card's fill: the control white (Clear), or, in Aurora, the kind's gradient once chosen.
private struct KindCardFill: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let selected: Bool
    let tone: HeroTone
    let shape: RoundedRectangle
    func body(content: Content) -> some View {
        if (colorScheme == .dark) && selected {
            content
                .background(DS.selectionOnCard, in: shape)
                .overlay(shape.strokeBorder(DS.accent.opacity(0.6), lineWidth: 1))
        } else {
            content.background(DS.controlOnCard, in: shape)
        }
    }
}
