import AppKit
import SluiceMenuKit
import SwiftUI

/// A `[Subscription]` line joined with its fetch status.
struct SubscriptionSource: Identifiable {
    let name: String
    let url: String
    let filter: String
    let userAgent: String
    let intervalSeconds: Int
    /// `policy-regex-exclude` (the node library's subscriptions write their filter here).
    var exclude = ""
    /// In the node library: every profile's, edited there.
    var inLibrary = false
    var status: SubscriptionStatus?
    var id: String { name }
    var host: String { URL(string: url)?.host ?? "本地文件" }
    /// A Sluice template: rules, not a subscription (`SubscriptionStatus.isTemplate`).
    var isTemplate: Bool { url.hasPrefix("sluice:") }
    /// It filters its nodes, so “筛选后无节点” can be true of it.
    var hasFilter: Bool { !filter.isEmpty || !exclude.isEmpty }

    /// The names of the sources that filter their nodes, in the node library and the profile.
    static func filtered(library: String, profile: String) -> Set<String> {
        Set((NodeLibrary.contents(of: library).subscriptions + all(in: profile, statuses: [])).filter(\.hasFilter).map(\.name))
    }

    static func intervalSeconds(hours: Int) -> Int {
        min(max(1, hours), Int.max / 3600) * 3600
    }

    /// Every source in the config, in file order.
    static func all(in text: String, statuses: [SubscriptionStatus]) -> [SubscriptionSource] {
        return ConfigText.lines(of: "Subscription", in: text).compactMap(parse).map { source in
            var source = source
            source.status = statuses.first { $0.group == source.name }
            return source
        }
    }

    private static func parse(_ line: String) -> SubscriptionSource? {
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let name = StructuredConfig.trim(String(line[..<eq]))
        var quoted = false
        let parts = line[line.index(after: eq)...].split {
            if $0 == "\"" { quoted.toggle() }
            return $0 == "," && !quoted
        }.map { StructuredConfig.trim(String($0)) }
        var values: [String: String] = [:]
        for part in parts {
            guard let split = part.firstIndex(of: "=") else { continue }
            let key = StructuredConfig.trim(String(part[..<split])).lowercased()
            values[key] = StructuredConfig.trim(String(part[part.index(after: split)...])).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        guard let url = values["policy-path"], !name.isEmpty else { return nil }
        return SubscriptionSource(name: name, url: url, filter: values["policy-regex-filter"] ?? "",
                                  userAgent: values["user-agent"] ?? "",
                                  intervalSeconds: Int(values["update-interval"] ?? "") ?? 86400,
                                  exclude: values["policy-regex-exclude"] ?? "")
    }
}

/// A subscription's figures, written by `DisplayFormat`.
enum SubscriptionFormat {
    /// Bytes, 1024 to the unit, as lists write them: a 100 GB plan reads "100 GB".
    static func bytes(_ value: UInt64) -> String {
        DisplayFormat.bytes(unsigned: value)
    }

    /// "12月1日 · 剩余 31 天" (`SubscriptionHealth.expiryNote`).
    static func expiry(_ date: Date, now: Date = Date()) -> String {
        DisplayFormat.date(date, now: now) + " · " + SubscriptionHealth.expiryNote(date, now: now)
    }

    /// A moment in the past (last updated): "14:58" today, "昨天 14:58", then the day and time.
    /// Never a ticking "3 分钟前".
    static func relative(_ date: Date) -> String {
        DisplayFormat.moment(date)
    }
}

// MARK: - Page

extension ConfigText {
    /// Replaces the `name = …` line of `[section]` in place, leaving references alone.
    static func replace(_ name: String, in section: String, with line: String, of text: String) -> String? {
        var current = ""
        var found = false
        let lines = text.components(separatedBy: "\n").map { raw -> String in
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") { current = String(trimmed.dropFirst().dropLast()); return raw }
            guard !found, current == section, !trimmed.hasPrefix("#"), let eq = trimmed.firstIndex(of: "="),
                  trimmed[..<eq].trimmingCharacters(in: .whitespaces) == name else { return raw }
            found = true
            return line
        }
        return found ? lines.joined(separator: "\n") : nil
    }
}
