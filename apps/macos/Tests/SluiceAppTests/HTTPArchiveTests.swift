import XCTest
@testable import SluiceApp

final class HTTPArchiveTests: XCTestCase {
    private var archive: HTTPArchive {
        var post = HTTPExchange(method: "POST", url: "https://a.test/x?q=%E4%B8%8A", requestHeaders: [("Content-Type", "text/plain"), ("Cookie", "s=1")], status: 200,
                                responseHeaders: [("Set-Cookie", "t=2"), ("Content-Type", "image/png")], durationMs: 42)
        post.requestBody = .init(size: 6, data: Data("上海".utf8))
        post.responseBody = .init(size: 4, data: Data([0x89, 0x50, 0xFF, 0]))
        var failed = HTTPExchange(method: "GET", url: "http://b.test/", requestHeaders: [], error: "refused")
        failed.requestBody = .init(size: 0, data: Data())
        return HTTPArchive(entries: [.init(id: 0, started: Date(timeIntervalSince1970: 1_700_000_000.5), exchange: post), .init(id: 1, started: Date(timeIntervalSince1970: 1_700_000_001), exchange: failed)])
    }

    func testWhatIsWrittenIsReadBack() throws {
        let read = try HTTPArchive.read(archive.json(redacting: false))
        XCTAssertEqual(read.entries.map(\.started), archive.entries.map(\.started))
        XCTAssertEqual(read.entries[0].exchange.requestBody?.data, Data("上海".utf8))
        XCTAssertEqual(read.entries[0].exchange.responseBody?.data, Data([0x89, 0x50, 0xFF, 0]))
        XCTAssertEqual(read.entries[0].exchange.requestHeaders, archive.entries[0].exchange.requestHeaders)
        XCTAssertEqual(read.entries[0].exchange.durationMs, 42)
        XCTAssertNil(read.entries[1].exchange.status)
        XCTAssertEqual(read.entries[1].exchange.error, "refused")
    }

    func testSignInHeadersAreLeftOutWhenAsked() throws {
        XCTAssertTrue(archive.hasSecrets)
        let text = String(decoding: try archive.json(redacting: true), as: UTF8.self)
        XCTAssertFalse(text.contains("s=1")); XCTAssertFalse(text.contains("t=2"))
        XCTAssertTrue(text.contains("Cookie"), "that there was one is still told")
    }

    private func archive(_ url: String = "https://a.test/", request: [(String, String)] = [], response: [(String, String)] = []) -> HTTPArchive {
        HTTPArchive(entries: [.init(id: 0, started: .distantPast, exchange: HTTPExchange(method: "GET", url: url, requestHeaders: request, status: 200, responseHeaders: response))])
    }

    func testEveryKindOfSignInHeaderIsFound() throws {
        for name in ["api-key", "X-Goog-Api-Key", "X-Amz-Security-Token", "X-Access-Token", "X-XSRF-Token", "X-Amz-Signature", "Ocp-Apim-Subscription-Key", "X-Session-Id",
                     "X-Client-Secret", "X-Password", "Private-Token", "apikey", "X-JWT-Assertion", "Authentication-Info"] {
            for archive in [archive(request: [(name, "hunter2")]), archive(response: [(name, "hunter2")])] {
                XCTAssertTrue(archive.hasSecrets, name)
                XCTAssertFalse(String(decoding: try archive.json(redacting: true), as: UTF8.self).contains("hunter2"), name)
                XCTAssertTrue(String(decoding: try archive.json(redacting: false), as: UTF8.self).contains("hunter2"), name)
            }
        }
        let plain = archive("https://a.test/?q=1&page=2", request: [("Accept", "*/*"), (":authority", "a.test"), ("Sec-WebSocket-Key", "x"), ("Referer", "https://a.test/?q=2")],
                            response: [("Access-Control-Allow-Credentials", "true"), ("Cache-Control", "no-store"), ("ETag", "x")])
        XCTAssertFalse(plain.hasSecrets, "asked at every export, the question would be answered unread")
    }

