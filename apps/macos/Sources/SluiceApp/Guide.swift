import SwiftUI

/// The getting-started guide: a window of its own beside the main one. Each step says why and
/// how, and “带我去” opens the main window on the right page and rings the very control to use
/// (`guideAnchor`). Steps are read from the app's state, never ticked by hand, so the window
/// follows what the user does there.

/// A control the guide can point at.
enum GuideAnchor: String {
    case addNodes, addRule, systemProxy, addGuard
}

/// One step in the guide window: the three getting-started steps, then the guard (optional).
struct GuideStep: Identifiable, Equatable {
    enum ID: String { case nodes, routing, proxy, guarding }
    let id: ID
    let title: String
    let why: String
    let how: [String]
    let done: Bool
    var optional = false

    @MainActor static func all(core: Core, customChosen: Bool) -> [GuideStep] {
        let kind = core.activeProfileName.flatMap { core.profileKinds[$0] } ?? .custom
        let basics = GettingStartedStep.all(hasNodes: core.hasNodes, smart: kind != .custom, customChosen: customChosen,
                                            proxyOn: core.displayedSystemProxyOn || core.displayedEnhancedModeOn)
        func done(_ id: GettingStartedStep.ID) -> Bool { basics.first { $0.id == id }?.done ?? false }
        return [
            .init(id: .nodes, title: "添加节点", why: "节点是流量出去的地方：机场的订阅一次导入一批，也可以粘贴单个节点",
                  how: ["在节点页点右上角的“添加”", "选“添加订阅…”，粘贴机场提供的订阅地址", "或选“添加节点…”，粘贴单个节点的分享链接"],
                  done: done(.nodes)),
            .init(id: .routing, title: "选择分流方式", why: "决定哪些流量走节点、哪些直连",
                  how: ["智能配置：规则由 Sluice 按模板维护，适合大多数人", "自己写规则：在规则页逐条添加，适合已有规则的用户"],
                  done: done(.routing)),
            .init(id: .proxy, title: "开启系统代理", why: "让浏览器和大多数应用经过 Sluice",
                  how: ["点主窗口右上角的“系统代理”", "第一次开启时，在系统设置中批准 Sluice 的辅助程序"],
                  done: done(.proxy)),
            .init(id: .guarding, title: "设置出口守护", why: "让指定服务（如 ChatGPT）只从允许的出口 IP 访问，出口不符时拦截",
                  how: ["在出口守护页点“添加守护”，选择要保护的服务", "填写允许的出口 IP", "同时开启增强模式，不读取系统代理的程序也会受守护"],
                  done: !core.guardSettings.entries.isEmpty, optional: true),
        ]
    }
}

struct GuideWindow: View {
    @Environment(Core.self) private var core
    @AppStorage(GettingStartedStep.customKey) private var customChosen = false
    @State private var selected: GuideStep.ID?

