import XCTest
@testable import SluiceApp

final class ClaudeDataLayoutTests: XCTestCase {
    private var support: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        support = fm.temporaryDirectory.appendingPathComponent("claude-layout-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: support) }

    private func layout(busy: Set<String> = [], running: @escaping () -> Bool = { false }) -> ClaudeDataLayout {
        var layout = ClaudeDataLayout(support: support)
        layout.inUse = { busy.contains($0.lastPathComponent) }
        layout.claudeRunning = running
        return layout
    }
    private func folder(_ path: String, file: String) throws {
        let url = support.appendingPathComponent(path, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        try file.write(to: url.appendingPathComponent("marker"), atomically: true, encoding: .utf8)
    }
    private func read(_ path: String) -> String? {
        try? String(contentsOf: support.appendingPathComponent(path).appendingPathComponent("marker"), encoding: .utf8)
    }
    private func inode(_ path: String) throws -> Int? {
        try fm.attributesOfItem(atPath: support.appendingPathComponent(path).path)[.systemFileNumber] as? Int
    }

    func testSwitchingSwapsWholeFoldersByRenameAndBack() throws {
        let saved = UUID()
        try folder("Claude", file: "original")
        try folder("Claude-3p", file: "original-3p")
        try folder("Claude Accounts/\(saved.uuidString)", file: "saved")
        let layout = layout()
        XCTAssertNil(layout.current)
        XCTAssertEqual(layout.directory(nil), layout.claude)
        let original = try inode("Claude")

        try layout.activate(saved)
        XCTAssertEqual(layout.current, saved)
        XCTAssertEqual(read("Claude"), "saved", "Claude opens the saved account without arguments")
        XCTAssertNil(read("Claude-3p"), "the saved account has no -3p folder")
        XCTAssertEqual(read("Claude Accounts/Default"), "original")
        XCTAssertEqual(read("Claude Accounts/Default-3p"), "original-3p")
        XCTAssertEqual(try inode("Claude Accounts/Default"), original, "moved by rename, not copied")
        XCTAssertEqual(layout.directory(saved), layout.claude)
        XCTAssertEqual(layout.directory(nil), layout.slot(nil))
        XCTAssertFalse(fm.fileExists(atPath: support.appendingPathComponent("Sluice").path), "nothing kept under Sluice's data")

        try layout.activate(nil)
        XCTAssertNil(layout.current)
        XCTAssertEqual(read("Claude"), "original")
        XCTAssertEqual(read("Claude-3p"), "original-3p")
        XCTAssertEqual(read("Claude Accounts/\(saved.uuidString)"), "saved")
        try layout.activate(nil)
        XCTAssertEqual(read("Claude"), "original", "activating the account in place does nothing")
    }

    func testOldSavedAccountsMoveBesideClaudeOnce() throws {
        let saved = UUID(), busy = UUID()
        try folder("Claude", file: "original")
        try folder("Sluice/ClaudeDesktop/\(saved.uuidString)", file: "saved")
        try folder("Sluice/ClaudeDesktop/\(saved.uuidString)-3p", file: "saved-3p")
        try folder("Sluice/ClaudeDesktop/\(busy.uuidString)", file: "busy")
        let layout = layout(busy: [busy.uuidString])
        XCTAssertEqual(layout.directory(saved), layout.legacyRoot.appendingPathComponent(saved.uuidString), "found where it is before moving")

        try layout.activate(saved)
        XCTAssertEqual(read("Claude"), "saved")
        XCTAssertEqual(read("Claude-3p"), "saved-3p")
        XCTAssertEqual(read("Claude Accounts/Default"), "original")
        XCTAssertEqual(read("Sluice/ClaudeDesktop/\(busy.uuidString)"), "busy", "a folder still in use is left where it is")
    }

    func testRefusesWhileInUseOrOnConflictWithoutMovingAnything() throws {
        let saved = UUID()
        try folder("Claude", file: "original")
        try folder("Claude Accounts/\(saved.uuidString)", file: "saved")
        XCTAssertThrowsError(try layout(busy: ["Claude"]).activate(saved)) { error in
            XCTAssertEqual(error as? ClaudeDataLayout.Failure, .inUse(self.support.appendingPathComponent("Claude").path))
        }
        try folder("Claude Accounts/Default", file: "stray")
        XCTAssertThrowsError(try layout().activate(saved)) { error in
            guard case .conflict = error as? ClaudeDataLayout.Failure else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(read("Claude"), "original", "nothing moved")
        XCTAssertEqual(read("Claude Accounts/\(saved.uuidString)"), "saved")
        XCTAssertEqual(read("Claude Accounts/Default"), "stray", "nothing overwritten")
        XCTAssertNil(layout().current)
    }

    func testASwitchStoppedHalfwayIsFinishedByTheNext() throws {
        let a = UUID(), b = UUID()
        try folder("Claude", file: "original")
        try folder("Claude Accounts/\(a.uuidString)", file: "a")
        try folder("Claude Accounts/\(b.uuidString)", file: "b")
        let layout = layout()
        try layout.activate(a)
        // Stopped after moving `a` out and recording `b`, before moving `b` in.
        try fm.moveItem(at: layout.claude, to: layout.slot(a))
        try b.uuidString.write(to: layout.root.appendingPathComponent(".active"), atomically: true, encoding: .utf8)
        XCTAssertFalse(fm.fileExists(atPath: layout.claude.path))

        try layout.activate(nil)
        XCTAssertEqual(read("Claude"), "original")
        XCTAssertEqual(read("Claude Accounts/\(a.uuidString)"), "a")
        XCTAssertEqual(read("Claude Accounts/\(b.uuidString)"), "b")
    }

    func testANeverOpenedAccountLeavesClaudesPlaceEmptyForClaudeToFill() throws {
        let fresh = UUID()
        try folder("Claude", file: "original")
        let layout = layout()
        try layout.activate(fresh)
        XCTAssertEqual(layout.current, fresh)
        XCTAssertFalse(fm.fileExists(atPath: layout.claude.path))
        XCTAssertEqual(read("Claude Accounts/Default"), "original")
    }

    func testInUseMatchesTheFolderNotItsSiblings() {
        let claude = URL(fileURLWithPath: "/Users/a/Library/Application Support/Claude")
        let lines = [
            "/Users/a/Library/Application Support/Claude/claude-code/2.1/claude --x",
            "/Applications/Claude.app/Contents/MacOS/Claude --user-data-dir=/Users/a/Library/Application Support/Claude",
            "/Users/a/Library/Application Support/Claude Accounts/X/claude-code/claude",
            "/Users/a/Library/Application Support/Claude-3p/x",
        ]
        XCTAssertEqual(lines.map { ClaudeDataLayout.names(claude, in: Substring($0)) }, [true, true, false, false])
    }

    func testIdentityTravelsWithTheFolderWhenTheRecordIsLost() throws {
        let saved = UUID()
        try folder("Claude", file: "original")
        try folder("Claude Accounts/\(saved.uuidString)", file: "saved")
        let layout = layout()
        try layout.activate(saved)
        try fm.removeItem(at: layout.root.appendingPathComponent(".active"))
        XCTAssertEqual(layout.current, saved, "read from the folder itself")
        try layout.activate(nil)
        XCTAssertEqual(read("Claude"), "original")
        XCTAssertEqual(read("Claude Accounts/\(saved.uuidString)"), "saved")
    }

    func testClaudeStartingMidSwitchStopsItAndTheNextSwitchFinishes() throws {
        let saved = UUID()
        try folder("Claude", file: "original")
        try folder("Claude Accounts/\(saved.uuidString)", file: "saved")
        var calls = 0
        // Not running at the first check, running by the second (after moving out).
        XCTAssertThrowsError(try layout(running: { calls += 1; return calls > 1 }).activate(saved))
        XCTAssertFalse(fm.fileExists(atPath: support.appendingPathComponent("Claude").path))
        XCTAssertEqual(read("Claude Accounts/Default"), "original", "nothing lost")
        XCTAssertEqual(read("Claude Accounts/\(saved.uuidString)"), "saved")
        try layout().activate(saved)
        XCTAssertEqual(read("Claude"), "saved")
    }

    func testAFolderFiledUnderTheWrongNameIsNeverMovedIn() throws {
        let a = UUID(), b = UUID()
        try folder("Claude", file: "original")
        try folder("Claude Accounts/\(b.uuidString)", file: "really a")
        try a.uuidString.write(to: support.appendingPathComponent("Claude Accounts/\(b.uuidString)/.sluice-account"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try layout().activate(b))
        XCTAssertEqual(read("Claude"), "original")
    }

    func testFoldersMoveOnlyWhenTheAccountChanges() throws {
        let saved = UUID()
        try folder("Claude", file: "original")
        try folder("Claude Accounts/\(saved.uuidString)", file: "saved")
        let layout = layout()
        try layout.activate(saved)
        let inClaude = try inode("Claude"), waiting = try inode("Claude Accounts/Default")
        for _ in 0..<3 { try layout.activate(saved) }
        XCTAssertEqual(try inode("Claude"), inClaude)
        XCTAssertEqual(try inode("Claude Accounts/Default"), waiting)
    }
}
