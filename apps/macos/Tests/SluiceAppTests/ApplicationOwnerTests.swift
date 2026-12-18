import XCTest
@testable import SluiceApp

/// Requests are grouped by the app that owns them (`ApplicationRequestFilter.owner`), not by
/// the words of its name (todo 27). The apps are bundles written to
/// a temporary folder, so nothing depends on what this Mac has installed.
@MainActor
final class ApplicationOwnerTests: XCTestCase {
    // A new folder per test: XCTest makes a new instance for each test method.
    private nonisolated let root = FileManager.default.temporaryDirectory.appendingPathComponent("owner-" + UUID().uuidString, isDirectory: true)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    /// An app bundle at `folder/name.app` with its executable; returns the executable's path.
    @discardableResult
    private func app(_ name: String, id: String, in folder: URL? = nil, executable: String? = nil) throws -> URL {
        let contents = (folder ?? root).appendingPathComponent("\(name).app/Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let exe = executable ?? name
        let info = ["CFBundleIdentifier": id, "CFBundleName": name, "CFBundleExecutable": exe]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        return contents.appendingPathComponent("MacOS/" + exe)
    }

    private func connection(_ id: Int, process: String?, path: URL?) throws -> Connection {
        var json: [String: Any] = ["id": id, "time_ms": 1000, "network": "tcp", "target": "a.example:443",
                                   "policy": "DIRECT", "outbound": "DIRECT", "rule": "FINAL"]
        if let process { json["process"] = process }
        if let path { json["process_path"] = path.path }
        return try JSONDecoder().decode(Connection.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func groups(_ connections: [Connection]) -> (rows: [DashboardRequest], groups: [String: [DashboardRequest]]) {
        let rows = DashboardRows().recent(connections)
        return (rows, DashboardRequestFilters().apply(to: rows, sortedBy: []).groups)
    }
    /// Each row's title as the sidebar and the client column write it: one map over all rows.
    private func titles(_ rows: [DashboardRequest]) -> [Int: String] {
        let map = ApplicationRequestFilter.titles(rows.map(\.owner))
        return Dictionary(uniqueKeysWithValues: rows.map { (Int($0.number), map[$0.application] ?? "") })
    }

    func testHelpersMergeIntoTheirApp() throws {
        let main = try app("Owner Fixture", id: "test.owner.fixture")
        let frameworks = main.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Frameworks")
        let helper = try app("Owner Fixture Helper", id: "test.owner.fixture.helper", in: frameworks)
        let (rows, groups) = groups([try connection(1, process: "Owner Fixture", path: main),
                                     try connection(2, process: "Owner Fixture Helper", path: helper)])
        XCTAssertEqual(Set(rows.map(\.application)), ["bundle:test.owner.fixture"])
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups["bundle:test.owner.fixture"]?.count, 2)
        XCTAssertEqual(Set(titles(rows).values), ["Owner Fixture"])
        // A tool outside any bundle is its own path; a bare process name is the last resort.
        let tool = ApplicationRequestFilter.resolve("/usr/local/bin/fixture-tool", display: { _ in "fixture-tool" })
        XCTAssertEqual(tool.key, "path:/usr/local/bin/fixture-tool")
        let named = ApplicationRequestFilter.resolve("fixture-tool", display: { $0 })
        XCTAssertEqual(named.key, "process:fixture-tool")
        XCTAssertNotEqual(tool.key, named.key)
    }

    func testTwoAppsWithOneNameStayApart() throws {
        let first = try app("Same Name", id: "test.same.first", in: root.appendingPathComponent("one"))
        let second = try app("Same Name", id: "test.same.second", in: root.appendingPathComponent("two"))
        let (rows, groups) = groups([try connection(1, process: "Same Name", path: first),
                                     try connection(2, process: "Same Name", path: second)])
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(Set(titles(rows).values), ["Same Name · test.same.first", "Same Name · test.same.second"])
        // The bundle identifier, or the path's tail where there is none, tells them apart.
        let a = ApplicationRequestFilter.resolve("/x/A/tool", bundleID: { _ in nil }, display: { _ in "tool" })
        let b = ApplicationRequestFilter.resolve("/x/B/tool", bundleID: { _ in nil }, display: { _ in "tool" })
        XCTAssertEqual(ApplicationRequestFilter.titles([a, b]), [a.key: "tool · A/tool", b.key: "tool · B/tool"])
        // One app alone keeps its plain name.
        XCTAssertEqual(ApplicationRequestFilter.titles([a]), [a.key: "tool"])
        // The search finds an app by what tells it apart.
        XCTAssertEqual(rows.filter { $0.matches("test.same.second") }.map(\.number), [2])
    }

    func testUnidentifiedTrafficKeepsItsGroup() throws {
        let (rows, groups) = groups([try connection(1, process: nil, path: nil), try connection(2, process: "  ", path: nil),
                                     try connection(3, process: "SluiceFixtureClient", path: nil)])
        XCTAssertEqual(groups[ApplicationRequestFilter.unidentified]?.map(\.number).sorted(), [1, 2])
        XCTAssertEqual(titles(rows)[1], L("未识别的应用"))
        XCTAssertEqual(rows.first { $0.number == 3 }?.application, "process:SluiceFixtureClient")
        // Sluice's own keys are identities already.
        XCTAssertEqual(ApplicationRequestFilter.key(AppNames.systemClient), AppNames.systemClient)
        XCTAssertEqual(ApplicationRequestFilter.key(AppNames.internalClient), AppNames.internalClient)
    }

    /// “仅显示此应用的请求” on another page (the activity page's request menu builds it from a
    /// `Connection`) selects the very group the request page lists the request under.
    func testTheFilterRoundTripsFromAnotherPage() throws {
        let main = try app("Trip Fixture", id: "test.trip.fixture")
        let helper = try app("Trip Fixture Helper", id: "test.trip.helper",
                             in: main.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Frameworks"))
        let other = try app("Other Fixture", id: "test.trip.other")
        let connections = [try connection(1, process: "Trip Fixture Helper", path: helper),
                           try connection(2, process: "Trip Fixture", path: main),
                           try connection(3, process: "Other Fixture", path: other),
                           try connection(4, process: nil, path: nil)]
        let facts = RequestFacts(connections[0])
        let entries = RequestMenu.entries(for: facts, policies: [], canEditRules: false, canClose: false, guards: [])
        func intents(_ entries: [RequestMenuEntry]) -> [RequestIntent] {
            entries.flatMap { entry -> [RequestIntent] in
                switch entry {
                case .action(_, _, let intent): [intent]
                case .submenu(_, let children): intents(children)
                case .separator: []
                }
            }
        }
        let intent = try XCTUnwrap(intents(entries).first { if case .filterApplication = $0 { true } else { false } })
        var filters = DashboardRequestFilters()
        filters.apply(intent)
        XCTAssertEqual(filters.selectedGroup, "bundle:test.trip.fixture")
        let shown = filters.apply(to: DashboardRows().recent(connections), sortedBy: []).rows
        XCTAssertEqual(shown.map(\.number).sorted(), [1, 2])
        XCTAssertEqual(facts.applicationName, "Trip Fixture")
    }

    /// A client with no path is keyed by its process name alone, before and after another
    /// request reports a path under that name, and the request menu's key is the row's.
    func testAProcessWithoutAPathKeepsOneKey() throws {
        let name = "Late Path Fixture \(UUID().uuidString.prefix(8))"
        let before = DashboardRequest(try connection(1, process: name, path: nil))
        XCTAssertEqual(before.application, "process:" + name)
        let exe = try app(name, id: "test.late.path")
        _ = DashboardRequest(try connection(2, process: name, path: exe))  // registers the path for the name
        let after = DashboardRequest(try connection(3, process: name, path: nil))
        XCTAssertEqual(after.application, before.application)
        XCTAssertEqual(RequestFacts(try connection(4, process: name, path: nil)).application, before.application)
        XCTAssertEqual(RequestFacts(dashboard: after).application, after.application)
    }

    /// One process name used by two apps (Electron): each request with a path is its app's; one
    /// without a path is filed under the name, not under whichever app reported a path last.
    func testOneProcessNameSharedByTwoApps() throws {
        let first = try app("Shared First", id: "test.shared.first", executable: "Electron")
        let second = try app("Shared Second", id: "test.shared.second", executable: "Electron")
        let (rows, groups) = groups([try connection(1, process: "Electron", path: first),
                                     try connection(2, process: "Electron", path: second),
                                     try connection(3, process: "Electron", path: nil)])
        XCTAssertEqual(groups.count, 3)
        let keys = Dictionary(uniqueKeysWithValues: rows.map { (Int($0.number), $0.application) })
        XCTAssertEqual(keys[1], "bundle:test.shared.first")
        XCTAssertEqual(keys[2], "bundle:test.shared.second")
        XCTAssertEqual(keys[3], "process:Electron")
    }

    /// Titles tell two apps of one name apart in words, never with the internal key.
    func testTitlesNeverShowTheKey() {
        let display = { (_: String) in "Tool" }
        let owners = [ApplicationRequestFilter.resolve("Tool", display: display),
                      ApplicationRequestFilter.resolve("/Applications/Tool.app/Contents/MacOS/Tool", bundleID: { _ in "test.tool" }, display: display),
                      ApplicationRequestFilter.resolve("node" + AppNames.scriptSeparator + "tool", display: display),
                      ApplicationRequestFilter.resolve("/opt/bin/node" + AppNames.scriptSeparator + "tool", display: display),
                      ApplicationRequestFilter.resolve(AppNames.systemClient, display: display)]
        let titles = ApplicationRequestFilter.titles(owners)
        XCTAssertEqual(Set(titles.values), ["Tool · Tool", "Tool · test.tool", "Tool · node", "Tool · bin/node", "Tool"])
        for title in titles.values {
            XCTAssertFalse(["process:", "bundle:", "path:", "\u{2063}"].contains { title.contains($0) }, title)
        }
    }

    /// The titles are a map the sidebar and the client column both read, not a value written
    /// on shared rows: a second app of the same name retitles the first app's unchanged row.
    func testANewSameNamedAppRetitlesRowsThatDidNotChange() throws {
        let first = try app("Twin", id: "test.twin.first", in: root.appendingPathComponent("one"))
        let second = try app("Twin", id: "test.twin.second", in: root.appendingPathComponent("two"))
        let cache = DashboardRows()
        let one = try connection(1, process: "Twin", path: first)
        let old = cache.recent([one])
        XCTAssertEqual(ApplicationRequestFilter.titles(old.map(\.owner))[old[0].application], "Twin")
        let new = cache.recent([one, try connection(2, process: "Twin", path: second)])
        XCTAssertTrue(new[0] === old[0])
        XCTAssertEqual(ApplicationRequestFilter.titles(new.map(\.owner))[new[0].application], "Twin · test.twin.first")
    }
}
