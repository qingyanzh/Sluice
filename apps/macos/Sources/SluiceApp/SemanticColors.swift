import AppKit
import SwiftUI

/// Category colours for logs, rules, requests and the dashboard. What each colour may mean is
/// the one table in docs/design-system.md 6.4:
///
/// - Rule types are categories: domain conditions sapphire, address and port conditions
///   teal, app and user-agent conditions violet, rule sets and GEOSITE magenta; logical and
///   catch-all rules (AND/OR/NOT, FINAL, the mode rules) stay neutral.
/// - Outbounds (`outbound`) still colour a policy action in the log's routing lines (DIRECT teal,
///   REJECT red, proxies sapphire). 6.4 gives a policy action no colour and no symbol, only its
///   name in ink: `OutboundTag` (requests, rules) already draws it so; the log is on the backlog
///   in apps/macos/Tests/design-token-backlog.md.
/// - Log levels: errors and warnings are verdicts (red, amber); Sluice's own messages are
///   still sapphire, which 6.4 makes neutral (same backlog).
///
/// Restraint is the rule: names and values stay in ink and a category shows only as a small
/// dot. `network` is kept for charts; protocol badges themselves are neutral.
enum Semantic {
    static func outbound(_ name: String) -> Color {
        switch name.uppercased() {
        // Direct is a route, not a success: teal, apart from the green of checks.
        case "DIRECT": DS.teal
        case "REJECT", "REJECT-DROP", "REJECT-TINYGIF": DS.fail
        default: DS.accent
        }
    }

    static func ruleType(_ type: String) -> Color {
        switch type.uppercased() {
        case "DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "DOMAIN-WILDCARD", "DOMAIN-SET", "DOMAIN-REGEX", "URL-REGEX", "HOST", "HOST-SUFFIX", "HOST-KEYWORD":
            DS.accent
        case "IP-CIDR", "IP-CIDR6", "IP-ASN", "GEOIP", "SRC-IP", "SRC-IP-CIDR", "DEST-PORT", "DST-PORT", "IN-PORT", "SRC-PORT", "PROTOCOL", "SUBNET":
            DS.teal
        case "PROCESS-NAME", "PROCESS-BUNDLE", "PROCESS-PATH", "USER-AGENT", "SRC-PROCESS":
            DS.violet
        case "RULE-SET", "GEOSITE", "DOMAIN-SET-REMOTE":
            DS.magenta
        default:
            DS.ink2
        }
    }

    static func network(_ name: String) -> Color {
        switch name.uppercased() {
        case "HTTP", "HTTPS", "GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS", "CONNECT": DS.magenta
        case "UDP", "QUIC": DS.teal
        default: DS.ink2
        }
    }
}

/// A log level as people read it, with its colour.
enum LogLevel: Equatable {
    case error, warning, info, debug, app

    init(_ raw: String) {
        switch raw.uppercased() {
        case "ERROR", "FATAL", "CRITICAL", "ALERT", "EMERG", "EMERGENCY": self = .error
        case "WARN", "WARNING": self = .warning
        case "DEBUG", "TRACE": self = .debug
        case "APP": self = .app
        default: self = .info
        }
    }

    var label: String {
        switch self {
        case .error: L("错误")
        case .warning: L("警告")
        case .info: L("信息")
        case .debug: L("调试")
        case .app: L("应用")
        }
    }

    var color: Color {
        switch self {
        case .error: DS.fail
        case .warning: DS.warn
        case .info: DS.ink2
        case .debug: DS.ink3
        case .app: DS.accent
        }
    }
}

/// Text in a table cell. In an emphasized selected row (the window in front) it takes the
/// system's colour for that, `alternateSelectedControlTextColor`; in an inactive window the system
/// draws a grey selection and the row keeps its own inks (`docs/design-system.md` 6.8). Nothing is
/// written as white: the system colour follows increased contrast and the selection's look.
/// (The hierarchical `.primary` stays dark on the blue selection inside a SwiftUI `Table` cell,
/// seen in the test VM 2026-12-06.)
struct OnSelection {
    @MainActor static func ink(_ color: Color, _ prominence: BackgroundProminence) -> Color {
        prominence == .increased ? Color(nsColor: .alternateSelectedControlTextColor) : color
    }
    /// The quiet parts of a cell too: on the selection the system has one text colour.
    @MainActor static func soft(_ color: Color, _ prominence: BackgroundProminence) -> Color {
        ink(color, prominence)
    }
}

extension View {
    /// `foregroundStyle` that gives way to the system's selected-row colour.
    func cellForeground(_ color: Color, soft: Bool = false) -> some View { modifier(CellForeground(color: color, soft: soft)) }
}

private struct CellForeground: ViewModifier {
    let color: Color
    let soft: Bool
    @Environment(\.backgroundProminence) private var prominence
    func body(content: Content) -> some View {
        content.foregroundStyle(soft ? OnSelection.soft(color, prominence) : OnSelection.ink(color, prominence))
    }
}

extension View {
    /// The one tag surface: a light wash of the tag's own colour (a faint ink wash when it
    /// has none), no outline. Rule types, outbounds, protocols and states all use it.
    func tagWash(_ tone: Color?, capsule: Bool = false) -> some View {
        let fill = tone.map { $0.opacity(0.09) } ?? DS.ink.opacity(0.045)
        return background { if capsule { Capsule().fill(fill) } else { RoundedRectangle(cornerRadius: DS.tagRadius, style: .continuous).fill(fill) } }
    }
}

