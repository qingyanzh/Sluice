import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

final class SemanticColorsTests: XCTestCase {
    /// Text on a selected row takes the system's selected text colour by default
    /// (design-system.md 6.4): any colour handed to `foregroundStyle` gives way to it.
    @MainActor func testColoursGiveWayToTheSelectedRowColour() {
        var plain = EnvironmentValues()
        plain.backgroundProminence = .standard
        var selected = EnvironmentValues()
        selected.backgroundProminence = .increased
        let ink = SelectionInk(base: DS.ink2)
        XCTAssertEqual(ink.resolve(in: plain), DS.ink2.resolve(in: plain))
        XCTAssertEqual(ink.resolve(in: selected), Color(nsColor: .alternateSelectedControlTextColor).resolve(in: selected))
        XCTAssertEqual(SelectionInk(base: Verdict.problem.color).resolve(in: selected),
                       Color(nsColor: .alternateSelectedControlTextColor).resolve(in: selected), "verdict text too")
    }

    func testRoutingLinesAreTakenApartInEveryFormTheCoreWrites() throws {
        let full = try XCTUnwrap(RoutingLog("HTTPS api.example.com:443 (Safari) -> Proxy [DOMAIN-SUFFIX,example.com] via HK 01"))
        XCTAssertEqual(full.network, "HTTPS"); XCTAssertEqual(full.target, "api.example.com:443"); XCTAssertEqual(full.process, "Safari")
        XCTAssertEqual(full.policy, "Proxy"); XCTAssertEqual(full.ruleType, "DOMAIN-SUFFIX"); XCTAssertEqual(full.ruleValue, "example.com")
        XCTAssertEqual(full.outbound, "HK 01")
        let bare = try XCTUnwrap(RoutingLog("UDP 8.8.8.8:53 -> DIRECT [GEOIP,CN] via DIRECT"))
        XCTAssertEqual(bare.network, "UDP"); XCTAssertNil(bare.process); XCTAssertEqual(bare.ruleType, "GEOIP")
        let old = try XCTUnwrap(RoutingLog("a.test:443 -> Proxy [FINAL] via JP"), "older lines without a protocol")
        XCTAssertNil(old.network); XCTAssertEqual(old.ruleValue, "")
        XCTAssertNil(RoutingLog("config reloaded (file changed): 3 proxies, 2 groups, 9 rules"))
        let text = full.attributed().string
        XCTAssertTrue(text.hasPrefix("HTTPS api.example.com:443"))
        XCTAssertTrue(text.contains("● DOMAIN-SUFFIX example.com") && text.hasSuffix("Proxy › HK 01"))
        XCTAssertFalse(RoutingLog("a.test:443 -> Proxy [FINAL] via JP")!.attributed().string.contains("● FINAL"), "neutral rules get no dot")
        XCTAssertFalse(RoutingLog("a.test:443 -> Proxy [FINAL] via JP")!.attributed().string.contains("●"), "policy actions and catch-all rules have no verdict dot")
    }

    func testEachKindKeepsItsColourRole() {
        XCTAssertEqual(Semantic.outbound("DIRECT"), DS.ink, "policy actions are neutral")
        XCTAssertEqual(Semantic.outbound("reject"), DS.ink)
        XCTAssertEqual(Semantic.outbound("HK 01"), DS.ink)
        XCTAssertEqual(Semantic.ruleType("domain-suffix"), DS.Hue.sapphire.color, "rule types are the category hues")
        XCTAssertEqual(Semantic.ruleType("GEOIP"), DS.Hue.teal.color)
        XCTAssertEqual(Semantic.ruleType("PROCESS-NAME"), DS.Hue.violet.color)
        XCTAssertEqual(Semantic.ruleType("RULE-SET"), DS.Hue.magenta.color)
        XCTAssertEqual(Semantic.ruleType("FINAL"), DS.ink2, "catch-all and logical rules stay neutral")
        XCTAssertEqual(Semantic.network("HTTPS"), DS.magenta)
        XCTAssertEqual(Semantic.network("udp"), DS.teal)
        XCTAssertEqual(Semantic.network("TCP"), DS.ink2)
        XCTAssertEqual(LogLevel("WARNING"), .warning)
        XCTAssertEqual(LogLevel("ERROR").label, L("错误"))
    }

    func testLogFilterSeparatesRoutingFromSystemMessages() {
        let routing = LogLine(id: 1, time: "10:00:00", level: "INFO", message: "TCP a.test:443 -> Proxy [FINAL] via JP")
        let system = LogLine(id: 2, time: "10:00:01", level: "WARN", message: "subscription Air: download failed; keeping the cached nodes")
        XCTAssertTrue(LogsView.Kind.routing.admits(routing)); XCTAssertFalse(LogsView.Kind.routing.admits(system))
        XCTAssertTrue(LogsView.Kind.system.admits(system)); XCTAssertFalse(LogsView.Kind.system.admits(routing))
        XCTAssertTrue(LogsView.Kind.problems.admits(system)); XCTAssertFalse(LogsView.Kind.problems.admits(routing))
    }
}
