import AppKit
import SwiftUI
import SluiceMenuKit
import XCTest
@testable import SluiceApp

final class DashboardRequestTests: XCTestCase {
    private func connection(_ extra: String, process: String? = "Calculator") throws -> Connection {
        let json = """
        {"id":24636,"time_ms":1763000000000,"network":"https","target":"www.gstatic.com:443","policy":"Proxy","rule":"DOMAIN-SUFFIX,gstatic.com","outbound":"AnyTLS-1","process":\(process.map { "\"\($0)\"" } ?? "null"),"src":"127.0.0.1:55043","up":417,"down":4096\(extra)}
        """
        return try JSONDecoder().decode(Connection.self, from: Data(json.utf8))
    }

    func testSearchMatchesEachFieldButNeverAcrossTwo() throws {
        let row = DashboardRequest(try connection(""))
        for query in ["gstatic", "GSTATIC.COM", "Calculator", "Proxy", "DOMAIN-SUFFIX", "AnyTLS-1", "127.0.0.1", "", "  "] {
            XCTAssertTrue(row.matches(query.trimmingCharacters(in: .whitespaces)), query)
        }
        // "...:443" ends the target and "Calculator" begins the next field.
        for query in ["443Calculator", "443\u{0}Calculator", "ProxyDOMAIN", "nothing-like-this"] {
            XCTAssertFalse(row.matches(query), query)
        }
    }

    /// The rate columns: the current speed while a request is open, "—" once it ended, and
    /// finished requests sort below every open one.
    func testRecentRowsShowTheirRateOnlyWhileOpen() throws {
        let open = DashboardRequest(try connection(#","rate_up":12000,"rate_down":2100000"#))
        XCTAssertTrue(open.open)
        XCTAssertEqual(DashboardRequest.rateText(open.rateDown, open: open.open), DisplayFormat.bytes(2_100_000) + "/s")
        XCTAssertEqual(open.rateUpSort, 12_000)
        let ended = DashboardRequest(try connection(#","end_ms":1763000004200,"rate_up":null,"rate_down":null"#))
        XCTAssertFalse(ended.open)
        XCTAssertEqual(DashboardRequest.rateText(ended.rateDown, open: ended.open), "—")
        XCTAssertLessThan(ended.rateDownSort, DashboardRequest(try connection(#","rate_down":0"#)).rateDownSort,
                          "an open request at 0 B/s still sorts above a finished one")
        // A core before rates were in the recent list: open, speed unknown, shown as 0.
        XCTAssertEqual(DashboardRequest(try connection("")).rateDownSort, 0)
    }

    func testRowsCarryClientRemoteAndTiming() throws {
        let c = try connection(#","end_ms":1763000004200,"pid":88452,"process_path":"/System/Applications/Calculator.app/Contents/MacOS/Calculator","internal":false,"remote":"179.255.120.43:443","country":"US","asn":13335"#)
        let row = DashboardRequest(c)
        XCTAssertEqual(row.ruleType, "DOMAIN-SUFFIX")
        XCTAssertEqual(row.ruleValue, "gstatic.com")
        XCTAssertEqual(row.duration(), 4200)
        XCTAssertEqual(DashboardRequest.durationText(row.duration()), DisplayFormat.elapsed(milliseconds: 4200))
        XCTAssertFalse(row.open, "a closed request is finished")
        XCTAssertEqual(row.pid, 88452)
        XCTAssertEqual(row.remote, "179.255.120.43:443")
        XCTAssertEqual(row.processPath, "/System/Applications/Calculator.app/Contents/MacOS/Calculator")
        XCTAssertFalse(AppNames.icon(row.process).isTemplate, "the app's own icon, not the placeholder symbol")
        XCTAssertEqual(DashboardRequest.durationText(42), "42 ms")
        XCTAssertEqual(DashboardRequest.durationText(42), "42 ms")
        XCTAssertEqual(DashboardRequest.durationText(125_000), DisplayFormat.elapsed(milliseconds: 125_000), "durations are DisplayFormat's (design-system.md 6.7)")
    }

    /// A helper process deep inside an app that is not running is named after, and shows
    /// the icon of, the outermost app on its path.
    func testHelperInsideANotRunningAppTakesTheOuterAppsNameAndIcon() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Fixture Browser.app")
        let helper = app.appendingPathComponent("Contents/Frameworks/Fixture Helper.app/Contents/MacOS/Fixture Helper")
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: helper)
        let plist: [String: Any] = ["CFBundleName": "Fixture Browser", "CFBundleIdentifier": "test.fixture.browser", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let name = "Fixture Helper \(UUID().uuidString.prefix(6))"
        let key = AppNames.client(name: name, path: helper.path, ownRequest: false)
        XCTAssertEqual(key, name)
        XCTAssertEqual(AppNames.display(key), "Fixture Browser")
        XCTAssertEqual(AppNames.path(key), helper.path)
        XCTAssertEqual(AppNames.client(name: nil, path: "/usr/bin/curl", ownRequest: false), "curl", "a tool without a name still gets one from its path")
        XCTAssertEqual(AppNames.display("curl"), "curl")
    }

    func testSluicesOwnRequestsAreNamedAndNeverBecomeProcessRules() throws {
        let c = try connection(#","internal":true"#, process: nil)
        XCTAssertTrue(AppNames.isInternal(c.process))
        XCTAssertEqual(AppNames.display(c.process), L("Sluice 内部"))
        XCTAssertTrue(DashboardRequest(c).open, "no end time yet")
        let facts = RequestFacts(c)
        XCTAssertNil(facts.processName)
        XCTAssertFalse(RequestMenu.ruleEntries(for: facts, policies: ["Proxy"], enabled: true).contains {
            if case .submenu(let title, _) = $0 { return title.contains("应用") } else { return false }
        })
        let older = try connection("", process: nil)
        XCTAssertEqual(AppNames.display(older.process), L("未识别的应用"), "an older core without the flag")
    }

    /// SLUICE_PAGE_SNAPSHOTS also writes what the panel looks like.
    @MainActor func testDetailPanelRendersGeneralCards() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "DashboardDetail.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = Core(defaults: defaults, profilesDirectory: root, discoverExisting: false)
        let row = DashboardRequest(try connection(#","end_ms":1763000004200,"pid":88452,"process_path":"/System/Applications/Calculator.app/Contents/MacOS/Calculator","remote":"179.255.120.43:443","country":"US","asn":13335"#))
        let view = RequestInspector(row: row, active: false).environment(core)
            .foregroundStyle(DS.ink).frame(width: 1100, height: 340).background(DS.surface)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 1100, height: 340)
        let window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 1100, height: 340), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host; window.orderBack(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertGreaterThan(host.fittingSize.height, 200)
        if let folder = ProcessInfo.processInfo.environment["SLUICE_PAGE_SNAPSHOTS"] {
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent("dashboard-detail.png"))
        }
        window.orderOut(nil)
    }

    func testURLTextKeepsTheHostApartFromSchemePortAndPath() {
        XCTAssertTrue(URLText.split("https://a.example.com/x?y=1") == ("https://", "a.example.com", "/x?y=1"))
        XCTAssertTrue(URLText.split("t.me:443") == ("", "t.me", ":443"))
        XCTAssertTrue(URLText.split("[2001:db8::1]:443") == ("", "[2001:db8::1]", ":443"))
        XCTAssertTrue(URLText.split(":443") == ("", ":443", ""))
    }
}
