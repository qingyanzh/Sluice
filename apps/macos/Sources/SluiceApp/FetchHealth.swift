import Foundation
import SluiceMenuKit

/// A downloaded resource's last update (a rule set, a module), read once (`docs/design-system.md`
/// 6.9 失败, 同源): the old content still in use is “更新未完成” (attention), nothing ever fetched
/// is “尚无可用内容” (problem); the reason is the catalog's short sentence and the raw text stays
/// on hover. The rule sets table, its inspector and footer, the rule inspector and the modules
/// list read it; subscriptions say the same through `SubscriptionHealth`.
struct FetchHealth: Equatable {
    enum Kind: Equatable { case current, incomplete, unavailable }
    let kind: Kind
    /// The core's raw error, nil when the last update did not fail.
    let raw: String?

    init(failure: String?, hasContent: Bool) {
        raw = failure.flatMap { $0.isEmpty ? nil : $0 }
        kind = raw == nil ? .current : hasContent ? .incomplete : .unavailable
    }

    var failed: Bool { kind != .current }
    var word: String? {
        switch kind {
        case .current: nil
        case .incomplete: L("更新未完成")
        case .unavailable: L("尚无可用内容")
        }
    }
    var verdict: Verdict {
        switch kind {
        case .current: .neutral
        case .incomplete: .attention
        case .unavailable: .problem
        }
    }
    var symbol: String { kind == .unavailable ? "xmark.octagon.fill" : "exclamationmark.triangle.fill" }
    /// One sentence for why (`NoticeCatalog.shortReason`).
    var reason: String? { raw.map(NoticeCatalog.shortReason) }

    /// “1 个更新未完成 · 1 个尚无可用内容”: failures counted by their word, nil when none failed.
    static func counts(_ healths: [FetchHealth]) -> String? {
        let incomplete = healths.filter { $0.kind == .incomplete }.count
        let unavailable = healths.filter { $0.kind == .unavailable }.count
        let parts = [incomplete > 0 ? String(format: L("%@ 个更新未完成"), DisplayFormat.count(incomplete)) : nil,
                     unavailable > 0 ? String(format: L("%@ 个尚无可用内容"), DisplayFormat.count(unavailable)) : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
