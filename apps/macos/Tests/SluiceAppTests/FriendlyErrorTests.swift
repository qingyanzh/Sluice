import XCTest
@testable import SluiceApp

/// Every explained error must tell people what to do next, not only what happened.
final class FriendlyErrorTests: XCTestCase {
    private let samples = [
        "using stale cache", "no default route", "already used by another proxy app's tun",
        "config file not found", "core binary not found", "缺少 api-listen", "内核启动超时",
        "内核停止超时", "download timed out", "address already in use", "failed to lookup host",
        "helper unavailable", "http 403", "http 404", "http 429", "http 502",
        "connection reset by peer", "operation timed out", "tls handshake failed",
        "connection refused", "permission denied", "unknown subscription", "unknown policy",
        "invalid regex", "no such file", "restart required", "no proxies",
    ]

    func testEveryKnownErrorHasAnActionableHint() {
        for raw in samples {
            let error = FriendlyError.explain(raw)
            XCTAssertNotEqual(error.headline, raw, "\(raw) should get a plain-language headline")
            let hint = try? XCTUnwrap(error.hint, "\(raw) has no hint")
            XCTAssertGreaterThanOrEqual(hint?.count ?? 0, 12, "\(raw): hint too short to be an instruction")
        }
    }

    func testUnknownErrorsStillPointSomewhere() {
        let error = FriendlyError.explain("weird failure 0x1234")
        XCTAssertNotNil(error.hint)
        XCTAssertTrue(error.hint?.contains("日志") == true)
        XCTAssertEqual(error.detail, "weird failure 0x1234")
    }

    func testNoGlassSliderStringsRemain() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Localization/en.lproj/Localizable.strings")
        let strings = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(strings.contains("\"玻璃效果\" ="), "the removed glass slider's strings should be gone")
    }
}
