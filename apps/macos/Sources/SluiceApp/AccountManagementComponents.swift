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
            Button("保存当前账户", action: capture).glassButton()
            Button("添加账号…", action: add).glassButton(prominent: true).help(addHelp)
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
                Text("刷新中…").hidden()
                Text("已刷新").hidden()
                Text("已检查").hidden()
                Text("刷新失败").hidden()
                Text("部分成功").hidden()
                if refreshing { Text("刷新中…") }
                else if let result { Text(L(result)).foregroundStyle(error == nil ? DS.ok : DS.warn) }
                else { Text(title) }
            }
            .fixedSize()
        }
        .glassButton()
        .disabled(refreshing || unavailableHelp != nil)
        .help(error ?? unavailableHelp ?? idleHelp ?? "")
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
        let minutes = Int(ceil(resetsAt.timeIntervalSince(now) / 60))
        if windowMinutes == 10_080 && minutes >= 1_440 {
            return String(format: L("%lld 天 %lld 小时 %lld 分钟后重置"),
                          minutes / 1_440, minutes % 1_440 / 60, minutes % 60)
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
    @State private var resetCardsExpanded = false
    let refresh: () async throws -> Void
    let rename: () -> Void
    let remove: () -> Void
    let activate: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(label).font(DS.labelStrong).lineLimit(1).truncationMode(.middle).help(label)
                    Spacer(minLength: 0)
                    if let plan, !plan.isEmpty {
                        Text(plan.prefix(1).uppercased() + String(plan.dropFirst()))
                            .font(DS.smallStrong).foregroundStyle(DS.accent)
                            .lineLimit(1).layoutPriority(1)
                            .padding(.horizontal, 10).frame(height: 24)
                            .background(DS.accent.opacity(0.10), in: Capsule())
                            .overlay(Capsule().strokeBorder(DS.accent.opacity(0.22), lineWidth: 0.5))
                            .help(plan)
                    }
                    if let currentBadge { StatusBadge(text: currentBadge, tone: DS.accent).fixedSize() }
                }.frame(minHeight: 24)
                Text(detail).font(DS.caption).foregroundStyle(DS.ink2)
                    .lineLimit(1, reservesSpace: true).truncationMode(.middle).textSelection(.enabled).help(detail)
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
                        .help(checkedAt.formatted(date: .complete, time: .shortened))
                } else { Text("用量尚未获取").foregroundStyle(DS.ink3) }
                if let usageError {
                    Text(L(usageError)).foregroundStyle(DS.warn).help(L(usageError))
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
                                            .help(expiry.formatted(date: .complete, time: .complete))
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
                        .disabled(!canSwitch).help("退出并切换账号")
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass()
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
/// strong well, filled by what remains, in the quota scale (`DS.quotaTint`: green with plenty
/// left, blue from half, red under a fifth), so the same share left looks the same everywhere.
/// A quota used up is one plain light grey bar: nothing left to show, and no alarm colour.
struct QuotaBar: View {
    /// Percent left, 0–100; nil draws the empty track (not fetched yet).
    let remaining: Double?
    var label = ""
    /// Fill with what is used instead of what is left (subscription traffic); the colour still
    /// follows what is left, so the bar turns blue and then red as the plan runs out.
    var fillsUsed = false
    var body: some View {
        if let remaining, remaining <= 0 {
            Capsule().fill(Color.primary.opacity(0.08)).frame(height: 6)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityValue(L("已用完"))
        } else if let remaining {
            GeometryReader { geometry in
                Capsule().fill(DS.quotaTint(remaining: remaining).opacity(0.14))
                    .overlay(alignment: .leading) {
                        Capsule().fill(DS.quotaTint(remaining: remaining))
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
                TimelineView(.everyMinute) { context in
                    Text(quota.resetText(at: context.date) ?? "")
                        .font(DS.caption).monospacedDigit().foregroundStyle(DS.ink3)
                        .lineLimit(1, reservesSpace: true)
                        .help(quota.resetsAt?.formatted(date: .complete, time: .shortened) ?? "")
                        .accessibilityHidden(quota.resetsAt == nil)
                }
            }
        }
    }
}
