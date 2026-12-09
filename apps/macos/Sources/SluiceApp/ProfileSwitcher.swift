import SwiftUI

enum ProfileSheetRequest { case create, createCustom }

extension ProfileKind {
    /// The symbol a profile of this kind wears everywhere it is listed.
    var symbol: String {
        switch self {
        case .custom: "slider.horizontal.3"
        case .smart: "sparkles"
        }
    }

    /// The kind in one word, after the running state in the sidebar's profile row.
    var shortTitle: String {
        switch self {
        case .custom: L("自定义")
        case .smart: L("智能")
        }
    }

    var caption: String {
        switch self {
        case .custom: L("自定义配置")
        case .smart: L("智能 · 自动更新")
        }
    }
}

/// A profile's badge: its kind's symbol, white on a fixed system colour, like an app's own icon
/// or a System Settings icon (`SettingsIconTile`). Not the accent: that marks selection,
/// switches and links only, and follows the person's choice (design-system.md 6.4).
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
        let blue = Color(nsColor: .systemBlue)
        return Image(systemName: kind.symbol)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(kind == .custom ? AnyShapeStyle(blue) : AnyShapeStyle(LinearGradient(
                colors: [DS.violet, blue], startPoint: .topLeading, endPoint: .bottomTrailing)), in: shape)
            .overlay(shape.strokeBorder(.white.opacity(0.22), lineWidth: 0.5))
    }
}

/// The sidebar's state line under the profile name (docs/design-notes.md, “网络结论的归属”,
/// stage 2b): words from the network's one verdict (`NetworkVerdictPresentation`), never a
/// conclusion of its own. Layers 1–3 down: 等待联网 / 需要网页认证 / 外网不通 (warning). The
/// fallback route's node broken: 出口异常 (red); a node problem, not the network's. Otherwise
/// Sluice's own state. A conclusion from the system's link report while Sluice is not
/// running leads with Sluice's state. The help reads the verdict's basis (`note`).
struct ProfileStatus: Equatable {
    let text: String
    let tone: Color
    /// The words' colour: the line stays quiet unless the exit is broken.
    let textTone: Color
    /// The network conclusion's basis, in the one wording of `NetworkVerdictPresentation`
    /// (help, VoiceOver); nil when the line is Sluice's own state.
    let note: String?
    /// Whether the profile's kind may follow the state. Not when Sluice is stopped and the
    /// network is down: "已停止 · 等待联网" must fit, and the kind is the part to give up.
    let showsKind: Bool

    init(text: String, tone: Color, textTone: Color = DS.ink3, note: String? = nil, showsKind: Bool = true) {
        self.text = text; self.tone = tone; self.textTone = textTone; self.note = note; self.showsKind = showsKind
    }

    init(verdict: NetworkVerdictPresentation, coreState: Core.State) {
        if let waiting = verdict.waitingLine(coreState: L(coreState.label)) {
            tone = Verdict.attention.color
            textTone = DS.ink3
            text = waiting
            // The basis (one wording, `NetworkVerdictPresentation`) goes to the help. From the
            // system's report Sluice's state leads the line (user 2026-12-06) and the profile's
            // kind drops to fit.
            note = verdict.basis
            showsKind = verdict.origin == .core
        } else if verdict.severity == .exitProblem {
            text = verdict.title
            tone = Verdict.problem.color
            textTone = Verdict.problem.color
            note = verdict.basis
            showsKind = true
        } else {
            text = L(coreState.label)
            tone = coreState.tone
            textTone = DS.ink3
            note = nil
            showsKind = true
        }
    }
}

/// The line under the profile name: a dot, the state, then the profile's kind when it fits.
struct ProfileStatusLine: View {
    let status: ProfileStatus
    let kind: ProfileKind
    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(status.tone).frame(width: 6, height: 6)
            // The state with the profile's kind when both fit; the state alone in a narrow
            // sidebar (the badge already shows the kind), never a cut word.
            // Only the state takes a verdict colour; the profile's kind stays quiet.
            ViewThatFits(in: .horizontal) {
                if status.showsKind {
                    Text("\(Text(status.text).foregroundColor(status.textTone))\(Text(" · " + kind.shortTitle).foregroundColor(DS.ink3))" as LocalizedStringKey)
                        .lineLimit(1).fixedSize()
                }
                Text(status.text).foregroundColor(status.textTone).lineLimit(1)
            }
            .font(DS.footnote)
        }
    }
}

