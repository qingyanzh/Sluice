import SwiftUI
import SluiceMenuKit
import SluiceClaudeShared
import SluiceCodexShared

extension ClaudeBilling {
    var renewalText: String? {
        if appStore == true { return "App Store" }
        if let ending { return String(format: L("%@ 到期"), DisplayFormat.billingDate(ending)) }
        return charge.map { DisplayFormat.billingDate($0) }
    }
}

struct CurrentAccountCard: View {
    let email: String
    let plan: String?
    let checked: Date?
    let quotas: [SavedAccountQuota]
    var claude: ClaudeAccountDetails?
    var subscription: ChatGPTSubscription?
    var session: ClaudeSession?
    var cancellation: (String, Date?)?
    let fields: [(String, String?)]
    let advice: QuotaAdvice?
    let target: String?
    @Environment(\.quotaClock) private var clock

    static func credits(_ count: Int?, expiry: Date?) -> String? {
        guard let count else { return nil }
        return join("×" + String(count), expiry.map { String(format: L("%@ 到期"), DisplayFormat.billingDate($0)) })
    }

    static func join(_ values: String?...) -> String? {
        let text = values.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return text.isEmpty ? nil : text
    }

    static func period(_ raw: String?) -> String? {
        switch raw?.lowercased() {
        case "month", "monthly": L("月付")
        case "year", "annual", "yearly": L("年付")
        default: raw
        }
    }

