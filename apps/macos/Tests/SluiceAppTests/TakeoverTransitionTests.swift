import SluiceHelperShared
import XCTest
@testable import SluiceApp

@MainActor final class TakeoverTransitionTests: XCTestCase {
    private let normal = "[General]\nenhanced-mode = false\nhttp-listen = 127.0.0.1:6252\napi-listen = 127.0.0.1:6170\n"
    @MainActor private final class Fixture {
        var events: [String] = []
        var config: String
        var failures: [String: Int] = [:]
        init(_ config: String) { self.config = config }
        func step(_ name: String) throws {
            events.append(name)
            if let left = failures[name], left > 0 { failures[name] = left - 1; throw APIError(message: "fixture \(name)") }
        }
        var actions: TakeoverActions {
            TakeoverActions(prepare: { try self.step("prepare") }, validate: { _ in try self.step("validate") }, save: { text, expected in
                XCTAssertEqual(self.config, expected)
                try self.step("save")
                self.config = text
            }, start: { try self.step("start") }, stop: { try self.step("stop") }, proxy: { on in try self.step(on ? "proxy-on" : "proxy-off") })
        }
    }

    func testOpeningSystemProxyStartsOnceThenAppliesProxy() async throws {
        let f = Fixture(normal)
        try await TakeoverTransition.run(from: .init(config: normal, running: false, enhanced: false, proxy: false), to: .system, using: f.actions)
        XCTAssertEqual(f.events, ["prepare", "start", "proxy-on"])
    }
    func testOpeningEnhancedModeStartsOnceAndIncludesSystemProxy() async throws {
        let f = Fixture(normal)
        try await TakeoverTransition.run(from: .init(config: normal, running: false, enhanced: false, proxy: false), to: .enhanced, using: f.actions)
        XCTAssertEqual(f.events, ["prepare", "validate", "save", "start", "proxy-on"])
        XCTAssertTrue(ConfigSummary(text: f.config).enhancedMode)
    }
    func testModeSwitchWaitsForStopBeforeWritingAndStarting() async throws {
        for enhanced in [false, true] {
            let config = ConfigText.setGeneral("enhanced-mode", enhanced ? "true" : "false", in: normal)
            let f = Fixture(config)
            try await TakeoverTransition.run(from: .init(config: config, running: true, enhanced: enhanced, proxy: true), to: enhanced ? .system : .enhanced, using: f.actions)
            XCTAssertEqual(f.events, ["prepare", "validate", "proxy-off", "stop", "save", "start", "proxy-on"])
            XCTAssertEqual(ConfigSummary(text: f.config).enhancedMode, !enhanced)
        }
    }
    func testTurningOffEnhancedStopsDirectlyWithoutStartingAnIntermediateNormalCore() async throws {
        let f = Fixture(normal)
        try await TakeoverTransition.run(from: .init(config: normal, running: true, enhanced: true, proxy: true), to: .off, using: f.actions)
        XCTAssertEqual(f.events, ["prepare", "proxy-off", "stop"])
    }
    func testSystemProxyToggleKeepsNormalCoreWarm() async throws {
        let f = Fixture(normal)
        try await TakeoverTransition.run(from: .init(config: normal, running: true, enhanced: false, proxy: true),
                                         to: .off, keepCoreOnDisable: true, using: f.actions)
        XCTAssertEqual(f.events, ["prepare", "proxy-off"])
        f.events.removeAll()
        try await TakeoverTransition.run(from: .init(config: normal, running: true, enhanced: false, proxy: false),
                                         to: .system, using: f.actions)
        XCTAssertEqual(f.events, ["prepare", "proxy-on"])
    }
    func testHelperAndValidationFailuresDoNotTouchWorkingMode() async {
        for failure in ["prepare", "validate"] {
            let f = Fixture(normal); f.failures[failure] = 1
            do {
                try await TakeoverTransition.run(from: .init(config: normal, running: true, enhanced: false, proxy: true), to: .enhanced, using: f.actions)
                XCTFail("Expected fixture failure")
            } catch {}
            XCTAssertEqual(f.events, failure == "prepare" ? ["prepare"] : ["prepare", "validate"])
            XCTAssertEqual(f.config, normal)
        }
    }
    func testFailedEnhancedStartupRestoresConfigAndPreviousModeBeforeProxy() async {
        let f = Fixture(normal); f.failures["start"] = 1
        do {
            try await TakeoverTransition.run(from: .init(config: normal, running: true, enhanced: false, proxy: true), to: .enhanced, using: f.actions)
            XCTFail("Expected startup failure")
        } catch {}
        XCTAssertEqual(f.events, ["prepare", "validate", "proxy-off", "stop", "save", "start", "stop", "save", "start", "proxy-on"])
        XCTAssertEqual(f.config, normal)
    }
    func testFailedRecoveryLeavesProxyOffInsteadOfPointingAtDeadListener() async {
        let f = Fixture(normal); f.failures["start"] = 2
        do {
            try await TakeoverTransition.run(from: .init(config: normal, running: true, enhanced: false, proxy: true), to: .enhanced, using: f.actions)
            XCTFail("Expected startup failure")
        } catch { XCTAssertTrue(error.localizedDescription.contains("恢复未完成")) }
        XCTAssertTrue(f.events.contains("proxy-off"))
        XCTAssertLessThan(f.events.lastIndex(of: "proxy-off")!, f.events.lastIndex(of: "start")!)
        XCTAssertFalse(f.events.contains("proxy-on"))
    }
    func testFailedFirstEnableCleansUpCoreAndDoesNotCommitEnhancedConfig() async {
        let f = Fixture(normal); f.failures["proxy-on"] = 1
        do {
            try await TakeoverTransition.run(from: .init(config: normal, running: false, enhanced: false, proxy: false), to: .enhanced, using: f.actions)
            XCTFail("Expected proxy failure")
        } catch {}
        XCTAssertEqual(f.events, ["prepare", "validate", "save", "start", "proxy-on", "proxy-off", "stop", "save"])
        XCTAssertEqual(f.config, normal)
    }
    func testAlreadyOffDoesNotAskForAuthorization() async throws {
        let f = Fixture(normal)
        try await TakeoverTransition.run(from: .init(config: normal, running: false, enhanced: false, proxy: false), to: .off, using: f.actions)
        XCTAssertTrue(f.events.isEmpty)
    }

