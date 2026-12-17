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
        let basics = GettingStartedStep.current(core, customChosen: customChosen)
        func done(_ id: GettingStartedStep.ID) -> Bool { basics.first { $0.id == id }?.done ?? false }
        return [
            .init(id: .nodes, title: "添加节点", why: "节点是流量的出口：可通过订阅批量导入，或粘贴单个节点",
                  how: ["在节点页点按右上角的“添加”", "选择“添加订阅…”，粘贴服务商提供的订阅地址", "或选择“添加节点…”，粘贴单个节点的分享链接"],
                  done: done(.nodes)),
            .init(id: .routing, title: "选择分流方式", why: "决定哪些流量经代理、哪些直连",
                  how: ["智能配置：规则由 Sluice 按模板维护，适合大多数用户", "自定义规则：在规则页逐条添加，适合已有规则的用户"],
                  done: done(.routing)),
            .init(id: .proxy, title: "开启系统代理", why: "使浏览器和大多数应用经过 Sluice",
                  how: ["点按主窗口右上角的“系统代理”", "首次开启时，在系统设置中批准 Sluice 的辅助程序"],
                  done: done(.proxy)),
            .init(id: .guarding, title: "设置出口守护", why: "使指定服务（如 ChatGPT）仅经允许的出口 IP 访问，出口不符时拦截",
                  how: ["在出口守护页点按“添加守护”，选择要守护的服务", "填写允许的出口 IP", "同时开启增强模式后，不读取系统代理的程序也将受守护"],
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
            // The window's title bar names it; the progress is the first line (the title was said
            // twice, VM 12-15).
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    HStack(spacing: 4) {
                        ForEach(required) { step in
                            Capsule().fill(step.done ? Verdict.ok.color : DS.quotaTrack).frame(width: 22, height: 4)
                        }
                    }
                    .animation(DS.spring, value: required.map(\.done))
                    Text(required.allSatisfy(\.done) ? L("基础设置已完成") : String(format: L("已完成 %lld/%lld"), required.filter(\.done).count, required.count))
                        .font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink2)
                        .contentTransition(.opacity)
                }
            }
            .padding(.horizontal, DS.sheetInset).padding(.top, 16).padding(.bottom, 12)
            ScrollView {
                VStack(spacing: 12) {
                    ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                        card(step, number: index + 1, open: step.id == current)
                    }
                }
                .padding(.horizontal, DS.sheetInset).padding(.top, 4).padding(.bottom, DS.sheetInset)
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
                    // A done step is confirmed in the verdict's green; the step number is ink, the
                    // open one darker and ringed (a badge is not an accent use, design-system.md 6.4).
                    ZStack {
                        Circle().fill(step.done ? Verdict.ok.color.opacity(0.16) : DS.quotaTrack).frame(width: 26, height: 26)
                            .overlay(Circle().strokeBorder(DS.ink2, lineWidth: 1.5).opacity(open && !step.done ? 1 : 0))
                        if step.done { Image(systemName: "checkmark").font(DS.footnote).fontWeight(.bold).foregroundStyle(Verdict.ok.color) }
                        else { Text("\(number)").font(DS.captionStrong.monospacedDigit()).foregroundStyle(open ? DS.ink : DS.ink2) }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(L(step.title)).font(DS.bodyStrong).foregroundStyle(step.done && !open ? DS.ink2 : DS.ink)
                            if step.optional { Text("可选").font(DS.footnote).foregroundStyle(DS.ink2) }
                        }
                        if open || !step.done { Text(L(step.why)).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true) }
                    }
                    Spacer(minLength: 0)
                    if step.done { Text("已完成").font(DS.footnote).foregroundStyle(Verdict.ok.color) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(step.how.enumerated()), id: \.offset) { index, line in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(index + 1).").font(DS.body.monospacedDigit()).foregroundStyle(DS.ink2)
                            Text(L(line)).font(DS.body).foregroundStyle(DS.ink).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.leading, 32)
                HStack(spacing: 8) {
                    Spacer()
                    actions(step)
                }
                .transition(.opacity)
            }
        }
        .padding(12)
        // The pages' grouped surface (WideForm), flat: no border or shadow in content (6.3).
        .background(Color(nsColor: .quaternarySystemFill), in: RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
    }

    @ViewBuilder private func actions(_ step: GuideStep) -> some View {
        switch step.id {
        case .nodes:
            Button("前往") { go(.nodes, focus: .addNodes) }.glassButton(prominent: !step.done)
        case .routing:
            Button("自定义规则") { customChosen = true; go(.rule, focus: .addRule) }.glassButton()
            Button("新建智能配置") { go(.activity, focus: nil); core.requestedProfileSheet = .create }.glassButton(prominent: !step.done)
                .disabled(!core.canChangeProfile)
        case .proxy:
            Button("前往") { go(.activity, focus: .systemProxy) }.glassButton(prominent: !step.done)
        case .guarding:
            Button("前往") { go(.egressGuard, focus: .addGuard) }.glassButton(prominent: !step.done)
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
            .animation(DS.highlight, value: on)
    }
}

/// The ring itself: it settles in from a little larger once when it appears, then holds still.
/// A focus ring in the system's keyboard focus colour (`SystemMark.focus`), with no glow: the
/// system's own focus ring has none.
private struct GuideRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var settled = false
    var body: some View {
        RoundedRectangle(cornerRadius: DS.controlRadius + 4, style: .continuous)
            .strokeBorder(SystemMark.focus, lineWidth: 2)
            .padding(-4)
            .scaleEffect(settled || reduceMotion ? 1 : 1.25)
            .opacity(settled || reduceMotion ? 1 : 0)
            .allowsHitTesting(false)
            .onAppear { withAnimation(.spring(response: 0.5, dampingFraction: 0.6)) { settled = true } }
    }
}
