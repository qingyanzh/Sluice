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

    @MainActor func testHelperProblemsAskInADialogAndStayOutOfTheNotices() {
        AppEvents.shared.clear()
        let original = HelperPrompt.present
        var shown: [HelperPrompt.Prompt] = []
        HelperPrompt.present = { shown.append($0); return false }
        HelperPrompt.forgetAsked()
        defer { AppEvents.shared.clear(); HelperPrompt.present = original }
        var retried = false
        HelperPrompt.ask(.notInstalled) { retried = true }
        XCTAssertEqual(shown.map(\.title), ["需要安装代理辅助程序"])
        XCTAssertEqual(shown.first?.action, "安装")
        XCTAssertFalse(retried, "declined: nothing installed or retried")
        XCTAssertEqual(AppEvents.shared.items.first.flatMap(AppEvents.shared.action(of:))?.title, "安装", "the fix stays in the event history")
        XCTAssertEqual(AppEvents.shared.unreadCount, 0, "a dialog, not also a notice")
        HelperPrompt.ask(.needsApproval) { retried = true }
        XCTAssertEqual(shown.last?.action, "打开系统设置")
        HelperPrompt.ask(.needsApproval) { retried = true }
        XCTAssertEqual(shown.count, 2, "the same question is not asked again right away")
        XCTAssertEqual(AppEvents.shared.items.count, 1)
        XCTAssertFalse(retried)
        HelperPrompt.ask(.needsUpdate) {}
        HelperPrompt.ask(.failed("Requestor lacks required entitlement")) {}
        XCTAssertEqual(shown.map(\.title), ["需要安装代理辅助程序", "Sluice 需要在后台运行"],
                       "one helper question per episode, whether it is called an install, update or repair")
    }

    @MainActor func testWrapTurnsOnlyHelperErrorsIntoHelperUnavailable() {
        XCTAssertTrue(HelperUnavailable.wrap(APIError(message: "helper: timed out")) is HelperUnavailable)
        XCTAssertFalse(HelperUnavailable.wrap(APIError(message: "配置第 7 行有误")) is HelperUnavailable)
        let already = HelperUnavailable(state: .needsApproval, underlying: "x")
        XCTAssertEqual((HelperUnavailable.wrap(already) as? HelperUnavailable)?.state, .needsApproval)
    }
}
