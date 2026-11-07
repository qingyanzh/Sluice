import XCTest
@testable import SluiceApp

@MainActor
final class ReportCenterTests: XCTestCase {
    private var dir: URL!
    private var defaults: UserDefaults!
    private let suite = "ReportCenterTests"

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-report-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
        defaults.removePersistentDomain(forName: suite)
    }

    private func write(_ name: String, _ text: String, modified: Date) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }

    func testFirstRunOnlyRecordsTheTimeAndLaterRunsFindNewSluiceCrashes() async throws {
        var sent: [ReportCenter.Report] = []
        let center = ReportCenter(defaults: defaults) { report, _ in sent.append(report); return "R1" }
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
        let center = ReportCenter(defaults: defaults) { report, data in
            XCTAssertTrue(data.isEmpty, "core exits carry no logs")
            sent.append(report); return "R2"
        }
        center.coreExited(status: 101, reason: "listen 127.0.0.1:6252: address in use")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(sent.isEmpty)
        center.autoSendCrashes = true
        XCTAssertTrue(defaults.bool(forKey: ReportCenter.autoKey), "the choice is remembered")
        center.coreExited(status: 101, reason: "listen 127.0.0.1:6252: address in use")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(sent.first?.summary, "core exited with status 101: listen 127.0.0.1:6252: address in use")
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

    func testAnUpdateIsAnnouncedOncePerVersion() {
        XCTAssertTrue(SluiceUpdateDriver.shouldAnnounce("1.5.0", defaults: defaults))
        XCTAssertFalse(SluiceUpdateDriver.shouldAnnounce("1.5.0", defaults: defaults))
        XCTAssertTrue(SluiceUpdateDriver.shouldAnnounce("1.5.1", defaults: defaults))
    }

    func testReleaseNotesBecomeHeadingsAndBullets() {
        let lines = UpdateView.noteLines("新功能\n• 链式节点\n- 按网络切换 DNS\n修复了唤醒后无法联网的问题。")
        XCTAssertEqual(lines.map(\.text), ["新功能", "链式节点", "按网络切换 DNS", "修复了唤醒后无法联网的问题。"])
        XCTAssertEqual(lines.map(\.heading), [true, false, false, false])
    }
}
