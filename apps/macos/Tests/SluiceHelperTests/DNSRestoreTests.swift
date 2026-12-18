import XCTest
@testable import SluiceHelper

final class DNSRestoreTests: XCTestCase {
    func testParsesServiceAndServerPairs() {
        let text = "Wi-Fi\t192.0.2.53\t192.0.2.54\nEthernet\t\n"
        let parsed = parseDNSBackup(text)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].service, "Wi-Fi")
        XCTAssertEqual(parsed[0].servers, ["192.0.2.53", "192.0.2.54"])
        XCTAssertEqual(parsed[1].service, "Ethernet")
        XCTAssertTrue(parsed[1].servers.isEmpty, "An empty DNS list means back-to-automatic")
    }

    func testIgnoresEmptyServiceNames() {
        let parsed = parseDNSBackup("\t192.0.2.53\n")
        XCTAssertTrue(parsed.isEmpty)
    }

    func testEmptyBackupParsesToNothing() {
        XCTAssertTrue(parseDNSBackup("").isEmpty)
    }
}

extension DNSRestoreTests {
    private func backupPath() throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("dns-backup").path
        try "Wi-Fi\t192.0.2.53\n".write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    func testLiveCoreLockPreventsRecoveryAndJournalRemoval() throws {
        let path = try backupPath()
        let fd = open(path + ".lock", O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertFalse(restoreDNSBackup(at: path) { _, _ in XCTFail("live DNS must not be restored"); return true })
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        XCTAssertTrue(restoreDNSBackup(at: path) { _, _ in true })
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + ".lock"), "never unlink the lock inode")
    }

    func testEmptyJournalCanBeRemovedWithoutChangingDNS() throws {
        let path = try backupPath()
        try "".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertTrue(restoreDNSBackup(at: path) { _, _ in XCTFail("no DNS was changed"); return false })
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testFailedRestoreAndReplacementGenerationKeepJournal() throws {
        let path = try backupPath()
        XCTAssertFalse(restoreDNSBackup(at: path) { _, _ in false })
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertFalse(restoreDNSBackup(at: path) { _, _ in
            try! "Ethernet\t203.0.113.53\n".write(toFile: path, atomically: true, encoding: .utf8)
            return true
        })
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "Ethernet\t203.0.113.53\n")
    }

    func testUnsafeJournalsAndLockFilesNeverReachTheDNSSetter() throws {
        let path = try backupPath()
        let fm = FileManager.default
        let target = path + ".target"
        try "untouched".write(toFile: target, atomically: true, encoding: .utf8)
        let refuse: (String, [String]) -> Bool = { _, _ in XCTFail("untrusted data reached DNS restoration"); return true }
        try fm.removeItem(atPath: path)
        try fm.createSymbolicLink(atPath: path, withDestinationPath: target)
        XCTAssertFalse(restoreDNSBackup(at: path, set: refuse))
        XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8), "untouched")
        try fm.removeItem(atPath: path)
        try "Wi-Fi\t192.0.2.53\n".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(path, 0o666), 0)
        XCTAssertFalse(restoreDNSBackup(at: path, set: refuse))
        XCTAssertEqual(chmod(path, 0o600), 0)
        try fm.linkItem(atPath: path, toPath: path + ".alias")
        XCTAssertFalse(restoreDNSBackup(at: path, set: refuse))
        try fm.removeItem(atPath: path + ".alias")
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try file.truncate(atOffset: 1024 * 1024 + 1)
        try file.close()
        XCTAssertFalse(restoreDNSBackup(at: path, set: refuse))
        try fm.removeItem(atPath: path)
        XCTAssertEqual(mkfifo(path, 0o600), 0)
        XCTAssertFalse(restoreDNSBackup(at: path, set: refuse))
        try fm.removeItem(atPath: path)
        try "Wi-Fi\t192.0.2.53\n".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(path + ".lock", 0o666), 0)
        XCTAssertFalse(restoreDNSBackup(at: path, set: refuse))
    }

    func testLaunchWaitsForInitialRecoveryAndRefusesIncompleteRecovery() {
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let response = DispatchSemaphore(value: 0)
        var calls = 0 // confined to CoreRunner's serial queue
        let runner = CoreRunner(recoverDNS: {
            calls += 1
            if calls == 1 { entered.signal(); _ = resume.wait(timeout: .now() + 3) }
            return false
        }, recoverAuxiliaryState: false)
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        runner.start(config: "/unused", appPID: getpid()) { pid, _, error in
            XCTAssertEqual(pid, 0)
            XCTAssertTrue(error?.contains("DNS recovery is incomplete") == true)
            response.signal()
        }
        XCTAssertEqual(response.wait(timeout: .now() + 0.05), .timedOut)
        resume.signal()
        XCTAssertEqual(response.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(calls, 2)
    }
}

extension DNSRestoreTests {
    func testFailedStopRecoveryRetriesAfterProcessOwnershipIsGone() {
        let recovered = expectation(description: "independent recovery retry")
        var calls = 0 // only touched on the runner queue
        let runner = CoreRunner(recoverDNS: {
            calls += 1
            if calls == 3 { recovered.fulfill() }
            return calls >= 3
        }, recoverAuxiliaryState: false)
        let stopped = expectation(description: "failed recovery is reported")
        runner.stop { error in XCTAssertTrue(error?.contains("DNS recovery is incomplete") == true); stopped.fulfill() }
        wait(for: [stopped, recovered], timeout: 3)
        let retried = expectation(description: "stop retries even with no process")
        runner.stop { error in XCTAssertNil(error); retried.fulfill() }
        wait(for: [retried], timeout: 2)
    }
}
