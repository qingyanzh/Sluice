import SwiftUI

enum ProfileSheetRequest { case create }

/// A persistent, searchable switcher. It stays open during a switch and shows
/// failures in place; the active profile changes only after Core commits it.
struct ProfileSwitcher: View {
    @EnvironmentObject private var core: Core
    @ObservedObject var draft: ConfigDraft
    @Binding var pane: Pane?
    @State private var shown = false
    @State private var creating = false
    @State private var scoping: String?
    @State private var pendingSwitch: String?
    @State private var query = ""
    @State private var error: String?
    @State private var switching = false

    private var active: String { core.activeProfileName ?? core.profileNames.first ?? "" }
    private var kind: ProfileKind { core.profileKinds[active] ?? .custom }
    private var names: [String] { core.profileNames.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) } }

    var body: some View {
        Button { shown.toggle(); query = ""; core.refreshProfiles() } label: {
            HStack(spacing: 9) {
                Image(systemName: kind == .custom ? "slider.horizontal.3" : "sparkles")
                    .font(DS.labelStrong).foregroundStyle(DS.accent)
                    .frame(width: 28, height: 30)
                VStack(alignment: .leading, spacing: 3) {
                    Text(active.isEmpty ? L("选择配置") : active).font(DS.smallStrong).foregroundStyle(DS.ink)
                        .lineLimit(1).truncationMode(.middle)
                    Text(L(kind.label)).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1)
                }
                Spacer(minLength: 0)
                if core.switchingProfile != nil { ProgressView().controlSize(.mini) }
                else { Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(DS.ink3) }
            }.padding(.horizontal, 10).frame(height: 52)
                .background(DS.surface.opacity(0.7), in: RoundedRectangle(cornerRadius: DS.smallRadius))
                .overlay(RoundedRectangle(cornerRadius: DS.smallRadius).strokeBorder(DS.hairline, lineWidth: 0.75))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("当前配置：\(active)，\(kind.configLabel)")
        .appHelp("切换配置、选择使用的节点或新建配置")
        .solidPopover(isPresented: $shown) { panel }
        .sheet(isPresented: $creating) { NewProfileSheet(draft: draft) }
        .sheet(isPresented: Binding(get: { scoping != nil }, set: { if !$0 { scoping = nil } })) {
            if let scoping { NodeScopeSheet(profile: scoping) }
        }
        .onChange(of: core.requestedProfileSheet) { _, request in
            guard request != nil else { return }
            core.requestedProfileSheet = nil; shown = false; creating = true
        }
        .confirmationDialog("当前配置有未保存的修改", isPresented: Binding(
            get: { pendingSwitch != nil }, set: { if !$0 { pendingSwitch = nil } }), titleVisibility: .visible) {
            if let name = pendingSwitch {
                Button("保存并切换") { pendingSwitch = nil; switchTo(name, saving: true) }
                Button("放弃修改并切换", role: .destructive) { pendingSwitch = nil; switchTo(name) }
            }
            Button("取消", role: .cancel) { pendingSwitch = nil }
        } message: { Text("切换后会恢复目标配置的策略和节点选择") }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("切换配置").font(DS.heading)
                Spacer()
                Text("\(core.profileNames.count)").font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
            }.padding(16)
            if core.profileNames.count > 5 { SearchField(prompt: "搜索配置", text: $query, width: nil).padding(.horizontal, 12).padding(.bottom, 10) }
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(names, id: \.self) { name in
                        let on = name == active
                        let kind = core.profileKinds[name] ?? .custom
                        Button { if on { shown = false } else { request(name) } } label: {
                            HStack(spacing: 10) {
                                Image(systemName: kind == .custom ? "slider.horizontal.3" : "sparkles")
                                    .foregroundStyle(on ? DS.accent : DS.ink3).frame(width: 20)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(name).font(DS.smallStrong).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                                    Text(kind.configLabel).font(DS.caption).foregroundStyle(DS.ink3)
                                }
                                Spacer(minLength: 0)
                                if core.switchingProfile == name { ProgressView().controlSize(.small) }
                                else if on { Image(systemName: "checkmark").font(DS.smallStrong).foregroundStyle(DS.accent) }
                            }.padding(10).contentShape(Rectangle())
                                .rowHighlight(selected: on, in: RoundedRectangle(cornerRadius: DS.controlRadius))
                        }.buttonStyle(.plain).disabled(switching || !core.canChangeProfile || draft.busy)
                    }
                    if names.isEmpty { Text("没有匹配的配置").font(DS.small).foregroundStyle(DS.ink3).padding(18) }
                }.padding(.horizontal, 10).padding(.bottom, 10)
            }.frame(maxHeight: min(300, CGFloat(max(names.count, 1)) * 54 + 12))
            if case .smart = kind {
                Divider()
                Button { shown = false; scoping = active } label: {
                    HStack { Label("使用节点", systemImage: "checklist"); Spacer(); Image(systemName: "chevron.right") }
                        .font(DS.small).foregroundStyle(DS.ink2).padding(16).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(switching || !core.canChangeProfile)
            }
            if let error { ErrorText(raw: error).padding(.horizontal, 16).padding(.bottom, 12) }
            Divider()
            HStack(spacing: 8) {
                Button("管理配置") { shown = false; pane = .profile }.glassButton()
                Spacer()
                Button { shown = false; creating = true } label: { Label("新建配置", systemImage: "plus") }.glassButton(prominent: true)
                    .disabled(switching || !core.canChangeProfile || draft.busy)
            }.padding(12)
        }.frame(width: 320)
    }

    private func request(_ name: String) {
        if draft.hasChanges { pendingSwitch = name } else { switchTo(name) }
    }

    private func switchTo(_ name: String, saving: Bool = false) {
        guard !switching && !draft.busy else { return }
        switching = true; error = nil
        Task {
            defer { switching = false }
            do {
                if saving {
                    let submitted = draft.text
                    if let failure = await core.saveConfig(submitted, expected: draft.saved) { error = failure; return }
                    draft.saved = submitted
                    draft.changedOnDisk = false
                }
                try await core.switchProfile(to: name)
                draft.restore(core.readConfig()); draft.path = core.configPath
                shown = false
            } catch { self.error = error.localizedDescription; core.lastActionError = error.localizedDescription }
        }
    }
}

extension ProfileKind {
    var configLabel: String {
        switch self {
        case .custom: L("自定义 · 自行管理规则")
        case .smart: L("智能 · 规则自动更新")
        case .managed: L("需要迁移的配置")
        }
    }
}
