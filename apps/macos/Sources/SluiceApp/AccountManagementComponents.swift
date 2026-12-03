import SwiftUI
import SluiceClaudeShared

struct AccountManagementCard<Controls: View, Details: View>: View {
    let tool: AccountTool
    let subtitle: String
    @ViewBuilder var controls: Controls
    @ViewBuilder var details: Details

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                tool.icon
                VStack(alignment: .leading, spacing: 3) {
                    Text(tool.title).font(DS.heading)
                    Text(subtitle).font(DS.caption).foregroundStyle(DS.ink3)
                }
                Spacer(minLength: 8)
                controls
            }
            details
        }.padding(DS.cardPadding).glass()
    }
}

struct SavedAccountsHeader: View {
    let openTitle: LocalizedStringKey
    var addHelp = ""
    var refreshHelp: String? = nil
    let capture: () -> Void
    let add: () -> Void
    let refresh: () async throws -> AccountRefreshResult
    let open: () -> Void
    /// A control placed before the buttons (the Claude quota alert line).
    var extra: AnyView? = nil

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text("已保存账号").font(DS.heading).fixedSize()
                Spacer(minLength: 8)
                toolbar
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("已保存账号").font(DS.heading)
                toolbar
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            if let extra { extra }
            Button("保存当前账号", action: capture).glassButton()
            Button("添加账号…", action: add).glassButton(prominent: true).appHelp(addHelp)
            AccountRefreshButton(title: "刷新状态", idleHelp: refreshHelp, refresh: refresh)
            Button(action: open) {
                Text(openTitle).frame(minWidth: 94)
            }.glassButton()
        }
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
                else if let result { Text(L(result)).foregroundStyle(error == nil ? DS.ok : DS.warn) }
                else { Text(title) }
            }
            .fixedSize()
        }
        .glassButton()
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

struct SavedAccountsGrid<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: DS.gap, alignment: .top),
                            GridItem(.flexible(), alignment: .top)], spacing: DS.gap) {
            content
        }
    }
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

    var tint: Color {
        guard let remaining, remaining.isFinite else { return DS.accent }
        return DS.quotaTint(remaining: remaining)
    }
}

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
    /// The service's colour: in Dark Cards the account is a wallet card in it.
    var tone: HeroTone = .blue
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.onHero) private var onHero
    @State private var resetCardsExpanded = false
    let refresh: () async throws -> Void
    let rename: () -> Void
    let remove: () -> Void
    let activate: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(label).font(DS.labelStrong).lineLimit(2).truncationMode(.middle).appHelp(label)
                    Spacer(minLength: 0)
                    if let plan, !plan.isEmpty {
                        Text(plan.prefix(1).uppercased() + String(plan.dropFirst()))
                            .font(DS.smallStrong).foregroundStyle(onHero ? Color.white : DS.accent)
                            .lineLimit(1).layoutPriority(1)
                            .padding(.horizontal, 10).frame(height: 24)
                            .background(onHero ? Color.white.opacity(0.2) : DS.accent.opacity(0.10), in: Capsule())
                            .overlay(Capsule().strokeBorder(onHero ? Color.clear : DS.accent.opacity(0.22), lineWidth: 0.5))
                            .appHelp(plan)
                    }
                    if let currentBadge { StatusBadge(text: currentBadge, tone: DS.accent).fixedSize() }
                }.frame(minHeight: 24)
                Text(detail).font(DS.caption).foregroundStyle(DS.ink2)
                    .lineLimit(1, reservesSpace: true).truncationMode(.middle).textSelection(.enabled).appHelp(detail)
                    .accessibilityHidden(detail.isEmpty)
            }
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(quotas.enumerated()), id: \.offset) { _, quota in
                    quotaRow(quota)
                }
            }
            if let tokenNote {
                HStack(spacing: 4) {
                    Text("近 7 天 Token").foregroundStyle(DS.ink2)
                    Spacer(minLength: 4)
                    TokenAmount(text: tokenNote)
                }.font(DS.small)
            }
            HStack(spacing: 6) {
                if let usageNote { Text(L(usageNote)).foregroundStyle(DS.ink2) }
                else if let checkedAt {
                    Text(L("更新于：") + Self.compactDate(checkedAt)).foregroundStyle(DS.ink3)
                        .fixedSize()
                        .appHelp(checkedAt.formatted(date: .complete, time: .shortened))
                } else { Text("用量尚未获取").foregroundStyle(DS.ink3) }
                if let usageError {
                    Text(L(usageError)).foregroundStyle(DS.warn).appHelp(L(usageError))
                }
            }.font(DS.caption).lineLimit(1, reservesSpace: true)
            if usageNote == nil {
                DisclosureGroup(isExpanded: $resetCardsExpanded) {
                    VStack(alignment: .leading, spacing: 8) {
                        if let resetCards {
                            if resetCards.isEmpty {
                                Text(L(resetCardCount == nil || resetCardCount == 0 ? "暂无可用重置卡" : "官方未提供重置卡详情"))
                                    .foregroundStyle(DS.ink3)
                            }
                            ForEach(Array(resetCards.enumerated()), id: \.offset) { _, card in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 4) {
                                        Text(L("类型：") + L(card.type))
                                        Spacer(minLength: 4)
                                        Text(String(format: L("%d 张"), card.count)).fixedSize()
                                    }
                                    if let expiry = card.expiresAt {
                                        Text(L("到期：") + expiry.formatted(date: .numeric, time: .shortened))
                                            .appHelp(expiry.formatted(date: .complete, time: .complete))
                                    } else { Text(L(card.noExpiry ? "无到期限制" : "到期时间未提供")) }
                                }.foregroundStyle(DS.ink2)
                            }
                        } else {
                            Text(L(resetCardCount == nil ? "重置卡信息未获取" : resetCardCount == 0 ? "暂无可用重置卡" : "官方未提供重置卡详情"))
                                .foregroundStyle(DS.ink3)
                        }
                    }.font(DS.caption).padding(.top, 6)
                } label: {
                    HStack {
                        Text("额度重置卡")
                        if let resetCardCount { Text(String(format: L("%d 张"), resetCardCount)).foregroundStyle(DS.ink3) }
                    }.font(DS.small)
                }
            }
            HStack(spacing: 8) {
                if usageNote == nil {
                    AccountRefreshButton(title: "刷新用量",
                                         unavailableHelp: canRefresh ? nil : L(refreshUnavailableHelp),
                                         refresh: { try await refresh(); return .refreshed })
                }
                Spacer(minLength: 0)
                Menu("更多") {
                    Button("修改备注…", action: rename)
                    Button("移除账号…", role: .destructive, action: remove)
                }.glassMenu().actionHelp("更多", detail: "修改备注或移除账号")
                if currentBadge == nil {
                    Button("切换", action: activate).glassButton(prominent: true)
                        .disabled(!canSwitch).appHelp("退出并切换账号")
                }
            }
        }
        .modifier(WalletCard(tone: tone, dark: colorScheme == .dark, padding: 14))
    }

    private func quotaRow(_ quota: SavedAccountQuota) -> some View { SavedAccountQuotaRow(quota: quota) }

    static func compactDate(_ date: Date) -> String {
        date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
    }
}

