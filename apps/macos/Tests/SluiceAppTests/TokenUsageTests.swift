import XCTest
@testable import SluiceApp
import SluiceMenuKit

final class TokenUsageTests: XCTestCase {
    func testExtremeUsageCountersCannotOverflowParsingLedgerOrReports() {
        let event = TokenLogParser.claudeLine(line(claudeMessage("large", at: "2026-11-15T10:00:00Z", input: Int.max, read: Int.max, write: -1, output: 1)))!
        XCTAssertEqual(event.counts.total, Int.max)
        XCTAssertEqual(event.counts.cacheWrite, 0)
        let ledger = TokenLedger.file([event, event], tool: .claude)
        XCTAssertEqual(ledger.slots.first?.input, Int.max)
        XCTAssertEqual(TokenLedger.events(ledger).first?.counts.total, Int.max)
        let report = TokenReport.make([event, event], tool: .claude, now: event.date) { _ in nil }
        XCTAssertEqual(report.buckets(.day).last?.breakdown.total.total, Int.max)
        var state = TokenLogParser.CodexState()
        let data = line(["timestamp": "2026-11-15T10:00:00Z", "type": "event_msg", "payload": ["type": "token_count", "info": ["total_token_usage": ["input_tokens": 0, "cached_input_tokens": Int.max, "cache_write_input_tokens": Int.max]]]])
        XCTAssertEqual(TokenLogParser.codexLine(data, state: &state)?.counts.total, Int.max)
    }
    func testLegacyMixedAccountBucketSurvivesRestartAndNewUsageIsIndependent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = root.appendingPathComponent("session.jsonl"), ledgerURL = root.appendingPathComponent("ledger.json")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stamp = { ISO8601DateFormatter().string(from: $0) }
        let first = now + 1, second = now + 2
        let raw = line(codexTotal(stamp(first), input: 10, cached: 0, output: 0)) + Data([10])
            + line(codexTotal(stamp(second), input: 30, cached: 0, output: 0)) + Data([10])
        try raw.write(to: session)
        let old = [TokenEvent(date:first, source:"codex", model:"未知模型", account:nil, id:nil, counts:.init(input:10), login:"email:a@test"),
                   TokenEvent(date:second, source:"codex", model:"未知模型", account:nil, id:nil, counts:.init(input:20), login:"email:b@test")]
        var file = TokenLedger.file(old, tool:.codex)
        file.attributions = nil // An actual pre-migration ledger with one bucket, two logins.
        var ledger = TokenLedger(); ledger.files[TokenLedger.key(session, tool:.codex)] = file
        ledger.save(ledgerURL)
        func scanner() -> TokenLogScanner {
            TokenLogScanner(roots:[.init(tool:.codex,directory:root)], ledgerURL:ledgerURL,
                            logins:{ .init(codexEmail:"new@test") })
        }
        for _ in 0..<2 {
            let events = await scanner().scan(now:now+10)[.codex] ?? []
            XCTAssertEqual(events.reduce(0) { $0 + $1.counts.total }, 30)
            XCTAssertEqual(Set(events.compactMap(\.login)), ["email:a@test", "email:b@test"])
        }
        let handle = try FileHandle(forWritingTo:session)
        try handle.seekToEnd(); try handle.write(contentsOf:line(codexTotal(stamp(now+3),input:35,cached:0,output:0))+Data([10])); try handle.close()
        let appended = await scanner().scan(now:now+10)[.codex] ?? []
        XCTAssertEqual(appended.reduce(0) { $0 + $1.counts.total }, 35)
        XCTAssertEqual(appended.filter { $0.login == nil }.reduce(0) { $0 + $1.counts.total }, 5)
    }

    func testUnknownAttributionStaysUnknownAfterRestartAndTimelineChanges() async throws {
        let at = Date(timeIntervalSince1970:1_800_000_000)
        let original = TokenEvent(date:at,source:"claude-desktop",model:"m",account:nil,id:"msg",counts:.init(input:7))
        let old = TokenLedger.file([original],tool:.claude)
        var reread = original; reread.login = "desktop:new"
        let restored = TokenLedger.preservingAttribution([reread],from:old,tool:.claude)
        XCTAssertNil(restored.events.first?.login)
        var replacement = reread
        replacement = TokenEvent(date:at+1,source:replacement.source,model:replacement.model,account:nil,id:"different",counts:.init(input:3),login:replacement.login)
        XCTAssertEqual(TokenLedger.preservingAttribution([replacement],from:old,tool:.claude).events.first { $0.id == "different" }?.login,"desktop:new")
    }

    func testLegacyMessageOwnerWinsOverAnEarlierResumedCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let now = Date(timeIntervalSince1970:1_800_000_000)
        let original = root.appendingPathComponent("z-original.jsonl"), resumed = root.appendingPathComponent("a-resumed.jsonl")
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let data = line(claudeMessage("msg_x",at:ISO8601DateFormatter().string(from:now))) + Data([10])
        try data.write(to:original); try data.write(to:resumed)
        var usage = try XCTUnwrap(TokenLogParser.claudeLine(data.dropLast()))
        usage.login = "email:original@test"
        var file = TokenLedger.file([usage],tool:.claude); file.attributions = nil
        var ledger = TokenLedger(); ledger.files[TokenLedger.key(original,tool:.claude)] = file; ledger.save(ledgerURL)
        for _ in 0..<2 {
            let scanner = TokenLogScanner(roots:[.init(tool:.claude,directory:root)],ledgerURL:ledgerURL)
            let events = await scanner.scan(now:now+10)[.claude] ?? []
            XCTAssertEqual(events.reduce(0) { $0 + $1.counts.total },165)
            XCTAssertEqual(events.first?.login,"email:original@test")
        }
    }

    func testUnresolvedLegacyBucketsKeepTheirOriginalFacts() {
        let date = Date(timeIntervalSince1970:1_800_000_000)
        let a = TokenEvent(date:date,source:"cli",model:"m",account:"ws",id:nil,counts:.init(input:10),login:"email:a@test")
        let b = TokenEvent(date:date+1,source:"cli",model:"m",account:"ws",id:nil,counts:.init(input:20),login:"email:b@test")
        var legacy = TokenLedger.file([a,b],tool:.codex); legacy.attributions = nil
        let partial = TokenLedger.preservingAttribution([a],from:legacy,tool:.codex)
        XCTAssertEqual(partial.legacy,legacy.slots)
        XCTAssertTrue(partial.events.isEmpty)
        XCTAssertEqual(partial.pending.count,1)
        let missing = TokenLedger.preservingAttribution([],from:legacy,tool:.codex)
        XCTAssertEqual(missing.legacy,legacy.slots)
        let modern = TokenLedger.file([a],tool:.codex)
        let replacement = TokenLedger.preservingAttribution([b],from:modern,tool:.codex)
        XCTAssertEqual(replacement.events.reduce(0) { $0 + $1.counts.total },30)
        XCTAssertEqual(Set(replacement.events.compactMap(\.login)),["email:a@test","email:b@test"])
    }

    func testRemovingCodexCounterPrefixDoesNotCountTheSameRawRowAgain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let session = root.appendingPathComponent("session.jsonl"), ledgerURL = root.appendingPathComponent("ledger.json")
        let now = Date(timeIntervalSince1970:1_800_000_000)
        let stamp = { ISO8601DateFormatter().string(from:$0) }
        let first = line(codexTotal(stamp(now),input:100,cached:0,output:0))+Data([10])
        let last = line(codexTotal(stamp(now+1),input:150,cached:0,output:0))+Data([10])
        try (first+last).write(to:session)
        func scanner() -> TokenLogScanner { TokenLogScanner(roots:[.init(tool:.codex,directory:root)],ledgerURL:ledgerURL) }
        let before = await scanner().scan(now:now+10)[.codex] ?? []
        XCTAssertEqual(before.map(\.counts.total),[100,50])
        try last.write(to:session,options:.atomic)
        for _ in 0..<2 {
            let after = await scanner().scan(now:now+10)[.codex] ?? []
            XCTAssertEqual(after.reduce(0) { $0 + $1.counts.total },150)
            XCTAssertEqual(Set(after.map(\.counts.total)),[100,50])
        }
    }

    func testIdenticalMetadataEventsKeepTheirMultiplicityAcrossReconciliation() {
        let event = TokenEvent(date:Date(timeIntervalSince1970:1_800_000_000),source:"cli",model:"m",account:nil,id:nil,counts:.init(input:5))
        let old = TokenLedger.file([event,event],tool:.codex)
        XCTAssertEqual(old.attributions?.count,2)
        let next = TokenLedger.preservingAttribution([event,event,event],from:old,tool:.codex)
        XCTAssertEqual(next.events.count,3)
        XCTAssertEqual(next.events.reduce(0) { $0 + $1.counts.total },15)
    }

    private func line(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private func codexTotal(_ at: String, input: Int, cached: Int, output: Int) -> [String: Any] {
        ["timestamp": at, "type": "event_msg", "payload": ["type": "token_count", "info": [
            "total_token_usage": ["input_tokens": input, "cached_input_tokens": cached, "cache_write_input_tokens": 0,
                                  "output_tokens": output, "total_tokens": input + output]]]]
    }

    private func claudeMessage(_ id: String, at: String, entrypoint: String = "cli", model: String = "claude-opus-5-5",
                               input: Int = 10, read: Int = 100, write: Int = 50, output: Int = 5) -> [String: Any] {
        ["type": "assistant", "timestamp": at, "entrypoint": entrypoint, "requestId": "req_" + id,
         "message": ["id": id, "model": model, "usage": ["input_tokens": input, "cache_read_input_tokens": read,
                                                       "cache_creation_input_tokens": write, "output_tokens": output]]]
    }

    func testCodexRunningTotalsBecomeIncrementsAndARestartCountsAgain() {
        var state = TokenLogParser.CodexState()
        XCTAssertNil(TokenLogParser.codexLine(line(["type": "session_meta", "payload": ["originator": "Codex Desktop", "creator_account_id": "acct-1"]]), state: &state))
        XCTAssertNil(TokenLogParser.codexLine(line(["type": "turn_context", "payload": ["model": "gpt-6.1-sol"]]), state: &state))
        let first = TokenLogParser.codexLine(line(codexTotal("2026-11-15T10:00:00.000Z", input: 1000, cached: 600, output: 50)), state: &state)
        XCTAssertEqual(first?.counts, TokenCounts(input: 400, cacheRead: 600, cacheWrite: 0, output: 50))
        XCTAssertEqual(first?.source, "Codex Desktop"); XCTAssertEqual(first?.account, "acct-1"); XCTAssertEqual(first?.model, "gpt-6.1-sol")
        // The same total again (a rate-limit update) adds nothing.
        XCTAssertNil(TokenLogParser.codexLine(line(codexTotal("2026-11-15T10:00:01.000Z", input: 1000, cached: 600, output: 50)), state: &state))
        let second = TokenLogParser.codexLine(line(codexTotal("2026-11-15T10:01:00.000Z", input: 1500, cached: 900, output: 80)), state: &state)
        XCTAssertEqual(second?.counts, TokenCounts(input: 200, cacheRead: 300, cacheWrite: 0, output: 30))
        // A smaller total started over: all of it is new.
        let restarted = TokenLogParser.codexLine(line(codexTotal("2026-11-15T10:02:00.000Z", input: 300, cached: 0, output: 10)), state: &state)
        XCTAssertEqual(restarted?.counts.total, 310)
    }

    func testClaudeUsageAndSyntheticMessages() {
        let event = TokenLogParser.claudeLine(line(claudeMessage("msg_1", at: "2026-11-15T10:00:00.123Z", entrypoint: "claude-desktop")))
        XCTAssertEqual(event?.counts, TokenCounts(input: 10, cacheRead: 100, cacheWrite: 50, output: 5))
        XCTAssertEqual(event?.id, "msg_1"); XCTAssertEqual(event?.source, "claude-desktop")
        XCTAssertNil(TokenLogParser.claudeLine(line(claudeMessage("msg_2", at: "2026-11-15T10:00:00Z", model: "<synthetic>"))))
        XCTAssertNil(TokenLogParser.claudeLine(line(["type": "user", "timestamp": "2026-11-15T10:00:00Z", "message": ["usage": [:]]])))
    }

    func testScannerReadsAppendedLinesCountsAMessageOnceAndWaitsForAHalfWrittenLine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-tokens-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let claude = root.appendingPathComponent("claude/project"), codex = root.appendingPathComponent("codex/2026/11/15")
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        let now = Date()
        let at = ISO8601DateFormatter().string(from: now.addingTimeInterval(-60))
        let jsonl = { (objects: [[String: Any]]) in objects.map { String(decoding: self.line($0), as: UTF8.self) + "\n" }.joined() }
        // The same message twice in one file (one per content block) and again in a resumed session.
        try jsonl([claudeMessage("msg_a", at: at), claudeMessage("msg_a", at: at)]).write(to: claude.appendingPathComponent("one.jsonl"), atomically: true, encoding: .utf8)
        try jsonl([claudeMessage("msg_a", at: at), claudeMessage("msg_b", at: at, output: 7)]).write(to: claude.appendingPathComponent("two.jsonl"), atomically: true, encoding: .utf8)
        let session = codex.appendingPathComponent("rollout.jsonl")
        try jsonl([["type": "session_meta", "payload": ["originator": "codex_exec"]], codexTotal(at, input: 100, cached: 0, output: 10)])
            .write(to: session, atomically: true, encoding: .utf8)
        let scanner = TokenLogScanner(roots: [.init(tool: .claude, directory: root.appendingPathComponent("claude")),
                                              .init(tool: .codex, directory: root.appendingPathComponent("codex"))])
        var events = await scanner.scan(now: now)
        XCTAssertEqual(events[.claude]?.map(\.id), ["msg_a", "msg_b"])
        XCTAssertEqual(events[.codex]?.map(\.counts.total), [110])

        // An appended total, and a line still being written.
        let handle = try FileHandle(forWritingTo: session)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(jsonl([codexTotal(at, input: 250, cached: 100, output: 20)]).utf8))
        try handle.write(contentsOf: Data(#"{"type":"event_msg","payload":{"type":"token_co"#.utf8))
        try handle.close()
        events = await scanner.scan(now: now)
        XCTAssertEqual(events[.codex]?.map(\.counts.total), [110, 160])
    }

    func testLedgerKeepsUsageAfterLogsAreDeletedOrMovedAndAcrossLaunches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-ledger-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let claude = root.appendingPathComponent("claude/project")
        let sessions = root.appendingPathComponent("codex/sessions/2026/11/15"), archived = root.appendingPathComponent("codex/archived")
        for dir in [claude, sessions, archived] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let ledgerURL = root.appendingPathComponent("support/token-usage.json")
        let now = Date()
        let at = ISO8601DateFormatter().string(from: now.addingTimeInterval(-3600))
        let jsonl = { (objects: [[String: Any]]) in objects.map { String(decoding: self.line($0), as: UTF8.self) + "\n" }.joined() }
        let original = claude.appendingPathComponent("a-original.jsonl"), resumed = claude.appendingPathComponent("b-resumed.jsonl")
        try jsonl([claudeMessage("msg_a", at: at)]).write(to: original, atomically: true, encoding: .utf8)
        let rollout = sessions.appendingPathComponent("rollout-1.jsonl")
        try jsonl([["type": "session_meta", "payload": ["originator": "codex_exec"]], codexTotal(at, input: 100, cached: 0, output: 10)])
            .write(to: rollout, atomically: true, encoding: .utf8)
        func scanner() -> TokenLogScanner {
            TokenLogScanner(roots: [.init(tool: .codex, directory: root.appendingPathComponent("codex/sessions")),
                                    .init(tool: .codex, directory: archived),
                                    .init(tool: .claude, directory: root.appendingPathComponent("claude"))], ledgerURL: ledgerURL)
        }
        func totals(_ events: [TokenTool: [TokenEvent]]) -> (Int, Int) {
            ((events[.codex] ?? []).reduce(0) { $0 + $1.counts.total }, (events[.claude] ?? []).reduce(0) { $0 + $1.counts.total })
        }
        let first = scanner()
        var events = await first.scan(now: now)
        XCTAssertEqual(totals(events).0, 110); XCTAssertEqual(totals(events).1, 165)

        // Codex archives the session (moved, same name); Claude resumes into a new file that
        // copies the message, then the original is deleted.
        try FileManager.default.moveItem(at: rollout, to: archived.appendingPathComponent("rollout-1.jsonl"))
        try jsonl([claudeMessage("msg_a", at: at), claudeMessage("msg_b", at: at, output: 7)]).write(to: resumed, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: original)
        events = await first.scan(now: now)
        XCTAssertEqual(totals(events).0, 110, "a moved session is not counted twice")
        XCTAssertEqual(totals(events).1, 165 + 167, "the deleted file's message is kept, and not counted again from the copy")

        // Every log gone, Sluice relaunched: the ledger still has it all.
        try FileManager.default.removeItem(at: root.appendingPathComponent("codex"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("claude"))
        events = await scanner().scan(now: now)
        XCTAssertEqual(totals(events).0, 110); XCTAssertEqual(totals(events).1, 165 + 167)
        XCTAssertEqual(events[.codex]?.first?.source, "codex_exec")

        // Past the horizon it is let go.
        events = await scanner().scan(now: now.addingTimeInterval(TokenReport.horizon + 86400))
        XCTAssertEqual(totals(events).0, 0); XCTAssertEqual(totals(events).1, 0)
    }

    func testScannerPrunesEventsButKeepsCodexBaselineAndEvictsMovedDeletedAndAgedPaths() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let session = root.appendingPathComponent("session.jsonl")
        let now = Date()
        let stamp = { ISO8601DateFormatter().string(from: $0) }
        func append(_ object: [String: Any]) throws {
            let handle = try FileHandle(forWritingTo: session)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line(object) + Data([10]))
        }
        try (line(codexTotal(stamp(now - 120), input: 100, cached: 0, output: 0)) + Data([10])
             + line(codexTotal(stamp(now - 20), input: 150, cached: 0, output: 0)) + Data([10])).write(to: session)
        let scanner = TokenLogScanner(roots: [.init(tool: .codex, directory: root)], horizon: 60,
                                      ledgerURL: root.appendingPathComponent("ledger.json"))
        let initial = await scanner.scan(now: now)
        XCTAssertEqual(initial[.codex]?.map(\.counts.total), [50], "old totals still establish the initial baseline")
        let initialCache = await scanner.cacheUsage()
        XCTAssertEqual(initialCache.events, 1, "old events must never enter the cache")
        // The first event leaves the horizon while the file remains active. Its total must
        // still be the baseline for the next appended event, even though it leaves RAM.
        let later = now + 100
        try append(codexTotal(stamp(later), input: 200, cached: 0, output: 0))
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: session.path)
        var events = await scanner.scan(now: later)
        XCTAssertEqual(events[.codex]?.map(\.counts.total), [50])
        var cache = await scanner.cacheUsage()
        XCTAssertEqual(cache.events, 1)
        let moved = root.appendingPathComponent("archive/session.jsonl")
        try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: session, to: moved)
        events = await scanner.scan(now: later)
        XCTAssertEqual(events[.codex]?.map(\.counts.total), [50])
        cache = await scanner.cacheUsage()
        XCTAssertEqual(cache.files, 1, "the old path must be evicted after ledger reconciliation")
        try FileManager.default.removeItem(at: moved)
        events = await scanner.scan(now: later)
        XCTAssertEqual(events[.codex]?.reduce(0) { $0 + $1.counts.total }, 50, "usage survives eviction in the ledger")
        cache = await scanner.cacheUsage()
        XCTAssertEqual(cache.files, 0)
        try Data().write(to: session)
        _ = await scanner.scan(now: now)
        cache = await scanner.cacheUsage()
        XCTAssertEqual(cache.files, 1)
        _ = await scanner.scan(now: now + 1000)
        cache = await scanner.cacheUsage()
        XCTAssertEqual(cache.files, 0, "aged-out logs must also leave the cache")
    }

    func testChunkedReadsPreserveSplitLinesAndBoundUnterminatedLines() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let session = root.appendingPathComponent("session.jsonl")
        let now = Date()
        let at = ISO8601DateFormatter().string(from: now)
        let usage = line(codexTotal(at, input: 100, cached: 0, output: 0))
        // Force the usage line across a read boundary, then split the next one across scans.
        var data = Data(repeating: 32, count: TokenLogScanner.readChunkSize - 20)
        data.append(10)
        data.append(usage); data.append(10)
        let appended = line(codexTotal(at, input: 180, cached: 0, output: 0))
        data.append(appended.prefix(appended.count / 2))
        try data.write(to: session)
        let scanner = TokenLogScanner(roots: [.init(tool: .codex, directory: root)])
        var events = await scanner.scan(now: now)
        XCTAssertEqual(events[.codex]?.map(\.counts.total), [100])
        func append(_ data: Data) throws {
            let handle = try FileHandle(forWritingTo: session)
            defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: data)
        }
        try append(Data(appended.suffix(from: appended.count / 2)) + Data([10]))
        events = await scanner.scan(now: now)
        XCTAssertEqual(events[.codex]?.map(\.counts.total), [100, 80])
        // No newline for more than the line budget: discard it without keeping or rereading it.
        try append(Data(repeating: 120, count: TokenLogScanner.maxLineSize + TokenLogScanner.readChunkSize))
        _ = await scanner.scan(now: now)
        var cache = await scanner.cacheUsage()
        XCTAssertEqual(cache.bufferedBytes, 0)
        try append(usage + Data([10]) + line(codexTotal(at, input: 200, cached: 0, output: 0)) + Data([10]))
        events = await scanner.scan(now: now)
        XCTAssertEqual(events[.codex]?.map(\.counts.total), [100, 80, 20], "skip through the oversized line's newline and resume")
        cache = await scanner.cacheUsage()
        XCTAssertEqual(cache.bufferedBytes, 0)
        try (line(codexTotal(at, input: 12, cached: 0, output: 0)) + Data([10])).write(to: session)
        events = await scanner.scan(now: now)
        XCTAssertEqual(events[.codex]?.map(\.counts.total), [12, 100, 80, 20], "truncation resets the parser baseline while the ledger keeps previously counted usage")
    }

    func testReportGroupsByDayWeekMonthSourceModelAndAccount() {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = ISO8601DateFormatter().date(from: "2026-11-16T12:00:00Z")!
        let event = { (daysAgo: Double, source: String, model: String, account: String?, total: Int) in
            TokenEvent(date: now.addingTimeInterval(-daysAgo * 86400), source: source, model: model, account: account, id: nil,
                       counts: TokenCounts(input: total, cacheRead: 0, cacheWrite: 0, output: 0))
        }
        let events = [event(0, "Codex Desktop", "gpt-a", "acct-1", 2_000_000), event(0, "codex_exec", "gpt-b", nil, 500_000),
                      event(3, "Codex Desktop", "gpt-a", "acct-2", 1_000_000), event(20, "codex_cli_rs", "gpt-a", "acct-1", 4_000_000),
                      event(40, "Codex Desktop", "gpt-a", "acct-1", 9_000_000)]
        let report = TokenReport.make(events, tool: .codex, now: now, calendar: calendar) { $0.account.map { $0 == "acct-1" ? "工作" : "个人" } }
        let days = report.buckets(.day), weeks = report.buckets(.week), months = report.buckets(.month)
        XCTAssertEqual(days.count, 30); XCTAssertEqual(weeks.count, 12); XCTAssertEqual(months.count, 6)
        XCTAssertEqual(days.suffix(7).map(\.breakdown.total.total), [0, 0, 0, 1_000_000, 0, 0, 2_500_000])
        XCTAssertEqual(days[days.count - 21].breakdown.total.total, 4_000_000, "20 days back is inside the 30-day range")
        XCTAssertEqual(days.last?.breakdown.accounts.map(\.name), ["工作", TokenReport.unattributed])
        // 2026-11-16 is a Monday: this week holds only today; the Friday before is last week.
        XCTAssertEqual(weeks.suffix(3).map(\.breakdown.total.total), [0, 1_000_000, 2_500_000])
        XCTAssertEqual(weeks[weeks.count - 4].breakdown.total.total, 4_000_000, "Tuesday 27 October falls in the week of the 26th")
        XCTAssertEqual(months.suffix(2).map(\.breakdown.total.total), [13_000_000, 3_500_000])
        XCTAssertEqual(months[months.count - 2].breakdown.sources.map(\.name), ["ChatGPT 应用", "Codex 命令行"])
        XCTAssertEqual(months.last?.breakdown.models.first?.name, "gpt-a")
        XCTAssertEqual(TokenReport.label(days[days.count - 4].start, scale: .day, latest: false, calendar: calendar), "11/13")
        XCTAssertEqual(TokenReport.title(weeks[weeks.count - 2].start, scale: .week, calendar: calendar), "11/9 – 11/15")
        // Days and months as every page writes them (DisplayFormat; VM round 16 saw "12 月 13 日").
        let (locale, zone) = (DisplayFormat.locale, DisplayFormat.timeZone)
        defer { DisplayFormat.locale = locale; DisplayFormat.timeZone = zone }
        DisplayFormat.locale = Locale(identifier: "zh-Hans"); DisplayFormat.timeZone = calendar.timeZone
        XCTAssertEqual(TokenReport.title(days[days.count - 4].start, scale: .day, calendar: calendar), "11月13日")
        XCTAssertEqual(TokenReport.title(months[months.count - 1].start, scale: .month, calendar: calendar), "2026年11月")
    }

    func testMillionsAndSourceNames() {
        // DisplayFormat.large (design-system.md 6.7): three significant digits, K to T.
        XCTAssertEqual(TokenReport.tokens(0), "0", "no tokens is 0, not a reading such as 0.00M")
        XCTAssertEqual(TokenReport.tokens(-5), "0")
        XCTAssertEqual(TokenReport.tokens(950), "950")
        XCTAssertEqual(TokenReport.tokens(9_300), "9.30K")
        XCTAssertEqual(TokenReport.tokens(1_234_567), "1.23M")
        XCTAssertEqual(TokenReport.tokens(123_456_789), "123M")
        XCTAssertEqual(TokenReport.tokens(999_960_000), "1.00B", "rounding up to 1000M moves to the next unit")
        XCTAssertEqual(TokenReport.tokens(1_234_000_000), "1.23B")
        XCTAssertEqual(TokenReport.tokens(456_700_000_000), "457B")
        XCTAssertEqual(TokenReport.tokens(2_500_000_000_000), "2.50T")
        XCTAssertEqual(TokenReport.sourceName("claude-desktop", tool: .claude), "Claude 应用")
        XCTAssertEqual(TokenReport.sourceName("codex_exec", tool: .codex), "Codex 命令行（非交互）")
        XCTAssertEqual(TokenReport.sourceName("cli", tool: .claude), "Claude Code 命令行")
        XCTAssertEqual(TokenReport.sourceName("something-new", tool: .codex), "something-new")
    }

    func testClaudeTimelineNamesTheAccountOpenAtATime() {
        var timeline = ClaudeAccountTimeline()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(timeline.note("default", at: t0))
        XCTAssertFalse(timeline.note("default", at: t0 + 15), "the same account again is not a change")
        XCTAssertTrue(timeline.note("work", at: t0 + 100))
        XCTAssertTrue(timeline.note(nil, at: t0 + 200))
        XCTAssertNil(timeline.account(at: t0 - 1), "before Sluice was watching")
        XCTAssertEqual(timeline.account(at: t0 + 50), "default")
        XCTAssertEqual(timeline.account(at: t0 + 150), "work")
        XCTAssertNil(timeline.account(at: t0 + 250), "the app was closed")
    }

    @MainActor func testASingleSavedClaudeAccountOwnsAllAppTokens() {
        let early = Date(timeIntervalSince1970: 1_000), late = Date(timeIntervalSince1970: 5_000)
        var timeline = ClaudeAccountTimeline()
        _ = timeline.note("default", at: Date(timeIntervalSince1970: 3_000))
        let app = { (date: Date) in TokenEvent(date: date, source: "claude-desktop", model: "m", account: nil, id: nil,
                                                 counts: TokenCounts(input: 1, cacheRead: 0, cacheWrite: 0, output: 0)) }
        let cli = TokenEvent(date: late, source: "cli", model: "m", account: nil, id: nil,
                             counts: TokenCounts(input: 1, cacheRead: 0, cacheWrite: 0, output: 0))
        XCTAssertNil(TokenUsageStore.claudeAccountKey(app(early), timeline: timeline), "before the timeline began")
        XCTAssertEqual(TokenUsageStore.claudeAccountKey(app(early), timeline: timeline, soleAccount: "default"), "default")
        XCTAssertEqual(TokenUsageStore.claudeAccountKey(app(late), timeline: timeline, soleAccount: "default"), "default")
        XCTAssertNil(TokenUsageStore.claudeAccountKey(cli, timeline: timeline, soleAccount: "default"), "the claude command signs in by itself")
    }
}

