import Foundation

/// Section access for the configuration pages. Physical IDs belong to one snapshot;
/// StructuredConfig performs replacements/removals without touching surrounding bytes.
struct ProfilePageConfig {
    let text: String
    private var lines: [StructuredConfig.Line] {
        let expression = try! NSRegularExpression(pattern: "[^\\r\\n]*(?:\\r\\n|\\r|\\n|$)")
        let source = text as NSString
        return expression.matches(in: text, range: NSRange(location: 0, length: source.length)).filter { $0.range.length > 0 }.map {
            let raw = source.substring(with: $0.range)
            let ending = raw.hasSuffix("\r\n") ? "\r\n" : raw.hasSuffix("\n") ? "\n" : raw.hasSuffix("\r") ? "\r" : ""
            return StructuredConfig.Line(text: String(raw.dropLast(ending.count)), ending: ending)
        }
    }
    static func section(_ line: String) -> String? {
        let value = StructuredConfig.trim(line)
        guard value.hasPrefix("["), value.hasSuffix("]") else { return nil }
        return StructuredConfig.trim(String(value.dropFirst().dropLast()))
    }
    func entries(in section: String) -> [StructuredConfig.Entry<String>] {
        var current = ""
        return lines.enumerated().compactMap { id, line in
            let value = StructuredConfig.trim(line.text)
            if let header = Self.section(value) { current = header; return nil }
            guard current == section, !value.isEmpty, !["#", ";", "//"].contains(where: value.hasPrefix) else { return nil }
            return .init(id: id, value: value)
        }
    }
    func setting(_ value: String?, at id: Int?, in section: String) -> String {
        if let id {
            guard entries(in: section).contains(where: { $0.id == id }) else { return text }
            var document = StructuredConfig(text)
            if let value { document.replaceEntries([(id, value)]) }
            else { document.removeEntries(at: [id]) }
            return document.serialise()
        }
        guard let value else { return text }
        var lines = lines
        let newline = lines.first { !$0.ending.isEmpty }?.ending ?? "\n"
        if let header = lines.lastIndex(where: { Self.section($0.text) == section }) {
            var end = lines.indices.first { $0 > header && Self.section(lines[$0].text) != nil } ?? lines.count
            while end > header + 1 && StructuredConfig.trim(lines[end - 1].text).isEmpty { end -= 1 }
            if end > 0 && lines[end - 1].ending.isEmpty { lines[end - 1].ending = newline }
            lines.insert(.init(text: value, ending: newline), at: end)
        } else {
            if let last = lines.indices.last, lines[last].ending.isEmpty { lines[last].ending = newline }
            lines.append(.init(text: "[\(section)]", ending: newline))
            lines.append(.init(text: value, ending: newline))
        }
        return lines.map { $0.text + $0.ending }.joined()
    }
    func setting(key: String, value: String?, in section: String = "General") -> String {
        let matches = entries(in: section).filter { Self.keyValue($0.value)?.0 == key }
        var document = StructuredConfig(text)
        if let last = matches.last, let value { document.replaceEntries([(last.id, "\(key) = \(value)")]) }
        document.removeEntries(at: Set((value == nil ? matches : Array(matches.dropLast())).map(\.id)))
        let updated = document.serialise()
        return matches.isEmpty && value != nil ? Self(text: updated).setting("\(key) = \(value!)", at: nil, in: section) : updated
    }
    static func keyValue(_ line: String) -> (String, String)? {
        guard let equal = line.firstIndex(of: "=") else { return nil }
        return (StructuredConfig.trim(String(line[..<equal])), StructuredConfig.trim(String(line[line.index(after: equal)...])))
    }
    static func singleLine(_ value: String) -> Bool { !value.contains(where: \.isNewline) }
}