struct RuleTypeTag: View {
    let type: String
    var compact = false
    @Environment(\.backgroundProminence) private var prominence
    var body: some View {
        // No colour and no box: the type in small monospaced grey, read like a label.
        Text(compact ? Self.short(type) : type.uppercased())
            .font(DS.codeSmall)
            .tracking(0.3)
            .foregroundStyle(OnSelection.soft(DS.ink2, prominence))
            .lineLimit(1)
            .fixedSize()
    }

    /// The type as a table cell shows it beside its value: the part after `DOMAIN-` or
    /// `PROCESS-` (the value already says it is a domain or a process), so the value keeps the
    /// column's room. The full type is in the cell's tooltip.
    static func short(_ type: String) -> String {
        let upper = type.uppercased()
        for prefix in ["DOMAIN-", "PROCESS-"] where upper.hasPrefix(prefix) && upper.count > prefix.count {
            return String(upper.dropFirst(prefix.count))
        }
        return upper
    }
}

/// The routing line the core logs for each connection, taken apart for display:
/// `HTTPS api.example.com:443 (Safari) -> Proxy [DOMAIN-SUFFIX,example.com] via HK 01`.
struct RoutingLog: Equatable {
    var network: String?
    var target: String
    var process: String?
    var policy: String
    var rule: String
    var outbound: String

    private static let pattern = #/^(?:(TCP|UDP|HTTP|HTTPS|QUIC) )?(\S+)(?: \((.+?)\))? -> (.+?) \[(.*)\] via (.+)$/#

    init?(_ message: String) {
        guard let m = message.wholeMatch(of: Self.pattern) else { return nil }
        network = m.1.map(String.init); target = String(m.2); process = m.3.map(String.init)
        policy = String(m.4); rule = String(m.5); outbound = String(m.6)
    }

    var ruleType: String { rule.split(separator: ",", maxSplits: 1).first.map(String.init) ?? rule }
    var ruleValue: String { rule.split(separator: ",", maxSplits: 1).dropFirst().first.map(String.init) ?? "" }

    /// The line in the semantic colours, for the native log table.
    /// `plain` drops every hue: the log reads in ink and greys only.
    func attributed(size: CGFloat = 12, plain: Bool = false) -> NSAttributedString {
        let out = NSMutableAttributedString()
        // The log table (`plain`) sets words in the proportional face and only machine values
        // (the target, a rule's value) in monospaced (design-system.md 6.2).
        let words = NSFont.systemFont(ofSize: plain ? 13 : size) // TODO(type): system text style
        let regular = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        // Grey parts in medium: regular monospaced glyphs in ink2/ink3 read as hairlines.
        let quiet = NSFont.monospacedSystemFont(ofSize: size, weight: .medium)
        let strong = NSFont.monospacedSystemFont(ofSize: size, weight: .semibold)
        // Names (an app, a policy) are words, not code: the text face, which also carries Chinese
        // at its proper weight instead of a thin fallback inside the monospaced face.
        let name = NSFont.systemFont(ofSize: size, weight: .medium) // TODO(type): system text style
        func add(_ text: String, _ color: Color, bold: Bool = false) {
            let font = bold ? strong : (color == DS.ink ? regular : quiet)
            out.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor(color)]))
        }
        func addName(_ text: String, _ color: Color) {
            out.append(NSAttributedString(string: text, attributes: [.font: name, .foregroundColor: NSColor(color)]))
        }
        // A small dot (about half the text height) centred on the line; the monospaced "●" at
        // full size reads as a blot beside the names.
        func dot(_ color: Color) {
            out.append(NSAttributedString(string: "●", attributes: [.font: NSFont.systemFont(ofSize: size * 0.5), // TODO(type): system text style
                .foregroundColor: NSColor(color), .baselineOffset: size * 0.2]))
            add(" ", DS.ink3)
        }
        func addWords(_ text: String, _ color: Color) {
            out.append(NSAttributedString(string: text, attributes: [.font: words, .foregroundColor: NSColor(color)]))
        }
        if plain {
            if let network { addWords(network + "  ", DS.ink3) }
        } else if let network { add(network.padding(toLength: 6, withPad: " ", startingAt: 0), DS.ink3) }
        add(target, DS.ink, bold: true)
        if let process { add("  ", DS.ink3); if plain { addWords(AppNames.display(process), DS.ink2) } else { addName(AppNames.display(process), DS.ink2) } }
        add("   ", DS.ink3)
        let category = Semantic.ruleType(ruleType)
        if !plain && category != DS.ink2 { dot(category) }
        if plain { addWords(ruleType, DS.ink2) } else { add(ruleType, DS.ink2) }
        if !ruleValue.isEmpty { add(" " + ruleValue, DS.ink2) }
        add("  →  ", DS.ink3)
        if subscriptionNodeLabel(policy) != subscriptionNodeLabel(outbound) { addName(subscriptionNodeLabel(policy), DS.ink2); add(" › ", DS.ink3) }
        // The outbound: a dot in the route's colour, then the name in regular ink (the log is
        // still on the 6.4 backlog; `OutboundTag` elsewhere draws the name alone).
        dot(Semantic.outbound(outbound).opacity(0.85))
        addName(subscriptionNodeLabel(outbound), DS.ink)
        return out
    }
}
