import SluiceHelperShared
import SystemConfiguration
import XCTest
@testable import SluiceHelper

final class HelperSystemProxyTests: XCTestCase {
    func testContendedLockReopensPreferencesUntilAcquired() throws {
        var opened = 0
        var delays: [TimeInterval] = []
        let session = try HelperSystemProxy.lockPreferences(open: {
            opened += 1
            return opened
        }, lock: { session in
            switch session {
            case 1: Int32(kSCStatusPrefsBusy)
            case 2: Int32(kSCStatusStale)
            default: nil
            }
        }, wait: { delays.append($0) })
        XCTAssertEqual(session, 3)
        XCTAssertEqual(delays, [0.05, 0.1])
    }

    func testPersistentContentionHasABoundedWaitAndPermissionFailureDoesNotRetry() {
        var attempts = 0
        var delays: [TimeInterval] = []
        XCTAssertThrowsError(try HelperSystemProxy.lockPreferences(open: { () }, lock: { _ in
            attempts += 1
            return Int32(kSCStatusPrefsBusy)
        }, wait: { delays.append($0) })) {
            XCTAssertTrue($0 is SystemProxyPreferencesBusy)
        }
        XCTAssertEqual(attempts, 7)
        XCTAssertEqual(delays.reduce(0, +), 2.5, accuracy: 0.001)

        XCTAssertThrowsError(try HelperSystemProxy.lockPreferences(open: { () }, lock: { _ in
            Int32(kSCStatusAccessError)
        }, wait: { _ in XCTFail("A permission failure must fail immediately") })) {
            XCTAssertFalse($0 is SystemProxyPreferencesBusy)
        }
    }

    func testEnableUpdatesAllProtocolsAndPreservesUnrelatedPreferences() {
        let original: [String: Any] = ["ExceptionsList": ["*.local"], "ProxyAutoConfigEnable": 0, "HTTPEnable": 0]
        let config = HelperSystemProxy.configuration(original, enabled: true, httpHost: "127.0.0.1", httpPort: 6252, socksHost: "::1", socksPort: 6253)
        XCTAssertEqual(config["HTTPEnable"] as? Int, 1)
        XCTAssertEqual(config["HTTPSEnable"] as? Int, 1)
        XCTAssertEqual(config["SOCKSEnable"] as? Int, 1)
        XCTAssertEqual(config["HTTPProxy"] as? String, "127.0.0.1")
        XCTAssertEqual(config["HTTPSPort"] as? Int, 6252)
        XCTAssertEqual(config["SOCKSProxy"] as? String, "::1")
        XCTAssertEqual(config["SOCKSPort"] as? Int, 6253)
        XCTAssertEqual(config["ExceptionsList"] as? [String], ["*.local"] + HelperSystemProxy.localExceptions.filter { $0 != "*.local" })
        XCTAssertEqual(config["ExcludeSimpleHostnames"] as? Int, 1)
        XCTAssertEqual(original["HTTPEnable"] as? Int, 0)
    }

    func testLocalExceptionsAreAddedOnceAndTheUsersOwnStayFirst() throws {
        let original: [String: Any] = ["ExceptionsList": ["intranet.example", "10.0.0.0/8"]]
        let enabled = plan(original, enabled: true)
        let current = try XCTUnwrap(enabled.updates["wifi"])
        let list = try XCTUnwrap(current["ExceptionsList"] as? [String])
        XCTAssertEqual(Array(list.prefix(2)), ["intranet.example", "10.0.0.0/8"])
        XCTAssertEqual(list.count, Set(list).count)
        XCTAssertTrue(list.contains("192.168.0.0/16") && list.contains("fe80::/10"))
        // Taking over again (another listener, a reclaim) does not grow the list.
        let repeated = HelperSystemProxy.configuration(current, enabled: true, httpHost: "127.0.0.1", httpPort: 6252, socksHost: "", socksPort: 0)
        XCTAssertEqual(repeated["ExceptionsList"] as? [String], list)
        let restored = try XCTUnwrap(plan(current, snapshots: enabled.snapshots, enabled: false).updates["wifi"])
        XCTAssertEqual(restored["ExceptionsList"] as? [String], ["intranet.example", "10.0.0.0/8"])
        XCTAssertNil(restored["ExcludeSimpleHostnames"])
    }
    func testRejectsRemoteAddressesInvalidPortsAndCommandTextBeforeAccessingPreferences() {
        for (host, port) in [("1.2.3.4", 80), ("127.0.0.1; id", 80), ("127.0.0.1", -1), ("::1", 65536), ("", 80)] {
            XCTAssertThrowsError(try HelperSystemProxy.apply(enabled: true, httpHost: host, httpPort: port, socksHost: "", socksPort: 0))
        }
    }
    func testLegacyDisableOnlyTouchesMatchingEndpoints() {
        let original: [String: Any] = ["HTTPEnable": 1, "HTTPSEnable": 1, "SOCKSEnable": 1,
                                        "HTTPProxy": "127.0.0.1", "HTTPPort": 6252, "ExceptionsList": ["*.local"]]
        let off = HelperSystemProxy.configuration(original, enabled: false, httpHost: "127.0.0.1", httpPort: 6252, socksHost: "", socksPort: 0)
        XCTAssertEqual(off["HTTPEnable"] as? Int, 0)
        for key in ["HTTPSEnable", "SOCKSEnable"] { XCTAssertEqual(off[key] as? Int, 1) }
        XCTAssertEqual(off["HTTPPort"] as? Int, 6252)
        XCTAssertEqual(off["ExceptionsList"] as? [String], ["*.local"])
        let httpOnly = HelperSystemProxy.configuration(original, enabled: true, httpHost: "127.0.0.1", httpPort: 6252, socksHost: "", socksPort: 0)
        XCTAssertEqual(httpOnly["SOCKSEnable"] as? Int, 0)
    }

