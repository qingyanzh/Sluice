import Foundation
import CryptoKit

/// Tokens the coding tools used, read from their own session logs on this Mac:
/// Codex (`~/.codex/sessions`, the ChatGPT app and the `codex` command) and Claude Code
/// (`~/.claude/projects`, the Claude app's Code and the `claude` command). Ordinary chats in
/// ChatGPT or Claude leave no token record anywhere Sluice can read, so they are not counted.
/// Only the lines that carry usage are decoded; conversation text is never read into a value.
enum TokenTool: String, Sendable { case codex, claude }

struct TokenCounts: Codable, Equatable, Sendable {
    /// Input not served from the cache.
    var input = 0
    var cacheRead = 0
    var cacheWrite = 0
    /// Output, reasoning and thinking included.
    var output = 0
    var total: Int { [input, cacheRead, cacheWrite, output].reduce(0, Self.add) }

    private static func add(_ a: Int, _ b: Int) -> Int {
        let (value, overflow) = max(0, a).addingReportingOverflow(max(0, b))
        return overflow ? Int.max : value
    }

    static func + (a: TokenCounts, b: TokenCounts) -> TokenCounts {
        TokenCounts(input: add(a.input, b.input), cacheRead: add(a.cacheRead, b.cacheRead),
                    cacheWrite: add(a.cacheWrite, b.cacheWrite), output: add(a.output, b.output))
    }
    static func += (a: inout TokenCounts, b: TokenCounts) { a = a + b }
}

struct TokenEvent: Codable, Equatable, Sendable {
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
    /// Account evidence recorded for this event. New records use the Claude
    /// desktop timeline; legacy email stamps are retained without reassigning them.
    var login: String? = nil
    /// Stable raw usage-row identity; Codex deltas depend on preceding rows.
    var recordID: String? = nil
    /// nil only for old records whose attribution was never captured.
    var attributionRecorded: Bool? = nil
}

/// Attribution evidence available while scanning. Current CLI sign-ins are
/// deliberately not treated as evidence of earlier events. Claude desktop uses
/// its existing account timeline; Codex uses creator_account_id at presentation.
enum TokenLogins {
    struct Snapshot: Sendable {
        var codexEmail: String?
        var claudeEmail: String?
        var timeline = ClaudeAccountTimeline()
    }

    static func current(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                        defaults: UserDefaults = .standard) -> Snapshot {
        Snapshot(timeline: ClaudeAccountTimeline.load(defaults))
    }

    /// The login an event read now belongs to.
    static func stamp(_ event: TokenEvent, tool: TokenTool, logins: Snapshot, now: Date) -> String? {
        if tool == .claude, event.source == "claude-desktop" {
            // The Claude app's Code runs under the account open in the app, whenever it was.
            return logins.timeline.account(at: event.date).map { "desktop:" + $0 }
        }
        // A login observed while scanning is not evidence of who wrote an older
        // line, even within the polling interval. Codex keeps its workspace.
        return nil
    }

    /// `~/.claude.json`: `oauthAccount.emailAddress`, the `claude` command's own login.
    static func claudeEmail(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = object["oauthAccount"] as? [String: Any],
              let email = account["emailAddress"] as? String, !email.isEmpty else { return nil }
        return email.lowercased()
    }

    /// `~/.codex/auth.json`: the email claim of the ChatGPT sign-in's ID token.
    static func codexEmail(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = object["tokens"] as? [String: Any],
              let token = tokens["id_token"] as? String else { return nil }
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let payload = Data(base64Encoded: base64),
              let claims = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let email = claims["email"] as? String, !email.isEmpty else { return nil }
        return email.lowercased()
    }

    /// The address in an `email:` login.
    static func email(_ login: String?) -> String? {
        guard let login, login.hasPrefix("email:") else { return nil }
        return String(login.dropFirst(6))
    }