struct DNSGeneralSettings: Equatable {
    static let keys = ["dns-server", "encrypted-dns-server", "dns-bootstrap-server", "dns-bootstrap-system-fallback", "encrypted-dns-follow-outbound-mode", "dns-ipv6", "fake-ip-range"]
    var values: [String: String] = [:]
    init(_ text: String) {
        for entry in ProfilePageConfig(text: text).entries(in: "General") {
            if let (key, value) = ProfilePageConfig.keyValue(entry.value), Self.keys.contains(key) { values[key] = value }
        }
    }
    subscript(_ key: String) -> String {
        get { values[key] ?? "" }
        set { values[key] = newValue }
    }
    func applied(to text: String) -> String {
        let original = Self(text)
        return Self.keys.reduce(text) { result, key in
            guard self[key] != original[key] else { return result }
            return ProfilePageConfig(text: result).setting(key: key, value: self[key].isEmpty ? nil : self[key])
        }
    }
    /// The field a refusal of the core is about: the setting it names, else the one holding the
    /// value it quotes. Nil when it is about something else in the profile.
    func field(refusedBy raw: String) -> String? {
        // The longer name first: `encrypted-dns-server` holds `dns-server`.
        if let named = Self.keys.sorted(by: { $0.count > $1.count }).first(where: raw.contains) { return named }
        return Self.keys.first { key in
            self[key].split(separator: ",").contains { raw.contains("\"\($0.trimmingCharacters(in: .whitespaces))\"") }
        }
    }
    var problem: String? {
        values.values.allSatisfy(ProfilePageConfig.singleLine) ? nil : L("每项设置只能填写一行，多台服务器用逗号分隔")
    }
}

struct DNSHostEntry: Equatable {
    var domain = ""
    var address = ""
    init() {}
    init?(line: String) {
        guard let (domain, address) = ProfilePageConfig.keyValue(line), !domain.isEmpty, !address.isEmpty else { return nil }
        self.domain = domain; self.address = address
    }
    var line: String { "\(domain) = \(address)" }
    var problem: String? {
        guard !domain.isEmpty, !address.isEmpty, !domain.contains(where: { $0.isWhitespace || "=[]".contains($0) }),
              !["#", ";", "//"].contains(where: domain.hasPrefix), ProfilePageConfig.singleLine(address) else {
            return L("域名和地址不能为空，域名不能包含空白、等号或节标题")
        }
        return nil
    }
}

