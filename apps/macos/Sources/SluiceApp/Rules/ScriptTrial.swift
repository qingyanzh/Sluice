import Foundation
import SluiceMenuKit

/// A body in a sample: text people edit, or bytes that are no text, kept as they came.
struct ScriptSampleBody: Equatable {
    var text = ""
    /// Set when the body is not text; emptying it goes back to text.
    var bytes: Data?
    var data: Data { bytes ?? Data(text.utf8) }

    init(text: String = "") { self.text = text }
    /// How bytes that are no text are named.
    static func binary(_ data: Data) -> String { String(format: L("二进制正文，%@"), DisplayFormat.bytes(Int64(data.count), precision: .detail)) }
    init(_ body: HTTPExchange.Body?) {
        guard let body, !body.isEmpty, !body.isOpaque else { return }
        if let text = body.text { self.text = text } else { bytes = body.data }
    }
}

/// What a script is tried on, as the editor's fields hold it.
struct ScriptSample: Equatable {
    var url = "https://example.com/"
    var method = "GET"
    var headers = "Accept: */*"
    var body = ScriptSampleBody()
    var status = "200"
    var responseHeaders = "Content-Type: application/json"
    var responseBody = ScriptSampleBody(text: "{\"ok\":true}")
    var host = "example.com"
    var port = "443"
    var protocolName = "HTTPS"
    var process = ""
    var address = ""
    var data = "{}"

    enum Problem: String, Equatable { case headers, responseHeaders, status, port, data }
    /// The first field the core could not read, for the kind that uses it.
    func problem(for kind: ScriptKind) -> Problem? {
        switch kind {
        case .httpRequest: Self.pairs(headers) == nil ? .headers : nil
        case .httpResponse:
            if Self.pairs(headers) == nil { .headers }
            else if Self.pairs(responseHeaders) == nil { .responseHeaders }
            else if !(Int(status).map { (100...599).contains($0) } ?? false) { .status }
            else { nil }
        case .rule: UInt16(port).map { $0 > 0 } == true ? nil : .port
        case .event: (try? JSONSerialization.jsonObject(with: Data(data.utf8), options: .fragmentsAllowed)) == nil ? .data : nil
        case .dns, .cron: nil
        }
    }
    /// `Name: value` lines; nil when a line is not one.
    static func pairs(_ text: String) -> [[String]]? {
        var out: [[String]] = []
        for line in text.components(separatedBy: .newlines) where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else { return nil }
            out.append([line[..<colon].trimmingCharacters(in: .whitespaces), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)])
        }
        return out
    }
    /// An address a simple pattern matches, to begin with; nil when guessing gives none.
    static func address(matching pattern: String) -> String? {
        var text = pattern.replacingOccurrences(of: #"(\?|$)"#, with: "").replacingOccurrences(of: "https?", with: "https")
        if text.hasPrefix("^") { text.removeFirst() }
        if text.hasSuffix("$") { text.removeLast() }
        text = text.replacingOccurrences(of: ".*", with: "a").replacingOccurrences(of: "\\", with: "")
        if !text.contains("://") { text = "https://" + text }
        guard URL(string: text)?.host() != nil, text.range(of: pattern, options: .regularExpression) != nil else { return nil }
        return text
    }
    static func text(_ headers: [HTTPExchange.Header]) -> String {
        headers.filter { !$0.name.hasPrefix(":") }.map { "\($0.name): \($0.value)" }.joined(separator: "\n")
    }

    /// As the core reads it (`script::trial::Sample`).
    var payload: [String: Any] {
        ["url": url, "method": method, "headers": Self.pairs(headers) ?? [], "body": body.data.base64EncodedString(),
         "status": Int(status) ?? 200, "response_headers": Self.pairs(responseHeaders) ?? [], "response_body": responseBody.data.base64EncodedString(),
         "host": host, "port": Int(port) ?? 443, "protocol": protocolName, "process": process, "address": address,
         "data": (try? JSONSerialization.jsonObject(with: Data(data.utf8), options: .fragmentsAllowed)) ?? [String: Any]()]
    }
}

