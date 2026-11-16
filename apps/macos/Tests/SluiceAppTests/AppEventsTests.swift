import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

@MainActor final class AppEventsTests: XCTestCase {
    func testHistoryMergesRecentCausesTracksUnreadAndCapsMemory() {
        let events = AppEvents()
        let now = Date()
        var invoked = false
        let id = events.post(.warning, title: "网络未就绪", action: .init(title: "重试") { invoked = true }, key: "network", now: now)
        events.markRead()
        XCTAssertEqual(events.unreadCount, 0)
        events.post(.error, title: "网络未就绪", detail: "offline", key: "network", now: now.addingTimeInterval(5))
        XCTAssertEqual(events.items.count, 1)
        XCTAssertEqual(events.items.first?.id, id)
        XCTAssertEqual(events.items.first?.count, 2)
        XCTAssertEqual(events.unreadCount, 1)
        XCTAssertNotNil(events.items.first?.action)
        XCTAssertFalse(invoked)
        events.items.first?.action?.perform()
        XCTAssertTrue(invoked)
        for i in 0..<120 { events.post(.status, title: "事件 \(i)", now: now) }
        XCTAssertEqual(events.items.count, 100)
        XCTAssertEqual(events.items.first?.title, "事件 119")
        events.clear()
        XCTAssertEqual(events.unreadCount, 0)
        XCTAssertTrue(events.items.isEmpty)
    }

    func testTheNoticeStripShowsTheNewestMessageFirst() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "NoticeStrip.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = Core(defaults: defaults, profilesDirectory: root, discoverExisting: false)
        let events = AppEvents()
        let now = Date()
        events.post(.warning, title: "较早", key: "a", now: now)
        events.post(.error, title: "更早", key: "b", now: now.addingTimeInterval(-300))
        events.post(.info, title: "最新", key: "c", now: now.addingTimeInterval(5))
        let items = NoticeStrip.items(core: core, events: events)
        XCTAssertEqual(items.map(\.title), ["最新", "较早", "更早"])
        // The strip turns through every item, so no single one holds it.
        XCTAssertEqual((0..<4).compactMap { NoticeStrip.shown(items, turn: $0)?.title }, ["最新", "较早", "更早", "最新"])
        XCTAssertNil(NoticeStrip.shown([], turn: 3))
    }

    func testOnlyUnrestoredNetworkAndUnstoppableCoreAreUrgent() {
        for text in ["恢复原网络设置失败", "代理模式没有切换\n恢复未完成：系统代理", "core did not exit after SIGKILL"] {
            XCTAssertTrue(AppEvents.needsImmediateAttention(text))
        }
        for text in ["network is unreachable", "no default route", "already used by utun6", "需要安装代理辅助程序", "更新检查失败"] {
            XCTAssertFalse(AppEvents.needsImmediateAttention(text))
        }
    }

    func testEventPopoverRemainsCompactWithLongDetails() async throws {
        let events = AppEvents()
        events.post(.status, title: "HTTP 代理服务已启动，监听在 127.0.0.1，端口号 6252。")
        events.post(.info, title: "有新版本 0.2.3 可用")
        events.post(.error, title: "增强模式与其他代理的虚拟网卡冲突",
                    hint: "关闭其他代理的增强模式，等待虚拟网卡释放后重试；也可以使用系统代理。",
                    detail: String(repeating: "198.18.0.1 is already used by utun6\n", count: 80),
                    action: .init(title: "使用系统代理") {})
        let host = NSHostingController(rootView: AppEventsView(events: events, showLogs: {}).background(Color(nsColor: .windowBackgroundColor)))
        let size = host.sizeThatFits(in: NSSize(width: 480, height: 1000))
        XCTAssertEqual(size.width, 480, accuracy: 1)
        XCTAssertLessThanOrEqual(size.height, 460)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = host.view
        panel.setContentSize(size)
        try await Task.sleep(for: .milliseconds(150))
        host.view.layoutSubtreeIfNeeded()
        let fitted = host.sizeThatFits(in: NSSize(width: 480, height: 1000))
        panel.setContentSize(fitted)
        host.view.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(fitted.height, 440)
        XCTAssertEqual(events.unreadCount, 0)
        if let path = ProcessInfo.processInfo.environment["SLUICE_EVENTS_PREVIEW"] {
            let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
            host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
        }
    }
}

@MainActor
final class EventListToggleTests: XCTestCase {
    /// Clicking the strip while the list is open: the system closes the popover first, then the
    /// click arrives. It must not reopen the list.
    func testAClickThatJustClosedTheListDoesNotReopenIt() {
        let events = AppEvents()
        let t0 = Date()
        events.toggleList(now: t0)
        XCTAssertTrue(events.listShown)
        events.listShown = false                      // the popover closed itself on the click
        events.toggleList(now: Date().addingTimeInterval(0.05))
        XCTAssertFalse(events.listShown, "the same click does not reopen it")
        events.toggleList(now: Date().addingTimeInterval(1))
        XCTAssertTrue(events.listShown, "a later click opens it")
        events.toggleList()
        XCTAssertFalse(events.listShown, "and the strip closes it while open")
    }
}
