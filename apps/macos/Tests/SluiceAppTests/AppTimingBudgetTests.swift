import XCTest
@testable import SluiceApp

/// Time budgets for the app's hot paths, at sizes a heavy user reaches. Each test reports
/// the median of several runs (`AUDIT_TIMING`) and fails above its budget, so a change to
/// these paths (`@Observable`, incremental request merging) can be compared before and after.
/// Budgets are several times this Mac's debug-build median, to stay stable on CI runners.
@MainActor
final class AppTimingBudgetTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suite = "AppTimingBudget.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    /// Median milliseconds of `runs` calls to `body` (after one warm-up call).
    private func median(runs: Int = 9, _ body: () -> Void) -> Double {
        body()
        let times = (0..<runs).map { _ -> Double in
            let start = DispatchTime.now().uptimeNanoseconds
            body()
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        }.sorted()
        return times[times.count / 2]
    }

    private func check(_ name: String, _ ms: Double, budget: Double, _ size: String) {
        print(String(format: "AUDIT_TIMING %@: %.2f ms (budget %.0f ms; %@)", name, ms, budget, size))
        XCTAssertLessThan(ms, budget, "\(name) took \(ms) ms for \(size)")
    }

    private func connection(_ id: Int, start: Int64) -> Connection {
        var c = Connection(id: id, time: "12:00:00", proto: id % 3 == 0 ? "UDP" : "TCP", target: "host\(id % 400).example\(id % 7).com:443",
                           policy: id % 5 == 0 ? "DIRECT" : "Proxy", rule: "DOMAIN-SUFFIX,example\(id % 7).com", outbound: id % 5 == 0 ? "DIRECT" : "HK \(id % 30)",
                           process: "App\(id % 40)", src: "127.0.0.1:\(50000 + id % 1000)", startMs: start)
        c.up = UInt64(id * 13); c.down = UInt64(id * 97)
        c.processPath = "/Applications/App\(id % 40).app/Contents/MacOS/App\(id % 40)"
        return c
    }

    /// 2000 request rows made from scratch (the request page's first load): each row's app
    /// (`ApplicationRequestFilter.owner`) is worked out once per client and cached, so keying
    /// by app costs no more than keying by display name did (review item 4).
    func testLoadingRequestRows() {
        let connections = (1...2000).map { connection($0, start: Int64($0)) }
        var rows: [DashboardRequest] = []
        let ms = median { rows = DashboardRows().recent(connections) }
        XCTAssertEqual(rows.count, 2000)
        check("request rows", ms, budget: 120, "2000 rows, 40 apps")
        let clients = connections.map { AppNames.identity($0.process, path: $0.processPath) }
        let byName = median { for c in clients { _ = AppNames.named(AppNames.display(c), process: c ?? "") } }
        let byOwner = median { for c in clients { _ = ApplicationRequestFilter.key(c) } }
        print(String(format: "AUDIT_TIMING app key: by name %.2f ms, by owner %.2f ms", byName, byOwner))
        XCTAssertLessThan(byOwner, byName * 2 + 2)
    }

    /// One refresh of the recent-request list: 2000 shown, the core's latest 500 (half new).
    func testMergingARefreshOfRecentRequests() {
        let shown = (1...2000).map { connection($0, start: Int64($0)) }
        let fresh = (1751...2250).map { connection($0, start: Int64($0)) }
        var merged: [Connection] = []
        let ms = median { merged = Core.mergedConnections(old: shown, fresh: fresh, limit: 2000) }
        XCTAssertEqual(merged.count, 2000)
        XCTAssertEqual(merged.last?.id, 2250)
        check("request merge", ms, budget: 40, "2000 shown + 500 fresh")
    }

    /// Searching and grouping the request table: 5000 rows, a query that matches about a tenth.
    func testFilteringTheRequestTable() {
        let rows = (1...5000).map { DashboardRequest(connection($0, start: Int64($0))) }
        var filters = DashboardRequestFilters()
        filters.query = "example3"
        let order = [KeyPathComparator(\DashboardRequest.number, order: .reverse)]
        var shown = 0
        let ms = median { shown = filters.apply(to: rows, sortedBy: order).rows.count }
        XCTAssertGreaterThan(shown, 0)
        XCTAssertLessThan(shown, rows.count)
        filters.selectedGroup = filters.key(rows[3])
        let grouped = filters.apply(to: rows, sortedBy: order)
        XCTAssertTrue(grouped.rows.allSatisfy { filters.key($0) == filters.selectedGroup })
        check("request filter", ms, budget: 80, "5000 rows, search + group + sort")
    }

    private func groups(count: Int, options: Int) -> [PolicyGroup] {
        (0..<count).map { g in
            PolicyGroup(group: "G\(g)", type: g % 2 == 0 ? "select" : "url-test", selected: "N\(g)",
                        options: (0..<options).map { GroupOption(name: "N\(($0 + g) % options)", latencyMs: $0 % 9 == 0 ? nil : 50 + $0) })
        }
    }

    /// A policy poll: 40 groups of 300 nodes each (12,000 options).
    func testApplyingAPolicyPoll() {
        let core = Core(defaults: defaults, profilesDirectory: directory.appendingPathComponent("profiles"), discoverExisting: false)
        let a = groups(count: 40, options: 300)
        let b = a.map { $0.updated(options: $0.options.map { GroupOption(name: $0.name, latencyMs: ($0.latencyMs ?? 0) + 1) }) }
        var flip = false
        let ms = median { flip.toggle(); core.updateGroups(flip ? a : b) }
        XCTAssertEqual(core.policyGroups.count, 40)
        check("policy groups update", ms, budget: 150, "40 groups x 300 options")
    }

    /// Applying a batch of node test results over the same groups.
    func testApplyingABatchOfNodeTestResults() {
        let core = Core(defaults: defaults, profilesDirectory: directory.appendingPathComponent("profiles"), discoverExisting: false)
        core.updateGroups(groups(count: 40, options: 300))
        var round = 0
        let ms = median(runs: 7) {
            round += 1
            for i in 0..<16 {
                let name = "N\((i + round * 16) % 300)"
                let token = UUID()
                core.nodeTestTokens[name] = token
                core.testingNodes.insert(name)
                core.queueNodeResult(.init(node: name, token: token, path: core.configPath,
                    result: NodeTestResult(node: name, outbound: name, ok: true, connectMs: 1, latencyMs: 100 + round, status: 204, error: nil),
                    warning: nil, date: Date()))
            }
            core.flushNodeResults()
        }
        XCTAssertTrue(core.testingNodes.isEmpty)
        check("node results", ms, budget: 150, "16 results into 40 groups x 300 options")
    }
}
