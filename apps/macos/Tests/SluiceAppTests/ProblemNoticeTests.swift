import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

final class ProblemNoticeTests: XCTestCase {
    @MainActor func testSleepAndOrdinaryFailuresRemainInEvents() throws {
        try withCore { core in
            core.reportProblem("no default route; are you online?")
            XCTAssertNil(core.problemNotice)
            XCTAssertEqual(core.events.items.first?.title, "网络尚未就绪，增强模式无法启动")
            core.systemWillSleep()
            XCTAssertNil(core.problemNotice)
            core.reportProblem("network is unreachable", now: Date().addingTimeInterval(120))
            XCTAssertNil(core.problemNotice)
            core.systemDidWake()
            core.reportProblem("no default route; are you online?", now: Date().addingTimeInterval(600))
            XCTAssertNil(core.problemNotice, "Slow wake recovery must not expire after ten seconds")
            try FileManager.default.removeItem(atPath: core.configPath)
            core.start()
            XCTAssertEqual(core.events.items.first?.title, "找不到当前配置文件")
        }
    }

    func testStartupReasonsSurviveChineseWrappers() {
        for prefix in ["", "增强模式启动失败：", "代理模式没有切换：", "启动失败：\n"] {
            let raw = prefix + "error: no default route; are you online?"
            let error = FriendlyError.explain(raw)
            XCTAssertEqual(error.headline, "网络尚未就绪，增强模式无法启动")
            XCTAssertTrue(error.hint?.contains("IP 地址") == true)
            XCTAssertEqual(error.detail, raw)
        }
    }

    func testDownloadDNSAndTunConflictsHaveDifferentRecoverySteps() {
        let cases: [(String, String, String)] = [
            ("download failed after 3 attempt(s): TLS handshake with download server timed out", "订阅或规则下载超时", "已有可用配置"),
            ("resolve download server: failed to lookup address information", "无法解析服务器地址", "DNS"),
            ("198.18.0.1 is already used by utun6, probably another proxy app's TUN", "增强模式与其他代理的虚拟网卡冲突", "VPN 软件"),
            ("兼容辅助程序安装未完成或仍不可用", "代理辅助程序尚不可用", "登录项与扩展"),
            ("端口 6252 已被 Example(123) 占用", "端口已被其他程序占用", "监听端口"),
            ("Config file not found: /tmp/missing.conf", "找不到当前配置文件", "重新选择"),
            ("error: line 7: unknown policy Missing", "配置第 7 行有误", "策略组"),
            ("内核启动超时，系统代理未开启", "内核未能及时就绪", "第一条")
        ]
        for (raw, title, remedy) in cases {
            let error = FriendlyError.explain(raw)
            XCTAssertEqual(error.headline, title, raw)
            XCTAssertTrue(error.hint?.contains(remedy) == true, raw)
            XCTAssertEqual(error.detail, raw)
        }
        let fallback = FriendlyError.explain("https://example.test download failed (TLS handshake timed out); using stale cache")
        XCTAssertEqual(fallback.headline, "远程资源更新失败，已使用缓存")
        XCTAssertTrue(fallback.hint?.contains("内容可能不是最新") == true)
    }

    @MainActor func testOrdinaryFailuresStayInEventsAndMergeWrappedCauses() throws {
        try withCore { core in
            let now = Date()
            core.lastActionError = "增强模式启动失败：no default route; are you online?"
            let first = try XCTUnwrap(core.events.items.first)
            core.lastActionError = "代理模式没有切换：no default route; are you online?"
            XCTAssertEqual(core.events.items.first?.id, first.id)
            XCTAssertTrue(core.events.items.first?.detail?.hasPrefix("代理模式没有切换") == true)
            core.reportProblem("no default route; are you online?", now: now.addingTimeInterval(10))
            XCTAssertEqual(core.events.items.first?.id, first.id)
            core.reportProblem("no default route; are you online?", now: now.addingTimeInterval(75))
            XCTAssertNotEqual(core.events.items.first?.id, first.id)
            core.reportProblem("address already in use", now: now.addingTimeInterval(76))
            XCTAssertEqual(core.events.items.first?.title, "端口已被其他程序占用")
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

    @MainActor func testFailedNetworkRollbackStillNeedsImmediateAttention() throws {
        try withCore { core in
            core.reportProblem("代理模式没有切换：error: line 7: unknown policy Missing\n恢复未完成：系统代理恢复失败")
            XCTAssertEqual(core.problemNotice?.error.headline, "网络设置尚未恢复")
            XCTAssertEqual(core.events.items.first?.level, .critical)
            let first = core.problemNotice?.id
            core.reportProblem("代理模式没有切换：error: line 7: unknown policy Missing\n恢复未完成：系统代理恢复失败")
            XCTAssertEqual(core.problemNotice?.id, first)
            core.systemWillSleep()
            core.reportProblem("恢复未完成：系统代理恢复失败")
            XCTAssertNil(core.problemNotice)
            XCTAssertEqual(core.events.items.first?.level, .critical)
        }
    }

    @MainActor func testBackgroundCacheFailuresStayInLogWithoutInterrupting() throws {
        try withCore { core in
            core.appendLog(level: "INFO", message: "using expired cache for startup; refresh scheduled after readiness")
            XCTAssertNil(core.problemNotice, "Using an old cache is normal startup behavior")
            core.appendLog(level: "WARN", message: "download failed (TLS handshake timed out); using stale cache")
            XCTAssertNil(core.problemNotice, "A failed refresh with a usable cache is self-handled and stays in the log")
            core.appendLog(level: "WARN", message: "download failed; using stale database cache")
            XCTAssertNil(core.problemNotice)
            core.appendLog(level: "WARN", message: "startup cache refresh failed, keeping the current config: unsupported group type")
            XCTAssertNil(core.problemNotice)
        }
    }

    @MainActor func testNoticeKeepsLongDetailsScrollableAtMinimumSize() async throws {
        let error = FriendlyError.explain("增强模式启动失败：error: no default route; are you online?\n" + String(repeating: "network diagnostic detail ", count: 100))
        let view = ProblemNoticeView(notice: ProblemNotice(id: UUID(), error: error), dismiss: {}, showLogs: {})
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
