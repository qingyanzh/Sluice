import XCTest
@testable import SluiceApp

/// Covers the sleep/wake network-disconnect behaviour: a disconnect caused by
/// system sleep must stop and resume the proxy silently, never raising the
/// problem sheet, while a user-directed failure still reports normally.
final class SleepWakeTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("test.conf")
        try "[General]\napi-listen = 127.0.0.1:6170\nhttp-listen = 127.0.0.1:6252\nenhanced-mode = false\n[Rule]\nFINAL,DIRECT\n"
            .write(to: source, atomically: true, encoding: .utf8)
        suite = "SleepWakeTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(source.path, forKey: "configPath")
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: directory)
    }

    @MainActor private func makeCore() -> Core {
        Core(defaults: defaults, profilesDirectory: directory.appendingPathComponent("profiles"), discoverExisting: false)
    }

    @MainActor
    func testSilentAutomaticRecoveryFailureStaysQuiet() async {
        let core = makeCore()
        let actions = TakeoverActions(prepare: { throw APIError(message: "helper unavailable") },
                                      validate: { _ in XCTFail("validate must not run") },
                                      save: { _, _ in XCTFail("save must not run") },
                                      start: { XCTFail("start must not run") },
                                      stop: { XCTFail("stop must not run") },
                                      proxy: { _ in XCTFail("proxy must not run") })
        let error = await core.changeTakeover(to: .system, actions: actions, silent: true)
        XCTAssertTrue(error?.contains("helper unavailable") == true)
        XCTAssertNil(core.lastActionError)
        XCTAssertNil(core.problemNotice)
    }

    @MainActor
    func testUserActionFailureAppearsInEvents() async {
        let core = makeCore()
        let actions = TakeoverActions(prepare: { throw APIError(message: "helper unavailable") },
                                      validate: { _ in XCTFail("validate must not run") },
                                      save: { _, _ in XCTFail("save must not run") },
                                      start: { XCTFail("start must not run") },
                                      stop: { XCTFail("stop must not run") },
                                      proxy: { _ in XCTFail("proxy must not run") })
        let error = await core.changeTakeover(to: .system, actions: actions)
        XCTAssertTrue(error?.contains("helper unavailable") == true)
        XCTAssertTrue(core.lastActionError?.contains("helper unavailable") == true)
        XCTAssertNil(core.problemNotice)
        XCTAssertFalse(core.events.items.isEmpty)
    }

    @MainActor
    func testFailedRollbackNeedsAttentionEvenDuringSilentRecovery() async {
        let core = makeCore()
        let actions = TakeoverActions(prepare: {}, validate: { _ in }, save: { _, _ in },
                                      start: {}, stop: {}, proxy: { enabled in
            throw APIError(message: enabled ? "switch failed" : "restore failed")
        })
        let error = await core.changeTakeover(to: .system, actions: actions, silent: true)
        XCTAssertTrue(error?.contains("恢复未完成") == true)
        XCTAssertNil(core.lastActionError, "Silent recovery still avoids ordinary action banners")
        XCTAssertEqual(core.problemNotice?.notice.reason?.hasPrefix("网络设置尚未恢复"), true)
        XCTAssertEqual(core.events.items.first?.level, .critical)
    }

    @MainActor
    func testSleepWakeAroundIdleCoreRaisesNothing() {
        let core = makeCore()
        defer { core.systemWillSleep() } // Cancel the debounced recovery before leaving the test.
        XCTAssertFalse(core.isActive)
        core.systemWillSleep()
        core.report(NoticeCatalog.notice(for: CoreProblem(code: "network.restore_failed")))
        XCTAssertNil(core.lastActionError)
        XCTAssertNil(core.problemNotice)
        core.systemDidWake()
        XCTAssertNil(core.lastActionError)
        XCTAssertNil(core.problemNotice)
    }

    func testReturningToTheSameNetworkAfterSleepIsNotANetworkChange() {
        let home = "satisfied:en0:192.168.1.1"
        XCTAssertFalse(SleepPaths.isNewNetwork("unsatisfied::", satisfied: false, beforeSleep: home), "the drop during sleep")
        XCTAssertFalse(SleepPaths.isNewNetwork(home, satisfied: true, beforeSleep: home), "back on the same network")
        XCTAssertTrue(SleepPaths.isNewNetwork("satisfied:en0:10.0.0.1", satisfied: true, beforeSleep: home), "woke on another network")
        XCTAssertTrue(SleepPaths.isNewNetwork(home, satisfied: true, beforeSleep: nil), "a network that was not there before")
    }

    @MainActor
    func testSleepNoLongerSwitchesTheTakeoverOff() {
        let core = makeCore()
        defer { core.systemWillSleep() }
        core.systemWillSleep()
        XCTAssertFalse(core.takeoverBusy, "sleep starts no takeover change")
        XCTAssertFalse(core.logs.contains { $0.message.contains("暂停代理") })
        core.systemDidWake()
    }
}
