import Foundation

/// What sets a script off, and so what it is given and may answer (`type=` in the profile).
enum ScriptKind: String, CaseIterable, Identifiable {
    case httpRequest = "http-request", httpResponse = "http-response", rule, dns, cron, event

    var id: String { rawValue }
    var isHTTP: Bool { self == .httpRequest || self == .httpResponse }
    var title: String {
        switch self {
        case .httpRequest: L("HTTP 请求")
        case .httpResponse: L("HTTP 响应")
        case .rule: L("规则脚本")
        case .dns: "DNS"
        case .cron: L("定时")
        case .event: L("事件")
        }
    }
    var detail: String {
        switch self {
        case .httpRequest: L("请求发出前运行，可修改地址、请求头和正文，或直接返回响应。HTTPS 请求需先解密")
        case .httpResponse: L("收到响应后运行，可修改状态码、响应头和正文。HTTPS 请求需先解密")
        case .rule: L("由规则 SCRIPT,名称,策略 调用，决定请求是否匹配该规则")
        case .dns: L("由 [Host] 中的 域名 = script:名称 调用，返回地址或指定 DNS 服务器")
        case .cron: L("按计划运行，错过的时间不补")
        case .event: L("在网络变化、内核启动、配置重载或收到通知时运行")
        }
    }
    /// The option that says when it runs.
    var conditionKey: String? {
        switch self {
        case .httpRequest, .httpResponse: "pattern"
        case .cron: "cronexp"
        case .event: "event-name"
        case .rule, .dns: nil
        }
    }
    /// Options that mean something for some kinds only: left out of the others when saved.
    static let particular: [String: Set<ScriptKind>] = [
        "pattern": [.httpRequest, .httpResponse], "cronexp": [.cron], "event-name": [.event],
        "requires-body": [.httpRequest, .httpResponse], "max-size": [.httpRequest, .httpResponse],
        "binary-body-mode": [.httpRequest, .httpResponse], "full-header-mode": [.httpRequest, .httpResponse],
    ]
}

/// One `[Script]` entry, edited option by option: those the editor does not know, their order and
/// their quotes stay as written.
struct ScriptDefinition: Equatable {
    private struct Option: Equatable {
        let key: String
        var written: String
        var value: String { ScriptDefinition.unquoted(written) }
    }
    var name: String
    private var options: [Option] = []

    init(name: String, kind: ScriptKind) {
        self.name = name
        self.kind = kind
    }
    init?(line: String) {
        guard let eq = line.firstIndex(of: "=") else { return nil }
        name = line[..<eq].trimmingCharacters(in: .whitespaces)
        options = ModuleEntry.split(String(line[line.index(after: eq)...])).compactMap { part in
            guard let eq = part.firstIndex(of: "=") else { return nil }
            return Option(key: part[..<eq].trimmingCharacters(in: .whitespaces), written: part[part.index(after: eq)...].trimmingCharacters(in: .whitespaces))
        }
        guard !name.isEmpty, self["type"] != nil else { return nil }
    }
    /// A module's script, from what the core says of it.
    init(status: ScriptStatus) {
        name = status.name
        self["type"] = status.type
        self["script-path"] = status.path
        self["pattern"] = status.pattern
        self["cronexp"] = status.cronexp
        self["event-name"] = status.event_name
        if status.requires_body == true { self["requires-body"] = "true" }
        if status.binary_body_mode == true { self["binary-body-mode"] = "true" }
        if status.full_header_mode == true { self["full-header-mode"] = "true" }
        if let size = status.max_size, size != Self.defaultMaxSize { self["max-size"] = String(size) }
        if let timeout = status.timeout, timeout != Self.defaultTimeout { self["timeout"] = String(timeout) }
        if let argument = status.argument, !argument.isEmpty { self["argument"] = argument }
    }

    /// The core's defaults (`ScriptConfig::parse`), shown where an option is not written.
    static let defaultTimeout = 5.0
    static let defaultMaxSize = 1024 * 1024
    static let largestMaxSize = 16 * 1024 * 1024
    static let defaultUpdateInterval = 86_400

    /// An option's value without its quotes. Setting the value it has changes nothing; `nil` or an
    /// empty text takes the option out.
    subscript(_ key: String) -> String? {
        get { options.last { $0.key == key }?.value }
        set {
            guard newValue != self[key] else { return }
            guard let newValue, !newValue.isEmpty else { options.removeAll { $0.key == key }; return }
            if let at = options.lastIndex(where: { $0.key == key }) { options[at].written = Self.quoted(newValue) }
            else { options.append(Option(key: key, written: Self.quoted(newValue))) }
        }
    }
    var kind: ScriptKind {
        get { ScriptKind(rawValue: self["type"] ?? "") ?? .httpRequest }
        set { self["type"] = newValue.rawValue }
    }
    var path: String {
        get { self["script-path"] ?? "" }
        set { self["script-path"] = newValue }
    }
    var isRemote: Bool { Self.isRemote(path) }
    static func isRemote(_ path: String) -> Bool { path.hasPrefix("http://") || path.hasPrefix("https://") }
    func isOn(_ key: String, unless fallback: Bool = false) -> Bool { self[key].map { $0 == "true" } ?? fallback }
    /// A switch at its default is not written.
    mutating func set(_ key: String, _ on: Bool, fallback: Bool = false) { self[key] = on == fallback ? nil : String(on) }

    /// The entry as the profile has it, without what its kind has no use for.
    var line: String {
        let kind = kind
        return "\(name) = " + options.filter { ScriptKind.particular[$0.key]?.contains(kind) ?? true }
            .filter { $0.key != "script-update-interval" || isRemote }
            .map { "\($0.key)=\($0.written)" }.joined(separator: ", ")
    }

