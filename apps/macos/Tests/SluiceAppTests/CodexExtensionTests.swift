import AppKit
import SwiftUI
import XCTest
import SluiceCodexShared
import SluiceClaudeShared
@testable import SluiceApp
import SluiceTestSupport

final class CodexExtensionTests: XCTestCase {
    @MainActor func testBothWorkersVerifyOffMainActorAndCanBeCancelledBeforeLaunch() async throws {
        for kind in [AccountExtensionKind.codex, .claude] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let suite = "BackgroundVerification." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(true, forKey: kind.enabledKey)
            let receipt = CodexExtensionManager.Receipt(version: "test", sha256: String(repeating: "a", count: 64), size: 1)
            let binary = root.appendingPathComponent(receipt.sha256).appendingPathComponent(kind.executableName)
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            // If cancellation fails, launching this non-binary must produce a different error.
            try Data([0]).write(to: binary)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: binary.path)
            try JSONEncoder().encode(receipt).write(to: root.appendingPathComponent("installed.json"))
            let started = expectation(description: "\(kind) verification began")
            let release = DispatchSemaphore(value: 0)
            let manager = CodexExtensionManager(root: root, defaults: defaults, kind: kind) { directory, requestedKind in
                XCTAssertFalse(Thread.isMainThread, "Receipt I/O, hashing and signature validation must not block the UI")
                XCTAssertEqual(directory, root)
                XCTAssertEqual(requestedKind, kind)
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success, "MainActor must remain free to cancel")
                return .init(binary: binary, receipt: receipt)
            }
            let request = Task { @MainActor in
                if kind == .codex { await manager.perform(.init(.status)) }
                else {
                    do { _ = try await manager.executeClaude(.init(.status)); XCTFail("Cancelled verification must not launch") }
                    catch { XCTAssertEqual((error as? ClaudeUsage.Failure)?.message, "已取消") }
                }
            }
            await fulfillment(of: [started], timeout: 2)
            XCTAssertTrue(manager.busy)
            manager.cancel()
            release.signal()
            await request.value
            XCTAssertFalse(manager.busy)
            if kind == .codex { XCTAssertEqual(manager.error, "已取消") }
        }
    }

    /// Before the first install the user is told what the extension reads (another app's
    /// sign-in) and accepts it once, per extension; an existing installation is not asked again.
    @MainActor func testFirstInstallWaitsForConsentToWhatTheExtensionReads() throws {
        for kind in [AccountExtensionKind.codex, .claude] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let suite = "ExtensionConsent." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let manager = CodexExtensionManager(root: root, defaults: defaults, kind: kind)
            XCTAssertFalse(manager.installed)
            XCTAssertFalse(manager.credentialConsentGiven, "\(kind) asks before its first install")
            manager.recordCredentialConsent()
            XCTAssertTrue(manager.credentialConsentGiven)
            XCTAssertTrue(defaults.bool(forKey: kind.consentKey))
            XCTAssertFalse(defaults.bool(forKey: (kind == .codex ? AccountExtensionKind.claude : .codex).consentKey),
                           "accepting one extension says nothing about the other")
            let english = try EnglishFixture.table().table
            XCTAssertNotNil(english[kind.consentTitle], "\(kind) title has English")
            XCTAssertNotNil(english[kind.consentDetail], "\(kind) explanation has English")
        }
        XCTAssertTrue(AccountExtensionKind.claude.consentDetail.contains("Claude Safe Storage"))
        XCTAssertTrue(AccountExtensionKind.claude.consentDetail.contains("api.anthropic.com"))
    }

    func testLegacyWorkerMessagesUseChatGPTDesktopNameAndKeepCodexCLIName() {
        XCTAssertEqual(
            ChatGPTAccountCopy.workerMessage("先退出 Codex 桌面应用和正在运行的 Codex CLI，再切换账号"),
            "先退出 ChatGPT 并结束独立的 Codex CLI 任务，再切换账号"
        )
        let configurationError = "无法读取 Codex 配置，检查文件权限"
        XCTAssertEqual(ChatGPTAccountCopy.workerMessage(configurationError), configurationError)
    }

    @MainActor func testSignedWorkerInstallsAndTamperingBlocksExecution() async throws {
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("SluiceCodexExtension")
        guard FileManager.default.fileExists(atPath: binary.path) else { throw XCTSkip("extension product not beside test bundle") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "CodexInstaller." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = CodexExtensionManager(root: root, defaults: defaults)
        let data = try Data(contentsOf: binary)
        try manager.install(data: data, version: "test")
        XCTAssertTrue(manager.installed); XCTAssertTrue(manager.enabled)
        let receipt = try JSONDecoder().decode(CodexExtensionManager.Receipt.self, from: Data(contentsOf: root.appendingPathComponent("installed.json")))
        XCTAssertEqual(receipt.sha256, CodexExtensionManager.digest(data))
        let installed = root.appendingPathComponent(receipt.sha256 + "/SluiceCodexExtension")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: installed.path)
        try Data("tampered".utf8).write(to: installed)
        do {
            try await manager.refreshStatus()
            XCTFail("Manual status refresh must report that the worker could not start")
        } catch {
            XCTAssertFalse(manager.busy)
            XCTAssertFalse(manager.isRefreshing)
        }
        await manager.perform(CodexExtensionRequest(.status))
        XCTAssertNotNil(manager.error); XCTAssertNil(manager.snapshot)
        // The worker never starts, so this test cannot inspect real Codex credentials.
    }

    @MainActor func testInstallerRejectsInvalidBinaryWithoutReplacingAnExistingInstallation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let receipt = root.appendingPathComponent("installed.json"), original = Data("existing-receipt".utf8)
        try original.write(to: receipt)
        let manager = CodexExtensionManager(root: root)
        XCTAssertThrowsError(try manager.install(data: Data("#!/bin/sh\nexit 0".utf8), version: "1"))
        XCTAssertEqual(try Data(contentsOf: receipt), original)
        XCTAssertFalse(manager.installed)
    }

    @MainActor func testDownloadsRejectOtherOriginsCredentialsAndUnsupportedSchemes() {
        for raw in ["http://sluice.top/extensions/codex-desktop/a", "https://sluice.top.evil.test/extensions/codex-desktop/a",
                    "https://user:password@sluice.top/extensions/codex-desktop/a", "file:///tmp/extension",
                    "https://sluice.top/downloads/extension", "https://sluice.top:444/extensions/codex-desktop/a",
                    "https://sluice.top/extensions/codex-desktop/../a", "https://sluice.top/extensions/codex-desktop/a?token=secret"] {
            XCTAssertFalse(CodexExtensionManager.trustedURL(URL(string: raw)!), raw)
        }
        XCTAssertTrue(CodexExtensionManager.trustedURL(CodexExtensionManager.feed))
        XCTAssertTrue(CodexExtensionManager.validDigest(String(repeating: "a", count: 64)))
        XCTAssertFalse(CodexExtensionManager.validDigest("../extension"))
    }

    @MainActor func testDisabledOrMissingExtensionDoesNotRunOrCreateAccountFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = CodexExtensionManager(root: root)
        await manager.perform(CodexExtensionRequest(.capture))
        XCTAssertFalse(manager.busy); XCTAssertNil(manager.snapshot); XCTAssertNil(manager.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    @MainActor func testUninstallRemovesOnlyExtensionAndKeepsAccountStorageByDefault() async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let root = parent.appendingPathComponent("Extensions/codex-desktop"), hash = String(repeating: "a", count: 64)
        let binary = root.appendingPathComponent(hash + "/SluiceCodexExtension")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("placeholder".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: binary.path)
        let receipt = CodexExtensionManager.Receipt(version: "1", sha256: hash, size: 11)
        try JSONEncoder().encode(receipt).write(to: root.appendingPathComponent("installed.json"))
        let accounts = parent.appendingPathComponent("ExtensionData/accounts.json")
        try FileManager.default.createDirectory(at: accounts.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("saved-accounts".utf8).write(to: accounts)
        let manager = CodexExtensionManager(root: root)
        XCTAssertTrue(manager.installed)
        await manager.uninstall(eraseAccounts: false)
        XCTAssertFalse(manager.installed); XCTAssertFalse(manager.enabled); XCTAssertNil(manager.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertEqual(try String(contentsOf: accounts, encoding: .utf8), "saved-accounts")
    }

    @MainActor private func twoAccountPreview() -> CodexExtensionManager {
        var account = CodexAccount(id: String(repeating: "a", count: 64), label: "个人账号", email: "personal@example.com", workspace: "personal", plan: "plus")
        account.usage = [
            CodexQuota(name: "codex · primary", usedPercent: 56, windowMinutes: 300, resetsAt: Date(timeIntervalSince1970: 1_800_000_000)),
            CodexQuota(name: "codex · secondary", usedPercent: 9, windowMinutes: 10_080, resetsAt: Date(timeIntervalSince1970: 1_800_500_000))
        ]
        account.checkedAt = Date(timeIntervalSince1970: 1_799_999_000)
        var other = CodexAccount(id: String(repeating: "b", count: 64), label: "工作账号", email: "work@example.com", workspace: "work", plan: "plus")
        other.usage = account.usage; other.checkedAt = account.checkedAt
        return CodexExtensionManager.preview(CodexSnapshot(accounts: [account, other], currentID: account.id, desktopRunning: true, credentialWarning: nil))
    }

    /// The accounts page's one line (12-18, after Claude's usage page): how many accounts and the
    /// one open now; while the open one is past the alert line, the alert's sentence alone.
    @MainActor func testTheAccountsLineSaysWhatIsInEffect() {
        func header(_ count: Int, _ summary: String?, alerting: Bool = false) -> SavedAccountsHeader {
            SavedAccountsHeader(openTitle: "打开 ChatGPT", count: count, summary: summary, alerting: alerting,
                                capture: {}, add: {}, refresh: { .refreshed }, open: {})
        }
        XCTAssertEqual(header(0, nil).line, L("还没有保存的账号"))
        XCTAssertEqual(header(2, "当前 a@example.com").line, String(format: L("%lld 个账号"), 2) + " · 当前 a@example.com")
        XCTAssertEqual(header(2, "五小时额度即将用完", alerting: true).line, "五小时额度即将用完")
        let advice = QuotaAdvice(account: "a", window: "session", title: "五小时额度", windowMinutes: 300, used: 93,
                                 resetsAt: Date(timeIntervalSince1970: 1_800_005_430), target: nil, targetRemaining: nil)
        XCTAssertEqual(advice.sentence(label: "a@example.com", now: Date(timeIntervalSince1970: 1_800_000_000)),
                       String(format: L("%@即将用完"), L("五小时额度")) + " · a@example.com " + String(format: L("剩余 %@"), "7%")
                       + L("，") + String(format: L("%lld 小时 %lld 分钟后重置"), 1, 31))
    }

    /// Refreshing reads the quotas again in place: the extension's rows and an account's rows keep
    /// their height (the progress stays in the refresh button).
    @MainActor func testRefreshKeepsExtensionAndAccountCardHeights() throws {
        let manager = twoAccountPreview()
        let snapshot = try XCTUnwrap(manager.snapshot)
        func height(_ view: some View, width: CGFloat) -> CGFloat {
            NSHostingController(rootView: view.frame(width: width))
                .sizeThatFits(in: NSSize(width: width, height: 2000)).height
        }
        XCTAssertEqual(height(AccountExtensionCard(manager: manager, tool: .chatGPT), width: 620),
                       height(AccountExtensionCard(manager: .preview(snapshot, refreshing: true), tool: .chatGPT), width: 620))
        XCTAssertEqual(height(AccountExtensionCard(manager: .claudePreview(), tool: .claude), width: 620),
                       height(AccountExtensionCard(manager: .claudePreview(refreshing: true), tool: .claude), width: 620))
        // A quota's row keeps its height read or not (the reset line keeps its room).
        XCTAssertEqual(height(SavedAccountQuotaLine(quota: SavedAccountQuota(title: "五小时额度", remaining: nil)), width: 620),
                       height(SavedAccountQuotaLine(quota: SavedAccountQuota(title: "五小时额度", remaining: 40, resetsAt: Date(), windowMinutes: 300)), width: 620))
    }

    @MainActor func testRenderExtensionCenter() async throws {
        guard let path = ProcessInfo.processInfo.environment["SLUICE_CODEX_SNAPSHOT_DIR"] else { throw XCTSkip("set SLUICE_CODEX_SNAPSHOT_DIR for visual review") }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let absent = CodexExtensionManager(root: directory.appendingPathComponent("missing"))
        let populated = twoAccountPreview()
        for (name, manager) in [("available", absent), ("accounts", populated)] {
            for width: CGFloat in [620, 820] {
                let content = ExtensionsView(manager: manager).content.padding(.top, 24).frame(width: width).background(DS.page).foregroundStyle(DS.ink)
                let renderer = ImageRenderer(content: content)
                renderer.scale = 2
                let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + "-\(Int(width)).png"))
            }
        }
        if AccountTool.claude.applicationURL != nil {
            let suite = "ClaudePreview." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let profileID = UUID().uuidString
            let now = Date().timeIntervalSinceReferenceDate
            defaults.set(try JSONSerialization.data(withJSONObject: [["id": profileID, "label": ""]]),
                         forKey: "claudeDesktop.profiles")
            let sample: [String: Any] = [
                "email": "personal@example.com", "plan": "Pro",
                "snapshot": ["checkedAt": now,
                             "session": ["remaining": 100, "reset": now + 10_000],
                             "week": ["remaining": 1, "reset": now + 500_000]],
            ]
            var second = sample
            second["email"] = "work@example.com"
            second["plan"] = "Max 5x"
            second["snapshot"] = ["checkedAt": now, "session": ["remaining": 80, "reset": now + 10_000],
                                  "week": ["remaining": 64, "reset": now + 300_000]]
            defaults.set(try JSONSerialization.data(withJSONObject: ["default": sample, profileID: second]),
                         forKey: "claudeDesktop.directUsage")
            let content = ClaudeAccountsView(extensionManager: .claudePreview(), previewActive: "default")
                .defaultAppStorage(defaults)
                .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter).padding(.top, 24)
                .frame(width: 620).background(DS.page).foregroundStyle(DS.ink)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("claude-620.png"))
        }
        let quotaExamples = SavedAccountsGrid {
            ForEach([8.0, 20.0, 50.0, 70.0], id: \.self) { remaining in
                SavedAccountCard(label: "personal@example.com", detail: "", plan: "Plus",
                                 quotas: [SavedAccountQuota(title: L("五小时额度"), remaining: remaining),
                                          SavedAccountQuota(title: L("周额度"), remaining: remaining)],
                                 refresh: {}, rename: {}, remove: {}, activate: {})
            }
        }.padding(DS.gutter).frame(width: 820).background(DS.page).foregroundStyle(DS.ink)
        for (name, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            let renderer = ImageRenderer(content: quotaExamples.environment(\.colorScheme, scheme))
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("quota-colours-\(name).png"))
        }
        let tabs = GlassSegmented(options: [(AccountTool.chatGPT, "ChatGPT", nil), (.claude, "Claude", nil)],
                                  selection: .constant(AccountTool.claude))
            .frame(width: 248).padding(DS.gutter).background(DS.page)
        let tabRenderer = ImageRenderer(content: tabs)
        tabRenderer.scale = 2
        let tabBitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(tabRenderer.cgImage))
        try XCTUnwrap(tabBitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("provider-tabs.png"))
    }
}

