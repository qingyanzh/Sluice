import AppKit
import SluiceMenuKit
import XCTest
@testable import SluiceApp

final class MenuBarBridgeTests: XCTestCase {
    @MainActor private final class HandoffOwner: MenuBarBridgeOwner {
        let fallback = MenuBarFallback()
        let menu = NSMenu()
        weak var bridge: MenuBarBridge?
        var changes: [Bool] = []
        var prefetches = 0
        let label = StatusLabel(visible: true, displayMode: "iconAndSpeed", fontSize: 9,
                                upload: "0 KB/s", download: "0 KB/s", modeMark: "R", showsMode: true,
                                dimmed: false, failed: false, accessibilityLabel: "Sluice handoff test")

        func refresh() {
            fallback.update(enabled: true, helperConnected: bridge?.connected == true,
                            menu: menu, length: 22, appearanceChanged: {})
        }
        func helperConnectionChanged() {
            changes.append(bridge?.connected == true)
            refresh()
            bridge?.send(label)
        }
        func helperMenuWillOpen() -> MenuDocument? { MenuDocument(rows: [], minimumWidth: 320) }
        func helperPerform(_ id: Int, generation: UUID) {}
        func helperMenuDidClose() {}
        func prefetchSoon() { prefetches += 1 }
    }

    @MainActor func testHelperEndpointRecoversWithoutHelloAndRemovesFallbackItem() throws {
        guard MenuPeerIdentity.isBundled else {
            throw XCTSkip("Authenticated menu IPC requires a packaged app")
        }
        let owner = HandoffOwner()
        var launches = 0
        let bridge = try XCTUnwrap(MenuBarBridge(owner: owner, helper: FileManager.default.temporaryDirectory,
                                                launchApplication: { _ in launches += 1 }))
        owner.bridge = bridge
        owner.refresh()
        let original = try XCTUnwrap(owner.fallback.item)
        XCTAssertFalse(bridge.connected)
        XCTAssertEqual(launches, 1)

        let name = MenuBridgeNames.helper(appPID: ProcessInfo.processInfo.processIdentifier)
        var labels: [StatusLabel] = []
        func endpoint() throws -> MenuBridgePort {
            try XCTUnwrap(MenuBridgePort(name: name) { data in
                if let message = try? JSONDecoder().decode(AppToHelper.self, from: data), case .label(let label) = message {
                    labels.append(label)
                }
                return nil
            })
        }
        func awaitLabels(_ count: Int) {
            let deadline = Date().addingTimeInterval(2)
            while labels.count < count && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertEqual(labels.count, count)
        }
        let first = try endpoint()
        defer { first.invalidate() }
        // No hello: a missed handshake must still hand ownership to the helper.
        bridge.checkHelper()
        let deadline = Date().addingTimeInterval(2)
        while !bridge.connected && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(bridge.connected)
        XCTAssertNil(owner.fallback.item, "The original status item must be removed, not merely hidden")
        awaitLabels(1)
        bridge.checkHelper()
        XCTAssertEqual(owner.changes, [true])
        XCTAssertEqual(launches, 1, "An existing helper must not be launched again")

        first.invalidate()
        bridge.checkHelper()
        let disconnectedDeadline = Date().addingTimeInterval(2)
        while bridge.connected && Date() < disconnectedDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertFalse(bridge.connected)
        let restored = try XCTUnwrap(owner.fallback.item)
        XCTAssertFalse(restored === original)
        XCTAssertTrue(restored.menu === owner.menu, "The same menu must remain available across handoffs")

        let second = try endpoint()
        defer { second.invalidate() }
        bridge.checkHelper()
        let reconnectedDeadline = Date().addingTimeInterval(2)
        while !bridge.connected && Date() < reconnectedDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(bridge.connected)
        XCTAssertNil(owner.fallback.item)
        awaitLabels(2)
        XCTAssertEqual(labels, [owner.label, owner.label], "Reconnect must resend even an unchanged label")
        XCTAssertEqual(owner.changes, [true, false, true])
        XCTAssertEqual(owner.prefetches, 2)

        let hello = try JSONEncoder().encode(HelperToApp.hello)
        XCTAssertNotNil(MenuBridgePort.send(hello, to: MenuBridgeNames.app(pid: ProcessInfo.processInfo.processIdentifier)) as Any?)
        let helloDeadline = Date().addingTimeInterval(2)
        while owner.changes.count < 4 && Date() < helloDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        awaitLabels(3)
        XCTAssertNil(owner.fallback.item, "Repeated hello must not recreate the app's icon")
    }

