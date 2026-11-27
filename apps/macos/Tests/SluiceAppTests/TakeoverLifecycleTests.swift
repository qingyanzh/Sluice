import Darwin
import XCTest
@testable import SluiceApp

final class TakeoverLifecycleTests: XCTestCase {
    @MainActor func testUnavailableSystemStatusDoesNotChangeNetworkOrStartCore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(root.appendingPathComponent("test.conf").path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        let system = TakeoverSystem(prepare: { XCTFail("Must not prepare after a failed status read") },
                                    set: { _, _, _ in XCTFail("Must not modify network settings") },
                                    status: { _, _, _ in .init(isAvailable: false) })
        let error = await core.changeTakeover(to: .enhanced, system: system)
        XCTAssertEqual(error, "无法读取系统代理状态，请稍后重试")
        XCTAssertFalse(core.isActive)
        XCTAssertFalse(core.takeoverBusy)
    }

    @MainActor func testEnhancedAddressConflictPreservesConfigAndAvoidsNetworkChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = root.appendingPathComponent("test.conf")
        let text = "[General]\napi-listen = 127.0.0.1:6170\nhttp-listen = 127.0.0.1:6252\nenhanced-mode = false\n"
        try text.write(to: config, atomically: true, encoding: .utf8)
        defaults.set(config.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"))
        let conflict = "198.18.0.1 is already used by utun6, probably another proxy app's TUN"
        let system = TakeoverSystem(prepare: { XCTFail("Must not ask for helper approval") },
                                    set: { _, _, _ in XCTFail("Must not modify network settings") },
                                    status: { _, _, _ in .init(isSluice: false) },
                                    checkEnhanced: { checked in
            XCTAssertEqual(checked, text)
            throw APIError(message: conflict, problem: CoreProblem(code: "tun.conflict", other: "utun6", raw: conflict))
        })
        let error = await core.changeTakeover(to: .enhanced, system: system)
        XCTAssertTrue(error?.contains(conflict) == true)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), text)
        XCTAssertEqual(core.state, .stopped)
        XCTAssertFalse(core.takeoverBusy)
        XCTAssertNil(core.problemNotice)
        XCTAssertNil(defaults.object(forKey: Core.enhancedModeReturnKey))
        let event = try XCTUnwrap(core.events.items.first)
        XCTAssertEqual(event.title, "启动增强模式未完成")
        XCTAssertEqual(event.hint, "增强模式与其他虚拟网卡冲突，utun6占用了相同地址")
        XCTAssertEqual(core.events.action(of: event)?.title, "改用系统代理")
    }

    private func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        guard named == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    @MainActor func testSystemProxyActionStartsAndStopsRealCoreAndReleasesItsPort() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let apiPort = try freePort()
        var httpPort = try freePort()
        while httpPort == apiPort { httpPort = try freePort() }
        let config = root.appendingPathComponent("test.conf")
        try "[General]\napi-listen = 127.0.0.1:\(apiPort)\nhttp-listen = 127.0.0.1:\(httpPort)\nenhanced-mode = false\n[Rule]\nFINAL,DIRECT\n"
            .write(to: config, atomically: true, encoding: .utf8)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(config.path, forKey: "configPath")
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        guard let binary = core.coreBinary, FileManager.default.isExecutableFile(atPath: binary.path) else { throw XCTSkip("Build the local Rust core to run lifecycle integration") }
        defer { core.stopForQuit() }
        var proxy = false
        var toggles: [Bool] = []
        var holdNextDisable = false
        var disableEntered = false
        var activeSets = 0
        let system = TakeoverSystem(prepare: {}, set: { on, http, _ in
            activeSets += 1
            defer { activeSets -= 1 }
            XCTAssertEqual(activeSets, 1, "Network settings must be serialized")
            XCTAssertEqual(http?.1, httpPort)
            if !on && holdNextDisable {
                holdNextDisable = false
                disableEntered = true
                try await Task.sleep(for: .milliseconds(60))
            }
            if on {
                XCTAssertEqual(core.state, .running)
                let status = try await APIClient(port: apiPort).status()
                XCTAssertFalse(status.enhancedMode)
            }
            proxy = on; toggles.append(on)
        }, status: { _, _, _ in .init(isSluice: proxy) })
        for _ in 0..<2 {
            let startError = await core.changeTakeover(to: .system, system: system)
            XCTAssertNil(startError)
            guard startError == nil else { return }
            XCTAssertTrue(core.systemProxyOn)
            XCTAssertTrue(core.isActive)
            XCTAssertFalse(core.enhancedModeOn)
            if toggles.count == 1 {
                let pid = try await APIClient(port: apiPort).status().pid
                let originalConfig = core.readConfig()
                let originalToggles = toggles
                var conflictSystem = system
                conflictSystem.checkEnhanced = { _ in
                    throw APIError(message: "198.18.0.1 is already used by utun6, probably another proxy app's TUN")
                }
                let conflictError = await core.changeTakeover(to: .enhanced, system: conflictSystem)
                XCTAssertNotNil(conflictError)
                XCTAssertEqual(core.state, .running)
                let preservedPID = try await APIClient(port: apiPort).status().pid
                XCTAssertEqual(preservedPID, pid, "A TUN conflict must not stop the working ordinary core")
                XCTAssertEqual(core.readConfig(), originalConfig)
                XCTAssertEqual(toggles, originalToggles)
                XCTAssertTrue(core.systemProxyOn)

                // A second model points at the same live API, as profile/UI tests
                // do while the user runs Sluice. It must not reconcile that process.
                let preview = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("preview-profiles"))
                XCTAssertFalse(preview.discovering)
                try await Task.sleep(for: .milliseconds(2200))
                let preserved = try await APIClient(port: apiPort).status()
                XCTAssertEqual(preserved.pid, pid)
                XCTAssertEqual(preview.state, .stopped)
                holdNextDisable = true
                let worker = try XCTUnwrap(core.requestSystemProxy(false, system: system))
                for _ in 0..<100 where !disableEntered { await Task.yield() }
                XCTAssertTrue(disableEntered)
                XCTAssertFalse(core.displayedSystemProxyOn)
                XCTAssertTrue(core.canRequestTakeover)
                XCTAssertTrue(MenuBarState(core: core, diagnostics: .shared).canSetSystemProxy)
                XCTAssertNotNil(core.requestSystemProxy(true, system: system))
                XCTAssertTrue(core.displayedSystemProxyOn)
                await worker.value
                XCTAssertNil(core.pendingTakeover)
                XCTAssertTrue(core.systemProxyOn)
                XCTAssertEqual(core.state, .running)
                let resumedPID = try await APIClient(port: apiPort).status().pid
                XCTAssertEqual(resumedPID, pid)
            }
            let menuGroup = PolicyGroup(group: "Preview", type: "select", selected: "DIRECT", options: [GroupOption(name: "DIRECT", latencyMs: 17)])
            core.updateGroups([menuGroup])
            core.recordMeasurement(NodeTestResult(node: "DIRECT", outbound: "DIRECT", ok: true, connectMs: 1, latencyMs: 17, status: 204, error: nil), for: "DIRECT")
            let stopError = await core.changeTakeover(to: .off, system: system)
            XCTAssertNil(stopError)
            guard stopError == nil else { return }
            XCTAssertFalse(core.systemProxyOn)
            XCTAssertFalse(core.isActive)
            XCTAssertFalse(core.takeoverBusy)
            XCTAssertEqual(core.state, .stopped)
            XCTAssertEqual(core.nodeLatencies["DIRECT"], 17)
            XCTAssertEqual(core.policyGroups.first?.group, "Preview", "Turning off takeover must retain the menu contents")
            XCTAssertTrue(MenuPolicyPresentation.dimsIcon(enabled: true, systemProxy: core.systemProxyOn, enhanced: core.enhancedModeOn))
            do { _ = try await APIClient(port: apiPort).status(); XCTFail("Stopped core must release its API port") } catch {}
        }
        XCTAssertEqual(toggles, [true, false, true, false, true, false])
    }
}
