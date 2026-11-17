import AppKit
import SluiceMenuKit
import XCTest
@testable import SluiceApp

final class MenuBarBridgeTests: XCTestCase {
    @MainActor func testHelperAppearanceNotificationsDoNotStartARedrawLoop() throws {
        // A separate PID/port keeps this off the running app and its network state.
        let helperURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("SluiceMenuBar")
        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else { throw XCTSkip("SluiceMenuBar executable is not built") }
        let pid = ProcessInfo.processInfo.processIdentifier
        var hello = false
        let port = try XCTUnwrap(MenuBridgePort(name: MenuBridgeNames.app(pid: pid)) { data in
            if let message = try? JSONDecoder().decode(HelperToApp.self, from: data), case .hello = message { hello = true }
            return nil
        })
        let helper = Process()
        helper.executableURL = helperURL
        helper.arguments = ["--app-pid", String(pid)]
        try helper.run()
        defer {
            if helper.isRunning { helper.terminate(); helper.waitUntilExit() }
            port.invalidate()
        }
        let deadline = Date().addingTimeInterval(5)
        while !hello && helper.isRunning && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(hello, "the helper must complete its handshake")
        guard hello else { return }
        var label = StatusLabel(visible: true, displayMode: "iconAndSpeed", fontSize: 9,
                                upload: "0 B/s", download: "0 B/s", modeMark: "R", showsMode: true,
                                dimmed: false, failed: false, accessibilityLabel: "Sluice test")
        func sendLabel() throws {
            let data = try JSONEncoder().encode(AppToHelper.label(label))
            XCTAssertNotNil(MenuBridgePort.send(data, to: MenuBridgeNames.helper(appPID: pid)) as Any?)
        }
        func cpuSeconds() throws -> Double {
            var info = proc_taskinfo()
            let size = MemoryLayout<proc_taskinfo>.size
            XCTAssertEqual(proc_pidinfo(helper.processIdentifier, PROC_PIDTASKINFO, 0, &info, Int32(size)), Int32(size))
            return Double(info.pti_total_user + info.pti_total_system) / 1_000_000_000
        }
        try sendLabel()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let before = try cpuSeconds()
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        label.upload = "12 KB/s"; label.download = "2 MB/s"; label.modeMark = "G"
        try sendLabel()
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        XCTAssertTrue(helper.isRunning)
        XCTAssertLessThan(try cpuSeconds() - before, 0.75, "unchanged appearance must not invalidate the image cache and consume a core")
    }

    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    private func document() -> MenuDocument {
        MenuDocument(rows: [
            MenuRowData(id: 1, kind: .item, title: "策略", titleColor: .attention,
                        image: Data([0, 1, 127, 255]), imageIsTemplate: true,
                        enabled: false, checked: true, actionable: true,
                        column: .init(name: "默认策略", detail: "42 ms", color: .latencyGood,
                                      dimmed: true, reservesArrow: true, width: 320,
                                      badge: "R", rowHeight: 26),
                        accessibilityLabel: "默认策略，42 ms",
                        submenu: [
                            MenuRowData(id: 2, kind: .sectionHeader, title: "节点"),
                            MenuRowData(id: 3, kind: .separator, title: ""),
                            MenuRowData(id: 4, kind: .latencyTest, title: "测试延迟",
                                        actionable: true, test: .init(testing: true, failed: false)),
                        ], submenuMinimumWidth: 280),
            MenuRowData(id: 5, kind: .item, title: "退出"),
        ], minimumWidth: 360)
    }

    func testMenuDocumentJSONRoundTrip() throws {
        let original = document()
        XCTAssertEqual(try roundTrip(original), original)
        let empty = MenuDocument(rows: [], minimumWidth: 0)
        XCTAssertEqual(try roundTrip(empty), empty)
    }

    func testAppToHelperJSONRoundTrip() throws {
        let label = StatusLabel(visible: true, displayMode: "iconAndSpeed", fontSize: 11,
                                upload: "12 KB/s", download: "3 MB/s", modeMark: "R",
                                showsMode: true, dimmed: true, failed: true,
                                accessibilityLabel: "规则模式，上传 12 KB/s")
        guard case .label(let decodedLabel) = try roundTrip(AppToHelper.label(label)) else {
            return XCTFail("Expected a label message")
        }
        XCTAssertEqual(decodedLabel, label)
        let original = document()
        guard case .update(let decodedDocument) = try roundTrip(AppToHelper.update(original)) else {
            return XCTFail("Expected a menu update")
        }
        XCTAssertEqual(decodedDocument, original)
    }

