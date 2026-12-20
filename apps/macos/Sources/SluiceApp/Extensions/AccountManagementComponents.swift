import SwiftUI
import SluiceClaudeShared
import SluiceMenuKit

/// The saved accounts' head: the page's one line, what is in effect now, and under it
/// the one button people come for, adding an account. The rest (hide addresses, the alert line,
/// save the current account, refresh, open the app, the extension's settings) are the page's bar
/// items, not a row of controls above the accounts.
struct SavedAccountsHeader: View {
    let openTitle: LocalizedStringKey
    var addHelp = ""
    var refreshHelp: String? = nil
    /// The accounts saved.
    var count = 0
    /// What is in effect now: the account open and what it has left, or the alert's sentence.
    var summary: String? = nil
    /// The summary is the quota alert (said in the attention colour).
    var alerting = false
    var compact = false
    let capture: () -> Void
    let add: () -> Void
    let refresh: () async throws -> AccountRefreshResult
    let open: () -> Void
    /// The alert line's control (`QuotaAlertMenu`, as a bell).
    var extra: AnyView? = nil
    /// Downloads the extension's latest release, from the bar's menu: hidden in the settings sheet
    /// alone it could no longer be found (user 12-19).
    var checkUpdate: (() -> Void)? = nil
    /// Opens the extension's own settings (switch, version, location, update).
    var settings: (() -> Void)? = nil
    @State private var refreshing = false
    @State private var result: String?
    @State private var error: String?

    var line: String {
        let counted = count == 0 ? L("还没有保存的账号") : String(format: L("%lld 个账号"), count)
        guard let summary else { return counted }
        return alerting ? summary : counted + " · " + summary
    }

