import SwiftUI

/// The account in use is close to a quota limit, and which saved account to move to. Shared by
/// the Claude (`ClaudeQuotaAdvisor`) and ChatGPT (`CodexQuotaAdvisor`) alerts; each service
/// decides from its own readings, the words and the look are the same.
struct QuotaAdvice: Equatable {
    let account: String
    /// Which window, stable across readings ("session", "week", the service's quota name).
    let window: String
    /// The window as the account cards name it ("五小时额度").
    let title: String
    let windowMinutes: Int?
    /// Percent used of that window, 0–100.
    let used: Double
    let resetsAt: Date?
    /// The saved account with the most quota left that is itself under the line, if any.
    let target: String?
    /// The smallest of the target's windows, percent left.
    let targetRemaining: Double?
    var exhausted: Bool { used >= 100 }
    /// The window as the account cards show it (what is left, when it resets).
    var quota: SavedAccountQuota {
        SavedAccountQuota(title: title, remaining: max(0, 100 - used), resetsAt: resetsAt, windowMinutes: windowMinutes)
    }
    /// One alert per account, window, window period and stage (near the line, then used up).
    var identity: String {
        "\(account)|\(window)|\(resetsAt.map { Int($0.timeIntervalSince1970 / 60) } ?? 0)|\(exhausted ? "out" : "near")"
    }
}

/// The alert line, the same choices for every service.
enum QuotaAlertLine {
    static let defaultThreshold = 90
    /// The common lines, offered as one-click choices under the slider.
    static let choices = [80, 90, 95]
    /// Any whole percent in this range; a used-up window alerts on its own.
    static let range = 50...99

    /// 0 means the alerts are off; anything else is kept in `range`.
    static func threshold(_ key: String, _ defaults: UserDefaults = .standard) -> Int {
        guard defaults.object(forKey: key) != nil else { return defaultThreshold }
        return clamped(defaults.integer(forKey: key))
    }

    static func clamped(_ value: Int) -> Int {
        value <= 0 ? 0 : min(range.upperBound, max(range.lowerBound, value))
    }

    /// Where the line is kept while the alerts are off, so turning them on brings it back.
    static func lineKey(_ key: String) -> String { key + ".line" }

    /// Percent left of a window. A window whose reset time has passed is full again: accounts
    /// not in use are not refreshed, so their cached reading predates that reset.
    static func remaining(_ left: Double?, resetsAt: Date?, now: Date) -> Double? {
        guard let left, left.isFinite else { return nil }
        if let resetsAt, resetsAt <= now { return 100 }
        return min(100, max(0, left))
    }
}

enum QuotaAlertText {
    /// The words of a quota alert, the same in the system notification, the event list and the
    /// accounts page: what (which window, near its end or used up), whose, how much is left and
    /// when it resets, and where to go. Counted as what is left, as the account cards count it.
    static func text(_ advice: QuotaAdvice, service: String, label: (String) -> String, now: Date = .now) -> (title: String, hint: String) {
        let title = String(format: L(advice.exhausted ? "%@ %@已用完" : "%@ %@即将用完"), service, L(advice.title))
        let left = Int(max(0, 100 - advice.used).rounded(.down))
        var facts = [label(advice.account), String(format: L("剩余 %lld%%"), left)]
        if let reset = advice.quota.resetText(at: now) { facts.append(reset) }
        let suggestion: String
        if let target = advice.target, let remaining = advice.targetRemaining {
            suggestion = String(format: L("可切换到 %@（剩余 %lld%%）"), label(target), Int(remaining.rounded(.down)))
        } else {
            suggestion = L("其他已保存账号的额度也不足")
        }
        return (title, facts.joined(separator: " · ") + "\n" + suggestion)
    }
}

/// Posts each alert once per window period and stage: to the notice strip and as a system
/// notification. Each service keeps its own record of what it already said.
@MainActor struct QuotaAlertRecord {
    let defaults: UserDefaults
    let key: String

    /// True the first time this alert is seen.
    func firstTime(_ advice: QuotaAdvice) -> Bool {
        var seen = defaults.stringArray(forKey: key) ?? []
        guard !seen.contains(advice.identity) else { return false }
        seen.append(advice.identity)
        defaults.set(Array(seen.suffix(50)), forKey: key)
        return true
    }
}

