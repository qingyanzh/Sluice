import XCTest
import Darwin
@testable import SluiceApp

private final class ReportMemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
}

@MainActor
final class ReportCenterTests: XCTestCase {
    private var dir: URL!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-report-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defaults = ReportMemoryDefaults()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func write(_ name: String, _ text: String, modified: Date) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }

    func testCrashReadsAreBoundedAndRejectLinksAndPipes() throws {
        let file = try write("crash-large.txt", "Sluice crash report\n", modified: Date())
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(ReportCenter.maxCrashBytes) * 1024)
        try handle.close()
        XCTAssertLessThanOrEqual(try XCTUnwrap(ReportCenter.crashReport(file)).1.count, ReportCenter.maxCrashBytes)
        let link = dir.appendingPathComponent("crash-link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertNil(ReportCenter.crashReport(link))
        let fifo = dir.appendingPathComponent("crash-pipe.txt")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertNil(ReportCenter.crashReport(fifo))
    }
    func testMalformedMachOOffsetsAndShortUUIDCommandsAreRejected() throws {
        let file = dir.appendingPathComponent("binary")
        var fat = Data([0xca, 0xfe, 0xba, 0xbf, 0, 0, 0, 1] + [UInt8](repeating: 0, count: 8) + [UInt8](repeating: 0xff, count: 8) + [UInt8](repeating: 0, count: 16))
        try fat.write(to: file)
        XCTAssertTrue(MachO.uuids(of: file).isEmpty)
        fat.replaceSubrange(16..<24, with: [0x7f] + [UInt8](repeating: 0xff, count: 7))
        try fat.write(to: file)
        XCTAssertTrue(MachO.uuids(of: file).isEmpty)
        var thin = Data([0xcf, 0xfa, 0xed, 0xfe] + [UInt8](repeating: 0, count: 12) + [1, 0, 0, 0] + [UInt8](repeating: 0, count: 12))
        thin.append(contentsOf: [0x1b, 0, 0, 0, 8, 0, 0, 0] + [UInt8](repeating: 1, count: 16))
        try thin.write(to: file)
        XCTAssertTrue(MachO.uuids(of: file).isEmpty)
    }

    func testFirstRunOnlyRecordsTheTimeAndLaterRunsFindNewSluiceCrashes() async throws {
        var sent: [ReportCenter.Report] = []
        let center = ReportCenter(defaults: defaults, uploader: { report, _ in sent.append(report); return "R1" })
        center.autoSendCrashes = true
        let old = Date(timeIntervalSinceNow: -3600)
        _ = try write("Sluice-2026-11-01-old.ips", "{}\n{}", modified: old)
        await center.checkForCrashes(now: Date(timeIntervalSinceNow: -60), directories: [dir])
        XCTAssertTrue(sent.isEmpty, "the first run must not upload crashes from before")

        _ = try write("Sluice-2026-11-07.ips", "{\"app_name\":\"Sluice\"}\n{\"exception\":{\"type\":\"EXC_BAD_ACCESS\",\"signal\":\"SIGSEGV\"}}", modified: Date())
        _ = try write("crash-1793-42.txt", "Sluice crash report\npanic: boom at src/router.rs:1\n", modified: Date())
        _ = try write("Safari-2026-11-07.ips", "{}\n{}", modified: Date())
        _ = try write("notes.txt", "x", modified: Date())
        await center.checkForCrashes(now: Date(), directories: [dir])
        XCTAssertEqual(Set(sent.map(\.kind)), ["crash", "core"])
        XCTAssertEqual(Set(sent.map(\.summary)), ["EXC_BAD_ACCESS · SIGSEGV", "panic: boom at src/router.rs:1"])

        sent.removeAll()
        await center.checkForCrashes(now: Date(timeIntervalSinceNow: 1), directories: [dir])
        XCTAssertTrue(sent.isEmpty, "already-seen crashes are not sent again")
    }

    func testCrashReportsAreRedacted() throws {
        let user = NSUserName()
        let url = try write("Sluice-x.ips", """
        {"app_name":"Sluice","crashReporterKey":"ABCD-1234","sleepWakeUUID":"9F1"}
        {"procPath":"/Users/\(user)/Applications/Sluice.app","userID":501,"exception":{"type":"EXC_CRASH"}}
        """, modified: Date())
        let (report, data) = try XCTUnwrap(ReportCenter.crashReport(url))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("/Users/\(user)/"))
        XCTAssertTrue(text.contains("/Users/USER/Applications"))
        XCTAssertFalse(text.contains("ABCD-1234") || text.contains("9F1"))
        XCTAssertTrue(text.contains("\"crashReporterKey\":\"[REDACTED]\""))
        XCTAssertEqual(report.kind, "crash")
        XCTAssertEqual(report.fileName, "Sluice-x.ips")
    }

    func testCoreExitsAreSentOnlyWhenTheUserChoseAutomaticReports() async throws {
        var sent: [ReportCenter.Report] = []
        let center = ReportCenter(defaults: defaults, uploader: { report, data in
            XCTAssertTrue(data.isEmpty, "core exits carry no logs")
            sent.append(report); return "R2"
        })
        center.coreExited(status: 101, reason: "listen 127.0.0.1:6252: address in use")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(sent.isEmpty)
        center.autoSendCrashes = true
        XCTAssertTrue(defaults.bool(forKey: ReportCenter.autoKey), "the choice is remembered")
        center.coreExited(status: 101, reason: "listen 127.0.0.1:6252: address in use")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(sent.first?.summary, "core exited with status 101: listen 127.0.0.1:6252: address in use")
        center.coreExited(status: nil, reason: nil)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(sent.last?.summary, "core process ended; exit status unavailable")
    }

    func testUploadRequestCarriesMetadataAndTheToken() throws {
        let report = ReportCenter.Report(kind: "diagnostics", summary: "唤醒后无法上网", description: "合盖后\n打不开网站", fileName: "Sluice-diag.zip")
        let req = ReportCenter.request(for: report, data: Data([1, 2, 3]), base: URL(string: "https://sluice.top/api")!, token: "tok")
        let url = try XCTUnwrap(req.url)
        XCTAssertEqual(url.path, "/api/v1/reports")
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["kind"], "diagnostics")
        XCTAssertEqual(items["summary"], "唤醒后无法上网")
        XCTAssertEqual(items["description"], "合盖后\n打不开网站")
        XCTAssertTrue(items["os"]?.hasPrefix("macOS ") == true)
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
        XCTAssertNotNil(req.value(forHTTPHeaderField: "X-Sluice-Version"))
        XCTAssertEqual(req.httpBody, Data([1, 2, 3]))
        XCTAssertNil(items["contact"], "no contact unless one was given")
        XCTAssertNil(ReportCenter.request(for: report, data: Data(), base: URL(string: "https://sluice.top/api")!, token: nil).value(forHTTPHeaderField: "Authorization"))
        var withContact = report
        withContact.contact = "me@example.com"
        let url2 = try XCTUnwrap(ReportCenter.request(for: withContact, data: Data(), base: URL(string: "https://sluice.top/api")!, token: nil).url)
        XCTAssertTrue(url2.query?.contains("contact=me@example.com") == true)
    }

    func testFeedbackArchiveKeepsDiagnosticsAndBothSameNamedAttachments() async throws {
        let diagnostics = try write("Sluice-diag.zip", "redacted diagnostics", modified: Date())
        let original = Data([0x89, 0x50, 0x4E, 0x47, 0, 0xFF])
        let image = dir.appendingPathComponent("snapshot.png")
        try original.write(to: image)
        let secondDirectory = dir.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: secondDirectory, withIntermediateDirectories: false)
        let secondImage = secondDirectory.appendingPathComponent("snapshot.png")
        let second = Data([0x89, 0x50, 0x4E, 0x47, 42])
        try second.write(to: secondImage)

        let plain = try await FeedbackAttachments.payload(diagnostics: diagnostics, attachments: [])
        XCTAssertEqual(plain, try Data(contentsOf: diagnostics))
        let packed = try await FeedbackAttachments.payload(diagnostics: diagnostics, attachments: [image, secondImage])
        let archive = dir.appendingPathComponent("feedback.zip")
        try packed.write(to: archive)
        func unzip(_ entry: String) throws -> Data {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            p.arguments = ["-p", archive.path, entry]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            try p.run()
            let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, entry)
            return bytes
        }
        XCTAssertEqual(try unzip("Sluice-diag.zip"), plain)
        XCTAssertEqual(try unzip("Attachments/1-snapshot.png"), original)
        XCTAssertEqual(try unzip("Attachments/2-snapshot.png"), second)
    }

    func testFeedbackRejectsOversizedAndNonRegularFiles() async throws {
        let diagnostics = try write("Sluice-diag.zip", "diagnostics", modified: Date())
        let oversized = try write("too-large.bin", "", modified: Date())
        let file = try FileHandle(forWritingTo: oversized)
        try file.truncate(atOffset: UInt64(FeedbackAttachments.maxUploadBytes) + 1)
        try file.close()
        let symlink = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: diagnostics)
        for rejected in [oversized, symlink, try XCTUnwrap(dir)] {
            do {
                _ = try await FeedbackAttachments.payload(diagnostics: diagnostics, attachments: [rejected])
                XCTFail("Unexpectedly archived \(rejected.lastPathComponent)")
            } catch {
                XCTAssertTrue(error is APIError)
            }
        }
    }

    private func panic(_ message: String, version: String = "0.1.7") -> String {
        "Sluice crash report\nversion: sluice \(version)\ntime: 1794407920 (unix)\nos: macos\nthread: main\n\npanic: panicked at /rustc/hash/library/std/src/io/stdio.rs:1168:9:\n\(message)\n\nbacktrace:\n   0: old_core\n"
    }

    func testLegacyClosedPipesDoNotHideGenuineCrashesOrDeleteFiles() async throws {
        var sent: [ReportCenter.Report] = []
        let center = ReportCenter(defaults: defaults, uploader: { report, _ in sent.append(report); return "R1" })
        center.autoSendCrashes = true
        let start = Date(timeIntervalSince1970: 100)
        defaults.set(start, forKey: ReportCenter.lastScanKey)
        let genuine = try write("crash-real.txt", panic("failed printing to stderr: No space left on device (os error 28)"), modified: start.addingTimeInterval(1))
        var ignored: [URL] = []
        for index in 0..<6 {
            let stream = index.isMultiple(of: 2) ? "stdout" : "stderr"
            ignored.append(try write("crash-pipe-\(index).txt", panic("failed printing to \(stream): Broken pipe (os error 32)"), modified: start.addingTimeInterval(Double(index + 2))))
        }
        await center.checkForCrashes(now: start.addingTimeInterval(10), directories: [dir])
        XCTAssertEqual(sent.map(\.fileName), [genuine.lastPathComponent], "Filter before applying the five-report cap")
        XCTAssertTrue(sent[0].summary.contains("No space left on device"))
        for file in ignored {
            XCTAssertNil(ReportCenter.crashReport(file))
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: genuine.path))
    }

    func testPanicUploadUsesRecordedCoreVersionAndActionableSummary() throws {
        let file = try write("crash-old.txt", panic("unexpected internal state"), modified: Date())
        let (report, data) = try XCTUnwrap(ReportCenter.crashReport(file))
        XCTAssertEqual(report.coreVersion, "0.1.7")
        XCTAssertEqual(report.summary, "panic: unexpected internal state")
        let request = ReportCenter.request(for: report, data: data, base: URL(string: "https://sluice.top/api")!, token: nil)
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(items.first { $0.name == "core_version" }?.value, "0.1.7")
        XCTAssertEqual(items.first { $0.name == "app_version" }?.value, LicenseManager.appVersion)
        let unknown = ReportCenter.Report(kind: "core", summary: "unknown", fileName: "sluice-old.ips")
        let unknownRequest = ReportCenter.request(for: unknown, data: Data(), base: URL(string: "https://sluice.top/api")!, token: nil)
        XCTAssertEqual(URLComponents(url: unknownRequest.url!, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "core_version" }?.value, "")
    }

    func testBrokenPipeMentionInUnrelatedPanicOrIPSRemainsReportable() throws {
        let file = try write("crash-other.txt", panic("internal error: failed printing to stderr: Broken pipe (os error 32)"), modified: Date())
        XCTAssertNotNil(ReportCenter.crashReport(file))
        let ips = try write("sluice-old.ips", "{\"app_name\":\"sluice\"}\n{\"exception\":{\"type\":\"EXC_CRASH\"},\"note\":\"Broken pipe (os error 32)\"}", modified: Date())
        XCTAssertNotNil(ReportCenter.crashReport(ips))
    }

    func testReportMetadataRedactsDownloadLinksAndCredentialsBeforeUpload() throws {
        let secretURL = "https://user:credential@subscription.example/path-secret?t=query-secret&s=signature-secret"
        let description = "download \(secretURL): TLS handshake timed out\npassword=plain-secret token=other-secret\nss://encoded-secret@server.example:443"
        let report = ReportCenter.Report(kind: "diagnostics", summary: String(description.prefix(120)), description: description)
        let request = ReportCenter.request(for: report, data: Data(), base: URL(string: "https://sluice.top/api")!, token: nil)
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
        for name in ["summary", "description"] {
            let text = try XCTUnwrap(items.first { $0.name == name }?.value)
            for secret in ["credential", "subscription.example", "path-secret", "query-secret", "signature-secret", "plain-secret", "other-secret", "encoded-secret", "server.example"] {
                XCTAssertFalse(text.contains(secret), "\(name) leaked \(secret)")
            }
        }
        XCTAssertTrue(items.first { $0.name == "description" }!.value!.contains("TLS handshake timed out"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testBackgroundUpdaterProblemsAndReadyStateDoNotOpenWindows() {
        let events = AppEvents()
        let driver = SluiceUpdateDriver(events: events)
        var acknowledged = false
        driver.showUpdaterError(APIError(message: "offline")) { acknowledged = true }
        XCTAssertTrue(acknowledged)
        XCTAssertEqual(events.items.first?.title, "更新检查未完成")
        XCTAssertFalse(driver.isPresenting)
        var installed = false
        driver.showReady { _ in installed = true }
        XCTAssertEqual(driver.phase, .ready)
        XCTAssertEqual(events.items.first?.title, "更新已准备好")
        XCTAssertNotNil(events.items.first?.custom)
        XCTAssertFalse(driver.isPresenting)
        XCTAssertFalse(installed, "Recording an event must not install an update")
        driver.showDownloadInitiated(cancellation: {})
        XCTAssertFalse(driver.isPresenting)
        driver.dismissUpdateInstallation()
    }

    func testCrashReportsWaitForEventActionAndSendOnlyOnce() async throws {
        var sent: [ReportCenter.Report] = []
        let events = AppEvents()
        let center = ReportCenter(defaults: defaults, events: events, uploader: { report, _ in sent.append(report); return "R1" })
        defaults.set(Date(timeIntervalSinceNow: -60), forKey: ReportCenter.lastScanKey)
        _ = try write("Sluice-new.ips", "{}\n{\"exception\":{\"type\":\"EXC_CRASH\"}}", modified: Date())
        await center.checkForCrashes(directories: [dir])
        XCTAssertTrue(sent.isEmpty)
        XCTAssertFalse(center.autoSendCrashes)
        let action = try XCTUnwrap(events.items.first?.custom)
        XCTAssertEqual(action.title, "发送")
        action.perform()
        action.perform()
        for _ in 0..<20 where sent.isEmpty { await Task.yield() }
        XCTAssertEqual(sent.count, 1)
    }

    func testReleaseNotesBecomeHeadingsAndBullets() {
        let lines = UpdateView.noteLines("新功能\n• 链式节点\n- 按网络切换 DNS\n修复了唤醒后无法联网的问题。")
        XCTAssertEqual(lines.map(\.text), ["新功能", "链式节点", "按网络切换 DNS", "修复了唤醒后无法联网的问题。"])
        XCTAssertEqual(lines.map(\.heading), [true, false, false, false])
    }

    func testOnlyThisBuildsBinariesAreReportedAndEnvironmentFailuresAreNot() throws {
        let ips = #"{"app_name":"sluice","slice_uuid":"5d973faf-ce16-302b-9e3f-f07185764dbf","bug_type":"309"}"# + "\n{}"
        XCTAssertEqual(ReportCenter.sliceUUID(in: ips), "5d973faf-ce16-302b-9e3f-f07185764dbf")
        XCTAssertFalse(ReportCenter.isOurs(ipsUUID: "5d973faf-ce16-302b-9e3f-f07185764dbf", known: ["989ed67e-7519-327c-949a-f0b3f6351b80"]),
                       "an old development build of the core is not this app's core")
        XCTAssertTrue(ReportCenter.isOurs(ipsUUID: "989ed67e-7519-327c-949a-f0b3f6351b80", known: ["989ed67e-7519-327c-949a-f0b3f6351b80"]))
        XCTAssertTrue(ReportCenter.isOurs(ipsUUID: nil, known: []), "nothing known (tests, swift run): keep everything")
        // The test runner's own executable has a readable UUID.
        let runner = try XCTUnwrap(Bundle.main.executableURL)
        XCTAssertFalse(MachO.uuids(of: runner).isEmpty)
        XCTAssertTrue(MachO.uuids(of: runner).allSatisfy { $0.count == 36 })

        XCTAssertTrue(ReportCenter.isEnvironmentProblem("error: 198.18.0.1 is already used by utun6, probably another proxy app's TUN"))
        XCTAssertTrue(ReportCenter.isEnvironmentProblem("error: no default route; are you online?"))
        XCTAssertFalse(ReportCenter.isEnvironmentProblem(nil))
        XCTAssertFalse(ReportCenter.isEnvironmentProblem("panic: boom"))
    }
}

extension ReportCenterTests {
    func testConcurrentCompatibilityReportsReserveAndMergeFingerprints() async {
        var uploads: [CheckedContinuation<String, Error>] = []
        let center = ReportCenter(defaults: defaults, uploader: { _, _ in
            try await withCheckedThrowingContinuation { uploads.append($0) }
        })
        let first = Task { await center.submitSubscriptionIssues(["a": 1]) }
        while uploads.count < 1 { await Task.yield() }
        let duplicate = Task { await center.submitSubscriptionIssues(["a": 1]) }
        let second = Task { await center.submitSubscriptionIssues(["b": 2]) }
        while uploads.count < 2 { await Task.yield() }
        await duplicate.value
        XCTAssertEqual(uploads.count, 2)
        uploads[1].resume(returning: "second"); await second.value
        uploads[0].resume(returning: "first"); await first.value
        XCTAssertEqual(defaults.stringArray(forKey: "reports.sentSubscriptionIssues")?.count, 2)
        await center.submitSubscriptionIssues(["a": 1])
        await center.submitSubscriptionIssues(["b": 2])
        XCTAssertEqual(uploads.count, 2)
    }
}

extension ReportCenterTests {
    func testAutomaticCrashUploadsRecheckConsentAndCancellationAfterNetworkWait() async throws {
        for cancel in [false, true] {
            var sent = 0
            var gate: CheckedContinuation<Void, Never>?
            let center = ReportCenter(defaults: defaults, waitForNetwork: {
                await withCheckedContinuation { gate = $0 }
            }, uploader: { _, _ in sent += 1; return "mock" })
            center.autoSendCrashes = true
            defaults.set(Date(timeIntervalSinceNow: -60), forKey: ReportCenter.lastScanKey)
            _ = try write("crash-gated.txt", "Sluice crash report\npanic: fixture\n", modified: Date())
            let task = Task { await center.checkForCrashes(directories: [dir]) }
            for _ in 0..<1000 where gate == nil { await Task.yield() }
            XCTAssertNotNil(gate)
            XCTAssertEqual(sent, 0)
            if cancel { task.cancel() } else { center.autoSendCrashes = false }
            gate?.resume()
            await task.value
            XCTAssertEqual(sent, 0, "a disabled or cancelled automatic upload cannot leave after waiting")
        }
    }

    func testManualCrashActionDoesNotWaitForAutomaticNetworkGate() async throws {
        let events = AppEvents()
        var gates = 0, sent = 0
        let center = ReportCenter(defaults: defaults, events: events,
                                  waitForNetwork: { gates += 1 }, uploader: { _, _ in sent += 1; return "mock" })
        defaults.set(Date(timeIntervalSinceNow: -60), forKey: ReportCenter.lastScanKey)
        _ = try write("crash-manual-gate.txt", "Sluice crash report\npanic: fixture\n", modified: Date())
        await center.checkForCrashes(directories: [dir])
        try XCTUnwrap(events.items.first?.custom).perform()
        for _ in 0..<100 where sent == 0 { await Task.yield() }
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(gates, 0)
    }

    func testAutomaticCoreExitWaitsAndRechecksConsent() async {
        var gate: CheckedContinuation<Void, Never>?
        var sent = 0
        let center = ReportCenter(defaults: defaults, waitForNetwork: {
            await withCheckedContinuation { gate = $0 }
        }, uploader: { _, _ in sent += 1; return "mock" })
        center.autoSendCrashes = true
        center.coreExited(status: 101, reason: "fixture panic")
        for _ in 0..<1000 where gate == nil { await Task.yield() }
        XCTAssertNotNil(gate)
        XCTAssertEqual(sent, 0)
        center.autoSendCrashes = false
        gate?.resume()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(sent, 0)
    }
}
