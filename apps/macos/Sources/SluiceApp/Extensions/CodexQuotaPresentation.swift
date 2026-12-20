import Foundation
import SluiceMenuKit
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

extension ChatGPTSubscription {
    enum Status {
        case free, expired, unpaid, ending, trial, active, unknown

        var title: String? {
            switch self {
            case .free: L("免费方案")
            case .expired: L("已过期")
            case .unpaid: L("欠费")
            case .ending: L("不再续费")
            case .trial: L("试用中")
            case .active: L("有效")
            case .unknown: nil
            }
        }

        var attention: Bool { self == .ending || self == .unpaid || self == .expired }
    }

    func status(at now: Date, fallbackPlan: String?) -> Status {
        if delinquent == true { return .unpaid }
        if ["free", "chatgpt_free", "chatgpt free"].contains((plan ?? fallbackPlan ?? "").lowercased()) { return .free }
        if let end = cancels ?? expires, end <= now, cancelled || (renews ?? .distantPast) <= now { return .expired }
        if cancelled { return .ending }
        if trial == true { return .trial }
        if willRenew == true || renews != nil || expires != nil { return .active }
        return .unknown
    }

    func renewalDate(_ status: Status) -> Date? {
        switch status {
        case .ending: cancels ?? expires
        case .active, .trial: renews ?? (willRenew == true ? expires : nil)
        default: nil
        }
    }

    func renewalText(_ status: Status) -> String? {
        guard let date = renewalDate(status) else { return status.title }
        let day = DisplayFormat.billingDate(date)
        return status == .ending ? String(format: L("%@ 到期"), day) + "\n" + L("已取消续费") : day + "\n" + L("自动续费")
    }
}

extension CodexAccount {
    func billingStatus(at now: Date) -> ChatGPTSubscription.Status {
        (subscription ?? ChatGPTSubscription()).status(at: now, fallbackPlan: plan)
    }
}