/// What the core says of a script's options and source without running it (`sluice script-check`).
struct ScriptCheck: Decodable, Equatable {
    struct Syntax: Decodable, Equatable {
        let error: String
        var line: Int?
        var column: Int?
    }
    /// The option `error` is about, as the profile spells it.
    var option: String?
    var error: String?
    var syntax: Syntax?
    /// When a timed script would next run.
    var next_ms: Int64?
    var next: Date? { next_ms.map { Date(timeIntervalSince1970: Double($0) / 1000) } }

    /// `error` in the app's language, for beside its field.
    var optionMessage: String? {
        guard let error else { return nil }
        let words: String? = switch option {
        case "pattern": L("正则表达式无效")
        case "cronexp": L("计划无效，按“分 时 日 月 周”填写，例如 0 9 * * *")
        case "event-name": L("选择事件")
        case "timeout": L("输入大于 0、不超过 300 的秒数")
        case "max-size": L("输入 1 到 16777216 的字节数")
        case "script-update-interval": L("输入秒数")
        default: nil
        }
        return words ?? error
    }
}

/// What a trial run came to (`script::trial`).
struct ScriptTrial: Decodable, Equatable {
    struct Message: Decodable, Equatable {
        var url: String?
        var method: String?
        var status: Int?
        let headers: [[String]]
        let body: String
        var data: Data { Data(base64Encoded: body) ?? Data() }
    }
    struct Write: Decodable, Equatable { let key: String; var value: String? }
    struct Attempt: Decodable, Equatable { let method: String; let url: String; let sent: Bool; var error: String? }
    struct Change: Decodable, Equatable { let operation: String; let target: String; let value: String }
    struct Notice: Decodable, Equatable { let title: String; let subtitle: String; let body: String }

    let effect: String
    /// Whether the sample's address is one the script runs for; nil for kinds without a pattern.
    var matches: Bool?
    var before: Message?
    var after: Message?
    let run: ScriptRunStatus
    let writes: [Write]
    let notifications: [Notice]
    let requests: [Attempt]
    let changes: [Change]
    var value_omitted: Bool?
    /// What the script passed to `$done`, indented.
    var value: String?

    private enum Keys: String, CodingKey { case effect, matches, before, after, run, writes, notifications, requests, changes, value_omitted }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        effect = try fields.decode(String.self, forKey: .effect)
        matches = try fields.decodeIfPresent(Bool.self, forKey: .matches)
        before = try fields.decodeIfPresent(Message.self, forKey: .before)
        after = try fields.decodeIfPresent(Message.self, forKey: .after)
        run = try fields.decode(ScriptRunStatus.self, forKey: .run)
        writes = try fields.decode([Write].self, forKey: .writes)
        notifications = try fields.decode([Notice].self, forKey: .notifications)
        requests = try fields.decode([Attempt].self, forKey: .requests)
        changes = try fields.decode([Change].self, forKey: .changes)
        value_omitted = try fields.decodeIfPresent(Bool.self, forKey: .value_omitted)
    }
    static func decode(_ data: Data) throws -> ScriptTrial {
        var trial = try JSONDecoder().decode(ScriptTrial.self, from: data)
        if let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], let value = object["value"], !(value is NSNull),
           let text = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]) {
            trial.value = String(data: text, encoding: .utf8)
        }
        return trial
    }

    /// One thing the script changed in the message: what it was and what it is, nil where there was none.
    struct Difference: Equatable, Identifiable {
        let part: String
        var before: String?
        var after: String?
        var id: String { part }
    }
    /// The message as it was beside the message as the script leaves it.
    var differences: [Difference] {
        guard effect == "message", let before, let after else { return [] }
        var out: [Difference] = []
        func compare(_ part: String, _ a: String?, _ b: String?) { if a != b { out.append(Difference(part: part, before: a, after: b)) } }
        compare(L("地址"), before.url, after.url)
        compare(L("状态码"), before.status.map(String.init), after.status.map(String.init))
        let old = Self.headers(before), new = Self.headers(after)
        for name in Set(old.keys).union(new.keys).sorted() { compare(name, old[name], new[name]) }
        if before.body != after.body {
            let texts = (Self.preview(before.data), Self.preview(after.data))
            // Two long bodies may differ only past what is shown: then their sizes are.
            let shown = texts.0 == texts.1 ? (ScriptSampleBody.binary(before.data), ScriptSampleBody.binary(after.data)) : texts
            out.append(Difference(part: L("正文"), before: shown.0, after: shown.1))
        }
        return out
    }
    static func headers(_ message: Message) -> [String: String] {
        message.headers.filter { $0.count == 2 }.reduce(into: [:]) { out, pair in
            let name = pair[0].lowercased()
            out[name] = out[name].map { $0 + "\n" + pair[1] } ?? pair[1]
        }
    }
    static func preview(_ data: Data) -> String {
        guard let text = String(data: data, encoding: .utf8) else { return ScriptSampleBody.binary(data) }
        return text.count > 4_000 ? String(text.prefix(4_000)) + "…" : text
    }
}

