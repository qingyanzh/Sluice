import SwiftUI
import SluiceClaudeShared
import SluiceMenuKit

/// The saved accounts' commands, a row at the top of their group: adding and saving on the left,
/// the alert line, refreshing and opening the app on the right (design-system.md 7.3, 扩展页).
struct SavedAccountsHeader: View {
    let openTitle: LocalizedStringKey
    var addHelp = ""
    var refreshHelp: String? = nil
    let capture: () -> Void
    let add: () -> Void
    let refresh: () async throws -> AccountRefreshResult
    let open: () -> Void
    /// A control placed before the refresh button (the quota alert line).
    var extra: AnyView? = nil

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DS.inline) { leading; Spacer(minLength: DS.inline); trailing }
            VStack(alignment: .leading, spacing: DS.inline) {
                HStack(spacing: DS.inline) { leading }
                HStack(spacing: DS.inline) { trailing }
            }
        }
    }

    @ViewBuilder private var leading: some View {
        Button("添加账号…", action: add).appHelp(addHelp)
        Button("保存当前账号", action: capture)
    }

    @ViewBuilder private var trailing: some View {
        if let extra { extra }
        AccountRefreshButton(title: "刷新状态", idleHelp: refreshHelp, refresh: refresh)
        Button(action: open) { Text(openTitle) }
    }
}

private struct AccountRefreshButton: View {
    let title: LocalizedStringKey
    var idleHelp: String? = nil
    var unavailableHelp: String? = nil
    let refresh: () async throws -> AccountRefreshResult
    @State private var refreshing = false
    @State private var result: String?
    @State private var error: String?

    /// How the refresh went: done is fine; one that failed or only partly worked needs a look,
    /// its reason in the tooltip.
    private var outcome: Verdict { error == nil ? .ok : .attention }

    var body: some View {
        Button {
            refreshing = true
            result = nil
            error = nil
            Task {
                do {
                    result = try await refresh() == .checkedLocally ? "已检查" : "已刷新"
                } catch {
                    result = error is AccountRefreshPartialFailure ? "部分成功" : "刷新失败"
                    self.error = L((error as? ClaudeUsage.Failure)?.message ?? error.localizedDescription)
                }
                refreshing = false
            }
        } label: {
            ZStack {
                Text(title).hidden()
                Text("已刷新").hidden()
                Text("已检查").hidden()
                Text("刷新失败").hidden()
                Text("部分成功").hidden()
                // Progress in place, at the button's resting size (design-language: loading feedback
                // stays where the action is and never widens it; a longer title wrapped the header).
                if refreshing { ProgressView().controlSize(.mini).accessibilityLabel(L("正在刷新…")) }
                else if let result { Text(L(result)).foregroundStyle(outcome.color) }
                else { Text(title) }
            }
            .fixedSize()
        }
        .disabled(refreshing || unavailableHelp != nil)
        .appHelp(error ?? unavailableHelp ?? idleHelp ?? "")
        .task(id: result) {
            guard result != nil else { return }
            do { try await Task.sleep(for: .seconds(error == nil ? 3 : 8)) }
            catch { return }
            result = nil
            error = nil
        }
    }
}

/// The saved accounts, each its own group (`SavedAccountCard`), one under another.
struct SavedAccountsGrid<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View { content }
}

struct SavedAccountQuota {
    let title: String
    let remaining: Double?
    var resetsAt: Date? = nil
    var windowMinutes: Int? = nil

    func resetText(at now: Date) -> String? {
        guard let resetsAt else { return nil }
        guard windowMinutes == 300 || windowMinutes == 10_080 else {
            return L("重置：") + SavedAccountCard.compactDate(resetsAt)
        }
        guard resetsAt > now else { return L("等待额度重置") }
        // A reset further away than the window itself is not a countdown worth showing (and a
        // huge value from the service must not trap the Int conversion).
        let seconds = resetsAt.timeIntervalSince(now)
        guard seconds.isFinite, seconds <= Double(windowMinutes ?? 0) * 60 * 2 else { return L("重置：") + SavedAccountCard.compactDate(resetsAt) }
        let minutes = Int(ceil(seconds / 60))
        if windowMinutes == 10_080 && minutes >= 1_440 {
            // Days away, minutes are noise (and do not fit a card column): whole hours, rounded
            // up so the text never promises the reset sooner than it comes.
            let hours = (minutes + 59) / 60
            return hours % 24 == 0 ? String(format: L("%lld 天后重置"), hours / 24)
                : String(format: L("%lld 天 %lld 小时后重置"), hours / 24, hours % 24)
        }
        return String(format: L("%lld 小时 %lld 分钟后重置"), minutes / 60, minutes % 60)
    }

    /// The quota scale's colour (`DS.quotaTint`, its one definition); a quota not read yet
    /// takes the scale's resting colour.
    var tint: Color {
        DS.quotaTint(remaining: remaining.flatMap { $0.isFinite ? $0 : nil } ?? 100)
    }

