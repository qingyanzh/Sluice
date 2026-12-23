import ServiceManagement
import XCTest
import SwiftUI
@testable import SluiceApp

final class MaintenanceSettingsTests: XCTestCase {
    @MainActor func testUpdateProgressSaturatesAndRejectsNonFiniteFractions() {
        let driver = SluiceUpdateDriver(events: AppEvents())
        driver.showDownloadInitiated(cancellation: {})
        driver.showDownloadDidReceiveExpectedContentLength(.max)
        driver.showDownloadDidReceiveData(ofLength: .max)
        driver.showDownloadDidReceiveData(ofLength: 1)
        XCTAssertEqual(driver.phase, .downloading(1))
        for value in [Double.nan, .infinity, -.infinity, -1] {
            driver.showExtractionReceivedProgress(value)
            XCTAssertEqual(driver.phase, .extracting(0))
        }
        driver.showExtractionReceivedProgress(2)
        XCTAssertEqual(driver.phase, .extracting(1))
    }
    @MainActor func testUpdateCancellationCanSynchronouslyInstallTheNextCallback() {
        let driver = SluiceUpdateDriver(events: AppEvents())
        var calls = 0
        driver.showDownloadInitiated {
            calls += 1
            driver.showDownloadInitiated { calls += 1 }
        }
        driver.cancelDownload()
        driver.cancelDownload()
        XCTAssertEqual(calls, 2)
    }

    func testHelperMapsRegistrationAndApprovalToActionableStates() {
        let unregistered = HelperStatus.resolve(bundled: true, status: .notRegistered)
        XCTAssertEqual(unregistered, .notInstalled)
        XCTAssertEqual(unregistered.title, "未安装")
        XCTAssertEqual(unregistered.action, "安装辅助程序")

        let approval = HelperStatus.resolve(bundled: true, status: .requiresApproval)
        XCTAssertEqual(approval, .needsApproval)
        XCTAssertEqual(approval.title, "待批准")
        XCTAssertEqual(approval.action, "打开系统设置")
        XCTAssertTrue(approval.detail.contains("登录项与扩展"))

        let ready = HelperStatus.resolve(bundled: true, status: .enabled)
        XCTAssertEqual(ready, .ready)
        XCTAssertEqual(ready.title, "已就绪")
    }

    func testHelperErrorsDoNotHideApprovalOrSuccessfulExternalRecovery() {
        let error = "注册失败"
        let failed = HelperStatus.resolve(bundled: true, status: .notRegistered, error: error)
        XCTAssertEqual(failed, .failed(error))
        XCTAssertEqual(failed.title, "无法使用")
        XCTAssertEqual(failed.action, "修复辅助程序")
        XCTAssertEqual(failed.detail, error)
        XCTAssertEqual(HelperStatus.resolve(bundled: true, status: .enabled, error: error), .ready)
        XCTAssertEqual(HelperStatus.resolve(bundled: true, status: .requiresApproval, error: error), .needsApproval)
        XCTAssertEqual(HelperStatus.resolve(bundled: true, status: .notFound), .notInstalled)
        XCTAssertEqual(HelperStatus.resolve(bundled: true, status: .notFound, error: error), .failed(error))
        if case .failed(let message) = HelperStatus.resolve(bundled: false, status: .enabled) {
            XCTAssertTrue(message.contains("Sluice.app"))
        } else { XCTFail("An unbundled app cannot advertise a ready helper") }
    }

    func testHelperLookupValidatesBothPlistAndExecutable() throws {
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app")
        defer { try? FileManager.default.removeItem(at: bundle) }
        let plist = bundle.appendingPathComponent("Contents/Library/LaunchDaemons/dev.sluice.Sluice.helper.plist")
        let binary = bundle.appendingPathComponent("Contents/MacOS/SluiceHelper")
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        let info = ["Label": "dev.sluice.Sluice.helper", "BundleProgram": "Contents/MacOS/SluiceHelper"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: plist)
        XCTAssertFalse(HelperClient.bundled(in: bundle), "A plist alone does not constitute a packaged helper")
        try Data("helper".utf8).write(to: binary)
        XCTAssertFalse(HelperClient.bundled(in: bundle), "The daemon must be executable")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        XCTAssertTrue(HelperClient.bundled(in: bundle))
    }

