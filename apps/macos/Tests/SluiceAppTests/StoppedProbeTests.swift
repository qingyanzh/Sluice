import AppKit
import XCTest
@testable import SluiceApp

final class StoppedProbeTests: XCTestCase {
    private var binary: URL { Core.developmentCore ?? URL(fileURLWithPath: "/nonexistent/sluice") }

    @MainActor
    func testStoppedGroupAndAllButtonsExecuteAndShareResultsWithNodeAliases() async throws {
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { throw XCTSkip("Build the core first (cargo build, or SLUICE_CORE)") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", """
        import http.server
        class Handler(http.server.BaseHTTPRequestHandler):
            # Keeps the connection, so a test has its round trip (the latency the app shows).
            protocol_version='HTTP/1.1'
            def do_HEAD(self):
                self.send_response(204)
                self.end_headers()
            def log_message(self, *args): pass
        server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
        print(server.server_port, flush=True)
        server.serve_forever()
        """]
        let pipe = Pipe(); server.standardOutput = pipe; server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        var bytes = Data()
        while let byte = try pipe.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
            if byte == Data([10]) { break }; bytes.append(byte)
        }
        let port = try XCTUnwrap(Int(String(decoding: bytes, as: UTF8.self)))
        let source = root.appendingPathComponent("nodes")
        try "HK = ss, 127.0.0.1, 2, encrypt-method=aes-256-gcm, password=fixture\n".write(to: source, atomically: true, encoding: .utf8)
        let file = root.appendingPathComponent("fixture.conf")
        try """
        [General]
        api-listen = 127.0.0.1:0
        [Subscription]
        Legacy = policy-path=\(source.absoluteString)
        [Proxy Group]
        Proxy = select, DIRECT, REJECT, url=http://127.0.0.1:\(port)/check
        Nodes = select, use=Legacy, url=http://127.0.0.1:\(port)/check
        [Rule]
        FINAL,Proxy
        """.write(to: file, atomically: true, encoding: .utf8)
        let suite = "StoppedProbeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(file.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        await core.loadNodeCatalog()
        XCTAssertNil(core.catalogError)
        XCTAssertEqual(core.state, .stopped)
        XCTAssertTrue(core.canTestNodes)
        XCTAssertEqual(core.policyGroups.count, 2)
        core.test(group: "Proxy")
        XCTAssertTrue(core.testingGroups.contains("Proxy"))
        try await wait { core.testingGroups.isEmpty }
        XCTAssertNil(core.lastActionError)
        let direct = try XCTUnwrap(core.policyGroups.first { $0.group == "Proxy" }?.options.first { $0.name == "DIRECT" })
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(direct.latencyMs), 0)
        XCTAssertNil(direct.error)
        XCTAssertEqual(core.nodeLatencies["REJECT"], -1)
        XCTAssertFalse(core.isActive, "A test must never start the proxy service")
        XCTAssertEqual(core.state, .stopped)
        core.recordMeasurement(NodeTestResult(node: "@Legacy/HK", outbound: "@Legacy/HK", ok: true,
                                             connectMs: 1, latencyMs: 123, status: 204, error: nil), for: "@Legacy/HK")
        XCTAssertEqual(core.nodeLatencies["@Legacy/HK"], 123)
        core.testAll()
        XCTAssertTrue(core.isMeasuringLatency)
        try await wait { !core.isMeasuringLatency }
        XCTAssertEqual(core.state, .stopped)
        XCTAssertFalse(core.isActive)
    }

    @MainActor
    func testGroupClickDuringNodeProbeIsQueuedAndRepeatedClicksMakeFreshRequests() async throws {
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { throw XCTSkip("Build the core first (cargo build, or SLUICE_CORE)") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let counter = root.appendingPathComponent("requests")
        let release = root.appendingPathComponent("release")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", """
        import http.server, pathlib, sys, time
        counter=pathlib.Path(sys.argv[1])
        release=pathlib.Path(sys.argv[2])
        class Handler(http.server.BaseHTTPRequestHandler):
            # Keeps the connection, so a test has its round trip (the latency the app shows): a
            # test's second request on its connection waits as long as its first, and only the
            # first request of a connection counts as a test.
            protocol_version='HTTP/1.1'
            count=0
            def do_HEAD(self):
                if not hasattr(self,'delay'):
                    Handler.count+=1
                    counter.write_text(str(Handler.count))
                    if Handler.count==2:
                        while not release.exists(): time.sleep(0.01)
                    self.delay=[0.04,0.20,0.36][min(Handler.count-1,2)]
                time.sleep(self.delay)
                self.send_response(204)
                self.end_headers()
            def log_message(self,*args): pass
        server=http.server.HTTPServer(('127.0.0.1',0),Handler)
        print(server.server_port,flush=True)
        server.serve_forever()
        """, counter.path, release.path]
        let pipe = Pipe(); server.standardOutput = pipe; server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        var bytes = Data()
        while let byte = try pipe.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
            if byte == Data([10]) { break }; bytes.append(byte)
        }
        let port = try XCTUnwrap(Int(String(decoding: bytes, as: UTF8.self)))
        let config = root.appendingPathComponent("fixture.conf")
        try "[General]\napi-listen=127.0.0.1:0\n[Proxy Group]\nProxy = select, DIRECT, REJECT, url=http://127.0.0.1:\(port)/check\n[Rule]\nFINAL,Proxy\n"
            .write(to: config, atomically: true, encoding: .utf8)
        let suite = "RepeatedGroupProbeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(config.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        await core.loadNodeCatalog()
        core.test(node: "DIRECT")
        XCTAssertTrue(core.testingNodes.contains("DIRECT"))
        core.test(group: "Proxy")
        XCTAssertTrue(core.testingGroups.contains("Proxy"), "A click while a node is busy must be accepted, not discarded")
        waitInMenuTracking { !core.isTesting(group: "Proxy", option: "REJECT") }
        XCTAssertTrue(core.testingGroups.contains("Proxy"), "A completed option must be published before the entire group finishes")
        XCTAssertEqual(core.nodeLatencies["REJECT"], -1)
        XCTAssertTrue(core.isTesting(group: "Proxy", option: "DIRECT"), "Only unfinished options should retain the testing state")
        try Data().write(to: release)
        waitInMenuTracking { core.testingNodes.isEmpty && core.testingGroups.isEmpty }
        XCTAssertNil(core.lastActionError)
        XCTAssertEqual(try String(contentsOf: counter, encoding: .utf8), "2")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(core.nodeLatencies["DIRECT"]), 180)
        core.test(group: "Proxy")
        waitInMenuTracking { core.testingGroups.isEmpty }
        XCTAssertEqual(try String(contentsOf: counter, encoding: .utf8), "3", "Retry must send a new HEAD request, not reuse a cached result")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(core.latencyLookup.latency("DIRECT")), 320)
        XCTAssertFalse(core.isActive)
    }

    @MainActor func testFailedGroupProbeKeepsFailureInLogWithoutProblemPopup() async throws {
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { throw XCTSkip("Build the core first (cargo build, or SLUICE_CORE)") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = root.appendingPathComponent("test.conf")
        try "[Rule]\nFINAL,DIRECT\n".write(to: config, atomically: true, encoding: .utf8)
        defaults.set(config.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        core.test(group: "Missing")
        try await wait { core.testingGroups.isEmpty }
        XCTAssertNil(core.lastActionError)
        XCTAssertNil(core.problemNotice)
        XCTAssertTrue(core.logs.contains { $0.message.contains("Missing") && $0.message.contains("未完成") })
        XCTAssertEqual(core.unfinishedGroupTests, ["Missing"], "the menu's test row offers to try again")
        core.test(group: "Missing")
        XCTAssertEqual(core.unfinishedGroupTests, [], "trying again starts afresh")
        try await wait { core.testingGroups.isEmpty }
    }

    @MainActor private func waitInMenuTracking(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(condition(), "The probe and UI update must finish without leaving menu tracking mode")
    }

    @MainActor private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), "Probe did not finish within its deadline")
    }
}
