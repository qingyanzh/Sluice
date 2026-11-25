import Foundation
import XCTest
@testable import SluiceCodexExtension

final class CodexServerLifecycleTests: XCTestCase {
    func testSilentTermIgnoringAccountServerTimesOutAndIsReapedBeforeScratchRemoval() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = root.appendingPathComponent("server")
        let script = """
        #!/usr/bin/python3
        import os, signal, time
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        with open(os.path.join(os.environ['CODEX_HOME'], 'server.pid'), 'w') as f: f.write(str(os.getpid()))
        with open(os.path.join(os.environ['CODEX_HOME'], 'server.group'), 'w') as f: f.write(str(os.getpgrp()))
        while True: time.sleep(0.01)
        """
        try script.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let started = ContinuousClock.now
        XCTAssertThrowsError(try CodexAccountServer(binary: binary, home: root, timeout: 2))
        XCTAssertLessThan(started.duration(to: .now), .seconds(5))
        let pid = try XCTUnwrap(Int32(String(contentsOf: root.appendingPathComponent("server.pid"))))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("server.group")), "\(getpgrp())")
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }
}

final class CodexStragglerTests: XCTestCase {
    func testMatchesOnlyThisUsersProcessesNamingTheFolder() {
        let listing = """
          120   501 /usr/bin/git -c x -C /Users/a/Sluice/codex-desktop/run-AB/.tmp/plugins-clone-1 fetch
          121   501 /usr/bin/git -C /Users/a/Sluice/codex-desktop/run-ABC/.tmp fetch
          122     0 /usr/bin/git -C /Users/a/Sluice/codex-desktop/run-AB/.tmp fetch
          123   501 /bin/zsh
            1   501 /sbin/launchd /Users/a/Sluice/codex-desktop/run-AB/
          900   501 /x/SluiceCodexExtension /Users/a/Sluice/codex-desktop/run-AB/
        """
        XCTAssertEqual(CodexStragglers.matching("/Users/a/Sluice/codex-desktop/run-AB/", in: listing, uid: 501, own: 900), [120])
        XCTAssertEqual(CodexStragglers.matching("/Users/a/Sluice/codex-desktop/run-", in: listing, uid: 501, own: 900), [120, 121])
        XCTAssertEqual(CodexStragglers.matching("", in: listing, uid: 501, own: 900), [])
    }

    func testKillsAProcessThatIgnoresTermAndWorksInTheFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("run-" + UUID().uuidString).path + "/"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // `$0` puts the folder on the command line, as `git -C <folder>` does.
        process.arguments = ["-c", "trap '' TERM; while :; do sleep 1; done", folder]
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        usleep(200_000)
        XCTAssertTrue(CodexStragglers.kill(under: folder).contains(process.processIdentifier))
        process.waitUntilExit()
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
    }
}
