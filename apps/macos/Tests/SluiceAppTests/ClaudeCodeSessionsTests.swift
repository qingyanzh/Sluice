import Darwin
import XCTest
@testable import SluiceApp

final class ClaudeCodeSessionsTests: XCTestCase {
    private var support: URL!
    private let fm = FileManager.default
    private var a: URL { support.appendingPathComponent("Claude", isDirectory: true) }
    private var b: URL { support.appendingPathComponent("Claude Accounts/B", isDirectory: true) }
    private func sessions(running: @escaping () -> Bool = { false }, busy: Set<String> = []) -> ClaudeCodeSessions {
        var sessions = ClaudeCodeSessions(support: support)
        sessions.claudeRunning = running
        sessions.inUse = { busy.contains($0.lastPathComponent) }
        sessions.now = { Date(timeIntervalSince1970: 1_795_000_000) }
        return sessions
    }

    override func setUpWithError() throws {
        support = fm.temporaryDirectory.appendingPathComponent("claude-sessions-" + UUID().uuidString, isDirectory: true)
        try signIn(a, account: "acct-a", organizations: ["org-a"])
        try signIn(b, account: "acct-b", organizations: ["org-b"])
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: support) }

    /// What Claude's `config.json` records for a folder signed in.
    private func signIn(_ folder: URL, account: String, organizations: [String]) throws {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var config: [String: Any] = ["lastKnownAccountUuid": account, "locale": "zh-CN"]
        for organization in organizations { config["dxt:allowlistEnabled:\(organization)"] = true }
        try JSONSerialization.data(withJSONObject: config).write(to: folder.appendingPathComponent("config.json"))
    }
    private func place(_ folder: URL, _ path: String) -> URL {
        folder.appendingPathComponent("claude-code-sessions/\(path)", isDirectory: true)
    }
    private func entry(_ dir: URL, _ id: String, activity: Double, title: String = "t") throws {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let json: [String: Any] = ["sessionId": "local_\(id)", "cliSessionId": "c-\(id)", "title": title, "lastActivityAt": activity]
        try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent("local_\(id).json"))
    }
    private func entry(_ folder: URL, _ path: String, _ id: String, activity: Double, title: String = "t") throws {
        try entry(place(folder, path), id, activity: activity, title: title)
    }
    private func title(_ url: URL) throws -> String? {
        (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["title"] as? String
    }
    private func names(_ url: URL) -> Set<String> { Set((try? fm.contentsOfDirectory(atPath: url.path)) ?? []) }
    private func isLink(_ url: URL) -> Bool { (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil }

    /// Claude's own check before it writes a session (`mkdirPrivate`): the place opens as a
    /// directory without following a link, and no folder below the data folder is a link.
    private func claudeCanWrite(_ place: URL, in folder: URL) -> Bool {
        let fd = open(place.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        close(fd)
        var url = place
        while url.path != folder.path {
            if isLink(url) { return false }
            url.deleteLastPathComponent()
        }
        return true
    }

    func testTheWholeListMovesIntoTheFolderClaudeOpensAsRealFolders() throws {
        try entry(b, "acct-b/org-b", "s1", activity: 1)
        try "1793425948779".write(to: place(b, "acct-b/org-b").appendingPathComponent("deleted_gone"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: place(b, "acct-b/org-b").appendingPathComponent("waiting-input"), withIntermediateDirectories: true)
        let sessions = sessions()

        let result = try sessions.gather(into: a, from: [a, b])
        XCTAssertEqual(result.gathered, 1)
        XCTAssertEqual(result.moved, 3)
        XCTAssertEqual(names(place(a, "acct-a/org-a")), ["local_s1.json", "deleted_gone", "waiting-input"])
        XCTAssertTrue(claudeCanWrite(place(a, "acct-a/org-a"), in: a))
        XCTAssertFalse(fm.fileExists(atPath: place(b, "acct-b/org-b").path), "one copy only")
        XCTAssertEqual(try sessions.gather(into: a, from: [a, b]), .init(), "already home: nothing changes")

        // Claude writes there as its own; the next account opened takes the list with it.
        try entry(a, "acct-a/org-a", "s2", activity: 2)
        try sessions.gather(into: b, from: [a, b])
        XCTAssertEqual(names(place(b, "acct-b/org-b")), ["local_s1.json", "local_s2.json", "deleted_gone", "waiting-input"])
        XCTAssertTrue(claudeCanWrite(place(b, "acct-b/org-b"), in: b))
        XCTAssertFalse(fm.fileExists(atPath: place(a, "acct-a/org-a").path))
        XCTAssertFalse(fm.fileExists(atPath: sessions.staging.path))
    }

    func testTheListFollowsEverySwitchOfTheAccountFolders() throws {
        try fm.removeItem(at: b)
        let saved = UUID()
        var layout = ClaudeDataLayout(support: support)
        layout.inUse = { _ in false }
        layout.claudeRunning = { false }
        try signIn(layout.slot(saved), account: "acct-b", organizations: ["org-b"])
        try entry(a, "acct-a/org-a", "s1", activity: 1)
        let sessions = sessions()

        // Switch to the saved account: its folder moves into Claude's place, then the list joins it.
        try layout.activate(saved)
        try sessions.gather(into: layout.claude, from: layout.accountFolders)
        XCTAssertEqual(names(place(layout.claude, "acct-b/org-b")), ["local_s1.json"])
        XCTAssertTrue(claudeCanWrite(place(layout.claude, "acct-b/org-b"), in: layout.claude))
        try entry(layout.claude, "acct-b/org-b", "s2", activity: 2)

        // And back.
        try layout.activate(nil)
        try sessions.gather(into: layout.claude, from: layout.accountFolders)
        XCTAssertEqual(names(place(layout.claude, "acct-a/org-a")), ["local_s1.json", "local_s2.json"])
        XCTAssertTrue(layout.accountFolders.filter { $0 != layout.claude }
            .allSatisfy { sessions.places(in: [$0]).isEmpty }, "no other folder keeps a copy")
    }

    func testTheSameNameMergesKeepsTheNewerAndSetsTheOtherAsideWithoutDeleting() throws {
        try entry(a, "acct-a/org-a", "s1", activity: 300, title: "新")
        try entry(b, "acct-b/org-b", "s1", activity: 100, title: "旧")
        try JSONSerialization.data(withJSONObject: ["v": 1, "archived": ["local_x"]])
            .write(to: place(a, "acct-a/org-a").appendingPathComponent(ClaudeCodeSessions.archiveIndex))
        try JSONSerialization.data(withJSONObject: ["v": 1, "archived": ["local_y", "local_x"]])
            .write(to: place(b, "acct-b/org-b").appendingPathComponent(ClaudeCodeSessions.archiveIndex))
        let sessions = sessions()

        let result = try sessions.gather(into: a, from: [a, b])
        XCTAssertEqual(result.setAside, 1)
        let home = place(a, "acct-a/org-a")
        XCTAssertEqual(try title(home.appendingPathComponent("local_s1.json")), "新")
        let index = try JSONSerialization.jsonObject(with: Data(contentsOf: home.appendingPathComponent(ClaudeCodeSessions.archiveIndex))) as? [String: Any]
        XCTAssertEqual(Set(index?["archived"] as? [String] ?? []), ["local_x", "local_y"])
        XCTAssertEqual((index?["archived"] as? [String])?.count, 2)
        let aside = try XCTUnwrap(fm.enumerator(atPath: sessions.aside.path)?.allObjects as? [String])
        let setAside = try XCTUnwrap(aside.first { $0.hasSuffix("acct-b/org-b/local_s1.json") && !$0.hasPrefix("before-gathering") })
        XCTAssertEqual(try title(sessions.aside.appendingPathComponent(setAside)), "旧")
        XCTAssertFalse(fm.fileExists(atPath: place(b, "acct-b/org-b").path))
    }

    func testIdenticalCopiesInEveryAccountBecomeOneListWithNothingSetAside() throws {
        // What turning sharing off in 2.0.6 leaves: every account a copy of the same list.
        let sessions = sessions()
        for folder in [a, b] {
            try entry(folder, folder == a ? "acct-a/org-a" : "acct-b/org-b", "s1", activity: 1)
            try "1793425948779".write(to: place(folder, folder == a ? "acct-a/org-a" : "acct-b/org-b").appendingPathComponent("deleted_x"),
                                      atomically: true, encoding: .utf8)
        }
        try entry(b, "acct-b/org-b", "s2", activity: 2)   // written there since

        let result = try sessions.gather(into: a, from: [a, b])
        XCTAssertEqual(result.setAside, 0)
        XCTAssertEqual(result.duplicates, 2)
        XCTAssertEqual(names(place(a, "acct-a/org-a")), ["local_s1.json", "local_s2.json", "deleted_x"])
        XCTAssertFalse(fm.fileExists(atPath: place(b, "acct-b/org-b").path))
        XCTAssertEqual(names(sessions.aside), ["before-gathering"], "nothing set aside")
        XCTAssertEqual(names(sessions.backup(of: place(b, "acct-b/org-b"))), ["local_s1.json", "local_s2.json", "deleted_x"],
                       "the dropped copies are still in the copy kept before gathering")
    }

    func testLinksFromTheEarlierVersionGiveWayToRealFoldersHoldingTheList() throws {
        // As 2.0.6 left them: the list in `.code-sessions`, every place a link to it, one link
        // made under another home folder.
        let sessions = sessions()
        try entry(sessions.staging, "s1", activity: 1)
        for dir in [place(a, "acct-a/org-a"), place(b, "acct-b/org-b")] {
            try fm.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(at: place(a, "acct-a/org-a"), withDestinationURL: sessions.staging)
        try fm.createSymbolicLink(atPath: place(b, "acct-b/org-b").path,
                                  withDestinationPath: "/Users/someone-else/Library/Application Support/Claude Accounts/.code-sessions")
        XCTAssertFalse(claudeCanWrite(place(a, "acct-a/org-a"), in: a), "what Claude refused")

        let result = try sessions.gather(into: a, from: [a, b])
        XCTAssertEqual(result.unlinked, 2)
        XCTAssertEqual(names(place(a, "acct-a/org-a")), ["local_s1.json"])
        XCTAssertTrue(claudeCanWrite(place(a, "acct-a/org-a"), in: a))
        XCTAssertFalse(isLink(place(b, "acct-b/org-b")) || fm.fileExists(atPath: place(b, "acct-b/org-b").path))
        XCTAssertFalse(fm.fileExists(atPath: sessions.staging.path))
        XCTAssertEqual(names(sessions.backup(of: sessions.staging)), ["local_s1.json"], "the list as it was is kept")
    }

    func testAFolderWithNoHomeYetLeavesTheListWaiting() throws {
        let unsigned = support.appendingPathComponent("Claude Accounts/C", isDirectory: true)
        try fm.createDirectory(at: unsigned, withIntermediateDirectories: true)
        try entry(a, "acct-a/org-a", "s1", activity: 1)
        let sessions = sessions()

        XCTAssertNil(sessions.home(in: unsigned))
        try sessions.gather(into: unsigned, from: [a, b, unsigned])
        XCTAssertEqual(names(sessions.staging), ["local_s1.json"])
        XCTAssertFalse(fm.fileExists(atPath: unsigned.appendingPathComponent("claude-code-sessions").path))

        // Signed in since: gathered from where it waited.
        try signIn(unsigned, account: "acct-c", organizations: ["org-c"])
        try sessions.gather(into: unsigned, from: [a, b, unsigned])
        XCTAssertEqual(names(place(unsigned, "acct-c/org-c")), ["local_s1.json"])
        XCTAssertFalse(fm.fileExists(atPath: sessions.staging.path))
    }

    func testTheHomeIsThePlaceThereElseTheOneOrganization() throws {
        let sessions = sessions()
        XCTAssertEqual(sessions.home(in: a)?.path, place(a, "acct-a/org-a").path)
        try signIn(a, account: "acct-a", organizations: ["org-a", "org-z"])
        XCTAssertNil(sessions.home(in: a), "two organizations and no place: not told")
        try fm.createDirectory(at: place(a, "acct-a/org-z"), withIntermediateDirectories: true)
        XCTAssertEqual(sessions.home(in: a)?.path, place(a, "acct-a/org-z").path)
        try fm.createDirectory(at: place(a, "acct-old/org-a"), withIntermediateDirectories: true)
        XCTAssertEqual(sessions.home(in: a)?.path, place(a, "acct-a/org-z").path, "another account's place is not home")
    }

    func testAnotherAccountSignedInInsideClaudeIsGatheredToo() throws {
        try entry(a, "acct-a/org-a", "s1", activity: 1)
        try signIn(a, account: "acct-n", organizations: ["org-n"])   // signed in to another account in Claude
        try entry(a, "acct-n/org-n", "s2", activity: 2)
        try sessions().gather(into: a, from: [a, b])
        XCTAssertEqual(names(place(a, "acct-n/org-n")), ["local_s1.json", "local_s2.json"])
        XCTAssertFalse(fm.fileExists(atPath: place(a, "acct-a/org-a").path))
    }

    func testNothingChangesWhileClaudeRuns() throws {
        try entry(b, "acct-b/org-b", "s1", activity: 1)
        XCTAssertThrowsError(try sessions(running: { true }).gather(into: a, from: [a, b]))
        XCTAssertEqual(names(place(b, "acct-b/org-b")), ["local_s1.json"])
        XCTAssertFalse(fm.fileExists(atPath: place(a, "acct-a/org-a").path))
    }

    func testAFolderSomethingStillRunsFromStopsEverythingBeforeAnyChange() throws {
        try entry(a, "acct-a/org-a", "s1", activity: 1)
        try entry(b, "acct-b/org-b", "s2", activity: 2)
        XCTAssertThrowsError(try sessions(busy: ["B"]).gather(into: a, from: [a, b])) {
            XCTAssertEqual($0 as? ClaudeDataLayout.Failure, .inUse(self.b.path))
        }
        XCTAssertEqual(names(place(a, "acct-a/org-a")), ["local_s1.json"])
        XCTAssertEqual(names(place(b, "acct-b/org-b")), ["local_s2.json"])
        XCTAssertFalse(fm.fileExists(atPath: sessions().backups.path), "not even a copy")
    }

    func testAWholeCopyOfEachListIsKeptBeforeItsFirstGatheringOnly() throws {
        try entry(a, "acct-a/org-a", "s1", activity: 1, title: "原样")
        try "1793425948779".write(to: place(a, "acct-a/org-a").appendingPathComponent("deleted_x"), atomically: true, encoding: .utf8)
        try entry(b, "acct-b/org-b", "s1", activity: 9, title: "更新")
        let sessions = sessions()

        XCTAssertEqual(try sessions.gather(into: a, from: [a, b]).backedUp, 2)
        let copy = sessions.backup(of: place(a, "acct-a/org-a"))
        XCTAssertEqual(copy.path, sessions.backups.appendingPathComponent("acct-a/org-a").path)
        XCTAssertEqual(names(copy), ["local_s1.json", "deleted_x"])
        XCTAssertEqual(try title(copy.appendingPathComponent("local_s1.json")), "原样", "the list as it was, before the newer entry won")

        try entry(b, "acct-b/org-b", "s2", activity: 2)
        XCTAssertEqual(try sessions.gather(into: a, from: [a, b]).backedUp, 0)
        XCTAssertEqual(names(copy), ["local_s1.json", "deleted_x"])
    }

    func testOnlyIdPlacesCountAndForeignLinksAreLeftAlone() throws {
        try entry(b, "acct-b/org-b", "s1", activity: 1)
        let other = support.appendingPathComponent("elsewhere", isDirectory: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: place(b, "acct-b/org-linked"), withDestinationURL: other)
        try fm.createDirectory(at: place(b, "acct-b/.sluice-tmp"), withIntermediateDirectories: true)
        let sessions = sessions()
        XCTAssertEqual(sessions.places(in: [b]).map(\.lastPathComponent).sorted(), ["org-b", "org-linked"])
        XCTAssertEqual(try sessions.gather(into: a, from: [a, b]).gathered, 1)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: place(b, "acct-b/org-linked").path), other.path)

        // A home that is someone else's link is not written through.
        try fm.removeItem(at: place(a, "acct-a/org-a"))
        try fm.createSymbolicLink(at: place(a, "acct-a/org-a"), withDestinationURL: other)
        try entry(b, "acct-b/org-b", "s2", activity: 2)
        XCTAssertThrowsError(try sessions.gather(into: a, from: [a, b])) {
            XCTAssertEqual($0 as? ClaudeDataLayout.Failure, .conflict(self.place(self.a, "acct-a/org-a").path))
        }
    }

    func testTurnedOffLinksBecomeOrdinaryFoldersAndNothingIsGathered() throws {
        let sessions = sessions()
        try entry(sessions.staging, "s1", activity: 1)
        try fm.createDirectory(at: place(a, "acct-a"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: place(a, "acct-a/org-a"), withDestinationURL: sessions.staging)
        try entry(b, "acct-b/org-b", "s2", activity: 2)

        XCTAssertEqual(try sessions.separate([a, b]), 1)
        XCTAssertTrue(claudeCanWrite(place(a, "acct-a/org-a"), in: a))
        XCTAssertEqual(names(place(a, "acct-a/org-a")), ["local_s1.json"])
        XCTAssertEqual(names(place(b, "acct-b/org-b")), ["local_s2.json"])
        XCTAssertEqual(try sessions.separate([a, b]), 0)
    }

    func testScheduledTasksOfBothAccountsAreKept() throws {
        let tasks: [(URL, [String: Any])] = [
            (place(a, "acct-a/org-a"), ["scheduledTasks": [["id": "t1", "name": "甲"], ["id": "t0", "name": "共有-旧"]], "recordedSkips": ["t1": 1], "dayFieldsOrBoundaryStamped": true]),
            (place(b, "acct-b/org-b"), ["scheduledTasks": [["id": "t2", "name": "乙"], ["id": "t0", "name": "共有"]], "recordedSkips": ["t2": 2]]),
        ]
        for (dir, json) in tasks {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent(ClaudeCodeSessions.scheduledTasks))
        }
        let result = try sessions().gather(into: a, from: [a, b])
        XCTAssertEqual(result.setAside, 0, "a merged list is not reported as set aside")
        let merged = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: place(a, "acct-a/org-a").appendingPathComponent(ClaudeCodeSessions.scheduledTasks))) as? [String: Any])
        let list = try XCTUnwrap(merged["scheduledTasks"] as? [[String: Any]])
        XCTAssertEqual(list.compactMap { $0["id"] as? String }.sorted(), ["t0", "t1", "t2"])
        XCTAssertEqual(Set((merged["recordedSkips"] as? [String: Any])?.keys.map { $0 } ?? []), ["t1", "t2"])
        XCTAssertEqual(merged["dayFieldsOrBoundaryStamped"] as? Bool, true)
    }

    func testAListInAnUnexpectedShapeFallsBackToTheNewerCopyAndIsReported() throws {
        try fm.createDirectory(at: place(a, "acct-a/org-a"), withIntermediateDirectories: true)
        try fm.createDirectory(at: place(b, "acct-b/org-b"), withIntermediateDirectories: true)
        try Data(#"{"scheduledTasks": []}"#.utf8).write(to: place(a, "acct-a/org-a").appendingPathComponent(ClaudeCodeSessions.scheduledTasks))
        try Data(#"{"scheduledTasks": {"not": "a list"}}"#.utf8).write(to: place(b, "acct-b/org-b").appendingPathComponent(ClaudeCodeSessions.scheduledTasks))
        XCTAssertEqual(try sessions().gather(into: a, from: [a, b]).setAside, 1)
    }

    func testFailedSavesAreReadFromClaudesLog() {
        let log = """
        2026-11-28 05:46:40 [info] Starting local session local_1 in /tmp
        2026-11-28 05:46:44 [error] Failed to save session local_1: ENOTDIR: not a directory, open '/x'
        2026-11-28 05:46:49 [error] Failed to save session local_1: ENOTDIR: not a directory, open '/x'
        2026-11-28 05:46:50 [error] Something else
        """
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let since = formatter.date(from: "2026-11-28 05:46:45")!
        let found = ClaudeSessionSaveLog.failures(in: log, since: since)
        XCTAssertEqual(found.count, 1)
        XCTAssertTrue(found[0].hasPrefix("2026-11-28 05:46:49"))
        XCTAssertEqual(ClaudeSessionSaveLog.failures(in: log, since: .distantPast).count, 2)
    }
}
