import XCTest
@testable import SluiceApp

/// The everyday path through the app with a real core: turn the system proxy on, add a
/// subscription, edit the rules and save, check where a request goes, switch profiles and
/// turn the proxy off. The system proxy setter is injected, so this Mac's network settings
/// are never changed; the core listens on free loopback ports. Skipped without a local core
/// (`cargo build`, or `SLUICE_CORE`).
final class MainFlowTests: XCTestCase {
    private func freePort() throws -> Int {
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) } }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    private func profile(api: Int, http: Int) -> String {
        "[General]\napi-listen = 127.0.0.1:\(api)\nhttp-listen = 127.0.0.1:\(http)\nenhanced-mode = false\n[Rule]\nFINAL,DIRECT\n"
    }

    @MainActor func testProxyOnSubscriptionRulesSwitchAndOff() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-flow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "MainFlowTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = root.appendingPathComponent("legacy.conf")
        try "[Rule]\nFINAL,DIRECT\n".write(to: legacy, atomically: true, encoding: .utf8)
        defaults.set(legacy.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        guard let binary = core.coreBinary, FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw XCTSkip("Build the local Rust core to run the main flow")
        }
        defer { core.stopForQuit() }

        var ports: Set<Int> = []
        func port() throws -> Int { var p = try freePort(); while ports.contains(p) { p = try freePort() }; ports.insert(p); return p }
        let (apiA, httpA, apiB, httpB) = (try port(), try port(), try port(), try port())
        try core.createProfile(name: "Home", contents: profile(api: apiA, http: httpA))
        try core.createProfile(name: "Work", contents: profile(api: apiB, http: httpB))
        try await core.switchProfile(to: "Home")

        var proxyOn = false
        var proxyPorts: [Int] = []
        let system = TakeoverSystem(prepare: {}, set: { on, http, _ in
            proxyOn = on
            if on, let http { proxyPorts.append(http.1) }
        }, status: { _, _, _ in .init(isSluice: proxyOn) })
        // Every path that writes the system proxy, the profile switch included, uses this.
        core.takeoverSystemOverride = system
        // And every path that reads it: the refresh after a takeover read this machine's real
        // settings, found no Sluice proxy (the VM has none), so the switch below left the
        // proxy on the old port.
        core.systemProxyStatus = system.status

        // 1. The system proxy: the core starts and the proxy points at its HTTP port.
        let startError = await core.changeTakeover(to: .system, system: system)
        XCTAssertNil(startError)
        XCTAssertEqual(core.state, .running)
        XCTAssertTrue(proxyOn)
        XCTAssertEqual(proxyPorts.last, httpA)

        // 2. A subscription (a local file, as `file://` subscriptions are).
        let nodes = root.appendingPathComponent("nodes.txt")
        try "HK 01 = ss, 127.0.0.1, 18388, encrypt-method=aes-128-gcm, password=fixture\nJP 01 = ss, 127.0.0.1, 18389, encrypt-method=aes-128-gcm, password=fixture\n"
            .write(to: nodes, atomically: true, encoding: .utf8)
        let added = await core.addLibrarySubscription(name: "Fixture", url: nodes.absoluteString)
        XCTAssertNil(added.error, added.error ?? "")
        XCTAssertEqual(added.name, "Fixture")

        // 3. Edit the rules and save: the running core takes the new rules.
        let before = core.readConfig()
        let edited = before.replacingOccurrences(of: "[Rule]\nFINAL,DIRECT\n",
            with: "[Proxy Group]\nPick = select, use=Fixture\n[Rule]\nDOMAIN-SUFFIX,flow.test,Pick\nFINAL,DIRECT\n")
        XCTAssertNotEqual(edited, before)
        let saveError = await core.saveConfig(edited, expected: before)
        XCTAssertNil(saveError, saveError ?? "")
        XCTAssertEqual(core.readConfig(), edited)
        let routed: RouteResult
        do { routed = try await core.route("www.flow.test:443") } catch { XCTFail("route: \(error)"); return }
        XCTAssertEqual(routed.policy, "Pick")
        let chosen = routed.outbound.removingPercentEncoding ?? routed.outbound
        XCTAssertTrue(["HK 01", "JP 01"].contains { chosen.hasSuffix($0) }, chosen)
        let other = try await core.route("other.example:443")
        XCTAssertEqual(other.outbound, "DIRECT")

        // A bad edit is refused and changes nothing.
        let badError = await core.saveConfig(edited + "[Rule]\nDOMAIN-SUFFIX,x.test,Nowhere\n", expected: edited)
        XCTAssertNotNil(badError)
        XCTAssertEqual(core.readConfig(), edited)

        // 4. Switch profiles while running: the core now serves the other profile's ports.
        do { try await core.switchProfile(to: "Work") } catch { XCTFail("switch: \(error)"); return }
        XCTAssertEqual(core.activeProfileName, "Work")
        let status: CoreStatus
        do { status = try await APIClient(port: apiB).status() } catch { XCTFail("status: \(error)"); return }
        XCTAssertTrue(status.config.hasSuffix("Work.conf"), status.config)
        XCTAssertEqual(proxyPorts.last, httpB, "the system proxy follows the new profile's port")

        // 5. Off: the proxy is released and the core's ports are free again.
        let stopError = await core.changeTakeover(to: .off, system: system)
        XCTAssertNil(stopError)
        XCTAssertFalse(proxyOn)
        XCTAssertNotEqual(core.state, .running)
        for port in [apiB, httpB] {
            let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            defer { close(listener) }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(UInt16(port).bigEndian)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var reuse: Int32 = 1
            setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            XCTAssertEqual(bound, 0, "port \(port) is released")
        }
    }
}
