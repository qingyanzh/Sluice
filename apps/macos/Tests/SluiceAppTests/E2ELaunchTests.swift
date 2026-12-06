import XCTest
@testable import SluiceApp

final class E2ELaunchTests: XCTestCase {
    private let environment = ["GITHUB_ACTIONS": "true", "SLUICE_E2E": "1"]
    private func arguments(pane: String = "requests-active", address: String = "127.0.0.1:16270") -> [String] {
        ["Sluice", "-SluiceE2EAPI", address, "-SluiceE2EConfig", "/tmp/e2e/main.conf",
         "-SluiceE2EPane", pane, "-SluiceE2EReady", "/tmp/e2e/ready.json"]
    }

    func testEarlierRunsPreferenceFilesAreSweptButRecentAndOtherOnesKept() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let now = Date()
        for (name, age) in [("dev.sluice.e2e.OLD.plist", 3600.0), ("dev.sluice.e2e.RUNNING.plist", 60), ("dev.sluice.Sluice.plist", 3600)] {
            let file = folder.appendingPathComponent(name)
            try Data().write(to: file)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: file.path)
        }
        E2ELaunch.sweepEarlierRuns(in: folder, now: now)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["dev.sluice.Sluice.plist", "dev.sluice.e2e.RUNNING.plist"])
    }

    func testNormalLaunchIgnoresAllScreenshotArguments() {
        for env in [[:], ["SLUICE_E2E": "1"], ["GITHUB_ACTIONS": "true"]] {
            XCTAssertNil(E2ELaunch.parse(arguments: arguments(), environment: env))
        }
    }

    func testPaneAndEndpointValidation() throws {
        let launch = try XCTUnwrap(E2ELaunch.parse(arguments: arguments(), environment: environment))
        XCTAssertEqual(launch.port, 16270)
        // Requests live in the panel window: the main window shows activity, the panel 活动.
        XCTAssertEqual(launch.pane, .activity)
        XCTAssertEqual(E2ELaunch.panelViews[launch.destination], .active)
        XCTAssertEqual(launch.destination, "requests-active")
        for address in ["example.com:16270", "127.0.0.1:0", "127.0.0.1:70000", "127.0.0.1:16270/path", "user@127.0.0.1:16270"] {
            XCTAssertNil(E2ELaunch.parse(arguments: arguments(address: address), environment: environment), address)
        }
        XCTAssertNil(E2ELaunch.parse(arguments: arguments(pane: "unknown"), environment: environment))
        XCTAssertNil(E2ELaunch.parse(arguments: ["Sluice", "-SluiceE2EAPI"], environment: environment))
        for destination in E2ELaunch.destinations.keys {
            XCTAssertNotNil(E2ELaunch.parse(arguments: arguments(pane: destination), environment: environment))
        }
    }

    @MainActor
    func testControlPortDoesNotMakeAnUnreadyCoreRunning() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("main.conf")
        try "[General]\nenhanced-mode = true\n".write(to: config, atomically: true, encoding: .utf8)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", """
        import http.server, json, pathlib, sys
        root = pathlib.Path(sys.argv[1])
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path != '/v1/status':
                    self.send_error(404)
                    return
                body = json.dumps(dict(pid=42, uid=0, enhanced_mode=True,
                                       ready=(root/'ready').exists(), config=str(root/'main.conf'))).encode()
                self.send_response(200)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                (root/'status-requested').touch()
            def log_message(self, *args): pass
        server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
        print(server.server_port, flush=True)
        server.serve_forever()
        """, directory.path]
        let pipe = Pipe()
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        var bytes = Data()
        while let byte = try pipe.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
            if byte == Data([10]) { break }
            bytes.append(byte)
        }
        let port = try XCTUnwrap(Int(String(decoding: bytes, as: UTF8.self)))
        let launch = E2ELaunch(host: "127.0.0.1", port: port, config: config, destination: "nodes",
                               ready: directory.appendingPathComponent("ui-ready.json"), nodeTests: nil)
        let core = Core(attachment: launch)
        defer { core.stopForQuit() }

        let observed = directory.appendingPathComponent("status-requested")
        let deadline = ContinuousClock.now + .seconds(3)
        while !FileManager.default.fileExists(atPath: observed.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: observed.path))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(core.state, .starting)
        XCTAssertNil(core.problemNotice)

        try Data().write(to: directory.appendingPathComponent("ready"))
        let readyDeadline = ContinuousClock.now + .seconds(3)
        while core.state == .starting, ContinuousClock.now < readyDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(core.state, .running)
    }

    @MainActor
    func testAttachmentUsesFixtureProfilesAndNeverOwnsAProcess() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("main.conf")
        try "[General]\napi-listen = 127.0.0.1:6170\nenhanced-mode = true\n".write(to: config, atomically: true, encoding: .utf8)
        try "[General]\n".write(to: directory.appendingPathComponent("alt.conf"), atomically: true, encoding: .utf8)
        let otherSuite = "E2EIsolationTests.\(UUID().uuidString)"
        let otherDefaults = UserDefaults(suiteName: otherSuite)!
        otherDefaults.set("Untouched", forKey: ProfileStore.activeNameKey)
        defer { otherDefaults.removePersistentDomain(forName: otherSuite) }
        let testResults = directory.appendingPathComponent("node-tests.json")
        try #"[{"node":"SS","ok":true,"connect_ms":2,"latency_ms":85}]"#.write(to: testResults, atomically: true, encoding: .utf8)
        let launch = E2ELaunch(host: "127.0.0.1", port: 16270, config: config, destination: "nodes",
                               ready: directory.appendingPathComponent("ready.json"), nodeTests: testResults)
        let core = Core(attachment: launch)
        // The main actor is not yielded: cancel monitoring before it can do any I/O.
        defer { core.stopForQuit() }
        XCTAssertEqual(core.configPath, config.path)
        XCTAssertEqual(core.profileNames, ["alt", "main"])
        XCTAssertEqual(core.activeProfileName, "main")
        XCTAssertEqual(core.api?.port, 16270)
        XCTAssertEqual(core.requestedPane, .nodes)
        XCTAssertEqual(otherDefaults.string(forKey: ProfileStore.activeNameKey), "Untouched")
        XCTAssertEqual(core.nodeLatencies["SS"], 85)
        XCTAssertEqual(core.nodeTests["SS"]?.ok, true)
        core.updateGroups([PolicyGroup(group: "P", type: "select", selected: "SS",
                                       options: [GroupOption(name: "SS", latencyMs: 2)])])
        XCTAssertEqual(core.nodeLatencies["SS"], 85, "Health snapshots must not replace the detailed API latency")
        XCTAssertEqual(core.groups.first?.options.first?.latencyMs, 85)
        XCTAssertFalse(core.autoStart)
        XCTAssertTrue(core.isActive)
        core.start() // Must not spawn a process, even for an enhanced-mode fixture.
        core.stop()
        core.restart()
        XCTAssertEqual(core.state, .starting)
        XCTAssertFalse(core.privileged)
    }
}
