import AppKit
import Foundation
import XCTest
@testable import SluiceApp

private final class MenuTrackingView: RowContextMenu.MenuView {
    var onTrack: ((NSMenu, NSEvent) -> Void)?

    override func track(_ menu: NSMenu, with event: NSEvent) { onTrack?(menu, event) }
}

final class LiveAPITests: XCTestCase {
    private let active = #"{"id":71,"start_ms":1793286962123,"network":"tcp","target":"example.com:443","src":"127.0.0.1:53721","rule":"FINAL","policy":"Proxy","chain":["Proxy","Auto","HK"],"outbound":"HK","process":"Safari","up":4294967296,"down":9000,"rate_up":1024,"rate_down":2048}"#

    @MainActor
    func testRowMenuMouseEventsTrackSnapshotAcrossRefresh() throws {
        _ = NSApplication.shared // the menu's action goes through it
        let view = MenuTrackingView()
        var performed: [String] = []
        var trackedEvents: [NSEvent.EventType] = []
        view.makeMenu = {
            let menu = RowContextMenu.Menu()
            menu.addAction("Original") { performed.append("original") }
            return menu
        }
        view.onTrack = { menu, event in
            trackedEvents.append(event.type)
            // Simulate a SwiftUI update while AppKit is tracking the open menu.
            view.makeMenu = {
                let menu = RowContextMenu.Menu()
                menu.addAction("Replacement") { performed.append("replacement") }
                return menu
            }
            menu.performActionForItem(at: 0)
        }
        defer { view.onTrack = nil }
        let rightClick = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                                                        timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                                                        clickCount: 1, pressure: 0))
        let controlClick = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [.control],
                                                          timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1,
                                                          clickCount: 1, pressure: 0))
        view.rightMouseDown(with: rightClick)
        view.mouseDown(with: controlClick)
        XCTAssertEqual(trackedEvents, [.rightMouseDown, .leftMouseDown])
        XCTAssertEqual(performed, ["original", "replacement"])
    }

    func testExpiredOrStoppedConnectionMenuDisablesDisconnect() throws {
        let connection = try JSONDecoder().decode(ActiveConnection.self, from: Data(active.utf8))
        let entries = RequestMenu.entries(for: RequestFacts(connection), policies: [], canEditRules: false, canClose: false)
        XCTAssertTrue(entries.contains(.action("断开连接", enabled: false, .close(connection.id))))
    }

    func testActiveConnectionDecodesCountersChainAndNullableMetadata() throws {
        let records = try JSONDecoder().decode([ActiveConnection].self, from: Data("[\(active)]".utf8))
        let connection = try XCTUnwrap(records.first)
        XCTAssertEqual(connection.id, 71)
        XCTAssertEqual(connection.startMs, 1793286962123)
        XCTAssertEqual(connection.network, "tcp")
        XCTAssertEqual(connection.policyChain, "Proxy → Auto → HK")
        XCTAssertEqual(connection.up, 4_294_967_296)
        XCTAssertEqual(connection.down, 9000)
        XCTAssertEqual(connection.rateUp, 1024)
        XCTAssertEqual(connection.rateDown, 2048)
        for query in ["aUtO", "safari", "example.com", "127.0.0.1"] { XCTAssertTrue(connection.matches(query)) }
        XCTAssertFalse(connection.matches("other-node"))
        let nullable = active.replacingOccurrences(of: #""src":"127.0.0.1:53721""#, with: #""src":null"#)
            .replacingOccurrences(of: #""process":"Safari""#, with: #""process":null"#)
        let noMetadata = try JSONDecoder().decode(ActiveConnection.self, from: Data(nullable.utf8))
        XCTAssertNil(noMetadata.src)
        XCTAssertNil(noMetadata.process)
        XCTAssertThrowsError(try JSONDecoder().decode(Connection.self, from: Data(active.utf8)),
                             "Active IDs must never be confused with routing-history IDs")
    }

    func testActiveSnapshotKeepsOpensAndClosesReceivedDuringRefresh() throws {
        let closed = try JSONDecoder().decode(ActiveConnection.self, from: Data(active.utf8))
        let opened = try JSONDecoder().decode(ActiveConnection.self,
            from: Data(active.replacingOccurrences(of: "\"id\":71", with: "\"id\":72").utf8))
        let unchanged = try JSONDecoder().decode(ActiveConnection.self,
            from: Data(active.replacingOccurrences(of: "\"id\":71", with: "\"id\":73").utf8))
        let rows = ActiveConnection.reconcile([unchanged, closed], current: [opened, unchanged], changedIDs: [71, 72])
        XCTAssertEqual(rows.map(\.id), [72, 73], "A stale snapshot must neither resurrect a closed row nor lose a new row")
    }

    func testAConnectionEventTakesItsPlaceInTheList() throws {
        func connection(_ id: Int) throws -> ActiveConnection {
            try JSONDecoder().decode(ActiveConnection.self, from: Data(active.replacingOccurrences(of: "\"id\":71", with: "\"id\":\(id)").utf8))
        }
        var list: [ActiveConnection] = []
        for id in [72, 74, 71, 73, 72] { list = ActiveConnection.placing(try connection(id), in: list) }
        XCTAssertEqual(list.map(\.id), [71, 72, 73, 74], "in display order, each connection once")
    }

    func testActiveOrderDoesNotChangeWithResponseOrderOrRates() throws {
        let first = try JSONDecoder().decode(ActiveConnection.self, from: Data(active.utf8))
        let second = try JSONDecoder().decode(ActiveConnection.self,
            from: Data(active.replacingOccurrences(of: "\"id\":71", with: "\"id\":72")
                .replacingOccurrences(of: "\"rate_up\":1024", with: "\"rate_up\":999999").utf8))
        for snapshot in [[first, second], [second, first]] {
            XCTAssertEqual(ActiveConnection.reconcile(snapshot, current: [], changedIDs: []).map(\.id), [71, 72])
        }
    }

    func testNodeTestDecodesSuccessAndFailure() throws {
        let success = #"{"node":"HK","outbound":"HK","ok":true,"connect_ms":42,"latency_ms":85,"status":204,"error":null}"#
        let result = try JSONDecoder().decode(NodeTestResult.self, from: Data(success.utf8))
        XCTAssertEqual(result.node, "HK")
        XCTAssertEqual(result.outbound, "HK")
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.connectMs, 42)
        XCTAssertEqual(result.latencyMs, 85)
        XCTAssertEqual(result.status, 204)
        XCTAssertNil(result.error)

        let failure = #"{"node":"HK","outbound":null,"ok":false,"connect_ms":null,"latency_ms":null,"status":null,"error":"connect timed out"}"#
        let failed = try JSONDecoder().decode(NodeTestResult.self, from: Data(failure.utf8))
        XCTAssertFalse(failed.ok)
        XCTAssertNil(failed.outbound)
        XCTAssertNil(failed.connectMs)
        XCTAssertNil(failed.latencyMs)
        XCTAssertNil(failed.status)
        XCTAssertEqual(failed.error, "connect timed out")
    }

    func testGroupTestDecodesPerOptionResultsIncludingFailure() throws {
        let data = Data(#"{"tested":"Auto","selected":"HK","results":[{"name":"HK","latency_ms":85},{"name":"US","latency_ms":null}]}"#.utf8)
        let result = try JSONDecoder().decode(GroupTestResult.self, from: data)
        XCTAssertEqual(result.tested, "Auto")
        XCTAssertEqual(result.selected, "HK")
        XCTAssertEqual(result.results.map(\.name), ["HK", "US"])
        XCTAssertEqual(result.results[0].latencyMs, 85)
        XCTAssertNil(result.results[1].latencyMs)
    }

    @MainActor
    func testURLSessionByteStreamDispatchesFramesAndSurfacesEOF() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LiveAPIStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var opened = false
        var frames: [SSEFrame] = []
        do {
            try await APIClient(port: 200, session: session).events {
                opened = true
            } receive: { frames.append($0) }
            XCTFail("EOF must trigger the reconnect path")
        } catch let error as APIError {
            XCTAssertEqual(error.message, "事件流已结束")
        }
        XCTAssertTrue(opened)
        XCTAssertEqual(frames, [SSEFrame(event: "log", data: #"{"message":"节点"}"#)])
    }

    /// The core gives the event stream only to the holder of the API token.
    func testEventStreamSendsTheAPIToken() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-token-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "stream-secret\n".write(to: directory.appendingPathComponent("api-token-200"), atomically: true, encoding: .utf8)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LiveAPIStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        LiveAPIStub.eventsAuthorization = nil
        _ = try? await APIClient(port: 200, session: session, tokenDirectory: directory).events(opened: {}, receive: { _ in })
        XCTAssertEqual(LiveAPIStub.eventsAuthorization, "Bearer stream-secret")
    }

    func testLiveEndpointsAndEncodedNames() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LiveAPIStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = APIClient(port: 200, session: session)
        let active = try await api.activeConnections()
        XCTAssertTrue(active.isEmpty)
        let result = try await api.test(node: "HK 东京/#%+?")
        XCTAssertEqual(result.connectMs, 10)
        let customURLResult = try await api.test(node: "HK 东京/#%+?", url: "https://example.invalid/check?a=1&b=中文#fragment")
        XCTAssertEqual(customURLResult.latencyMs, 20)
        let global = try await api.globalRoute()
        XCTAssertEqual(global.selected, "HK 东京/#%+?")
        try await api.selectGlobal("HK 东京/#%+?")
        let group = try await api.test(group: "Auto")
        XCTAssertEqual(group.results.first?.latencyMs, 20)
        let legacy = try await api.testGroupStream("Auto", optionCount: 1, receive: { _ in })
        XCTAssertEqual(legacy.results.first?.latencyMs, 20, "Older cores returning JSON must remain compatible")
        try await api.closeConnection(71)
        try await api.closeAllConnections()
        try await api.switchProfile(path: "/tmp/工作 #+%.conf")
        do {
            try await APIClient(port: 400, session: session).switchProfile(path: "/tmp/工作 #+%.conf")
            XCTFail("Validation failure must be surfaced")
        } catch let error as APIError {
            XCTAssertEqual(error.status, 400)
            XCTAssertEqual(error.localizedDescription, "line 9: invalid policy")
        }
    }
}

private final class LiveAPIStub: URLProtocol {
    nonisolated(unsafe) static var eventsAuthorization: String?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.path == "/v1/events" {
            Self.eventsAuthorization = request.value(forHTTPHeaderField: "Authorization")
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for byte in ": keepalive\n\nevent: log\r\ndata: {\"message\":\"节点\"}\r\n\r\n".utf8 {
                client?.urlProtocol(self, didLoad: Data([byte]))
            }
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let body: String
        switch (request.httpMethod, url.path) {
        case ("GET", "/v1/connections/active"): body = "[]"
        case ("DELETE", "/v1/connections/71"): body = #"{"closed":1,"id":71}"#
        case ("DELETE", "/v1/connections"): body = #"{"closed":3}"#
        // Both the plain test and the stream (which an older core answers with plain JSON) say a person asked.
        case ("POST", "/v1/policies/Auto/test") where url.query?.contains("source=manual") == true:
            body = #"{"tested":"Auto","selected":"HK","results":[{"name":"HK","latency_ms":20}]}"#
        case ("GET", "/v1/global"): body = #"{"selected":"HK 东京/#%+?","options":["DIRECT","HK 东京/#%+?"]}"#
        case ("POST", "/v1/global"):
            guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "select" })?.value == "HK 东京/#%+?" else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
            }
            body = #"{"selected":"HK 东京/#%+?"}"#
        case ("POST", "/v1/profile"):
            guard request.timeoutInterval >= 120 else {
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut)); return
            }
            guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "path" })?.value == "/tmp/工作 #+%.conf" else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
            }
            body = url.port == 400 ? #"{"error":"line 9: invalid policy"}"# : #"{"reloaded":true}"#
        default:
            let encoded = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
            guard request.httpMethod == "POST", encoded == "/v1/nodes/HK%20%E4%B8%9C%E4%BA%AC%2F%23%25%2B%3F/test" else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
            }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            // A person's test says so, for the core's record of it.
            guard items.first(where: { $0.name == "source" })?.value == "manual" else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
            }
            if let test = items.first(where: { $0.name == "url" }) {
                guard test.value == "https://example.invalid/check?a=1&b=中文#fragment" else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
                }
            }
            body = #"{"node":"HK","outbound":"HK","ok":true,"connect_ms":10,"latency_ms":20,"status":204,"error":null}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: url.port == 400 ? 400 : 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
