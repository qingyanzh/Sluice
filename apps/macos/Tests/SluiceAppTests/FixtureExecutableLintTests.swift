import XCTest
import SluiceTestSupport

/// A test that writes a script and runs it under a deadline must create it with
/// `FixtureExecutable.write`, so macOS's first-exec assessment of the new file happens before the
/// deadline starts (see `FixtureExecutable`). Setting execute permission by hand on a script
/// brought that assessment back inside the deadline: on a loaded machine the deadline expired
/// before the script's first line ran.
final class FixtureExecutableLintTests: XCTestCase {
    func testScriptFixturesAreCreatedThroughFixtureExecutable() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let support = tests.appendingPathComponent("SluiceTestSupport").standardizedFileURL.path
        let files = try XCTUnwrap(FileManager.default.enumerator(at: tests, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" && !$0.standardizedFileURL.path.hasPrefix(support) }
        XCTAssertGreaterThan(files.count, 50, "the scan must see the test sources")
        // A script is text written to a file and then made executable; binaries and placeholders
        // the tests only inspect are written as Data.
        let textWrite = try NSRegularExpression(pattern: #"\.write\(to:[^\n]*encoding:"#)
        let chmod = try NSRegularExpression(pattern: #"posixPermissions:\s*0o[0-7]*[1357][0-7]{0,2}\]\s*,\s*ofItemAtPath"#)
        var offenders: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where chmod.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                let before = lines[max(0, index - 3)..<index].joined(separator: "\n")
                if textWrite.firstMatch(in: before, range: NSRange(before.startIndex..., in: before)) != nil {
                    offenders.append("\(file.lastPathComponent):\(index + 1)")
                }
            }
        }
        XCTAssertEqual(offenders, [], "write script fixtures with FixtureExecutable.write instead of setting execute permission")
    }

    func testAPreparedFixtureRunsItsBodyOnlyWhenLaunchedForReal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (name, script) in [("sh", "#!/bin/sh\nprintf ran >> \"$1\"\n"),
                               ("py", "#!/usr/bin/python3\nimport sys\nopen(sys.argv[1], 'a').write('ran')\n")] {
            let marker = root.appendingPathComponent(name + ".marker")
            let binary = try FixtureExecutable.write(script, to: root.appendingPathComponent(name))
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "\(name): preparing must not run the body")
            let process = Process()
            process.executableURL = binary
            process.arguments = [marker.path]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "ran", "\(name): a real launch runs the body once")
        }
        XCTAssertThrowsError(try FixtureExecutable.write("echo no shebang\n", to: root.appendingPathComponent("bad")))
    }
}