    func testUpdateInfoUsesFeedRatherThanInstalledVersionForChannel() {
        let official = URL(string: "https://github.com/qingyanzh/Sluice/releases/latest/download/appcast.xml")!
        let info = ["CFBundleShortVersionString": "1.0-beta1", "CFBundleVersion": "42"]
        XCTAssertEqual(UpdateInfo(info: info, feedURL: official).version, "1.0-beta1")
        XCTAssertEqual(UpdateInfo(info: info, feedURL: official).build, "42")
        XCTAssertEqual(UpdateInfo(info: info, feedURL: official, isAppBundle: false).version, "开发版本")
        XCTAssertNil(UpdateInfo(info: info, feedURL: official, isAppBundle: false).build)
        XCTAssertEqual(UpdateInfo(info: info, feedURL: official).channel, "稳定版")
        XCTAssertEqual(UpdateInfo(info: info, feedURL: URL(string: "https://updates.example.com/beta.xml")).channel, "自定义")
        XCTAssertEqual(UpdateInfo(info: info, feedURL: URL(string: "https://github.com/other/project/releases/latest/download/appcast.xml")).channel, "自定义")
        XCTAssertEqual(UpdateInfo(info: info, feedURL: URL(string: "https://sluice.top/downloads/appcast.xml")).channel, "稳定版")
        XCTAssertEqual(UpdateInfo(info: [:], feedURL: nil).channel, "未配置")
        XCTAssertEqual(UpdateInfo(info: [:], feedURL: nil).version, "开发版本")
        XCTAssertEqual(UpdateInfo(info: ["CFBundleShortVersionString": "1.0"], feedURL: official).version, "1.0")
    }

    @MainActor
    func testDiagnosticsReportsFailureAndCanRetryToAFile() async {
        let file = URL(fileURLWithPath: "/tmp/diagnostics.zip")
        var attempts = 0
        let exporter = DiagnosticsExporter(present: { $0 }) { _, _, _, _ in
            attempts += 1
            if attempts == 1 { throw APIError(message: "磁盘空间不足") }
            return file
        }
        XCTAssertEqual(exporter.state, .idle)
        await exporter.export(api: nil, binary: nil, configPath: "")
        XCTAssertEqual(exporter.state, .failed("磁盘空间不足"))
        await exporter.export(api: nil, binary: nil, configPath: "")
        XCTAssertEqual(exporter.state, .exported(file))
    }

    /// The notice of a failed export goes with the next one, which says afresh how it went.
    @MainActor
    func testAnotherExportTakesBackTheLastFailuresNotice() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("diag-notice-\(UUID().uuidString)")
        let suite = "MaintenanceSettings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let core = Core(defaults: defaults, profilesDirectory: folder.appendingPathComponent("profiles"))
        var full = true
        let exporter = DiagnosticsExporter(present: { $0 }) { _, _, _, output in
            if full { throw APIError(message: "磁盘空间不足") }
            return output
        }
        let export = { await core.exportDiagnostics(with: exporter, reportFolder: folder) }
        let failure = await export()
        let error = try XCTUnwrap(failure)
        XCTAssertEqual(error, "磁盘空间不足")
        core.fail(L("导出诊断信息"), message: error)
        core.fail(L("导出日志"), message: "another action")
        XCTAssertEqual(core.events.items.count, 2)
        full = false
        let second = await export()
        XCTAssertNil(second)
        XCTAssertEqual(core.events.items.map(\.notice.subject), [L("导出日志")], "only the export's own notice goes")
    }

    /// The app's report is in the log folder while the core collects it, and gone afterwards.
    @MainActor
    func testDiagnosticsWritesTheAppReportOnlyForTheExport() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("diag-report-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let report = folder.appendingPathComponent(AppDiagnosticsReport.fileName)
        var seen: String?
        let exporter = DiagnosticsExporter(present: { $0 }) { _, _, _, output in
            seen = try? String(contentsOf: report, encoding: .utf8)
            return output
        }
        await exporter.export(api: nil, binary: nil, configPath: "", report: "events here", reportFolder: folder)
        XCTAssertEqual(seen, "events here")
        XCTAssertFalse(FileManager.default.fileExists(atPath: report.path))
    }

    /// Cancelling the save panel exports nothing: no 已导出, no bundle left behind.
    @MainActor
    func testCancellingTheSavePanelExportsNothing() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("diag-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bundle = folder.appendingPathComponent("bundle.zip")
        let exporter = DiagnosticsExporter(present: { _ in nil }) { _, _, _, _ in
            try Data("zip".utf8).write(to: bundle)
            return bundle
        }
        await exporter.export(api: nil, binary: nil, configPath: "", reportFolder: folder)
        XCTAssertEqual(exporter.state, .idle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.path))
    }

    func testTheAppReportListsEventsWithDetailsAndTheLogTail() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let events = [
            AppEvent(id: UUID(), key: "old", date: now.addingTimeInterval(-60), notice: AppNotice(code: .updateReady, level: .info, title: "Old")),
            AppEvent(id: UUID(), key: "helper", date: now, notice: AppNotice(code: .helperRepairFailed, level: .error, title: "辅助程序没有响应", reason: "重新安装",
                                                                             raw: "line 1\nline 2"), count: 3),
        ]
        let logs = (0..<(AppDiagnosticsReport.logLimit + 5)).map { LogLine(id: $0, time: "00:00:\($0)", level: "INFO", message: "m\($0)") }
        let text = AppDiagnosticsReport.text(events: events, logs: logs, header: "state: running", now: now)
        XCTAssertTrue(text.contains("state: running"))
        let helper = text.range(of: "[error] 辅助程序没有响应 ×3  key=helper")
        let old = text.range(of: "[info] Old")
        XCTAssertNotNil(helper); XCTAssertNotNil(old)
        XCTAssertLessThan(helper!.lowerBound, old!.lowerBound, "newest first")
        XCTAssertTrue(text.contains("    hint: 重新安装\n    | 原始错误：line 1\n    | line 2\n"))
        XCTAssertTrue(text.contains("--- log (last \(AppDiagnosticsReport.logLimit) of \(AppDiagnosticsReport.logLimit + 5)) ---"))
        XCTAssertFalse(text.contains(" m4\n"))
        XCTAssertTrue(text.contains(" m5\n"))
    }

    @MainActor
    func testDiagnosticsShowsProgressAndPreventsOverlappingMenuAndSettingsExports() async {
        let started = expectation(description: "Export started")
        var continuation: CheckedContinuation<URL, Error>?
        var calls = 0
        let exporter = DiagnosticsExporter(present: { $0 }) { _, _, _, _ in
            calls += 1
            return try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        }
        let task = Task { await exporter.export(api: nil, binary: nil, configPath: "") }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(exporter.state, .exporting)
        XCTAssertTrue(exporter.state.isExporting)
        exporter.dismiss()
        XCTAssertEqual(exporter.state, .exporting, "Dismissing feedback must not hide an in-flight export")
        await exporter.export(api: nil, binary: nil, configPath: "")
        XCTAssertEqual(calls, 1)
        let file = URL(fileURLWithPath: "/tmp/diagnostics.zip")
        continuation?.resume(returning: file)
        await task.value
        XCTAssertEqual(exporter.state, .exported(file))
        XCTAssertFalse(exporter.state.isExporting)
        exporter.dismiss()
        XCTAssertEqual(exporter.state, .idle)
    }
}

