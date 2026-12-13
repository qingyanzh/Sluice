import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

@MainActor final class AppEventsTests: XCTestCase {
    private func note(_ code: NoticeCode, _ title: String, level: AppEventLevel = .warning, subject: String? = nil) -> AppNotice {
        AppNotice(code: code, subject: subject ?? title, level: level, title: title)
    }

    func testHistoryMergesRepeatsTracksUnreadAndCapsMemory() {
        let events = AppEvents()
        let now = Date()
        var invoked = false
        let id = events.post(note(.networkOffline, "网络未就绪", subject: "net"), action: .init(title: "重试") { invoked = true }, now: now)
        events.markRead()
        XCTAssertEqual(events.unreadCount, 0)
        events.post(note(.networkOffline, "网络未就绪", level: .error, subject: "net"), now: now.addingTimeInterval(5))
        XCTAssertEqual(events.items.count, 1)
        XCTAssertEqual(events.items.first?.id, id)
        XCTAssertEqual(events.items.first?.count, 2)
        XCTAssertEqual(events.unreadCount, 1)
        XCTAssertFalse(invoked)
        events.items.first.flatMap(events.action(of:))?.perform()
        XCTAssertTrue(invoked)
        for i in 0..<120 { events.post(note(.coreStarted, "事件 \(i)", level: .status), now: now.addingTimeInterval(10)) }
        XCTAssertEqual(events.items.count, 100)
        XCTAssertEqual(events.items.first?.title, "事件 119")
        events.clear()
        XCTAssertEqual(events.unreadCount, 0)
        XCTAssertTrue(events.items.isEmpty)
    }

    /// The core's problems are state: one event each however often they are reported, worded
    /// by the catalog, and marked recovered (not removed, not unread) when they end.
    func testCoreProblemsSyncAsOneEventEachAndAreMarkedRecovered() {
        let events = AppEvents()
        var asked: [NoticeAction] = []
        events.perform = { asked.append($0) }
        let a = CoreProblem(code: "fetch.no_nodes", subject: .init(kind: "subscription", name: "测试"), cacheAt: 1_795_679_602, raw: "x", sinceMs: 1_795_700_000_000)
        let b = CoreProblem(code: "group.empty", subject: .init(kind: "group", name: "流媒体"))
        for _ in 0..<5 { events.sync(problems: [a, b]) }
        XCTAssertEqual(events.items.count, 2, "repeated reports are one event each")
        XCTAssertEqual(Set(events.items.map(\.count)), [1])
        let subscription = try! XCTUnwrap(events.items.first { $0.notice.code == .fetchNoNodes })
        XCTAssertEqual(subscription.title, "订阅「测试」未返回可用节点")
        events.action(of: subscription)?.perform()
        XCTAssertEqual(asked, [.editSubscription("测试")])
        events.markRead()
        events.sync(problems: [b])
        let recovered = try! XCTUnwrap(events.items.first { $0.notice.code == .fetchNoNodes })
        XCTAssertNotNil(recovered.resolvedAt)
        XCTAssertEqual(recovered.level, .status)
        XCTAssertNil(events.action(of: recovered), "nothing left to fix")
        XCTAssertEqual(events.unreadCount, 0)
        events.sync(problems: [a, b])
        XCTAssertEqual(events.items.filter { $0.notice.code == .fetchNoNodes }.count, 2, "a new occurrence is a new event")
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
        events.post(note(.networkOffline, "较早"), now: now)
        events.post(note(.coreExited, "更早", level: .error), now: now.addingTimeInterval(-300))
        events.post(note(.updateReady, "最新", level: .info), now: now.addingTimeInterval(5))
        let items = NoticeStrip.items(core: core, events: events)
        XCTAssertEqual(items.map(\.title), ["最新", "较早", "更早"])
        // The strip turns through every item, so no single one holds it.
        XCTAssertEqual((0..<4).compactMap { NoticeStrip.shown(items, turn: $0)?.title }, ["最新", "较早", "更早", "最新"])
        XCTAssertNil(NoticeStrip.shown([], turn: 3))
    }

    func testEventPopoverRemainsCompactWithLongDetails() async throws {
        let events = AppEvents()
        events.post(NoticeCatalog.proxyListening(http: "127.0.0.1:6252", socks: nil))
        events.post(NoticeCatalog.updateAvailable("0.2.3", notes: nil))
        events.post(NoticeCatalog.notice(for: CoreProblem(code: "tun.conflict", other: "utun6",
                                                          raw: String(repeating: "198.18.0.1 is already used by utun6\n", count: 80))))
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
        // Two windows, two bells: the list opens in the window whose bell was clicked only.
        events.toggleList(in: "panel", now: Date().addingTimeInterval(2))
        XCTAssertTrue(events.listShown(in: "panel"))
        XCTAssertFalse(events.listShown(in: MainWindowToolbar.id), "the other window's bell stays closed")
        events.toggleList(in: MainWindowToolbar.id)
        XCTAssertTrue(events.listShown(in: MainWindowToolbar.id), "clicking the other bell moves the list there")
        XCTAssertFalse(events.listShown(in: "panel"))
    }
}

extension AppEventsTests {
    @MainActor func testEventsAreJournalled() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = EventJournal(url: folder.appendingPathComponent("events.log"), limit: 200)
        let events = AppEvents(journal: journal)
        events.post(NoticeCatalog.coreAttached)
        let problem = CoreProblem(code: "config.line", raw: "line 3")
        events.sync(problems: [problem])
        events.sync(problems: [])
        let text = try String(contentsOf: journal.url, encoding: .utf8)
        XCTAssertTrue(text.contains("[resolved]"))
        XCTAssertTrue(text.contains("key=core."))
        for _ in 0..<4 { events.post(NoticeCatalog.coreAttached, now: Date().addingTimeInterval(120)) }
        events.post(NoticeCatalog.coreMissing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("events.1.log").path))
    }

    /// Tab walks the event list in reading order (VM round 16: the first Tab landed on the first
    /// ×; 全部清除 and 详情 were never reached): 全部清除, the standing conditions, each event's
    /// 详情, action and ×, then 查看日志.
    func testTabFollowsReadingOrder() {
        let (a, b) = (UUID(), UUID())
        let order = AppEventsView.readingOrder(clearAll: true, standing: ["network-health"],
                                               events: [(a, true, true, true), (b, false, true, true)])
        XCTAssertEqual(order, [.clearAll, .standing("network-health"), .detail(a), .action(a), .close(a), .action(b), .close(b), .logs])
        XCTAssertEqual(AppEventsView.readingOrder(clearAll: false, standing: [], events: []), [.logs])
        XCTAssertEqual(AppEventsView.Stop.close(b).event, b, "a focused × scrolls its event into view")
        XCTAssertNil(AppEventsView.Stop.logs.event)
    }
}
