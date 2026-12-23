import Observation
import XCTest
import os
@testable import SluiceApp

@MainActor final class CoreProfileTests: XCTestCase {

    /// Counts every write to what a view showing test state or groups reads. onChange fires
    /// once per registration, so registering again inside it counts each write.
    private static func countNodeStateWrites(_ core: Core, into notifications: OSAllocatedUnfairLock<Int>) {
        withObservationTracking {
            _ = (core.nodeTests, core.nodeLatencies, core.automaticMeasuredAt, core.policyGroups, core.catalogGroups,
                 core.testingNodes, core.batchPendingNodes)
        } onChange: {
            notifications.withLock { $0 += 1 }
            MainActor.assumeIsolated { CoreProfileTests.countNodeStateWrites(core, into: notifications) }
        }
    }
    private var directory: URL!
    private var source: URL!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        source = directory.appendingPathComponent("legacy.conf")
        try "[General]\napi-listen = 127.0.0.1:6170\n".write(to: source, atomically: true, encoding: .utf8)
        suite = "CoreProfileTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(source.path, forKey: "configPath")
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: directory)
    }

    func testOnlyListenerAndEnhancedModeChangesRequireRestart() {
        let base = "[General]\napi-listen = 127.0.0.1:6170\nhttp-listen = 127.0.0.1:6252\nsocks5-listen = 127.0.0.1:6253\nenhanced-mode = false\n"
        let running = ConfigSummary(text: base)
        XCTAssertFalse(ConfigSummary(text: base + "[Proxy]\nHK = direct\n[Rule]\nFINAL,HK\n").requiresRestart(comparedTo: running))
        for change in [
            base.replacingOccurrences(of: "127.0.0.1:6170", with: "127.0.0.2:6170"),
            base.replacingOccurrences(of: "127.0.0.1:6252", with: "127.0.0.1:6154"),
            base.replacingOccurrences(of: "socks5-listen = 127.0.0.1:6253\n", with: ""),
            base.replacingOccurrences(of: "enhanced-mode = false", with: "enhanced-mode = true")
        ] {
            XCTAssertTrue(ConfigSummary(text: change).requiresRestart(comparedTo: running))
        }
    }

    @MainActor
    private func makeCore() -> Core {
        Core(defaults: defaults, profilesDirectory: directory.appendingPathComponent("profiles"))
    }

    /// Tests and previews: this Mac's own profile is neither read nor created.
    func testAModelWithItsOwnProfilesStartsFromTheStarter() throws {
        defaults.removeObject(forKey: "configPath")
        let profiles = directory.appendingPathComponent("own-profiles")
        let core = Core(defaults: defaults, profilesDirectory: profiles)
        XCTAssertEqual(core.profileNames, ["Default"])
        XCTAssertEqual(URL(fileURLWithPath: core.configPath).deletingLastPathComponent().standardizedFileURL, profiles.standardizedFileURL)
        XCTAssertEqual(try String(contentsOfFile: core.configPath, encoding: .utf8), Core.starterConfig)
    }

    @MainActor
    func testIsolatedModelDoesNotDiscoverProcessesOrReplaceLicenseOwner() async throws {
        let previous = LicenseManager.shared.onLapse
        defer { LicenseManager.shared.onLapse = previous }
        var ownerNotified = false
        LicenseManager.shared.onLapse = { ownerNotified = true }

        let core = makeCore()
        XCTAssertFalse(core.discovering)
        XCTAssertEqual(core.state, .stopped)
        // Yield to any initialization task before checking the application's hook.
        await Task.yield()
        LicenseManager.shared.onLapse?()
        XCTAssertTrue(ownerNotified, "An isolated model must preserve the application's license handler")
        XCTAssertFalse(core.isActive)
    }

    @MainActor func testStoppedGlobalSelectionIncludesStandaloneNodesAndDiscardsRemovedPreference() throws {
        try "[Proxy]\nStandalone=ss,127.0.0.1,1,encrypt-method=aes-128-gcm,password=fixture\n[Rule]\nFINAL,DIRECT\n".write(to: source, atomically: true, encoding: .utf8)
        let core = Core(defaults: defaults, profilesDirectory: directory.appendingPathComponent("profiles"), discoverExisting: false)
        defaults.set("Removed", forKey: "routing.global." + core.configPath)
        XCTAssertEqual(core.menuGlobalRoute.selected, "DIRECT")
        XCTAssertTrue(core.menuGlobalRoute.options.contains("Standalone"))
        core.selectGlobal("Standalone")
        core.setMode("global")
        XCTAssertEqual(core.currentPolicyReference, "Standalone")
        core.setMode("direct")
        XCTAssertEqual(core.currentPolicyReference, "DIRECT")
        core.setMode("rule")
        XCTAssertEqual(core.currentPolicyReference, "DIRECT")
        XCTAssertEqual(core.menuGlobalRoute.selected, "Standalone")
        core.selectGlobal("Missing")
        XCTAssertEqual(core.menuGlobalRoute.selected, "Standalone")
    }

    @MainActor func testStoppedGlobalOptionsRespectPartialAndEmptyScopes() throws {
        let text = "[Proxy]\nA=http,127.0.0.1,1\nB=http,127.0.0.1,2\n[Rule]\nFINAL,DIRECT\n"
        try (text + "[Node Scope]\nnode=A\n").write(to: source, atomically: true, encoding: .utf8)
        let core=Core(defaults: defaults,profilesDirectory: directory.appendingPathComponent("profiles"))
        XCTAssertEqual(core.menuGlobalRoute.options,["A","DIRECT"])
        core.selectGlobal("B")
        XCTAssertEqual(core.menuGlobalRoute.selected,"DIRECT")
        core.selectGlobal("A")
        XCTAssertEqual(core.menuGlobalRoute.selected,"A")
        try (text + "[Node Scope]\n").write(to: URL(fileURLWithPath:core.configPath), atomically:true, encoding:.utf8)
        XCTAssertEqual(core.menuGlobalRoute.options,["DIRECT"])
        XCTAssertEqual(core.menuGlobalRoute.selected,"DIRECT")
        try text.write(to: URL(fileURLWithPath:core.configPath), atomically:true, encoding:.utf8)
        XCTAssertTrue(core.menuGlobalRoute.options.contains("B"))
        try (text.replacingOccurrences(of:"FINAL,DIRECT",with:"FINAL,B") + "[Node Scope]\n").write(to: URL(fileURLWithPath:core.configPath),atomically:true,encoding:.utf8)
        core.globalRoute = nil
        core.refreshSummary()
        XCTAssertEqual(core.menuGlobalRoute.options,["DIRECT","REJECT"])
        XCTAssertEqual(core.menuGlobalRoute.selected,"REJECT")
    }

    @MainActor
    func testMigrationSwitchAndRelaunchUseSelectedFileAndSummary() async throws {
        let core = makeCore()
        XCTAssertNil(core.lastActionError)
        XCTAssertEqual(core.activeProfileName, "Default")
        XCTAssertEqual(core.profileNames, ["Default"])
        XCTAssertEqual(URL(fileURLWithPath: core.configPath).deletingLastPathComponent().lastPathComponent, "profiles")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))

        let work = "[General]\napi-listen = 127.0.0.1:6180\nhttp-listen = 127.0.0.1:6182\n"
        try core.createProfile(name: "Work", contents: work)
        try await core.switchProfile(to: "Work")
        XCTAssertEqual(core.activeProfileName, "Work")
        XCTAssertEqual(core.readConfig(), work)
        XCTAssertEqual(core.summary.apiPort, 6180)
        XCTAssertEqual(core.summary.httpListen, "127.0.0.1:6182")
        XCTAssertEqual(core.state, .stopped)
        XCTAssertEqual(defaults.string(forKey: "configPath"), core.configPath)
        XCTAssertEqual(defaults.string(forKey: ProfileStore.activeNameKey), "Work")

        let reopened = makeCore()
        XCTAssertEqual(reopened.configPath, core.configPath)
        XCTAssertEqual(reopened.activeProfileName, "Work")
        XCTAssertEqual(reopened.readConfig(), work)
    }

    @MainActor
    func testRenameActiveUpdatesCorePathAndDeleteProtection() async throws {
        let core = makeCore()
        let original = core.readConfig()
        let oldPath = core.configPath
        try await core.renameProfile("Default", to: "Home")
        XCTAssertEqual(core.activeProfileName, "Home")
        XCTAssertEqual(URL(fileURLWithPath: core.configPath).lastPathComponent, "Home.conf")
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldPath))
        XCTAssertEqual(core.readConfig(), original)
        XCTAssertEqual(core.profileNames, ["Home"])
        XCTAssertEqual(makeCore().activeProfileName, "Home")
        XCTAssertThrowsError(try core.deleteProfile("Home"))

        try core.duplicateProfile("Home", as: "Copy")
        try await core.switchProfile(to: "Copy")
        try core.deleteProfile("Home")
        XCTAssertEqual(core.profileNames, ["Copy"])
        XCTAssertEqual(core.readConfig(), original)
    }

    @MainActor
    func testFailedSwitchLeavesCorePathAndSelectionUnchanged() async throws {
        let core = makeCore()
        let path = core.configPath
        do {
            try await core.switchProfile(to: "missing")
            XCTFail("Missing profile must fail")
        } catch {}
        XCTAssertEqual(core.configPath, path)
        XCTAssertEqual(core.activeProfileName, "Default")
        XCTAssertEqual(core.summary.apiPort, 6170)
        XCTAssertEqual(defaults.string(forKey: ProfileStore.activeNameKey), "Default")
    }
}