    /// The saved Claude account key in a `desktop:` login.
    static func desktopKey(_ login: String?) -> String? {
        guard let login, login.hasPrefix("desktop:") else { return nil }
        return String(login.dropFirst(8))
    }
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
            let int = { (key: String) in max(0, (total[key] as? NSNumber)?.intValue ?? 0) }
            // OpenAI counts cached (and cache-written) input inside input_tokens.
            let cached = int("cached_input_tokens"), written = int("cache_write_input_tokens")
            let now = TokenCounts(input: max(0, max(0, int("input_tokens") - cached) - written), cacheRead: cached,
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
        let int = { (key: String) in max(0, (usage[key] as? NSNumber)?.intValue ?? 0) }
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

}

/// What Sluice has already counted, kept in its own file so the numbers outlive the logs:
/// Codex and Claude delete or move session files, and a day whose logs are gone must not read
/// as a day without use. Each session file's counted tokens are kept in 5-minute slots under the
/// file's name (a session Codex moves into `archived_sessions` keeps its name, so it is not
/// counted twice), with the Claude message ids it counted, so a resumed session that copies those
/// messages does not count them again after the original file is gone.
struct TokenLedger: Codable, Equatable, Sendable {
    struct Slot: Codable, Equatable, Sendable {
        /// Start of the 5-minute slot, seconds since 1970.
        var t: Int
        /// Exact Claude event time, for account switches inside an aggregation slot.
        var attributionTime: Double? = nil
        var source: String
        var model: String
        var account: String?
        /// `TokenEvent.login`; absent in ledgers written before logins were noted.
        var login: String? = nil
        var attributionRecorded: Bool? = nil
        var input: Int
        var cacheRead: Int
        var cacheWrite: Int
        var output: Int
    }

    struct File: Codable, Equatable, Sendable {
        var tool: String
        var slots: [Slot]
        /// Claude: the message ids this file's tokens were counted under.
        var ids: [String]?
        /// Exact usage events with their original evidence, including unknown.
        /// Optional so ledgers from before this field continue to decode.
        var attributions: [String: TokenEvent]? = nil
        var legacySlots: [Slot]? = nil
        var covered: Set<String>? = nil
        var pendingLegacy: Set<String>? = nil
        var eventOrder: [String]? = nil
    }

    var version = 1
    var files: [String: File] = [:]

    static let slotLength = 300

