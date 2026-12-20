import AppKit
import SwiftUI
import SluiceMenuKit

/// A node's name cell: the name in the text colour (whole; cut at its end, with the full name in
/// the help, only when the column cannot hold it, 6.7 item 1) and its server under it in
/// secondary monospaced text, so the row is two lines high as a list of things to choose from.
struct NodeNameCell: View {
    let node: NodeRow

    var body: some View {
        // The name alone, whole; cut at its end only when the column cannot hold it (6.7 1).
        Text(verbatim: node.name).cellForeground(DS.ink).lineLimit(1).truncationMode(.tail)
            .appHelp(node.name)
    }
}

/// A source's own row in the nodes table, one line: its symbol (`NodeSourceIcon`), its name,
/// its health when it is not well (`SubscriptionHealth`: the word and the system's warning symbol
/// in the verdict's colour), and after it in secondary text what the provider reports (how many
/// nodes, how much of the plan is used, what is left and when it ends). The whole line is in the
/// help; selecting a subscription opens its details in the inspector (`SubscriptionInspector`).
struct NodeSourceCell: View {
    let section: NodeTableSection
    @PrivacySetting private var privacy

    var body: some View {
        let health = SubscriptionHealth(section.status)
        let flagged = section.subscription != nil && (health.verdict == .attention || health.verdict == .problem)
        let figures = SubscriptionHealth.summaryParts(section.status, nodes: section.rows.count, expiry: false)
        let expiry = SubscriptionHealth.expiryPart(section.status)
        // What stays, in order (VM rounds 13–15, long English at 1180 pt and Chinese at 992 pt):
        // the name (cut in the middle, never below `PriorityRow.nameMinimum`), the health word, the
        // expiry, then the plan's figures from the first; a piece that does not fit is left out
        // whole, never cut (“2” for “2 nodes”, a lone “·”).
        PriorityRow(spacing: DS.inline) {
            NodeSourceIcon(section: section).layoutValue(key: PriorityRow.Rank.self, value: 1_000)
            // A subscription named after its address's host reads as the host does (`PrivacyDisplay`).
            Text(verbatim: privacy.subscriptionName(subscriptionNodeLabel(section.title), url: section.status?.url ?? "")).font(DS.groupTitle).cellForeground(DS.ink)
                .lineLimit(1).truncationMode(.middle)
                .layoutValue(key: PriorityRow.Rank.self, value: 900).layoutValue(key: PriorityRow.Shrinks.self, value: true)
                .layoutValue(key: PriorityRow.Grows.self, value: 500)
            if flagged {
                Label(health.word, systemImage: health.verdict == .problem ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(DS.body.weight(.medium)).foregroundStyle(health.verdict.color).lineLimit(1).fixedSize()
                    .layoutValue(key: PriorityRow.Rank.self, value: 800)
            }
            ForEach(Array(figures.enumerated()), id: \.offset) { index, part in
                PriorityRow.Piece(text: part, separated: index > 0)
                    .layoutValue(key: PriorityRow.Rank.self, value: 100 - index)
            }
            if let expiry {
                PriorityRow.Piece(text: expiry, separated: !figures.isEmpty)
                    .layoutValue(key: PriorityRow.Rank.self, value: 700)
            }
        }
        .clipped()
        // A source's row is `DS.tableGroupRowHeight`, a step above its nodes'.
        .frame(height: DS.tableGroupRowHeight - DS.tableRowPadding)
        .appHelp([privacy.subscriptionName(subscriptionNodeLabel(section.title), url: section.status?.url ?? ""), flagged ? section.failure.map { String(format: L("%@：%@"), health.word, $0) } ?? health.word : nil,
                  SubscriptionHealth.summary(section.status, nodes: section.rows.count)]
            .compactMap { $0 }.joined(separator: "\n"))
        .accessibilityElement(children: .combine)
    }

    /// A subscription, the nodes added by hand, the chains, a profile's own.
    static func symbol(_ section: NodeTableSection) -> String {
        if section.subscription != nil { return "antenna.radiowaves.left.and.right" }
        switch section.id {
        case "chains": return "link"
        case "manual": return "server.rack"
        default: return "doc.text.fill"
        }
    }

}

/// A source's icon: a subscription's own badge, or the symbol of nodes that belong to none
/// (`NodeSourceCell.symbol`). Node rows have none.
struct NodeSourceIcon: View {
    let section: NodeTableSection
    var header = false