extension MaintenanceSettingsTests {
    @MainActor
    func testDiagnosticsKeepsProgressWhileChoosingDestinationAndReportsSavedPath() async {
        let original = URL(fileURLWithPath: "/tmp/generated.zip")
        let saved = URL(fileURLWithPath: "/tmp/chosen.zip")
        let choosing = expectation(description: "Destination presented")
        var continuation: CheckedContinuation<URL, Error>?
        let exporter = DiagnosticsExporter(present: { file in
            XCTAssertEqual(file, original)
            return try await withCheckedThrowingContinuation {
                continuation = $0
                choosing.fulfill()
            }
        }, write: { _, _, _, _ in original })
        let task = Task { await exporter.export(api: nil, binary: nil, configPath: "") }
        await fulfillment(of: [choosing], timeout: 2)
        XCTAssertEqual(exporter.state, .exporting)
        continuation?.resume(returning: saved)
        await task.value
        XCTAssertEqual(exporter.state, .exported(saved))
    }

    func testDiagnosticsMovesZipAndCanReplaceChosenExistingFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appendingPathComponent("generated.zip")
        let destination = directory.appendingPathComponent("saved.zip")
        for contents in ["first zip", "replacement zip"] {
            try Data(contents.utf8).write(to: original)
            let saved = try await DiagnosticsExporter.moveBundle(original, to: destination)
            XCTAssertEqual(saved, destination)
            XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), contents)
            XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        }
    }
}

extension MaintenanceSettingsTests {
    @MainActor func testMaintenanceCardsFitBothSettingsWidths() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("base.conf")
        try "[Rule]\nFINAL,DIRECT\n".write(to: config, atomically: true, encoding: .utf8)
        let suite = "MaintenanceLayout.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(config.path, forKey: "configPath")
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        let file = root.appendingPathComponent("Sluice-diag-2026-11-11T11-20-25Z-282595.zip")
        try Data("diagnostics".utf8).write(to: file)
        let exporter = DiagnosticsExporter(present: { $0 }, write: { _, _, _, _ in file })
        await exporter.export(api: nil, binary: nil, configPath: config.path)
        // As the settings window lays them out: groups of a grouped form.
        let content = Form {
            SettingsGroup(title: "网络接管") { HelperSettingsCard() }
            SettingsGroup(title: "通用") { UpdateSettingsCard() }
            SettingsGroup(title: "诊断") { DiagnosticsSettingsCard(exporter: exporter) }
        }.formStyle(.grouped).environment(core).padding(DS.gutter).background(DS.page)
        let controller = NSHostingController(rootView: content)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 740), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = controller.view
        panel.orderFront(nil)
        for width: CGFloat in [620, 1200] {
            panel.setContentSize(NSSize(width: width, height: 740))
            controller.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            controller.view.layoutSubtreeIfNeeded()
            let fitted = controller.sizeThatFits(in: NSSize(width: width, height: 740))
            XCTAssertLessThanOrEqual(fitted.width, width)
            XCTAssertLessThanOrEqual(fitted.height, 740)
            if let directory = ProcessInfo.processInfo.environment["SLUICE_UI_PREVIEW_DIRECTORY"],
               let image = controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds) {
                controller.view.cacheDisplay(in: controller.view.bounds, to: image)
                try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("maintenance-\(Int(width)).png"))
            }
        }
        exporter.dismiss()
        XCTAssertEqual(exporter.state, .idle)
        XCTAssertEqual(try Data(contentsOf: file), Data("diagnostics".utf8))
    }
}
