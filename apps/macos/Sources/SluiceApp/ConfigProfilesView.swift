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

struct ConfigProfileList: View {
    @EnvironmentObject var core: Core
    let busy: Bool
    let switchProfile: (String) -> Void
    let edit: (ProfileEdit) -> Void
    let delete: (String) -> Void
    var detach: (String) -> Void = { _ in }
    @State private var scoping: String?
    @State private var converting: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            AdaptiveToolbar {
                Text("本地配置").font(DS.heading)
                Spacer()
                Button { core.refreshProfiles() } label: {
                    Label("刷新配置列表", systemImage: "arrow.clockwise").font(DS.label)
                }
                .buttonStyle(.plain).foregroundStyle(DS.ink2)
                .disabled(busy).adaptiveAction("刷新配置列表", help: "重新读取磁盘上的本地配置列表")
            }
            ScrollView {
                VStack(spacing: 4) {
                    if core.profileNames.isEmpty {
                        Text("没有可用的本地配置，请检查配置文件夹后刷新列表")
                            .font(DS.small).foregroundStyle(DS.ink2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(core.profileNames, id: \.self) { name in
                        let active = name == core.activeProfileName
                        HStack(spacing: 6) {
                            Button { switchProfile(name) } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: active ? "checkmark.circle.fill" : "doc.text")
                                        .foregroundStyle(active ? DS.accent : DS.ink3)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(name).font((active ? DS.labelStrong : DS.label))
                                            .lineLimit(2)
                                        let kind = core.profileKinds[name] ?? .custom
                                        if active || kind != .custom {
                                            Text([active ? "当前使用" : nil, kind != .custom ? kind.label : nil].compactMap { $0 }.joined(separator: " · "))
                                                .font(DS.caption).foregroundStyle(active ? DS.accent : DS.ink2)
                                        }
                                        if let reason = core.migrationReport?.needsAttention[name] {
                                            Text("需要处理").font(DS.caption).foregroundStyle(DS.warn).appHelp(reason)
                                        } else if let notes = core.migrationReport?.notes[name], !notes.isEmpty {
                                            Text("迁移后请检查").font(DS.caption).foregroundStyle(DS.warn).appHelp(notes.joined(separator: "\n"))
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(busy || !core.canChangeProfile)
                            .accessibilityLabel("\(name)\(active ? "，当前使用" : "，切换配置")")
                            Menu {
                                Button("复制…") { edit(.duplicate(name)) }
                                Button("重命名…") { edit(.rename(name)) }
                                    .disabled(active && !core.canChangeProfile)
                                switch core.profileKinds[name] ?? .custom {
                                case .custom: EmptyView()
                                case .smart where core.migrationReport?.needsAttention[name] != nil, .managed where core.migrationReport?.needsAttention[name] != nil:
                                    Button("只保留本地组和规则…") { converting = name }.disabled(active && !core.canChangeProfile)
                                case .smart:
                                    Button("节点范围…") { scoping = name }.disabled(active && !core.canChangeProfile)
                                    Button("取消托管…") { detach(name) }.disabled(active && !core.canChangeProfile)
                                case .managed: Button("停止跟随来源…") { detach(name) }.disabled(active && !core.canChangeProfile)
                                }
                                Divider()
                                Button("删除…", role: .destructive) { delete(name) }.disabled(active)
                            } label: {
                                Image(systemName: "ellipsis")
                            }
                            .roundMenu()
                            .actionHelp("配置操作", detail: "复制、重命名或删除本地配置")
                            .disabled(busy)
                            .accessibilityLabel("\(name) 的操作")
                        }
                        .padding(.horizontal, 10).padding(.vertical, 12)
                        .rowHighlight(selected: active, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                    }
                }
            }.scrollBarRoom()
            // One short line, with the detail on hover, instead of a paragraph in a narrow column.
            Divider().opacity(0.6)
            Label("点击切换配置", systemImage: "info.circle")
                .font(DS.caption).foregroundStyle(DS.ink3)
                .appHelp(L("文件夹中的 .conf 配置会自动加入列表，切换时恢复该配置的节点选择，监听地址或增强模式变化时会重启；节点在节点库里，所有配置共用"))
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .card()
        .frame(maxWidth: .infinity)
        .sheet(isPresented: Binding(get: { scoping != nil }, set: { if !$0 { scoping = nil } })) {
            if let scoping { NodeScopeSheet(profile: scoping) }
        }
        .confirmationDialog(String(format: L("把「%@」转为自定义配置？"), converting ?? ""), isPresented: Binding(get: { converting != nil }, set: { if !$0 { converting = nil } }), titleVisibility: .visible) {
            if let name = converting {
                Button("只保留本地组和规则") {
                    converting = nil
                    Task { if let error = await core.convertKeepingLocalRules(name) { core.lastActionError = error } }
                }
            }
            Button("取消", role: .cancel) { converting = nil }
        } message: {
            Text("来源里的策略组和规则不再使用，只保留这份配置里已经写好的组和规则；节点移进节点库。可以改用智能配置，或在策略页补齐规则")
        }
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
        .padding(28).fittedSheet(width: 460)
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