    private func plan(_ values: [String: Any], snapshots: [String: HelperSystemProxy.Snapshot] = [:], enabled: Bool) -> HelperSystemProxy.Plan {
        HelperSystemProxy.plan(services: [.init(id: "wifi", enabled: true, configuration: values)], snapshots: snapshots,
                               enabled: enabled, httpHost: "127.0.0.1", httpPort: 6252, socksHost: "127.0.0.1", socksPort: 6253)
    }

    func testTakeoverRestoresOriginalProxyPACAndAbsentFieldsAfterRepeatedEnable() throws {
        for original: [String: Any] in [[:], ["HTTPEnable": 1, "HTTPProxy": "old.example", "HTTPPort": 8080,
             "ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "https://example.test/proxy.pac", "ProxyAutoDiscoveryEnable": 1,
             "ExceptionsList": ["*.local"]]] {
            let enabled = plan(original, enabled: true)
            let current = try XCTUnwrap(enabled.updates["wifi"])
            XCTAssertEqual(current["ProxyAutoConfigEnable"] as? Int, 0)
            let repeated = plan(current, snapshots: enabled.snapshots, enabled: true)
            let restored = plan(current, snapshots: repeated.snapshots, enabled: false)
            XCTAssertTrue(NSDictionary(dictionary: try XCTUnwrap(restored.updates["wifi"])).isEqual(to: original))
            XCTAssertTrue(restored.snapshots.isEmpty)
        }
    }

    func testRestorationPreservesExternalChangesAndUnownedProxies() throws {
        let original: [String: Any] = ["HTTPEnable": 1, "HTTPProxy": "old.example", "HTTPPort": 8080]
        XCTAssertTrue(plan(original, enabled: false).updates.isEmpty)
        let enabled = plan(original, enabled: true)
        var changed = try XCTUnwrap(enabled.updates["wifi"])
        changed["HTTPProxy"] = "new.example"
        changed["HTTPPort"] = 9999
        changed["ExceptionsList"] = ["new.local"]
        let restored = try XCTUnwrap(plan(changed, snapshots: enabled.snapshots, enabled: false).updates["wifi"])
        XCTAssertEqual(restored["HTTPProxy"] as? String, "new.example")
        XCTAssertEqual(restored["HTTPPort"] as? Int, 9999)
        XCTAssertEqual(restored["ExceptionsList"] as? [String], ["new.local"])
        XCTAssertNil(restored["SOCKSEnable"])
    }

    func testFailedApplyRollsBackNetworkAndJournal() throws {
        let original: [String: Any] = ["HTTPEnable": 0]
        var config = original
        var journal: [String: HelperSystemProxy.Snapshot] = [:]
        var attempts = 0
        XCTAssertThrowsError(try HelperSystemProxy.transact(services: [.init(id: "wifi", enabled: true, configuration: original)],
            enabled: true, httpHost: "127.0.0.1", httpPort: 6252, socksHost: "", socksPort: 0,
            load: { journal }, save: { journal = $0 }, set: { _, next in config = next }, commit: {}, apply: {
                attempts += 1
                if attempts == 1 { throw NSError(domain: "fixture", code: 1) }
            }))
        XCTAssertTrue(NSDictionary(dictionary: config).isEqual(to: original))
        XCTAssertTrue(journal.isEmpty)
    }

    func testJournalSurvivesReopeningAndRejectsSymlink() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProxyStateStore(directory: root, owner: getuid())
        let snapshots = plan(["HTTPEnable": 0], enabled: true).snapshots
        try store.save(snapshots)
        XCTAssertEqual(try ProxyStateStore(directory: root, owner: getuid()).load().count, 1)
        try store.save([:])
        XCTAssertTrue(try store.load().isEmpty)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("system-proxy.plist"), withDestinationURL: root.appendingPathComponent("elsewhere"))
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.save(snapshots))
    }

    func testFailedRestoreRetainsJournalAndCanBeRetried() throws {
        let original: [String: Any] = ["HTTPEnable": 1, "HTTPProxy": "old.example", "HTTPPort": 8080]
        let takeover = plan(original, enabled: true)
        let applied = try XCTUnwrap(takeover.updates["wifi"])
        var config = applied
        var journal = takeover.snapshots
        var fail = true
        func restore() throws {
            try HelperSystemProxy.transact(services: [.init(id: "wifi", enabled: true, configuration: config)],
                enabled: false, httpHost: "127.0.0.1", httpPort: 6252, socksHost: "127.0.0.1", socksPort: 6253,
                load: { journal }, save: { journal = $0 }, set: { _, next in config = next }, commit: {}, apply: {
                    if fail { fail = false; throw NSError(domain: "fixture", code: 1) }
                })
        }
        XCTAssertThrowsError(try restore())
        XCTAssertEqual(journal.count, 1)
        XCTAssertTrue(NSDictionary(dictionary: config).isEqual(to: applied))
        try restore()
        XCTAssertTrue(journal.isEmpty)
        XCTAssertTrue(NSDictionary(dictionary: config).isEqual(to: original))
    }
}
