import Foundation

/// Profile-scoped display preferences; collapsing never changes routing choices.
struct PolicyGroupCollapseState {
    private var profiles: [String: Set<String>]
    init(data: Data) {
        profiles = (try? JSONDecoder().decode([String: Set<String>].self, from: data)) ?? [:]
    }
    var data: Data { (try? JSONEncoder().encode(profiles)) ?? Data() }
    func isCollapsed(_ group: String, profile: String) -> Bool { profiles[profile]?.contains(group) ?? false }
    mutating func setCollapsed(_ collapsed: Bool, group: String, profile: String) {
        if collapsed { profiles[profile, default: []].insert(group) }
        else {
            profiles[profile]?.remove(group)
            if profiles[profile]?.isEmpty == true { profiles.removeValue(forKey: profile) }
        }
    }
}
