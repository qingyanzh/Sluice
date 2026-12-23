import Foundation

/// A lossless config document. Only explicitly edited entries are rendered again;
/// comments, unknown lines, section order and individual line endings remain intact.
struct StructuredConfig {
    struct Line {
        var text: String
        var ending: String
    }

    struct Entry<Value>: Identifiable {
        let id: Int // physical line, valid for this document snapshot
        let value: Value
    }

    struct Rule: Equatable {
        static let types = ["DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "DOMAIN-REGEX", "GEOSITE", "IP-CIDR", "IP-CIDR6", "GEOIP", "GEOIP-DAT", "IP-ASN", "RULE-SET", "DOMAIN-SET", "CIDR-SET", "SRS-SET", "MRS-SET", "OUTBOUND-MODE", "DOMAIN-WILDCARD", "DST-PORT", "DEST-PORT", "IN-PORT", "SRC-PORT", "SRC-IP", "SRC-IP-CIDR", "PROTOCOL", "NETWORK", "HOSTNAME-TYPE", "SUBNET", "PROCESS-NAME", "PROCESS-NAME-REGEX", "PROCESS-PATH", "PROCESS-PATH-REGEX", "PROCESS-BUNDLE", "URL-REGEX", "AND", "OR", "NOT", "SCRIPT", "FINAL"]
        var type = "DOMAIN-SUFFIX"
        var value = ""
        var policy = "DIRECT"
        var options = ""
        var isFinal: Bool { type.uppercased() == "FINAL" }

        init() {}
        init?(line: String) {
            let parts = StructuredConfig.splitRule(line)
            guard let kind = parts.first, Self.types.contains(kind.uppercased()) else { return nil }
            type = kind
            if isFinal {
                guard parts.count >= 2, !parts[1].isEmpty else { return nil }
                policy = parts[1]
                options = parts.dropFirst(2).joined(separator: ",")
            } else {
                guard parts.count >= 3, !parts[1].isEmpty, !parts[2].isEmpty else { return nil }
                value = parts[1]
                policy = parts[2]
                options = parts.dropFirst(3).joined(separator: ",")
            }
        }
        mutating func normalise() {
            type = StructuredConfig.trim(type)
            value = isFinal ? "" : StructuredConfig.trim(value)
            policy = StructuredConfig.trim(policy)
            options = StructuredConfig.trim(options)
        }
        var serialised: String {
            let fields = isFinal ? [type, policy] : [type, value, policy]
            return (fields + (options.isEmpty ? [] : [options])).joined(separator: ",")
        }
    }

    struct Group: Equatable {
        static let strategyTypes = ["select", "url-test", "fallback", "load-balance", "smart", "subnet"]
        /// What the core uses when the line leaves a value out (`src/config/group.rs`:
        /// `num("interval", 600)`, `num("tolerance", 100)`); the editor's hints show these.
        /// `NodeRecordsTests` reads the core's source to keep them the same. The test URL is
        /// not copied here: the app holds no probe address of its own (the core owns network
        /// checks, `NetworkVerdictOwnerTests`); its hint says the core's default is used.
        static let defaultInterval = 600
        static let defaultTolerance = 100
        /// The reading a url-test group compares when its line names neither `latency-metric=` nor
        /// `tolerance=` (`DEFAULT_LATENCY_METRIC`), and when it names only a tolerance, which was
        /// written in first responses (`LEGACY_TOLERANCE_METRIC`). `NodeRecordsTests` checks both
        /// against the core's source.
        static let defaultLatencyMetric = "rtt"
        static let legacyToleranceMetric = "first-response"
        /// The choices, in the words the interface uses for them.
        static let latencyMetrics = [("rtt", "往返延迟"), ("first-response", "首次响应")]

        /// What a url-test group compares, as the core reads its line.
        var latencyMetric: String {
            if let explicit = parameter("latency-metric")?.lowercased(), Self.latencyMetrics.contains(where: { $0.0 == explicit }) { return explicit }
            return parameter("tolerance") == nil ? Self.defaultLatencyMetric : Self.legacyToleranceMetric
        }

