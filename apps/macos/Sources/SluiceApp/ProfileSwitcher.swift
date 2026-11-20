import SwiftUI

enum ProfileSheetRequest { case create, importFull }

/// The top of the sidebar: which profile every page shows, where its groups and rules
/// come from, and the ways to switch, create and import profiles.
struct ProfileSwitcher: View {
    @EnvironmentObject var core: Core
    @ObservedObject var draft: ConfigDraft
    @Binding var pane: Pane?
    @State private var creating = false
    @State private var importing = false
    @State private var pendingSwitch: String?

    private var active: String { core.activeProfileName ?? core.profileNames.first ?? "" }
    private var kind: ProfileKind { core.profileKinds[active] ?? .custom }

    var body: some View {
        Menu {
            Section("切换配置") {
                ForEach(core.profileNames, id: \.self) { name in
                    Button { request(name) } label: {
                        if name == active { Label(name, systemImage: "checkmark") } else { Text(name) }
                    }
                    .disabled(name == active || !core.canChangeProfile)
                }
            }
            Divider()
            Button("新建配置…") { creating = true }
            Button("导入完整配置…") { importing = true }
            Button("管理配置…") { withAnimation(DS.spring) { pane = .profile } }
        } label: {
            HStack(spacing: 10) {
                IconTile(symbol: kind == .custom ? "doc.text" : "sparkles", size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(active).font(DS.labelStrong).lineLimit(1).foregroundStyle(DS.ink)
                    Text(subtitle).font(DS.caption).foregroundStyle(DS.ink2).lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(DS.ink3)
            }
            .padding(.horizontal, 10).frame(height: 44)
            .controlSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityLabel("当前配置：\(active)，\(subtitle)")
        .appHelp("当前配置决定各页面显示的订阅、策略组和规则，点击切换、新建或导入配置")
        .onChange(of: core.requestedProfileSheet) { _, request in
            guard let request else { return }
            core.requestedProfileSheet = nil
            if request == .create { creating = true } else { importing = true }
        }
        .sheet(isPresented: $creating) { NewProfileSheet(importFull: { importing = true }) }
        .sheet(isPresented: $importing) { IndependentProfileImportSheet() }
        .confirmationDialog("切换配置会放弃「配置文件」中未保存的修改", isPresented: Binding(
            get: { pendingSwitch != nil }, set: { if !$0 { pendingSwitch = nil } })) {
            if let name = pendingSwitch {
                Button("放弃修改并切换", role: .destructive) { pendingSwitch = nil; switchTo(name) }
            }
            Button("取消", role: .cancel) { pendingSwitch = nil }
        }
    }

    /// "智能配置 · 跟随模板", "跟随来源", "自定义".
    private var subtitle: String {
        switch kind {
        case .custom: L("自定义配置")
        case .smart: L("智能配置 · 跟随模板")
        case .managed: L("完整导入 · 跟随来源")
        }
    }

    private func request(_ name: String) {
        if draft.hasChanges { pendingSwitch = name } else { switchTo(name) }
    }

    private func switchTo(_ name: String) {
        Task {
            do {
                try await core.switchProfile(to: name)
                // The text editor follows the profile now shown everywhere else.
                draft.restore(core.readConfig())
                draft.path = core.configPath
            }
            catch { core.lastActionError = error.localizedDescription }
        }
    }
}