    var body: some View {
        Section {} footer: {
            VStack(alignment: .leading, spacing: 8) {
                // The group's title and its one action on one line, as System Settings' lists;
                // a lone button under the summary read as stray (user 12-19).
                HStack(alignment: .firstTextBaseline, spacing: DS.inline) {
                    Text("已保存账号").font(DS.usageLead).foregroundStyle(DS.ink)
                    if compact { Text(verbatim: String(count)).foregroundStyle(DS.ink2) }
                    Spacer(minLength: DS.inline)
                    if count > 0 { Button("添加账号…", action: add).appHelp(addHelp) }
                }
                HStack(alignment: .firstTextBaseline, spacing: DS.inline) {
                    if !compact {
                        Text(count == 0 ? L("暂无已保存账号") : line).font(DS.body)
                            .foregroundStyle(alerting ? Verdict.attention.color : DS.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    // How a refresh went, for a moment, where the page says what is in effect.
                    if refreshing {
                        ProgressView().controlSize(.mini).accessibilityLabel(L("正在刷新…"))
                    } else if let result {
                        Text(L(result)).font(DS.footnote).foregroundStyle(error == nil ? DS.ink2 : Verdict.attention.color)
                            .appHelp(error ?? "")
                    }
                }
                if count == 0 {
                    // Nothing saved: what to do, and both ways to do it (removed 12-18 for a grey
                    // line alone; user 12-19).
                    Text("保存当前账号，或登录其他账号").font(DS.footnote).foregroundStyle(DS.ink2)
                    HStack(spacing: DS.inline) {
                        Button("保存当前账号", action: capture)
                        Button("添加账号…", action: add).appHelp(addHelp)
                    }
                    .padding(.top, 4)
                }
            }
            .padding(.bottom, 4)
        }
        .modifier(PageToolbar(items: barItems))
        .task(id: result) {
            guard result != nil else { return }
            do { try await Task.sleep(for: .seconds(error == nil ? 3 : 8)) } catch { return }
            result = nil; error = nil
        }
    }

    @ViewBuilder private var barItems: some View {
        PrivacyEyeButton(kind: .account)
        if let extra { extra }
        Menu {
            Button("保存当前账号", action: capture)
            Button("刷新状态") { runRefresh() }.disabled(refreshing).appHelp(refreshHelp ?? "")
            Button(action: open) { Text(openTitle) }
            if checkUpdate != nil || settings != nil { Divider() }
            if let checkUpdate { Button("检查扩展更新", action: checkUpdate) }
            if let settings { Button("扩展设置…", action: settings) }
        } label: {
            Label("更多", systemImage: "ellipsis")
        }
        .toolbarMenu(indicator: false)
        .actionHelp("更多", detail: "保存当前账号、刷新状态、打开应用、检查扩展更新与扩展设置")
    }

    private func runRefresh() {
        refreshing = true; result = nil; error = nil
        Task {
            do {
                result = try await refresh() == .checkedLocally ? "已检查" : "已刷新"
            } catch {
                result = error is AccountRefreshPartialFailure ? "部分成功" : "刷新失败"
                self.error = L((error as? ClaudeUsage.Failure)?.message ?? error.localizedDescription)
            }
            refreshing = false
        }
    }
}

struct SavedAccountQuota {
    let title: String
    let remaining: Double?
    var resetsAt: Date? = nil
    var windowMinutes: Int? = nil

    var warning: Double?
    var critical: Double?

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
        // Under an hour, minutes alone ("25 分钟后重置", not "0 小时 25 分钟").
        return minutes < 60 ? String(format: L("%lld 分钟后重置"), minutes)
            : String(format: L("%lld 小时 %lld 分钟后重置"), minutes / 60, minutes % 60)
    }

    var tint: Color {
        guard let remaining, remaining.isFinite else { return DS.barTrack }
        let used = 100 - remaining
        let normal = AccentRole.progress.color
        // Accept paired fractional thresholds as well as percentages. Only convert an
        // unambiguous pair. A lone threshold retains the API's percentage scale.
        let scale: Double
        if let warning, let critical {
            guard warning > 0, warning < critical, critical <= 100 else { return normal }
            scale = critical <= 1 ? 100 : 1
        } else { scale = 1 }
        if let critical, critical > 0, used >= critical * scale { return Verdict.problem.fill }
        if let warning, warning > 0, used >= warning * scale { return Verdict.attention.fill }
        return normal
    }

    /// What is left as a percentage (`DisplayFormat`): rounded down, so it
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

/// One saved account as one row of the accounts page's list: the
/// account, each quota in its column (what is left over its bar, and when it resets), the reset
/// cards, when the figures were read, and the switch (or 当前登录) with the account's other
/// commands in its menu. Every row of a list lines up under the same column titles
/// (`SavedAccountsGrid`), so the titles are said once and the figures read down a column.
struct SavedAccountCard: View {
    @Environment(\.quotaClock) private var clock
    let label: String
    let detail: String
    var plan: String? = nil
    var currentBadge: String? = nil
    let quotas: [SavedAccountQuota]
    var usageNote: String? = nil
    var usageError: String? = nil
    var checkedAt: Date? = nil
    var renewal: String?
    @Environment(\.compactAccounts) private var compactAccounts
    var recent: String?
    var renewalAttention = false
    var canSwitch = true
    var canRefresh = true
    var refreshUnavailableHelp = "账号登录后可刷新"
    var resetCards: [SavedResetCard]? = nil
    var resetCardCount: Int? = nil
    var tokenNote: String? = nil
    var tone: HeroTone = .blue
    let refresh: () async throws -> Void
    let rename: () -> Void
    let remove: () -> Void
    let activate: () -> Void

    @PrivacySetting private var privacy
    @State private var showingResetCards = false
    @State private var refreshing = false
    @State private var refreshResult: String?
    @State private var refreshError: String?

    /// How old a reading may be before the row says it is out of date: the accounts refresh
    /// every 3 minutes (`AccountRefreshSchedule`), so older than this means they stopped.
    static let staleAfter = QuotaAlertLine.staleAfter

    var body: some View {
        // One row of the list (`SavedAccountsGrid`): the account, each quota in its column, then
        // the switch. Before 12-20 each account was a group of full-width quota lines with large
        // red figures; a reading a day old showed as current.
        HStack(alignment: .center, spacing: SavedAccountsGrid<EmptyView>.columnGap) {
            account.frame(maxWidth: .infinity, alignment: .leading)
            if let usageNote {
                Text(L(usageNote)).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(2)
                    .frame(width: SavedAccountsGrid<EmptyView>.quotaWidth * 2 + SavedAccountsGrid<EmptyView>.columnGap, alignment: .leading)
            } else {
                ForEach(Array(quotas.prefix(2).enumerated()), id: \.offset) { _, quota in
                    SavedAccountQuotaCell(quota: quota).frame(width: SavedAccountsGrid<EmptyView>.quotaWidth)
                }
            }
            VStack(alignment: .leading, spacing: DS.inline / 2) {
                Text(verbatim: renewal ?? DisplayFormat.none)
                    .font(DS.body).foregroundStyle(renewalAttention ? Verdict.attention.color : DS.ink)
                if compactAccounts, let recent, recent != DisplayFormat.none {
                    Label { Text(verbatim: recent) } icon: { Image(systemName: "clock") }
                        .font(DS.accountLabel).foregroundStyle(DS.ink2)
                        .appHelp(L("最近使用") + " " + recent)
                        .accessibilityLabel(L("最近使用") + " " + recent)
                }
            }.frame(width: SavedAccountsGrid<EmptyView>.renewalWidth, alignment: .leading)
            if let recent, !compactAccounts {
                Text(verbatim: recent).font(DS.footnote).foregroundStyle(DS.ink2)
                    .frame(width: SavedAccountsGrid<EmptyView>.recentWidth, alignment: .leading)
            }
            actions.frame(width: SavedAccountsGrid<EmptyView>.actionsWidth, alignment: .trailing)
        }
        .padding(.vertical, 4)
        .contextMenu { commands }
        .accessibilityElement(children: .contain)
    }

    /// Over the account's card: who it is (the address, then the plan and when it was read), and
    /// on the right switching to it (or that it is the one open) with its other commands.
    private var header: some View {
        HStack(alignment: .center, spacing: DS.gap) {
            account
            Spacer(minLength: DS.gap)
            if refreshing {
                ProgressView().controlSize(.mini).accessibilityLabel(L("正在刷新…"))
            } else if let refreshResult {
                Text(L(refreshResult)).font(DS.footnote).foregroundStyle(refreshError == nil ? DS.ink2 : Verdict.attention.color)
                    .appHelp(refreshError ?? "")
            }
            actions
        }
        .padding(.top, 8)
    }

    // MARK: cells

    private var account: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Emails masked when 账号 is hidden (`PrivacyDisplay`), the help too: hover never reveals.
            let label = privacy.account(self.label)
            Text(label).font(DS.bodyStrong).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle).appHelp(label)
            // The plan, the note and when the figures were read: one quiet line (the reading
            // time had a line of its own with 重置卡 0 张, which said nothing).
            // Nothing read yet says so here, on the row's second line (a line of its own made
            // the row taller than the others).
            let unread = usageNote == nil && checkedAt == nil && resetCardCount == nil && resetCards == nil
            let updated = checkedAt.map { date in
                let moment = DisplayFormat.moment(date, now: clock ?? .now)
                return compactAccounts ? moment : String(format: L("%@ 更新"), moment)
            } ?? (unread ? L("尚未读取额度") : nil)
            let second = [plan.map { $0.prefix(1).uppercased() + String($0.dropFirst()) } ?? "", privacy.account(detail),
                          usageNote == nil ? updated ?? "" : ""].filter { !$0.isEmpty }
            let stale = usageNote == nil && checkedAt.map { (clock ?? .now).timeIntervalSince($0) > Self.staleAfter } == true
            if let usageError {
                Text(L(usageError)).font(DS.footnote).foregroundStyle(Verdict.attention.color)
                    .lineLimit(1).truncationMode(.tail).appHelp(L(usageError))
            } else if stale, let checkedAt {
                // Out of date: said in words, the figures beside it are this old.
                let head = [plan.map { $0.prefix(1).uppercased() + String($0.dropFirst()) } ?? "", privacy.account(detail)].filter { !$0.isEmpty }
                let expired = String(format: L("已过期 · %@"), DisplayFormat.moment(checkedAt, now: clock ?? .now))
                HStack(spacing: DS.inline / 2) {
                    if !head.isEmpty && !compactAccounts {
                        Text(verbatim: head.joined(separator: " · ") + " ·").foregroundStyle(DS.ink2)
                    }
                    Text(verbatim: expired).foregroundStyle(Verdict.attention.color).layoutPriority(1)
                }
                .font(DS.footnote).lineLimit(1).monospacedDigit()
                .appHelp(L("更新于：") + DisplayFormat.dateTime(checkedAt))
            } else if !second.isEmpty {
                Text(second.joined(separator: " · ")).font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit()
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled).appHelp(second.joined(separator: " · "))
            }
        }
    }

    /// Reset cards there are, a refresh in progress or what it came to, a failure: a line under
    /// the row only then (the reading time is on the account's second line).
    private var showsFacts: Bool {
        let cards = resetCardCount ?? resetCards?.reduce(0) { $0 + $1.count } ?? 0
        return cards > 0 || refreshing || refreshResult != nil
    }

    private var factsLine: some View {
        HStack(spacing: 4) {
            if usageNote == nil && checkedAt == nil && refreshError == nil && resetCardCount == nil && resetCards == nil && !refreshing && refreshResult == nil {
                // Nothing read yet: one phrase, not “更新于 未获取 · 重置卡 —” (VM 12-15).
                Text("尚未读取额度").foregroundStyle(DS.ink2)
            } else {
                if refreshing || refreshResult != nil { updatedText }
                if (resetCardCount ?? resetCards?.reduce(0) { $0 + $1.count } ?? 0) > 0 {
                    Text("重置卡").foregroundStyle(DS.ink2)
                    resetCardButton
                }
            }

            Spacer(minLength: 0)
        }
        .font(DS.footnote).lineLimit(1)
    }

    @ViewBuilder private var resetCardCell: some View {
        let count = resetCardCount ?? resetCards?.reduce(0) { $0 + $1.count }
        if count == nil {
            Text(DisplayFormat.none).foregroundStyle(DS.inkFaint).appHelp(L("重置卡信息未获取"))
        } else if count == 0 && (resetCards ?? []).isEmpty {
            Text(String(format: L("%d 张"), 0)).monospacedDigit().foregroundStyle(DS.ink2)
        } else {
            resetCardButton
        }
    }

    /// The count of reset cards; the cards themselves (type, how many, when they expire) in a
    /// popover from it.
    private var resetCardButton: some View {
        Button { showingResetCards = true } label: {
            HStack(spacing: 2) {
                Image(systemName: "ticket")
                Text(verbatim: String(resetCardCount ?? resetCards?.reduce(0) { $0 + $1.count } ?? 0)).monospacedDigit()
            }
        }
        .buttonStyle(.plain)
        .fixedSize().accessibilityLabel(String(format: L("重置卡 %d 张"), resetCardCount ?? resetCards?.reduce(0) { $0 + $1.count } ?? 0))
        .appHelp(L("额度重置卡"))
        .solidPopover(isPresented: $showingResetCards, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("额度重置卡").font(DS.bodyStrong)
                resetCardRows
            }
            .padding(16).frame(minWidth: 240, alignment: .leading)
        }
    }

    /// When the figures were read, or the refresh in progress and how it went (for a moment).
    @ViewBuilder private var updatedText: some View {
        if refreshing {
            ProgressView().controlSize(.mini).accessibilityLabel(L("正在刷新…"))
        } else if let refreshResult {
            Text(L(refreshResult)).foregroundStyle(refreshError == nil ? DS.ink2 : Verdict.attention.color)
                .appHelp(refreshError ?? "")
        } else if usageNote != nil {
            EmptyView()
        } else if let checkedAt {
            Text(DisplayFormat.moment(checkedAt)).monospacedDigit().foregroundStyle(DS.ink2)
                .appHelp(L("更新于：") + DisplayFormat.dateTime(checkedAt))
        } else {
            Text("未获取").foregroundStyle(DS.ink2)
        }
    }

    private var actions: some View {
        HStack(spacing: DS.inline / 2) {
            if refreshing {
                ProgressView().controlSize(.mini).accessibilityLabel(L("正在刷新…"))
            } else if let refreshResult {
                Text(L(refreshResult)).font(DS.footnote).foregroundStyle(refreshError == nil ? DS.ink2 : Verdict.attention.color)
                    .lineLimit(1).appHelp(refreshError ?? "")
            } else if (resetCardCount ?? resetCards?.reduce(0) { $0 + $1.count } ?? 0) > 0 {
                resetCardButton.font(DS.footnote)
            }
            if let currentBadge {
                Text(L(currentBadge)).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize()
            } else {
                Button("切换", action: activate).fixedSize().disabled(!canSwitch).appHelp("退出并切换账号")
            }
            Menu { commands } label: {
                Label("更多", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .roundMenu()
            .actionHelp("更多", detail: "刷新用量、修改备注或移除账号")
        }
        .font(DS.body)
    }

    /// The account's commands: the row's menu and its right-click menu are this one list.
    @ViewBuilder private var commands: some View {
        if usageNote == nil {
            Button("刷新用量") { runRefresh() }
                .disabled(!canRefresh || refreshing)
                .appHelp(canRefresh ? "" : L(refreshUnavailableHelp))
        }
        Button("修改备注…", action: rename)
        Divider()
        Button("移除账号…", role: .destructive, action: remove)
    }

    private func runRefresh() {
        refreshing = true; refreshResult = nil; refreshError = nil
        Task {
            do {
                try await refresh()
                refreshResult = "已刷新"
            } catch {
                refreshResult = error is AccountRefreshPartialFailure ? "部分成功" : "刷新失败"
                refreshError = L((error as? ClaudeUsage.Failure)?.message ?? error.localizedDescription)
            }
            refreshing = false
            try? await Task.sleep(for: .seconds(refreshError == nil ? 3 : 8))
            refreshResult = nil; refreshError = nil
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
    nonisolated static func compactDate(_ date: Date) -> String { DisplayFormat.dateTime(date) }
}

/// One quota as a row of the account's card, in three aligned columns as Claude's usage page lays
/// them out: the quota's name with when it resets under it, a long thin bar, what is left at the
/// right. The bar has the room between them, so its length reads at a glance.
struct SavedAccountQuotaLine: View {
    let quota: SavedAccountQuota
    var body: some View {
        HStack(alignment: .center, spacing: 32) {
            VStack(alignment: .leading, spacing: 4) {
                Text(quota.title).font(DS.bodyStrong).foregroundStyle(DS.ink).lineLimit(1)
                // The schedule wakes this view each minute; the countdown is from the real render
                // time, not the minute's start.
                // The line's height is held by a hidden line of the same kind of words: an empty
                // line took the Latin font's height, 2 pt under the Chinese one on some Macs (VM CI
                // 12-18), and the row grew when the quota was read.
                ZStack(alignment: .leading) {
                    Text(verbatim: String(format: L("%lld 小时 %lld 分钟后重置"), 1, 1)).hidden()
                    if quota.remaining == nil && quota.resetsAt == nil {
                        Text("未获取")
                    } else {
                        TimelineView(.everyMinute) { _ in
                            QuotaResetText(quota: quota, now: Date())
                                .lineLimit(1)
                                .appHelp(quota.resetsAt.map { DisplayFormat.dateTime($0) } ?? "")
                        }
                    }
                }
                .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
            }
            .frame(width: 210, alignment: .leading)
            Group {
                if quota.remaining == nil {
                    Capsule().fill(DS.barTrack).frame(height: 6).accessibilityHidden(true)
                } else {
                    QuotaBar(remainingPercent: quota.remaining, label: quota.title)
                }
            }
            .frame(maxWidth: .infinity)
            figure.frame(width: 96, alignment: .trailing)
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L(quota.title))
    }

    @ViewBuilder private var figure: some View {
        if let left = quota.remaining, left <= 0 {
            Text("已用完").font(DS.bodyStrong).foregroundStyle(Verdict.problem.color)
        } else if let left = quota.remaining {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("剩余").font(DS.statLabel).foregroundStyle(DS.ink2)
                FigureWithUnit(value: quota.leftText, tone: SubscriptionHealth.isLow(remaining: left / 100) ? Verdict.problem.color : DS.ink)
            }
        } else {
            FigureWithUnit(value: DisplayFormat.none)
        }
    }
}

/// One quota in its column of the accounts list: what is left with when it resets beside it,
/// over a short bar in the quota scale (`DS.quotaTint`), the figure in the text colour (the bar
/// carries the state; red figures read as alarm, user 12-19). A window whose reset time has
/// passed since the reading says so (已重置 · 待刷新) instead of showing the old figure.
struct SavedAccountQuotaCell: View {
    @Environment(\.quotaClock) private var clock
    let quota: SavedAccountQuota
    var body: some View {
        TimelineView(.everyMinute) { context in
            let now = clock ?? context.date
            let reset = quota.resetsAt.map { $0 <= now } ?? false
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    if quota.remaining == nil {
                        Text(verbatim: DisplayFormat.none).foregroundStyle(DS.inkFaint)
                    } else if reset {
                        Text("已重置").foregroundStyle(DS.ink)
                    } else if let left = quota.remaining, left <= 0 {
                        Text("已用完").foregroundStyle(DS.ink)
                    } else {
                        Text(verbatim: quota.leftText).foregroundStyle(DS.ink)
                    }
                    Spacer(minLength: 4)
                    Text(verbatim: reset ? L("待刷新") : Self.shortReset(quota, now: now))
                        .font(DS.footnote).foregroundStyle(DS.ink2)
                }
                .font(DS.body).monospacedDigit().lineLimit(1)
                if reset || quota.remaining == nil {
                    Capsule().fill(DS.barTrack).frame(height: 4)
                } else {
                    ThemeBar(fraction: (quota.remaining ?? 0) / 100, fill: quota.tint, height: 4)
                }
            }
            .appHelp([quota.resetText(at: now), quota.resetsAt.map { L("重置于") + " " + DisplayFormat.dateTime($0) }]
                .compactMap { $0 }.joined(separator: "\n"))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L(quota.title) + "，" + (reset ? L("已重置，待刷新") : quota.leftDescription))
        }
    }

    /// When it resets, short (`DisplayFormat`): the time on the same day ("04:30"), else the day.
    static func shortReset(_ quota: SavedAccountQuota, now: Date) -> String {
        guard let date = quota.resetsAt else { return "" }
        return Calendar.current.isDate(date, inSameDayAs: now) ? DisplayFormat.moment(date, now: now) : DisplayFormat.billingDate(date)
    }
}