    func testDisablingEnhancedRestoresOffAndSavesNormalModeWithoutStartingAnotherCore() async throws {
        let enhanced = ConfigText.setGeneral("enhanced-mode", "true", in: normal)
        let f = Fixture(enhanced)
        try await TakeoverTransition.run(from: .init(config: enhanced, running: true, enhanced: true, proxy: true),
                                         to: .off, clearEnhancedModeOnStop: true, using: f.actions)
        XCTAssertEqual(f.events, ["prepare", "proxy-off", "stop", "save"])
        XCTAssertFalse(ConfigSummary(text: f.config).enhancedMode)
    }

    func testDisablingFailedEnhancedModeClearsSavedSettingWithoutHelperAuthorization() async throws {
        let enhanced = ConfigText.setGeneral("enhanced-mode", "true", in: normal)
        let f = Fixture(enhanced)
        try await TakeoverTransition.run(from: .init(config: enhanced, running: false, enhanced: false, proxy: false),
                                         to: .off, clearEnhancedModeOnStop: true, using: f.actions)
        XCTAssertEqual(f.events, ["save"])
        XCTAssertFalse(ConfigSummary(text: f.config).enhancedMode)
    }
    func testFailedRecoveryProxyReleaseKeepsTheListenerAlive() async {
        let f = Fixture(normal)
        f.failures["proxy-on"] = 1
        f.failures["proxy-off"] = 2
        do {
            try await TakeoverTransition.run(from: .init(config: normal, running: false, enhanced: false, proxy: false), to: .system, using: f.actions)
            XCTFail("Expected proxy failure")
        } catch { XCTAssertTrue(error.localizedDescription.contains("恢复未完成")) }
        XCTAssertEqual(f.events, ["prepare", "start", "proxy-on", "proxy-off", "proxy-off"])
        XCTAssertFalse(f.events.contains("stop"), "Keep the listener alive if proxy cleanup cannot be confirmed")
    }
    func testAlreadyActiveModeDoesNotValidateRestartOrRewriteNetworkSettings() async throws {
        for enhanced in [false, true] {
            let f = Fixture(normal)
            try await TakeoverTransition.run(from: .init(config: normal, running: true, enhanced: enhanced, proxy: true),
                                             to: enhanced ? .enhanced : .system, using: f.actions)
            XCTAssertTrue(f.events.isEmpty)
        }
    }
    func testWakeRecoveryRestartsEnhancedCoreWithoutNetworkDependentValidation() async throws {
        let enhanced = ConfigText.setGeneral("enhanced-mode", "true", in: normal)
        let f = Fixture(enhanced)
        try await TakeoverTransition.run(from: .init(config: enhanced, running: true, enhanced: true, proxy: true),
                                         to: .enhanced, forceRestart: true, using: f.actions)
        XCTAssertEqual(f.events, ["prepare", "proxy-off", "stop", "start", "proxy-on"])
    }
    func testSupersededModeSwitchStopsBeforeRestartOnlyWhenStillRequested() async throws {
        let f = Fixture(normal)
        var current = true
        var actions = f.actions
        actions.proxy = { on in
            try f.step(on ? "proxy-on" : "proxy-off")
            if !on { current = false }
        }
        let applied = try await TakeoverTransition.run(
            from: .init(config: normal, running: true, enhanced: false, proxy: true),
            to: .enhanced, isCurrent: { current }, using: actions)
        XCTAssertFalse(applied)
        XCTAssertEqual(f.events, ["prepare", "validate", "proxy-off"])
    }
    func testSupersededStartupDoesNotEnableOldProxyMode() async throws {
        let f = Fixture(normal)
        var current = true
        var actions = f.actions
        actions.start = {
            try f.step("start")
            current = false
        }
        let applied = try await TakeoverTransition.run(
            from: .init(config: normal, running: false, enhanced: false, proxy: false),
            to: .enhanced, isCurrent: { current }, using: actions)
        XCTAssertFalse(applied)
        XCTAssertEqual(f.events, ["prepare", "validate", "save", "start"])
    }
    func testStaleProxyIsReleasedBeforeRestartingStoppedCore() async throws {
        let f = Fixture(normal)
        try await TakeoverTransition.run(from: .init(config: normal, running: false, enhanced: false, proxy: true),
                                         to: .system, using: f.actions)
        XCTAssertEqual(f.events, ["prepare", "proxy-off", "start", "proxy-on"])
    }
    func testFailedStaleProxyRecoveryLeavesNetworkProxyOff() async {
        let f = Fixture(normal); f.failures["start"] = 1
        do {
            try await TakeoverTransition.run(from: .init(config: normal, running: false, enhanced: false, proxy: true),
                                             to: .system, using: f.actions)
            XCTFail("Expected startup failure")
        } catch {}
        XCTAssertEqual(f.events, ["prepare", "proxy-off", "start", "stop"])
        XCTAssertFalse(f.events.contains("proxy-on"))
    }
    func testFailureToReleaseProxyDoesNotStopTheWorkingCore() async {
        let f = Fixture(normal); f.failures["proxy-off"] = 1
        do {
            try await TakeoverTransition.run(from: .init(config: normal, running: true, enhanced: false, proxy: true), to: .enhanced, using: f.actions)
            XCTFail("Expected failed proxy release")
        } catch {}
        XCTAssertFalse(f.events.contains("stop"))
        XCTAssertFalse(f.events.contains("start"))
        XCTAssertEqual(f.events.last, "proxy-on")
        XCTAssertEqual(f.config, normal)
    }