/// Only shell fixtures in temporary directories; never starts account extensions or desktops.
final class CodexWorkerPipeTests: XCTestCase {
    private func fixture(_ body: String, requireStarted: Bool = true, run: (URL, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = root.appendingPathComponent("worker"), pid = root.appendingPathComponent("pid")
        try FixtureExecutable.write("#!/bin/sh\nprintf '%s' \"$$\" > '\(pid.path)'\n" + body, to: binary)
        try await run(binary, pid)
        // Only an already-expired deadline may legitimately stop the script before its first line.
        if !requireStarted && !FileManager.default.fileExists(atPath: pid.path) { return }
        let value = try String(contentsOf: pid, encoding: .utf8)
        let processID = try XCTUnwrap(Int32(value))
        let probe = kill(processID, 0), code = errno
        XCTAssertEqual(probe, -1, "the fixture must be reaped before returning")
        XCTAssertEqual(code, ESRCH)
    }
    func testDeadlineKillsAndReapsAWorkerThatIgnoresTermination() async throws {
        // The fixture's first exec (the system's assessment of a new file) happens before this
        // deadline starts, so the worker reaches its TERM trap well inside one second.
        var ready = false
        try await fixture("trap '' TERM\nprintf '{\"ready\":1}\\n'\nwhile :; do :; done\n") { binary, _ in
            let started = ContinuousClock.now
            do {
                let _: Int = try await CodexWorkerSession().stream(binary: binary, request: ["status": true], timeout: 1) { (reply: [String: Int]) in
                    XCTAssertEqual(reply["ready"], 1)
                    ready = reply["ready"] == 1
                    return nil
                }
                XCTFail("a silent worker must time out")
            } catch {
                XCTAssertEqual((error as? CodexFailure)?.message, "扩展已退出或超时，可重试")
                XCTAssertLessThan(started.duration(to: .now), .seconds(4))
            }
        }
        XCTAssertTrue(ready, "the worker must install its TERM trap before the deadline")
    }
    func testAnImmediateDeadlineDoesNotRequireTheScriptToHaveStarted() async throws {
        try await fixture("while :; do :; done\n", requireStarted: false) { binary, _ in
            let started = ContinuousClock.now
            do {
                let _: Int = try await CodexWorkerSession().stream(binary: binary, request: ["status": true], timeout: 0) { (_: [String: Int]) in nil }
                XCTFail("an expired deadline must fail")
            } catch {
                XCTAssertEqual((error as? CodexFailure)?.message, "扩展已退出或超时，可重试")
                XCTAssertLessThan(started.duration(to: .now), .seconds(4))
            }
        }
    }
    func testCancellationStopsAWorkerEvenAfterAProgressFrame() async throws {
        try await fixture("trap '' TERM\nprintf '{\"value\":1}\\n'\nwhile :; do :; done\n") { binary, _ in
            let session = CodexWorkerSession()
            var received = false
            do {
                let _: Int = try await session.stream(binary: binary, request: ["status": true], timeout: 2) { (reply: [String: Int]) in
                    XCTAssertEqual(reply["value"], 1)
                    received = true
                    session.cancel()
                    return nil
                }
                XCTFail("cancelled worker must stop")
            } catch { XCTAssertTrue(received) }
        }
    }
    func testClosedWorkerInputReturnsAnErrorWithoutSIGPIPE() async throws {
        // The input closes at once, so the failure comes from the closed pipe; the deadline only
        // has to be long enough never to win. With one second it could, on a loaded machine,
        // kill the worker before its first line wrote the pid file this fixture checks.
        try await fixture("exec 0<&-\ntrap '' TERM\nwhile :; do :; done\n") { binary, _ in
            do {
                let _: Int = try await CodexWorkerSession().stream(binary: binary, request: String(repeating: "x", count: 200_000), timeout: 30) { (_: [String: Int]) in nil }
                XCTFail("closed stdin must fail")
            } catch { }
        }
    }
}

extension CodexWorkerPipeTests {
    /// A group is gone only when the kernel says there is no such group (ESRCH). EPERM, which a
    /// member mid-exit answers, means it still exists; reading it as "gone" let the session
    /// return while a killed account server was still exiting (this test failed about one run in
    /// five on a busy machine).
    func testAProcessGroupIsGoneOnlyWhenNoMemberRemains() throws {
        XCTAssertTrue(CodexWorkerSession.groupExists(getpgrp()), "this test's own group exists")
        XCTAssertFalse(CodexWorkerSession.groupExists(0), "no group to look for")
        // A process that has exited and been reaped leaves no group behind.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        let pid = process.processIdentifier
        if getpgid(pid) == -1 { XCTAssertFalse(CodexWorkerSession.groupExists(pid)) }
    }

