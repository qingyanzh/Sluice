import XCTest
@testable import SluiceApp

final class ClaudeCodeSessionShareTests: XCTestCase {
    private var support: URL!
    private let fm = FileManager.default
    private var a: URL { support.appendingPathComponent("Claude", isDirectory: true) }
    private var b: URL { support.appendingPathComponent("Claude Accounts/B", isDirectory: true) }
    private func share(running: @escaping () -> Bool = { false }, busy: Set<String> = []) -> ClaudeCodeSessionShare {
        var share = ClaudeCodeSessionShare(support: support)
        share.claudeRunning = running
        share.inUse = { busy.contains($0.lastPathComponent) }
        share.now = { Date(timeIntervalSince1970: 1_795_000_000) }
        return share
    }

    override func setUpWithError() throws {
        support = fm.temporaryDirectory.appendingPathComponent("claude-share-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: support) }

    private func place(_ folder: URL, _ path: String) -> URL {
        folder.appendingPathComponent("claude-code-sessions/\(path)", isDirectory: true)
    }
    private func entry(_ folder: URL, _ path: String, _ id: String, activity: Double, title: String = "t") throws {
        let dir = place(folder, path)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let json: [String: Any] = ["sessionId": "local_\(id)", "cliSessionId": "c-\(id)", "title": title, "lastActivityAt": activity]
        try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent("local_\(id).json"))
    }
    private func title(_ url: URL) throws -> String? {
        (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["title"] as? String
    }
    private func names(_ url: URL) -> Set<String> { Set((try? fm.contentsOfDirectory(atPath: url.path)) ?? []) }

    func testEveryAccountsPlaceBecomesALinkToOneListHoldingAllTheirSessions() throws {
        try entry(a, "acct-a/org-a", "s1", activity: 1)
        try entry(b, "acct-b/org-b", "s2", activity: 2)
        try "1793425948779".write(to: place(b, "acct-b/org-b").appendingPathComponent("deleted_gone"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: place(a, "acct-a/org-a").appendingPathComponent("waiting-input"), withIntermediateDirectories: true)
        let share = share()

        let result = try share.share([a, b])
        XCTAssertEqual(result.linked, 2)
        XCTAssertEqual(result.setAside, 0)
        XCTAssertTrue(share.isShared(place(a, "acct-a/org-a")))
        XCTAssertTrue(share.isShared(place(b, "acct-b/org-b")))
        XCTAssertEqual(names(share.shared), ["local_s1.json", "local_s2.json", "deleted_gone", "waiting-input"])
        XCTAssertEqual(names(place(b, "acct-b/org-b")), names(place(a, "acct-a/org-a")), "both accounts list the same sessions")

        // Claude writes through either link into the one list.
        try entry(b, "acct-b/org-b", "s3", activity: 3)
        XCTAssertTrue(names(place(a, "acct-a/org-a")).contains("local_s3.json"))
        XCTAssertEqual(try share.share([a, b]), .init(), "already shared: nothing changes")
    }

    func testTheLinkHoldsWhereverTheAccountFolderMoves() throws {
        try entry(b, "acct-b/org-b", "s1", activity: 1)
        let share = share()
        try share.share([b])
        let moved = support.appendingPathComponent("Claude", isDirectory: true)
        try fm.moveItem(at: b, to: moved)   // the account switches into Claude's place
        XCTAssertTrue(share.isShared(place(moved, "acct-b/org-b")))
        XCTAssertTrue(names(place(moved, "acct-b/org-b")).contains("local_s1.json"))
    }

    func testTheSameNameMergesKeepsTheNewerAndSetsTheOtherAsideWithoutDeleting() throws {
        try entry(a, "acct-a/org-a", "s1", activity: 100, title: "旧")
        try entry(b, "acct-b/org-b", "s1", activity: 300, title: "新")
        try JSONSerialization.data(withJSONObject: ["v": 1, "archived": ["local_x"]])
            .write(to: place(a, "acct-a/org-a").appendingPathComponent(ClaudeCodeSessionShare.archiveIndex))
        try JSONSerialization.data(withJSONObject: ["v": 1, "archived": ["local_y", "local_x"]])
            .write(to: place(b, "acct-b/org-b").appendingPathComponent(ClaudeCodeSessionShare.archiveIndex))
        let share = share()

        try share.share([a, b])
        XCTAssertEqual(try title(share.shared.appendingPathComponent("local_s1.json")), "新")
        let index = try JSONSerialization.jsonObject(with: Data(contentsOf: share.shared.appendingPathComponent(ClaudeCodeSessionShare.archiveIndex))) as? [String: Any]
        XCTAssertEqual(Set(index?["archived"] as? [String] ?? []), ["local_x", "local_y"])
        XCTAssertEqual((index?["archived"] as? [String])?.count, 2)
        let aside = try XCTUnwrap(fm.enumerator(atPath: share.aside.path)?.allObjects as? [String])
        XCTAssertTrue(aside.contains { $0.hasSuffix("acct-a/org-a/local_s1.json") }, "the older entry is kept aside: \(aside)")
        XCTAssertTrue(aside.contains { $0.hasSuffix(ClaudeCodeSessionShare.archiveIndex) })
        let setAside = try XCTUnwrap(aside.first { $0.hasSuffix("acct-a/org-a/local_s1.json") })
        XCTAssertEqual(try title(share.aside.appendingPathComponent(setAside)), "旧")
    }

    func testAPlaceClaudeMadeAnOrdinaryFolderAgainIsMergedAndLinkedAgain() throws {
        try entry(a, "acct-a/org-a", "s1", activity: 1)
        let share = share()
        try share.share([a])
        try fm.removeItem(at: place(a, "acct-a/org-a"))        // Claude replaced the link
        try entry(a, "acct-a/org-a", "s2", activity: 2)
        XCTAssertEqual(try share.share([a]).linked, 1)
        XCTAssertEqual(names(share.shared), ["local_s1.json", "local_s2.json"])
    }

    func testNothingChangesWhileClaudeRuns() throws {
        try entry(a, "acct-a/org-a", "s1", activity: 1)
        XCTAssertThrowsError(try share(running: { true }).share([a]))
        XCTAssertTrue(names(place(a, "acct-a/org-a")).contains("local_s1.json"))
        XCTAssertFalse(share().isShared(place(a, "acct-a/org-a")))
    }

    func testAFolderSomethingStillRunsFromStopsEverythingBeforeAnyChange() throws {
        try entry(a, "acct-a/org-a", "s1", activity: 1)
        try entry(b, "acct-b/org-b", "s2", activity: 2)
        XCTAssertThrowsError(try share(busy: ["B"]).share([a, b])) {
            XCTAssertEqual($0 as? ClaudeDataLayout.Failure, .inUse(self.b.path))
        }
        XCTAssertFalse(share().isShared(place(a, "acct-a/org-a")), "not even the folder that was free")
        XCTAssertFalse(fm.fileExists(atPath: share().shared.path))
        try share().share([a, b])
        XCTAssertThrowsError(try share(busy: ["Claude"]).unshare([a, b]))
        XCTAssertTrue(share().isShared(place(b, "acct-b/org-b")))
    }

    func testAWholeCopyOfEachListIsKeptBeforeItsFirstMergeOnly() throws {
        try entry(a, "acct-a/org-a", "s1", activity: 1, title: "原样")
        try "1793425948779".write(to: place(a, "acct-a/org-a").appendingPathComponent("deleted_x"), atomically: true, encoding: .utf8)
        try entry(b, "acct-b/org-b", "s1", activity: 9, title: "更新")
        let share = share()

        XCTAssertEqual(try share.share([a, b]).backedUp, 2)
        let copy = share.backup(of: place(a, "acct-a/org-a"))
        XCTAssertEqual(copy.path, share.backups.appendingPathComponent("acct-a/org-a").path)
        XCTAssertEqual(names(copy), ["local_s1.json", "deleted_x"])
        XCTAssertEqual(try title(copy.appendingPathComponent("local_s1.json")), "原样", "the list as it was, before the newer entry won")

        // Claude turns the link back into a folder: merged again, the first copy stays as it was.
        try fm.removeItem(at: place(a, "acct-a/org-a"))
        try entry(a, "acct-a/org-a", "s2", activity: 2)
        XCTAssertEqual(try share.share([a]).backedUp, 0)
        XCTAssertEqual(names(copy), ["local_s1.json", "deleted_x"])
    }

    func testTurnedOffEachAccountGetsItsOwnFolderAgainWithEverySession() throws {
        try entry(a, "acct-a/org-a", "s1", activity: 1)
        try entry(b, "acct-b/org-b", "s2", activity: 2)
        let share = share()
        try share.share([a, b])
        XCTAssertEqual(try share.unshare([a, b]), 2)
        for path in [place(a, "acct-a/org-a"), place(b, "acct-b/org-b")] {
            XCTAssertFalse(share.isShared(path))
            XCTAssertEqual(names(path), ["local_s1.json", "local_s2.json"])
        }
        XCTAssertEqual(names(share.shared), ["local_s1.json", "local_s2.json"], "the shared folder stays")
        XCTAssertEqual(try share.unshare([a, b]), 0)
    }

    func testOnlyIdPlacesCountAndForeignLinksAreLeftAlone() throws {
        try entry(a, "acct-a/org-a", "s1", activity: 1)
        let other = support.appendingPathComponent("elsewhere", isDirectory: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: place(a, "acct-a/org-linked"), withDestinationURL: other)
        try fm.createDirectory(at: place(a, "acct-a/.sluice-tmp"), withIntermediateDirectories: true)
        let share = share()
        XCTAssertEqual(share.places(in: [a]).map(\.lastPathComponent).sorted(), ["org-a", "org-linked"])
        XCTAssertEqual(try share.share([a]).linked, 1)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: place(a, "acct-a/org-linked").path), other.path)
    }

    func testALinkLeftFromAnotherHomeFolderPointsAtTheCurrentSharedFolder() throws {
        try entry(a, "acct-a/org-a", "s1", activity: 1)
        let share = share()
        try share.share([a])
        let old = place(b, "acct-b/org-b"), foreign = place(b, "acct-b/org-other")
        try fm.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: old.path, withDestinationPath: "/Users/someone-else/Library/Application Support/Claude Accounts/.code-sessions")
        let elsewhere = support.appendingPathComponent("other/Claude Accounts/.code-sessions", isDirectory: true)
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: foreign, withDestinationURL: elsewhere)

