import SluiceHelperShared
import XCTest
@testable import SluiceHelper

final class ProxyLeaseTests: XCTestCase {
    private final class Fixture {
        var exits: [Int32: () -> Void] = [:]
        var cancelled: [Int32] = []
        var retries: [(TimeInterval, () -> Void)] = []
        var restores = 0
        var failures = 0
        lazy var lease = ProxyLease(watch: { pid, action in
            self.exits[pid] = action
            return { self.cancelled.append(pid) }
        }, restore: {
            self.restores += 1
            if self.failures > 0 {
                self.failures -= 1
                throw NSError(domain: "SCPreferences busy fixture", code: 1)
            }
        }, schedule: { self.retries.append(($0, $1)) }, report: { _ in })
    }

    func testOnlyProxyOwningConnectionRestoresOnInvalidation() {
        let f = Fixture(), owner = UUID()
        f.lease.acquired(by: owner, pid: 123)
        f.lease.connectionEnded(UUID()) // unrelated status/CLI session
        XCTAssertEqual(f.restores, 0)
        f.lease.connectionEnded(owner)
        XCTAssertEqual(f.restores, 1)
        XCTAssertEqual(f.cancelled, [123])
        f.exits[123]?() // process event may already be enqueued
        f.lease.connectionEnded(owner)
        XCTAssertEqual(f.restores, 1)
    }

    func testAppCrashRestoresWithoutAnyCoreProcess() {
        let f = Fixture()
        f.lease.acquired(by: UUID(), pid: 123)
        f.exits[123]?()
        XCTAssertEqual(f.restores, 1)
    }

    /// An app crash while the helper's core runs must not drop the proxy: apps that read it
    /// would go straight out. It is kept for the core, adopted by the relaunched app, and
    /// restored only when the core itself ends with no app.
    func testAProxyHeldForARunningCoreSurvivesTheAppAndIsAdoptedOrRestoredWithTheCore() {
        let f = Fixture()
        var coreRunning = true
        f.lease.coreRunning = { coreRunning }
        let first = UUID(), second = UUID()
        f.lease.acquired(by: first, pid: 123)
        f.exits[123]?()
        XCTAssertEqual(f.restores, 0, "the core still runs: the proxy stays")
        XCTAssertTrue(f.lease.kept)
        f.lease.connectionEnded(first)
        XCTAssertEqual(f.restores, 0)
        f.lease.adopt(owner: second, pid: 456)
        XCTAssertFalse(f.lease.kept)
        XCTAssertNotNil(f.exits[456], "the relaunched app is watched now")
        f.lease.coreEnded()
        XCTAssertEqual(f.restores, 0, "an adopted lease follows its app, not the core")
        coreRunning = false
        f.exits[456]?()
        XCTAssertEqual(f.restores, 1, "app gone and no core: restored as before")
    }

    func testAKeptProxyIsRestoredWhenTheCoreEndsWithoutAnApp() {
        let f = Fixture()
        f.lease.coreRunning = { true }
        f.lease.acquired(by: UUID(), pid: 123)
        f.exits[123]?()
        XCTAssertEqual(f.restores, 0)
        f.lease.coreEnded()
        XCTAssertEqual(f.restores, 1)
        f.lease.adopt(owner: UUID(), pid: 789)
        XCTAssertNil(f.exits[789], "nothing left to adopt")
    }

    func testFailedInitialTakeoverKeepsRecoveryResponsibility() {
        let f = Fixture(), owner = UUID()
        f.failures = 1
        XCTAssertThrowsError(try f.lease.change(enabled: true, owner: owner, pid: 123) {
            // Models a failed apply whose rollback also failed, leaving a journal.
            throw NSError(domain: "apply and rollback fixture", code: 1)
        })
        XCTAssertNotNil(f.exits[123])
        XCTAssertEqual(f.restores, 1)
        XCTAssertEqual(f.retries.count, 1)
        f.lease.connectionEnded(owner)
        XCTAssertEqual(f.retries.count, 1)
        f.retries[0].1()
        XCTAssertEqual(f.restores, 2)
        XCTAssertEqual(f.cancelled, [123])
    }

    func testExplicitRestoreFailureRetriesWithoutWaitingForAppExit() {
        let f = Fixture()
        f.lease.acquired(by: UUID(), pid: 123)
        f.failures = 2
        XCTAssertThrowsError(try f.lease.restoreExplicitly())
        XCTAssertEqual(f.restores, 2)
        XCTAssertEqual(f.retries.count, 1)
        f.retries[0].1()
        XCTAssertEqual(f.restores, 3)
        XCTAssertEqual(f.cancelled, [123])
    }