        static func latencyMetricTitle(_ metric: String) -> String {
            latencyMetrics.first { $0.0 == metric }.map { L($0.1) } ?? metric
        }
        // relay remains an internal wire representation of a reusable chain node
        static let types = strategyTypes + ["relay"]
        var name = ""
        var type = "select"
        var members: [String] = []
        // Keep all parameters, including subscription/filter/tolerance and future keys.
        var parameters: [String] = []
        var isAutomatic: Bool { ["url-test", "fallback", "load-balance", "smart"].contains(type.lowercased()) }
        var isSubnet: Bool { ["subnet", "ssid"].contains(type.lowercased()) }
        var isRelay: Bool { type.lowercased() == "relay" }
        var url: String {
            get { parameter("url") ?? "" }
            set { setParameter("url", to: newValue) }
        }
        var interval: String {
            get { parameter("interval") ?? "" }
            set { setParameter("interval", to: newValue) }
        }
        var sources: [String] {
            get { (parameter("use") ?? "").split(separator: "|").map { StructuredConfig.trim(String($0)) }.filter { !$0.isEmpty } }
            set {
                setParameter("use", to: newValue.joined(separator: "|"))
                // `use-by-name=` may only name sources still in `use=`.
                let byName = (parameter("use-by-name") ?? "").split(separator: "|").map { StructuredConfig.trim(String($0)) }.filter(newValue.contains)
                setParameter("use-by-name", to: byName.joined(separator: "|"))
            }
        }
        var nodeFilter: String {
            get { parameter("node-filter") ?? "" }
            set { setParameter("node-filter", to: newValue.isEmpty ? "" : "\"\(newValue)\"") }
        }
        var defaultPolicy: String {
            get { parameter("default") ?? "" }
            set { setParameter("default", to: newValue) }
        }
        struct NetworkMapping: Equatable {
            static let kinds = ["SSID", "BSSID", "ROUTER", "TYPE", "IP-CIDR"]
            var kind = "SSID"
            var pattern = ""
            var policy = "DIRECT"
            init() {}
            init?(parameter: String) {
                guard let eq = parameter.firstIndex(of: "=") else { return nil }
                let key = StructuredConfig.trim(String(parameter[..<eq]))
                guard let colon = key.firstIndex(of: ":"), Self.kinds.contains(String(key[..<colon]).uppercased()) else { return nil }
                kind = String(key[..<colon]).uppercased()
                pattern = StructuredConfig.trim(String(key[key.index(after: colon)...]))
                policy = StructuredConfig.trim(String(parameter[parameter.index(after: eq)...]))
                if policy.count >= 2, policy.first == "\"", policy.last == "\"" { policy = String(policy.dropFirst().dropLast()) }
            }
            var serialised: String { "\(kind):\(pattern)=\(policy)" }
        }
        var networkMappings: [NetworkMapping] {
            get { parameters.compactMap(NetworkMapping.init(parameter:)) }
            set {
                let insertion = parameters.firstIndex { NetworkMapping(parameter: $0) != nil } ?? parameters.endIndex
                parameters.removeAll { NetworkMapping(parameter: $0) != nil }
                parameters.insert(contentsOf: newValue.map(\.serialised), at: min(insertion, parameters.count))
            }
        }
        /// Every policy reference, including ordered network conditions.
        var referencedPolicies: [String] {
            members + (isSubnet ? ([defaultPolicy] + networkMappings.map(\.policy)).filter { !$0.isEmpty } : [])
        }
        mutating func renamePolicy(from old: String, to new: String) {
            members = members.map { $0 == old ? new : $0 }
            if isSubnet {
                if defaultPolicy == old { defaultPolicy = new }
                for index in parameters.indices {
                    if var mapping = NetworkMapping(parameter: parameters[index]), mapping.policy == old {
                        mapping.policy = new
                        parameters[index] = mapping.serialised
                    }
                }
            }
        }
        var strategyValidationError: String? {
            if isSubnet {
                guard !defaultPolicy.isEmpty else { return "网络环境策略需要设置默认出口" }
                guard members.isEmpty, sources.isEmpty else { return "网络环境策略须使用条件出口，不支持普通成员或订阅来源" }
                for mapping in networkMappings {
                    guard !mapping.pattern.isEmpty, !mapping.policy.isEmpty,
                          !mapping.pattern.contains(where: { $0.isNewline || ",=\r\n\"".contains($0) }),
                          !mapping.policy.contains(where: { $0.isNewline || ",=\r\n\"".contains($0) }) else { return "网络条件或出口无效" }
                    if mapping.kind == "TYPE", !["WIFI", "WIRED", "CELLULAR"].contains(mapping.pattern.uppercased()) { return "网络类型只能是 WIFI、WIRED 或 CELLULAR" }
                }
                if referencedPolicies.contains(name) { return "网络环境策略不能引用自身" }
            }
            if type.lowercased() == "smart" {
                if members.contains(where: { ["DIRECT", "REJECT"].contains($0) }) { return L("智能策略仅能包含代理节点，移除 DIRECT 和 REJECT") }
                if let priority = parameter("policy-priority"), !priority.isEmpty {
                    for item in priority.split(separator: ";", omittingEmptySubsequences: false) {
                        guard let colon = item.lastIndex(of: ":"), colon != item.startIndex,
                              let factor = Double(item[item.index(after: colon)...]), factor.isFinite, factor > 0,
                              (try? NSRegularExpression(pattern: String(item[..<colon]))) != nil else { return "策略优先级格式为 正则:正数，多项用分号分隔" }
                    }
                }
            }
            return nil
        }

