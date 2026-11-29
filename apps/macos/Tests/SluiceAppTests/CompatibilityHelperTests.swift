import Foundation
import Security
import SluiceHelperShared
import XCTest
@testable import SluiceApp

final class CompatibilityHelperTests: XCTestCase {
    private func installationPlist() throws -> Data {
        let hash = String(repeating: "a", count: 40)
        return try CompatibilityHelper.Plan(bundle: URL(fileURLWithPath: "/Applications/Sluice.app"),
                                            helperHash: hash, coreHash: hash, clientHash: hash,
                                            plistFile: URL(fileURLWithPath: "/tmp/helper.plist")).plist
    }

    func testRootOnlyExecutablePermissionsAreRecognizedAsInstalled() throws {
        let executable: [FileAttributeKey: Any] = [.type: FileAttributeType.typeRegular, .ownerAccountID: 0, .posixPermissions: 0o500]
        let plist: [FileAttributeKey: Any] = [.type: FileAttributeType.typeRegular, .ownerAccountID: 0, .posixPermissions: 0o644]
        XCTAssertTrue(CompatibilityHelper.installed(plist: try installationPlist(), plistAttributes: plist,
                                                   helperAttributes: executable, coreAttributes: executable))
    }

    func testInstallationRecognitionRejectsUnsafeOwnershipPermissionsAndSymlinks() throws {
        let data = try installationPlist()
        let executable: [FileAttributeKey: Any] = [.type: FileAttributeType.typeRegular, .ownerAccountID: 0, .posixPermissions: 0o500]
        let plist: [FileAttributeKey: Any] = [.type: FileAttributeType.typeRegular, .ownerAccountID: 0, .posixPermissions: 0o644]
        for (key, value): (FileAttributeKey, Any) in [(.ownerAccountID, 501), (.posixPermissions, 0o777), (.posixPermissions, 0o400), (.type, FileAttributeType.typeSymbolicLink)] {
            var unsafe = executable; unsafe[key] = value
            XCTAssertFalse(CompatibilityHelper.installed(plist: data, plistAttributes: plist, helperAttributes: unsafe, coreAttributes: executable))
            XCTAssertFalse(CompatibilityHelper.installed(plist: data, plistAttributes: plist, helperAttributes: executable, coreAttributes: unsafe))
        }
        var unsafePlist = plist; unsafePlist[.ownerAccountID] = 501
        XCTAssertFalse(CompatibilityHelper.installed(plist: data, plistAttributes: unsafePlist, helperAttributes: executable, coreAttributes: executable))
    }

