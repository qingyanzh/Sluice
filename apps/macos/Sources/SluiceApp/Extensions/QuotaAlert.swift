import SwiftUI
import SluiceMenuKit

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
    /// The alert as a judgement: used up is a problem, near the line needs attention.
    var verdict: Verdict { exhausted ? .problem : .attention }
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
    static let staleAfter: TimeInterval = 30 * 60

    static func fresh(_ checked: Date?, now: Date) -> Bool {
        guard let checked else { return false }
        return (0...staleAfter).contains(now.timeIntervalSince(checked))
    }
    /// The common lines, offered as one-click choices under the slider.
    static let choices = [80, 90, 95]
    /// Any whole percent in this range; a used-up window alerts on its own.
    static let range = 50...99

    /// 0 means the alerts are off; anything else is kept in `range`.
    static func threshold(_ key: String, _ defaults: UserDefaults = .standard) -> Int {
        guard defaults.object(forKey: key) != nil else { return defaultThreshold }
        return clamped(defaults.integer(forKey: key))
    }

    /// A line people set, a whole percent, written as every percentage is (`DisplayFormat.percent`).
    static func percent(_ line: Int) -> String { DisplayFormat.percent(Double(line) / 100, rounding: .down) }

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
        var facts = [label(advice.account), String(format: L("剩余 %@"), DisplayFormat.percent(Double(left) / 100, rounding: .down))]
        if let reset = advice.quota.resetText(at: now) { facts.append(reset) }
        let suggestion: String
        if let target = advice.target, let remaining = advice.targetRemaining {
            suggestion = String(format: L("可切换到 %@（剩余 %@）"), label(target), DisplayFormat.percent(remaining / 100, rounding: .down))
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
/// window and whose it is, a bar of what is left with the figure and the reset time. It names no
/// account to go to: the list below shows every account's figures (no recommendation the reader
/// can see for themselves).
extension QuotaAdvice {
    /// The alert as the accounts page's one line: “五小时额度即将用完 · a…a@….com 剩余 7%，
    /// 1 小时 30 分钟后重置”.
    func sentence(label: String, now: Date = Date()) -> String {
        let left = max(0, 100 - used)
        let head = String(format: L(exhausted ? "%@已用完" : "%@即将用完"), L(title))
        var text = head + " · " + label
        if !exhausted { text += " " + String(format: L("剩余 %@"), DisplayFormat.percent(left / 100, rounding: .down)) }
        let quota = SavedAccountQuota(title: title, remaining: left, resetsAt: resetsAt, windowMinutes: windowMinutes)
        if let reset = quota.resetText(at: now) { text += L("，") + reset }
        return text
    }
}

struct QuotaAlertNotice: View {
    let advice: QuotaAdvice
    let label: (String) -> String
    var now = Date()

    var body: some View {
        let tone = advice.verdict.color
        let quota = advice.quota
        let left = quota.remaining ?? 0
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "gauge.with.dots.needle.67percent").font(DS.heading).foregroundStyle(tone)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(String(format: L(advice.exhausted ? "%@已用完" : "%@即将用完"), L(quota.title)))
                        .font(DS.bodyStrong).foregroundStyle(DS.ink)
                    Text(label(advice.account)).font(DS.body).foregroundStyle(DS.ink2)
                        .lineLimit(1).truncationMode(.middle)
                }
                HStack(spacing: 12) {
                    QuotaBar(remainingPercent: left, label: L(quota.title)).frame(width: 150)
                    Text(String(format: L("剩余 %@"), DisplayFormat.percent(left / 100, rounding: .down)))
                        .font(DS.bodyStrong.monospacedDigit()).foregroundStyle(tone)
                    if let reset = quota.resetText(at: now) {
                        Text(reset).font(DS.body.monospacedDigit()).foregroundStyle(DS.ink2).lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 12)
        }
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
        // A bell beside the page's one button: the line in its help, not a button of words that
        // read as an action (“额度提醒已关闭”, user 12-17).
        let words = line > 0 ? String(format: L("额度提醒 %@"), QuotaAlertLine.percent(line)) : L("额度提醒已关闭")
        Button { shown.toggle() } label: {
            // The quota's gauge, not a bell: the window's notices are the bell in the same bar.
            Label(words, systemImage: line > 0 ? "gauge.with.dots.needle.67percent" : "gauge.with.dots.needle.bottom.0percent").labelStyle(.iconOnly)
        }
        .modifier(QuotaAlertButtonStyle())
        .actionHelp(words, detail: L("设置当前账号额度用量的提醒阈值"))
        .solidPopover(isPresented: $shown, arrowEdge: .bottom) {
            QuotaAlertEditor(threshold: $threshold, storageKey: storageKey, changed: changed)
        }
    }
}