        let result = try share.share([a, b])
        XCTAssertEqual(result.repaired, 1)
        XCTAssertTrue(share.isShared(old))
        XCTAssertTrue(names(old).contains("local_s1.json"), "the sessions are back")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: foreign.path), elsewhere.path, "a shared folder that exists is not ours to move")
        XCTAssertEqual(try share.share([a, b]), .init())
    }

    func testAnAccountThatHasNotUsedCodeYetIsLinkedAhead() throws {
        try entry(a, "acct-a/org-a", "s1", activity: 1)
        let c = support.appendingPathComponent("Claude Accounts/C", isDirectory: true)
        try fm.createDirectory(at: c, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["lastKnownAccountUuid": "acct-c", "dxt:allowlistEnabled:org-c": true, "locale": "zh-CN"])
            .write(to: c.appendingPathComponent("config.json"))
        let unsigned = support.appendingPathComponent("Claude Accounts/D", isDirectory: true)
        try fm.createDirectory(at: unsigned, withIntermediateDirectories: true)
        let share = share()

        XCTAssertEqual(share.expectedPlaces(in: [a, c, unsigned]).map(\.path), [place(c, "acct-c/org-c").path])
        XCTAssertEqual(try share.share([a, c, unsigned]).linked, 2)
        XCTAssertTrue(share.isShared(place(c, "acct-c/org-c")))
        XCTAssertTrue(names(place(c, "acct-c/org-c")).contains("local_s1.json"), "the first Code tab already lists the others")
        XCTAssertFalse(fm.fileExists(atPath: unsigned.appendingPathComponent("claude-code-sessions").path), "never signed in: nothing made")

        // An account with a place of its own gets no extra one.
        try JSONSerialization.data(withJSONObject: ["lastKnownAccountUuid": "acct-a", "dxt:allowlistEnabled:org-z": true])
            .write(to: a.appendingPathComponent("config.json"))
        XCTAssertTrue(share.expectedPlaces(in: [a]).isEmpty)
    }

    func testScheduledTasksOfBothAccountsAreKept() throws {
        try entry(a, "acct-a/org-a", "s1", activity: 1)
        try entry(b, "acct-b/org-b", "s2", activity: 2)
        let tasks: [(URL, [String: Any])] = [
            (place(a, "acct-a/org-a"), ["scheduledTasks": [["id": "t1", "name": "甲"], ["id": "t0", "name": "共有-旧"]], "recordedSkips": ["t1": 1], "dayFieldsOrBoundaryStamped": true]),
            (place(b, "acct-b/org-b"), ["scheduledTasks": [["id": "t2", "name": "乙"], ["id": "t0", "name": "共有"]], "recordedSkips": ["t2": 2]]),
        ]
        for (dir, json) in tasks {
            try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent(ClaudeCodeSessionShare.scheduledTasks))
        }
        let share = share()
        let result = try share.share([a, b])
        XCTAssertEqual(result.setAside, 0, "a merged list is not reported as set aside")
        let merged = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: share.shared.appendingPathComponent(ClaudeCodeSessionShare.scheduledTasks))) as? [String: Any])
        let list = try XCTUnwrap(merged["scheduledTasks"] as? [[String: Any]])
        XCTAssertEqual(list.compactMap { $0["id"] as? String }.sorted(), ["t0", "t1", "t2"])
        XCTAssertEqual(Set((merged["recordedSkips"] as? [String: Any])?.keys.map { $0 } ?? []), ["t1", "t2"])
        XCTAssertEqual(merged["dayFieldsOrBoundaryStamped"] as? Bool, true)
    }

    func testAListInAnUnexpectedShapeFallsBackToTheNewerCopyAndIsReported() throws {
        try fm.createDirectory(at: place(a, "acct-a/org-a"), withIntermediateDirectories: true)
        try fm.createDirectory(at: place(b, "acct-b/org-b"), withIntermediateDirectories: true)
        try Data(#"{"scheduledTasks": {"not": "a list"}}"#.utf8).write(to: place(a, "acct-a/org-a").appendingPathComponent(ClaudeCodeSessionShare.scheduledTasks))
        try Data(#"{"scheduledTasks": []}"#.utf8).write(to: place(b, "acct-b/org-b").appendingPathComponent(ClaudeCodeSessionShare.scheduledTasks))
        XCTAssertEqual(try share().share([a, b]).setAside, 1)
    }
}
