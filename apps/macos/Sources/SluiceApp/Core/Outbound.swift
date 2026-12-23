import Foundation

/// The core's two built-in outbounds, read in one place:
/// whether a request was refused or went direct, and the word people read for an outbound.
/// Pages, the panel, the activity page and the inspectors ask here instead of comparing names.
enum Outbound {
    static let direct = "DIRECT"
    static let reject = "REJECT"
    /// A request a rewrite or a local file answered (`LOCAL_ANSWER` in `src/router/decide.rs`): it went nowhere.
    static let localAnswer = "LOCAL-ANSWER"

    /// Refuses without an answer (`REJECT_DROP` in `src/router.rs`).
    static let rejectDrop = "REJECT-DROP"

    /// The REJECT variants a profile line may hold; the core reads all but REJECT-DROP as REJECT
    /// (`src/rule.rs` `policy_name`).
    private static let rejectVariants: Set<String> = ["REJECT", "REJECT-DROP", "REJECT-TINYGIF", "REJECT-NO-DROP"]

    /// The outbound refuses the connection: a policy action, not a failure.
    static func isReject(_ name: String) -> Bool { rejectVariants.contains(name.uppercased()) }

    /// The outbound connects without a proxy.
    static func isDirect(_ name: String) -> Bool { name.uppercased() == direct }

    /// DIRECT, REJECT (or a variant) or an answer given here: the core's own outbounds, not a node or a group.
    /// Whether it went out at all: refused and answered on this Mac are no exits.
    static func leaves(_ name: String) -> Bool { !isReject(name) && name != localAnswer }
    static func isBuiltIn(_ name: String) -> Bool { isDirect(name) || isReject(name) || name == localAnswer }

    /// The word for people (8): “直连”, “拒绝”, “静默拒绝”, or the node or group by its short name. The raw
    /// keyword is the help text where code is shown.
    static func title(_ name: String) -> String {
        isDirect(name) ? L("直连") : name.uppercased() == rejectDrop ? L("静默拒绝") : isReject(name) ? L("拒绝") : name == localAnswer ? L("本地应答") : subscriptionShortLabel(name)
    }
}