/// The saved accounts, each its own group on the page (`SavedAccountCard`). `quotaTitles` is
/// kept for the call sites.
struct SavedAccountsGrid<Content: View>: View {
    @State private var compact = false
    var showRecent = false
    var quotaTitles: [String] = [L("5 小时窗口"), L("7 天窗口")]
    @ViewBuilder var content: Content
    /// The list's columns: each quota and the account's actions keep one width, so the figures
    /// read down a column; the account takes the rest.
    static var minimumWithRecent: CGFloat {
        actionsWidth * 2 + quotaWidth * 2 + renewalWidth + recentWidth + columnGap * 5
    }
    static var recentWidth: CGFloat { 76 }
    static var quotaWidth: CGFloat { 108 }
    static var renewalWidth: CGFloat { 84 }
    static var actionsWidth: CGFloat { 132 }
    static var columnGap: CGFloat { DS.gap }
    var body: some View {
        let minimum = Self.minimumWithRecent
        Section {
            HStack(spacing: Self.columnGap) {
                Text("账号").frame(maxWidth: .infinity, alignment: .leading)
                ForEach(Array(quotaTitles.prefix(2).enumerated()), id: \.offset) { _, title in
                    Text(verbatim: title).frame(width: Self.quotaWidth, alignment: .leading)
                }
                Text("续费").frame(width: Self.renewalWidth, alignment: .leading)
                if showRecent && !compact { Text("最近使用").frame(width: Self.recentWidth, alignment: .leading) }
                Color.clear.frame(width: Self.actionsWidth, height: 1)
            }
            .font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
            .accessibilityHidden(true)
            .onGeometryChange(for: Bool.self) { $0.size.width < minimum } action: { compact = $0 }
            content.environment(\.compactAccounts, compact)
        } footer: {
            Text(L(showRecent ? "额度每 3 分钟刷新，用量来自本机 Claude Code 记录。" : "额度来自 Codex，订阅来自 ChatGPT 账户，每 3 分钟刷新。"))
                .font(DS.accountLabel).foregroundStyle(DS.ink2)
        }
    }