    func testBusyBeforeFirstProxyWriteLeavesRunningModeAlone() async {
        let f = Fixture(normal)
        var actions = f.actions
        actions.proxy = { on in
            try f.step(on ? "proxy-on" : "proxy-off")
            throw SystemProxyPreferencesBusy()
        }
        do {
            try await TakeoverTransition.run(from: .init(config: normal, running: true, enhanced: false, proxy: true), to: .enhanced, using: actions)
            XCTFail("Expected a busy lock")
        } catch {
            XCTAssertEqual(error.localizedDescription, SystemProxyPreferencesBusy.reply)
        }
        XCTAssertEqual(f.events, ["prepare", "validate", "proxy-off"])
        XCTAssertEqual(f.config, normal)
    }

    func testBusyAfterOldProxyWasReleasedRestoresOriginalMode() async {
        let f = Fixture(normal)
        var actions = f.actions
        actions.proxy = { on in
            try f.step(on ? "proxy-on" : "proxy-off")
            if on && ConfigSummary(text: f.config).enhancedMode { throw SystemProxyPreferencesBusy() }
        }
        do {
            try await TakeoverTransition.run(from: .init(config: normal, running: true, enhanced: false, proxy: true), to: .enhanced, using: actions)
            XCTFail("Expected a busy lock")
        } catch {
            XCTAssertEqual(error.localizedDescription, SystemProxyPreferencesBusy.reply)
        }
        XCTAssertEqual(f.events, ["prepare", "validate", "proxy-off", "stop", "save", "start", "proxy-on", "stop", "save", "start", "proxy-on"])
        XCTAssertEqual(f.config, normal)
    }
    func testMixedProxyConfigurationIsRepairedWithoutRestartingSameMode() async throws {
        let f = Fixture(normal)
        try await TakeoverTransition.run(from: .init(config: normal, running: true, enhanced: false, proxy: true, proxyComplete: false),
                                         to: .system, using: f.actions)
        XCTAssertEqual(f.events, ["prepare", "proxy-on"])
    }
    func testStopFailureDoesNotStartOverTheStillRunningCoreOrReenableProxy() async {
        let f = Fixture(normal); f.failures["stop"] = 2
        do {
            try await TakeoverTransition.run(from: .init(config: normal, running: true, enhanced: false, proxy: true), to: .enhanced, using: f.actions)
            XCTFail("Expected stop failure")
        } catch { XCTAssertTrue(error.localizedDescription.contains("恢复未完成")) }
        XCTAssertFalse(f.events.contains("start"))
        XCTAssertFalse(f.events.contains("save"))
        XCTAssertFalse(f.events.contains("proxy-on"))
        XCTAssertEqual(f.config, normal)
    }
    func testProxyCommitAndRollbackUsePreparedTransportWithoutRegistration() async throws {
        var operations: [Bool] = []
        for enabled in [true, false, true] {
            try await SystemProxy.set(enabled: enabled, http: ("127.0.0.1", 6252), socks: nil, send: { on, http, socks in
                XCTAssertEqual(http?.1, 6252)
                XCTAssertNil(socks)
                operations.append(on)
            })
        }
        XCTAssertEqual(operations, [true, false, true])
    }
    func testBrokenProxyWithStoppedCoreIsNeverReenabledDuringRecovery() async {
        let f = Fixture(normal); f.failures["proxy-off"] = 1
        do {
            try await TakeoverTransition.run(from: .init(config: normal, running: false, enhanced: false, proxy: true), to: .off, using: f.actions)
            XCTFail("Expected failed disable")
        } catch {}
        XCTAssertEqual(f.events, ["prepare", "proxy-off", "proxy-off"])
        XCTAssertFalse(f.events.contains("proxy-on"))
    }
    func testControlAPISessionExplicitlyDisablesSystemAndAutomaticProxies() {
        let settings = APIClient.controlSession.configuration.connectionProxyDictionary
        for key in ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"] {
            XCTAssertEqual(settings?[key] as? Int, 0)
        }
    }
    func testToolTimeoutEndsWaitingInsteadOfLeavingSwitchBusy() async {
        let start = ContinuousClock.now
        let (status, message) = await runTool("/bin/sleep", ["5"], timeout: 0.1)
        XCTAssertEqual(status, 124)
        XCTAssertTrue(message.contains("超时"))
        XCTAssertLessThan(start.duration(to: .now), .seconds(3))
    }
}
