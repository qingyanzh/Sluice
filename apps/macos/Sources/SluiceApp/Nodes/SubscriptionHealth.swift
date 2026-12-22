import AppKit
import SluiceMenuKit
import SwiftUI

/// How a subscription is doing, the one judgement every page reads: an update failure or a plan run out or expired is a
/// problem, a failure with the last nodes still in use, a plan with less than 20% left (`lowRemaining`), ending
/// within 7 days or a filter that leaves no node needs attention.
struct SubscriptionHealth: Equatable {
    enum Kind: Equatable {
        case waiting, updateIncomplete, noNodes, filteredEmpty, noUsableNodes, expired, depleted, expiring, nearlyDepleted, ok
    }
    let kind: Kind
    let word: String
    let verdict: Verdict

    /// The node count is the core's (`SubscriptionStatus.nodeCount`: the nodes the subscription
    /// yields after its own filter, `src/subscription.rs`), never a page's rows: a catalog not
    /// read yet is not a filter that left nothing (nodes page).
    init(_ status: SubscriptionStatus?, now: Date = Date()) {
        guard let status else { self.init(.waiting); return }
        let expiry = Self.expiry(status.expiryDate, now: now)
        let quota = Self.quota(status)
        // A failed update with the last fetched nodes still in use is attention; with nothing
        // fetched yet it is a problem (the rule sets page's words and colours).
        if status.lastError != nil {
            self.init(status.lastFetchDate != nil || status.nodeCount > 0 ? .updateIncomplete : .noNodes)
        }
        // Fetched and empty: the source's own filter left none, or there was nothing usable (an
        // empty file, or every entry one the core cannot use, `skipped`; src/subscription.rs).
        else if status.nodeCount == 0, status.lastFetchDate != nil { self.init(status.filtered ? .filteredEmpty : .noUsableNodes) }
        else if expiry == .problem { self.init(.expired) }
        else if quota == .problem { self.init(.depleted) }
        // Ending soon says how soon (“1 天后到期”), on the nodes row and the menu alike (VM round 13).
        else if expiry == .attention, let date = status.expiryDate { self.init(.expiring, word: Self.expiryNote(date, now: now)) }
        else if quota == .attention { self.init(.nearlyDepleted) }
        else { self.init(.ok) }
    }

    private init(_ kind: Kind, word: String? = nil) {
        self.kind = kind
        let (fixed, verdict): (String, Verdict) = switch kind {
        case .waiting: (L("等待更新"), .neutral)
        case .updateIncomplete: (L("更新未完成"), .attention)
        case .noNodes: (L("尚无可用节点"), .problem)
        case .filteredEmpty: (L("筛选后无节点"), .attention)
        case .noUsableNodes: (L("无可用节点"), .attention)
        case .expired: (L("已过期"), .problem)
        case .depleted: (L("流量已用完"), .problem)
        case .expiring: (L("即将到期"), .attention)
        case .nearlyDepleted: (L("流量即将用完"), .attention)
        case .ok: (L("正常"), .ok)
        }
        self.word = word ?? fixed
        self.verdict = verdict
    }

    /// How urgent, for lists that show the first few (the activity page's card): problems before
    /// attention, and within them the kinds in this order; the rest last.
    var urgency: Int {
        let order: [Kind] = [.noNodes, .expired, .depleted, .updateIncomplete, .expiring, .nearlyDepleted, .filteredEmpty, .noUsableNodes, .waiting, .ok]
        return order.firstIndex(of: kind) ?? order.count
    }

    /// `statuses` most urgent first (`urgency`); then the nearer expiry, then the more used.
    static func byUrgency(_ statuses: [SubscriptionStatus], now: Date = Date()) -> [SubscriptionStatus] {
        statuses.map { ($0, SubscriptionHealth($0, now: now).urgency) }.sorted { a, b in
            if a.1 != b.1 { return a.1 < b.1 }
            let (da, db) = (a.0.expiryDate ?? .distantFuture, b.0.expiryDate ?? .distantFuture)
            if da != db { return da < db }
            return (a.0.usedFraction ?? 0) > (b.0.usedFraction ?? 0)
        }.map(\.0)
    }

    /// The summary's expiry, nil where the health word already says it (`expiring`).
    static func expiryPart(_ status: SubscriptionStatus?, now: Date = Date()) -> String? {
        guard let status, let date = status.expiryDate, SubscriptionHealth(status, now: now).kind != .expiring else { return nil }
        return expiryText(date, now: now)
    }

    /// The expiry in one phrase: near or past, how near (`expiryNote`); otherwise the day.
    static func expiryText(_ date: Date, now: Date = Date()) -> String {
        expiry(date, now: now) != nil ? expiryNote(date, now: now) : String(format: L("%@到期"), DisplayFormat.date(date, now: now))
    }

    /// A subscription in one line, as the nodes row and the status menu write it: “28 个节点 ·
    /// 已用 223 GB / 378 GB · 剩余 40% · 12月28日到期”. The expiry is left out where the health
    /// word already says it (`expiring`). `nodes` stands in for the count without a status.
    static func summary(_ status: SubscriptionStatus?, nodes: Int? = nil, expiry: Bool = true, now: Date = Date()) -> String {
        summaryParts(status, nodes: nodes, expiry: expiry, now: now).joined(separator: " · ")
    }