    private static func unquoted(_ text: String) -> String {
        text.count >= 2 && text.hasPrefix("\"") && text.hasSuffix("\"") ? String(text.dropFirst().dropLast()) : text
    }
    private static func quoted(_ value: String) -> String {
        value.contains(",") || value.hasPrefix("\"") || value != value.trimmingCharacters(in: .whitespaces) ? "\"\(value)\"" : value
    }
    /// The first option the profile's one-line format cannot hold: it has no escape for a quote
    /// beside a comma, nor for a line break.
    var unwritable: String? {
        options.first { option in
            guard !option.written.contains(where: \.isNewline) else { return true }
            let parts = ModuleEntry.split("\(option.key)=\(option.written), end=1")
            return parts != ["\(option.key)=\(option.written)", "end=1"]
        }?.key
    }
    /// Why a name cannot be used; nil when it can.
    static func problem(name: String, others: Set<String>) -> String? {
        let name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return L("输入脚本名称") }
        if ["#", ";", "//", "["].contains(where: name.hasPrefix) || name.contains(where: { "=,()".contains($0) || $0.isNewline }) {
            return L("名称不能以 #、;、//、[ 开头，不能包含 =、逗号或括号")
        }
        return others.contains(name) ? L("已有同名脚本") : nil
    }
}

/// Edits of the `[Script]` section and of what names a script elsewhere. Comments, blank lines and
/// every other section stay as they are.
extension ScriptProfile {
    private static func sectioned(_ text: String) -> [(section: String, line: String, raw: String)] {
        var section = ""
        return text.components(separatedBy: "\n").map { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("["), line.hasSuffix("]") { section = String(line.dropFirst().dropLast()); return ("", line, raw) }
            return (["#", ";", "//"].contains { line.hasPrefix($0) } ? "" : section, line, raw)
        }
    }
    private static func name(of line: String) -> String? {
        line.firstIndex(of: "=").map { line[..<$0].trimmingCharacters(in: .whitespaces) }
    }
    /// The `[Script]` lines that hold an entry, by their place in the file.
    private static func places(_ lines: [(section: String, line: String, raw: String)]) -> [(at: Int, name: String)] {
        lines.enumerated().compactMap { at, line in line.section == "Script" ? name(of: line.line).map { (at, $0) } : nil }
    }

    static func definition(_ name: String, in text: String) -> ScriptDefinition? {
        ConfigText.lines(of: "Script", in: text).first { self.name(of: $0) == name }.flatMap(ScriptDefinition.init(line:))
    }

    static func adding(_ script: ScriptDefinition, to text: String) -> String { ConfigText.insert(script.line, into: "Script", of: text) }

    /// `name`'s entry as `script`; a new name is carried to the rules and hosts that use it.
    static func replacing(_ name: String, with script: ScriptDefinition, in text: String) -> String? {
        var lines = sectioned(text)
        guard let place = places(lines).first(where: { $0.name == name }) else { return nil }
        lines[place.at].raw = script.line
        guard script.name != name else { return lines.map(\.raw).joined(separator: "\n") }
        return lines.map { line in
            switch line.section {
            case "Rule": line.raw.replacing(reference(to: name)) { "\($0.output.1)\(script.name)" }
            case "Host" where hostScript(line.line) == name:
                line.raw.replacingOccurrences(of: "script:\(name)", with: "script:\(script.name)")
            default: line.raw
            }
        }.joined(separator: "\n")
    }

    static func removing(_ names: Set<String>, from text: String) -> String {
        let lines = sectioned(text)
        let gone = Set(places(lines).filter { names.contains($0.name) }.map(\.at))
        return lines.enumerated().filter { !gone.contains($0.offset) }.map(\.element.raw).joined(separator: "\n")
    }

    /// Several switches in one edit, so one undo takes them back together.
    static func setting(_ names: [String], enabled: Bool, in text: String) -> String {
        names.reduce(text) { setting($1, enabled: enabled, in: $0) ?? $0 }
    }

    /// The entries `names` put before the one now `gap`-th (the count puts them last): the entries
    /// change places among their own lines. Nil when nothing would move.
    static func moving(_ names: Set<String>, to gap: Int, in text: String) -> String? {
        var lines = sectioned(text)
        let places = places(lines)
        guard gap >= 0, gap <= places.count, !names.isEmpty else { return nil }
        let entries = places.map { (name: $0.name, raw: lines[$0.at].raw) }
        let order = entries[..<gap].filter { !names.contains($0.name) } + entries.filter { names.contains($0.name) } + entries[gap...].filter { !names.contains($0.name) }
        guard order.map(\.name) != entries.map(\.name) else { return nil }
        for (place, entry) in zip(places, order) { lines[place.at].raw = entry.raw }
        return lines.map(\.raw).joined(separator: "\n")
    }

    /// The rule and host lines that call `name`: they stop the profile from loading without it.
    static func uses(of name: String, in text: String) -> [String] {
        sectioned(text).filter { line in
            line.section == "Rule" ? line.line.contains(reference(to: name)) : line.section == "Host" && hostScript(line.line) == name
        }.map(\.line)
    }
    /// `SCRIPT,name` as a rule or inside a combined one; the keyword is captured with what is before the name.
    private static func reference(to name: String) -> Regex<(Substring, Substring)> {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        // The pattern is this code's own around an escaped name: it always compiles.
        return try! Regex("((?:^|[(,])\\s*(?i:SCRIPT)\\s*,\\s*)\(escaped)(?=\\s*(?:[,)]|$))", as: (Substring, Substring).self)
    }
    private static func hostScript(_ line: String) -> String? {
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        return value.hasPrefix("script:") ? String(value.dropFirst("script:".count)) : nil
    }
}