/// The alert line, set by sliding: whether alerts are on, the line as a large figure with what
/// it means in remaining terms (the cards count what is left), the slider, and the common lines
/// one click away. The system slider supplies its track, focus ring and interaction.
struct QuotaAlertEditor: View {
    @Binding var threshold: Int
    let storageKey: String
    let changed: () -> Void
    /// The line while dragging; written (and alerts re-judged) when the drag ends.
    @State private var draft: Int?

    private var on: Bool { threshold > 0 }
    /// The words around the line: the second ink, faint while alerts are off.
    private var words: Color { on ? DS.ink2 : DS.inkFaint }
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
                    Text("额度提醒").font(DS.bodyStrong).foregroundStyle(DS.ink)
                    Text("当前账号任一额度达到提醒线时提醒，并推荐剩余额度最多的账号")
                        .font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Toggle("额度提醒", isOn: Binding(get: { on }, set: { setOn($0) }))
                    .sluiceSwitch().tint(DS.accent).labelsHidden()
            }
            .padding(.bottom, 16)
            Divider().overlay(DS.hairline)
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("用量达到").font(DS.bodyStrong).foregroundStyle(words)
                    Text("\(Text(verbatim: "\(line)").font(DS.figure).foregroundStyle(on ? DS.ink : DS.inkFaint))\(Text(verbatim: "%").font(DS.body).fontWeight(.semibold).foregroundStyle(words))" as LocalizedStringKey)
                        .liveFigure(Double(line))
                    Text("时提醒").font(DS.bodyStrong).foregroundStyle(words)
                    Spacer(minLength: 8)
                    // A setting, not a reading: no verdict colour.
                    Text(String(format: L("剩余不足 %@"), QuotaAlertLine.percent(100 - line)))
                        .font(DS.body.monospacedDigit()).foregroundStyle(on ? DS.ink2 : DS.inkFaint)
                }
                IntegerSlider(value: Binding(get: { line }, set: { draft = $0 }), range: QuotaAlertLine.range,
                             label: L("额度提醒线")) { value in commit(value) }
                // Common values remain one click away, independently of the system slider.
                HStack(spacing: 4) {
                    Text("常用").font(DS.footnote).foregroundStyle(words).padding(.trailing, 2)
                    Picker(L("常用"), selection: Binding(get: { line }, set: { commit($0) })) {
                        ForEach(QuotaAlertLine.choices, id: \.self) { choice in
                            Text(verbatim: QuotaAlertLine.percent(choice)).tag(choice)
                        }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize().neutralSegments()
                    Spacer(minLength: 8)
                    Text(String(format: L("可设 %@–%@"), QuotaAlertLine.percent(QuotaAlertLine.range.lowerBound), QuotaAlertLine.percent(QuotaAlertLine.range.upperBound)))
                        .font(DS.footnote.monospacedDigit()).foregroundStyle(words)
                }
            }
            .padding(.top, 16)
            // Off: the controls dim themselves; the words go to `inkFaint`, no opacity on text (6.2).
            .disabled(!on)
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

/// The alert line's button: the band's glass in a page's bar, the round symbol elsewhere.
private struct QuotaAlertButtonStyle: ViewModifier {
    @Environment(\.inBand) private var inBand
    func body(content: Content) -> some View {
        if inBand { content } else { content.buttonStyle(RoundIconStyle()) }
    }
}
