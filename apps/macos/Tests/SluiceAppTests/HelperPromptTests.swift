import XCTest
@testable import SluiceApp

final class HelperPromptTests: XCTestCase {
    func testHelperFailuresAreRecognisedWhateverTheirWording() {
        for message in ["helper: timed out", "helper: The connection to service named dev.sluice.helper was invalidated",
                        "后台辅助程序版本过旧，请在系统设置中关闭再开启 Sluice 后台项，然后重试",
                        "辅助程序未以管理员权限运行，请重新安装辅助程序",
                        "兼容辅助程序安装未完成或仍不可用，请在设置的「代理辅助程序」中点击修复",
                        "请在系统设置 › 通用 › 登录项与扩展中批准 Sluice 辅助程序，然后重试",
                        "SMAppService status requiresApproval"] {
            XCTAssertTrue(HelperUnavailable.isHelperMessage(message), message)
        }
        for message in ["配置中缺少 api-listen，无法控制代理服务", "内核启动超时，系统代理未开启", "端口 6252 已被 Example(1) 占用"] {
            XCTAssertFalse(HelperUnavailable.isHelperMessage(message), message)
        }
    }

    @MainActor func testHelperPromptRecordsAnActionWithoutInstallingOrRetrying() {
        AppEvents.shared.clear()
        defer { AppEvents.shared.clear() }
        var retried = false
        HelperPrompt.ask(.notInstalled) { retried = true }
        XCTAssertEqual(AppEvents.shared.items.first?.title, "需要安装代理辅助程序")
        XCTAssertEqual(AppEvents.shared.items.first?.action?.title, "安装")
        XCTAssertFalse(retried)
        HelperPrompt.ask(.needsApproval) { retried = true }
        XCTAssertEqual(AppEvents.shared.items.count, 1)
        XCTAssertEqual(AppEvents.shared.items.first?.action?.title, "打开系统设置")
        XCTAssertFalse(retried)
    }

    @MainActor func testWrapTurnsOnlyHelperErrorsIntoHelperUnavailable() {
        XCTAssertTrue(HelperUnavailable.wrap(APIError(message: "helper: timed out")) is HelperUnavailable)
        XCTAssertFalse(HelperUnavailable.wrap(APIError(message: "配置第 7 行有误")) is HelperUnavailable)
        let already = HelperUnavailable(state: .needsApproval, underlying: "x")
        XCTAssertEqual((HelperUnavailable.wrap(already) as? HelperUnavailable)?.state, .needsApproval)
    }
}