    static func eventKey(_ event: TokenEvent) -> String {
        if let identity = event.recordID { return String(event.date.timeIntervalSince1970) + "|" + identity }
        let fields = [String(event.date.timeIntervalSince1970), event.source, event.model,
                      event.account ?? "", event.id ?? "", String(event.counts.input),
                      String(event.counts.cacheRead), String(event.counts.cacheWrite), String(event.counts.output)]
        let data = Data(fields.map { String($0.utf8.count) + ":" + $0 }.joined().utf8)
        return String(event.date.timeIntervalSince1970) + "|" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func identified(_ events: [TokenEvent]) -> [(key: String, event: TokenEvent)] {
        var occurrences: [String: Int] = [:]
        return events.map { event in
            let key = eventKey(event), index = occurrences[key, default: 0]
            occurrences[key] = index + 1
            return (key + "|" + String(index), event)
        }
    }

    /// Old aggregate slots are canonical history: their rows cannot be
    /// attributed safely after the fact. Exact count prefixes mark covered rows;
    /// unresolved buckets keep the old total and defer ambiguous new rows.
    struct Attribution {
        var events: [TokenEvent]
        var legacy: [Slot] = []
        var covered: Set<String> = []
        var pending: Set<String> = []
    }
    static func attributionGroup(_ event: TokenEvent, tool: TokenTool) -> String {
        let time = tool == .claude ? event.date.timeIntervalSince1970
            : Double(Int(event.date.timeIntervalSince1970) / slotLength * slotLength)
        let fields = [String(time), event.source, event.model, event.account ?? ""]
        return fields.map { String($0.utf8.count) + ":" + $0 }.joined()
    }
    static func preservingAttribution(_ events: [TokenEvent], from old: File?, tool: TokenTool) -> Attribution {
        guard let old else { return Attribution(events: events) }
        let legacy = old.attributions == nil ? old.slots : old.legacySlots ?? []
        let oldEvents = Self.events(File(tool: old.tool, slots: legacy, ids: nil))
        let history = Dictionary(grouping: oldEvents, by: { attributionGroup($0, tool: tool) })
        var migrated = Attribution(events: [], legacy: legacy, covered: old.covered ?? [],
                                   pending: old.attributions == nil ? Set(history.keys) : old.pendingLegacy ?? [])
        let identified = Self.identified(events)
        let parsed = Dictionary(grouping: identified, by: { attributionGroup($0.event, tool: tool) })
        for key in migrated.pending {
            guard let saved = history[key], let candidates = parsed[key] else { continue }
            let expected = saved.reduce(TokenCounts()) { $0 + $1.counts }
            var total = TokenCounts(), prefix: [String] = []
            for (identity, event) in candidates {
                total += event.counts; prefix.append(identity)
                if total == expected {
                    migrated.covered.formUnion(prefix)
                    migrated.pending.remove(key)
                    break
                }
            }
        }
        var recorded = old.attributions ?? [:]
        for (key, event) in identified where !migrated.covered.contains(key)
            && !migrated.pending.contains(attributionGroup(event, tool: tool)) {
            if recorded[key] == nil { recorded[key] = event }
        }
        var seen = Set<String>()
        let order = identified.map(\.key) + (old.eventOrder ?? []) + recorded.keys.sorted()
        migrated.events = order.filter { seen.insert($0).inserted }.compactMap { recorded[$0] }
        return migrated
    }

    /// A file's ledger key: its tool and name, wherever it lies now.
    static func key(_ url: URL, tool: TokenTool) -> String { tool.rawValue + ":" + url.lastPathComponent }

    static func file(_ events: [TokenEvent], tool: TokenTool) -> File {
        var slots: [String: Slot] = [:]
        var order: [String] = []
        for event in events {
            // Claude attribution follows account switches within a five-minute slot.
            let t = Int(event.date.timeIntervalSince1970) / slotLength * slotLength
            let attributionTime = tool == .claude ? event.date.timeIntervalSince1970 : nil
            let key = "\(t)|\(attributionTime ?? 0)|\(event.source)|\(event.model)|\(event.account ?? "")|\(event.login ?? "")"
            if slots[key] == nil {
                order.append(key)
                slots[key] = Slot(t: t, attributionTime: attributionTime, source: event.source, model: event.model, account: event.account,
                                  login: event.login, attributionRecorded: event.attributionRecorded, input: 0, cacheRead: 0, cacheWrite: 0, output: 0)
            }
            let slot = slots[key]!
            let counts = TokenCounts(input: slot.input, cacheRead: slot.cacheRead, cacheWrite: slot.cacheWrite, output: slot.output) + event.counts
            slots[key]!.input = counts.input
            slots[key]!.cacheRead = counts.cacheRead
            slots[key]!.cacheWrite = counts.cacheWrite
            slots[key]!.output = counts.output
        }
        let ids = tool == .claude ? events.compactMap(\.id) : nil
        let identified = Self.identified(events)
        let evidence = Dictionary(uniqueKeysWithValues: identified.map { ($0.key, $0.event) })
        return File(tool: tool.rawValue, slots: order.compactMap { slots[$0] }, ids: ids, attributions: evidence, eventOrder: identified.map(\.key))
    }

    static func events(_ file: File) -> [TokenEvent] {
        file.slots.map { slot in
            TokenEvent(date: Date(timeIntervalSince1970: slot.attributionTime ?? TimeInterval(slot.t)), source: slot.source, model: slot.model,
                       account: slot.account, id: nil,
                       counts: TokenCounts(input: slot.input, cacheRead: slot.cacheRead, cacheWrite: slot.cacheWrite, output: slot.output),
                       login: slot.login, attributionRecorded: slot.attributionRecorded)
        }
    }

    /// Drops what is older than `since`, and files left with nothing.
    mutating func prune(since: Date) {
        let cutoff = Int(since.timeIntervalSince1970)
        for (key, var file) in files {
            file.slots.removeAll { $0.t + Self.slotLength <= cutoff }
            file.legacySlots?.removeAll { $0.t + Self.slotLength <= cutoff }
            if let legacy = file.legacySlots {
                let groups = Set(Self.events(File(tool: file.tool, slots: legacy, ids: nil)).map { Self.attributionGroup($0, tool: TokenTool(rawValue: file.tool) ?? .codex) })
                file.pendingLegacy = file.pendingLegacy?.intersection(groups)
            }
            file.attributions = file.attributions?.filter { $0.value.date >= since }
            if let evidence = file.attributions { file.eventOrder = file.eventOrder?.filter { evidence[$0] != nil } }
            file.covered = file.covered.map { Set($0.filter { Double($0.split(separator: "|").first ?? "") ?? 0 >= since.timeIntervalSince1970 }) }
            if file.slots.isEmpty { files[key] = nil } else { files[key] = file }
        }
    }

    static func load(_ url: URL) -> TokenLedger {
        guard let data = try? Data(contentsOf: url),
              let ledger = try? JSONDecoder().decode(TokenLedger.self, from: data) else { return TokenLedger() }
        return ledger
    }

    func save(_ url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static var standardURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sluice/token-usage.json")
    }
}

/// Reads the logs, then only what was appended since. One file's events are kept with it,
/// so a file that shrank or was replaced is simply read again. What was counted goes into the
/// ledger, which still supplies a file's tokens after the file itself is deleted.
actor TokenLogScanner {
    struct Root: Sendable {
        let tool: TokenTool
        let directory: URL
    }

    private struct FileState {
        var offset = 0
        /// The file read (its inode): a replacement under the same path, of any size, is
        /// another file and is read from the start.
        var identity: UInt64?
        var codex = TokenLogParser.CodexState()
        var events: [TokenEvent] = []
        var partial = Data()
        var skippingLongLine = false
    }

    static let readChunkSize = 64 * 1024
    static let maxLineSize = 4 * 1024 * 1024

    private let roots: [Root]
    private let horizon: TimeInterval
    private let ledgerURL: URL?
    private let logins: @Sendable () -> TokenLogins.Snapshot
    private var ledger: TokenLedger?
    private var files: [String: FileState] = [:]

    init(roots: [Root], horizon: TimeInterval = TokenReport.horizon, ledgerURL: URL? = nil,
         logins: @escaping @Sendable () -> TokenLogins.Snapshot = { TokenLogins.Snapshot() }) {
        self.roots = roots
        self.horizon = horizon
        self.ledgerURL = ledgerURL
        self.logins = logins
    }

    static func standard(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> TokenLogScanner {
        TokenLogScanner(roots: [
            Root(tool: .codex, directory: home.appendingPathComponent(".codex/sessions")),
            Root(tool: .codex, directory: home.appendingPathComponent(".codex/archived_sessions")),
            Root(tool: .claude, directory: home.appendingPathComponent(".claude/projects")),
        ], ledgerURL: TokenLedger.standardURL, logins: { TokenLogins.current(home: home) })
    }

    /// Every event of the last `horizon`, per tool, with Claude's repeated messages counted once:
    /// from the logs still on disk, and from the ledger for logs that are gone.
    func scan(now: Date = .now) -> [TokenTool: [TokenEvent]] {
        guard !Task.isCancelled else { return [:] }
        let since = now.addingTimeInterval(-horizon)
        let signedIn = logins()
        var stored = ledger ?? ledgerURL.map(TokenLedger.load) ?? TokenLedger()
        stored.prune(since: since)
        var found: [(root: Root, url: URL, key: String)] = []
        var present = Set<String>()
        for root in roots {
            guard !Task.isCancelled else { return [:] }
            for url in logs(in: root.directory, since: since) {
                let key = TokenLedger.key(url, tool: root.tool)
                // The same session in two places (moved while being read): the first one counts.
                guard present.insert(key).inserted else { continue }
                found.append((root, url, key))
            }
        }
        // Files gone from disk keep what they counted, ids included.
        var next = TokenLedger()
        var seen = Set<String>()
        // Ownership predates directory order: a resumed copy encountered first
        // cannot steal a message from its persisted original (even a deleted one).
        var owners: [String: String] = [:]
        for key in stored.files.keys.sorted() {
            guard let file = stored.files[key] else { continue }
            for id in file.ids ?? [] where owners[file.tool + id] == nil { owners[file.tool + id] = key }
        }
        var result: [TokenTool: [TokenEvent]] = [:]
        for (key, file) in stored.files where !present.contains(key) {
            guard let tool = TokenTool(rawValue: file.tool) else { continue }
            next.files[key] = file
            for id in file.ids ?? [] { seen.insert(tool.rawValue + id) }
            result[tool, default: []] += TokenLedger.events(file)
        }
        for (root, url, key) in found {
            guard !Task.isCancelled else { return [:] }
            var counted: [TokenEvent] = []
            let parsed = read(url, tool: root.tool, since: since, logins: signedIn, now: now)
            let attribution = TokenLedger.preservingAttribution(parsed, from: stored.files[key], tool: root.tool)
            for event in attribution.events {
                if let id = event.id {
                    if let owner = owners[root.tool.rawValue + id], owner != key { continue }
                    guard seen.insert(root.tool.rawValue + id).inserted else { continue }
                }
                counted.append(event)
            }
            var file = TokenLedger.file(counted, tool: root.tool)
            file.legacySlots = attribution.legacy.isEmpty ? nil : attribution.legacy
            file.covered = attribution.covered.isEmpty ? nil : attribution.covered
            file.pendingLegacy = attribution.pending.isEmpty ? nil : attribution.pending
            file.slots += attribution.legacy
            if !attribution.legacy.isEmpty {
                file.ids = Array(Set((file.ids ?? []) + (stored.files[key]?.ids ?? [])))
                for id in stored.files[key]?.ids ?? [] { seen.insert(root.tool.rawValue + id) }
            }
            result[root.tool, default: []] += counted + TokenLedger.events(.init(tool: root.tool.rawValue, slots: attribution.legacy, ids: nil))
            if file.slots.isEmpty {
                // A file still on disk with nothing in range: keep what it had, if anything.
                if let old = stored.files[key] { next.files[key] = old }
            } else {
                next.files[key] = file
            }
        }
        guard !Task.isCancelled else { return [:] }
        if next != ledger, let ledgerURL { next.save(ledgerURL) }
        ledger = next
        // The ledger owns historical usage; parser state is needed only for current paths.
        let paths = Set(found.map { $0.url.path })
        files = files.filter { paths.contains($0.key) }
        return result
    }

    /// Cache sizes for regression checks, without exposing session contents.
    func cacheUsage() -> (files: Int, events: Int, bufferedBytes: Int) {
        (files.count, files.values.reduce(0) { $0 + $1.events.count },
         files.values.reduce(0) { $0 + $1.partial.count })
    }

    private func logs(in directory: URL, since: Date) -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let walk = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: keys,
                                                        options: [.skipsHiddenFiles]) else { return [] }
        var found: [URL] = []
        for case let url as URL in walk where url.pathExtension == "jsonl" {
            guard !Task.isCancelled else { return [] }
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                  (values.contentModificationDate ?? .distantPast) >= since else { continue }
            found.append(url)
        }
        return found.sorted { $0.path < $1.path }
    }

