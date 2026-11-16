import Foundation

/// Tokens the coding tools used, read from their own session logs on this Mac:
/// Codex (`~/.codex/sessions`, the ChatGPT app and the `codex` command) and Claude Code
/// (`~/.claude/projects`, the Claude app's Code and the `claude` command). Ordinary chats in
/// ChatGPT or Claude leave no token record anywhere Sluice can read, so they are not counted.
/// Only the lines that carry usage are decoded; conversation text is never read into a value.
enum TokenTool: String, Sendable { case codex, claude }

struct TokenCounts: Equatable, Sendable {
    /// Input not served from the cache.
    var input = 0
    var cacheRead = 0
    var cacheWrite = 0
    /// Output, reasoning and thinking included.
    var output = 0
    var total: Int { input + cacheRead + cacheWrite + output }

    static func + (a: TokenCounts, b: TokenCounts) -> TokenCounts {
        TokenCounts(input: a.input + b.input, cacheRead: a.cacheRead + b.cacheRead,
                    cacheWrite: a.cacheWrite + b.cacheWrite, output: a.output + b.output)
    }
    static func += (a: inout TokenCounts, b: TokenCounts) { a = a + b }
}

struct TokenEvent: Equatable, Sendable {
    let date: Date
    /// The log's own name for where it came from: Codex's `originator`, Claude's `entrypoint`.
    let source: String
    let model: String
    /// Codex: the ChatGPT account the session ran under (`creator_account_id`). Claude: nil.
    let account: String?
    /// Claude: the message id. Claude Code logs one message once per content block and copies
    /// history into resumed sessions, so a message is counted once across all files.
    let id: String?
    let counts: TokenCounts
}

enum TokenLogParser {
    /// Where one Codex session file stands, so an appended file is read on from `offset`.
    struct CodexState: Sendable {
        var originator = ""
        var account: String?
        var model = ""
        /// The session's running total so far; each `token_count` adds what it grew by.
        var running: TokenCounts?
    }