/// The quota alert on an accounts page: a measured quantity shown as one, not a sentence. The
/// window and whose it is, a bar of what is left with the figure and the reset time, then where
/// to go; one short action ("切换账号") whose target the line above names.
struct QuotaAlertNotice: View {
    let advice: QuotaAdvice
    let label: (String) -> String
    var switchAccount: (() -> Void)?
    var now = Date()

    var body: some View {
        let tone = advice.exhausted ? DS.fail : DS.warn
        let quota = advice.quota
        let left = quota.remaining ?? 0
        HStack(alignment: .center, spacing: 12) {
            AlertBadge(tone: tone, icon: "gauge.with.dots.needle.67percent")
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(String(format: L(advice.exhausted ? "%@已用完" : "%@即将用完"), L(quota.title)))
                        .font(DS.labelStrong).foregroundStyle(DS.ink)
                    Text(label(advice.account)).font(DS.small).foregroundStyle(DS.ink3)
                        .lineLimit(1).truncationMode(.middle)
                }
                HStack(spacing: 12) {
                    QuotaBar(remaining: left, label: L(quota.title)).frame(width: 150)
                    Text(String(format: L("剩余 %lld%%"), Int(left.rounded(.down))))
                        .font(DS.smallStrong.monospacedDigit()).foregroundStyle(tone)
                    if let reset = quota.resetText(at: now) {
                        Text(reset).font(DS.small.monospacedDigit()).foregroundStyle(DS.ink3).lineLimit(1)
                    }
                }
                Group {
                    if let target = advice.target, let remaining = advice.targetRemaining {
                        Text(String(format: L("%@ 剩余 %lld%%，可切换使用"), label(target), Int(remaining.rounded(.down))))
                    } else {
                        Text(L("其他已保存账号的额度也不足"))
                    }
                }
                .font(DS.small).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 12)
            if let switchAccount, advice.target != nil {
                Button("切换账号", action: switchAccount).glassButton(prominent: true).environment(\.onCard, false)
            }
        }
        .padding(.vertical, 12).padding(.leading, 12).padding(.trailing, 12)
        .modifier(AlertSurface(tone: tone))
        .accessibilityElement(children: .contain)
    }
}

/// "额度提醒 90%" beside the saved accounts' title. It opens `QuotaAlertEditor`: a switch and
/// a slider for any line from 50% to 99%. `changed` re-judges the alert once a value is set.
struct QuotaAlertMenu: View {
    @Binding var threshold: Int
    /// The defaults key of `threshold`, for remembering the line while the alerts are off.
    let storageKey: String
    let changed: () -> Void
    @State private var shown = false

    var body: some View {
        let line = QuotaAlertLine.clamped(threshold)
        Button { shown.toggle() } label: {
            Text(line > 0 ? String(format: L("额度提醒 %lld%%"), line) : L("额度提醒已关闭")).monospacedDigit()
        }
        .buttonStyle(SecondaryCapsuleStyle(chevron: true))
        .fixedSize()
        .appHelp("设置当前账号用到多少额度时提醒")
        .solidPopover(isPresented: $shown, arrowEdge: .bottom) {
            QuotaAlertEditor(threshold: $threshold, storageKey: storageKey, changed: changed)
        }
    }
}

/// The alert line, set by sliding: whether alerts are on, the line as a large figure with what
/// it means in remaining terms (the cards count what is left), the slider, and the common lines
/// one click away. The part of the track past the line is tinted amber: that is where it alerts.
struct QuotaAlertEditor: View {
    @Binding var threshold: Int
    let storageKey: String
    let changed: () -> Void
    /// The line while dragging; written (and alerts re-judged) when the drag ends.
    @State private var draft: Int?

