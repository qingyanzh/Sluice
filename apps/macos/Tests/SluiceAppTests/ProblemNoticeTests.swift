import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

final class ProblemNoticeTests: XCTestCase {
    private let restoreFailed = AppNotice(code: .networkRestoreFailed, level: .critical, title: "网络设置尚未恢复")

    @MainActor func testOrdinaryFailuresStayInEventsAndSleepHoldsBackDialogs() throws {
        try withCore { core in
            core.fail("启动增强模式", APIError(message: "no default route", problem: CoreProblem(code: "network.not_ready", raw: "no default route")))
            XCTAssertNil(core.problemNotice, "an ordinary failure is an event, not a dialog")
            XCTAssertEqual(core.events.items.first?.title, "启动增强模式未完成")
            XCTAssertEqual(core.events.items.first?.hint, "网络未就绪，增强模式未启动，系统没有默认路由")
            core.systemWillSleep()
            core.report(restoreFailed)
            XCTAssertNil(core.problemNotice, "never while the Mac sleeps")
            XCTAssertEqual(core.events.items.first?.level, .critical)
            core.systemDidWake()
            try FileManager.default.removeItem(atPath: core.configPath)
            core.start()
            XCTAssertEqual(core.events.items.first?.title, "找不到当前配置文件")
        }
    }

    @MainActor func testRepeatedFailuresOfOneActionMerge() throws {
        try withCore { core in
            let now = Date()
            core.fail("切换代理模式", message: "辅助程序不可用", now: now)
            let first = try XCTUnwrap(core.events.items.first)
            core.fail("切换代理模式", message: "辅助程序不可用", now: now.addingTimeInterval(10))
            XCTAssertEqual(core.events.items.first?.id, first.id)
            XCTAssertEqual(core.events.items.first?.count, 2)
            core.fail("切换代理模式", message: "辅助程序不可用", now: now.addingTimeInterval(75))
            XCTAssertNotEqual(core.events.items.first?.id, first.id, "after a minute it is a new event")
            XCTAssertNil(core.problemNotice)
        }
    }

    @MainActor func testDirectStartFailuresStayInEvents() throws {
        try withCore { core in
            try FileManager.default.removeItem(atPath: core.configPath)
            core.start()
            XCTAssertTrue(core.state.isFailed)
            XCTAssertNil(core.lastActionError)
            XCTAssertEqual(core.events.items.first?.title, "找不到当前配置文件")
            let first = core.events.items.first?.id
            core.start(resetProblemHistory: false)
            core.start()
            XCTAssertNil(core.problemNotice)
            XCTAssertEqual(core.events.items.first?.id, first)
        }
    }

    /// A crashed core is started again by itself: a dialog said "not running" over a window that
    /// ran again seconds later, and kept the app from quitting.
    @MainActor func testAHeldKillSwitchOpensADialogOnlyWhenTheRestartFailed() throws {
        try withCore { core in
            let before = EgressGuardState.shared.killSwitchOn
            defer { EgressGuardState.shared.killSwitchOn = before }
            EgressGuardState.shared.killSwitchOn = true
            core.announceHeldKillSwitch(quietly: true)
            XCTAssertNil(core.problemNotice)
            XCTAssertEqual(core.events.items.first?.title, NoticeCatalog.killSwitchHeld.title)
            core.announceHeldKillSwitch()
            XCTAssertEqual(core.problemNotice?.notice.code, .killSwitchHeld)
            core.withdrawHeldKillSwitch()
            XCTAssertNil(core.problemNotice, "enhanced mode is back")
            XCTAssertFalse(core.events.items.contains { $0.title == NoticeCatalog.killSwitchHeld.title })
        }
    }

    @MainActor func testUnrestoredNetworkOpensOneDialog() throws {
        try withCore { core in
            let error = APIError(message: "switch failed\n恢复未完成：恢复系统代理：x",
                                 problem: CoreProblem(code: "network.restore_failed", raw: "x"))
            core.fail("切换代理模式", error)
            XCTAssertEqual(core.problemNotice?.notice.title, "切换代理模式未完成")
            XCTAssertEqual(core.events.items.first?.level, .critical)
            let first = core.problemNotice?.id
            core.fail("切换代理模式", error)
            XCTAssertEqual(core.problemNotice?.id, first, "the open dialog is kept, not stacked")
        }
    }

    @MainActor func testCoreLogLinesNeverBecomeEvents() throws {
        try withCore { core in
            for line in ["download failed (TLS handshake timed out); using stale cache", "download failed; using stale database cache",
                         "startup cache refresh failed, keeping the current config: x", "proxy listening on 0.0.0.0:6252"] {
                core.appendLog(level: "WARN", message: line)
            }
            XCTAssertTrue(core.events.items.isEmpty, "problems arrive as state from /v1/problems, not from log wording")
            XCTAssertNil(core.problemNotice)
        }
    }

    @MainActor func testNoticeKeepsLongDetailsScrollableAtMinimumSize() async throws {
        var notice = NoticeCatalog.notice(for: CoreProblem(code: "network.restore_failed"))
        notice.raw = String(repeating: "network diagnostic detail ", count: 100)
        let view = ProblemNoticeView(notice: ProblemNotice(id: UUID(), notice: notice), dismiss: {}, showLogs: {})
        let host = NSHostingController(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 460),
                            styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = host.view
        for size in [NSSize(width: 460, height: 360), NSSize(width: 760, height: 600)] {
            panel.setContentSize(size)
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.view.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.sizeThatFits(in: size).width, size.width)
            XCTAssertLessThanOrEqual(host.sizeThatFits(in: size).height, size.height)
        }
        if let path = ProcessInfo.processInfo.environment["SLUICE_NOTICE_PREVIEW"] {
            panel.setContentSize(NSSize(width: 600, height: 460))
            panel.orderFront(nil)
            try await Task.sleep(for: .milliseconds(150))
            host.view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
            host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
        }
    }

    @MainActor private func withCore(_ body: (Core) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let config = root.appendingPathComponent("test.conf")
        try "[General]\napi-listen = 127.0.0.1:6170\n".write(to: config, atomically: true, encoding: .utf8)
        defaults.set(config.path, forKey: "configPath")
        try body(Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false))
    }
}