    private func read(_ url: URL, tool: TokenTool, since: Date, logins: TokenLogins.Snapshot, now: Date) -> [TokenEvent] {
        let path = url.path
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        let identity = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
        var state = files[path] ?? FileState()
        // Replaced (another inode) or truncated: read it again.
        if size < state.offset || (state.identity != nil && identity != state.identity) { state = FileState() }
        state.identity = identity
        state.events.removeAll { $0.date < since }
        guard size > state.offset, let handle = try? FileHandle(forReadingFrom: url) else {
            files[path] = state
            return state.events
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(state.offset))
            let markers = tool == .codex ? TokenLogParser.codexMarkers : TokenLogParser.claudeMarkers
            // Stop at the size observed above, even if a busy session keeps growing.
            while state.offset < size {
                guard !Task.isCancelled else { return [] }
                guard let chunk = try handle.read(upToCount: min(Self.readChunkSize, size - state.offset)), !chunk.isEmpty else { break }
                var start = chunk.startIndex
                while start < chunk.endIndex {
                    let newline = chunk[start...].firstIndex(of: 0x0A)
                    let end = newline ?? chunk.endIndex
                    let fragment = chunk[start..<end]
                    if !state.skippingLongLine {
                        if state.partial.count + fragment.count <= Self.maxLineSize {
                            state.partial.append(contentsOf: fragment)
                        } else {
                            // Conversation lines can be arbitrarily large. Discard through the
                            // next newline, including across scans, then resume normally.
                            state.partial = Data()
                            state.skippingLongLine = true
                        }
                    }
                    if let newline {
                        if !state.skippingLongLine, markers.contains(where: { state.partial.range(of: $0) != nil }) {
                            let event = tool == .codex ? TokenLogParser.codexLine(state.partial, state: &state.codex)
                                : TokenLogParser.claudeLine(state.partial)
                            // Parsing old totals still advances Codex's cumulative baseline.
                            if var event, event.date >= since {
                                event.recordID = SHA256.hash(data: state.partial).map { String(format: "%02x", $0) }.joined()
                                event.attributionRecorded = true
                                // Noted once, when the line is first read; kept with the event.
                                event.login = TokenLogins.stamp(event, tool: tool, logins: logins, now: now)
                                state.events.append(event)
                            }
                        }
                        state.partial = Data()
                        state.skippingLongLine = false
                        start = chunk.index(after: newline)
                    } else { break }
                }
                state.offset += chunk.count
            }
        } catch {}
        files[path] = state
        return state.events
    }
}