    var body: some View {
        Section {
            TimelineView(.everyMinute) { context in
                let now = clock ?? context.date
                VStack(alignment: .leading, spacing: DS.gap) {
                    HStack(spacing: DS.inline) {
                        Text(verbatim: email).font(DS.groupTitle).truncationMode(.middle)
                        if let plan {
                            Text(verbatim: plan.uppercased()).font(DS.captionStrong)
                                .padding(.horizontal, DS.inline).padding(.vertical, DS.inline / 2)
                                .background(DS.barTrack, in: Capsule())
                        }
                        caption("当前账号")
                        Spacer()
                        if let checked {
                            Text(verbatim: (now.timeIntervalSince(checked) > SavedAccountCard.staleAfter ? L("已过期") : L("更新于")) + " " + DisplayFormat.moment(checked, now: now))
                                .font(DS.footnote).foregroundStyle(DS.ink2)
                        }
                    }.lineLimit(1)
                    Divider()
                    HStack(alignment: .top, spacing: DS.cardPadding) {
                        window(300, title: "5 小时窗口", now: now)
                        Divider()
                        window(10_080, title: "7 天窗口", now: now)
                        Divider()
                        thirdColumn(now).frame(maxWidth: .infinity, alignment: .leading)
                    }.fixedSize(horizontal: false, vertical: true)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: DS.gap, alignment: .topLeading), count: 4),
                              alignment: .leading, spacing: DS.gap) {
                        ForEach(fields.indices, id: \.self) { index in
                            let field = fields[index]
                            VStack(alignment: .leading, spacing: DS.inline / 2) {
                                caption(field.0)
                                let value = claude != nil && index == 6 ? session.map { DisplayFormat.remaining($0.elapsed(at: now)) } : field.1
                                Text(verbatim: value ?? DisplayFormat.none).font(DS.body)
                                    .lineLimit(2).appHelp(value ?? "")
                            }
                        }
                    }
                    .padding(.vertical, DS.gap)
                    .background(DS.control.padding(.horizontal, -DS.cardPadding))
                    let tip = suggestion(now)
                    HStack(spacing: DS.inline) {
                        Text(verbatim: tip.0).bold().foregroundStyle(cancellation != nil || advice != nil ? Verdict.attention.color : DS.ink).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: tip.1).foregroundStyle(DS.ink2)
                    }.font(DS.body)
                }
                .foregroundStyle(DS.ink).padding(.vertical, DS.inline)
            }
        }
    }

    private func caption(_ title: String) -> some View {
        Text(L(title)).font(DS.accountLabel).foregroundStyle(DS.ink2)
    }

    private func window(_ minutes: Int, title: String, now: Date) -> some View {
        let quota = quotas.first { $0.windowMinutes == minutes } ?? .init(title: title, remaining: nil)
        let reset = quota.resetsAt.map { $0 <= now } == true
        return VStack(alignment: .leading, spacing: DS.inline / 2) {
            caption(title)
            Text(verbatim: reset ? L("已重置") : quota.leftText).font(DS.heroFigure)
            ThemeBar(fraction: reset ? 0 : (quota.remaining ?? 0) / 100, fill: quota.tint, height: DS.meterHeight)
            if reset {
                caption("待刷新")
            } else if let date = quota.resetsAt {
                let seconds = date.timeIntervalSince(now)
                let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: now), to: date).day ?? 0
                let untilReset = seconds >= 86400 ? String(format: L("%lld 天后"), days) :
                    String(format: L("%@ 后"), DisplayFormat.remaining(seconds))
                Text(verbatim: Self.join(L("重置于") + " " + DisplayFormat.moment(date, now: now), untilReset) ?? "")
                    .font(DS.accountLabel).foregroundStyle(DS.ink2)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func thirdColumn(_ now: Date) -> some View {
        VStack(alignment: .leading, spacing: DS.inline / 2) {
            if let claude {
                HStack {
                    caption("7 天窗口构成")
                    Spacer()
                    caption("占限额")
                }
                if let shares = claude.shares, !shares.isEmpty {
                    ForEach(shares.indices, id: \.self) { index in
                        HStack {
                            Text(verbatim: shares[index].name)
                                .frame(width: DS.cardPadding * 4, alignment: .leading).lineLimit(1)
                            ThemeBar(fraction: shares[index].percent / 100, fill: DS.ink2, height: DS.meterHeight)
                            Text(verbatim: DisplayFormat.percent(shares[index].percent / 100, rounding: .down)).monospacedDigit()
                        }.font(DS.body)
                    }
                } else { Text(verbatim: DisplayFormat.none) }
            } else {
                let status = (subscription ?? ChatGPTSubscription()).status(at: now, fallbackPlan: plan)
                let renewal = subscription?.renewalDate(status)
                caption(status == .ending ? "本期到期" : "订阅续费")
                Text(verbatim: renewal.map { DisplayFormat.billingDate($0) } ?? status.title ?? DisplayFormat.none)
                    .font(DS.heroFigure)
                if let subscription, let end = renewal, end > now,
                   let months = ["month": 1, "monthly": 1, "year": 12, "annual": 12, "yearly": 12][subscription.period?.lowercased() ?? ""],
                   let start = Calendar.current.date(byAdding: .month, value: -months, to: end), start <= now {
                    let progress = now.timeIntervalSince(start) / end.timeIntervalSince(start)
                    ThemeBar(fraction: progress, fill: DS.inkFaint, height: DS.meterHeight)
                    let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: now), to: end).day ?? 0
                    let action = status == .ending ? L("不再续费") : L("自动续费")
                    let remaining = days == 0 ? L("今天") : String(format: L("%lld 天后"), days)
                    let elapsed = String(format: L("本期已过 %@"), DisplayFormat.percent(progress, rounding: .down))
                    ViewThatFits(in: .horizontal) {
                        caption(Self.join(action, remaining, elapsed) ?? "").fixedSize()
                        caption(Self.join(action, remaining) ?? "")
                    }.appHelp(elapsed)
                } else if renewal != nil, let state = status.title { caption(state) }
            }
        }
    }

    private func suggestion(_ now: Date) -> (String, String) {
        if let subscription {
            switch subscription.status(at: now, fallbackPlan: plan) {
            case .unpaid: return (L("欠费"), L("检查付款方式"))
            case .expired: return (L("订阅已到期"), L("检查订阅状态"))
            default: break
            }
        }
        if let cancellation {
            return (L("已取消自动续费"), Self.join(cancellation.0, cancellation.1.map { String(format: L("%@ 到期"), DisplayFormat.billingDate($0)) }) ?? "")
        }
        guard QuotaAlertLine.fresh(checked, now: now),
              quotas.contains(where: { $0.remaining != nil }),
              !quotas.contains(where: { ($0.resetsAt ?? .distantFuture) <= now }) else {
            return (L("待刷新"), L("刷新后查看建议"))
        }
        if let advice {
            let reason = L(advice.title) + " · " + advice.quota.leftDescription
            if let target, let left = advice.targetRemaining {
                let available = String(format: L("备用账号至少剩余 %@"), DisplayFormat.percent(left / 100, rounding: .down))
                return (String(format: L("建议切换到 %@"), target), Self.join(reason, advice.quota.resetText(at: now), available) ?? reason)
            }
            return (L("建议保留当前账号"), Self.join(reason, L("暂无可切换账号"), advice.quota.resetText(at: now)) ?? reason)
        }
        return (L("建议保留当前账号"), L("当前额度未触发提醒"))
    }
}
