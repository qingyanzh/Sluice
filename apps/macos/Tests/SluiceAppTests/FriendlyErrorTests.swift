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

    /// A subscription file on the Desktop read by the Helper's root core: macOS privacy
    /// protection, which repairing the Helper cannot fix, so the hint says to move the file.
    func testAFileInAPrivacyProtectedFolderIsExplainedAsSuch() {
        let raw = #"subscription "zeng0": download failed: read /Users/someone/Desktop/zeng0.yaml: Operation not permitted (os error 1)"#
        let error = FriendlyError.explain(raw)
        XCTAssertEqual(error.headline, String(format: L("macOS 不允许读取「%@」里的文件"), L("桌面")))
        XCTAssertTrue(error.hint?.contains("zeng0.yaml") == true)
        XCTAssertFalse(error.hint?.contains("修复辅助程序") == true)
        XCTAssertTrue(error.hint?.contains("复制到配置文件夹") == true, "the event's button copies it beside the profiles")
        XCTAssertEqual(error.detail, raw)
        // Elsewhere, a refusal still names both causes.
        let other = FriendlyError.explain("open /var/run/x.sock: Permission denied")
        XCTAssertEqual(other.headline, "没有足够的权限")
        XCTAssertTrue(other.hint?.contains("重新添加") == true && other.hint?.contains("修复辅助程序") == true)
    }

    func testProtectedFoldersAreRecognisedForAnyUser() {
        XCTAssertEqual(ProtectedFolder.name(of: "/Users/a/Desktop/s.yaml"), "桌面")
        XCTAssertEqual(ProtectedFolder.name(of: "file:///Users/a/Documents/%E8%AE%A2%E9%98%85.yaml"), "文稿")
        XCTAssertEqual(ProtectedFolder.name(of: "/Users/a/Library/Mobile Documents/com~apple~CloudDocs/s.yaml"), "iCloud 云盘")
        XCTAssertNil(ProtectedFolder.name(of: "/Users/a/Sluice/s.yaml"))
        XCTAssertNil(ProtectedFolder.name(of: "/Users/a/Library/Application Support/Sluice/s.yaml"))
        XCTAssertEqual(ProtectedFolder.file(in: "read /Users/a/Downloads/s.yaml: Operation not permitted")?.folder, "下载")
        XCTAssertNil(ProtectedFolder.file(in: "read /Users/a/Sluice/s.yaml: Operation not permitted"))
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
