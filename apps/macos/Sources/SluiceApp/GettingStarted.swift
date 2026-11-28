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
            .init(id: .proxy, title: "开启系统代理", detail: "让浏览器和大多数应用经过 Sluice，第一次需要批准辅助程序", done: proxyOn),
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
    @State private var creatingProfile = false

    private var steps: [GettingStartedStep] {
        let kind = core.activeProfileName.flatMap { core.profileKinds[$0] } ?? .custom
        return GettingStartedStep.all(hasNodes: core.hasNodes, smart: kind != .custom, customChosen: customChosen,
                                      proxyOn: core.displayedSystemProxyOn || core.displayedEnhancedModeOn)
    }

    var body: some View {
        let steps = steps
        if !hidden, steps.contains(where: { !$0.done }) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    Text("开始使用").font(DS.labelStrong).foregroundStyle(DS.ink)
                    Text(String(format: L("已完成 %lld/%lld"), steps.filter(\.done).count, steps.count))
                        .font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
                    // Progress at a glance: one short segment per step, filled when done.
                    HStack(spacing: 3) {
                        ForEach(steps) { step in
                            Capsule().fill(step.done ? DS.ok : DS.quotaTrack).frame(width: 14, height: 4)
                        }
                    }
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                    .animation(DS.spring, value: steps.map(\.done))
                    .accessibilityHidden(true)
                    Spacer()
                    Button("不再显示") { hidden = true }.inlineLink()
                }
                .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 8)
                ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                    if index > 0 { Rectangle().fill(DS.hairline).frame(height: 1).padding(.leading, 54).padding(.trailing, 16) }
                    row(step, number: index + 1)
                }
            }
            // A group inside the hero card: a hairline panel, never a card inside a card.
            .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .sheet(isPresented: $creatingProfile) { NewProfileSheet() }
        }
    }

    private func row(_ step: GettingStartedStep, number: Int) -> some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                Circle().fill(step.done ? DS.ok.opacity(0.16) : DS.accent.opacity(0.12)).frame(width: 26, height: 26)
                if step.done { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(DS.ok) }
                else { Text("\(number)").font(DS.captionStrong.monospacedDigit()).foregroundStyle(DS.accent) }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(L(step.title)).font(DS.label).foregroundStyle(step.done ? DS.ink3 : DS.ink)
                Text(L(step.detail)).font(DS.caption).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if !step.done { actions(step) }
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
        .accessibilityElement(children: .combine)
        .accessibilityValue(step.done ? L("已完成") : L("未完成"))
    }

    @ViewBuilder private func actions(_ step: GettingStartedStep) -> some View {
        switch step.id {
        case .nodes:
            Button("添加节点") { nodesIntent = .node; pane = .nodes }.glassButton()
            Button("添加订阅") { nodesIntent = .subscription; pane = .nodes }.glassButton(prominent: true)
        case .routing:
            Button("自己写规则") { customChosen = true; pane = .rule }.glassButton()
            Button("新建智能配置") { creatingProfile = true }.glassButton(prominent: true).disabled(!core.canChangeProfile)
        case .proxy:
            Button("开启系统代理") { core.setSystemProxy(true) }.glassButton(prominent: true)
        }
    }
}
