import SwiftUI
import XCTest
@testable import SluiceApp

/// What pages do with more than fits, and with edits not saved yet. The page fixtures were nearly
/// all a stopped core with nothing to list, so a fourth problem dropped without a word and a port
/// lost by visiting another page were never drawn (12-19).
@MainActor final class BusyPagesTests: XCTestCase {
    /// A running Mac with more of everything than the activity page lists: six subscriptions, six
    /// sources of traffic, two guarded services. Also the `activity-busy` and `guard-busy` pages.
    static func core() throws -> (core: Core, cleanup: () -> Void) {
        let (core, _, cleanup) = try RichPageSnapshotTests.fixture()
        let names = ["RESIP", "魔戒", "备用", "家庭", "公司", "测试"]
        core.subscriptions = try names.enumerated().map { i, name in
            try JSONDecoder().decode(SubscriptionStatus.self, from: Data(#"{"group":"\#(name)","url":"x","download":\#((i + 1) * 20_000_000_000),"total":200000000000,"node_count":\#(i + 3)}"#.utf8))
        }
        core.catalogNodes = names.enumerated().map { i, name in
            SubscriptionNode(id: "busy\(i)", name: "节点 \(i)", source: name, kind: "Trojan", server: "n\(i).example.net", port: 443)
        }
        let totals = names.indices.map { #"{"name":"busy\#($0)","up":0,"down":\#(($0 + 1) * 1_000_000_000)}"# }.joined(separator: ",")
        core.stats = try JSONDecoder().decode(TrafficStats.self, from: Data(#"{"up":0,"down":21000000000,"active":6,"policies":[],"nodes":[\#(totals)],"history":[]}"#.utf8))
        var settings = EgressGuardSettings(core.readConfig())
        for id in ["chatgpt", "claude"] {
            settings.entries.append(try XCTUnwrap(EgressGuardPreset.builtIn.first { $0.id == id }).entry(policy: "默认", expect: ["203.0.113.0/28"]))
        }
        try settings.applied(to: core.readConfig()).write(toFile: core.configPath, atomically: true, encoding: .utf8)
        return (core, cleanup)
    }

    static func problems(_ count: Int) -> AppEvents {
        let events = AppEvents(journal: nil)
        events.sync(problems: (1...count).map { CoreProblem(code: "fetch.not_found", subject: .init(kind: "subscription", name: "订阅 \($0)")) },
                    now: Date(timeIntervalSince1970: 1_800_000_000))
        return events
    }

    func testTrafficPastTheLastRowIsAddedUpNotDropped() {
        let shares = (1...6).map { TrafficSourceShare(name: "S\($0)", kind: .subscription, bytes: UInt64($0)) }
        let listed = TrafficSourceShare.listed(shares, rows: 4)
        XCTAssertEqual(listed.count, 5)
        XCTAssertEqual(listed.last?.kind, .other)
        XCTAssertEqual(listed.reduce(0) { $0 + $1.bytes }, shares.reduce(0) { $0 + $1.bytes }, "the rows add up to the total")
        XCTAssertEqual(TrafficSourceShare.listed(Array(shares.prefix(4)), rows: 4).count, 4)
    }

    func testTheProxyServiceDraftKeepsEveryEdit() {
        var saved = LanSettings()
        saved.user = "a"; saved.password = "b"; saved.allowLan = true
        var edited = saved
        edited.allowLan = false; edited.user = ""; edited.password = ""; edited.allowedIPs = "192.168.1.0/24"; edited.gatewayMode = true
        XCTAssertEqual(LanSettings(draft: edited.draft(over: saved), over: saved), edited)
        XCTAssertEqual(saved.draft(over: saved), [:], "nothing changed, nothing kept")
    }

    /// The page left with a change not saved, then opened again: the change is still there.
    func testTheProxyServicePageKeepsItsDraftBetweenVisits() async throws {
        let (core, cleanup) = try Self.core()
        defer { cleanup() }
        core.setFormDraft(ProxyServicePage.draftPage, ["allow-lan": "true", "lan-allowed-ips": "10.0.0.0/8"])
        for _ in 1...2 {
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ProxyServicePage().environment(core).defaultAppStorage(core.preferences))
            window.orderFront(nil)
            try await Task.sleep(for: .milliseconds(300))
            window.close()
            XCTAssertEqual(core.formDraft(ProxyServicePage.draftPage), ["allow-lan": "true", "lan-allowed-ips": "10.0.0.0/8"])
        }
    }

    func testTheCommandPaletteOffersEnhancedMode() {
        var state = CommandPaletteModel.Snapshot()
        XCTAssertFalse(CommandPaletteModel.commands(state).contains { $0.action == .enhancedMode(true) })
        state.canEnhance = true
        XCTAssertEqual(CommandPaletteModel.filter(CommandPaletteModel.commands(state), query: "增强").first?.action, .enhancedMode(true))
        state.enhancedModeOn = true
        XCTAssertTrue(CommandPaletteModel.commands(state).contains { $0.action == .enhancedMode(false) })
    }

    func testArrowsStopAtTheEndsOfTheGuardList() {
        let names = ["a", "b"]
        XCTAssertEqual(GuardServicesList.neighbour(of: "a", step: 1, in: names), "b")
        XCTAssertNil(GuardServicesList.neighbour(of: "b", step: 1, in: names))
        XCTAssertNil(GuardServicesList.neighbour(of: "a", step: -1, in: names))
    }

    /// One item with undo is deleted without asking; the command still reads as destructive.
    func testADeletionWithUndoDoesNotAsk() {
        let saved = Confirmation.ask
        defer { Confirmation.ask = saved }
        Confirmation.ask = { _, _ in XCTFail("asked") }
        var set = CommandSet(), deleted = 0
        set.set(.delete, confirm: .undoable) { deleted += 1 }
        XCTAssertTrue(set[.delete]?.destructive == true)
        set[.delete]?.perform()
        XCTAssertEqual(deleted, 1)
    }
}
