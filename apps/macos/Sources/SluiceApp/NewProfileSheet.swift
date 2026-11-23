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
    @EnvironmentObject private var core: Core
    @Environment(\.dismiss) private var dismiss
    var draft: ConfigDraft? = nil
    @State private var mode = NewProfileMode.custom
    @State private var name = ""
    @State private var template = SmartTemplate.suggested
    @State private var startFromRules = true
    @State private var selection = ProfileNodeSelection()
    @State private var step = 0
    @State private var busy = false
    @State private var error: String?
    @State private var addingSubscription = false
    @State private var libraryRevision = 0
    @State private var useAfterCreating = true
    @State private var confirmDiscard = false
    @State private var createdName: String?

    init(draft: ConfigDraft? = nil, mode: NewProfileMode = .custom) {
        self.draft = draft
        _mode = State(initialValue: mode)
    }

    private var hasSources: Bool {
        let library = NodeLibrary.contents(of: core.nodeLibrary.read())
        return !library.subscriptions.isEmpty || !library.nodes.isEmpty || !library.chains.isEmpty || !core.catalogNodes.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                SheetHeader(icon: "doc.badge.plus", title: "新建配置", detail: "选择分流方式与使用的节点")
                HStack(spacing: 12) {
                    stepLabel(0, title: "配置方式")
                    Rectangle().fill(DS.hairline).frame(height: 1)
                    stepLabel(1, title: "使用节点")
                }
            }.padding(DS.sheetInset)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if step == 0 { setup } else { nodes }
                }.padding(DS.sheetInset).frame(maxWidth: .infinity, alignment: .leading)
            }.sharpScrollEdges()
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                if let error { ErrorText(raw: error) }
                HStack(spacing: 8) {
                    if step > 0 {
                        Button("上一步") { step = 0; error = nil }.glassButton().disabled(busy || createdName != nil)
                    }
                    Spacer()
                    Button("取消") { dismiss() }.glassButton().keyboardShortcut(.cancelAction).disabled(busy)
                    Button(primaryTitle, action: advance).glassButton(prominent: true).keyboardShortcut(.defaultAction)
                        .disabled(busy || !core.canChangeProfile || (step == 0 ? name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : !selection.isValid || (mode == .smart && !hasSources)))
                }
            }.padding(DS.sheetInset)
        }
        .resizableSheet(width: 660, minWidth: 560, minHeight: 520, idealHeight: 660)
        .interactiveDismissDisabled(busy)
        .sheet(isPresented: $addingSubscription, onDismiss: {
            libraryRevision += 1
            Task { await core.loadNodeCatalog() }
        }) { AddSubscriptionSheet() }
        .confirmationDialog("当前配置有未保存的修改", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("仅创建，保留当前修改") { useAfterCreating = false; submit() }
            Button("放弃修改并创建使用", role: .destructive) { submit() }
            Button("取消", role: .cancel) {}
        } message: { Text("创建后切换配置会放弃当前编辑器中的草稿") }
        .task { if core.catalogNodes.isEmpty { await core.loadNodeCatalog() } }
    }

    private var primaryTitle: String {
        if busy { return L(createdName == nil ? "创建中…" : "切换中…") }
        if step == 0 { return L("下一步：选择节点") }
        if createdName != nil { return L("使用此配置") }
        return L(useAfterCreating ? "创建并使用" : "创建配置")
    }

    private func stepLabel(_ number: Int, title: String) -> some View {
        HStack(spacing: 7) {
            Text("\(number + 1)").font(DS.captionStrong).frame(width: 22, height: 22)
                .foregroundStyle(step >= number ? DS.accent : DS.ink3)
                .background(step >= number ? DS.accentWash : DS.well, in: Circle())
            Text(L(title)).font(DS.smallStrong).foregroundStyle(step == number ? DS.ink : DS.ink3)
        }.fixedSize()
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 20) {
            SheetField(label: "配置名称", prompt: "例如 日常、工作、旅行", text: $name)
            VStack(alignment: .leading, spacing: 8) {
                SheetLabel("配置方式")
                HStack(alignment: .top, spacing: 10) {
                    modeChoice(.custom, title: "自定义配置", detail: "自己管理策略、规则与 DNS", icon: "slider.horizontal.3")
                    modeChoice(.smart, title: "智能配置", detail: "Sluice 自动维护分流规则", icon: "sparkles")
                }
            }
            if mode == .custom {
                VStack(alignment: .leading, spacing: 10) {
                    SheetLabel("初始规则")
                    GlassSegmented(options: [(true, "从推荐规则开始", nil), (false, "空白配置", nil)], selection: $startFromRules)
                    Text(startFromRules ? L("复制推荐的策略组和规则，创建后可自由编辑") : L("从一个默认出口开始，之后自行添加策略组和规则"))
                        .font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                }
            }
            if mode == .smart || startFromRules {
                VStack(alignment: .leading, spacing: 10) {
                    SheetLabel("使用地区")
                    GlassSegmented(options: SmartTemplate.allCases.map { ($0, $0.title, nil) }, selection: $template)
                    Text(L(template.detail)).font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                }
            }
            if mode == .smart {
                Label("规则自动更新，节点由你选择；随时可转为自定义配置", systemImage: "arrow.triangle.2.circlepath")
                    .font(DS.caption).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func modeChoice(_ value: NewProfileMode, title: String, detail: String, icon: String) -> some View {
        Button { withAnimation(DS.spring) { mode = value; error = nil } } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: icon).foregroundStyle(mode == value ? DS.accent : DS.ink2)
                    Spacer()
                    Image(systemName: mode == value ? "checkmark.circle.fill" : "circle").foregroundStyle(mode == value ? DS.accent : DS.ink3)
                }
                Text(L(title)).font(DS.labelStrong).foregroundStyle(DS.ink)
                Text(L(detail)).font(DS.caption).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            }.padding(16).frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
                .rowHighlight(selected: mode == value, in: RoundedRectangle(cornerRadius: DS.smallRadius))
                .background(DS.surface, in: RoundedRectangle(cornerRadius: DS.smallRadius))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(mode == value ? .isSelected : [])
    }

    private var nodes: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 8) {
                Text(name).font(DS.heading).lineLimit(1).truncationMode(.middle)
                StatusBadge(text: L(mode == .smart ? "智能配置" : "自定义配置"), tone: DS.accent)
                Spacer(minLength: 0)
            }
            ProfileNodePicker(selection: $selection, revision: libraryRevision, addSubscription: { addingSubscription = true })
                .disabled(createdName != nil || busy)
            if createdName != nil {
                Text("配置已创建，可重试切换或关闭此窗口").font(DS.small).foregroundStyle(DS.ink2)
            }
            if mode == .custom && !hasSources {
                Text("也可以先创建配置，稍后在“节点”页添加订阅或节点").font(DS.caption).foregroundStyle(DS.ink3)
            }
            Toggle("创建后立即使用", isOn: $useAfterCreating).toggleStyle(.switch).controlSize(.small)
                .disabled(busy || createdName != nil)
            Text(mode == .smart ? L("之后可在配置菜单的“使用节点”中调整") : L("所选节点供此配置的策略组使用，可在“策略”页继续调整"))
                .font(DS.caption).foregroundStyle(DS.ink3)
        }
    }

    private func advance() {
        error = nil
        if step == 0 {
            do {
                try ProfileStore.validateName(name.trimmingCharacters(in: .whitespacesAndNewlines))
                try core.profiles().validateAvailableName(name.trimmingCharacters(in: .whitespacesAndNewlines))
                step = 1
            } catch { self.error = error.localizedDescription }
        } else if useAfterCreating && draft?.hasChanges == true { confirmDiscard = true }
        else { submit() }
    }

    private func submit() {
        guard !busy else { return }
        busy = true; error = nil
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = selection.scope(catalog: core.catalogNodes)
        Task {
            defer { busy = false }
            do {
                if createdName == nil {
                    if mode == .smart { try await core.createSmartProfile(name: name, template: template, addresses: [], scope: scope) }
                    else { try await core.createCustomProfile(name: name, start: startFromRules ? .sluiceRules(template) : .blank, scope: scope) }
                    createdName = name
                }
                if useAfterCreating {
                    try await core.switchProfile(to: name)
                    draft?.restore(core.readConfig())
                    draft?.path = core.configPath
                }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
