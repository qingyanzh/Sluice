import SwiftUI
import SluiceMenuKit

/// The nodes page's answer above its table (design-system.md 4 item 1, 7.3): one line, how many
/// nodes answer and how that is known ("19 个节点可用 · 共 24 个 · 上次测试 14:32 · 每 5 分钟自动
/// 测试"), then only the exceptions someone has to act on, each with one button. A pure function
/// of what its owners report (the latency lookup, the subscriptions' status, the problem board,
/// the automatic test schedule, the node scope); the view adds no judgement (4 item 8).
struct NodesConclusion: Equatable {
    struct Exception: Identifiable, Equatable {
        enum Action: Equatable {
            /// Download the subscriptions again (the core updates them all at once).
            case update
            /// Open a subscription's editor (its filter left it with no node).
            case edit(String)
            /// Adjust the profile's node scope.
            case scope
            var title: String {
                switch self {
                case .update: L("重新更新")
                case .edit: L("编辑…")
                case .scope: L("调整范围")
                }
            }
        }
        let id: String
        /// `.problem` or `.attention`: nothing else is an exception.
        let verdict: Verdict
        let text: String
        /// The core's own words, on hover (8.1).
        var help: String? = nil
        var action: Action? = nil
    }

    /// A subscription as its owners report it: the core's status, how many nodes it yields now,
    /// and the sentence for a failed update (`Core.problem(forSubscription:)` or
    /// `catalogFailureText`), worked out by the caller from the core.
    struct Subscription: Equatable {
        let name: String
        let status: SubscriptionStatus?
        let nodes: Int
        var failure: String? = nil
    }

    let headline: String
    let basis: String
    let exceptions: [Exception]
    /// No node at all: the empty view says so; the line only shows for an exception.
    let empty: Bool

    /// `latencies`: each node of the source shown, by the one lookup (`PolicyLatencyLookup`),
    /// nil before a reading. `lastTested`: the latest test of any of them. `automatic`: how
    /// often the app tests them again, nil when it does not.
    static func make(latencies: [Int?], subscriptions: [Subscription], lastTested: Date?, automatic: TimeInterval?,
                     scopeMissing: Int = 0, profile: String? = nil, now: Date = Date()) -> NodesConclusion {
        let measured = latencies.compactMap { $0 }
        let available = measured.filter { $0 >= 0 }.count
        let headline = latencies.isEmpty ? L("暂无节点")
            : measured.isEmpty ? L("尚未测试延迟")
            : L("\(DisplayFormat.count(available)) 个节点可用")
        var basis = [L("共 \(DisplayFormat.count(latencies.count)) 个")]
        if let lastTested, !measured.isEmpty { basis.append(L("上次测试 \(DisplayFormat.moment(lastTested, now: now))")) }
        if let automatic { basis.append(L("每 \(DisplayFormat.count(Int(automatic / 60))) 分钟自动测试")) }
        var exceptions = subscriptions.compactMap { exception($0, now: now) }
        if scopeMissing > 0, let profile {
            exceptions.append(Exception(id: "scope", verdict: .attention,
                                        text: String(format: L("「%@」的节点范围中有 %lld 个节点已不在订阅中"), profile, scopeMissing), action: .scope))
        }
        return NodesConclusion(headline: headline, basis: basis.joined(separator: " · "), exceptions: exceptions, empty: latencies.isEmpty)
    }

    /// A subscription that needs a hand, by `SubscriptionHealth` (the one judgement of a
    /// subscription): a failed update says why and what is still in use; the others name the date
    /// or what is left.
    static func exception(_ subscription: Subscription, now: Date) -> Exception? {
        let name = subscriptionNodeLabel(subscription.name)
        let health = SubscriptionHealth(subscription.status, nodes: subscription.status == nil ? nil : subscription.nodes, now: now)
        guard let status = subscription.status, health.verdict == .problem || health.verdict == .attention else { return nil }
        let id = "sub:" + subscription.name
        if let error = status.lastError {
            let reason = subscription.failure ?? error
            // What is still in use, when the core kept the last nodes it fetched.
            let kept = status.lastFetchDate.flatMap { fetched in
                subscription.nodes > 0 ? L("仍在用 \(DisplayFormat.date(fetched, now: now)) 获取的 \(DisplayFormat.count(subscription.nodes)) 个节点") : nil
            }
            // The problem board's sentence already names the subscription ("订阅「X」的地址不存在").
            let named = reason.contains(name) ? reason : String(format: L("%@ 更新失败：%@"), name, reason)
            let text = named + (kept.map { L("，") + $0 } ?? "")
            return Exception(id: id, verdict: .problem, text: text, help: error, action: .update)
        }
        if subscription.nodes == 0, status.lastFetchDate != nil {
            return Exception(id: id, verdict: .attention, text: String(format: L("%@ 筛选后没有节点"), name), action: .edit(subscription.name))
        }
        if let date = status.expiryDate, let verdict = SubscriptionHealth.expiry(date, now: now) {
            let day = DisplayFormat.date(date, now: now)
            let text = verdict == .problem ? String(format: L("%@ 已于 %@到期"), name, day) : String(format: L("%@ 将于 %@到期"), name, day)
            return Exception(id: id, verdict: verdict, text: text)
        }
        if let used = status.usedFraction {
            let text = used >= 1 ? String(format: L("%@ 流量已用完"), name)
                : String(format: L("%@ 流量剩余 %@"), name, DisplayFormat.percent(1 - used, rounding: .down))
            return Exception(id: id, verdict: health.verdict, text: text)
        }
        return Exception(id: id, verdict: health.verdict, text: name + " " + health.word)
    }
}

/// The conclusion above the nodes table: the headline and its basis on one line, the
/// exceptions under it, each with its button. A row whose subscription is being updated keeps
/// its place and says so (4 item 5: replaced in place). Rows come and go with the system's
/// animation, never a jump of the table below.
struct NodesConclusionView: View {
    let conclusion: NodesConclusion
    /// The subscriptions are being downloaded again: a failed one's row says so in place.
    let updating: Bool
    let perform: (NodesConclusion.Exception.Action) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DS.inline) {
            if !conclusion.empty {
                // The basis gives way first: the answer stays whole.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: DS.gap) { headline; basis }
                    VStack(alignment: .leading, spacing: 2) { headline; basis }
                }
                .accessibilityElement(children: .combine)
            }
            ForEach(conclusion.exceptions) { exception in
                HStack(spacing: DS.inline) {
                    Image(systemName: exception.verdict == .problem ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(exception.verdict.color).accessibilityHidden(true)
                    Text(verbatim: exception.text).font(DS.body).foregroundStyle(DS.ink).lineLimit(2)
                        .appHelp(exception.help ?? exception.text)
                    Spacer(minLength: DS.inline)
                    if let action = exception.action {
                        if updating && action == .update {
                            HStack(spacing: 4) {
                                ProgressView().controlSize(.small)
                                Text(L("正在更新…")).font(DS.body).foregroundStyle(DS.ink2)
                            }
                        } else {
                            Button(action.title) { perform(action) }
                        }
                    }
                }
                .frame(minHeight: DS.controlHeight)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, DS.gutter).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.default, value: conclusion.exceptions.map(\.id))
    }

    private var headline: some View {
        Text(verbatim: conclusion.headline).font(DS.toolbarTitle).foregroundStyle(DS.ink).lineLimit(1).layoutPriority(1)
    }

    private var basis: some View {
        Text(verbatim: conclusion.basis).font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2).lineLimit(1)
    }
}
