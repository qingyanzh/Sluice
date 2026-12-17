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
            .init(id: .nodes, title: "添加节点", detail: "导入订阅，或粘贴单个节点的分享链接", done: hasNodes),
            .init(id: .routing, title: "选择分流方式", detail: "智能配置的规则由 Sluice 维护；也可自定义规则", done: smart || customChosen),
            .init(id: .proxy, title: "开启系统代理", detail: "开启侧栏或工具栏中的“系统代理”，使浏览器和大多数应用经过 Sluice；首次需批准辅助程序", done: proxyOn),
        ]
    }

    /// The steps for the app's state now: the one reading the activity page and the guide share.
    @MainActor static func current(_ core: Core, customChosen: Bool) -> [GettingStartedStep] {
        let kind = core.activeProfileName.flatMap { core.profileKinds[$0] } ?? .custom
        return all(hasNodes: core.hasNodes, smart: kind != .custom, customChosen: customChosen,
                   proxyOn: core.displayedSystemProxyOn || core.displayedEnhancedModeOn)
    }

    static let hiddenKey = "gettingStarted.hidden"
    static let customKey = "gettingStarted.customRules"
}

/// The setup steps as rows of the activity page's status section (`design-system.md` 7.4):
/// done ones ticked, the next with the guide that walks through it, the later ones dimmed.
/// The section header carries 不再显示.
struct GettingStartedRows: View {
    let steps: [GettingStartedStep]

    var body: some View {
        let next = steps.first { !$0.done }
        ForEach(steps) { step in
            let isNext = step.id == next?.id
            HStack(spacing: 8) {
                // Only a done step carries a colour, the verdict's tick; the next one is marked by
                // its ink, its detail and its button, not by the accent (design-system.md 6.4).
                Image(systemName: step.done ? "checkmark.circle.fill" : isNext ? "circle" : "circle.dotted")
                    .foregroundStyle(step.done ? Verdict.ok.color : isNext ? DS.ink2 : DS.inkFaint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    // Done steps in the secondary ink, later ones in the hint ink (6.2).
                    Text(L(step.title)).font(DS.body).foregroundStyle(isNext ? DS.ink : step.done ? DS.ink2 : DS.inkFaint)
                    if isNext {
                        Text(L(step.detail)).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                if isNext { Button("打开引导") { AppWindows.showGuide?() }.glassButton() }
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(L(step.done ? "已完成" : isNext ? "下一步" : "之后"))
        }
    }
}
