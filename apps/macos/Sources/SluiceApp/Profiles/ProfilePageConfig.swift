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
    var headerValue = ""
    var pairs: [Pair] = [.init()]
    var dataType = "text"
    var data = ""
    var status = "200"
    var headers = ""
    init(kind: Kind) { self.kind = kind; if kind == .header { action = "header-add" } }
    init?(kind: Kind, line: String) {
        self.init(kind: kind)
        if kind == .local {
            guard let space = line.firstIndex(where: \.isWhitespace) else { return nil }
            pattern = String(line[..<space])
            guard let options = Self.options(String(line[space...])) else { return nil }
            var seen: Set<String> = []
            for option in options {
                guard let (key, raw) = ProfilePageConfig.keyValue(option), seen.insert(key).inserted else { return nil }
                let value = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                switch key {
                case "data-type": dataType = value
                case "data": data = value
                case "status-code": status = value
                case "header": headers = value
                case "enabled":
                    guard ["true", "false"].contains(value) else { return nil }
                    enabled = value == "true"
                default: return nil
                }
            }
            guard seen.contains("data"), ["text", "file", "base64"].contains(dataType) else { return nil }
            return
        }
        let (on, rest) = Self.unswitched(line)
        enabled = on
        guard var tokens = RewriteTokens.parse(rest) else { return nil }
        if kind != .url, let first = tokens.first, ["http-request", "http-response"].contains(first) {
            response = first == "http-response"; tokens.removeFirst()
        }
        guard let first = tokens.first else { return nil }
        pattern = first
        switch kind {
        case .url:
            guard tokens.count == 3, ["302", "307", "reject", "reject-200", "reject-img", "reject-dict", "reject-array", "header"].contains(tokens[2].lowercased()) else { return nil }
            replacement = tokens[1]; action = tokens[2].lowercased()
        case .header:
            guard tokens.count >= 3, ["header-add", "header-del", "header-replace"].contains(tokens[1].lowercased()) else { return nil }
            action = tokens[1].lowercased(); headerName = tokens[2]; headerValue = tokens.dropFirst(3).joined(separator: " ")
        case .body:
            guard tokens.count >= 3, tokens.count % 2 == 1 else { return nil }
            pairs = stride(from: 1, to: tokens.count, by: 2).map { Pair(pattern: tokens[$0], replacement: tokens[$0 + 1]) }
        case .local: break
        }
    }
    /// A `[Map Local]` entry's options, split at the commas outside quotes.
    static func options(_ text: String) -> [String]? {
        var quoted = false, part = "", options: [String] = []
        for char in text {
            if char == "\"" { quoted.toggle() }
            if char == ",", !quoted { options.append(part); part = "" } else { part.append(char) }
        }
        return quoted ? nil : options + [part]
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
        case .header: return ([direction, pattern, action, headerName] + (action == "header-del" ? [] : [headerValue])).map(render).joined(separator: " ")
        case .body: return ([direction, pattern] + pairs.flatMap { [$0.pattern, $0.replacement] }).map(render).joined(separator: " ")
        case .local:
            return "\(pattern) data-type=\(dataType), data=\"\(data)\", status-code=\(status)" + (headers.isEmpty ? "" : ", header=\"\(headers)\"")
        }
    }
    var detail: String {
        switch kind {
        case .url: action.hasPrefix("reject") ? L(action == "reject" ? "拒绝请求" : action == "reject-200" ? "拒绝：空响应" : action == "reject-dict" ? "拒绝：空 JSON 对象" : action == "reject-array" ? "拒绝：空 JSON 数组" : "拒绝：透明图片") : "\(action == "header" ? L("内部改写") : action) → \(replacement)"
        case .header: "\(L(response ? "响应" : "请求")) · \(L(action == "header-add" ? "追加" : action == "header-del" ? "删除" : "替换")) · \(headerName) \(action == "header-del" ? "" : headerValue)"
        case .body: L(response ? "响应" : "请求") + " · " + pairs.map { "\($0.pattern) → \($0.replacement)" }.joined(separator: "；")
        case .local: "\(status) · \(dataType) · \(data)"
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
            fields = [headerName, headerValue]
        case .body:
            guard !pairs.isEmpty, pairs.allSatisfy({ !$0.pattern.isEmpty }) else { return L("至少需要一对正文匹配和替换内容") }
            fields = pairs.flatMap { [$0.pattern, $0.replacement] }
        case .local:
            guard !pattern.contains(where: \.isWhitespace), !["\"", "#", ";", "//"].contains(where: pattern.hasPrefix), [data, headers].allSatisfy({ ProfilePageConfig.singleLine($0) && !$0.contains("\"") }),
                  let code = Int(status), (200...999).contains(code) else { return L("本地映射需要 200–999 状态码，内容和响应头不能包含双引号或换行") }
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
