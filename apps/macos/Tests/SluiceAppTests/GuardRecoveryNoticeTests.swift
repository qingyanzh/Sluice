import XCTest
@testable import SluiceApp

@MainActor
final class GuardRecoveryNoticeTests: XCTestCase {
    private func receive(_ state: String?) throws {
        let value = state.map { "\"\($0)\"" } ?? "null"
        let json = """
        {"strict":true,"recheck":60,"real":[],"guards":[{"name":"recovery-test","apps":[],"domains":["chatgpt.com"],"policy":"AI",
         "expect":["203.0.113.0/28"],"probe":null,"udp":false,"blocked":0,"recent":[],
         "nodes":[{"node":"Node","state":\(value),"allowed":true,"ips":["203.0.113.7"],"checked_ms":1,"error":null}]}]}
        """
        EgressGuardState.shared.receive(try JSONDecoder().decode(GuardStatus.self, from: Data(json.utf8)))
    }

    private var recoveries: Int {
        AppEvents.shared.items.filter { $0.key == "guard.recovery-test" && $0.title.contains("恢复") }.count
    }

    /// A restart, a reload or a new network resets every exit to unchecked; verifying it again
    /// is routine, not a recovery. Only a node that had a problem recovers.
    func testOnlyAProblemThatClearsIsARecovery() throws {
        defer { EgressGuardState.shared.status = nil; AppEvents.shared.remove(keysWithPrefix: "guard.recovery-test") }
        AppEvents.shared.remove(keysWithPrefix: "guard.recovery-test")
        try receive(nil); try receive("verified")
        try receive(nil); try receive("verified")
        XCTAssertEqual(recoveries, 0, "re-checking a healthy exit says nothing")
        try receive("mismatch")
        try receive(nil)            // the core restarted in between
        try receive("verified")
        XCTAssertEqual(recoveries, 1, "a mismatch that clears is announced once")
        try receive(nil); try receive("verified")
        XCTAssertEqual(recoveries, 1, "and not again on the next routine check")
    }
}
