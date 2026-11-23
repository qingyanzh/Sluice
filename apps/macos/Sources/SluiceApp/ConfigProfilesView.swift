import SwiftUI

enum ProfileEdit: Identifiable {
    case duplicate(String), rename(String)

    var id: String {
        switch self {
        case .duplicate(let name): "duplicate:\(name)"
        case .rename(let name): "rename:\(name)"
        }
    }

    var title: String {
        switch self {
        case .duplicate: "复制配置"
        case .rename: "重命名配置"
        }
    }

    var initialName: String {
        switch self {
        case .duplicate(let name): "\(name) 副本"
        case .rename(let name): name
        }
    }
}

struct ProfileOverview: View {
    @EnvironmentObject private var core: Core
    let busy: Bool
    let switchProfile: (String) -> Void
    let edit: (ProfileEdit) -> Void
    let delete: (String) -> Void
    let detach: (String) -> Void
    let openEditor: () -> Void
    @State private var filter = ""
    @State private var scoping: String?
    @State private var converting: String?

    private var active: String { core.activeProfileName ?? "" }
    private var kind: ProfileKind { core.profileKinds[active] ?? .custom }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.sectionGap) {
                currentProfile
                HStack {
                    Text("全部配置").font(DS.heading)
                    Spacer()
                    SearchField(prompt: "搜索配置", text: $filter, width: 220)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: DS.gap)], spacing: DS.gap) {
                    ForEach(core.profileNames.filter { filter.isEmpty || $0.localizedCaseInsensitiveContains(filter) }, id: \.self) { name in
                        profileCard(name)
                    }
                }
                if core.profileNames.filter({ filter.isEmpty || $0.localizedCaseInsensitiveContains(filter) }).isEmpty {
                    EmptyState(icon: "doc.text.magnifyingglass", title: "没有匹配的配置", detail: "试试其他名称", action: ("清除搜索", { filter = "" }))
                }
                Text("订阅和节点在所有配置间共享，每份配置决定如何分流").font(DS.caption).foregroundStyle(DS.ink3)
            }.padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter).pageScrollContent()
        }
        .sheet(isPresented: Binding(get: { scoping != nil }, set: { if !$0 { scoping = nil } })) {
            if let scoping { NodeScopeSheet(profile: scoping) }
        }
        .confirmationDialog("只保留本地组和规则？", isPresented: Binding(get: { converting != nil }, set: { if !$0 { converting = nil } }), titleVisibility: .visible) {
            if let name = converting {
                Button("转为自定义配置") {
                    converting = nil
                    Task { if let error = await core.convertKeepingLocalRules(name) { core.lastActionError = error } }
                }
            }
            Button("取消", role: .cancel) { converting = nil }
        } message: { Text("移除来源提供的策略组和规则，保留本地内容；之后可在策略页补齐分流设置") }
    }

    private var currentProfile: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 12) {
                IconTile(symbol: kind == .custom ? "slider.horizontal.3" : "sparkles", on: true, size: 34)
                VStack(alignment: .leading, spacing: 6) {
                    Text("当前使用").font(DS.caption).foregroundStyle(DS.ink3)
                    Text(active).font(DS.display).lineLimit(1).truncationMode(.middle)
                    Text(kind.configLabel).font(DS.small).foregroundStyle(DS.ink2)
                }
                Spacer(minLength: 0)
                StatusBadge(text: core.state == .running ? L("已应用") : L("已选择"), tone: DS.accent)
            }
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { profileActions }
                VStack(alignment: .leading, spacing: 8) { profileActions }
            }
        }.card()
    }

    @ViewBuilder private var profileActions: some View {
        if case .smart = kind {
            Button { scoping = active } label: { Label("使用节点", systemImage: "checklist") }.glassButton()
        }
        Button { core.requestedPane = .policy } label: { Label("编辑策略", systemImage: "signpost.right") }.glassButton()
        Button { core.requestedPane = .rule } label: { Label("查看规则", systemImage: "line.3.horizontal.decrease.circle") }.glassButton()
        Button(action: openEditor) { Label("编辑配置文件", systemImage: "curlybraces") }.glassButton()
    }

    private func profileCard(_ name: String) -> some View {
        let on = name == active
        let kind = core.profileKinds[name] ?? .custom
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: kind == .custom ? "doc.text" : "sparkles").font(DS.heading).foregroundStyle(on ? DS.accent : DS.ink3)
                VStack(alignment: .leading, spacing: 5) {
                    Text(name).font(DS.labelStrong).lineLimit(1).truncationMode(.middle)
                    Text(kind.configLabel).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1)
                }
                Spacer(minLength: 0)
                Menu {
                    Button("复制…") { edit(.duplicate(name)) }
                    Button("重命名…") { edit(.rename(name)) }
                    if kind != .custom, core.migrationReport?.needsAttention[name] != nil {
                        Button("只保留本地组和规则…") { converting = name }
                    }
                    if case .smart = kind {
                        Button("使用节点…") { scoping = name }
                        Button("转为自定义配置…") { detach(name) }
                    } else if case .managed = kind {
                        Button("停止跟随来源…") { detach(name) }
                    }
                    Divider()
                    Button("删除…", role: .destructive) { delete(name) }.disabled(on)
                } label: { Image(systemName: "ellipsis") }.roundMenu().disabled(busy || !core.canChangeProfile)
                    .accessibilityLabel("\(name) 的操作")
            }
            if let reason = core.migrationReport?.needsAttention[name] {
                Label("需要处理", systemImage: "exclamationmark.circle").font(DS.caption).foregroundStyle(DS.warn).appHelp(reason)
            }
            HStack {
                if on { Label("当前使用", systemImage: "checkmark.circle.fill").font(DS.captionStrong).foregroundStyle(DS.accent) }
                Spacer()
                if core.switchingProfile == name { ProgressView().controlSize(.small) }
                else if !on { Button("使用配置") { switchProfile(name) }.tintedButton().disabled(busy || !core.canChangeProfile) }
            }.frame(height: DS.compactControlHeight)
        }
        .padding(DS.cardPadding).frame(maxWidth: .infinity, alignment: .leading).glass(highlighted: on)
    }
}

struct ProfileNameSheet: View {
    let action: ProfileEdit
    let submit: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var error: String?
    @State private var busy = false
    @FocusState private var focused: Bool

    init(action: ProfileEdit, submit: @escaping (String) async throws -> Void) {
        self.action = action
        self.submit = submit
        _name = State(initialValue: action.initialName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "doc.text", title: action.title,
                        detail: "配置保存在本地 profiles 文件夹中，文件扩展名 .conf 会自动添加")
            SheetField(label: "配置名称", prompt: "例如 工作、家庭", text: $name)
                .focused($focused).disabled(busy)
                .onSubmit(save)
            SheetFooter(error: error, primary: "保存", enabled: !name.isEmpty && !busy,
                        cancel: { dismiss() }, action: save)
        }
        .padding(DS.sheetInset).fittedSheet(width: 460)
        .onAppear { focused = true }
    }

    private func save() {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await submit(name)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