    /// What is left as a percentage (`DisplayFormat`, design-system.md 6.7): rounded down, so it
    /// never reads 0% or 100% before it is; "—" before it is read.
    var leftText: String { DisplayFormat.percent(remaining.map { $0 / 100 }, rounding: .down) }

    /// `leftText` as the cards' figure: the digits, and the percent sign apart so it can be set
    /// smaller; no sign before it is read.
    var leftFigure: (digits: String, sign: String?) {
        let text = leftText
        guard remaining != nil, text.hasSuffix("%") else { return (text, nil) }
        return (String(text.dropLast()), "%")
    }

    /// The spoken value: "剩余 26%", or that it has not been read.
    var leftDescription: String { remaining == nil ? L("未获取") : String(format: L("剩余 %@"), leftText) }
}

/// One saved account as a group of the accounts page (design-system.md 7.3, 扩展页): its name,
/// plan and whether it is the one in use (else the switch button) on the first row, with its
/// other commands in a menu; then each quota with what is left and when it resets; the reset
/// cards folded; when the figures were read, and refreshing them.
struct SavedAccountCard: View {
    let label: String
    let detail: String
    var plan: String? = nil
    var currentBadge: String? = nil
    let quotas: [SavedAccountQuota]
    var usageNote: String? = nil
    var usageError: String? = nil
    var checkedAt: Date? = nil
    var canSwitch = true
    var canRefresh = true
    var refreshUnavailableHelp = "请先确认账号已登录"
    var resetCards: [SavedResetCard]? = nil
    var resetCardCount: Int? = nil
    /// Tokens this account used in the last 7 days (`TokenUsageStore`), as `TokenReport.tokens` writes it.
    var tokenNote: String? = nil
    /// The service's colour (desktop cards); the page's groups are the system's.
    var tone: HeroTone = .blue
    @State private var resetCardsExpanded = false
    let refresh: () async throws -> Void
    let rename: () -> Void
    let remove: () -> Void
    let activate: () -> Void

    var body: some View {
        Section {
            HStack(spacing: DS.inline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).font(DS.bodyStrong).lineLimit(1).truncationMode(.middle).appHelp(label)
                    if !detail.isEmpty {
                        Text(detail).font(DS.footnote).foregroundStyle(DS.ink2)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled).appHelp(detail)
                    }
                }
                Spacer(minLength: DS.inline)
                if let plan, !plan.isEmpty {
                    Text(plan.prefix(1).uppercased() + String(plan.dropFirst())).foregroundStyle(DS.ink2).lineLimit(1).appHelp(plan)
                }
                if let currentBadge {
                    Label(L(currentBadge), systemImage: "checkmark.circle.fill").foregroundStyle(.tint).labelStyle(.titleAndIcon).fixedSize()
                } else {
                    Button("切换", action: activate).disabled(!canSwitch).appHelp("退出并切换账号")
                }
                Menu {
                    Button("修改备注…", action: rename)
                    Button("移除账号…", role: .destructive, action: remove)
                } label: {
                    Label("更多", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .actionHelp("更多", detail: "修改备注或移除账号")
            }
            ForEach(Array(quotas.enumerated()), id: \.offset) { _, quota in SavedAccountQuotaRow(quota: quota) }
            if let tokenNote {
                LabeledContent("近 7 天 Token") { TokenAmount(text: tokenNote) }
            }
            if usageNote == nil {
                DisclosureGroup(isExpanded: $resetCardsExpanded) { resetCardRows } label: {
                    LabeledContent("额度重置卡") {
                        if let resetCardCount { Text(String(format: L("%d 张"), resetCardCount)).foregroundStyle(DS.ink2) }
                    }
                }
            }
            HStack(spacing: DS.inline) {
                if let usageNote { Text(L(usageNote)).foregroundStyle(DS.ink2) }
                else if let checkedAt {
                    Text(L("更新于：") + DisplayFormat.moment(checkedAt)).foregroundStyle(DS.ink2)
                        .appHelp(DisplayFormat.dateTime(checkedAt))
                } else { Text("用量尚未获取").foregroundStyle(DS.ink2) }
                if let usageError {
                    Label(L(usageError), systemImage: "exclamationmark.triangle.fill").foregroundStyle(Verdict.attention.color)
                        .lineLimit(1).appHelp(L(usageError))
                }
                Spacer(minLength: DS.inline)
                if usageNote == nil {
                    AccountRefreshButton(title: "刷新用量",
                                         unavailableHelp: canRefresh ? nil : L(refreshUnavailableHelp),
                                         refresh: { try await refresh(); return .refreshed })
                }
            }
            .font(DS.footnote)
        }
    }

    @ViewBuilder private var resetCardRows: some View {
        if let resetCards {
            if resetCards.isEmpty {
                Text(L(resetCardCount == nil || resetCardCount == 0 ? "暂无可用重置卡" : "官方未提供重置卡详情")).foregroundStyle(DS.ink2)
            }
            ForEach(Array(resetCards.enumerated()), id: \.offset) { _, card in
                LabeledContent {
                    Text(String(format: L("%d 张"), card.count)).foregroundStyle(DS.ink2)
                } label: {
                    Text(L(card.type))
                    if let expiry = card.expiresAt {
                        Text(L("到期：") + DisplayFormat.dateTime(expiry))
                    } else { Text(L(card.noExpiry ? "无到期限制" : "到期时间未提供")) }
                }
            }
        } else {
            Text(L(resetCardCount == nil ? "重置卡信息未获取" : resetCardCount == 0 ? "暂无可用重置卡" : "官方未提供重置卡详情"))
                .foregroundStyle(DS.ink2)
        }
    }

    /// A day and its time ("11月20日 14:58"), as `DisplayFormat` writes it.
    static func compactDate(_ date: Date) -> String { DisplayFormat.dateTime(date) }
}

