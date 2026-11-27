import XCTest
@testable import SluiceApp

final class RequestListMergeTests: XCTestCase {
    private func requests(_ ids: ClosedRange<Int>) -> [Connection] {
        ids.map { Connection(id: $0, time: "", proto: "TCP", target: "t\($0).example:443", policy: "P", rule: "FINAL", outbound: "P", process: nil, src: nil, startMs: Int64($0)) }
    }

    func testRequestsTheCoreDroppedStayInTheList() {
        let shown = requests(1...500)
        let next = Core.mergedConnections(old: shown, fresh: requests(301...800), limit: 2000)
        XCTAssertEqual(next.map(\.id), Array(1...800), "what fell off the core's 500 stays")
        XCTAssertEqual(Core.mergedConnections(old: next, fresh: requests(301...800), limit: 2000), next, "nothing changes when nothing new came")
        XCTAssertEqual(Core.mergedConnections(old: requests(1...2500), fresh: requests(2001...2600), limit: 2000).count, 2000, "capped")
    }

    func testARestartedCoreDoesNotEmptyTheList() {
        let shown = requests(1...300)
        XCTAssertEqual(Core.mergedConnections(old: shown, fresh: [], limit: 2000), shown, "an empty new core keeps what was shown")
        let restarted = requests(1...5).map { var c = $0; c.startMs += 1000; return c }
        let next = Core.mergedConnections(old: shown, fresh: restarted, limit: 2000)
        XCTAssertEqual(next.count, 305, "the earlier run's requests stay, before the new ones")
        XCTAssertTrue(next.prefix(300).allSatisfy { $0.id < 0 && !$0.hasHTTP }, "kept under ids of their own")
        XCTAssertEqual(next.suffix(5).map(\.id), Array(1...5))
        XCTAssertEqual(Set(next.map(\.id)).count, next.count, "ids stay unique")
        let again = Core.mergedConnections(old: next, fresh: requests(1...3).map { var c = $0; c.startMs += 2000; return c }, limit: 2000)
        XCTAssertEqual(Set(again.map(\.id)).count, again.count, "a second restart too")
    }

    func testPartialAndOlderSnapshotsDoNotRemoveOrRenumberRequests() {
        let shown = requests(1...10)
        let partial = requests(3...5) + requests(8...11)
        let next = Core.mergedConnections(old: shown, fresh: Array(partial.reversed()), limit: 2000)
        XCTAssertEqual(next.map(\.id), Array(1...11), "Missing snapshot rows stay under their original IDs, in order")
        XCTAssertEqual(Core.mergedConnections(old: next, fresh: requests(1...5), limit: 2000), next,
                       "An older snapshot is not a core restart")
        let capped = Core.mergedConnections(old: next, fresh: partial, limit: 6)
        XCTAssertEqual(capped.map(\.id), Array(6...11))
    }

    func testRefreshUpdatesExistingRequestsWithoutMovingThem() {
        let shown = requests(1...10)
        var updated = shown[4]
        updated.down = 4096
        updated.endMs = 20
        let next = Core.mergedConnections(old: shown, fresh: [updated], limit: 2000)
        XCTAssertEqual(next.map(\.id), shown.map(\.id))
        XCTAssertEqual(next[4], updated)
    }

    func testRestartReusingIDsIsDetectedEvenAfterPassingThePreviousMaximum() {
        let shown = requests(1...3)
        let restarted = requests(2...8).map { var c = $0; c.startMs += 1000; return c }
        let next = Core.mergedConnections(old: shown, fresh: restarted, limit: 2000)
        XCTAssertEqual(next.count, 10)
        XCTAssertTrue(next.prefix(3).allSatisfy { $0.id < 0 })
        XCTAssertEqual(Array(next.suffix(7)), restarted)
    }

    /// The merge as it was before it updated in place: the reference the faster one must match.
    private static func referenceMerge(old: [Connection], fresh: [Connection], limit: Int) -> [Connection] {
        guard !fresh.isEmpty else { return old }
        let current = old.filter { $0.id > 0 }
        var byID = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var kept = old.filter { $0.id < 0 }
        let reusedID = fresh.contains { request in
            guard let previous = byID[request.id], previous.startMs > 0 else { return false }
            return request.startMs > previous.startMs
        }
        let resetIDs = (fresh.map(\.id).max() ?? 0) < (current.map(\.id).max() ?? 0)
            && (fresh.map(\.startMs).min() ?? 0) > (current.map(\.startMs).max() ?? 0)
        if reusedID || resetIDs {
            var next = (kept.map(\.id).min() ?? 0) - 1
            let ended = fresh.map(\.startMs).filter { $0 > 0 }.min()
            for var connection in current {
                connection.id = next; connection.hasHTTP = false
                if connection.endMs == nil { connection.endMs = max(connection.startMs, ended ?? connection.startMs) }
                kept.append(connection); next -= 1
            }
            byID = [:]
        }
        for request in fresh {
            if let previous = byID[request.id], previous.startMs > request.startMs { continue }
            byID[request.id] = request
        }
        return Array((kept + byID.values.sorted { $0.id < $1.id }).suffix(limit))
    }

    /// Random refresh sequences: overlapping and partial snapshots, updates, duplicate ids,
    /// restarts that reuse or reset ids, caps and unordered starting lists.
    func testInPlaceMergeMatchesTheReferenceOnRandomRefreshes() {
        var generator = SystemRandomNumberGenerator()
        var seed = UInt64.random(in: 1...UInt64.max, using: &generator)
        let firstSeed = seed
        func next(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(max(n, 1)))
        }
        func request(_ id: Int, start: Int64) -> Connection {
            var c = Connection(id: id, time: "", proto: "TCP", target: "t\(id).example:443", policy: "P", rule: "FINAL", outbound: "P",
                               process: nil, src: nil, startMs: start)
            if next(3) == 0 { c.endMs = start + Int64(next(50)) }
            c.down = UInt64(next(10_000)); c.hasHTTP = next(2) == 0
            return c
        }
        for round in 0..<400 {
            var mine: [Connection] = (0..<next(30)).map { _ in request(1 + next(60), start: Int64(1 + next(100))) }
            if next(2) == 0 { mine.sort { $0.id < $1.id } }
            var reference = mine
            var clock: Int64 = 100
            let limit = [5, 20, 2000][next(3)]
            for step in 0..<12 {
                clock += Int64(next(20))
                let base = next(4) == 0 ? 1 : 1 + next(80)
                let fresh = (0..<next(25)).map { _ in request(base + next(40), start: next(5) == 0 ? clock + 1000 : clock - Int64(next(30))) }
                let expected = Self.referenceMerge(old: reference, fresh: fresh, limit: limit)
                let got = Core.mergedConnections(old: mine, fresh: fresh, limit: limit)
                XCTAssertEqual(got, expected, "seed \(firstSeed) round \(round) step \(step)")
                if got != expected { return }
                mine = got; reference = expected
            }
        }
    }
}