    /// The quota titles of a list's accounts, in the order first seen.
    static func titles(_ quotas: [[SavedAccountQuota]]) -> [String] {
        var seen: [String] = []
        for title in quotas.joined().map(\.title) where !seen.contains(title) { seen.append(title) }
        return seen.isEmpty ? [L("五小时额度"), L("周额度")] : seen
    }
}

struct SavedResetCard {
    let type: String
    let expiresAt: Date?
    var count = 1
    var noExpiry = false
}

/// One quota: name and what is left, a bar in the quota's colour, and when it resets.
/// The one quota bar: account quotas and subscription traffic alike. The system's linear progress
/// bar, tinted in the quota scale (`DS.quotaTint`: the theme blue from 20% left, the released
/// 2.1.8's muted red below), so the same share left looks the same everywhere. A tint on a
/// `ProgressView` holds on macOS 26 (checked in a front window, 2026-12-09) unless the application
/// itself is given an appearance (`ThemeRoot` sets it per window for that reason) or the colour
/// scheme changes after the bar is drawn (hence `.id(scheme)`).
/// A quota used up is an empty bar: nothing left to show, and no alarm colour.
struct QuotaBar: View {
    @Environment(\.onHero) private var onHero
    @Environment(\.colorScheme) private var scheme
    /// The share left, 0–1; nil draws an empty bar (not fetched yet).
    let remaining: Double?
    var label = ""
    /// Fill with what is used instead of what is left (subscription traffic); the colour still
    /// follows what is left (`DS.quotaTint`).
    var fillsUsed = false
    var height: CGFloat = 6