    /// `summary`'s pieces, each whole (“28 个节点”, never “28”): a row that runs out of room drops
    /// a piece, it does not cut one.
    static func summaryParts(_ status: SubscriptionStatus?, nodes: Int? = nil, expiry: Bool = true, now: Date = Date()) -> [String] {
        var parts: [String] = []
        if let count = status?.nodeCount ?? nodes { parts.append(Localization.count("%lld 个节点", count)) }
        if let status {
            if let usage = status.usageText { parts.append(usage) }
            if status.usedFraction != nil { parts.append(String(format: L("剩余 %@"), status.remainingPercent)) }
            if expiry, let text = expiryPart(status, now: now) { parts.append(text) }
        }
        return parts
    }

    /// The expiry date alone, judged by the same lines: past is a problem, within 7 days needs
    /// attention, nil when it is fine or not given. The card's expiry figure reads this.
    static func expiry(_ date: Date?, now: Date = Date()) -> Verdict? {
        guard let date else { return nil }
        if date < now { return .problem }
        return date.timeIntervalSince(now) < 7 * 86400 ? .attention : nil
    }

    /// The one quota line: below this share
    /// left a quota needs attention and every bar, ring and “剩余 x%” turns red (`DS.quotaTint`
    /// reads it). Accounts and subscriptions alike.
    static let lowRemaining = 0.20
    /// Less than `lowRemaining` is left.
    static func isLow(remaining fraction: Double) -> Bool { fraction < lowRemaining - 1e-9 }

    /// The plan's use alone: used up is a problem, less than 20% left needs attention
    /// (`lowRemaining`), nil when it is fine or not reported.
    static func quota(_ status: SubscriptionStatus) -> Verdict? {
        guard let used = status.usedFraction else { return nil }
        return used >= 1 ? .problem : isLow(remaining: 1 - used) ? .attention : nil
    }

    /// Calendar days from today to the expiry day: 0 on the day, negative once past. Every page
    /// counts days this way (the card, the activity page, the details sheet).
    static func daysLeft(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> Int {
        calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
    }

    /// “31 天后到期”, “今天到期”, “已过期 2 天”.
    static func expiryNote(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let days = daysLeft(date, now: now, calendar: calendar)
        // One day has its own words (“1 day”, not “1 days”).
        return days == -1 ? L("已过期 1 天") : days < 0 ? String(format: L("已过期 %@ 天"), DisplayFormat.count(-days))
            : days == 0 ? L("今天到期") : days == 1 ? L("1 天后到期") : String(format: L("%@ 天后到期"), DisplayFormat.count(days))
    }

    /// The activity page's attention line for a subscription, nil unless it needs attention the
    /// core does not report itself (an update failure, a plan run out or expired are its problems).
    static func attentionLine(_ status: SubscriptionStatus, now: Date = Date()) -> String? {
        let name = subscriptionShortLabel(status.group)
        switch SubscriptionHealth(status, now: now).kind {
        case .expiring:
            guard let date = status.expiryDate else { return nil }
            let days = daysLeft(date, now: now)
            return days <= 0 ? String(format: L("订阅“%@”今天到期"), name)
                : days == 1 ? String(format: L("订阅“%@”1 天后到期"), name) : String(format: L("订阅“%@”%d 天后到期"), name, days)
        case .nearlyDepleted:
            return String(format: L("订阅“%@”已用 %@"), name, status.usedPercent)
        case .filteredEmpty:
            return String(format: L("订阅“%@”筛选后无节点"), name)
        case .noUsableNodes:
            return status.skipped.isEmpty ? String(format: L("订阅“%@”无可用节点"), name)
                : String(format: L("订阅“%@”无可用节点，%@ 个节点不受支持"), name, DisplayFormat.count(status.skipped.count))
        default:
            return nil
        }
    }
}

extension SubscriptionStatus {
    /// A Sluice template (`sluice:` URL): rules, not a subscription; no page lists it as one.
    var isTemplate: Bool { url.hasPrefix("sluice:") }
    /// 0…1 of the plan left, when the provider reports a total.
    var remainingFraction: Double? { usedFraction.map { max(0, 1 - $0) } }
    /// “93%”: used rounds up, so it never reads 100% before it is (`DisplayFormat.percent`).
    var usedPercent: String { DisplayFormat.percent(usedFraction, rounding: .up) }
    /// “7%”: what is left rounds down.
    var remainingPercent: String { DisplayFormat.percent(remainingFraction, rounding: .down) }
    /// “已用 208 GB / 352 GB”, “已用 208 GB” without a total; nil when nothing is reported.
    var usageText: String? {
        guard let used else { return nil }
        if let total, total > 0 { return String(format: L("已用 %@ / %@"), DisplayFormat.bytes(unsigned: used), DisplayFormat.bytes(unsigned: total)) }
        return String(format: L("已用 %@"), DisplayFormat.bytes(unsigned: used))
    }
}