    func testHelperToAppJSONRoundTrip() throws {
        for message in [HelperToApp.hello, .menuWillOpen, .perform(42), .menuDidClose] {
            let decoded = try roundTrip(message)
            switch (message, decoded) {
            case (.hello, .hello), (.menuWillOpen, .menuWillOpen), (.menuDidClose, .menuDidClose):
                break
            case (.perform(let expected), .perform(let actual)):
                XCTAssertEqual(actual, expected)
            default:
                XCTFail("Message case changed during JSON round trip")
            }
        }
    }

    func testSameShapeComparesIDsKindsAndNestingRatherThanValues() throws {
        let original = document()
        var values = original
        values.minimumWidth = 500
        values.rows[0].title = "另一个策略"
        values.rows[0].titleColor = .secondary
        values.rows[0].enabled = true
        values.rows[0].checked = false
        values.rows[0].image = nil
        values.rows[0].column = nil
        values.rows[0].submenuMinimumWidth = 400
        values.rows[0].submenu?[2].test = .init(testing: false, failed: true)
        XCTAssertTrue(original.sameShape(as: values))
        XCTAssertTrue(values.sameShape(as: original))

        var changed = original
        changed.rows.removeLast()
        XCTAssertFalse(original.sameShape(as: changed))
        changed = original
        changed.rows[0].submenu?.removeLast()
        XCTAssertFalse(original.sameShape(as: changed))
        changed = original
        changed.rows[0].submenu?[0].kind = .item
        XCTAssertFalse(original.sameShape(as: changed))
        changed = original
        changed.rows[0].id = 99
        XCTAssertFalse(original.sameShape(as: changed))
        changed = original
        changed.rows[0].submenu?[0].id = 99
        XCTAssertFalse(original.sameShape(as: changed))
        changed = original
        let children = try XCTUnwrap(changed.rows[0].submenu)
        changed.rows[0].submenu = nil
        changed.rows[1].submenu = children
        XCTAssertFalse(original.sameShape(as: changed), "Moving children changes their nesting")
        changed = original
        changed.rows[1].submenu = []
        XCTAssertFalse(original.sameShape(as: changed), "An empty submenu differs from no submenu")
        changed = original
        changed.rows.swapAt(0, 1)
        XCTAssertFalse(original.sameShape(as: changed))
    }

    @MainActor func testSerializerPreservesMenuFieldsStableIDsAndActions() throws {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.minimumWidth = 360
        var actionCalls = 0
        let action = MenuBarAction(title: "显示主窗口", key: "m") { actionCalls += 1 }
        action.image = try XCTUnwrap(NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil))
        action.image?.isTemplate = true
        action.state = .on
        menu.addItem(action)
        // The app draws shortcuts in the shared trailing column.
        MenuBarStatusItem.alignRightColumn(of: menu, [])