    init(remaining: Double?, label: String = "", fillsUsed: Bool = false, height: CGFloat = 6) {
        self.remaining = remaining; self.label = label; self.fillsUsed = fillsUsed; self.height = height
    }
    /// A quota its provider reports as percent left, 0–100 (account quotas).
    init(remainingPercent: Double?, label: String = "", height: CGFloat = 6) {
        self.init(remaining: remainingPercent.map { $0 / 100 }, label: label, height: height)
    }

    /// The share left, clamped to 0–1.
    private var left: Double? { remaining.map { min(1, max(0, $0)) } }
    /// The bar's colour off the hero: it follows what is left (`DS.quotaTint`).
    var tint: Color { DS.quotaTint(remaining: left ?? 1) }
    /// What a screen reader says for the bar.
    var spokenValue: String {
        left.map { $0 <= 0 ? L("已用完") : String(format: L("剩余 %@"), DisplayFormat.percent($0, rounding: .down)) } ?? L("未获取")
    }

    var body: some View {
        let shown = left.map { $0 <= 0 ? 0 : fillsUsed ? 1 - $0 : $0 } ?? 0
        // Drawn here in the theme's colours: the system's linear bar fell back to the system
        // accent in places (user, 12-12: “订阅条的蓝色也不是主题蓝”).
        ThemeBar(fraction: shown, fill: onHero ? Color.white : tint, height: height)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(spokenValue)
    }
}

