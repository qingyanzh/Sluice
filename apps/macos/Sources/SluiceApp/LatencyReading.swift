import SwiftUI
import SluiceMenuKit

/// A latency as the app writes it beside a name (design-system.md 6.4, 6.7): the reading alone,
/// its colour saying the verdict, never followed by a word ("412 ms", not "412 ms · 偏慢";
/// 2026-12-11), "失败" for a test that did not pass (its reason is the inspector's 原因 row), "—" before any reading, "正在测试…" while measuring. The words and the
/// verdict come from `Verdict.latency`, the one latency judgement; this adds none.
struct LatencyReading: Equatable {
    enum State: Equatable {
        /// Measured and normal: no verdict to show.
        case normal
        /// Measured and not normal: the text carries the word, coloured by the verdict.
        case judged(Verdict)
        case none
        /// The test passed but there is no round trip to show (the test site closed the
        /// connection): "—" in secondary ink after a neutral dot; the inspector's 原因 row says why.
        case noRoundTrip
        case testing
    }

    let text: String
    let state: State
    /// A new test is running and this is the last reading, shown dimmed (6.4): one rule for every
    /// place a latency is written (the table kept the old reading, the inspector said
    /// "正在测试…" over it).
    var refreshing = false
    /// For VoiceOver and the hover: the reading and that a test is running.
    var spoken: String {
        if state == .noRoundTrip { return L("测试通过，无往返延迟") }
        return refreshing ? text + L("，正在测试…") : text
    }
    /// The reading as a badge writes it: a pass without a round trip carries the tables' neutral
    /// dot before its dash, so it never reads as untested (6.4).
    var badgeText: String { state == .noRoundTrip ? "• " + text : text }

    /// `inTable` is kept for the call sites; every place writes the reading alone now, the
    /// words are counted in the status line (design-system.md 4 item 2). `testing`: with a
    /// last reading it stays, dimmed (`refreshing`); with none the text says it is measuring.
    init(milliseconds: Int?, testing: Bool = false, inTable: Bool = false) {
        if testing && milliseconds == nil { text = L("正在测试…"); state = .testing; return }
        refreshing = testing
        if LatencyClassification(milliseconds: milliseconds) == .noRoundTrip { text = DisplayFormat.none; state = .noRoundTrip; return }
        guard let judged = Verdict.latency(milliseconds) else { text = DisplayFormat.none; state = .none; return }
        if judged.verdict == .ok { text = DisplayFormat.latency(milliseconds: milliseconds); state = .normal; return }
        let timeout = LatencyClassification(milliseconds: milliseconds) == .timeout
        text = timeout ? (judged.word ?? L("失败")) : DisplayFormat.latency(milliseconds: milliseconds)
        state = .judged(judged.verdict)
    }

    /// The verdict colour of a reading that is not normal; nil otherwise.
    var verdict: Verdict? { if case .judged(let verdict) = state { verdict } else { nil } }

    /// The colour in a list or table: normal in text colour, the exceptions in their verdict's,
    /// "—" as a hint, "正在测试…" secondary (no transparency, 6.2).
    var color: Color {
        switch state {
        case .normal: DS.ink
        case .judged(let verdict): verdict.color
        case .none: DS.ink2
        case .noRoundTrip, .testing: DS.ink2
        }
    }
}

/// A latency in a table cell, as the released 2.1.8 drew it (design-system.md 6.4, latency
/// column): a small dot in the verdict's colour (green normal, amber slow, red very slow or timed
/// out) and the reading in the text colour, so the figures read clearly and the dots carry the
/// verdict; a failed test writes "失败" in red. "—" before any reading, no dot; while measuring, the
/// last reading stays dimmed, or "正在测试…" when there is none.
struct LatencyCell: View {
    let milliseconds: Int?
    var testing = false
    /// Why there is no reading, for the hover of "—": the core's state while it does not run
    /// (`Core.coreAbsence`), passed in (a table builds its cells outside the window's environment).
    var absence: String? = nil