        let info = NSMenuItem(title: "暂无活动连接", action: nil, keyEquivalent: "")
        info.isEnabled = false
        menu.addItem(info)
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "策略组"))

        let columnItem = NSMenuItem(title: "默认策略", action: nil, keyEquivalent: "")
        let columnView = MenuColumnView(item: columnItem, name: "默认策略", detail: "42 ms",
                                        color: MenuPalette.latencyGood, dimmed: true,
                                        reservesArrow: true, width: 360, badge: .rule, rowHeight: 26)
        columnItem.view = columnView
        columnItem.setAccessibilityLabel("默认策略，42 ms")
        menu.addItem(columnItem)

        let warning = NSMenuItem(title: "测试失败", action: nil, keyEquivalent: "")
        warning.attributedTitle = NSAttributedString(string: "测试失败", attributes: [
            .foregroundColor: MenuPalette.attention,
        ])
        menu.addItem(warning)

        let parent = NSMenuItem(title: "节点", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "节点")
        submenu.autoenablesItems = false
        submenu.minimumWidth = 280
        var testing = false
        var failed = true
        var testCalls = 0
        let testView = MenuLatencyTestView(isTesting: { testing }, failure: { failed }) {
            testCalls += 1
            testing = true
            failed = false
        }
        let testItem = NSMenuItem(title: "测试延迟", action: nil, keyEquivalent: "")
        testItem.view = testView
        submenu.addItem(testItem)
        parent.submenu = submenu
        menu.addItem(parent)
        // A sibling after the submenu verifies depth-first numbering resumes at the root.
        menu.addItem(NSMenuItem(title: "菜单结束", action: nil, keyEquivalent: ""))

        var serializer = MenuSerializer()
        let first = serializer.document(menu)
        let second = serializer.document(menu)
        XCTAssertEqual(first, second)
        XCTAssertTrue(first.sameShape(as: second))
        XCTAssertEqual(first.minimumWidth, 360)
        let rows = flatten(first.rows)
        XCTAssertEqual(rows.map(\.id), Array(1...9))
        XCTAssertEqual(rows.map(\.kind), [.item, .item, .separator, .sectionHeader,
                                          .item, .item, .item, .latencyTest, .item])
        XCTAssertEqual(rows.map(\.title), ["显示主窗口", "暂无活动连接", "", "策略组",
                                           "默认策略", "测试失败", "节点", "测试延迟", "菜单结束"])
        XCTAssertTrue(rows[0].enabled)
        XCTAssertTrue(rows[0].checked)
        XCTAssertTrue(rows[0].actionable)
        XCTAssertEqual(rows[0].column?.detail, "⌘M")
        XCTAssertEqual(rows[0].column?.color, .secondary)
        XCTAssertTrue(rows[0].imageIsTemplate)
        let png = try XCTUnwrap(rows[0].image)
        XCTAssertEqual(Array(png.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
        XCTAssertNotNil(NSImage(data: png))
        XCTAssertFalse(rows[1].enabled)
        XCTAssertFalse(rows[1].actionable)
        XCTAssertNil(rows[1].column)
        XCTAssertEqual(rows[4].column, .init(name: columnView.name, detail: "42 ms", color: .latencyGood,
                                             dimmed: true, reservesArrow: true, width: 360,
                                             badge: "R", rowHeight: 26))
        XCTAssertEqual(rows[4].accessibilityLabel, "默认策略，42 ms")
        // attention is an alias of reject in MenuPalette; either resolves to the same ink.
        XCTAssertEqual(rows[5].titleColor, .reject)
        XCTAssertEqual(rows[6].submenuMinimumWidth, 280)
        XCTAssertEqual(rows[6].submenu?.map(\.id), [8])
        XCTAssertEqual(rows[7].test, .init(testing: false, failed: true))
        XCTAssertTrue(rows[7].enabled)
        XCTAssertTrue(rows[7].actionable)
        XCTAssertEqual(Set(serializer.actions.keys), Set([1, 8]))
        XCTAssertEqual(actionCalls, 0)
        XCTAssertEqual(testCalls, 0)
        try XCTUnwrap(serializer.actions[1])()
        try XCTUnwrap(serializer.actions[8])()
        XCTAssertEqual(actionCalls, 1)
        XCTAssertEqual(testCalls, 1)

        let updated = serializer.document(menu)
        XCTAssertTrue(first.sameShape(as: updated))
        XCTAssertEqual(flatten(updated.rows).map(\.id), rows.map(\.id))
        XCTAssertEqual(flatten(updated.rows)[7].test, .init(testing: true, failed: false))
        try XCTUnwrap(serializer.actions[8])()
        XCTAssertEqual(testCalls, 1, "A running latency test must not run twice")
        _ = serializer.document(NSMenu())
        XCTAssertTrue(serializer.actions.isEmpty, "A new document must discard stale callbacks")
    }

    @MainActor func testLocalPortRequestReplyAndInvalidation() throws {
        let name = "dev.sluice.tests.menubar.\(UUID().uuidString)"
        let request = Data("菜单请求".utf8)
        let reply = Data("菜单回复".utf8)
        var received: [Data] = []
        XCTAssertFalse(MenuBridgePort.exists(name))
        let local = MenuBridgePort(name: name) { data in
            XCTAssertTrue(Thread.isMainThread)
            received.append(data)
            return reply
        }
        // Codex's seatbelt can deny Mach bootstrap registration. Keep this an
        // assertion on ordinary hosts, where a failed local port is a regression.
        if local == nil && ProcessInfo.processInfo.environment["CODEX_SANDBOX"] == "seatbelt" {
            throw XCTSkip("The seatbelt sandbox does not permit local Mach port registration")
        }
        let port = try XCTUnwrap(local)
        defer { port.invalidate() }
        XCTAssertTrue(MenuBridgePort.exists(name))
        let delivery = try XCTUnwrap(MenuBridgePort.send(request, to: name, waitsForReply: true, timeout: 2))
        XCTAssertEqual(try XCTUnwrap(delivery), reply)
        XCTAssertEqual(received, [request])
        port.invalidate()
        XCTAssertFalse(MenuBridgePort.exists(name))
    }

    private func flatten(_ rows: [MenuRowData]) -> [MenuRowData] {
        rows.flatMap { [$0] + flatten($0.submenu ?? []) }
    }
}