    func testFailedDisableKeepsRetryingRecovery() {
        let f = Fixture(), owner = UUID()
        f.lease.acquired(by: owner, pid: 123)
        f.failures = 1
        XCTAssertThrowsError(try f.lease.change(enabled: false, owner: owner, pid: 123) {
            throw NSError(domain: "disable fixture", code: 1)
        })
        XCTAssertEqual(f.retries.count, 1)
        f.retries[0].1()
        XCTAssertEqual(f.restores, 2)
        XCTAssertEqual(f.cancelled, [123])
    }

    func testLockContentionKeepsExistingOwnerWithoutStartingRecovery() {
        let f = Fixture(), original = UUID(), requester = UUID()
        f.lease.acquired(by: original, pid: 123)
        for enabled in [true, false] {
            XCTAssertThrowsError(try f.lease.change(enabled: enabled, owner: requester, pid: 456) {
                throw SystemProxyPreferencesBusy()
            })
        }
        f.lease.connectionEnded(requester)
        XCTAssertEqual(f.restores, 0)
        XCTAssertTrue(f.cancelled.isEmpty)
        XCTAssertTrue(f.retries.isEmpty)
        f.lease.connectionEnded(original)
        XCTAssertEqual(f.restores, 1)
        XCTAssertEqual(f.cancelled, [123])
    }

    func testExplicitRestoreCancelsExitAndPendingRetries() {
        let f = Fixture()
        f.failures = 1
        f.lease.acquired(by: UUID(), pid: 123)
        f.exits[123]?()
        XCTAssertEqual(f.retries.count, 1)
        f.lease.released()
        f.retries[0].1()
        f.exits[123]?()
        XCTAssertEqual(f.restores, 1)
    }

    func testProcessExitAndConnectionInvalidationShareOneRetryLoop() {
        let f = Fixture(), owner = UUID()
        f.failures = 1
        f.lease.acquired(by: owner, pid: 123)
        f.lease.connectionEnded(owner)
        f.exits[123]?()
        f.lease.connectionEnded(owner)
        XCTAssertEqual(f.restores, 1)
        XCTAssertEqual(f.retries.count, 1)
        f.retries[0].1()
        XCTAssertEqual(f.restores, 2)
    }

    func testOldOwnerExitOrRetryCannotRestoreANewTakeover() {
        let f = Fixture(), oldOwner = UUID(), newOwner = UUID()
        f.failures = 1
        f.lease.acquired(by: oldOwner, pid: 123)
        f.lease.connectionEnded(oldOwner)
        f.lease.acquired(by: newOwner, pid: 456)
        f.retries[0].1()
        f.exits[123]?()
        f.lease.connectionEnded(oldOwner)
        XCTAssertEqual(f.restores, 1)
        f.exits[456]?()
        XCTAssertEqual(f.restores, 2)
    }

    func testDaemonRestartRecoversJournalAndRetriesWithBoundedDelay() {
        let f = Fixture()
        f.failures = 8
        f.lease.recoverOrphanedState()
        for i in 0..<8 { f.retries[i].1() }
        XCTAssertEqual(f.retries.map(\.0), [1, 2, 4, 8, 16, 30, 30, 30])
        XCTAssertEqual(f.restores, 9)
    }

    func testRecoveryUsesJournalAndPreservesExternalChanges() throws {
        let original: [String: Any] = ["HTTPEnable": 1, "HTTPProxy": "office.example", "HTTPPort": 8080,
                                      "ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "https://office.example/proxy.pac"]
        let takeover = HelperSystemProxy.plan(services: [.init(id: "wifi", enabled: true, configuration: original)], snapshots: [:],
            enabled: true, httpHost: "127.0.0.1", httpPort: 6252, socksHost: "", socksPort: 0)
        var current = try XCTUnwrap(takeover.updates["wifi"])
        current["HTTPProxy"] = "external.example"
        current["HTTPPort"] = 9090
        let restored = HelperSystemProxy.plan(services: [.init(id: "wifi", enabled: true, configuration: current)], snapshots: takeover.snapshots,
            enabled: false, httpHost: "", httpPort: 0, socksHost: "", socksPort: 0)
        let result = try XCTUnwrap(restored.updates["wifi"])
        XCTAssertEqual(result["HTTPProxy"] as? String, "external.example")
        XCTAssertEqual(result["ProxyAutoConfigEnable"] as? Int, 1)
        XCTAssertEqual(result["ProxyAutoConfigURLString"] as? String, "https://office.example/proxy.pac")
        XCTAssertTrue(restored.snapshots.isEmpty)
    }
}