/// The top of the sidebar: which profile every page shows. Drawn like a navigation row
/// (no box of its own), opening a list of the profiles with their kinds, plus new and manage.
struct ProfileSwitcher: View {
    @Environment(Core.self) var core
    @ObservedObject var draft: ConfigDraft
    @Binding var pane: Pane?
    @State private var open = false
    @State private var creating: NewProfileMode?
    @State private var pendingSwitch: String?
    @State private var hovered = false

    private var active: String { core.activeProfileName ?? core.profileNames.first ?? "" }
    private var kind: ProfileKind { core.profileKinds[active] ?? .custom }
    /// "运行中 · 智能": the state Sluice is in, then the profile's kind.
    private var statusLine: String { status.text + " · " + kind.shortTitle }
    private var status: ProfileStatus { ProfileStatus(verdict: core.networkVerdict, coreState: core.displayedCoreState) }

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 12) {
                ProfileBadge(kind: kind)
                VStack(alignment: .leading, spacing: 2) {
                    Text(active).font(DS.navigationSelected).lineLimit(1).foregroundStyle(DS.ink)
                    ProfileStatusLine(status: status, kind: kind)
                }
                .layoutPriority(1)
                Spacer(minLength: 4)
                if core.switchingProfile != nil {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "chevron.up.chevron.down").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink3)
                }
            }
            .padding(.leading, 12).padding(.trailing, 12).frame(height: 40)
            .background {
                // The switcher is also the entry to the profile page: selected while it is open.
                if pane == .profile { Color.clear.rowHighlight(selected: true, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous)) }
                else if hovered || open {
                    Color.clear.rowHighlight(selected: false, hovering: true, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .onHover { inside in withAnimation(.easeOut(duration: 0.15)) { hovered = inside } }
        .accessibilityLabel("当前配置：\(active)，\(kind.caption)，\(statusLine)" + (status.note.map { "，" + $0 } ?? ""))
        .appHelp((status.note.map { $0 + "\n" } ?? "") + L("当前配置决定策略组和规则，节点由所有配置共用。点按可切换、新建或管理配置"))
        .solidPopover(isPresented: $open, arrowEdge: .bottom) { list }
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
            Text("配置").font(DS.captionStrong).foregroundStyle(DS.ink3).padding(.horizontal, 12).padding(.bottom, 4)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(core.profileNames, id: \.self) { name in
                        PopoverRow(enabled: name != active && core.canChangeProfile, action: { open = false; request(name) }) {
                            ProfileBadge(kind: core.profileKinds[name] ?? .custom, size: 24)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(name).font(DS.bodyStrong).foregroundStyle(DS.ink).lineLimit(1)
                                Text((core.profileKinds[name] ?? .custom).caption).font(DS.footnote).foregroundStyle(DS.ink3).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            if core.switchingProfile == name { ProgressView().controlSize(.small) }
                            // The profile in use: a selection mark, the accent through the system tint (6.4).
                            else if name == active { Image(systemName: "checkmark").font(DS.footnote).fontWeight(.semibold).foregroundStyle(.tint) }
                        }
                    }
                }
            }
            .frame(maxHeight: 320).fixedSize(horizontal: false, vertical: true)
            Divider().padding(.vertical, 8)
            PopoverRow(enabled: true, action: { open = false; creating = .smart }) {
                // An ordinary icon, as 管理配置's below: secondary ink, not the accent (6.4).
                Image(systemName: "plus").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink2).frame(width: 24)
                Text("新建配置…").font(DS.body).foregroundStyle(DS.ink)
                Spacer()
            }
            PopoverRow(enabled: true, action: { open = false; withAnimation(DS.spring) { pane = .profile } }) {
                Image(systemName: "folder").font(DS.footnote).fontWeight(.medium).foregroundStyle(DS.ink2).frame(width: 24)
                Text("管理配置…").font(DS.body).foregroundStyle(DS.ink)
                Spacer()
            }
        }
        .padding(12).frame(width: 280)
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
            catch { core.fail(L("切换配置"), error) }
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
            HStack(spacing: 12) { content }
                .padding(.horizontal, 12).frame(minHeight: 30).padding(.vertical, 4)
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
