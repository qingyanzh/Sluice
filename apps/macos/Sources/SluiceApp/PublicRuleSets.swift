import SwiftUI

/// Widely used public rule sets, offered in the rule editor so a common service can be routed
/// without looking up an address. Each is a Surge-style list (one rule per line, no policy) that
/// the core's rule sets read; lines of types the core does not support (`USER-AGENT`) are
/// skipped and counted on the rule-set page.
struct PublicRuleSet: Identifiable, Equatable {
    enum Group: String, CaseIterable {
        case ai, media, social, platform, network
        var title: String {
            switch self {
            case .ai: "AI"
            case .media: "流媒体"
            case .social: "社交"
            case .platform: "平台与开发"
            case .network: "广告与本地网络"
            }
        }
    }

    let name: String
    let group: Group
    let url: String
    var id: String { url }

    /// blackmatrix7/ios_rule_script, the Surge lists: maintained, widely mirrored, and the
    /// format the rule-set loader reads directly.
    private static func blackmatrix(_ name: String, _ group: Group, _ file: String? = nil) -> PublicRuleSet {
        let file = file ?? name
        return .init(name: name, group: group,
                     url: "https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Surge/\(file)/\(file).list")
    }

    static let all: [PublicRuleSet] = [
        blackmatrix("OpenAI", .ai), blackmatrix("Claude", .ai), blackmatrix("Gemini", .ai),
        blackmatrix("YouTube", .media), blackmatrix("Netflix", .media), blackmatrix("Disney", .media),
        blackmatrix("Spotify", .media), blackmatrix("TikTok", .media),
        blackmatrix("Telegram", .social), blackmatrix("Twitter", .social),
        blackmatrix("Google", .platform), blackmatrix("GitHub", .platform), blackmatrix("Apple", .platform),
        blackmatrix("Microsoft", .platform), blackmatrix("Steam", .platform),
        blackmatrix("AdvertisingLite", .network), blackmatrix("Lan", .network),
    ]

    /// The catalog entry a rule's value points at, for showing its name.
    static func named(_ url: String) -> PublicRuleSet? { all.first { $0.url == url.trimmingCharacters(in: .whitespaces) } }
}

/// "常用规则集" beside the address field of a RULE-SET rule: picking one fills the address,
/// and the policy is chosen in the same editor as for any rule.
struct PublicRuleSetMenu: View {
    let pick: (String) -> Void
    var body: some View {
        Menu {
            ForEach(PublicRuleSet.Group.allCases, id: \.self) { group in
                Section(L(group.title)) {
                    ForEach(PublicRuleSet.all.filter { $0.group == group }) { set in
                        Button(set.name) { pick(set.url) }
                    }
                }
            }
        } label: {
            Text("常用规则集")
        }
        .glassMenu()
        .fixedSize()
        .actionHelp("常用规则集", detail: "填入一份常用服务的公开规则集地址（来自 blackmatrix7/ios_rule_script）")
    }
}