    var body: some View {
        let steps = GuideStep.all(core: core, customChosen: customChosen)
        let required = steps.filter { !$0.optional }
        let current = selected ?? steps.first { !$0.done }?.id ?? steps.last?.id
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text("新手引导").font(DS.sheetTitle)
                HStack(spacing: 10) {
                    HStack(spacing: 3) {
                        ForEach(required) { step in
                            Capsule().fill(step.done ? DS.ok : DS.quotaTrack).frame(width: 22, height: 4)
                        }
                    }
                    .animation(DS.spring, value: required.map(\.done))
                    Text(required.allSatisfy(\.done) ? L("基础设置已完成") : String(format: L("已完成 %lld/%lld"), required.filter(\.done).count, required.count))
                        .font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
                        .contentTransition(.opacity)
                }
            }
            .padding(.horizontal, DS.sheetInset).padding(.top, 20).padding(.bottom, 16)
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                        card(step, number: index + 1, open: step.id == current)
                    }
                }
                .padding(.horizontal, DS.sheetInset).padding(.bottom, DS.sheetInset)
                .animation(DS.spring, value: current)
            }
        }
        .frame(minWidth: 380, idealWidth: 420, minHeight: 460)
        .background(DS.sheet)
        // A step done in the main window moves the guide on and drops its pointer.
        .onChange(of: steps.map(\.done)) { _, _ in
            if let focus = core.guideFocus, steps.contains(where: { $0.done && Self.anchors($0.id).contains(focus) }) { core.guideFocus = nil }
            if let selected, steps.first(where: { $0.id == selected })?.done == true { self.selected = nil }
        }
    }

    private func card(_ step: GuideStep, number: Int, open: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { withAnimation(DS.spring) { selected = step.id } } label: {
                HStack(spacing: 12) {
                    ZStack {
                        Circle().fill(step.done ? DS.ok.opacity(0.16) : open ? DS.accent.opacity(0.14) : DS.quotaTrack).frame(width: 26, height: 26)
                        if step.done { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(DS.ok) }
                        else { Text("\(number)").font(DS.captionStrong.monospacedDigit()).foregroundStyle(open ? DS.accent : DS.ink2) }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(L(step.title)).font(DS.labelStrong).foregroundStyle(step.done && !open ? DS.ink3 : DS.ink)
                            if step.optional { Text("可选").font(DS.caption).foregroundStyle(DS.ink3) }
                        }
                        if open || !step.done { Text(L(step.why)).font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true) }
                    }
                    Spacer(minLength: 0)
                    if step.done { Text("已完成").font(DS.caption).foregroundStyle(DS.ok) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle())
            if open {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(step.how.enumerated()), id: \.offset) { index, line in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(index + 1).").font(DS.small.monospacedDigit()).foregroundStyle(DS.ink3)
                            Text(L(line)).font(DS.small).foregroundStyle(DS.ink).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.leading, 38)
                HStack(spacing: 8) {
                    Spacer()
                    actions(step)
                }
                .transition(.opacity)
            }
        }
        .padding(14)
        .glass(highlighted: open && !step.done)
    }

    @ViewBuilder private func actions(_ step: GuideStep) -> some View {
        switch step.id {
        case .nodes:
            Button("带我去") { go(.nodes, focus: .addNodes) }.glassButton(prominent: !step.done)
        case .routing:
            Button("自己写规则") { customChosen = true; go(.rule, focus: .addRule) }.glassButton()
            Button("新建智能配置") { go(.activity, focus: nil); core.requestedProfileSheet = .create }.glassButton(prominent: !step.done)
                .disabled(!core.canChangeProfile)
        case .proxy:
            Button("带我去") { go(.activity, focus: .systemProxy) }.glassButton(prominent: !step.done)
        case .guarding:
            Button("带我去") { go(.egressGuard, focus: .addGuard) }.glassButton(prominent: !step.done)
        }
    }

    /// Opens the main window on `pane` and rings the control to use.
    private func go(_ pane: Pane, focus: GuideAnchor?) {
        core.guideFocus = focus
        AppWindows.showPane?(pane)
    }

    static func anchors(_ step: GuideStep.ID) -> [GuideAnchor] {
        switch step {
        case .nodes: [.addNodes]
        case .routing: [.addRule]
        case .proxy: [.systemProxy]
        case .guarding: [.addGuard]
        }
    }
}

extension View {
    /// Marks the control the guide points at as `anchor`: while the guide points here, a ring of
    /// the accent draws around it, arriving with one settle (no loop), and the first click on the
    /// control takes it away.
    func guideAnchor(_ anchor: GuideAnchor) -> some View { modifier(GuideAnchorRing(anchor: anchor)) }
}

private struct GuideAnchorRing: ViewModifier {
    let anchor: GuideAnchor
    @Environment(Core.self) private var core
    func body(content: Content) -> some View {
        let on = core.guideFocus == anchor
        content
            .overlay {
                if on { GuideRing().transition(.opacity) }
            }
            .simultaneousGesture(TapGesture().onEnded { if on { core.guideFocus = nil } })
            .animation(.easeOut(duration: 0.2), value: on)
    }
}

/// The ring itself: it settles in from a little larger once when it appears, then holds still.
private struct GuideRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var settled = false
    var body: some View {
        RoundedRectangle(cornerRadius: DS.controlRadius + 4, style: .continuous)
            .strokeBorder(DS.accent, lineWidth: 2)
            .padding(-5)
            .shadow(color: DS.accent.opacity(0.45), radius: 6)
            .scaleEffect(settled || reduceMotion ? 1 : 1.25)
            .opacity(settled || reduceMotion ? 1 : 0)
            .allowsHitTesting(false)
            .onAppear { withAnimation(.spring(response: 0.5, dampingFraction: 0.6)) { settled = true } }
    }
}
