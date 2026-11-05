import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

final class ProblemNoticeTests: XCTestCase {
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
            ("198.18.0.1 is already used by utun6, probably another proxy app's TUN (Surge, Clash...)", "增强模式与其他代理的虚拟网卡冲突", "Surge"),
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

    @MainActor func testFailurePublishesNoticeAndDeduplicatesWrappedAndRepeatedErrors() throws {
        try withCore { core in
            let now = Date()
            core.lastActionError = "增强模式启动失败：no default route; are you online?"
            let first = try XCTUnwrap(core.problemNotice)
            core.lastActionError = "代理模式没有切换：no default route; are you online?"
            XCTAssertEqual(core.problemNotice?.id, first.id, "A wrapped cause must enrich the existing popup")
            XCTAssertTrue(core.problemNotice?.error.detail?.hasPrefix("代理模式没有切换") == true)
            core.problemNotice = nil
            core.reportProblem("no default route; are you online?", now: now.addingTimeInterval(10))
            XCTAssertNil(core.problemNotice, "Repeated background recovery must not keep reopening the window")
            core.reportProblem("no default route; are you online?", now: now.addingTimeInterval(61))
            XCTAssertNotNil(core.problemNotice)
            XCTAssertNotEqual(core.problemNotice?.id, first.id)
            core.problemNotice = nil
            core.reportProblem("address already in use", now: now.addingTimeInterval(62))
            XCTAssertEqual(core.problemNotice?.error.headline, "端口已被其他程序占用")
        }
    }

    @MainActor func testDirectStartFailurePublishesNoticeWithoutAnActionError() throws {
        try withCore { core in
            try FileManager.default.removeItem(atPath: core.configPath)
            core.start()
            XCTAssertTrue(core.state.isFailed)
            XCTAssertNil(core.lastActionError)
            XCTAssertEqual(core.problemNotice?.error.headline, "找不到当前配置文件")
            let first = core.problemNotice?.id
            core.problemNotice = nil
            core.start(resetProblemHistory: false)
            XCTAssertNil(core.problemNotice, "Automatic retries must retain the duplicate suppression window")
            core.start()
            XCTAssertNotNil(core.problemNotice, "An explicit retry must show its failure even with the same state")
            XCTAssertNotEqual(core.problemNotice?.id, first)
        }
    }

    @MainActor func testBackgroundCacheFailuresShowNoticeButNormalCacheReuseDoesNot() throws {
        try withCore { core in
            core.appendLog(level: "INFO", message: "using expired cache for startup; refresh scheduled after readiness")
            XCTAssertNil(core.problemNotice, "Using an old cache is normal startup behavior")
            core.appendLog(level: "WARN", message: "download failed (TLS handshake timed out); using stale cache")
            XCTAssertEqual(core.problemNotice?.error.headline, "远程资源更新失败，已使用缓存")
            core.problemNotice = nil
            core.appendLog(level: "WARN", message: "download failed; using stale database cache")
            XCTAssertNil(core.problemNotice, "SSE and child output share the same duplicate suppression")
            core.appendLog(level: "WARN", message: "startup cache refresh failed, keeping the current config: unsupported group type")
            XCTAssertNil(core.problemNotice, "All automatic update failures share one notice per profile activation")
        }
    }

    @MainActor func testProxyRestartsDoNotRepeatUpdateWarningAndSwitchingProfileAllowsOneNewNotice() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("original.conf")
        try "[Rule]\nFINAL,DIRECT\n".write(to: file, atomically: true, encoding: .utf8)
        defaults.set(file.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        let firstName = try XCTUnwrap(core.activeProfileName)
        try core.createProfile(name: "Work", contents: "[Rule]\nFINAL,DIRECT\n")
        let warning = "download failed (TLS handshake timed out); using stale cache"
        core.appendLog(level: "WARN", message: warning)
        XCTAssertNotNil(core.problemNotice)
        core.problemNotice = nil
        let reopened = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        reopened.appendLog(level: "WARN", message: warning)
        XCTAssertNil(reopened.problemNotice, "Reopening the app on the same profile must not repeat the warning")
        for _ in 0..<3 {
            // Startup validation resets ordinary error history just as a new
            // proxy attempt does, without launching any real process here.
            await core.startValidated { _, _ in "fixture validation failure" }
            core.problemNotice = nil
            core.appendLog(level: "WARN", message: warning)
            XCTAssertNil(core.problemNotice)
        }
        for name in ["Work", firstName] {
            try await core.switchProfile(to: name)
            core.appendLog(level: "WARN", message: warning)
            XCTAssertNotNil(core.problemNotice, "Each profile switch starts a fresh notification period")
            core.problemNotice = nil
            core.appendLog(level: "WARN", message: warning)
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
