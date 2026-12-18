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

/// "新建配置": the kind (the system's segmented control, what it means beside it), then the
/// same three questions for both — a name, where the rules come from, and which nodes the
/// profile draws on. Both kinds lay out the same rows, so switching kind changes words, never
/// the sheet's height.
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
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "doc.badge.plus", title: "新建配置",
                        detail: "配置决定流量如何分流，节点由所有配置共用")
            // One choice of two: the system's segmented control, as "添加节点" switches its ways,
            // with one line on what the chosen kind means (design-system.md 6.1, 6.8: no
            // hand-drawn choice cards).
            VStack(alignment: .leading, spacing: 8) {
                // Its own width, at the leading edge (in a fixed frame it sits centred).
                GlassSegmented(options: [(NewProfileMode.smart, L("智能配置"), nil), (.custom, L("自定义配置"), nil)], selection: $mode)
                    .fixedSize().frame(maxWidth: 240, alignment: .leading).accessibilityLabel(L("类型"))
                Text(L(mode == .smart ? "规则由 Sluice 托管，随模板自动更新" : "策略组、规则与 DNS 完全自定义"))
                    .font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.tail)
                    .contentTransition(.opacity)
            }
            FormSection("名称") {
                QuietTextField(text: $name, prompt: Text(L("例如 工作、旅行")).foregroundStyle(DS.inkFaint))
                    .textFieldStyle(.plain).font(DS.body)
                    .padding(.horizontal, 12).frame(height: 36)
                    .accessibilityLabel(L("配置名称"))
            }
            FormSection(mode == .smart ? "分流方式" : "规则起点", note: rulesNote) {
                if mode == .smart {
                    Picker(L("分流方式"), selection: $template) {
                        ForEach(SmartTemplate.allCases, id: \.self) { item in
                            VStack(alignment: .leading, spacing: 2) {
                                Label(L(item.title), systemImage: item.symbol)
                                Text(L(item.detail)).font(DS.footnote).foregroundStyle(DS.ink2)
                            }
                            .tag(item)
                        }
                    }
                    .pickerStyle(.radioGroup).labelsHidden().padding(12)
                    // The choices start at the card's left edge, not in its middle (VM 12-12).
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Picker(L("规则起点"), selection: $copyRules) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("空白"))
                            Text(L("仅含使用全部节点的“默认出口”，规则需自行添加"))
                                .font(DS.footnote).foregroundStyle(DS.ink2)
                        }.tag(false)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("复制 Sluice 规则"))
                            Text(L("复制为本地规则，不再随模板更新"))
                                .font(DS.footnote).foregroundStyle(DS.ink2)
                        }.tag(true)
                    }
                    .pickerStyle(.radioGroup).labelsHidden().padding(12)
                    // The choices start at the card's left edge, not in its middle (VM 12-12).
                    .frame(maxWidth: .infinity, alignment: .leading)
                    HStack {
                        Text(L("分流方式"))
                        CompactSegmented(options: SmartTemplate.allCases.map { ($0, L($0.title)) }, selection: $template)
                            .disabled(!copyRules)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.bottom, 12)
                }
            }

            if libraryEmpty {
                FormSection("订阅", note: "节点库为空，先添加一个订阅，之后可在“节点”页继续添加") {
                    QuietTextField(text: $subscription, prompt: Text(verbatim: "https://…").foregroundStyle(DS.inkFaint))
                        .textFieldStyle(.plain).font(DS.code)
                        .padding(.horizontal, 12).frame(height: 36)
                        .accessibilityLabel(L("订阅地址"))
                }
            } else {
                ProfileNodeScopeSection(choice: $scope)
            }
            SheetFooter(error: error, primary: busy ? "正在创建…" : "创建并使用", enabled: canCreate, cancel: { dismiss() }, action: submit)
        }
        // The shared sheet shell: the system's sheet surface and margin, and a window that follows
        // the content's height (a long subscription list scrolls instead of leaving the screen).
        .fittedSheet(width: 620)
        .disabled(busy).interactiveDismissDisabled(busy)
        .animation(DS.spring, value: mode)
        .onAppear { mode = initialMode }
        .task { if core.catalogNodes.isEmpty { await core.loadNodeCatalog() } }
    }

    private var rulesNote: String {
        mode == .smart ? "AI、流媒体、Telegram 等服务各有独立的策略组。可随时在配置菜单中取消托管，转为自定义配置"
            : "空白规则和复制的规则均属于此配置，可在“规则”和“策略”页编辑"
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
                    ? "之后添加的订阅和节点将自动加入"
                    : "所选订阅之后新增的节点将自动加入；单独选择的节点保持固定") {
            Picker(L("使用节点"), selection: $choice.everything) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("全部节点"))
                    // Says where the count is from: the profile's own [Proxy] nodes are not in
                    // it (“0 个订阅 · 1 个节点” read as this profile's total, VM 12-15).
                    Text(String(format: L("订阅与节点库：%lld 个订阅 · %lld 个节点"), sources.count,
                                catalog.count + library.nodes.count + library.chains.count))
                        .font(DS.footnote).foregroundStyle(DS.ink2)
                }.tag(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("指定订阅或节点"))
                    Text(choice.everything ? L("此配置仅使用其中部分节点")
                         : String(format: L("已选 %lld 个节点"), choice.count(catalog: catalog, library: library)))
                        .font(DS.footnote).foregroundStyle(DS.ink2)
                }.tag(false)
            }
            .pickerStyle(.radioGroup).labelsHidden().padding(12)
                    // The choices start at the card's left edge, not in its middle (VM 12-12).
                    .frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Button(extras > 0 ? String(format: L("单个节点（%lld）"), extras) : L("选择单个节点…")) {
                    choice.everything = false; picking = true
                }
                .glassButton()
                Spacer()
            }.padding(.horizontal, 12).padding(.bottom, 12)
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
            // uses a selection, is ticked for it. A push button, as System Settings' add rows.
            HStack(spacing: 12) {
                Button(L("添加订阅…")) { known = Set(sources); adding = true }.glassButton()
                Spacer(minLength: 8)
                Text("节点由所有配置共用").font(DS.footnote).foregroundStyle(DS.ink2)
            }
            .padding(.horizontal, 12).padding(.vertical, 4)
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
            SheetHeader(icon: "checklist", title: "选择节点", detail: "勾选的节点固定按服务器识别，节点改名后仍然有效")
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
        VStack(alignment: .leading, spacing: 8) {
            Text(L(title)).font(DS.captionStrong).foregroundStyle(DS.ink2).padding(.leading, 4)
            VStack(spacing: 0) { content }
                .environment(\.onCard, true)
                .background(DS.controlOnCard, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(DS.hairline, lineWidth: 0.75))
            if let note {
                Text(L(note)).font(DS.footnote).foregroundStyle(DS.ink2).padding(.leading, 4)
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

/// A tickable row nested under a choice (a subscription in "指定订阅"): the system's checkbox,
/// so focus, the keyboard, the disabled look and the inactive window are the system's (6.8).
struct CheckRow: View {
    let title: String
    let detail: String
    let checked: Bool
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Toggle(isOn: Binding(get: { checked }, set: { if $0 != checked { action() } })) {
                Text(subscriptionNodeLabel(title)).font(DS.body).lineLimit(1)
            }
            .toggleStyle(.checkbox)
            Spacer(minLength: 8)
            Text(detail).font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink2)
        }
        .padding(.leading, 32).padding(.trailing, 12).frame(height: 32)
        .disabled(!enabled)
    }
}

/// A small two-or-three way switch that sits at the end of a row.
struct CompactSegmented<T: Hashable>: View {
    let options: [(T, String)]
    @Binding var selection: T

    var body: some View {
        // The system's segmented control, as every other switch between views.
        Picker("", selection: $selection.animation(DS.spring)) {
            ForEach(options, id: \.0) { value, title in Text(title).tag(value) }
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize().neutralSegments()
    }
}