/// Totals for one tool by day (the last 7), week (the last 8, from Monday) and month (the
/// last 6), and where each one's tokens came from.
struct TokenReport: Equatable, Sendable {
    enum Scale: Int, CaseIterable, Hashable, Sendable {
        case day, week, month
        var title: String { ["按日", "按周", "按月"][rawValue] }
        /// How many of the latest days, weeks or months are shown.
        var count: Int { [30, 12, 6][rawValue] }
        var component: Calendar.Component { [.day, .weekOfYear, .month][rawValue] }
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

    /// One day, week or month: when it starts and what was used in it.
    struct Bucket: Equatable, Sendable, Identifiable {
        let start: Date
        var breakdown = Breakdown()
        var id: Date { start }
    }

    var series: [Scale: [Bucket]] = [:]

    /// Oldest first; the last one is today, this week or this month.
    func buckets(_ scale: Scale) -> [Bucket] { series[scale] ?? [] }

    /// Weeks start on Monday.
    static func calendar(_ base: Calendar) -> Calendar {
        var calendar = base
        calendar.firstWeekday = 2
        return calendar
    }

    /// `account` names the account an event belongs to (nil: it cannot be told).
    static func make(_ events: [TokenEvent], tool: TokenTool, now: Date = .now, calendar base: Calendar = .current,
                     account: (TokenEvent) -> String?) -> TokenReport {
        let calendar = calendar(base)
        var report = TokenReport()
        let ranges = Scale.allCases.map { scale in
            let current = calendar.dateInterval(of: scale.component, for: now)?.start ?? calendar.startOfDay(for: now)
            return (0..<scale.count).reversed().compactMap { calendar.date(byAdding: scale.component, value: -$0, to: current) }
        }
        // Each event is named once (its source and account), not once per scale: the account
        // may take a search of the account timeline.
        let earliest = ranges.compactMap(\.first).min() ?? now
        let latest = now.addingTimeInterval(60)
        var sourceNames: [String: String] = [:]
        let shown = events.compactMap { event -> (TokenEvent, String, String)? in
            guard event.date >= earliest, event.date <= latest else { return nil }
            let source = sourceNames[event.source] ?? {
                let name = sourceName(event.source, tool: tool); sourceNames[event.source] = name; return name
            }()
            return (event, source, account(event) ?? unattributed)
        }
        for (scale, starts) in zip(Scale.allCases, ranges) {
            var maps = Array(repeating: (sources: [String: TokenCounts](), models: [String: TokenCounts](), accounts: [String: TokenCounts]()),
                             count: starts.count)
            var totals = Array(repeating: TokenCounts(), count: starts.count)
            for (event, source, owner) in shown {
                guard let index = lastStart(starts, atOrBefore: event.date) else { continue }
                totals[index] += event.counts
                maps[index].sources[source, default: TokenCounts()] += event.counts
                maps[index].models[event.model, default: TokenCounts()] += event.counts
                maps[index].accounts[owner, default: TokenCounts()] += event.counts
            }
            let lines = { (map: [String: TokenCounts]) in
                map.map { Line(name: $0.key, counts: $0.value) }.sorted { ($0.counts.total, $1.name) > ($1.counts.total, $0.name) }
            }
            report.series[scale] = starts.indices.map { index in
                Bucket(start: starts[index], breakdown: Breakdown(total: totals[index], sources: lines(maps[index].sources),
                                                                  models: lines(maps[index].models), accounts: lines(maps[index].accounts)))
            }
        }
        return report
    }

