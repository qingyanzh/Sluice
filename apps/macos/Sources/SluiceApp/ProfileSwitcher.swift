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
    /// On the sidebar's blue selection everything turns white, as the system's rows do.
    @Environment(\.backgroundProminence) private var prominence
    var body: some View {
        if prominence == .increased {
            HStack(spacing: 4) {
                Circle().fill(Color.white).frame(width: 6, height: 6)
                Text(status.text).foregroundStyle(Color.white).lineLimit(1).font(DS.footnote)
            }
        } else {
            line
        }
    }
    private var line: some View {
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

/// The profile in use, as the sidebar's first row (docs/design-system.md 3.1): a page entry to
/// the profile page, drawn by the system list like every row under it (selection, hover,
/// keyboard). Switching is in the 代理 menu, the menu bar and the profile page.
struct SidebarProfileRow: View {
    @Environment(Core.self) private var core

    private var active: String { core.activeProfileName ?? core.profileNames.first ?? "" }
    private var kind: ProfileKind { core.profileKinds[active] ?? .custom }
    private var status: ProfileStatus { ProfileStatus(verdict: core.networkVerdict, coreState: core.displayedCoreState) }

    var body: some View {
        Label {
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(active).fontWeight(.semibold).lineLimit(1)
                    ProfileStatusLine(status: status, kind: kind)
                }
                .layoutPriority(1)
                Spacer(minLength: 0)
                if core.switchingProfile != nil { ProgressView().controlSize(.small) }
            }
        } icon: {
            ProfileBadge(kind: kind)
        }
        .accessibilityLabel("当前配置：\(active)，\(kind.caption)，\(status.text + " · " + kind.shortTitle)" + (status.note.map { "，" + $0 } ?? ""))
        .appHelp((status.note.map { $0 + "\n" } ?? "") + L("当前配置决定策略组和规则，节点由所有配置共用。点按打开配置页"))
    }
}

/// The new-profile sheet, asked for from the menus, ⌘K and the guide (`Core.requestedProfileSheet`).
struct NewProfileSheetHost: ViewModifier {
    @Environment(Core.self) private var core
    @State private var creating: NewProfileMode?

    private struct SheetMode: Identifiable {
        let mode: NewProfileMode
        var id: Int { mode == .smart ? 0 : 1 }
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: core.requestedProfileSheet) { _, request in
                guard let request else { return }
                core.requestedProfileSheet = nil
                creating = request == .createCustom ? .custom : .smart
            }
            .sheet(item: Binding(get: { creating.map(SheetMode.init) }, set: { creating = $0?.mode })) { item in
                NewProfileSheet(initialMode: item.mode)
            }
    }
}