    @MainActor func testHelperAndDisabledVisibilityNeverAllocateFallbackItems() {
        let fallback = MenuBarFallback()
        let menu = NSMenu()
        for length: CGFloat in [22, 72, 54] {
            fallback.update(enabled: true, helperConnected: true, menu: menu, length: length, appearanceChanged: {})
            XCTAssertNil(fallback.item, "Display-mode changes must not recreate the original icon")
        }
        fallback.update(enabled: true, helperConnected: false, menu: menu, length: 22, appearanceChanged: {})
        XCTAssertNotNil(fallback.item)
        fallback.update(enabled: false, helperConnected: false, menu: menu, length: 22, appearanceChanged: {})
        XCTAssertNil(fallback.item)
    }

    @MainActor func testHelperAppearanceNotificationsDoNotStartARedrawLoop() throws {
        guard ProcessInfo.processInfo.environment["SLUICE_E2E_MENUBAR_HELPER"] == "1" else { throw XCTSkip("Explicit opt-in required to launch the menu helper") }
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
                        column: .init(name: "默认策略", detail: "42 ms", color: .secondary,
                                      tint: MenuTint(light: [0, 0, 0, 1], dark: [1, 1, 1, 1])),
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
        guard case .ping = try roundTrip(AppToHelper.ping) else { return XCTFail("Expected ping") }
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
        for message in [HelperToApp.hello, .menuWillOpen, .perform(42, generation: UUID()), .menuDidClose] {
            let decoded = try roundTrip(message)
            switch (message, decoded) {
            case (.hello, .hello), (.menuWillOpen, .menuWillOpen), (.menuDidClose, .menuDidClose):
                break
            case (.perform(let expected, let generation), .perform(let actual, let decodedGeneration)):
                XCTAssertEqual(generation, decodedGeneration)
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
        values.rows[0].submenuMinimumWidth = 400
        values.rows[0].submenu?[2].test = .init(testing: false, failed: true)
        XCTAssertTrue(original.sameShape(as: values))
        XCTAssertTrue(values.sameShape(as: original))

        var changed = original
        changed.rows[0].column = nil
        XCTAssertFalse(original.sameShape(as: changed), "A removed column requires rebuilding the item view")
        changed = original
        changed.rows[0].titleColor = nil
        XCTAssertFalse(original.sameShape(as: changed), "Removing an attributed title requires a new renderer")
        changed = original
        changed.rows[0].actionable = false
        XCTAssertFalse(original.sameShape(as: changed), "The native action is assigned when the item is built")
        changed = original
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

    /// Serializing the menu for the helper must not "open" it: asking a system item for its
    /// accessibility label goes through AppKit's legacy path, which runs the menu's delegate
    /// (`menuNeedsUpdate`, `menuDidClose`), rebuilt the rows under the helper's open menu every
    /// second and broke its keyboard navigation (macOS 27, found in the VM on 2026-12-07).
    @MainActor func testSerializingDoesNotRunTheMenuDelegate() throws {
        final class Watcher: NSObject, NSMenuDelegate {
            var calls = 0
            func menuNeedsUpdate(_ menu: NSMenu) { calls += 1 }
            func menuWillOpen(_ menu: NSMenu) { calls += 1 }
            func menuDidClose(_ menu: NSMenu) { calls += 1 }
        }
        let watcher = Watcher()
        let menu = NSMenu()
        menu.delegate = watcher
        menu.addItem(MenuBarAction(title: "打开面板", keyEquivalent: "r", modifiers: [.command, .option]) {})
        menu.addItem(.sectionHeader(title: "策略组"))
        let parent = NSMenuItem(title: "功能", action: nil, keyEquivalent: "")
        parent.submenu = NSMenu(title: "功能")
        parent.submenu?.addItem(MenuBarAction(title: "日志") {})
        menu.addItem(parent)
        var serializer = MenuSerializer()
        let document = serializer.document(menu)
        XCTAssertEqual(watcher.calls, 0, "serializing ran the menu's delegate")
        XCTAssertNil(document.rows[0].accessibilityLabel, "a system item's label is the system's")
    }

    /// The helper rebuilds the same row type from the same values (12.5: A1, B1, C1, E1, G2).
    @MainActor func testRowValuesBadgesAndImagesTravelToTheHelper() throws {
        let menu = NSMenu()
        let group = MenuRowItem(title: "Proxy", action: nil, keyEquivalent: "")
        group.rowBadge = .text("自动选择")
        group.submenu = NSMenu(title: "Proxy")
        let node = MenuBarAction(title: "香港 01") {}
        node.rowBadge = .text("120 ms")
        group.submenu?.addItem(node)
        let subscriptions = MenuRowItem(title: "订阅", action: nil, keyEquivalent: "")
        subscriptions.rowBadge = .newItems(2)
        let process = MenuBarAction(title: "Safari") {}
        process.image = NSImage(size: NSSize(width: 16, height: 16))
        process.showsImageAlways = true
        process.rowBadge = .text("↓ 1.2 MB/s")
        for item in [group, subscriptions, process] { menu.addItem(item) }
        var serializer = MenuSerializer()
        let rows = flatten(serializer.document(menu).rows)
        XCTAssertEqual(rows.map(\.title), ["Proxy", "香港 01", "订阅", "Safari"], "the name, without the value")
        XCTAssertEqual(rows[0].badge, .text("自动选择"))
        XCTAssertEqual(rows[1].badge, .text("120 ms"))
        XCTAssertEqual(rows[2].badge, .newItems(2))
        XCTAssertEqual(rows[3].badge, .text("↓ 1.2 MB/s"))
        XCTAssertTrue(rows[3].showsImageAlways)
        XCTAssertNotNil(rows[3].image)
        XCTAssertNil(rows[0].titleColor, "a value's colour is the system's, not a title colour")
        let decoded = try JSONDecoder().decode(MenuDocument.self, from: JSONEncoder().encode(serializer.document(menu)))
        XCTAssertEqual(flatten(decoded.rows).map(\.badge), rows.map(\.badge))
    }

    @MainActor func testSerializerPreservesMenuFieldsStableIDsAndActions() throws {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.minimumWidth = 360
        var actionCalls = 0
        let action = MenuBarAction(title: "打开面板", keyEquivalent: "r", modifiers: [.command, .option]) { actionCalls += 1 }
        action.symbolName = "rectangle.split.3x1"
        action.state = .on
        menu.addItem(action)
        // A command row stays a system item: AppKit draws its shortcut.
        XCTAssertNil(action.view)

        let info = NSMenuItem(title: "暂无活动连接", action: nil, keyEquivalent: "")
        info.isEnabled = false
        menu.addItem(info)
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "策略组"))

        let columnItem = NSMenuItem(title: "默认策略", action: nil, keyEquivalent: "")
        // A verdict colour (the network reading) travels resolved in both appearances.
        let verdict = NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .white : .black }
        let columnView = MenuColumnView(item: columnItem, name: "默认策略", detail: "42 ms", color: verdict)
        columnItem.view = columnView
        // A bitmap (a process's app icon) still travels as PNG.
        columnItem.image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in NSColor.red.setFill(); rect.fill(); return true }
        columnItem.setAccessibilityLabel("默认策略，42 ms")
        menu.addItem(columnItem)

