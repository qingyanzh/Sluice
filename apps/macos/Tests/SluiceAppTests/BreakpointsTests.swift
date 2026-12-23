import XCTest
@testable import SluiceApp

final class BreakpointsTests: XCTestCase {
    private func held(_ headers: [[String]] = [["a", "1"]], body: Data = Data("hi".utf8), status: Int? = nil) -> HeldMessage {
        HeldMessage(id: 1, phase: status == nil ? "request" : "response", method: "GET", url: "https://a.test/", status: status, headers: headers,
                    base64: body.base64EncodedString(), remainingMs: 1000)
    }

    func testOnlyWhatWasChangedIsSentBack() throws {
        var draft = HeldDraft(held())
        XCTAssertEqual(try draft.answer(to: held()) as NSDictionary, ["action": "continue"])
        draft.body = "yo"; draft.headers = "a: 1\nB: 2"
        XCTAssertEqual(try draft.answer(to: held()) as NSDictionary, ["action": "continue", "base64": "eW8=", "headers": [["a", "1"], ["B", "2"]]])
        draft.headers = "nothing"
        XCTAssertThrowsError(try draft.answer(to: held()))
        for change in [{ $0.url = "a.test" }, { $0.method = "" }] as [(inout HeldDraft) -> Void] {
            var bad = HeldDraft(held()); change(&bad)
            XCTAssertThrowsError(try bad.answer(to: held()))
        }
        var address = HeldDraft(held()); address.url = "https://a.test/x%20y|z"
        XCTAssertEqual(try address.answer(to: held()) as NSDictionary, ["action": "continue", "url": "https://a.test/x%20y|z"], "sent as it is written")
        var status = HeldDraft(held(status: 200)); status.status = "99"
        XCTAssertThrowsError(try status.answer(to: held(status: 200)))
        status.status = "404"
        XCTAssertEqual(try status.answer(to: held(status: 200)) as NSDictionary, ["action": "continue", "status": 404])
    }

    func testABodyThatIsNotPlainTextIsLeftAlone() {
        XCTAssertFalse(HeldDraft(held(body: Data([0xFF, 0]))).editsBody)
        XCTAssertFalse(HeldDraft(held([["Content-Encoding", "gzip"]])).editsBody)
        XCTAssertTrue(HeldDraft(held(body: Data())).editsBody, "a body may be added to an empty one")
    }

    func testTheCoresAnswerDecodes() throws {
        let json = #"{"id":7,"phase":"response","method":"GET","url":"u","status":200,"headers":[["a","b"]],"base64":null,"remaining_ms":5}"#
        let message = try JSONDecoder().decode(HeldMessage.self, from: Data(json.utf8))
        XCTAssertNil(message.body); XCTAssertFalse(message.isRequest)
    }
}
