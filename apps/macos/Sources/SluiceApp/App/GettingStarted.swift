import SwiftUI

/// The three steps from a fresh install to traffic going through Sluice, shown in the guide
/// window (`GuideWindow`). Each step is read from the app's state, never ticked by hand: nodes exist, the profile in use routes by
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
            .init(id: .proxy, title: "开启系统代理", detail: "开启侧栏中的“系统代理”，使浏览器和大多数应用经过 Sluice；首次需批准辅助程序", done: proxyOn),
        ]
    }

    /// The steps for the app's state now: what the guide reads.
    @MainActor static func current(_ core: Core, customChosen: Bool) -> [GettingStartedStep] {
        let kind = core.activeProfileName.flatMap { core.profileKinds[$0] } ?? .custom
        return all(hasNodes: core.hasNodes, smart: kind != .custom, customChosen: customChosen,
                   proxyOn: core.displayedSystemProxyOn || core.displayedEnhancedModeOn)
    }

    static let hiddenKey = "gettingStarted.hidden"
    static let customKey = "gettingStarted.customRules"
}