    func testSignInDetailsInAddressesAreFoundAndLeftOut() throws {
        for name in ["access_token", "api_key", "key", "X-Amz-Signature", "sig", "code", "client%5Fsecret"] {
            let url = "https://a.test/x?a=%20b&\(name)=hunter2&c=d|e#top"
            let archive = archive(url)
            XCTAssertTrue(archive.hasSecrets, name)
            let text = String(decoding: try archive.json(redacting: true), as: UTF8.self)
            XCTAssertFalse(text.contains("hunter2"), name)
            XCTAssertEqual(try HTTPArchive.read(Data(text.utf8)).entries[0].exchange.url, url.replacingOccurrences(of: "hunter2", with: "(removed)"), "the rest stays as it was")
        }
        // An address in a header, its fragment too.
        for (name, value) in [("Referer", "https://a.test/?token=hunter2"), ("Location", "app://back#access_token=hunter2&state=1"), (":path", "/x?key=hunter2")] {
            let archive = archive(request: [(name, value)])
            XCTAssertTrue(archive.hasSecrets, name)
            XCTAssertFalse(String(decoding: try archive.json(redacting: true), as: UTF8.self).contains("hunter2"), name)
        }
    }

    func testOtherFilesAreRefusedAndOddEntriesSkipped() throws {
        for text in ["", "[]", "{\"log\":{}}"] { XCTAssertThrowsError(try HTTPArchive.read(Data(text.utf8)), text) }
        let odd = #"{"log":{"entries":[{},{"request":{"method":"GET","url":"http://a/"},"time":1e99,"response":{"status":200,"content":{"size":9}}}]}}"#
        let read = try HTTPArchive.read(Data(odd.utf8))
        XCTAssertEqual(read.entries.count, 1)
        XCTAssertEqual(read.entries[0].exchange.responseBody?.dropped, true, "a size without its text was not kept")
    }
}

final class RequestDraftTests: XCTestCase {
    private func draft(_ change: (inout RequestDraft) -> Void = { _ in }) -> RequestDraft {
        var exchange = HTTPExchange(method: "post", url: "https://a.test/x", requestHeaders: [("Host", "a.test"), ("X-A", "1:2"), ("Content-Length", "2")], status: 200)
        exchange.requestBody = .init(size: 2, data: Data("hi".utf8))
        var draft = RequestDraft(exchange); change(&draft); return draft
    }

    func testAnUnchangedDraftIsTheRequest() throws {
        let request = try draft().written()
        XCTAssertEqual(request.method, "POST"); XCTAssertEqual(request.body, Data("hi".utf8))
        XCTAssertEqual(request.headers.map { [$0.0, $0.1] }, [["X-A", "1:2"]], "what the client sets for itself is left to it")
    }

    func testWhatCannotBeSentIsNamed() {
        XCTAssertNil(draft().problem)
        XCTAssertEqual(draft { $0.method = "GET /" }.problem, .method)
        for url in ["", "a.test", "ftp://a.test/", "https://"] { XCTAssertEqual(draft { $0.url = url }.problem, .url, url) }
        XCTAssertEqual(draft { $0.headers = "A: 1\n\nno colon" }.problem, .header(3))
        XCTAssertEqual(draft { $0.headers = "bad name: 1" }.problem, .header(1))
    }

    /// `URL` escaped what was escaped already as soon as one character needed it.
    func testAnAddressGoesAsItIsWritten() throws {
        for url in ["https://a.test/x%20y|z", "https://a.test/{\"a\"}?q={'a':[1,%22]}", "https://a.test/%zz", "HTTPS://A.test:8443/a^b?c=d%2Fe|f#g", "http://[::1]:80/x|%41", "https://a.test/路径?q=中%20", "https://a.test"] {
            XCTAssertEqual(try draft { $0.url = url }.written().url, url)
            var exchange = HTTPExchange(method: "GET", url: url, requestHeaders: [], status: 200)
            exchange.requestBody = .init(size: 0, data: Data())
            XCTAssertEqual(try RequestDraft(exchange).written().url, url)
        }
        // What the core refuses in an address, and only that.
        XCTAssertEqual(try draft { $0.url = " https://a.test/a b%20c|d?e=<f> \n" }.written().url, "https://a.test/a%20b%20c|d?e=%3Cf%3E")
        XCTAssertEqual(try draft { $0.url = "https://例子.测试:8443/a%20|" }.written().url, "https://xn--fsqu00a.xn--0zwm56d:8443/a%20|")
    }

    func testABinaryBodyIsSentAsItWas() throws {
        var exchange = HTTPExchange(method: "PUT", url: "https://a.test/", requestHeaders: [], status: 200)
        exchange.requestBody = .init(size: 2, data: Data([0xFF, 0]))
        XCTAssertEqual(try RequestDraft(exchange).written().body, Data([0xFF, 0]))
    }
}
