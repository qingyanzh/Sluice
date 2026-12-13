import Foundation

/// The core's two built-in outbounds, read in one place (`docs/design-system.md` 6.9 同源):
/// whether a request was refused or went direct, and the word people read for an outbound.
/// Pages, the panel, the activity page and the inspectors ask here instead of comparing names.
enum Outbound {
    static let direct = "DIRECT"
    static let reject = "REJECT"

    /// The REJECT variants other profiles write; the core reads them all as REJECT
    /// (`src/rule.rs` `policy_name`), so a profile line may still hold them.
    private static let rejectVariants: Set<String> = ["REJECT", "REJECT-DROP", "REJECT-TINYGIF", "REJECT-NO-DROP"]

    /// The outbound refuses the connection: a policy action, not a failure (6.4).
    static func isReject(_ name: String) -> Bool { rejectVariants.contains(name.uppercased()) }

    /// The outbound connects without a proxy.
    static func isDirect(_ name: String) -> Bool { name.uppercased() == direct }

    /// DIRECT or REJECT (or a variant): the core's own outbounds, not a node or a group.
    static func isBuiltIn(_ name: String) -> Bool { isDirect(name) || isReject(name) }

    /// The word for people (8): “直连”, “拒绝”, or the node or group by its short name. The raw
    /// keyword is the help text where code is shown.
    static func title(_ name: String) -> String {
        isDirect(name) ? L("直连") : isReject(name) ? L("拒绝") : subscriptionShortLabel(name)
    }
}