    func testCancellingAndTimingOutAWorkerKillsItsTermIgnoringDescendant() async throws {
        for cancel in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let binary = root.appendingPathComponent("worker"), childFile = root.appendingPathComponent("child")
            let script = """
            #!/usr/bin/python3
            import os, signal, time
            if os.getpgrp() != os.getpid(): os.setpgid(0, 0)
            ready_read, ready_write = os.pipe()
            child = os.fork()
            if child == 0:
                signal.signal(signal.SIGTERM, signal.SIG_IGN)
                os.write(ready_write, b'1')
                while True: time.sleep(0.01)
            os.read(ready_read, 1)
            with open('\(childFile.path)', 'w') as f: f.write(str(child))
            print('{"value":1}', flush=True)
            while True: time.sleep(0.01)
            """
            // Its first exec happens here, outside the two-second deadline under test.
            try FixtureExecutable.write(script, to: binary)
            let session = CodexWorkerSession(), start = ContinuousClock.now
            do {
                let _: Int = try await session.stream(binary: binary, request: ["test": true], timeout: 2) { (_: [String: Int]) in
                    if cancel { session.cancel() }
                    return nil
                }
                XCTFail("the worker must stop")
            } catch { if !FileManager.default.fileExists(atPath: childFile.path) { XCTFail("worker did not initialize: \(error)") } }
            XCTAssertLessThan(start.duration(to: .now), .seconds(5))
            let pid = try XCTUnwrap(Int32(String(contentsOf: childFile, encoding: .utf8)))
            // errno is read at once: an assertion's own calls may change it.
            let probe = kill(pid, 0), code = errno
            XCTAssertEqual(probe, -1, "the account-server descendant must have exited before returning")
            XCTAssertEqual(code, ESRCH)
        }
    }
}