    /// The index of the last of `starts` (ascending) at or before `date`.
    static func lastStart(_ starts: [Date], atOrBefore date: Date) -> Int? {
        var low = 0, high = starts.count
        while low < high {
            let middle = (low + high) / 2
            if starts[middle] <= date { low = middle + 1 } else { high = middle }
        }
        return low == 0 ? nil : low - 1
    }

    /// How far back the logs are read: the oldest month shown, plus a margin.
    static let horizon: TimeInterval = 190 * 86400

    /// The short name under a bar: "今天", "11/12"; "本周", "11/3"; "本月", "10 月".
    static func label(_ start: Date, scale: Scale, latest: Bool, calendar base: Calendar = .current) -> String {
        let calendar = calendar(base)
        let parts = calendar.dateComponents([.month, .day], from: start)
        let month = parts.month ?? 0, day = parts.day ?? 0
        switch scale {
        case .day: return latest ? L("今天") : "\(month)/\(day)"
        case .week: return latest ? L("本周") : "\(month)/\(day)"
        case .month: return latest ? L("本月") : L("\(month) 月")
        }
    }

    /// The full name of a bucket, above its total: "11 月 17 日", "11/10 – 11/16", "2026 年 11 月".
    static func title(_ start: Date, scale: Scale, calendar base: Calendar = .current) -> String {
        let calendar = calendar(base)
        let parts = calendar.dateComponents([.year, .month, .day], from: start)
        switch scale {
        case .day:
            return L("\(parts.month ?? 0) 月 \(parts.day ?? 0) 日")
        case .week:
            let last = calendar.date(byAdding: .day, value: 6, to: start) ?? start
            let end = calendar.dateComponents([.month, .day], from: last)
            return "\(parts.month ?? 0)/\(parts.day ?? 0) – \(end.month ?? 0)/\(end.day ?? 0)"
        case .month:
            return L("\(parts.year ?? 0) 年 \(parts.month ?? 0) 月")
        }
    }

    /// Lines Sluice read before it noted logins, or read too long after they were written.
    static let unattributed = "未记录账号"

    /// The log's name for a client, as people know it.
    static func sourceName(_ raw: String, tool: TokenTool) -> String {
        switch tool {
        case .codex:
            switch raw {
            case "Codex Desktop": return "ChatGPT 应用"
            case "codex_cli_rs", "codex-tui", "codex_tui": return "Codex 命令行"
            case "codex_exec": return "Codex 命令行（非交互）"
            case "codex_vscode": return "VS Code 扩展"
            case "", "codex": return "其他来源"
            default: return raw
            }
        case .claude:
            switch raw {
            case "claude-desktop": return "Claude 应用"
            case "cli": return "Claude Code 命令行"
            case "claude-vscode": return "VS Code 扩展"
            case "sdk-ts", "sdk-py", "sdk-cli": return "Agent SDK"
            case "": return "其他来源"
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
/// saw a switch. Lines read now carry their login (`TokenLogins`); the timeline serves older ones.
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