struct SavedResetCard {
    let type: String
    let expiresAt: Date?
    var count = 1
    var noExpiry = false
}


/// One quota: name and what is left, a bar in the quota's colour, and when it resets.
/// The one quota bar: account quotas and subscription traffic alike. A 6 pt capsule on the
/// light grey track (`DS.quotaTrack`), filled by what remains, in the quota scale (`DS.quotaTint`: blue from 40%
/// left, red below), so the same share left looks the same everywhere.
/// A quota used up is one plain light grey bar: nothing left to show, and no alarm colour.
struct QuotaBar: View {
    @Environment(\.onHero) private var onHero
    /// Percent left, 0–100; nil draws the empty track (not fetched yet).
    let remaining: Double?
    var label = ""
    /// Fill with what is used instead of what is left (subscription traffic); the colour still
    /// follows what is left: blue until 60% is used, then red.
    var fillsUsed = false
    var body: some View {
        if let remaining, remaining <= 0 {
            Capsule().fill(DS.quotaTrack).frame(height: 6)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityValue(L("已用完"))
        } else if let remaining {
            GeometryReader { geometry in
                Capsule().fill(onHero ? Color.white.opacity(0.22) : DS.quotaTrack)
                    .overlay(alignment: .leading) {
                        Capsule().fill(onHero ? Color.white : DS.quotaTint(remaining: remaining))
                            .frame(width: geometry.size.width * min(100, max(0, fillsUsed ? 100 - remaining : remaining)) / 100)
                    }
            }
            .frame(height: 6)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(String(format: L("剩余 %.0f%%"), remaining))
        } else {
            Capsule().strokeBorder(DS.hairline, lineWidth: 0.75).frame(height: 6).accessibilityHidden(true)
        }
    }
}

struct SavedAccountQuotaRow: View {
    let quota: SavedAccountQuota
    /// Leaves out the reset line (the small desktop card).
    var compact = false
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(quota.title)
                Spacer(minLength: 4)
                if let remaining = quota.remaining {
                    Text(String(format: L("剩余 %.0f%%"), remaining)).monospacedDigit()
                } else {
                    Text("未获取").foregroundStyle(DS.ink3)
                }
            }.font(DS.small)
            QuotaBar(remaining: quota.remaining, label: quota.title)
            if !compact {
                // The schedule wakes this view; its date is the minute's start, up to 59 s
                // before a newly received quota. Countdown from the real render time.
                TimelineView(.everyMinute) { _ in
                    Text(quota.resetText(at: Date()) ?? "")
                        .font(DS.caption).monospacedDigit().foregroundStyle(DS.ink3)
                        .lineLimit(1, reservesSpace: true)
                        .appHelp(quota.resetsAt?.formatted(date: .complete, time: .shortened) ?? "")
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