struct SavedResetCard {
    let type: String
    let expiresAt: Date?
    var count = 1
    var noExpiry = false
}


/// One quota: name and what is left, a bar in the quota's colour, and when it resets.
/// The one quota bar: account quotas and subscription traffic alike. The system's linear progress
/// bar, tinted in the quota scale (`DS.quotaTint`: the theme blue from 40% left, the released
/// 2.1.8's muted red below), so the same share left looks the same everywhere. A tint on a
/// `ProgressView` holds on macOS 26 (checked in a front window, 2026-12-09) unless the application
/// itself is given an appearance (`ThemeRoot` sets it per window for that reason) or the colour
/// scheme changes after the bar is drawn (hence `.id(scheme)`).
/// A quota used up is an empty bar: nothing left to show, and no alarm colour.
struct QuotaBar: View {
    @Environment(\.onHero) private var onHero
    @Environment(\.colorScheme) private var scheme
    /// Percent left, 0–100; nil draws an empty bar (not fetched yet).
    let remaining: Double?
    var label = ""
    /// Fill with what is used instead of what is left (subscription traffic); the colour still
    /// follows what is left: the theme blue until 60% is used, then red.
    var fillsUsed = false
    var body: some View {
        let left = remaining.map { min(100, max(0, $0)) }
        let shown = left.map { $0 <= 0 ? 0 : fillsUsed ? 100 - $0 : $0 } ?? 0
        ProgressView(value: shown, total: 100)
            .progressViewStyle(.linear)
            .tint(onHero ? Color.white : DS.quotaTint(remaining: left ?? 100))
            // Made again when the appearance changes: after a switch between light and dark at
            // run time the system bar drops its tint for the system accent (checked 2026-12-09).
            .id(scheme)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(left.map { $0 <= 0 ? L("已用完") : String(format: L("剩余 %@"), DisplayFormat.percent($0 / 100, rounding: .down)) } ?? L("未获取"))
    }
}

/// A share as the system's linear progress bar in the theme blue: the activity page's traffic by
/// source, an app's exits.
struct ShareBar: View {
    let fraction: Double
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        // `.id(scheme)`: see `QuotaBar`.
        ProgressView(value: min(1, max(0, fraction))).progressViewStyle(.linear).tint(DS.accent).id(scheme)
    }
}

struct SavedAccountQuotaRow: View {
    let quota: SavedAccountQuota
    /// Leaves out the reset line (the small desktop card).
    var compact = false
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(quota.title)
                Spacer(minLength: 4)
                if quota.remaining != nil {
                    Text(quota.leftDescription).monospacedDigit()
                } else {
                    Text("未获取").foregroundStyle(DS.ink3)
                }
            }.font(DS.body)
            QuotaBar(remaining: quota.remaining, label: quota.title)
            if !compact {
                // The schedule wakes this view; its date is the minute's start, up to 59 s
                // before a newly received quota. Countdown from the real render time.
                TimelineView(.everyMinute) { _ in
                    Text(quota.resetText(at: Date()) ?? "")
                        .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink3)
                        .lineLimit(1, reservesSpace: true)
                        .appHelp(quota.resetsAt.map { DisplayFormat.dateTime($0) } ?? "")
                        .accessibilityHidden(quota.resetsAt == nil)
                }
            }
        }
    }
}


/// A card that is a wallet card in its colour in Dark Cards, and an ordinary card in Clear.
struct WalletCard: ViewModifier {
    let tone: HeroTone
    let dark: Bool
    var padding: CGFloat = DS.cardPadding
    func body(content: Content) -> some View {
        if dark {
            content.heroCard(tone, padding: padding)
        } else {
            content.padding(padding).frame(maxWidth: .infinity, alignment: .leading).glass()
        }
    }
}