        let warning = NSMenuItem(title: "测试失败", action: nil, keyEquivalent: "")
        warning.attributedTitle = NSAttributedString(string: "测试失败", attributes: [
            .foregroundColor: MenuPalette.attention,
        ])
        menu.addItem(warning)
        // A verdict colour is the app's (`Verdict.color`): sent resolved in both appearances.
        let failure = NSMenuItem(title: "更新失败", action: nil, keyEquivalent: "")
        failure.attributedTitle = NSAttributedString(string: "更新失败", attributes: [.foregroundColor: verdict])
        menu.addItem(failure)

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
        XCTAssertEqual(rows.map(\.id), Array(1...10))
        XCTAssertEqual(rows.map(\.kind), [.item, .item, .separator, .sectionHeader,
                                          .item, .item, .item, .item, .latencyTest, .item])
        XCTAssertEqual(rows.map(\.title), ["打开面板", "暂无活动连接", "", "策略组",
                                           "默认策略", "测试失败", "更新失败", "节点", "测试延迟", "菜单结束"])
        XCTAssertTrue(rows[0].enabled)
        XCTAssertTrue(rows[0].checked)
        XCTAssertTrue(rows[0].actionable)
        XCTAssertNil(rows[0].column)
        XCTAssertEqual(rows[0].keyEquivalent, "r")
        XCTAssertEqual(NSEvent.ModifierFlags(rawValue: rows[0].keyModifiers), [.command, .option])
        XCTAssertEqual(rows[1].keyEquivalent, "")
        XCTAssertEqual(rows[1].keyModifiers, 0)
        // A symbol travels by name: AppKit in the helper decides about it as in the app (macOS 27
        // hides symbol images in menus, not bitmaps).
        XCTAssertEqual(rows[0].symbol, "rectangle.split.3x1")
        XCTAssertNil(rows[0].image)
        XCTAssertNil(rows[4].symbol)
        let png = try XCTUnwrap(rows[4].image)
        XCTAssertEqual(Array(png.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
        XCTAssertNotNil(NSImage(data: png))
        XCTAssertFalse(rows[1].enabled)
        XCTAssertFalse(rows[1].actionable)
        XCTAssertNil(rows[1].column)
        XCTAssertEqual(rows[4].column, .init(name: columnView.name, detail: "42 ms", color: .secondary,
                                             tint: MenuTint(light: [0, 0, 0, 1], dark: [1, 1, 1, 1])))
        XCTAssertEqual(rows[4].accessibilityLabel, "默认策略，42 ms")
        // attention is an alias of reject in MenuPalette; either resolves to the same ink.
        XCTAssertEqual(rows[5].titleColor, .reject)
        XCTAssertNil(rows[6].titleColor)
        XCTAssertEqual(rows[6].titleTint, MenuTint(light: [0, 0, 0, 1], dark: [1, 1, 1, 1]))
        XCTAssertEqual(rows[7].submenuMinimumWidth, 280)
        XCTAssertEqual(rows[7].submenu?.map(\.id), [9])
        XCTAssertEqual(rows[8].test, .init(testing: false, failed: true))
        XCTAssertTrue(rows[8].enabled)
        XCTAssertTrue(rows[8].actionable)
        XCTAssertEqual(Set(serializer.actions.keys), Set([1, 9]))
        XCTAssertEqual(actionCalls, 0)
        XCTAssertEqual(testCalls, 0)
        try XCTUnwrap(serializer.actions[1])()
        try XCTUnwrap(serializer.actions[9])()
        XCTAssertEqual(actionCalls, 1)
        XCTAssertEqual(testCalls, 1)

        let updated = serializer.document(menu)
        XCTAssertTrue(first.sameShape(as: updated))
        XCTAssertEqual(flatten(updated.rows).map(\.id), rows.map(\.id))
        XCTAssertEqual(flatten(updated.rows)[8].test, .init(testing: true, failed: false))
        try XCTUnwrap(serializer.actions[9])()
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
        // Outside Sluice.app (tests, `swift run`) no peer can prove it is ours, so every
        // request is refused; the app then draws its own status item.
        guard MenuPeerIdentity.isBundled else {
            XCTAssertNil(MenuBridgePort.send(request, to: name, waitsForReply: true, timeout: 2) ?? nil)
            XCTAssertTrue(received.isEmpty, "an unproven sender is never handled")
            return
        }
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
