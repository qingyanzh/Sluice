import NetworkExtension
import XCTest
@testable import SluiceApp

final class NetworkExtensionLivenessTests: XCTestCase {
    func testOnlyAnUnrequestedDisconnectOfARunningTunnelEndsIt() {
        // Turned off in System Settings or replaced by another VPN while running.
        XCTAssertTrue(NetworkExtensionLiveness.ended(status: .disconnected, active: true, stopping: false, running: true))
        XCTAssertTrue(NetworkExtensionLiveness.ended(status: .invalid, active: true, stopping: false, running: true))
        // Sluice's own stop, a start still connecting, another backend, transient states.
        XCTAssertFalse(NetworkExtensionLiveness.ended(status: .disconnected, active: true, stopping: true, running: true))
        XCTAssertFalse(NetworkExtensionLiveness.ended(status: .disconnected, active: true, stopping: false, running: false))
        XCTAssertFalse(NetworkExtensionLiveness.ended(status: .disconnected, active: false, stopping: false, running: true))
        XCTAssertFalse(NetworkExtensionLiveness.ended(status: .reasserting, active: true, stopping: false, running: true))
        XCTAssertFalse(NetworkExtensionLiveness.ended(status: .connected, active: true, stopping: false, running: true))
    }
}