    static let codexMarkers = [#""token_count""#, #""session_meta""#, #""turn_context""#].map { Data($0.utf8) }
    static let claudeMarkers = [Data(#""usage""#.utf8)]

    /// One line of a Codex session log; returns the tokens it adds, if any.
    static func codexLine(_ line: Data, state: inout CodexState) -> TokenEvent? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let payload = object["payload"] as? [String: Any] else { return nil }
        switch object["type"] as? String {
        case "session_meta":
            state.originator = payload["originator"] as? String ?? state.originator
            state.account = payload["creator_account_id"] as? String ?? state.account
            return nil
        case "turn_context":
            if let model = payload["model"] as? String, !model.isEmpty { state.model = model }
            return nil
        case "event_msg":
            guard payload["type"] as? String == "token_count",
                  let info = payload["info"] as? [String: Any],
                  let total = info["total_token_usage"] as? [String: Any],
                  let date = timestamp(object["timestamp"]) else { return nil }
            let int = { (key: String) in (total[key] as? NSNumber)?.intValue ?? 0 }
            // OpenAI counts cached (and cache-written) input inside input_tokens.
            let cached = int("cached_input_tokens"), written = int("cache_write_input_tokens")
            let now = TokenCounts(input: max(0, int("input_tokens") - cached - written), cacheRead: cached,
                                  cacheWrite: written, output: int("output_tokens"))
            var added = now
            if let before = state.running {
                let delta = TokenCounts(input: now.input - before.input, cacheRead: now.cacheRead - before.cacheRead,
                                        cacheWrite: now.cacheWrite - before.cacheWrite, output: now.output - before.output)
                // A total that went down started over (a compacted or restarted session).
                let restarted = [delta.input, delta.cacheRead, delta.cacheWrite, delta.output].contains { $0 < 0 }
                added = restarted ? now : delta
            }
            state.running = now
            guard added.total > 0 else { return nil }
            return TokenEvent(date: date, source: state.originator.isEmpty ? "codex" : state.originator,
                              model: state.model.isEmpty ? "未知模型" : state.model, account: state.account, id: nil, counts: added)
        default:
            return nil
        }
    }

    /// One line of a Claude Code session log; returns the assistant message's usage, if any.
    static func claudeLine(_ line: Data) -> TokenEvent? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              object["type"] as? String == "assistant",
              let message = object["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              let date = timestamp(object["timestamp"]) else { return nil }
        let model = message["model"] as? String ?? ""
        // Messages Claude Code writes itself (errors, interruptions) cost nothing.
        guard model != "<synthetic>" else { return nil }
        let int = { (key: String) in (usage[key] as? NSNumber)?.intValue ?? 0 }
        let counts = TokenCounts(input: int("input_tokens"), cacheRead: int("cache_read_input_tokens"),
                                 cacheWrite: int("cache_creation_input_tokens"), output: int("output_tokens"))
        guard counts.total > 0 else { return nil }
        return TokenEvent(date: date, source: object["entrypoint"] as? String ?? "",
                          model: model.isEmpty ? "未知模型" : model, account: nil,
                          id: message["id"] as? String ?? object["requestId"] as? String, counts: counts)
    }

    private static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let iso = ISO8601DateFormatter()

    static func timestamp(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        return isoFractional.date(from: text) ?? iso.date(from: text)
    }

    /// Calls `body` for each complete line of `data` that contains one of `markers`; returns
    /// how many bytes were complete lines (a line still being written waits for next time).
    static func completeLines(_ data: Data, markers: [Data], _ body: (Data) -> Void) -> Int {
        var start = data.startIndex
        var consumed = 0
        while let newline = data[start...].firstIndex(of: 0x0A) {
            let line = data[start..<newline]
            if markers.contains(where: { line.range(of: $0) != nil }) { body(Data(line)) }
            start = data.index(after: newline)
            consumed = start - data.startIndex
        }
        return consumed
    }
}

/// Reads the logs, then only what was appended since. One file's events are kept with it,
/// so a file that shrank or was replaced is simply read again.
actor TokenLogScanner {
    struct Root: Sendable {
        let tool: TokenTool
        let directory: URL
    }

    private struct FileState {
        var offset = 0
        var codex = TokenLogParser.CodexState()
        var events: [TokenEvent] = []
    }

    private let roots: [Root]
    private let horizon: TimeInterval
    private var files: [String: FileState] = [:]

    init(roots: [Root], horizon: TimeInterval = 31 * 86400) {
        self.roots = roots
        self.horizon = horizon
    }

    static func standard(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> TokenLogScanner {
        TokenLogScanner(roots: [
            Root(tool: .codex, directory: home.appendingPathComponent(".codex/sessions")),
            Root(tool: .codex, directory: home.appendingPathComponent(".codex/archived_sessions")),
            Root(tool: .claude, directory: home.appendingPathComponent(".claude/projects")),
        ])
    }

    /// Every event of the last `horizon`, per tool, with Claude's repeated messages counted once.
    func scan(now: Date = .now) -> [TokenTool: [TokenEvent]] {
        var seen = Set<String>()
        var result: [TokenTool: [TokenEvent]] = [:]
        for root in roots {
            for url in logs(in: root.directory, since: now.addingTimeInterval(-horizon)) {
                let events = read(url, tool: root.tool)
                for event in events where event.date >= now.addingTimeInterval(-horizon) {
                    if let id = event.id {
                        guard seen.insert(root.tool.rawValue + id).inserted else { continue }
                    }
                    result[root.tool, default: []].append(event)
                }
            }
        }
        return result
    }

    private func logs(in directory: URL, since: Date) -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let walk = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: keys,
                                                        options: [.skipsHiddenFiles]) else { return [] }
        var found: [URL] = []
        for case let url as URL in walk where url.pathExtension == "jsonl" {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                  (values.contentModificationDate ?? .distantPast) >= since else { continue }
            found.append(url)
        }
        return found.sorted { $0.path < $1.path }
    }

    private func read(_ url: URL, tool: TokenTool) -> [TokenEvent] {
        let path = url.path
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
        var state = files[path] ?? FileState()
        if size < state.offset { state = FileState() }   // replaced or truncated: read it again
        guard size > state.offset, let handle = try? FileHandle(forReadingFrom: url) else {
            files[path] = state
            return state.events
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(state.offset))
            guard let data = try handle.readToEnd() else { files[path] = state; return state.events }
            let markers = tool == .codex ? TokenLogParser.codexMarkers : TokenLogParser.claudeMarkers
            var codex = state.codex
            var added: [TokenEvent] = []
            let consumed = TokenLogParser.completeLines(data, markers: markers) { line in
                let event = tool == .codex ? TokenLogParser.codexLine(line, state: &codex) : TokenLogParser.claudeLine(line)
                if let event { added.append(event) }
            }
            state.codex = codex
            state.offset += consumed
            state.events += added
        } catch {}
        files[path] = state
        return state.events
    }
}

/// Totals for one tool over today, 7 and 30 days, and where they came from.
struct TokenReport: Equatable, Sendable {
    enum Period: Int, CaseIterable, Hashable, Sendable {
        case today, week, month
        var title: String {
            switch self {
            case .today: "今天"
            case .week: "近 7 天"
            case .month: "近 30 天"
            }
        }
        /// Calendar days back from today, today included.
        var days: Int { [1, 7, 30][rawValue] }
    }

    struct Line: Equatable, Sendable, Identifiable {
        let name: String
        let counts: TokenCounts
        var id: String { name }
    }

