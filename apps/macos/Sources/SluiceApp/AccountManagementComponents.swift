import SwiftUI
import SluiceClaudeShared
import SluiceMenuKit

/// The top row of the saved accounts (design-system.md 7.3, 扩展页): how many there are and, in one
/// line, the account open now and what it has left; on the right only what people reach for — add
/// an account, the alert line, and a menu with the rest. It replaced a row of five equal buttons
/// under the extension's switch and version, which put the machinery before the accounts (user
/// 12-17: “账号切换你设计的什么玩意”).
struct SavedAccountsHeader: View {
    let openTitle: LocalizedStringKey
    var addHelp = ""
    var refreshHelp: String? = nil
    /// The accounts saved.
    var count = 0
    /// One line under the count: the account open now and what it has left.
    var summary: String? = nil
    let capture: () -> Void
    let add: () -> Void
    let refresh: () async throws -> AccountRefreshResult
    let open: () -> Void
    /// The alert line's control (`QuotaAlertMenu`, as a bell).
    var extra: AnyView? = nil
    /// Opens the extension's own settings (switch, version, location, update).
    var settings: (() -> Void)? = nil
    @State private var refreshing = false
    @State private var result: String?
    @State private var error: String?

    var body: some View {
        HStack(alignment: .center, spacing: DS.inline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(count == 0 ? L("还没有保存的账号") : String(format: L("%lld 个账号"), count)).font(DS.bodyStrong)
                if let summary {
                    Text(summary).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
                        .appHelp(summary)
                }
            }
            Spacer(minLength: DS.inline)
            // How a refresh went, for a moment, where it was asked for.
            if refreshing {
                ProgressView().controlSize(.mini).accessibilityLabel(L("正在刷新…"))
            } else if let result {
                Text(L(result)).font(DS.footnote).foregroundStyle(error == nil ? DS.ink2 : Verdict.attention.color)
                    .appHelp(error ?? "")
            }
            PrivacyEyeButton(kind: .account)
            if let extra { extra }
            Button("添加账号…", action: add).appHelp(addHelp)
            Menu {
                Button("保存当前账号", action: capture)
                Button("刷新状态") { runRefresh() }.disabled(refreshing).appHelp(refreshHelp ?? "")
                Button(action: open) { Text(openTitle) }
                if let settings {
                    Divider()
                    Button("扩展设置…", action: settings)
                }
            } label: {
                Label("更多", systemImage: "ellipsis").labelStyle(.iconOnly)
            }
            .roundMenu()
            .actionHelp("更多", detail: "保存当前账号、刷新状态、打开应用与扩展设置")
        }
        .task(id: result) {
            guard result != nil else { return }
            do { try await Task.sleep(for: .seconds(error == nil ? 3 : 8)) } catch { return }
            result = nil; error = nil
        }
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
        // Under an hour, minutes alone ("25 分钟后重置", not "0 小时 25 分钟").
        return minutes < 60 ? String(format: L("%lld 分钟后重置"), minutes)
            : String(format: L("%lld 小时 %lld 分钟后重置"), minutes / 60, minutes % 60)
    }

    /// The quota scale's colour (`DS.quotaTint`, its one definition); a quota not read yet
    /// takes the scale's resting colour.
    var tint: Color {
        DS.quotaTint(remaining: (remaining.flatMap { $0.isFinite ? $0 : nil } ?? 100) / 100)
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

/// One saved account as one row of the accounts page's list (design-system.md 7.3, 扩展页): the
/// account, each quota in its column (what is left over its bar, and when it resets), the reset
/// cards, when the figures were read, and the switch (or 当前登录) with the account's other
/// commands in its menu. Every row of a list lines up under the same column titles
/// (`SavedAccountsGrid`), so the titles are said once and the figures read down a column.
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
    var refreshUnavailableHelp = "账号登录后可刷新"
    var resetCards: [SavedResetCard]? = nil
    var resetCardCount: Int? = nil
    var tokenNote: String? = nil
    var tone: HeroTone = .blue
    let refresh: () async throws -> Void
    let rename: () -> Void
    let remove: () -> Void
    let activate: () -> Void

    @Environment(\.savedAccountColumns) private var columns
    @PrivacySetting private var privacy
    @State private var showingResetCards = false
    @State private var refreshing = false
    @State private var refreshResult: String?
    @State private var refreshError: String?

    /// The quota for each column title of the list; a column this account has no reading for
    /// stays empty. Without a list around it (a row on its own), the account's own quotas.
    private var shownQuotas: [SavedAccountQuota?] {
        let titles = columns?.quotaTitles ?? quotas.map(\.title)
        return titles.map { title in quotas.first { $0.title == title } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SavedAccountColumns(quotaCount: shownQuotas.count) {
                account
                if let usageNote {
                    Text(L(usageNote)).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(2)
                        .layoutValue(key: RowColumnSpan.self, value: shownQuotas.count)
                        .appHelp(L(usageNote))
                } else {
                    ForEach(Array(shownQuotas.enumerated()), id: \.offset) { _, quota in SavedAccountQuotaCell(quota: quota) }
                }
                actions
            }
            if showsFacts { factsLine }
        }
        .padding(.vertical, 4)
        .contextMenu { commands }
        .accessibilityElement(children: .contain)
    }

    // MARK: cells

    private var account: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Emails masked when 账号 is hidden (`PrivacyDisplay`), the help too: hover never reveals.
            let label = privacy.account(self.label)
            Text(label).font(DS.body).lineLimit(1).truncationMode(.middle).appHelp(label)
            // The plan, the note and when the figures were read: one quiet line (the reading
            // time had a line of its own with 重置卡 0 张, which said nothing).
            // Nothing read yet says so here, on the row's second line (a line of its own made
            // the row taller than the others).
            let unread = usageNote == nil && checkedAt == nil && resetCardCount == nil && resetCards == nil
            let updated = checkedAt.map { String(format: L("%@ 更新"), DisplayFormat.moment($0)) } ?? (unread ? L("尚未读取额度") : nil)
            let second = [plan.map { $0.prefix(1).uppercased() + String($0.dropFirst()) } ?? "", privacy.account(detail),
                          usageNote == nil ? updated ?? "" : ""].filter { !$0.isEmpty }
            // A failed refresh takes this line's place: the row keeps its height.
            if let usageError {
                Label(L(usageError), systemImage: "exclamationmark.triangle.fill").labelStyle(.titleAndIcon)
                    .font(DS.footnote).foregroundStyle(Verdict.attention.color)
                    .lineLimit(1).truncationMode(.tail).appHelp(L(usageError))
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
                Text(String(format: L("%d 张"), resetCardCount ?? resetCards?.reduce(0) { $0 + $1.count } ?? 0)).monospacedDigit()
                Image(systemName: "chevron.down").imageScale(.small).foregroundStyle(DS.ink2)
            }
        }
        .buttonStyle(.plain)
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
        HStack(spacing: DS.inline) {
            if let currentBadge {
                Text(L(currentBadge)).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize()
            } else {
                Button("切换", action: activate).disabled(!canSwitch).appHelp("退出并切换账号")
            }
            Menu { commands } label: {
                Label("更多", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .roundMenu()
            .actionHelp("更多", detail: "刷新用量、修改备注或移除账号")
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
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
    static func compactDate(_ date: Date) -> String { DisplayFormat.dateTime(date) }
}

/// One quota in its column: what is left (or 已用完) with the reset time on its line, the bar
/// under them. A column the account has no such quota for shows "—".
struct SavedAccountQuotaCell: View {
    let quota: SavedAccountQuota?
    var body: some View {
        if let quota {
            // The figure, the bar, then the reset time on its own line: a column is narrow on a
            // narrow window, and a countdown beside the figure was cut short there.
            VStack(alignment: .leading, spacing: 4) {
                figure(quota)
                // Not read yet: the empty track, not a bar's resting sliver.
                if quota.remaining == nil {
                    Capsule().fill(.quaternary).frame(height: 4).accessibilityHidden(true)
                } else {
                    QuotaBar(remainingPercent: quota.remaining, label: quota.title)
                }
                // The schedule wakes this view each minute; the countdown is from the real render
                // time, not the minute's start.
                TimelineView(.everyMinute) { _ in
                    QuotaResetText(quota: quota, now: Date())
                        .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        .appHelp(quota.resetsAt.map { DisplayFormat.dateTime($0) } ?? "")
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(L(quota.title))
        } else {
            Text(DisplayFormat.none).font(DS.footnote).foregroundStyle(DS.inkFaint)
        }
    }

    /// The quota's name and what is left on one line: each cell says what it is, so the list
    /// needs no row of column titles above it.
    @ViewBuilder private func figure(_ quota: SavedAccountQuota) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(quota.title).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
            Spacer(minLength: 4)
            if let left = quota.remaining, left <= 0 {
                Text("已用完").foregroundStyle(Verdict.problem.color)
            } else if quota.remaining != nil {
                Text(quota.leftText).monospacedDigit()
            } else {
                Text(DisplayFormat.none).foregroundStyle(DS.inkFaint)
            }
        }
    }
}

/// The saved accounts as one list under shared column titles: the account, each quota the list's
/// accounts have (in the order first seen), and the actions; each row's reading time, reset
/// cards and errors are a line under it (`SavedAccountCard.factsLine`). The grouped form caps
/// its width, so columns for those too would squeeze the quotas (checked in the VM, 12-12).
struct SavedAccountsGrid<Content: View>: View {
    var quotaTitles: [String] = [L("五小时额度"), L("周额度")]
    @ViewBuilder var content: Content

    /// No row of column titles: each quota cell names itself (`SavedAccountQuotaCell`).
    var body: some View {
        content.environment(\.savedAccountColumns, SavedAccountsLayout(quotaTitles: quotaTitles))
    }

    /// The quota titles of a list's accounts, in the order first seen (a reading for a window
    /// only some accounts have still gets its column).
    static func titles(_ quotas: [[SavedAccountQuota]]) -> [String] {
        var seen: [String] = []
        for title in quotas.joined().map(\.title) where !seen.contains(title) { seen.append(title) }
        return seen.isEmpty ? [L("五小时额度"), L("周额度")] : seen
    }
}

struct SavedAccountsLayout: Equatable {
    let quotaTitles: [String]
}

private struct SavedAccountColumnsKey: EnvironmentKey { static let defaultValue: SavedAccountsLayout? = nil }
extension EnvironmentValues {
    var savedAccountColumns: SavedAccountsLayout? {
        get { self[SavedAccountColumnsKey.self] }
        set { self[SavedAccountColumnsKey.self] = newValue }
    }
}

/// The accounts list's columns, the same for the titles and every row so they line up: the
/// account and each quota share what the row has left by weight; the actions have a fixed width.
struct SavedAccountColumns<Content: View>: View {
    let quotaCount: Int
    @ViewBuilder var content: Content
    var body: some View {
        RowColumns(columns: [.flex(1.3)] + Array(repeating: .flex(1), count: quotaCount) + [.fixed(120)]) { content }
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

    init(remaining: Double?, label: String = "", fillsUsed: Bool = false) {
        self.remaining = remaining; self.label = label; self.fillsUsed = fillsUsed
    }
    /// A quota its provider reports as percent left, 0–100 (account quotas).
    init(remainingPercent: Double?, label: String = "") {
        self.init(remaining: remainingPercent.map { $0 / 100 }, label: label)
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
        ThemeBar(fraction: shown, fill: onHero ? Color.white : tint)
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
                    Text("未获取").foregroundStyle(DS.ink2)
                }
            }.font(DS.body)
            QuotaBar(remainingPercent: quota.remaining, label: quota.title)
            if !compact {
                // The schedule wakes this view; its date is the minute's start, up to 59 s
                // before a newly received quota. Countdown from the real render time.
                TimelineView(.everyMinute) { _ in
                    QuotaResetText(quota: quota, now: Date())
                        .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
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


/// A thin bar in the theme's colours: a track in the system's faint fill, the share filled in
/// `fill` with rounded ends, the system linear bar's height. One drawing for every share and
/// quota bar, so none falls back to the system accent.
struct ThemeBar: View {
    let fraction: Double
    let fill: Color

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
        .frame(height: 4)
        .animation(.easeOut(duration: 0.2), value: fraction)
    }
}


extension EnvironmentValues {
    /// The time a quota countdown is read at; nil is now. Snapshots pin it, so the text does not
    /// drift with how long a run takes (12-14).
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