        init() {}
        init?(line: String) {
            guard let eq = line.firstIndex(of: "=") else { return nil }
            name = StructuredConfig.trim(String(line[..<eq]))
            var quoted = false
            let parts = line[line.index(after: eq)...].split(omittingEmptySubsequences: false) {
                if $0 == "\"" { quoted.toggle() }
                return $0 == "," && !quoted
            }.map { StructuredConfig.trim(String($0)) }.filter { !$0.isEmpty }
            guard !name.isEmpty, let kind = parts.first, Self.types.contains(kind.lowercased()) || kind.lowercased() == "ssid" else { return nil }
            type = kind
            members = parts.dropFirst().filter { !$0.contains("=") }
            parameters = parts.dropFirst().filter { $0.contains("=") }
        }
        func parameter(_ key: String) -> String? {
            parameters.last { Self.key($0) == key }.map {
                let value = StructuredConfig.trim(String($0[$0.index(after: $0.firstIndex(of: "=")!)...]))
                if value.count >= 2, value.first == "\"", value.last == "\"" {
                    return String(value.dropFirst().dropLast())
                }
                return value
            }
        }
        private static func key(_ parameter: String) -> String {
            StructuredConfig.trim(String(parameter.prefix { $0 != "=" })).lowercased()
        }
        mutating func setParameter(_ key: String, to value: String) {
            guard parameter(key) != (value.isEmpty ? nil : value) else { return }
            if let index = parameters.lastIndex(where: { Self.key($0) == key }) {
                parameters[index] = "\(key)=\(value)"
                if value.isEmpty { parameters.removeAll { Self.key($0) == key } }
            } else if !value.isEmpty {
                parameters.append("\(key)=\(value)")
            }
        }
        var serialised: String { "\(name) = " + ([type] + members + parameters).joined(separator: ", ") }
    }

    var strategyGroups: [Entry<Group>] { groups.filter { !$0.value.isRelay } }
    var chainNodes: [Entry<Group>] { groups.filter { $0.value.isRelay } }

