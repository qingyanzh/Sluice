import SwiftUI

/// How a policy group chooses, in words, as a symbol and as a category hue (design-system.md
/// 6.4: the group types are a category; the hue comes from `DS.Hue`).
enum PolicyGroupKind {
    static func label(_ type: String) -> String {
        switch type {
        case "select": "手动选择"
        case "url-test": "最低延迟"
        case "fallback": "故障转移"
        case "load-balance": "负载均衡"
        case "smart": "智能策略"
        case "subnet", "ssid": "网络环境"
        default: type
        }
    }

    static func icon(_ type: String) -> String {
        switch type {
        case "select": "checklist"
        case "url-test": "speedometer"
        case "fallback": "list.number"
        case "load-balance": "scale.3d"
        case "smart": "cpu"
        case "subnet", "ssid": "network"
        default: "square.stack"
        }
    }

    /// By hand, by measurement, by spreading load, or by learning: the hue of a group's box in the
    /// reference diagram (`PolicyFlow`) only; rows and inspectors draw the symbol monochrome (6.5).
    static func tint(_ type: String) -> Color {
        switch type {
        case "url-test", "fallback": DS.Hue.teal.color
        case "load-balance": DS.Hue.magenta.color
        case "smart": DS.Hue.violet.color
        default: DS.Hue.sapphire.color
        }
    }

    /// What the order of a group's members means for its type, as a short hint.
    static func orderHint(_ type: String) -> String {
        switch type.lowercased() {
        case "fallback": "按顺序选用首个可用成员"
        case "url-test": "定时测试延迟，选用延迟最低的成员"
        case "load-balance": "分摊到各成员"
        case "smart": "按延迟与稳定性自动选择"
        default: "在策略页手动选择"
        }
    }
}


/// Node names in a group, shortened where they repeat. Subscription nodes often share a long
/// prefix (“美国 Verizon 63.67.160.164 · 主线 AnyTLS”, “… · 备用 AnyTLS”): the shared part is
/// abbreviated and the part that tells them apart is kept in full. The full name is in the
/// tile's help.
enum NodeNames {
    static func compact(_ name: String, among names: [String]) -> String {
        let label = subscriptionShortLabel(name)
        let segments = parts(label)
        guard segments.count > 1 else { return label }
        // The longest run of leading segments this name shares with another node.
        let shared = names.filter { $0 != name }.map { other -> Int in
            let theirs = parts(subscriptionShortLabel(other))
            return zip(segments, theirs).prefix { $0 == $1 }.count
        }.max() ?? 0
        guard shared > 0, shared < segments.count else { return label }
        let lead = abbreviated(segments[0])
        return ([lead + "…"] + segments[shared...]).joined(separator: " · ")
    }

    /// Only the part that tells a node from its siblings (“主线 AnyTLS”), for narrow places;
    /// the name itself when nothing is shared.
    static func distinct(_ name: String, among names: [String]) -> String {
        let label = subscriptionShortLabel(name)
        let segments = parts(label)
        guard segments.count > 1 else { return label }
        let shared = names.filter { $0 != name }.map { other in
            zip(segments, parts(subscriptionShortLabel(other))).prefix { $0 == $1 }.count
        }.max() ?? 0
        guard shared > 0, shared < segments.count else { return label }
        return segments[shared...].joined(separator: " · ")
    }

    private static func parts(_ label: String) -> [String] {
        label.components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The first words of a shared segment, enough to say where the nodes are (“美国 Verizon”).
    private static func abbreviated(_ segment: String) -> String {
        var out = ""
        for word in segment.split(separator: " ") {
            let next = out.isEmpty ? String(word) : out + " " + word
            if next.count > 12 && !out.isEmpty { break }
            out = next
            if out.count >= 8 { break }
        }
        return out
    }
}


extension Core {
    /// A group's own commands, the same in its right-click menu and the main menu: choose its
    /// node (a manual group of a running core, the one in use checked) and test it.
    func groupCommands(_ group: PolicyGroup) -> CommandSet {
        var set = CommandSet()
        if group.isSelectable, state == .running, !group.options.isEmpty {
            set.set(.selectNode, enabled: canChangeRouting && !reloading && !restarting, choices: group.options.map { option in
                CommandChoice(title: subscriptionNodeLabel(option.name), checked: group.selected == option.name) { [self] in
                    select(group: group.group, option: option.name)
                }
            })
        }
        set.set(.testLatency, enabled: canTestNodes && testingNodes.isEmpty && !testingGroups.contains(group.group),
                title: testLatencyTitle()) { [self] in test(group: group.group) }
        return set
    }
}
