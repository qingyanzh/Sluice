import XCTest
@testable import SluiceApp

final class HelperPromptTests: XCTestCase {
    @MainActor func testSettingsAndTakeoverWaitForTheSameRepairAndCanRetryAfterFailure() async throws {
        enum Failure: Error { case refused }
        var release: CheckedContinuation<Void, Error>?
        var repairs = 0
        let started = expectation(description: "repair started")
        let first = Task { @MainActor in
            try await HelperClient.once {
                repairs += 1
                try await withCheckedThrowingContinuation { continuation in
                    release = continuation
                    started.fulfill()
                }
            }
        }
        await fulfillment(of: [started], timeout: 1)
        let joined = expectation(description: "another entry point joined")
        let second = Task { @MainActor in
            joined.fulfill()
            try await HelperClient.once { repairs += 1 }
        }
        await fulfillment(of: [joined], timeout: 1)
        release?.resume(throwing: Failure.refused)
        for task in [first, second] {
            do { try await task.value; XCTFail("both callers must see the repair failure") }
            catch Failure.refused {}
        }
        XCTAssertEqual(repairs, 1, "settings and takeover must not start separate installers")
        try await HelperClient.once { repairs += 1 }
        XCTAssertEqual(repairs, 2, "a failed repair must not prevent an explicit retry")
    }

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

    /// Replaces the parts that would touch this Mac, and restores them.
    @MainActor private func isolatePrompt() -> () -> Void {
        AppEvents.shared.clear()
        HelperPrompt.forgetAsked()
        let (present, repair, state, confirm) = (HelperPrompt.present, HelperPrompt.repair, HelperPrompt.state, HelperPrompt.confirm)
        return {
            AppEvents.shared.clear()
            (HelperPrompt.present, HelperPrompt.repair, HelperPrompt.state, HelperPrompt.confirm) = (present, repair, state, confirm)
        }
    }

    @MainActor func testOnlyApprovalOpensADialogEverythingElseGoesStraightToTheRepair() async throws {
        let restore = isolatePrompt()
        defer { restore() }
        var shown: [HelperPrompt.Prompt] = []
        var repairs: [HelperStatus] = []
        HelperPrompt.present = { shown.append($0); return false }
        HelperPrompt.state = { nil }
        HelperPrompt.confirm = {}
        HelperPrompt.repair = { repairs.append($0); try await Task.sleep(for: .milliseconds(50)) }
        var retried: [String] = []
        // The launch check after an update and the takeover that follows it.
        HelperPrompt.ask(.needsUpdate) { retried.append("check") }
        HelperPrompt.ask(.needsUpdate) { retried.append("takeover") }
        HelperPrompt.ask(.failed("helper: timed out")) { retried.append("restart") }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(repairs, [.needsUpdate], "one repair, so one password prompt")
        XCTAssertEqual(retried, ["check", "takeover", "restart"], "every request is carried out afterwards")
        XCTAssertEqual(shown, [], "the system's own prompt is the only question")
        XCTAssertEqual(AppEvents.shared.unreadCount, 0)
        HelperPrompt.ask(.needsUpdate) {}
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(repairs.count, 1, "not asked again right away")
        HelperPrompt.ask(.needsApproval) {}
        HelperPrompt.ask(.needsApproval) {}
        XCTAssertEqual(shown.map(\.action), ["打开系统设置"])
    }

    @MainActor func testADeclinedPasswordAsksNothingMore() async throws {
        let restore = isolatePrompt()
        defer { restore() }
        var repairs = 0, retried = false
        HelperPrompt.state = { .needsUpdate }
        HelperPrompt.repair = { _ in repairs += 1; throw APIError(message: "Cancelled") }
        HelperPrompt.ask(.needsUpdate) { retried = true }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(repairs, 1)
        XCTAssertFalse(retried)
        XCTAssertEqual(AppEvents.shared.items.count, 1, "the offer stays in the event list, with no failure on top")
        XCTAssertEqual(AppEvents.shared.items.first.flatMap(AppEvents.shared.action(of:))?.title, "更新")
    }

    @MainActor func testWrapTurnsOnlyHelperErrorsIntoHelperUnavailable() {
        XCTAssertTrue(HelperUnavailable.wrap(APIError(message: "helper: timed out")) is HelperUnavailable)
        XCTAssertFalse(HelperUnavailable.wrap(APIError(message: "配置第 7 行有误")) is HelperUnavailable)
        let already = HelperUnavailable(state: .needsApproval, underlying: "x")
        XCTAssertEqual((HelperUnavailable.wrap(already) as? HelperUnavailable)?.state, .needsApproval)
    }
}
