import SwiftUI

enum ProfileSheetRequest { case create, createCustom }

extension ProfileKind {
    /// The symbol a profile of this kind wears everywhere it is listed.
    var symbol: String {
        switch self {
        case .custom: "slider.horizontal.3"
        case .smart: "sparkles"
        case .managed: "arrow.triangle.2.circlepath"
        }
    }

    /// The kind in one word, after the running state in the sidebar's profile row.
    var shortTitle: String {
        switch self {
        case .custom: L("自定义")
        case .smart: L("智能")
        case .managed: L("完整导入")
        }
    }

    var caption: String {
        switch self {
        case .custom: L("自定义配置")
        case .smart: L("智能 · 自动更新")
        case .managed: L("完整导入 · 跟随来源")
        }
    }
}

/// A profile's badge: its kind's symbol, white on the accent, like an app's own icon.
struct ProfileBadge: View {
    let kind: ProfileKind
    var size: CGFloat = 28
    @Environment(\.onHero) private var onHero
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
        if onHero {
            Image(systemName: kind.symbol).font(.system(size: size * 0.46, weight: .semibold)).foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Color.white.opacity(0.2), in: shape)
                .overlay(shape.strokeBorder(.white.opacity(0.3), lineWidth: 0.5))
        } else {
            badge(shape)
        }
    }

    private func badge(_ shape: RoundedRectangle) -> some View {
        Image(systemName: kind.symbol)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(kind == .custom ? AnyShapeStyle(DS.accentGradient) : AnyShapeStyle(LinearGradient(
                colors: [DS.violet, DS.accent], startPoint: .topLeading, endPoint: .bottomTrailing)), in: shape)
            .overlay(shape.strokeBorder(.white.opacity(0.22), lineWidth: 0.5))
            .shadow(color: DS.accent.opacity(0.22), radius: 3, y: 1)
    }
}

/// The top of the sidebar: which profile every page shows. Drawn like a navigation row
/// (no box of its own), opening a list of the profiles with their kinds, plus new and manage.
struct ProfileSwitcher: View {
    @EnvironmentObject var core: Core
    @ObservedObject var draft: ConfigDraft
    @Binding var pane: Pane?
    @State private var open = false
    @State private var creating: NewProfileMode?
    @State private var pendingSwitch: String?
    @State private var hovered = false

    private var active: String { core.activeProfileName ?? core.profileNames.first ?? "" }
    private var kind: ProfileKind { core.profileKinds[active] ?? .custom }
    /// "运行中 · 智能": the state Sluice is in, then the profile's kind.
    private var statusLine: String { stateText + " · " + kind.shortTitle }
    private var stateText: String {
        core.networkHealth.needsAttention
            ? L(core.networkHealth.phase == .disconnected ? "网络已断开" : "等待联网")
            : L(core.displayedCoreState.label)
    }

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 10) {
                ProfileBadge(kind: kind)
                VStack(alignment: .leading, spacing: 1) {
                    Text(active).font(DS.navigationSelected).lineLimit(1).foregroundStyle(DS.ink)
                    HStack(spacing: 5) {
                        if core.networkHealth.needsAttention {
                            Circle().fill(DS.warn).frame(width: 6, height: 6)
                        } else {
                            Circle().fill(core.displayedCoreState.tone).frame(width: 6, height: 6)
                        }
                        // The state with the profile's kind when both fit; the state alone in a
                        // narrow sidebar (the badge already shows the kind), never a cut word.
                        ViewThatFits(in: .horizontal) {
                            Text(statusLine).lineLimit(1).fixedSize()
                            Text(stateText).lineLimit(1)
                        }
                        .font(DS.caption).foregroundStyle(DS.ink3)
                    }
                }
                .layoutPriority(1)
                Spacer(minLength: 4)
                if core.switchingProfile != nil {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(DS.ink3)
                }
            }
            .padding(.leading, 10).padding(.trailing, 10).frame(height: 48)
            .background {
                // The switcher is also the entry to the profile page: selected while it is open.
                if pane == .profile { SidebarSelection() }
                else if hovered || open {
                    Color.clear.rowHighlight(selected: false, hovering: true, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .onHover { inside in withAnimation(.easeOut(duration: 0.15)) { hovered = inside } }
        .accessibilityLabel("当前配置：\(active)，\(kind.caption)，\(statusLine)")
        .appHelp("当前配置决定策略组和规则，节点由所有配置共用。点按可切换、新建或管理配置")
        .popover(isPresented: $open, arrowEdge: .bottom) { list }
        .onChange(of: core.requestedProfileSheet) { _, request in
            guard let request else { return }
            core.requestedProfileSheet = nil
            creating = request == .createCustom ? .custom : .smart
        }
        .sheet(item: Binding(get: { creating.map(SheetMode.init) }, set: { creating = $0?.mode })) { item in
            NewProfileSheet(initialMode: item.mode)
        }
        .confirmationDialog("切换配置会放弃「配置文件」中未保存的修改", isPresented: Binding(
            get: { pendingSwitch != nil }, set: { if !$0 { pendingSwitch = nil } })) {
            if let name = pendingSwitch {
                Button("放弃修改并切换", role: .destructive) { pendingSwitch = nil; draft.restore(draft.saved); switchTo(name) }
            }
            Button("取消", role: .cancel) { pendingSwitch = nil }
        }
    }

    private struct SheetMode: Identifiable {
        let mode: NewProfileMode
        var id: Int { mode == .smart ? 0 : 1 }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("配置").font(DS.captionStrong).foregroundStyle(DS.ink3).padding(.horizontal, 10).padding(.bottom, 4)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(core.profileNames, id: \.self) { name in
                        PopoverRow(enabled: name != active && core.canChangeProfile, action: { open = false; request(name) }) {
                            ProfileBadge(kind: core.profileKinds[name] ?? .custom, size: 24)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(name).font(DS.labelStrong).foregroundStyle(DS.ink).lineLimit(1)
                                Text((core.profileKinds[name] ?? .custom).caption).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            if core.switchingProfile == name { ProgressView().controlSize(.small) }
                            else if name == active { Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(DS.accent) }
                        }
                    }
                }
            }
            .frame(maxHeight: 320).fixedSize(horizontal: false, vertical: true)
            Divider().padding(.vertical, 6)
            PopoverRow(enabled: true, action: { open = false; creating = .smart }) {
                Image(systemName: "plus").font(.system(size: 13, weight: .semibold)).foregroundStyle(DS.accent).frame(width: 24)
                Text("新建配置…").font(DS.label).foregroundStyle(DS.ink)
                Spacer()
            }
            PopoverRow(enabled: true, action: { open = false; withAnimation(DS.spring) { pane = .profile } }) {
                Image(systemName: "folder").font(.system(size: 13, weight: .medium)).foregroundStyle(DS.ink2).frame(width: 24)
                Text("管理配置…").font(DS.label).foregroundStyle(DS.ink)
                Spacer()
            }
        }
        .padding(10).frame(width: 280)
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

/// A row in a popover list: highlighted under the pointer, the whole row clickable.
struct PopoverRow<Content: View>: View {
    let enabled: Bool
    let action: () -> Void
    @ViewBuilder var content: Content
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) { content }
                .padding(.horizontal, 10).frame(minHeight: 34).padding(.vertical, 3)
                .background {
                    if hovered && enabled {
                        RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous).fill(Color.primary.opacity(0.06))
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(enabled)
        .onHover { hovered = $0 }
    }
}