extension CoreProfileTests {
    @MainActor
    func testSwitchingRestoresEachProfilesMenuMeasurementsAndOutboundMode() async throws {
        let core = Core(defaults: defaults, profilesDirectory: directory.appendingPathComponent("profiles"), discoverExisting: false)
        try core.createProfile(name: "Work", contents: "[Rule]\nFINAL,Proxy\n")
        let shared = PolicyGroup(group: "Proxy", type: "select", selected: "HK", options: [GroupOption(name: "HK", latencyMs: nil)])
        core.updateGroups([shared])
        core.recordMeasurement(NodeTestResult(node: "HK", outbound: "HK", ok: true, connectMs: 1, latencyMs: 123, status: 204, error: nil), for: "HK")
        core.setMode("global")
        core.selectGlobal("HK")
        try await core.switchProfile(to: "Work")
        XCTAssertTrue(core.policyGroups.isEmpty)
        XCTAssertNil(core.nodeLatencies["HK"], "Same-named nodes from another profile must not leak into this profile")
        XCTAssertEqual(core.mode, "rule")
        core.updateGroups([shared])
        core.recordMeasurement(NodeTestResult(node: "HK", outbound: "HK", ok: true, connectMs: 1, latencyMs: 456, status: 204, error: nil), for: "HK")
        core.setMode("direct")
        try await core.switchProfile(to: "Default")
        XCTAssertEqual(core.nodeLatencies["HK"], 123)
        XCTAssertEqual(core.policyGroups.first?.selected, "HK")
        XCTAssertEqual(core.mode, "global")
        XCTAssertEqual(core.menuGlobalRoute.selected, "HK")
        XCTAssertEqual(core.networkLatency, 123)
        try await core.switchProfile(to: "Work")
        XCTAssertEqual(core.nodeLatencies["HK"], 456)
        XCTAssertEqual(core.mode, "direct")
        core.recordMeasurement(NodeTestResult(node: "DIRECT", outbound: "DIRECT", ok: true, connectMs: 1, latencyMs: 42, status: 204, error: nil), for: "DIRECT")
        XCTAssertEqual(core.networkLatency, 42)
    }