extension APIClient {
    func scriptRuns(_ name: String) async throws -> [ScriptRunStatus] {
        try JSONDecoder().decode([ScriptRunStatus].self, from: await requestData("GET", "/v1/scripts/\(ModuleEntry.encode(name))/runs"))
    }
    /// The source the core runs, for a script with no file on this Mac.
    func scriptSource(_ name: String) async throws -> String? {
        struct Answer: Decodable { let source: String? }
        return try JSONDecoder().decode(Answer.self, from: await requestData("GET", "/v1/scripts/\(ModuleEntry.encode(name))/source")).source
    }
}

extension Core {
    /// The largest request the core takes for a trial, source and sample together (`trial::MAX_REQUEST`).
    static let scriptTrialLimit = 8 << 20

    private static func scriptRequest(_ line: String, source: String, sample: ScriptSample? = nil, network: Bool = false) throws -> Data {
        var request: [String: Any] = ["script": line, "source": source, "network": network]
        if let sample { request["sample"] = sample.payload }
        return try JSONSerialization.data(withJSONObject: request)
    }

    /// Nil when the core could not be asked.
    func checkScript(_ line: String, source: String) async -> ScriptCheck? {
        guard let binary = coreBinary, let request = try? Self.scriptRequest(line, source: source) else { return nil }
        let (status, out) = await runTool(binary.path, ["script-check"], timeout: 10, input: request)
        return status == 0 ? Self.answer(out).flatMap { try? JSONDecoder().decode(ScriptCheck.self, from: $0) } : nil
    }

    /// Runs a script that need not be saved: in the running core, else in a core started for it,
    /// which knows no network, groups or stored values.
    func tryScript(_ line: String, source: String, sample: ScriptSample, network: Bool, limit: TimeInterval) async throws -> ScriptTrial {
        let request = try Self.scriptRequest(line, source: source, sample: sample, network: network)
        guard request.count <= Self.scriptTrialLimit else { throw APIError(message: L("源码和样例合计超过 8 MB，无法试运行")) }
        if state == .running, let api {
            do { return try ScriptTrial.decode(await api.requestData("POST", "/v1/scripts/trial", body: request, timeout: limit + 15)) }
            // A core older than this app, until it restarts.
            catch let error as APIError where error.status == 404 {}
        }
        guard let binary = coreBinary else { throw APIError(message: L("找不到 Sluice 内核")) }
        let directory = URL(fileURLWithPath: configPath).deletingLastPathComponent().path
        let (status, out) = await runTool(binary.path, ["script-trial", directory], timeout: limit + 15, input: request)
        try Task.checkCancellation()
        guard status == 0, let answer = Self.answer(out) else { throw APIError(message: out.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return try ScriptTrial.decode(answer)
    }
    /// A tool's log lines share its output; the answer is its last line.
    nonisolated static func answer(_ output: String) -> Data? {
        output.split(whereSeparator: \.isNewline).last { $0.hasPrefix("{") }.map { Data($0.utf8) }
    }
}
