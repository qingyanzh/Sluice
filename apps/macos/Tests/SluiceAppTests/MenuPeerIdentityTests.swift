import Foundation
import SluiceMenuKit
import SluiceMenuIPC
import XCTest

final class MenuPeerIdentityTests: XCTestCase {
    private let app = "/Applications/Sluice.app/Contents/MacOS/Sluice"
    private let helper = "/Applications/Sluice.app/Contents/Library/LoginItems/SluiceMenuBar.app/Contents/MacOS/SluiceMenuBar"

    func testBothDirectionsRequireTheSameEnclosingApp() {
        XCTAssertTrue(MenuPeerIdentity.accepts(executable: helper, ownExecutable: app, team: nil, requiredTeam: nil))
        XCTAssertTrue(MenuPeerIdentity.accepts(executable: app, ownExecutable: helper, team: nil, requiredTeam: nil))
        for path in ["/Applications/Sluice.app.evil/Contents/MacOS/attack", "/tmp/Sluice.app/Contents/MacOS/Sluice", "/tmp/Sluice", "/Applications/Sluice.app/Contents/../evil"] {
            XCTAssertFalse(MenuPeerIdentity.accepts(executable: path, ownExecutable: app, team: nil, requiredTeam: nil), path)
        }
    }

    func testSignedAppsRejectUnsignedAndOtherTeams() {
        XCTAssertTrue(MenuPeerIdentity.accepts(executable: helper, ownExecutable: app, team: "TEAM", requiredTeam: "TEAM"))
        for team in [nil, "", "OTHER"] as [String?] {
            XCTAssertFalse(MenuPeerIdentity.accepts(executable: helper, ownExecutable: app, team: team, requiredTeam: "TEAM"))
        }
        XCTAssertFalse(MenuPeerIdentity.accepts(executable: helper, ownExecutable: app, team: "", requiredTeam: ""))
    }

    func testSymlinksCannotSmuggleAnOutsideExecutableIntoTheBundle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = root.appendingPathComponent("Sluice.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let outside = root.appendingPathComponent("outside")
        try Data().write(to: outside)
        let link = contents.appendingPathComponent("linked-helper")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertFalse(MenuPeerIdentity.accepts(executable: link.path, ownExecutable: contents.appendingPathComponent("Sluice").path, team: nil, requiredTeam: nil))
    }
    @MainActor func testAnUnbundledSenderCannotInvokeTheHandler() throws {
        guard !MenuPeerIdentity.isBundled else { throw XCTSkip("Needs an unbundled test runner") }
        var invoked = false
        let name = "dev.sluice.menu.identity-test." + UUID().uuidString
        let port = try XCTUnwrap(MenuBridgePort(name: name) { _ in invoked = true; return Data([1]) })
        defer { port.invalidate() }
        let finished = expectation(description: "untrusted request rejected")
        DispatchQueue.global().async {
            let reply = MenuBridgePort.send(Data([1]), to: name, waitsForReply: true, timeout: 0.2)
            XCTAssertNil(reply as Any?)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 2)
        XCTAssertFalse(invoked)
    }

    private final class MachState { var sawAudit = false }

    @MainActor func testTheTransportCarriesKernelAuditTokensInBothDirections() throws {
        let state = MachState()
        var context = CFMachPortContext(version: 0, info: Unmanaged.passUnretained(state).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        var shouldFree: DarwinBoolean = false
        let port = try XCTUnwrap(CFMachPortCreate(nil, { _, message, size, info in
            guard let message, let info else { return }
            defer { sluice_menu_dispose(message) }
            var bytes: UnsafeRawPointer?
            var length = 0
            var token = audit_token_t()
            guard sluice_menu_decode(message, size, &bytes, &length, &token) else { return XCTFail("Missing kernel audit trailer") }
            XCTAssertEqual(Int32(bitPattern: token.val.5), getpid())
            Unmanaged<MachState>.fromOpaque(info).takeUnretainedValue().sawAudit = true
            sluice_menu_reply(message, bytes, length)
        }, &context, &shouldFree))
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        defer { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes); CFMachPortInvalidate(port) }
        let name = "dev.sluice.menu.transport-test." + UUID().uuidString
        XCTAssertTrue(sluice_menu_register(CFMachPortGetPort(port), name))
        let finished = expectation(description: "authenticated trailer reply")
        DispatchQueue.global().async {
            let remote = sluice_menu_lookup(name)
            defer { mach_port_deallocate(mach_task_self_, remote) }
            var reply: UnsafeMutableRawPointer?
            defer { sluice_menu_free(reply) }
            let data = Data([1, 2, 3])
            let sent = data.withUnsafeBytes { sluice_menu_send($0.baseAddress, $0.count, remote, true, 500, &reply) }
            XCTAssertTrue(sent)
            if let reply {
                var bytes: UnsafeRawPointer?
                var length = 0
                var token = audit_token_t()
                XCTAssertTrue(sluice_menu_decode(reply, Int(reply.load(as: mach_msg_header_t.self).msgh_size), &bytes, &length, &token))
                XCTAssertEqual(Int32(bitPattern: token.val.5), getpid())
                if let bytes { XCTAssertEqual(Data(bytes: bytes, count: length), data) }
            } else { XCTFail("Missing reply") }
            finished.fulfill()
        }
        wait(for: [finished], timeout: 2)
        XCTAssertTrue(state.sawAudit)
    }

}
