import XCTest
@testable import SluiceApp

final class ProfileHistoryTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    func testVersionsAreKeptNewestFirstOwnerOnlyAndNotRepeated() throws {
        let profile = folder.appendingPathComponent("Main.conf")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNil(ProfileHistory.record(previous: "", of: profile, now: start), "an empty profile is not a version")
        XCTAssertNotNil(ProfileHistory.record(previous: "one", of: profile, now: start))
        XCTAssertNil(ProfileHistory.record(previous: "one", of: profile, now: start.addingTimeInterval(1)), "the same text twice is one version")
        XCTAssertNotNil(ProfileHistory.record(previous: "two", of: profile, now: start.addingTimeInterval(2)))
        let entries = ProfileHistory.entries(for: profile)
        XCTAssertEqual(try entries.map { try String(contentsOf: $0.url, encoding: .utf8) }, ["two", "one"])
        let mode = try FileManager.default.attributesOfItem(atPath: entries[0].url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600, "profiles hold node passwords")
        XCTAssertTrue(ProfileHistory.entries(for: folder.appendingPathComponent("Other.conf")).isEmpty, "each profile has its own history")
    }

    func testOnlyTheNewestVersionsAreKept() {
        let profile = folder.appendingPathComponent("Main.conf")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<(ProfileHistory.limit + 5) {
            ProfileHistory.record(previous: "version \(i)", of: profile, now: start.addingTimeInterval(Double(i)))
        }
        let entries = ProfileHistory.entries(for: profile)
        XCTAssertEqual(entries.count, ProfileHistory.limit)
        XCTAssertEqual(try? String(contentsOf: entries[0].url, encoding: .utf8), "version \(ProfileHistory.limit + 4)")
        XCTAssertEqual(try? String(contentsOf: entries.last!.url, encoding: .utf8), "version 5")
    }

    func testDiffMarksChangedLinesAndKeepsTheRest() {
        let lines = ProfileHistory.diff("[Rule]\nDOMAIN,a.test,DIRECT\nDOMAIN,b.test,P\nFINAL,P", "[Rule]\nDOMAIN,a.test,DIRECT\nDOMAIN,c.test,P\nDOMAIN,d.test,P\nFINAL,P")
        XCTAssertEqual(lines.filter { $0.change == .removed }.map(\.text), ["DOMAIN,b.test,P"])
        XCTAssertEqual(lines.filter { $0.change == .added }.map(\.text), ["DOMAIN,c.test,P", "DOMAIN,d.test,P"])
        XCTAssertEqual(lines.first?.text, "[Rule]")
        XCTAssertEqual(lines.last?.text, "FINAL,P")
        XCTAssertTrue(ProfileHistory.diff("same", "same").allSatisfy { $0.change == .same })
        // Past the budget the middle is shown whole, still in order.
        let big = ProfileHistory.diff("a\nb\nc", "a\nx\nc", budget: 0)
        XCTAssertEqual(big.map(\.change), [.same, .removed, .added, .same])
    }
}
