import Darwin
import XCTest
@testable import SluiceApp

final class GuardFlowFeedTests: XCTestCase {
    /// A TCP connection of this process to a local listener, as libproc sees it.
    func testOwnConnectedSocketIsListedWithBothEnds() throws {
        let server = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(server) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(server, $0, len) } }
        listen(server, 1)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(server, $0, &len) } }
        let port = UInt16(bigEndian: addr.sin_port)
        let client = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(client) }
        let connected = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(client, $0, len) } }
        XCTAssertEqual(connected, 0)
        let flows = SocketFlows.collect().filter { $0.pid == getpid() }
        XCTAssertTrue(flows.contains { !$0.udp && $0.remote == "127.0.0.1:\(port)" && $0.local.hasPrefix("127.0.0.1:") }, "\(flows)")
        XCTAssertFalse(flows.contains { $0.remote.hasSuffix(":0") }, "a listening socket has no peer")
        XCTAssertNotNil(flows.first?.path)
    }

    func testTheAppFeedsTheCoreOnlyWhileTheCoreCannotSee() throws {
        func monitor(_ extra: String) throws -> GuardStatus.Monitor {
            try JSONDecoder().decode(GuardStatus.Monitor.self, from: Data(#"{"sweeps":1,"sees_all":false,"leaks":[],"others":[]\#(extra)}"#.utf8))
        }
        XCTAssertTrue(GuardFlowFeed.needed(networkExtension: true, monitor: nil), "the system extension's sandbox hides other programs")
        XCTAssertFalse(GuardFlowFeed.needed(networkExtension: false, monitor: nil))
        XCTAssertFalse(GuardFlowFeed.needed(networkExtension: true, monitor: try monitor(#","processes":40,"fed":false"#)), "the core sees them itself")
        XCTAssertTrue(GuardFlowFeed.needed(networkExtension: false, monitor: try monitor(#","processes":1,"fed":false"#)), "it sees only itself")
        XCTAssertTrue(GuardFlowFeed.needed(networkExtension: true, monitor: try monitor(#","processes":40,"fed":true,"own_processes":1"#)), "the core itself is blind: keep sending")
        XCTAssertFalse(GuardFlowFeed.needed(networkExtension: false, monitor: try monitor(#","processes":40,"fed":true,"own_processes":35"#)), "the core sees for itself: stop, even after feeding")
    }
}
