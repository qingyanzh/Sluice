import XCTest
@testable import SluiceApp

final class EnhancedModePreflightTests: XCTestCase {
    private let interfaces = """
    lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384
    \tinet 127.0.0.1 netmask 0xff000000
    utun6: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 4000
    \tinet 198.18.0.1 --> 198.18.0.1 netmask 0xfffe0000
    utun7: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500
    \tinet6 fe80::1%utun7 prefixlen 64
    """

    func testDefaultRangeFindsOwnerAndProvidesFriendlyRecoverySteps() throws {
        let reason = try XCTUnwrap(EnhancedModePreflight.conflict(config: "[General]\nenhanced-mode = true", interfaces: interfaces))
        XCTAssertTrue(reason.contains("198.18.0.1 is already used by utun6"))
        let conflict = try XCTUnwrap(EnhancedModePreflight.conflictingInterface(config: "[General]\nenhanced-mode = true", interfaces: interfaces))
        XCTAssertEqual(conflict.name, "utun6")
        let notice = NoticeCatalog.notice(for: CoreProblem(code: "tun.conflict", other: conflict.name, raw: reason))
        XCTAssertEqual(notice.title, "增强模式与其他虚拟网卡冲突")
        XCTAssertEqual(notice.action, .useSystemProxy)
    }

    func testCustomRangesUseMaskedNetworkAndLastGeneralSetting() {
        XCTAssertNil(EnhancedModePreflight.conflict(config: "[General]\nfake-ip-range = 198.19.0.0/24", interfaces: interfaces))
        let config = "[ General ]\nfake-ip-range = 198.19.0.0/24\n; fake-ip-range = invalid\nfake-ip-range = 198.18.0.99/15\n[Proxy]\nfake-ip-range = 10.0.0.0/8"
        XCTAssertNotNil(EnhancedModePreflight.conflict(config: config, interfaces: interfaces))
    }

    func testNoIPv4ConflictAndInvalidConfigAreLeftForCoreValidation() {
        XCTAssertNil(EnhancedModePreflight.conflict(config: "[General]", interfaces: "utun6: flags=1\n\tinet6 fe80::1 prefixlen 64"))
        for range in ["198.18.0.0/32", "not-an-ip/15", "198.18.bad.0.0/15", "198.18.0.0/7"] {
            XCTAssertNil(EnhancedModePreflight.conflict(config: "[General]\nfake-ip-range = \(range)", interfaces: interfaces))
        }
    }
}