    func testExistingRootInstallationIsRecognizedWithoutCallerExecuteAccess() throws {
        guard FileManager.default.fileExists(atPath: CompatibilityHelper.plistPath) else { throw XCTSkip("No system compatibility installation on this host") }
        XCTAssertTrue(CompatibilityHelper.installed)
        let helper = CompatibilityHelper.directory + "/SluiceHelper"
        let attributes = try FileManager.default.attributesOfItem(atPath: helper)
        XCTAssertEqual((attributes[.ownerAccountID] as? NSNumber)?.intValue, 0)
        XCTAssertNotEqual(((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o100, 0)
    }

    func testEveryExternalInstallerCommandExistsOnMacOS() throws {
        let hash = String(repeating: "a", count: 40)
        let plan = try CompatibilityHelper.Plan(bundle: URL(fileURLWithPath: "/Applications/Sluice.app"),
                                                helperHash: hash, coreHash: hash, clientHash: hash,
                                                plistFile: URL(fileURLWithPath: "/tmp/helper.plist"))
        let expression = try NSRegularExpression(pattern: #"/(?:usr/bin|bin)/[a-z][a-z0-9]*"#)
        let paths = Set(expression.matches(in: plan.command, range: NSRange(plan.command.startIndex..., in: plan.command)).map {
            (plan.command as NSString).substring(with: $0.range)
        })
        XCTAssertTrue(paths.contains("/bin/test"))
        for path in paths {
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: path), "Installer command missing: \(path)")
        }
    }

    func testInstallerGuardCommandAcceptsRegularFilesAndRejectsSymlinks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let regular = root.appendingPathComponent("regular")
        try Data("fixture".utf8).write(to: regular)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: regular)
        let (accepted, _) = await runTool("/bin/test", ["!", "-L", regular.path])
        let (rejected, _) = await runTool("/bin/test", ["!", "-L", link.path])
        XCTAssertEqual(accepted, 0)
        XCTAssertEqual(rejected, 1)
    }

    func testInstallerHashRequirementAcceptsExactBytesAndRejectsTampering() async throws {
        let source = Bundle(for: CompatibilityHelperTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("SluiceHelper")
        let hash = try CompatibilityHelper.hash(source)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let staged = root.appendingPathComponent("verified-copy")
        var bytes = try Data(contentsOf: source)
        try bytes.write(to: staged)
        let requirement = try XCTUnwrap(SluiceHelperInfo.pinnedRequirement(hash))
        let (valid, output) = await runTool("/usr/bin/codesign", ["--verify", "--strict", "-R", "=" + requirement, staged.path])
        XCTAssertEqual(valid, 0, output)
        bytes[4096] ^= 1
        try bytes.write(to: staged)
        let (invalid, _) = await runTool("/usr/bin/codesign", ["--verify", "--strict", "-R", "=" + requirement, staged.path])
        XCTAssertNotEqual(invalid, 0, "Changing staged code must prevent installation")
    }

    func testPinnedClientRequirementParsesAndRejectsUntrustedInputs() {
        let hash = String(repeating: "a", count: 40)
        var requirement: SecRequirement?
        let text = SluiceHelperInfo.pinnedRequirement(hash)!
        XCTAssertEqual(SecRequirementCreateWithString(text as CFString, [], &requirement), errSecSuccess)
        XCTAssertNotNil(requirement)
        for invalid in ["", "abc", String(repeating: "z", count: 40), hash + " or true"] {
            XCTAssertNil(SluiceHelperInfo.pinnedRequirement(invalid))
        }
    }
    func testInstallPlanPinsClientAndStagesVerifiedRootOwnedFiles() throws {
        let hash = String(repeating: "a", count: 40)
        let bundle = URL(fileURLWithPath: "/Applications/Sluice's Demo.app")
        let plan = try CompatibilityHelper.Plan(bundle: bundle, helperHash: hash, coreHash: hash, clientHash: hash,
                                                plistFile: URL(fileURLWithPath: "/tmp/installer's files/helper.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: plan.plist, format: nil) as? [String: Any])
        XCTAssertNil(plist["BundleProgram"], "Compatibility launchd uses a stable absolute protected path")
        XCTAssertEqual((plist["ProgramArguments"] as? [String])?.first, CompatibilityHelper.directory + "/SluiceHelper")
        let environment = try XCTUnwrap(plist["EnvironmentVariables"] as? [String: String])
        XCTAssertEqual(environment["SLUICE_HELPER_CLIENT_CDHASH"], hash)
        XCTAssertEqual(environment["SLUICE_HELPER_CORE"], CompatibilityHelper.directory + "/sluice")
        XCTAssertTrue(plan.command.contains("codesign --verify --strict -R"))
        XCTAssertTrue(plan.command.contains("/usr/bin/shasum -a 256"))
        XCTAssertTrue(plan.command.contains("-o root -g wheel -m 500"))
        XCTAssertFalse(plan.command.contains("sudoers"))
        XCTAssertLessThan(try XCTUnwrap(plan.command.range(of: "codesign --verify")).lowerBound,
                          try XCTUnwrap(plan.command.range(of: "launchctl bootout")).lowerBound,
                          "Validate protected copies before changing the running service")
    }
    func testInstallScriptSyntaxHandlesQuotesWithoutExecutingAnything() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sh")
        defer { try? FileManager.default.removeItem(at: file) }
        let hash = String(repeating: "a", count: 40)
        let plan = try CompatibilityHelper.Plan(bundle: URL(fileURLWithPath: "/Applications/App's Example.app"),
                                                helperHash: hash, coreHash: hash, clientHash: hash,
                                                plistFile: URL(fileURLWithPath: "/tmp/user's plist.plist"))
        try plan.command.write(to: file, atomically: true, encoding: .utf8)
        let (status, output) = await runTool("/bin/sh", ["-n", file.path])
        XCTAssertEqual(status, 0, output)
    }
    func testInvalidHashCannotBecomeACommand() {
        XCTAssertThrowsError(try CompatibilityHelper.Plan(bundle: URL(fileURLWithPath: "/Applications/Sluice.app"),
                                                         helperHash: "invalid", coreHash: "invalid", clientHash: "invalid",
                                                         plistFile: URL(fileURLWithPath: "/tmp/no.plist")))
    }

    /// `bootout` returns before the job is gone; loading at once fails with error 5.
    func testInstallerWaitsForTheOldHelperBeforeLoadingTheNew() {
        let unload = CompatibilityHelper.Plan.unload, load = CompatibilityHelper.Plan.load
        XCTAssertTrue(unload.contains("bootout"))
        XCTAssertTrue(unload.contains("while /bin/launchctl print"))
        XCTAssertTrue(load.contains("until /bin/launchctl bootstrap"))
    }
}
