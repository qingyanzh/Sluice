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
