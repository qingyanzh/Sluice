import SwiftUI

/// The three steps from a fresh install to traffic going through Sluice, shown on the activity
/// page until they are done or the user hides them (`gettingStarted.hidden`). Each step is
/// read from the app's state, never ticked by hand: nodes exist, the profile in use routes by
/// a template or the user chose to write rules, the system proxy is on.
struct GettingStartedStep: Identifiable, Equatable {
    enum ID: String { case nodes, routing, proxy }
    let id: ID
    let title: String
    let detail: String
    let done: Bool

    /// The steps for this state, in order. Routing is done with a smart profile in use, or once
    /// the user chose to write rules (the starter profile's own rules are not a choice).
    static func all(hasNodes: Bool, smart: Bool, customChosen: Bool, proxyOn: Bool) -> [GettingStartedStep] {
        [
            .init(id: .nodes, title: "添加节点", detail: "导入机场订阅，或粘贴单个节点的分享链接", done: hasNodes),
            .init(id: .routing, title: "选择分流方式", detail: "新手用智能配置，规则由 Sluice 维护；也可以自己写规则", done: smart || customChosen),
            .init(id: .proxy, title: "开启系统代理", detail: "用上方的“开启系统代理”让浏览器和大多数应用经过 Sluice，第一次需要批准辅助程序", done: proxyOn),
        ]
    }

    static let hiddenKey = "gettingStarted.hidden"
    static let customKey = "gettingStarted.customRules"
}

struct GettingStartedCard: View {
    @Environment(Core.self) private var core
    @AppStorage(GettingStartedStep.hiddenKey) private var hidden = false
    @AppStorage(GettingStartedStep.customKey) private var customChosen = false
    @Binding var pane: Pane?
    @Binding var nodesIntent: NodesIntent?

    private var steps: [GettingStartedStep] {
        let kind = core.activeProfileName.flatMap { core.profileKinds[$0] } ?? .custom
        return GettingStartedStep.all(hasNodes: core.hasNodes, smart: kind != .custom, customChosen: customChosen,
                                      proxyOn: core.displayedSystemProxyOn || core.displayedEnhancedModeOn)
    }

    var body: some View {
        let steps = steps
        if !hidden, let next = steps.first(where: { !$0.done }) {
            // One line on the activity card: how far along, what is next, and the guide window
            // (`GuideWindow`) that walks through it at the controls themselves.
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("开始使用").font(DS.labelStrong).foregroundStyle(DS.ink)
                        Text(String(format: L("已完成 %lld/%lld"), steps.filter(\.done).count, steps.count))
                            .font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
                        HStack(spacing: 3) {
                            ForEach(steps) { step in
                                Capsule().fill(step.done ? DS.ok : DS.quotaTrack).frame(width: 14, height: 4)
                            }
                        }
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                        .animation(DS.spring, value: steps.map(\.done))
                        .accessibilityHidden(true)
                    }
                    Text(String(format: L("下一步：%@"), L(next.title))).font(DS.small).foregroundStyle(DS.ink2)
                        .contentTransition(.opacity)
                }
                Spacer(minLength: 12)
                Button("不再显示") { hidden = true }.inlineLink(faint: true)
                Button("打开引导", systemImage: "list.bullet.clipboard") { AppWindows.showGuide?() }.glassButton()
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            // A group inside the hero card: a hairline panel, never a card inside a card.
            .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        }
    }
}
