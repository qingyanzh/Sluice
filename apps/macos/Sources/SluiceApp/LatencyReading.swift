import SwiftUI
import SluiceMenuKit

/// A latency as the app writes it beside a name (design-system.md 6.4, 6.7, 12.5): the reading
/// alone when it is normal, the reading and its word when it is not ("412 ms · 偏慢"), the word
/// alone for a timeout, "—" before any reading, "正在测试…" while measuring. The words and the
/// verdict come from `Verdict.latency`, the one latency judgement; this adds none.
struct LatencyReading: Equatable {
    enum State: Equatable {
        /// Measured and normal: no verdict to show.
        case normal
        /// Measured and not normal: the text carries the word, coloured by the verdict.
        case judged(Verdict)
        case none
        case testing
    }

    let text: String
    let state: State

    /// `inTable`: a column of readings writes the reading alone, its colour saying the verdict;
    /// the words are counted in the status line (design-system.md 4 item 2).
    init(milliseconds: Int?, testing: Bool = false, inTable: Bool = false) {
        if testing { text = L("正在测试…"); state = .testing; return }
        guard let judged = Verdict.latency(milliseconds) else { text = DisplayFormat.none; state = .none; return }
        if judged.verdict == .ok { text = DisplayFormat.latency(milliseconds: milliseconds); state = .normal; return }
        let timeout = LatencyClassification(milliseconds: milliseconds) == .timeout
        if inTable { text = timeout ? judged.word : DisplayFormat.latency(milliseconds: milliseconds) }
        else { text = timeout ? judged.word : "\(DisplayFormat.latency(milliseconds: milliseconds)) · \(judged.word)" }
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
        case .none: DS.ink3
        case .testing: DS.ink2
        }
    }
}

/// A latency in a table cell, as the released 2.1.8 drew it (design-system.md 6.4, latency
/// column): a small dot in the verdict's colour (green normal, amber slow, red very slow or timed
/// out) and the reading in the text colour, so the figures read clearly and the dots carry the
/// verdict; a timeout writes "超时" in red. "—" before any reading, no dot; while measuring, the
/// last reading stays dimmed, or "正在测试…" when there is none.
struct LatencyCell: View {
    let milliseconds: Int?
    var testing = false

    var body: some View {
        // With no reading yet the cell says it is measuring; otherwise the last reading stays, dimmed.
        let reading = LatencyReading(milliseconds: milliseconds, testing: testing && milliseconds == nil, inTable: true)
        let spoken = LatencyReading(milliseconds: milliseconds, testing: testing)
        let verdict: Verdict? = switch reading.state {
        case .normal: .ok
        case .judged(let verdict): verdict
        case .none, .testing: nil
        }
        let timeout = LatencyClassification(milliseconds: milliseconds) == .timeout
        HStack(spacing: 4) {
            if let verdict { Circle().fill(verdict.color).frame(width: 7, height: 7) }
            Text(verbatim: reading.text).monospacedDigit().lineLimit(1)
                .cellForeground(timeout ? Verdict.problem.color : verdict != nil ? DS.ink : reading.state == .testing ? DS.ink2 : DS.ink3)
        }
        .opacity(testing && milliseconds != nil ? 0.55 : 1)
        .animation(.easeOut(duration: 0.2), value: testing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken.text)
        .appHelp(spoken.text)
    }
}