    var body: some View {
        // With no reading yet the cell says it is measuring; otherwise the last reading stays, dimmed.
        let reading = LatencyReading(milliseconds: milliseconds, testing: testing, inTable: true)
        let verdict: Verdict? = switch reading.state {
        case .normal: .ok
        case .judged(let verdict): verdict
        case .none, .noRoundTrip, .testing: nil
        }
        let timeout = LatencyClassification(milliseconds: milliseconds) == .timeout
        HStack(spacing: 4) {
            if let verdict { Circle().fill(verdict.color).frame(width: 7, height: 7) }
            // Passed without a round trip: a neutral dot, apart from "—" before any test (6.4).
            // In the selection-aware ink: on a selected row it turns white with the words (it
            // nearly vanished on the blue, VM 12-15).
            else if reading.state == .noRoundTrip { Circle().fill(SelectionInk(base: DS.ink2)).frame(width: 7, height: 7) }
            Text(verbatim: reading.text).monospacedDigit().lineLimit(1)
                .cellForeground(timeout ? Verdict.problem.color : verdict != nil ? DS.ink : reading.state == .testing || reading.state == .noRoundTrip ? DS.ink2 : DS.inkFaint)
        }
        .latencyRefreshing(reading)
        .animation(.easeOut(duration: 0.2), value: testing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(reading.spoken)
        .appHelp(Self.help(reading, absence: absence))
    }

    /// The narrowest a latency column may be: its widest reading ("正在测试…", "• 失败", "• 9999 ms")
    /// in the table's font, the dot and the cell's own room, and the column title with its sort
    /// arrow. A table that shrinks its columns (the inspector opened) must never cut it below this
    /// (VM round 16: the policy page at 1180 pt read "●失" under a cut header).
    static var minimumColumnWidth: CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let digits = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        func width(_ text: String, _ font: NSFont) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        let dot: CGFloat = 7 + 4
        let readings = [width(L("正在测试…"), font), dot + width(L("失败"), font), dot + width(DisplayFormat.latency(milliseconds: 9999), digits)]
        let title = width(L("延迟"), font) + 18
        return (max(readings.max() ?? 0, title) + 16).rounded(.up)
    }

    /// "—" says why it has no figure: the core is not running (or starting), else not tested yet.
    static func help(_ reading: LatencyReading, absence: String?) -> String {
        if reading.state == .noRoundTrip { return L("测试通过，但测试地址不保持连接，没有往返延迟") }
        guard reading.state == .none else { return reading.spoken }
        if let absence { return String(format: L("%@，暂无延迟读数"), absence) }
        return L("尚未测试延迟")
    }
}

extension View {
    /// A reading being measured again: kept, dimmed (6.4). One place for every reading shown
    /// (table, node and group inspectors): the group inspector drew it without, 12-11.
    func latencyRefreshing(_ reading: LatencyReading) -> some View {
        opacity(reading.refreshing ? 0.55 : 1).animation(.easeOut(duration: 0.2), value: reading.refreshing)
    }
}

/// The left of a status line while the core does not run (nodes and policy pages, 7.2): the
/// core's state in its own words (`Core.coreAbsence`), a spinner while it starts. Not an error:
/// secondary ink, no verdict colour. It goes when the core runs; the readings come back with it.
struct CoreAbsenceStatus: View {
    let absence: String
    let starting: Bool

    var body: some View {
        if starting { ProgressView().controlSize(.mini) }
        else { Image(systemName: "power").foregroundStyle(DS.ink2).accessibilityHidden(true) }
        Text(verbatim: absence).lineLimit(1)
            .appHelp(starting ? L("内核就绪后显示延迟读数，可切换节点") : L("内核未运行：读数为上次测试的结果或“—”，切换节点需先启动内核"))
    }
}