    private var on: Bool { threshold > 0 }
    private var line: Int {
        draft ?? (on ? QuotaAlertLine.clamped(threshold)
                     : QuotaAlertLine.clamped(UserDefaults.standard.integer(forKey: QuotaAlertLine.lineKey(storageKey))).nonZero
                       ?? QuotaAlertLine.defaultThreshold)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                IconTile(symbol: "gauge.with.dots.needle.67percent", on: on, size: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text("额度提醒").font(DS.labelStrong).foregroundStyle(DS.ink)
                    Text("当前账号的任一额度用到这条线时提醒，并推荐额度最多的账号")
                        .font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Toggle("额度提醒", isOn: Binding(get: { on }, set: { setOn($0) }))
                    .toggleStyle(.switch).controlSize(.small).tint(DS.accent).labelsHidden()
            }
            .padding(.bottom, 16)
            Divider().overlay(DS.hairline)
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("用到").font(DS.labelStrong).foregroundStyle(DS.ink2)
                    (Text(verbatim: "\(line)").font(DS.figureLarge).foregroundStyle(on ? DS.ink : DS.ink3)
                        + Text(verbatim: "%").font(DS.body).fontWeight(.semibold).foregroundStyle(DS.ink2))
                        .liveFigure(Double(line))
                    Text("时提醒").font(DS.labelStrong).foregroundStyle(DS.ink2)
                    Spacer(minLength: 8)
                    Text(String(format: L("剩余不足 %lld%%"), 100 - line))
                        .font(DS.small.monospacedDigit()).foregroundStyle(on ? DS.warn : DS.ink3)
                }
                AccentSlider(value: Binding(get: { line }, set: { draft = $0 }), range: QuotaAlertLine.range,
                             label: L("额度提醒线"), marks: QuotaAlertLine.choices, alertTail: true) { value in commit(value) }
                // The common lines are one click away; their places are the marks on the track.
                HStack(spacing: 4) {
                    Text("常用").font(DS.caption).foregroundStyle(DS.ink3).padding(.trailing, 2)
                    ForEach(QuotaAlertLine.choices, id: \.self) { choice in
                        Button(String(format: L("%lld%%"), choice)) { commit(choice) }
                            .buttonStyle(QuotaChoiceStyle(selected: choice == line))
                    }
                    Spacer(minLength: 8)
                    Text(String(format: L("可设 %lld%%–%lld%%"), QuotaAlertLine.range.lowerBound, QuotaAlertLine.range.upperBound))
                        .font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
                }
            }
            .padding(.top, 16)
            .disabled(!on)
            .opacity(on ? 1 : 0.45)
            .animation(DS.highlight, value: on)
        }
        .padding(16)
        .frame(width: 360)
    }

    private func setOn(_ value: Bool) {
        if value { threshold = line } else {
            UserDefaults.standard.set(line, forKey: QuotaAlertLine.lineKey(storageKey))
            threshold = 0
        }
        changed()
    }

    private func commit(_ value: Int) {
        draft = nil
        let value = QuotaAlertLine.clamped(value)
        guard on, value != threshold else { return }
        withAnimation(DS.spring) { threshold = value }
        changed()
    }
}

private extension Int {
    var nonZero: Int? { self == 0 ? nil : self }
}

/// The common lines under the slider: plain caption figures, the chosen one in the accent on
/// its soft wash, a faint well under the pointer.
private struct QuotaChoiceStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration, selected: selected) }

    private struct Look: View {
        let configuration: ButtonStyleConfiguration
        let selected: Bool
        @State private var hovering = false
        @Environment(\.previewHover) private var previewHover
        var body: some View {
            configuration.label
                .font((selected ? DS.captionStrong : DS.caption).monospacedDigit())
                .foregroundStyle(selected ? DS.accent : DS.ink2)
                .padding(.horizontal, 8).frame(height: 22)
                .background(Capsule().fill(selected ? DS.accent.opacity(0.12) : (hovering || previewHover ? DS.quotaTrack : .clear)))
                .overlay(Capsule().strokeBorder(selected ? DS.accent.opacity(0.25) : .clear, lineWidth: 0.6))
                .pressFeedback(configuration.isPressed)
                .contentShape(Capsule())
                .onHover { hovering = $0 }
                .animation(DS.highlight, value: selected)
                .animation(DS.highlight, value: hovering)
        }
    }
}
