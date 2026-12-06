import XCTest
@testable import SluiceApp

/// The sidebar's profile block words the network only from the one verdict (stage 2b of
/// “网络结论的归属”, docs/design-notes.md): layers 1–3 wait, a broken exit is red, anything
/// else is Sluice's own state; a conclusion from the system's link report says where it is from.
final class ProfileStatusTests: XCTestCase {
    typealias Path = CoreNetworkPath

    private func running(_ verdict: Path.Verdict, code: Path.Code? = nil, node: String? = nil) -> NetworkVerdictPresentation {
        .make(running: true, path: NetworkPathTests.path(verdict: verdict, code: code, node: node), connectivity: nil, link: true)
    }

    func testLayersOneToThreeWaitAndABrokenExitIsRed() {
        let rows: [(Path.Verdict, String)] = [
            (.init(layer: .link, state: .failed), "等待联网"),
            (.init(layer: .captive, state: .failed), "需要网页认证"),
            (.init(layer: .internet, state: .failed), "外网不通"),
        ]
        for (verdict, text) in rows {
            let status = ProfileStatus(verdict: running(verdict), coreState: .running)
            XCTAssertEqual(status.text, text)
            XCTAssertEqual(status.tone, Verdict.attention.color)
            XCTAssertEqual(status.note, running(verdict).basis, "the help reads the verdict's one wording")
        }
        let exit = ProfileStatus(verdict: running(.init(layer: .exit, state: .failed), code: .timeout, node: "HK 01"), coreState: .running)
        XCTAssertEqual(exit.text, "出口异常")
        XCTAssertEqual(exit.tone, Verdict.problem.color)
        XCTAssertEqual(exit.textTone, Verdict.problem.color)
        XCTAssertEqual(exit.note, "节点 HK 01 连接超时")
    }

    func testOtherwiseItIsSluicesOwnState() {
        for verdict: Path.Verdict in [.init(layer: nil, state: .ok), .init(layer: .internet, state: .unknown)] {
            let status = ProfileStatus(verdict: running(verdict), coreState: .running)
            XCTAssertEqual(status.text, L(Core.State.running.label), "confirming or normal is no network conclusion")
            XCTAssertNil(status.note)
        }
    }

    func testTheSystemsReportWhileStoppedSaysSo() {
        let offline = NetworkVerdictPresentation.make(running: false, path: nil, connectivity: nil, link: false)
        let status = ProfileStatus(verdict: offline, coreState: .stopped)
        XCTAssertEqual(status.text, L(Core.State.stopped.label) + " · 等待联网", "that Sluice is stopped leads")
        XCTAssertEqual(status.note, "系统报告无可用网络，Sluice 未运行")
        XCTAssertFalse(status.showsKind, "the profile's kind gives way so the stopped state fits")
        let online = ProfileStatus(verdict: .make(running: false, path: nil, connectivity: nil, link: true), coreState: .stopped)
        XCTAssertEqual(online.text, L(Core.State.stopped.label))
        XCTAssertNil(online.note)
        XCTAssertTrue(online.showsKind)
    }
}