    var body: some View {
        // One kind of icon for every source, the sidebar's: a subscription's letter tile beside
        // the others' symbols made two icon languages in one list (user 12-19: “图标要统一”).
        ObjectSymbol(symbol: NodeSourceCell.symbol(section), header: header)
    }
}

/// The symbol of a row's object (a node source, a policy group) and of its inspector's header,
/// as the sidebar draws its own (3.1, 6.5): a system symbol in the secondary ink, hierarchical,
/// no coloured tile. Its size follows the text (a row's body text; the header's title style); in
/// a row it turns with the text on the selection (`cellForeground`, 6.4). State is never the
/// icon's: a source's problem is the word and warning symbol after its name.
struct ObjectSymbol: View {
    let symbol: String
    /// The inspector's header: a larger text style, no selection to follow.
    var header = false

    var body: some View {
        if header {
            Image(systemName: symbol).symbolRenderingMode(.hierarchical).font(.largeTitle)
                .foregroundStyle(DS.ink2).accessibilityHidden(true)
        } else {
            // One slot for every symbol, so the names after them start together (their widths differ).
            Image(systemName: symbol).symbolRenderingMode(.hierarchical).imageScale(.large)
                .cellForeground(DS.ink2).frame(minWidth: 22).accessibilityHidden(true)
        }
    }
}

/// A source's row in the latency column: how many of its measured nodes answer, plain.
struct NodeSourceAvailability: View {
    let section: NodeTableSection

    /// "19 / 28 可用", or nil before any node of the source was measured.
    static func text(_ section: NodeTableSection) -> String? {
        let measured = section.rows.compactMap(\.latency)
        guard !measured.isEmpty else { return nil }
        // The one count of answering nodes (`NodeVerdicts`): a pass without a round trip answers too.
        return L("\(DisplayFormat.count(NodeVerdicts(measured).available)) / \(DisplayFormat.count(section.rows.count)) 可用")
    }

    var body: some View {
        if let text = Self.text(section) {
            Text(verbatim: text).font(DS.body).monospacedDigit().cellForeground(DS.ink2).lineLimit(1)
        }
    }
}

/// A count of nodes with its verdict's dot (none for 未测试), as the latency column marks a
/// reading: the subscription, group and selection summaries share it.
struct NodeCountRow: View {
    let title: String
    let count: Int
    let verdict: Verdict?

    var body: some View {
        LabeledContent {
            Text(verbatim: L("\(DisplayFormat.count(count)) 个")).monospacedDigit()
        } label: {
            HStack(spacing: DS.inline) {
                if let verdict { Circle().fill(verdict.latencyFill).frame(width: 8, height: 8) }
                Text(LocalizedStringKey(title))
            }
        }
    }
}

/// A node's latest reading in an inspector, one row for the nodes page and the policy page:
/// “最近一次”, the verdict dot and the reading in its colour, dimmed while it is tested again.
struct LatencyReadingRow: View {
    let reading: LatencyReading

    var body: some View {
        LabeledContent("最近一次") {
            HStack(spacing: DS.inline) {
                if let verdict = reading.verdict ?? (reading.state == .normal ? .ok : nil) {
                    Circle().fill(verdict.latencyFill).frame(width: 8, height: 8)
                } else if reading.state == .noRoundTrip {
                    // Passed without a round trip: a neutral dot, so it reads apart from "never tested".
                    Circle().fill(DS.ink2).frame(width: 8, height: 8)
                }
                Text(verbatim: reading.text).monospacedDigit().foregroundStyle(reading.verdict?.latencyColor ?? (reading.state == .noRoundTrip ? DS.ink2 : DS.ink))
            }
            // Testing again: the last reading stays, dimmed, as in the table (6.4).
            .latencyRefreshing(reading)
            .accessibilityElement(children: .ignore).accessibilityLabel(reading.spoken)
        }
    }
}

/// A link in an inspector that opens another page at an object (a group, a rule, a rule set): in
/// the theme blue (6.4 links), the pointer a hand. A grouped form's label styling would otherwise
/// draw the system link button in the text colour (VM, 2026-12-11). Every inspector's link is this one.
struct InspectorLink: View {
    let title: String
    var help: String = ""
    let action: () -> Void

    var body: some View {
        Button(action: action) { Text(verbatim: title).foregroundStyle(AccentRole.link.color) }
            .buttonStyle(.link)
            .pointerStyle(.link)
            .appHelp(help)
    }
}