extension TokenUsageTests {
    @MainActor func testDeletedClaudeLogsKeepAttributionAcrossAnAccountSwitchInsideTheSlot() throws {
        var timeline = ClaudeAccountTimeline()
        let start = Date(timeIntervalSince1970: 43_200)
        _ = timeline.note("A", at: start)
        _ = timeline.note("B", at: start.addingTimeInterval(120.5))
        let event = TokenEvent(date: start.addingTimeInterval(120.75), source: "claude-desktop", model: "m", account: nil, id: "one", counts: .init(input: 1, cacheRead: 0, cacheWrite: 0, output: 0))
        let data = try JSONEncoder().encode(TokenLedger.file([event], tool: .claude))
        let recovered = TokenLedger.events(try JSONDecoder().decode(TokenLedger.File.self, from: data))
        XCTAssertEqual(recovered.first?.date, event.date)
        XCTAssertEqual(TokenUsageStore.claudeAccountKey(try XCTUnwrap(recovered.first), timeline: timeline), "B")
    }
}

final class TokenReportCacheTests: XCTestCase {
    /// A redraw (same events, same attribution) takes the report from the cache; new events or a
    /// new attribution make it again, and the result is the same as making it directly.
    @MainActor func testReportsAreMadeOncePerChange() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let event = TokenEvent(date: now.addingTimeInterval(-600), source: "cli", model: "m", account: nil, id: "1",
                               counts: TokenCounts(input: 1, cacheRead: 2, cacheWrite: 3, output: 4))
        let store = TokenUsageStore(events: [.claude: [event]], now: now)
        await store.refresh()
        var made = 0
        let first = store.report(.claude, key: "k") { _ in made += 1; return "x" }
        _ = store.report(.claude, key: "k") { _ in made += 1; return "x" }
        XCTAssertEqual(made, 1)
        XCTAssertEqual(first, TokenReport.make([event], tool: .claude, now: now) { _ in "x" })
        _ = store.report(.claude, key: "other") { _ in made += 1; return "y" }
        XCTAssertEqual(made, 2)
        XCTAssertEqual(store.weekTotal(.claude, key: "a") { _ in true }, 10)
    }

    func testBucketSearchFindsTheLastStartAtOrBefore() {
        let starts = [10, 20, 30].map { Date(timeIntervalSince1970: $0) }
        XCTAssertNil(TokenReport.lastStart(starts, atOrBefore: Date(timeIntervalSince1970: 5)))
        XCTAssertEqual(TokenReport.lastStart(starts, atOrBefore: Date(timeIntervalSince1970: 20)), 1)
        XCTAssertEqual(TokenReport.lastStart(starts, atOrBefore: Date(timeIntervalSince1970: 29)), 1)
        XCTAssertEqual(TokenReport.lastStart(starts, atOrBefore: Date(timeIntervalSince1970: 99)), 2)
    }
}
