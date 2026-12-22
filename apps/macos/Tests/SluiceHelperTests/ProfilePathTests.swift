import Darwin
import Foundation
import XCTest
@testable import SluiceHelper

final class ProfilePathTests: XCTestCase {
    private var work: URL!
    private let me = geteuid()

    override func setUpWithError() throws {
        // Ancestors that no other user can write, like a real profile folder.
        work = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/profile-path-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // The system's own spelling of the folder (realpath), which the check returns.
        let resolved = try XCTUnwrap(realpath(work.path, nil))
        work = URL(fileURLWithPath: String(cString: resolved))
        free(resolved)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: work)
    }

    private func profile(_ name: String = "p.conf", in folder: URL? = nil, mode: Int = 0o600) throws -> URL {
        let url = (folder ?? work).appendingPathComponent(name)
        try "[Rule]\nFINAL,DIRECT\n".write(to: url, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    private func refusal(_ path: String, uid: uid_t? = nil) -> String {
        do {
            let accepted = try acceptedProfilePath(path, clientUID: uid ?? me)
            return "accepted \(accepted)"
        } catch {
            return error.localizedDescription
        }
    }

    func testOwnProfileIsAcceptedAsItsResolvedPath() throws {
        let file = try profile()
        XCTAssertEqual(try acceptedProfilePath(file.path, clientUID: me), file.path)
        // A symlink the user made to their own profile resolves to that profile.
        let link = work.appendingPathComponent("link.conf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertEqual(try acceptedProfilePath(link.path, clientUID: me), file.path)
        // So does a path with dot segments.
        XCTAssertEqual(try acceptedProfilePath(work.path + "/./" + "p.conf", clientUID: me), file.path)
    }

    func testAnotherAccountsProfileIsRefused() throws {
        let file = try profile()
        XCTAssertTrue(refusal(file.path, uid: me &+ 1).contains("not to the app's user"))
    }

    func testRootOwnedFilesAreRefusedForOrdinaryClients() throws {
        // /etc/hosts stands for any root-owned file: it must never run a root core for a user.
        if me != 0 { XCTAssertTrue(refusal("/etc/hosts").contains("belongs to uid 0")) }
        XCTAssertTrue(refusal("/private/etc/hosts", uid: 501).contains("belongs to uid 0"))
    }

    func testHardLinkedProfilesAreRefused() throws {
        let file = try profile()
        let second = work.appendingPathComponent("second.conf")
        XCTAssertEqual(link(file.path, second.path), 0)
        XCTAssertTrue(refusal(file.path).contains("more than one link"))
        XCTAssertTrue(refusal(second.path).contains("more than one link"))
    }

    func testRelativeMissingAndNonRegularPathsAreRefused() throws {
        XCTAssertTrue(refusal("p.conf").contains("must be absolute"))
        XCTAssertTrue(refusal("").contains("must be absolute"))
        XCTAssertTrue(refusal(work.appendingPathComponent("missing.conf").path).contains("can't read"))
        XCTAssertTrue(refusal(work.path).contains("not a regular file"))
    }

    func testProfilesOthersCanRewriteAreRefused() throws {
        XCTAssertTrue(refusal(try profile("group.conf", mode: 0o620).path).contains("writable by other users"))
        XCTAssertTrue(refusal(try profile("world.conf", mode: 0o602).path).contains("writable by other users"))
    }

    func testFoldersOthersCanRenameEntriesInAreRefused() throws {
        let shared = work.appendingPathComponent("shared")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: false)
        let file = try profile(in: shared)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: shared.path)
        XCTAssertTrue(refusal(file.path).contains("folder \(shared.path) is writable by other users"))
        // Sticky helps only when root owns the folder (as for /private/tmp); a user's is still refused.
        try FileManager.default.setAttributes([.posixPermissions: 0o1777], ofItemAtPath: shared.path)
        XCTAssertEqual(refusal(file.path).hasPrefix("accepted"), me == 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shared.path)
        XCTAssertEqual(try acceptedProfilePath(file.path, clientUID: me), file.path)
    }
}
