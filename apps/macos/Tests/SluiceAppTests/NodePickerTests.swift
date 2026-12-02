import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

@MainActor final class NodePickerTests: XCTestCase {
    func testRetiredExitMeasurementCannotFinishOrOverwriteItsReplacement() async {
        let measurement = ExitMeasurement()
        var replies: [CheckedContinuation<(String, NodeExit?, String?), Never>] = []
        let lookup: @MainActor @Sendable (String) async -> (String, NodeExit?, String?) = { _ in
            await withCheckedContinuation { replies.append($0) }
        }
        let api = APIClient(port: 1)
        let first = Task { await measurement.measure(["same"], api: api, guardName: nil, family: nil, allowed: [], lookup: lookup) }
        while replies.count < 1 { await Task.yield() }
        first.cancel()
        let second = Task { await measurement.measure(["same"], api: api, guardName: nil, family: nil, allowed: [], lookup: lookup) }
        while replies.count < 2 { await Task.yield() }
        replies[0].resume(returning: ("same", nil, "old error"))
        await first.value
        XCTAssertEqual(measurement.phase, .measuring)
        XCTAssertTrue(measurement.results[0].running)
        XCTAssertNil(measurement.results[0].error)
        replies[1].resume(returning: ("same", nil, "new error"))
        await second.value
        XCTAssertEqual(measurement.phase, .results)
        XCTAssertEqual(measurement.results[0].error, "new error")
    }
    private let config = """
    [General]
    http-listen = 127.0.0.1:6152
    [Proxy]
    HK1 = trojan, 203.0.113.1, 443, password=x
    HK2 = trojan, 203.0.113.2, 443, password=x
    JP1 = trojan, 203.0.113.3, 443, password=x
    US1 = trojan, 203.0.113.4, 443, password=x
    [Proxy Group]
    AI = select, HK1, JP1, DIRECT
    Auto = url-test, HK1, HK2, JP1, url=http://www.gstatic.com/generate_204, interval=300
    [Egress Guard]
    chatgpt = domains=chatgpt.com, mode=route, nodes="HK1,JP1", expect-ip=203.0.113.0/28
    [Rule]
    PROCESS-BUNDLE,com.tencent.meeting,DIRECT
    FINAL,DIRECT
    """

    private func makeCore() throws -> (Core, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("p.conf")
        try config.write(to: file, atomically: true, encoding: .utf8)
        let defaults = UserDefaults(suiteName: "NodePicker.\(UUID().uuidString)")!
        defaults.set(file.path, forKey: "configPath")
        return (Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false), root)
    }

    func testTheCatalogComesFromTheProfileAndExpandsGroups() throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let catalog = core.nodeCatalog
        XCTAssertEqual(catalog.groups.map(\.name), ["AI", "Auto"])
        XCTAssertEqual(catalog.groups.first?.nodes, ["HK1", "JP1"], "DIRECT is not a node")
        XCTAssertTrue(catalog.groups.first?.hasDirect == true)
        XCTAssertEqual(catalog.expand(["AI", "HK2", "JP1"]), ["HK1", "JP1", "HK2"])
        XCTAssertTrue(catalog.isGroup("Auto") && !catalog.isGroup("HK1"))
    }

    func testRuleSelectionNoticeClearsWhenNodesAreDeselectedOrReplaced() async {
        let selection = ExitNodeSelection()
        await selection.chooseRuleNode(domain: "chatgpt.com", lookup: { "HK1" })
        XCTAssertEqual(selection.selected, ["HK1"])
        XCTAssertNotNil(selection.note)
        selection.selected.remove("HK1")
        XCTAssertNil(selection.note)
        await selection.chooseRuleNode(domain: "chatgpt.com", lookup: { "HK1" })
        selection.chooseCurrent(["JP1"])
        XCTAssertEqual(selection.selected, ["JP1"])
        XCTAssertNil(selection.note)
    }

    func testLateRuleLookupDoesNotRestoreCancelledSelection() async throws {
        let selection = ExitNodeSelection()
        selection.selected = ["HK1"]
        let started = expectation(description: "route lookup started")
        var reply: CheckedContinuation<String, Never>?
        let lookup = Task {
            await selection.chooseRuleNode(domain: "chatgpt.com") {
                await withCheckedContinuation { continuation in reply = continuation; started.fulfill() }
            }
        }
        await fulfillment(of: [started], timeout: 2)
        selection.selected = []
        try XCTUnwrap(reply).resume(returning: "JP1")
        await lookup.value
        XCTAssertTrue(selection.selected.isEmpty)
        XCTAssertNil(selection.note)
    }

    func testScreensRender() async throws {
        guard let folder = ProcessInfo.processInfo.environment["SLUICE_ACTION_SNAPSHOTS"] else { return }
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = core.guardSettings.entries[0]
        let screens: [(String, AnyView, NSSize)] = [
            ("guard-editor", AnyView(EgressGuardEditor(entry: entry, isNew: false, existing: ["chatgpt"], save: { _, _ in }, cancel: {})), NSSize(width: 600, height: 680)),
            ("exit-finder", AnyView(ExitFinder(catalog: core.nodeCatalog, ownNodes: ["HK1", "JP1"], domain: "chatgpt.com", allowed: [], done: { _ in })), NSSize(width: 520, height: 580)),
            ("exit-results", AnyView(ExitFinderResults(results: [
                .init(node: "RESIP / 美国 Verizon · 主线 AnyTLS", ip: "203.0.113.7", v4: "203.0.113.7", running: false),
                .init(node: "RESIP / 美国 Verizon · 备用 AnyTLS", ip: "203.0.113.7", v4: "203.0.113.7", running: false)
            ], chosen: .constant(["203.0.113.7/32"]), allowed: []).padding(DS.sheetInset)), NSSize(width: 520, height: 300)),
            ("guard-page", AnyView(ScrollView { EgressGuardView().padding(DS.gutter) }), NSSize(width: 1140, height: 1000)),
            ("guard-page-narrow", AnyView(ScrollView { EgressGuardView().padding(DS.gutter) }), NSSize(width: 500, height: 1000)),
            ("route-node-picker", AnyView(RouteNodePicker(catalog: core.nodeCatalog, taken: ["AI"], done: { _ in })), NSSize(width: 460, height: 580)),
            ("app-picker", AnyView(AppPicker(title: "选择要守护的应用", multiple: true, taken: ["com.apple.safari"], done: { _ in })), NSSize(width: 420, height: 540)),
        ]
        for (name, view, size) in screens {
            let hosting = NSHostingView(rootView: view.environment(core).background(Backdrop()))
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = hosting
            try await Task.sleep(for: .milliseconds(400))
            hosting.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
            window.contentView = nil
        }
    }
}