struct DNSRuleEntry: Equatable {
    static let kinds = ["DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "DOMAIN-REGEX", "DOMAIN-WILDCARD", "GEOSITE", "DOMAIN-SET", "SRS-SET", "MRS-SET", "AND", "OR", "NOT", "FINAL"]
    var kind = "DOMAIN-SUFFIX"
    var value = ""
    var servers = ""
    var outbound = ""
    init() {}
    init?(line: String) {
        guard let data = line.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(json.keys).isSubset(of: ["match", "servers", "outbound"]), let matcher = json["match"] as? String,
              let servers = json["servers"] as? [String], !servers.isEmpty,
              json["outbound"] == nil || json["outbound"] is NSNull || json["outbound"] is String else { return nil }
        let parts = matcher.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let first = parts.first, Self.kinds.contains(first), first == "FINAL" ? parts.count == 1 : parts.count == 2 else { return nil }
        kind = first; value = parts.count == 2 ? parts[1] : ""
        self.servers = servers.joined(separator: ", ")
        // A server containing a comma cannot be represented by the server-list field.
        guard !servers.contains(where: { $0.contains(",") || $0.isEmpty }) else { return nil }
        outbound = json["outbound"] as? String ?? ""
    }
    var matcher: String { kind == "FINAL" ? "FINAL" : "\(kind),\(value)" }
    var serverList: [String] { servers.split(separator: ",").map { StructuredConfig.trim(String($0)) }.filter { !$0.isEmpty } }
    var line: String {
        var json: [String: Any] = ["match": matcher, "servers": serverList]
        if !outbound.isEmpty { json["outbound"] = outbound }
        let data = try! JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }
    var problem: String? {
        guard kind == "FINAL" || !StructuredConfig.trim(value).isEmpty, !serverList.isEmpty,
              [value, servers, outbound].allSatisfy(ProfilePageConfig.singleLine) else { return L("匹配条件和 DNS 服务器不能为空，每个字段仅限一行") }
        if !outbound.isEmpty && outbound != "DIRECT" && !serverList.allSatisfy({ $0.hasPrefix("https://") || $0.hasPrefix("tls://") }) {
            return L("指定代理出站时，DNS 服务器只支持 DoH 或 DoT")
        }
        return nil
    }
}

/// Mirrors rewrite::tokens: only a quote at the start of a token opens a quoted run;
/// only backslash immediately before a quote is consumed.
enum RewriteTokens {
    static func parse(_ line: String) -> [String]? {
        let chars = Array(line)
        var index = 0, result: [String] = []
        while index < chars.count {
            if chars[index].isWhitespace { index += 1; continue }
            var token = ""
            if chars[index] == "\"" {
                index += 1
                var closed = false
                while index < chars.count {
                    let char = chars[index]; index += 1
                    if char == "\\", index < chars.count, chars[index] == "\"" { token.append("\""); index += 1 }
                    else if char == "\"" { closed = true; break }
                    else { token.append(char) }
                }
                guard closed else { return nil }
            } else {
                while index < chars.count && !chars[index].isWhitespace { token.append(chars[index]); index += 1 }
            }
            result.append(token)
        }
        return result
    }
    static func quote(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
    // A trailing backslash in a quoted token escapes its closing quote in the kernel.
    static func render(_ value: String) -> String {
        let quoted = quote(value)
        return parse(quoted) == [value] ? quoted : value
    }
    static func representable(_ value: String) -> Bool { ProfilePageConfig.singleLine(value) && parse(render(value)) == [value] }
}

/// A `[Map Local]` entry's options, read as the core does (`src/map_local.rs`): Sluice's spelling puts
/// commas between them, Surge's spaces. A line with one option only is Sluice's.
struct MapLocalOptions {
    static let names: Set<String> = ["data-type", "data", "status-code", "header", "enabled", "update-interval"]
    let spaced: Bool
    /// Each option as written.
    let parts: [String]

    init?(_ text: String) {
        let chars = Array(StructuredConfig.trim(text))
        var quoted = false, commas = false, spaces = false
        for (index, char) in chars.enumerated() {
            if char == "\"" { quoted.toggle() }
            guard !quoted, char == "," || char.isWhitespace, Self.opens(chars, index + 1) else { continue }
            if char == "," { commas = true } else { spaces = true }
        }
        spaced = spaces && !commas
        guard let parts = spaced ? Self.betweenSpaces(chars) : Self.betweenCommas(chars) else { return nil }
        self.parts = parts
    }

    private static func opens(_ chars: [Character], _ start: Int) -> Bool {
        let rest = chars[min(start, chars.count)...].drop(while: \.isWhitespace)
        let name = rest.prefix { $0 != "=" && !$0.isWhitespace }
        return names.contains(String(name)) && rest.dropFirst(name.count).first { !$0.isWhitespace } == "="
    }
    private static func betweenCommas(_ chars: [Character]) -> [String]? {
        var quoted = false, part = "", parts: [String] = []
        for char in chars {
            if char == "\"" { quoted.toggle() }
            if char == ",", !quoted { parts.append(part); part = "" } else { part.append(char) }
        }
        return quoted ? nil : parts + [part]
    }
    /// A quoted value ends at the quote another option or the end of the line follows.
    private static func betweenSpaces(_ chars: [Character]) -> [String]? {
        var parts: [String] = [], start = 0
        while start < chars.count {
            guard let equals = chars[start...].firstIndex(of: "=") else { return nil }
            let value = chars[(equals + 1)...].firstIndex { !$0.isWhitespace } ?? chars.count
            let end: Int
            if value < chars.count, chars[value] == "\"" {
                guard let close = chars.indices[(value + 1)...].first(where: { index in
                    chars[index] == "\"" && (chars[(index + 1)...].allSatisfy(\.isWhitespace) || (chars[index + 1].isWhitespace && opens(chars, index + 1)))
                }) else { return nil }
                end = close + 1
            } else {
                end = chars[value...].firstIndex(where: \.isWhitespace) ?? chars.count
            }
            parts.append(String(chars[start..<end]))
            start = chars[end...].firstIndex { !$0.isWhitespace } ?? chars.count
        }
        return parts
    }

