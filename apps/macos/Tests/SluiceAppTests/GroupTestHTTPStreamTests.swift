import AppKit
import XCTest
@testable import SluiceApp

@MainActor private final class GroupStreamReceipt {
    var names: [String] = []
    var result: GroupTestResult?
    var error: Error?
}

final class GroupTestHTTPStreamTests: XCTestCase {
    @MainActor func testHTTPPublishesFastResultWhileSlowResponseIsGatedInMenuMode() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let release = root.appendingPathComponent("release")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", """
        import http.server,json,pathlib,sys,time
        release=pathlib.Path(sys.argv[1])
        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self,*args): pass
            def do_POST(self):
                assert self.path=='/v1/policies/Proxy/test?stream=1&source=manual'
                self.send_response(200)
                self.send_header('Content-Type','application/x-ndjson')
                self.send_header('Connection','close')
                self.end_headers()
                def send(value):
                    self.wfile.write((json.dumps(value,ensure_ascii=False)+'\\n').encode())
                    self.wfile.flush()
                fast={'name':'香港','latency_ms':40,'error':None}
                slow={'name':'DIRECT','latency_ms':800,'error':None}
                send(dict(fast,kind='result',test_url='http://localhost/check'))
                while not release.exists(): time.sleep(0.01)
                send(dict(slow,kind='result'))
                send(dict(kind='complete',tested='Proxy',selected='DIRECT',results=[slow,fast]))
        server=http.server.HTTPServer(('127.0.0.1',0),Handler)
        print(server.server_port,flush=True)
        server.serve_forever()
        """, release.path]
        let pipe = Pipe(); server.standardOutput = pipe; server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        var portBytes = Data()
        while let byte = try pipe.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
            if byte == Data([10]) { break }; portBytes.append(byte)
        }
        let port = try XCTUnwrap(Int(String(decoding: portBytes, as: UTF8.self)))
        let receipt = GroupStreamReceipt()
        let task = Task.detached {
            do {
                let result = try await APIClient(port: port).testGroupStream("Proxy", optionCount: 2) { event in
                    await InteractiveMainActor.run {
                        if case .result(let option, _, _) = event { receipt.names.append(option.name) }
                    }
                }
                await InteractiveMainActor.run { receipt.result = result }
            } catch { await InteractiveMainActor.run { receipt.error = error } }
        }
        defer { task.cancel() }
        pump { !receipt.names.isEmpty || receipt.error != nil }
        XCTAssertNil(receipt.error)
        XCTAssertEqual(receipt.names, ["香港"])
        XCTAssertNil(receipt.result, "Fast options must appear before the slow response is released")
        try Data().write(to: release)
        pump { receipt.result != nil || receipt.error != nil }
        XCTAssertNil(receipt.error)
        XCTAssertEqual(receipt.names, ["香港", "DIRECT"])
        XCTAssertEqual(receipt.result?.results.map(\.name), ["DIRECT", "香港"], "Completion must preserve policy priority")
    }

    @MainActor private func pump(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(condition())
    }
}