    private var lines: [Line] = []
    init(_ text: String) {
        // Split by Unicode scalars: CRLF is one Swift Character, but two scalars.
        let scalars = text.unicodeScalars
        var start = scalars.startIndex
        var cursor = start
        while cursor < scalars.endIndex {
            if scalars[cursor] == "\n" || scalars[cursor] == "\r" {
                let end = cursor
                var next = scalars.index(after: cursor)
                if scalars[cursor] == "\r", next < scalars.endIndex, scalars[next] == "\n" { next = scalars.index(after: next) }
                lines.append(Line(text: String(scalars[start..<end]), ending: String(scalars[cursor..<next])))
                start = next
                cursor = next
            } else { cursor = scalars.index(after: cursor) }
        }
        if start < scalars.endIndex { lines.append(Line(text: String(scalars[start...]), ending: "")) }
    }
    func serialise() -> String { lines.map { $0.text + $0.ending }.joined() }
    var rules: [Entry<Rule>] { indices(in: "Rule").compactMap { i in Rule(line: Self.trim(lines[i].text)).map { Entry(id: i, value: $0) } } }
    var groups: [Entry<Group>] { indices(in: "Proxy Group").compactMap { i in Group(line: Self.trim(lines[i].text)).map { Entry(id: i, value: $0) } } }
    var subscriptionNames: [String] {
        ConfigText.lines(of: "Subscription", in: serialise()).compactMap {
            $0.split(separator: "=", maxSplits: 1).first.map { Self.trim(String($0)) }
        }
    }
    var policies: [String] {
        let proxies = indices(in: "Proxy").compactMap { i -> String? in
            guard let eq = lines[i].text.firstIndex(of: "=") else { return nil }
            return Self.trim(String(lines[i].text[..<eq]))
        }
        var seen: Set<String> = []
        return (["DIRECT", "REJECT"] + groups.map { $0.value.name } + proxies).filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    func unparsedCount(in section: String) -> Int {
        // A managed source's rules load at its SUBSCRIPTION-RULES line; that line is not a rule to edit.
        let imports = section == "Rule" ? indices(in: "Rule").filter { Self.trim(lines[$0].text).uppercased().hasPrefix("SUBSCRIPTION-RULES,") }.count : 0
        return indices(in: section).count - imports - (section == "Rule" ? rules.count : groups.count)
    }
    /// A profile keeps one final rule: `rule` written at `id` (nil: added) would make a second.
    /// The one check every way of writing a rule asks (the rules page, the profile's editor).
    func secondFinal(_ rule: Rule, at id: Int?) -> Bool {
        rule.isFinal && rules.contains { $0.value.isFinal && $0.id != id }
    }
    static let secondFinalReason = "配置已有最终规则，只能有一条"
    mutating func setRule(_ rule: Rule, at id: Int? = nil) {
        if let id {
            guard let entry = rules.first(where: { $0.id == id }), entry.value != rule else { return }
            replace(rule.serialised, at: id)
        } else {
            // New rules must precede FINAL to be reachable.
            insert(rule.serialised, in: "Rule", before: rules.first(where: { $0.value.isFinal })?.id)
        }
    }
    /// Puts `rule` first in [Rule], so it wins over every existing rule. Used for rules
    /// made from a request the user is looking at: they expect it to take effect.
    /// Before every line that takes part in matching, including a `SUBSCRIPTION-RULES` import
    /// marker (not a parsed rule): a rule put "first" must not land behind a template's rules.
    mutating func prependRule(_ rule: Rule) {
        insert(rule.serialised, in: "Rule", before: indices(in: "Rule").first)
    }
    /// Inserts `rule` right before the rule at line `before`.
    mutating func insertRule(_ rule: Rule, before: Int) {
        insert(rule.serialised, in: "Rule", before: indices(in: "Rule").contains(before) ? before : nil)
    }
    mutating func setGroup(_ group: Group, at id: Int? = nil) {
        if let id {
            guard let entry = groups.first(where: { $0.id == id }), entry.value != group else { return }
            replace(group.serialised, at: id)
        } else { insert(group.serialised, in: "Proxy Group") }
    }
    mutating func delete(_ id: Int, in section: String) {
        guard indices(in: section).contains(id) else { return }
        lines.remove(at: id)
    }
    /// Swap entry contents, leaving intervening comments and blank lines in place.
    mutating func move(_ id: Int, by offset: Int, in section: String) {
        let entries = section == "Rule" ? rules.map(\.id) : groups.map(\.id)
        guard let index = entries.firstIndex(of: id), entries.indices.contains(index + offset) else { return }
        let other = entries[index + offset]
        let text = lines[id].text
        lines[id].text = lines[other].text
        lines[other].text = text
    }
    /// Moves the lines `ids` of `section` (kept in file order) to just before line `before`, or
    /// just after line `after`. Unlike `moveBatch`, which keeps every entry's slot and swaps the
    /// contents, the lines themselves move, past the lines that are not entries (a source's
    /// `SUBSCRIPTION-RULES` line): the order the rules page shows is the order written.
    /// False when the ids or the place are not lines of the section, or nothing would move.
    @discardableResult
    mutating func moveLines(_ ids: Set<Int>, before: Int? = nil, after: Int? = nil, in section: String) -> Bool {
        let own = Set(indices(in: section))
        guard !ids.isEmpty, ids.isSubset(of: own), (before == nil) != (after == nil) else { return false }
        let anchor = before ?? after!
        guard own.contains(anchor), !ids.contains(anchor) else { return false }
        let newline = lines.first(where: { !$0.ending.isEmpty })?.ending ?? "\n"
        let original = lines
        let moving = ids.sorted().map { index -> Line in
            var line = lines[index]; if line.ending.isEmpty { line.ending = newline }; return line
        }
        var rest = lines.enumerated().filter { !ids.contains($0.offset) }.map(\.element)
        let anchorIndex = anchor - ids.filter { $0 < anchor }.count
        let at = before != nil ? anchorIndex : anchorIndex + 1
        if at > 0, rest[at - 1].ending.isEmpty { rest[at - 1].ending = newline }
        rest.insert(contentsOf: moving, at: at)
        lines = rest
        return lines.map(\.text) != original.map(\.text)
    }
    /// The lines of `section` that take part (entries and markers such as `SUBSCRIPTION-RULES`),
    /// in file order.
    func sectionLines(_ section: String) -> [Int] { indices(in: section) }

    mutating func copyEntry(from document: StructuredConfig, at origin: Int, to destination: Int) {
        lines[destination].text = document.lines[origin].text
    }
    mutating func replaceEntries(_ replacements: [(Int, String)]) {
        for (id, value) in replacements { replace(value, at: id) }
    }
    mutating func removeEntries(at ids: Set<Int>) {
        lines = lines.enumerated().compactMap { ids.contains($0.offset) ? nil : $0.element }
    }
    private mutating func replace(_ text: String, at id: Int) {
        let indent = String(lines[id].text.prefix { $0 == " " || $0 == "\t" })
        lines[id].text = indent + text
    }
    private mutating func insert(_ text: String, in section: String, before: Int? = nil) {
        let newline = lines.first(where: { !$0.ending.isEmpty })?.ending ?? "\n"
        let headers = lines.indices.filter { Self.header(lines[$0].text) == section }
        if let header = headers.last {
            let end = lines.indices.first { $0 > header && Self.header(lines[$0].text) != nil } ?? lines.count
            let index = before ?? end
            if index > 0 && lines[index - 1].ending.isEmpty { lines[index - 1].ending = newline }
            lines.insert(Line(text: text, ending: newline), at: index)
        } else {
            if let last = lines.indices.last, lines[last].ending.isEmpty { lines[last].ending = newline }
            lines.append(Line(text: "[\(section)]", ending: newline))
            lines.append(Line(text: text, ending: newline))
        }
    }
    private func indices(in section: String) -> [Int] {
        var current = ""
        return lines.indices.filter { i in
            let text = Self.trim(lines[i].text)
            if let header = Self.header(text) { current = header; return false }
            return current == section && !text.isEmpty && !["#", ";", "//"].contains(where: text.hasPrefix)
        }
    }
    private static func header(_ line: String) -> String? {
        let line = trim(line)
        guard line.hasPrefix("["), line.hasSuffix("]") else { return nil }
        return trim(String(line.dropFirst().dropLast()))
    }
    static func trim(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Mirrors the core's comma splitting for AND/OR/NOT and regex values.
    /// The fields of a rule line, as the core splits it (`src/rule.rs`, `split_top`): a comma in
    /// parentheses or in a quoted value does not end a field, and ` //` or ` #!`
    /// starts a comment.
    static func splitRule(_ line: String) -> [String] {
        fields(line, quotes: true) ?? fields(line, quotes: false) ?? []
    }

    /// nil when a quote is never closed: it was part of the text, not around a value.
    private static func fields(_ line: String, quotes: Bool) -> [String]? {
        var depth = 0
        var start = line.startIndex
        var end = line.endIndex
        var result: [String] = []
        var quote: Character?
        var escaped = false, atStart = true, spaced = false
        for index in line.indices {
            let character = line[index]
            if let open = quote {
                if escaped { escaped = false } else if character == "\\", open == "\"" { escaped = true } else if character == open { quote = nil }
                continue
            }
            if quotes, atStart, character == "\"" || character == "'" {
                quote = character
                atStart = false
                continue
            }
            if spaced, line[index...].hasPrefix("//") || line[index...].hasPrefix("#!") { end = index; break }
            spaced = character.isWhitespace
            atStart = character == "," || character == "(" || (atStart && spaced)
            switch character {
            case "(": depth += 1
            case ")": depth -= 1
            case "," where depth == 0:
                result.append(trim(String(line[start..<index])))
                start = line.index(after: index)
            default: break
            }
        }
        guard quote == nil else { return nil }
        result.append(trim(String(line[start..<end])))
        return result
    }
}
