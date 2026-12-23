import AppKit
import SwiftUI
import SluiceMenuKit

/// A source's own row in the nodes table. The whole line is in the help; selecting a subscription opens
/// its details in the inspector (`SubscriptionInspector`).
struct NodeSourceCell: View {
    let section: NodeTableSection
    /// A narrow page: the plan is the inspector's to show.
    var compact = false
    @PrivacySetting private var privacy

    var body: some View {
        let health = SubscriptionHealth(section.status)
        let flagged = section.subscription != nil && (health.verdict == .attention || health.verdict == .problem)
        let expiry = SubscriptionHealth.expiryPart(section.status)
        // A subscription named after its address's host reads as the host does (`PrivacyDisplay`).
        let name = privacy.subscriptionName(subscriptionNodeLabel(section.title), url: section.status?.url ?? "")
        HStack(spacing: 16) {
            // What stays, in order: the name (cut in the middle, never below
            // `PriorityRow.nameMinimum`), the health word, the expiry, then the count; a piece that
            // does not fit is left out whole, never cut.
            PriorityRow(spacing: DS.inline) {
                Text(verbatim: name).font(DS.groupTitle).foregroundStyle(DS.ink)
                    .lineLimit(1).truncationMode(.middle)
                    .layoutValue(key: PriorityRow.Rank.self, value: 900).layoutValue(key: PriorityRow.Shrinks.self, value: true)
                    .layoutValue(key: PriorityRow.Grows.self, value: 500)
                if flagged {
                    Label(health.word, systemImage: health.verdict.mark)
                        .font(DS.captionStrong).foregroundStyle(health.verdict.color).lineLimit(1).fixedSize()
                        .layoutValue(key: PriorityRow.Rank.self, value: 800)
                }
                piece(Localization.count("%lld 个节点", section.status?.nodeCount ?? section.rows.count), separated: false, rank: 100)
                if let skipped = Self.skipped(section.status) { piece(skipped, separated: true, rank: 90) }
                if let expiry { piece(expiry, separated: true, rank: 700) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !compact, let status = section.status, let used = status.usedFraction, let left = Self.left(status) {
                let low = SubscriptionHealth.isLow(remaining: 1 - used)
                HStack(spacing: DS.inline) {
                    ThemeBar(fraction: used, fill: low ? Verdict.attention.fill : DS.mark, height: DS.meterHeight).frame(width: 72)
                    Text(verbatim: String(format: L("剩余 %@"), left)).foregroundStyle(low ? Verdict.attention.color : DS.ink2)
                        .lineLimit(1).fixedSize()
                }
            }
            if let answers = NodeSourceAvailability.text(section) {
                Text(verbatim: answers).foregroundStyle(DS.ink2).lineLimit(1).fixedSize()
            }
        }
        .font(DS.footnote).monospacedDigit()
        .frame(height: DS.cardGroupHeight - DS.tableRowPadding)
        .clipped()
        .appHelp([name, flagged ? section.failure.map { String(format: L("%@：%@"), health.word, $0) } ?? health.word : nil,
                  SubscriptionHealth.summary(section.status, nodes: section.rows.count),
                  Self.skipped(section.status).map { String(format: L("%@，选择此订阅可查看原因"), $0) }]
            .compactMap { $0 }.joined(separator: "\n"))
        .accessibilityElement(children: .combine)
    }

    private func piece(_ text: String, separated: Bool, rank: Int) -> some View {
        Text(verbatim: (separated ? "· " : "") + text).foregroundStyle(DS.ink2).lineLimit(1).fixedSize()
            .layoutValue(key: PriorityRow.Rank.self, value: rank)
    }

    /// The nodes the subscription has that are not in the list.
    static func skipped(_ status: SubscriptionStatus?) -> String? {
        guard let count = status?.leftOut.count, count > 0 else { return nil }
        return String(format: L("已跳过 %lld 个"), count)
    }

    /// What is left of the plan, in bytes.
    static func left(_ status: SubscriptionStatus) -> String? {
        guard let total = status.total, total > 0, let used = status.used else { return nil }
        return DisplayFormat.bytes(unsigned: total > used ? total - used : 0)
    }

    /// A subscription, the nodes added by hand, the chains, a profile's own.
    static func symbol(_ section: NodeTableSection) -> String {
        if section.subscription != nil { return "antenna.radiowaves.left.and.right" }
        switch section.id {
        case "chains": return "link"
        case "manual": return Symbols.node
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
        // the others' symbols made two icon languages in one list.
        ObjectSymbol(symbol: NodeSourceCell.symbol(section), header: header)
    }
}

/// The symbol of a row's object (a node source, a policy group) and of its inspector's header,
/// as the sidebar draws its own: a system symbol in the secondary ink, hierarchical,
/// no coloured tile. Its size follows the text (a row's body text; the header's title style); in
/// a row it turns with the text on the selection (`cellForeground`). State is never the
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

/// How many of a source's measured nodes answer, on its row.
enum NodeSourceAvailability {
    /// "19 / 28 可用", or nil before any node of the source was measured.
    static func text(_ section: NodeTableSection) -> String? {
        let measured = section.rows.compactMap(\.latency)
        guard !measured.isEmpty else { return nil }
        // The one count of answering nodes (`NodeVerdicts`): a pass without a round trip answers too.
        return L("\(DisplayFormat.count(NodeVerdicts(measured).available)) / \(DisplayFormat.count(section.rows.count)) 可用")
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
                if let verdict { Circle().fill(verdict.fill).frame(width: 8, height: 8) }
                Text(LocalizedStringKey(title))
            }
        }
    }
}

/// A node's latest reading in an inspector, one row for the nodes page and the policy page:
/// “最近测试”, the verdict dot and the reading in its colour, dimmed while it is tested again.
struct LatencyReadingRow: View {
    let reading: LatencyReading

    var body: some View {
        LabeledContent("最近测试") {
            HStack(spacing: DS.inline) {
                if let verdict = reading.verdict ?? (reading.state == .normal ? .ok : nil) {
                    Circle().fill(verdict.fill).frame(width: 8, height: 8)
                } else if reading.state == .noRoundTrip {
                    // Passed without a round trip: a neutral dot, so it reads apart from "never tested".
                    Circle().fill(DS.ink2).frame(width: 8, height: 8)
                }
                Text(verbatim: reading.text).monospacedDigit().foregroundStyle(reading.verdict?.color ?? (reading.state == .noRoundTrip ? DS.ink2 : DS.ink))
            }
            // Testing again: the last reading stays, dimmed, as in the table.
            .latencyRefreshing(reading)
            .accessibilityElement(children: .ignore).accessibilityLabel(reading.spoken)
        }
    }
}

/// A link in an inspector that opens another page at an object (a group, a rule, a rule set): in
/// the theme blue, the pointer a hand. A grouped form's label styling would otherwise
/// draw the system link button in the text colour. Every inspector's link is this one.
struct InspectorLink: View {
    let title: String
    var help: String = ""
    /// In the text ink: a name beside an action of its own, which is the blue one.
    var quiet = false
    let action: () -> Void

    var body: some View {
        Button(action: action) { Text(verbatim: title).foregroundStyle(quiet ? DS.ink : AccentRole.link.color) }
            .buttonStyle(.link)
            .pointerStyle(.link)
            .appHelp(help)
    }
}