    @MainActor
    func testCopyDraftSwitchWritesTargetAndPreservesSourceOnDiskAndRelaunch() async throws {
        let core = makeCore()
        let sourcePath = core.configPath
        let original = core.readConfig()
        try core.createProfile(name: "Work", contents: "[Rule]\nFINAL,REJECT\n")
        let draft = original + "[Rule]\nDOMAIN,edited.example,DIRECT\nFINAL,DIRECT\n"
        try await core.copyDraftAndSwitch(to: "Work", text: draft, check: { _ in nil })
        XCTAssertEqual(core.activeProfileName, "Work")
        XCTAssertEqual(core.readConfig(), draft)
        XCTAssertEqual(try String(contentsOfFile: sourcePath, encoding: .utf8), original)
        XCTAssertEqual(makeCore().readConfig(), draft)
    }

    @MainActor
    func testInvalidDraftDoesNotOverwriteEitherProfileOrChangeSelection() async throws {
        let core = makeCore()
        let sourcePath = core.configPath
        let original = core.readConfig()
        let target = "[Rule]\nFINAL,REJECT\n"
        try core.createProfile(name: "Work", contents: target)
        do {
            try await core.copyDraftAndSwitch(to: "Work", text: "invalid", check: { _ in "line 1: invalid rule" })
            XCTFail("Invalid draft must fail")
        } catch { XCTAssertEqual(error.localizedDescription, "line 1: invalid rule") }
        XCTAssertEqual(core.configPath, sourcePath)
        XCTAssertEqual(core.readConfig(), original)
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("profiles/Work.conf"), encoding: .utf8), target)
    }

    @MainActor
    func testStartupValidationFailureShowsEventAndAppLogWithoutLaunching() async {
        let core = makeCore()
        await core.startValidated { _, path in
            XCTAssertEqual(path, core.configPath)
            XCTAssertTrue(core.validatingStart)
            return "error: line 7: unknown policy Missing\n@problem {\"code\":\"config.line\",\"line\":7,\"raw\":\"line 7: unknown policy Missing\"}"
        }
        XCTAssertFalse(core.isActive)
        XCTAssertFalse(core.validatingStart)
        XCTAssertTrue(core.lastActionError?.hasPrefix("启动失败：error: line 7: unknown policy Missing") == true)
        XCTAssertEqual(core.logs.last?.level, "ERROR")
        XCTAssertEqual(core.logs.last?.message, core.lastActionError)
        XCTAssertNil(core.problemNotice)
        XCTAssertEqual(core.events.items.first?.title, "启动未完成")
        XCTAssertEqual(core.events.items.first?.hint, "配置第 7 行有误，unknown policy Missing")
        core.events.markRead()
        await core.startValidated { _, _ in "error: line 7: unknown policy Missing" }
        XCTAssertNil(core.problemNotice)
        XCTAssertEqual(core.events.unreadCount, 1, "An explicit validation retry must record its failure again")
    }

    @MainActor
    func testTakeoverRejectsOverlappingChangesAndReleasesBusyStateOnFailure() async {
        let core = Core(defaults: defaults, profilesDirectory: directory.appendingPathComponent("profiles"), discoverExisting: false)
        var writes = 0
        let actions = TakeoverActions(prepare: {
            XCTAssertTrue(core.takeoverBusy)
            let rejected = await core.changeTakeover(to: .enhanced)
            XCTAssertEqual(rejected, "正在切换代理模式，稍后重试")
            throw APIError(message: "helper unavailable")
        }, validate: { _ in XCTFail("No validation after failed helper check") },
        save: { _, _ in writes += 1 }, start: { XCTFail("No startup") }, stop: { XCTFail("No shutdown") }, proxy: { _ in XCTFail("No proxy change") })
        let error = await core.changeTakeover(to: .system, actions: actions)
        XCTAssertTrue(error?.contains("helper unavailable") == true)
        XCTAssertEqual(writes, 0)
        XCTAssertFalse(core.takeoverBusy)
        XCTAssertFalse(core.systemProxyOn)
    }

    @MainActor
    func testEnhancedRequestImmediatelyUpdatesPresentationAndRollsBackOnFailure() async throws {
        let core = Core(defaults: defaults, profilesDirectory: directory.appendingPathComponent("profiles"), discoverExisting: false)
        let actions = TakeoverActions(prepare: {
            try await Task.sleep(for: .milliseconds(50))
            throw APIError(message: "helper unavailable")
        }, validate: { _ in XCTFail("Validation must not run") },
           save: { _, _ in XCTFail("Config must not change") },
           start: { XCTFail("Core must not start") }, stop: { XCTFail("Core must not stop") },
           proxy: { _ in XCTFail("Proxy must not change") })
        let request = try XCTUnwrap(core.requestEnhancedMode(true, actions: actions))
        let pendingID = try XCTUnwrap(core.pendingTakeover?.id)
        XCTAssertTrue(core.displayedEnhancedModeOn)
        XCTAssertTrue(core.displayedSystemProxyOn)
        XCTAssertEqual(core.displayedCoreState, .running)
        XCTAssertFalse(core.enhancedModeOn)
        XCTAssertTrue(core.takeoverBusy)
        XCTAssertFalse(core.canToggleTakeover)
        XCTAssertTrue(core.canRequestTakeover)
        XCTAssertEqual(core.pendingTakeover?.control, .enhancedMode)
        let menuPending = MenuBarState(core: core, diagnostics: .shared)
        XCTAssertTrue(menuPending.enhancedMode)
        XCTAssertTrue(menuPending.systemProxyOn)
        XCTAssertFalse(menuPending.canSetSystemProxy)
        XCTAssertEqual(core.pendingTakeover?.id, pendingID)
        await request.value
        XCTAssertNil(core.pendingTakeover)
        XCTAssertFalse(core.displayedEnhancedModeOn)
        XCTAssertFalse(core.displayedSystemProxyOn)
        XCTAssertEqual(core.displayedCoreState, .stopped)
        XCTAssertFalse(MenuBarState(core: core, diagnostics: .shared).enhancedMode)
        XCTAssertFalse(core.takeoverBusy)
        XCTAssertTrue(core.canToggleTakeover)
        XCTAssertTrue(core.lastActionError?.contains("helper unavailable") == true)
    }

    @MainActor
    func testAutomaticStartupUsesQueueAndManualStopSupersedesIt() async throws {
        let core = Core(defaults: defaults, profilesDirectory: directory.appendingPathComponent("profiles"), discoverExisting: false)
        core.autoStart = true
        var preparing = false
        var changes = 0
        let actions = TakeoverActions(prepare: {
            preparing = true
            try await Task.sleep(for: .milliseconds(60))
        }, validate: { _ in }, save: { _, _ in changes += 1 }, start: { changes += 1 },
           stop: { changes += 1 }, proxy: { _ in changes += 1 })
        core.requestAutoStart(actions: actions)
        XCTAssertNotNil(core.pendingTakeover)
        for _ in 0..<100 where !preparing { await Task.yield() }
        XCTAssertTrue(preparing)
        let worker = try XCTUnwrap(core.requestEnhancedMode(false, actions: actions))
        XCTAssertEqual(core.pendingTakeover?.target, .off)
        await worker.value
        XCTAssertNil(core.pendingTakeover)
        XCTAssertNil(core.lastActionError)
        XCTAssertEqual(changes, 0)
    }

    @MainActor
    func testLaterClickReplacesEnhancedRequestBeforeNetworkChanges() async throws {
        let core = Core(defaults: defaults, profilesDirectory: directory.appendingPathComponent("profiles"), discoverExisting: false)
        var preparing = false
        var networkChanges = 0
        let actions = TakeoverActions(prepare: {
            preparing = true
            try await Task.sleep(for: .milliseconds(60))
        }, validate: { _ in }, save: { _, _ in networkChanges += 1 },
           start: { networkChanges += 1 }, stop: { networkChanges += 1 },
           proxy: { _ in networkChanges += 1 })
        let worker = try XCTUnwrap(core.requestEnhancedMode(true, actions: actions))
        for _ in 0..<100 where !preparing { await Task.yield() }
        XCTAssertTrue(preparing)
        XCTAssertTrue(core.canRequestTakeover)
        XCTAssertNotNil(core.requestEnhancedMode(false, actions: actions))
        XCTAssertEqual(core.pendingTakeover?.target, .off)
        XCTAssertFalse(core.displayedEnhancedModeOn)
        XCTAssertEqual(core.displayedCoreState, .stopped)
        await worker.value
        XCTAssertEqual(networkChanges, 0)
        XCTAssertNil(core.pendingTakeover)
        XCTAssertFalse(core.takeoverBusy)
        XCTAssertNil(core.lastActionError)
    }

    @MainActor func testEnhancedDisableUsesPersistedPriorModeAndDefaultsToOff() throws {
        let core = Core(defaults: defaults, profilesDirectory: directory.appendingPathComponent("profiles"), discoverExisting: false)
        XCTAssertEqual(core.enhancedModeReturnTarget, .off)
        defaults.set(TakeoverMode.system.rawValue, forKey: Core.enhancedModeReturnKey)
        XCTAssertEqual(core.enhancedModeReturnTarget, .system)
        defaults.set(TakeoverMode.off.rawValue, forKey: Core.enhancedModeReturnKey)
        XCTAssertEqual(core.enhancedModeReturnTarget, .off)
        defaults.set(TakeoverMode.enhanced.rawValue, forKey: Core.enhancedModeReturnKey)
        XCTAssertEqual(core.enhancedModeReturnTarget, .off, "A damaged prior-mode preference must not re-enable enhanced mode")
    }
}