/// A share as the system's linear progress bar in the theme blue: the activity page's traffic by
/// source, an app's exits.
struct ShareBar: View {
    let fraction: Double
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        ThemeBar(fraction: fraction, fill: AccentRole.progress.color)
    }
}

/// A thin bar in the theme's colours: a track in the system's faint fill, the share filled in
/// `fill` with rounded ends, the system linear bar's height. One drawing for every share and
/// quota bar, so none falls back to the system accent.
struct ThemeBar: View {
    let fraction: Double
    let fill: Color
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(DS.barTrack)
                .overlay(alignment: .leading) {
                    let share = min(1, max(0, fraction))
                    if share > 0 {
                        Capsule().fill(fill).frame(width: max(geometry.size.height, geometry.size.width * share))
                    }
                }
        }
        // Thin, as a measure beside its figure rather than a block of colour.
        .frame(height: height)
        .animation(.easeOut(duration: 0.2), value: fraction)
    }
}

extension EnvironmentValues {
    /// The time a quota countdown is read at; nil is now. Snapshots pin it, so the text does not
    /// drift with how long a run takes (12-14).
    @Entry var compactAccounts = false
    @Entry var quotaClock: Date? = nil
}

/// "1 小时 30 分钟后重置": the countdown from the real render time, or the pinned one.
struct QuotaResetText: View {
    let quota: SavedAccountQuota
    /// The minute's render time, passed in so each tick is a new value: read inside the body,
    /// SwiftUI skipped the unchanged view and the countdown stood still (review, 12-14).
    let now: Date
    @Environment(\.quotaClock) private var clock
    var body: some View { Text(quota.resetText(at: clock ?? now) ?? "") }
}
