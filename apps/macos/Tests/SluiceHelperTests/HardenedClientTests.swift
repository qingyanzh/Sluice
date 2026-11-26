import Foundation
import XCTest
@testable import SluiceHelper
import SluiceHelperShared

/// The helper answers an ad-hoc client only when the program on disk is hardened (code cannot
/// be injected through DYLD variables) and pins that exact build's cdhash.
final class HardenedClientTests: XCTestCase {
    private func sign(_ path: String, hardened: Bool, identifier: String = "dev.sluice.test") throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        p.arguments = ["-f", "-s", "-", "--identifier", identifier] + (hardened ? ["-o", "runtime"] : []) + [path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }

    func testOnlyAHardenedProgramIsPinnedAndAReSignChangesThePin() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hardened-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let program = dir.appendingPathComponent("client").path
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: program)

        try sign(program, hardened: false)
        XCTAssertNil(hardenedCDHash(of: program), "a plain ad-hoc program accepts injected code")

        try sign(program, hardened: true)
        let first = try XCTUnwrap(hardenedCDHash(of: program))
        XCTAssertEqual(first.count, 40)
        XCTAssertNotNil(SluiceHelperInfo.pinnedRequirement(first))
        XCTAssertEqual(hardenedCDHash(of: program), first, "unchanged file, same answer")

        // Another build at the same path: the cached pin does not survive it.
        try sign(program, hardened: true, identifier: "dev.sluice.other")
        let second = try XCTUnwrap(hardenedCDHash(of: program))
        XCTAssertNotEqual(second, first)

        XCTAssertNil(hardenedCDHash(of: dir.appendingPathComponent("missing").path))
    }
}
