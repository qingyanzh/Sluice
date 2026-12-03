import Foundation

/// The one way tests create an executable script that code under test will launch.
///
/// macOS assesses a newly written executable on its first exec (the file carries
/// `com.apple.provenance`, which cannot be removed). That first exec costs about 0.5–0.8 s on an
/// idle machine and stretched past 2 s during the full test run, while every later exec of the
/// same file takes milliseconds. A test whose deadline included that first exec measured the
/// system's assessment queue rather than the code under test: the deadline could expire before
/// the script's first line ran, leaving none of the evidence the test checks.
///
/// `write` therefore runs the script once, before any timed run, with a guard line that exits
/// at once, and fails the test setup if that run does not finish cleanly. The timed run then
/// starts an already-assessed file. Test sources must not chmod a script themselves;
/// `FixtureExecutableLintTests` reports any that do.
public enum FixtureExecutable {
    /// The single argument the guard line answers. Scripts never see it in a timed run.
    public static let prepareArgument = "--sluice-fixture-prepare"

    public struct SetupError: Error, CustomStringConvertible {
        public let description: String
    }

    /// Writes `script` (which must start with a `#!` line for `/bin/sh` or `/usr/bin/python3`)
    /// to `url`, makes it executable, and completes its first execution.
    @discardableResult
    public static func write(_ script: String, to url: URL) throws -> URL {
        var lines = script.components(separatedBy: "\n")
        guard let shebang = lines.first, shebang.hasPrefix("#!") else {
            throw SetupError(description: "fixture script needs a #! line")
        }
        let guardLine: String
        if shebang.hasSuffix("/sh") || shebang.hasSuffix("/bash") || shebang.hasSuffix("/zsh") {
            guardLine = "[ \"$*\" = '\(prepareArgument)' ] && exit 0"
        } else if shebang.hasSuffix("/python3") {
            guardLine = "import sys as _fixture_sys\nif _fixture_sys.argv[1:] == ['\(prepareArgument)']: _fixture_sys.exit(0)"
        } else {
            throw SetupError(description: "no prepare guard for interpreter \(shebang)")
        }
        lines.insert(guardLine, at: 1)
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        try prepare(url)
        return url
    }

    /// The first exec, outside any deadline under test. Its bound only keeps a broken machine
    /// from hanging the suite; reaching it is a setup failure, not a result.
    private static func prepare(_ url: URL) throws {
        let process = Process()
        process.executableURL = url
        process.arguments = [prepareArgument]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        guard exited.wait(timeout: .now() + 120) == .success else {
            process.terminate()
            throw SetupError(description: "first execution of \(url.lastPathComponent) did not finish")
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw SetupError(description: "first execution of \(url.lastPathComponent) failed: \(process.terminationStatus)")
        }
    }
}
