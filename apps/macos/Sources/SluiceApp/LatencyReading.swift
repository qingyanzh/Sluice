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

    init(milliseconds: Int?, testing: Bool = false) {
        if testing { text = L("正在测试…"); state = .testing; return }
        guard let judged = Verdict.latency(milliseconds) else { text = DisplayFormat.none; state = .none; return }
        if judged.verdict == .ok { text = DisplayFormat.latency(milliseconds: milliseconds); state = .normal; return }
        text = LatencyClassification(milliseconds: milliseconds) == .timeout
            ? judged.word : "\(DisplayFormat.latency(milliseconds: milliseconds)) · \(judged.word)"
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

/// A latency in a table cell or a row: the shared reading (`LatencyReading`), with equal-width
/// digits, giving way to the system's selected-row colour.
struct LatencyCell: View {
    let milliseconds: Int?
    var testing = false

    var body: some View {
        let reading = LatencyReading(milliseconds: milliseconds, testing: testing)
        Text(verbatim: reading.text).monospacedDigit().lineLimit(1)
            .cellForeground(reading.color)
            .accessibilityLabel(reading.text)
    }
}