    /// The options by name; nil when one is unknown or given twice.
    var values: [String: String]? {
        var values: [String: String] = [:]
        for part in parts {
            guard let (name, raw) = ProfilePageConfig.keyValue(part), Self.names.contains(name), values[name] == nil else { return nil }
            values[name] = spaced ? Self.unquoted(raw) : raw.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        return values
    }
    private static func unquoted(_ raw: String) -> String {
        guard raw.count > 1, raw.hasPrefix("\""), raw.hasSuffix("\"") else { return raw }
        let inner = raw.dropFirst().dropLast()
        // Escaped throughout, or not at all: a `\"` among bare quotes is the JSON's own.
        let bare = zip(["\0"] + Array(inner), inner).contains { $1 == "\"" && $0 != "\\" }
        return bare ? String(inner) : inner.replacingOccurrences(of: "\\\"", with: "\"")
    }

    /// `value` between quotes, its own left as they are when they read back so.
    static func quoted(_ value: String) -> String {
        let raw = "\"\(value)\""
        return unquoted(raw) == value ? raw : "\"\(value.replacingOccurrences(of: "\"", with: "\\\""))\""
    }
}

struct RewriteEntry: Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        // In the order a request meets them.
        case url = "URL Rewrite", local = "Map Local", header = "Header Rewrite", body = "Body Rewrite"
        var id: String { rawValue }
        var title: String {
            switch self { case .url: L("URL 重写"); case .header: L("头重写"); case .body: L("正文重写"); case .local: L("本地映射") }
        }
    }
    struct Pair: Equatable, Identifiable {
        var id = UUID()
        var pattern = ""
        var replacement = ""
        static func == (lhs: Pair, rhs: Pair) -> Bool {
            lhs.pattern == rhs.pattern && lhs.replacement == rhs.replacement
        }
    }
    var kind: Kind
    var enabled = true
    var pattern = ""
    var response = false
    var action = "302"
    var replacement = ""
    var headerName = ""
    /// What `header-replace-regex` looks for in the header's value.
    var headerPattern = ""
    var headerValue = ""
    var pairs: [Pair] = [.init()]
    /// The jq filter of a body rewrite whose action is `jq`.
    var filter = ""
    var dataType = "text"
    var data = ""
    var status = "200"
    var headers = ""
    var updateInterval = ""
    /// Surge's spelling of a `[Map Local]` entry, kept when it is written back.
    var spaced = false
    init(kind: Kind) {
        self.kind = kind
        if kind == .header { action = "header-add" } else if kind == .body { action = "regex" }
    }
    init?(kind: Kind, line: String) {
        self.init(kind: kind)
        if kind == .local {
            guard let space = line.firstIndex(where: \.isWhitespace) else { return nil }
            pattern = String(line[..<space])
            guard let options = MapLocalOptions(String(line[space...])), let values = options.values,
                  ["true", "false"].contains(values["enabled"] ?? "true") else { return nil }
            spaced = options.spaced
            enabled = values["enabled"] != "false"
            dataType = values["data-type"] ?? (spaced ? "file" : "text")
            guard ["text", "file", "tiny-gif", "base64"].contains(dataType), values["data"] != nil || dataType == "tiny-gif" else { return nil }
            data = values["data"] ?? ""; status = values["status-code"] ?? "200"
            headers = values["header"] ?? ""; updateInterval = values["update-interval"] ?? ""
            return
        }
        let (on, rest) = Self.unswitched(line)
        enabled = on
        if kind == .body, let word = ["http-request-jq", "http-response-jq"].first(where: { rest.hasPrefix($0 + " ") || rest.hasPrefix($0 + "\t") }) {
            let text = StructuredConfig.trim(String(rest.dropFirst(word.count)))
            guard let space = text.firstIndex(where: \.isWhitespace), let address = RewriteTokens.parse(String(text[..<space])) else { return nil }
            response = word == "http-response-jq"; action = "jq"; pattern = address.joined()
            filter = StructuredConfig.trim(String(text[space...]))
            if filter.count > 1, filter.hasPrefix("'"), filter.hasSuffix("'") { filter = String(filter.dropFirst().dropLast()) }
            else if filter.hasPrefix("\""), let whole = RewriteTokens.parse(filter), whole.count == 1 { filter = whole[0] }
            return
        }
        guard var tokens = RewriteTokens.parse(rest) else { return nil }
        if kind != .url, let first = tokens.first, ["http-request", "http-response"].contains(first) {
            response = first == "http-response"; tokens.removeFirst()
        }
        guard let first = tokens.first else { return nil }
        pattern = first
        switch kind {
        case .url:
            // Without a type, `header`: only an address can be meant.
            if tokens.count == 2, tokens[1].contains("://") || tokens[1].contains("$") { tokens.append("header") }
            guard tokens.count == 3, ["302", "307", "reject", "reject-200", "reject-img", "reject-dict", "reject-array", "header"].contains(tokens[2].lowercased()) else { return nil }
            replacement = tokens[1]; action = tokens[2].lowercased()
        case .header:
            guard tokens.count >= 3, ["header-add", "header-del", "header-replace", "header-replace-regex"].contains(tokens[1].lowercased()) else { return nil }
            action = tokens[1].lowercased(); headerName = tokens[2]
            if action == "header-replace-regex" {
                guard tokens.count > 3 else { return nil }
                headerPattern = tokens.remove(at: 3)
            }
            headerValue = tokens.dropFirst(3).joined(separator: " ")
        case .body:
            guard tokens.count >= 3, tokens.count % 2 == 1 else { return nil }
            pairs = stride(from: 1, to: tokens.count, by: 2).map { Pair(pattern: tokens[$0], replacement: tokens[$0 + 1]) }
        case .local: break
        }
    }
    /// The switch the other three kinds lead with, taken off the line.
    static func unswitched(_ line: String) -> (enabled: Bool, rest: String) {
        let word = line.prefix { !$0.isWhitespace }
        guard ["enabled=false", "enabled=true"].contains(word) else { return (true, line) }
        return (word == "enabled=true", StructuredConfig.trim(String(line.dropFirst(word.count))))
    }
    var line: String {
        RewriteRules.switched(written, kind: kind, on: enabled)
    }
    private var written: String {
        let render = RewriteTokens.render
        let direction = response ? "http-response" : "http-request"
        switch kind {
        case .url: return [pattern, action.hasPrefix("reject") && replacement.isEmpty ? "_" : replacement, action].map(render).joined(separator: " ")
        case .header: return ([direction, pattern, action, headerName] + (action == "header-replace-regex" ? [headerPattern] : []) + (action == "header-del" ? [] : [headerValue])).map(render).joined(separator: " ")
        case .body where action == "jq": return "\(direction)-jq \(render(pattern)) '\(filter)'"
        case .body: return ([direction, pattern] + pairs.flatMap { [$0.pattern, $0.replacement] }).map(render).joined(separator: " ")
        case .local:
            // Only Surge's spelling can hold a quote in its text.
            let spaced = spaced || data.contains("\"")
            var options = ["data-type=\(dataType)"]
            if dataType != "tiny-gif" { options.append("data=" + (spaced ? MapLocalOptions.quoted(data) : "\"\(data)\"")) }
            options.append("status-code=\(status)")
            if !headers.isEmpty { options.append("header=\"\(headers)\"") }
            if !updateInterval.isEmpty { options.append("update-interval=\(updateInterval)") }
            return "\(pattern) " + options.joined(separator: spaced ? " " : ", ")
        }
    }
    var detail: String {
        switch kind {
        case .url: action.hasPrefix("reject") ? L(action == "reject" ? "拒绝请求" : action == "reject-200" ? "拒绝：空响应" : action == "reject-dict" ? "拒绝：空 JSON 对象" : action == "reject-array" ? "拒绝：空 JSON 数组" : "拒绝：透明图片") : "\(action == "header" ? L("内部改写") : action) → \(replacement)"
        case .header: "\(L(response ? "响应" : "请求")) · \(L(action == "header-add" ? "追加" : action == "header-del" ? "删除" : "替换")) · \(headerName) \(action == "header-replace-regex" ? "\(headerPattern) → " : "")\(action == "header-del" ? "" : headerValue)"
        case .body where action == "jq": L(response ? "响应" : "请求") + " · jq · " + filter
        case .body: L(response ? "响应" : "请求") + " · " + pairs.map { "\($0.pattern) → \($0.replacement)" }.joined(separator: "；")
        case .local: [status, dataType, data].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }
    var problem: String? {
        guard !pattern.isEmpty, RewriteTokens.representable(pattern) else { return L("URL 正则须为单行") }
        let fields: [String]
        switch kind {
        case .url: fields = [replacement]
        case .header:
            guard !headerName.isEmpty, headerName.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || Array("!#$%&'*+-.^_`|~".utf8).contains($0) }),
                  !headerValue.contains(where: { $0.asciiValue.map { $0 < 32 && $0 != 9 || $0 == 127 } ?? false }) else { return L("HTTP 头名称或值无效") }
            if action == "header-replace-regex", headerPattern.isEmpty { return L("正则不能为空") }
            fields = [headerName, headerPattern, headerValue]
        case .body where action == "jq":
            return pattern.contains(where: \.isWhitespace) || StructuredConfig.trim(filter).isEmpty || !ProfilePageConfig.singleLine(filter)
                ? L("jq 过滤器须为一行，URL 正则不能包含空格") : nil
        case .body:
            guard !pairs.isEmpty, pairs.allSatisfy({ !$0.pattern.isEmpty }) else { return L("至少需要一对正文匹配和替换内容") }
            fields = pairs.flatMap { [$0.pattern, $0.replacement] }
        case .local:
            guard !pattern.contains(where: \.isWhitespace), !["\"", "#", ";", "//"].contains(where: pattern.hasPrefix), ProfilePageConfig.singleLine(data), ProfilePageConfig.singleLine(headers), !headers.contains("\""),
                  let code = Int(status), (200...999).contains(code) else { return L("本地映射需要 200–999 状态码，内容不能换行，响应头不能包含双引号") }
            if !updateInterval.isEmpty, Int(updateInterval) == nil { return L("更新间隔须为整数秒") }
            // A value the core would read as something else is not written.
            guard let read = Self(kind: .local, line: line), read.data == (dataType == "tiny-gif" ? "" : data), read.headers == headers else { return L("内容包含无法保存的换行或引号组合，调整后重试") }
            if dataType == "base64", Data(base64Encoded: data) == nil { return L("Base64 数据无效") }
            if dataType == "file" && data.isEmpty { return L("文件路径或地址不能为空") }
            return nil
        }
        return fields.allSatisfy(RewriteTokens.representable) ? nil : L("内容包含无法保存的换行或引号组合，调整后重试")
    }
}

/// Writes the MITM settings back, changing only the lines of the keys that differ, line endings kept.
enum RewriteMitmConfig {
    static func settings(in text: String) -> MitmSettings {
        MitmSettings(text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n"))
    }
    static func applying(_ settings: MitmSettings, to text: String) -> String {
        let original = Self.settings(in: text)
        var result = text
        let values: [(String, String?, Bool)] = [
            ("hostname", settings.hostnames.isEmpty ? nil : settings.hostnames.joined(separator: ", "), settings.hostnames != original.hostnames),
            ("enable", settings.enabled ? "true" : "false", settings.enabled != original.enabled),
            ("http-capture", settings.httpCapture ? "true" : "false", settings.httpCapture != original.httpCapture)
        ]
        for (key, value, changed) in values where changed {
            result = ProfilePageConfig(text: result).setting(key: key, value: value, in: "MITM")
        }
        return result
    }
}
