import Foundation
import SluiceCodexShared

/// Classify cached as well as fresh quotas using the actual server window, never primary/secondary position.
struct CodexQuotaPresentation {
    let title: String

    init(_ quota: CodexQuota) {
        switch quota.windowMinutes {
        case 300: title = L("五小时额度")
        case 10_080: title = L("周额度")
        case .some(let minutes) where minutes > 0:
            if minutes.isMultiple(of: 10_080) { title = String(format: L("%lld 周额度"), minutes / 10_080) }
            else if minutes.isMultiple(of: 1_440) { title = String(format: L("%lld 天额度"), minutes / 1_440) }
            else if minutes.isMultiple(of: 60) { title = String(format: L("%lld 小时额度"), minutes / 60) }
            else { title = String(format: L("%lld 分钟额度"), minutes) }
        default:
            title = L(quota.name.hasSuffix("primary") ? "主要额度" : quota.name.hasSuffix("secondary") ? "其他额度" : "额度")
        }
    }
}