extension CoreProfileTests {
    /// Results arriving together are applied in one pass: the number of change
    /// notifications does not grow with the number of nodes.
    @MainActor
    func testNodeResultsArrivingTogetherAreAppliedInOnePass() throws {
        let core = Core(defaults: defaults, profilesDirectory: directory.appendingPathComponent("profiles"), discoverExisting: false)
        let names = (1...40).map { "N\($0)" }
        core.updateGroups([PolicyGroup(group: "Proxy", type: "select", selected: "N1", options: names.map { GroupOption(name: $0, latencyMs: nil) })])
        var tokens: [String: UUID] = [:]
        for name in names {
            let token = UUID()
            tokens[name] = token
            core.nodeTestTokens[name] = token
        }
        core.testingNodes = Set(names)
        for (index, name) in names.enumerated() {
            let failed = index == 0
            core.queueNodeResult(.init(node: name, token: tokens[name]!, path: core.configPath,
                result: NodeTestResult(node: name, outbound: name, ok: !failed, connectMs: 1, latencyMs: failed ? nil : 100 + index,
                                       status: failed ? nil : 204, error: failed ? "timed out" : nil),
                warning: failed ? "测试 N1 未完成：timed out" : nil, date: Date()))
        }
        // Count every write to what a view showing test state or groups reads. onChange fires
        // once per registration, so registering again inside it counts each write.
        let notifications = OSAllocatedUnfairLock(initialState: 0)
        Self.countNodeStateWrites(core, into: notifications)
        core.flushNodeResults()
        XCTAssertLessThanOrEqual(notifications.withLock { $0 }, 10, "40 results must not publish per node")
        XCTAssertTrue(core.testingNodes.isEmpty)
        XCTAssertTrue(core.nodeTestTokens.isEmpty)
        XCTAssertEqual(core.nodeLatencies["N1"], -1)
        XCTAssertEqual(core.nodeLatencies["N40"], 139)
        XCTAssertEqual(core.policyGroups.first?.options.last?.latencyMs, 139)
        XCTAssertEqual(core.nodeTests["N1"]?.error, "timed out")
    }

    /// A result for a test that was replaced or belongs to another profile is dropped.
    @MainActor
    func testStaleNodeResultsAreDropped() throws {
        let core = Core(defaults: defaults, profilesDirectory: directory.appendingPathComponent("profiles"), discoverExisting: false)
        core.nodeTestTokens["HK"] = UUID()
        core.testingNodes = ["HK"]
        core.queueNodeResult(.init(node: "HK", token: UUID(), path: core.configPath,
            result: NodeTestResult(node: "HK", outbound: "HK", ok: true, connectMs: 1, latencyMs: 5, status: 204, error: nil),
            warning: nil, date: Date()))
        core.flushNodeResults()
        XCTAssertNil(core.nodeLatencies["HK"])
        XCTAssertEqual(core.testingNodes, ["HK"], "the newer test is still running")
    }
}