    struct Breakdown: Equatable, Sendable {
        var total = TokenCounts()
        var sources: [Line] = []
        var models: [Line] = []
        var accounts: [Line] = []
    }

    var periods: [Period: Breakdown] = [:]

    func breakdown(_ period: Period) -> Breakdown { periods[period] ?? Breakdown() }

    /// `account` names the account an event belongs to (nil: it cannot be told).
    static func make(_ events: [TokenEvent], tool: TokenTool, now: Date = .now, calendar: Calendar = .current,
                     account: (TokenEvent) -> String?) -> TokenReport {
        let today = calendar.startOfDay(for: now)
        var report = TokenReport()
        for period in Period.allCases {
            let since = calendar.date(byAdding: .day, value: -(period.days - 1), to: today) ?? today
            var breakdown = Breakdown()
            var sources: [String: TokenCounts] = [:], models: [String: TokenCounts] = [:], accounts: [String: TokenCounts] = [:]
            for event in events where event.date >= since && event.date <= now.addingTimeInterval(60) {
                breakdown.total += event.counts
                sources[sourceName(event.source, tool: tool), default: TokenCounts()] += event.counts
                models[event.model, default: TokenCounts()] += event.counts
                accounts[account(event) ?? unattributed, default: TokenCounts()] += event.counts
            }
            let lines = { (map: [String: TokenCounts]) in
                map.map { Line(name: $0.key, counts: $0.value) }.sorted { ($0.counts.total, $1.name) > ($1.counts.total, $0.name) }
            }
            breakdown.sources = lines(sources); breakdown.models = lines(models); breakdown.accounts = lines(accounts)
            report.periods[period] = breakdown
        }
        return report
    }

    static let unattributed = "未区分账号"

    /// The log's name for a client, as people know it.
    static func sourceName(_ raw: String, tool: TokenTool) -> String {
        switch tool {
        case .codex:
            switch raw {
            case "Codex Desktop": return "ChatGPT 应用"
            case "codex_cli_rs", "codex-tui", "codex_tui": return "Codex 命令行"
            case "codex_exec": return "codex exec"
            case "codex_vscode": return "VS Code 插件"
            case "", "codex": return "Codex"
            default: return raw
            }
        case .claude:
            switch raw {
            case "claude-desktop": return "Claude 桌面端"
            case "cli": return "Claude Code 命令行"
            case "claude-vscode": return "VS Code 插件"
            case "sdk-ts", "sdk-py", "sdk-cli": return "Agent SDK"
            case "": return "未知来源"
            default: return raw
            }
        }
    }

    /// Tokens in millions, or a larger unit once millions get long: "12.34M", "123.5M",
    /// "1.23B" (billions), "1.23T" (trillions). Past 100 of a unit one decimal is enough; the
    /// unit is chosen after rounding, so 999.96M reads "1.00B", never "1000.0M".
    static func amount(_ tokens: Int) -> (value: String, unit: String) {
        var value = Double(max(0, tokens)) / 1_000_000
        for unit in ["M", "B", "T"] {
            let text = String(format: value >= 100 ? "%.1f" : "%.2f", value)
            if (Double(text) ?? value) < 1000 || unit == "T" { return (text, unit) }
            value /= 1000
        }
        return ("0.00", "M")
    }

    static func tokens(_ tokens: Int) -> String {
        let (value, unit) = amount(tokens)
        return value + unit
    }
}

/// When each saved Claude account was the one open in the Claude app, so the app's Code
/// tokens (`claude-desktop`) can be told apart by account. Kept from the moment Sluice first
/// saw a switch; earlier tokens, and the `claude` command (its own login), stay unattributed.
struct ClaudeAccountTimeline: Codable, Equatable, Sendable {
    struct Mark: Codable, Equatable, Sendable {
        let date: Date
        /// The saved account's key ("default" or a profile id); nil while the app was closed.
        let account: String?
    }

    var marks: [Mark] = []
    static let key = "claudeDesktop.accountTimeline"
    static let limit = 2000

    static func load(_ defaults: UserDefaults = .standard) -> ClaudeAccountTimeline {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(ClaudeAccountTimeline.self, from: $0) } ?? .init()
    }

    /// Records a change of the open account; the same account again is not a change.
    mutating func note(_ account: String?, at date: Date = .now) -> Bool {
        guard marks.last?.account != account || marks.isEmpty else { return false }
        marks.append(Mark(date: date, account: account))
        if marks.count > Self.limit { marks.removeFirst(marks.count - Self.limit) }
        return true
    }

    func save(_ defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }

    /// The account open at `date`, when Sluice was watching then.
    func account(at date: Date) -> String? {
        guard let index = marks.lastIndex(where: { $0.date <= date }) else { return nil }
        return marks[index].account
    }
}
