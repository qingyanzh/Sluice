import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

final class SemanticColorsTests: XCTestCase {
    /// Text on a selected row takes the system's selected text colour by default
    ///: any colour handed to `foregroundStyle` gives way to it.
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
        XCTAssertTrue(text.contains("DOMAIN-SUFFIX example.com") && text.hasSuffix("Proxy › HK 01"))
        XCTAssertFalse(RoutingLog("a.test:443 -> Proxy [FINAL] via JP")!.attributed().string.contains("● FINAL"), "neutral rules get no dot")
        XCTAssertFalse(RoutingLog("a.test:443 -> Proxy [FINAL] via JP")!.attributed().string.contains("●"), "policy actions and catch-all rules have no verdict dot")
    }

    func testEachKindKeepsItsColourRole() {
        XCTAssertEqual(Semantic.outbound("DIRECT"), DS.ink, "policy actions are neutral")
        XCTAssertEqual(Semantic.outbound("reject"), DS.ink)
        XCTAssertEqual(Semantic.outbound("HK 01"), DS.ink)
        // No category hues since 12-19 (the owner: state is the only colour): every kind is neutral.
        for type in ["domain-suffix", "GEOIP", "PROCESS-NAME", "RULE-SET", "FINAL"] {
            XCTAssertEqual(Semantic.ruleType(type), DS.ink2, type)
        }
        for network in ["HTTPS", "udp", "TCP"] { XCTAssertEqual(Semantic.network(network), DS.ink2, network) }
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

    /// The log inspector's facts: a routing line taken apart, its target counted across the kept
    /// lines with the first and last time, and up to three lines on each side.
    func testLogInspectorFactsCountTheTargetAndKeepTheLinesAround() {
        func line(_ id: Int, _ time: String, _ message: String, level: String = "info") -> LogLine {
            LogLine(id: id, time: time, level: level, message: message)
        }
        let lines = [
            line(1, "10:00:01", "HTTPS a.test:443 (Safari) -> Proxy [FINAL] via HK"),
            line(2, "10:00:02", "dns ready"),
            line(3, "10:00:03", "HTTPS b.test:443 -> Proxy [FINAL] via HK"),
            line(4, "10:00:04", "dns ready"),
            line(5, "10:00:05", "HTTPS a.test:443 (Mail) -> DIRECT [GEOIP,CN] via DIRECT"),
            line(6, "10:00:06", "x"), line(7, "10:00:07", "y"), line(8, "10:00:08", "z"), line(9, "10:00:09", "w"),
        ]
        let routed = LogLineFacts(lines[4], in: lines)
        XCTAssertEqual(routed.routing?.target, "a.test:443")
        XCTAssertEqual(routed.occurrences, 2)
        XCTAssertEqual(routed.firstTime, "10:00:01")
        XCTAssertEqual(routed.lastTime, "10:00:05")
        XCTAssertEqual(routed.neighbours.map(\.id), [2, 3, 4, 5, 6, 7, 8])

        let system = LogLineFacts(lines[1], in: lines)
        XCTAssertNil(system.routing)
        XCTAssertEqual(system.occurrences, 2, "the same words, wherever they are")
        XCTAssertEqual(system.neighbours.map(\.id), [1, 2, 3, 4, 5])

        let alone = LogLineFacts(line(99, "11:00:00", "gone"), in: lines)
        XCTAssertEqual(alone.occurrences, 1)
        XCTAssertEqual(alone.neighbours.map(\.id), [99], "a line no longer kept shows by itself")
    }
}
