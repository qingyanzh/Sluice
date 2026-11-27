import AppKit
import XCTest
@testable import SluiceApp

final class GlobalNodeTestTests: XCTestCase {
    @MainActor func testGlobalBatchCapsAtSixteenAndPublishesBeforeCompletionInMenuMode() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let release = root.appendingPathComponent("release"), peak = root.appendingPathComponent("peak")
        let file = root.appendingPathComponent("fixture.conf")
        try "[Rule]\nFINAL,DIRECT\n".write(to: file, atomically: true, encoding: .utf8)
        let server = Process(); server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", """
        import http.server,json,pathlib,sys,time,threading,urllib.parse,os
        root=pathlib.Path(sys.argv[1]);active=0;peak=0;lock=threading.Lock()
        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self,*args):pass
            def reply(self,value):
                data=json.dumps(value).encode();self.send_response(200);self.send_header('Content-Length',len(data));self.end_headers();self.wfile.write(data)
            def do_GET(self):
                values={'/v1/status':dict(pid=os.getpid(),uid=os.getuid(),ready=True,enhanced_mode=False,config=str(root/'fixture.conf')),'/v1/mode':dict(mode='global'),'/v1/global':dict(selected='DIRECT',options=['DIRECT']),'/v1/policies':[],'/v1/subscriptions':[],'/v1/traffic':dict(up=0,down=0,active=0)}
                self.reply(values.get(self.path,{}))
            def do_POST(self):
                global active,peak
                if not self.path.startswith('/v1/nodes/'):
                    self.reply({});return
                name=urllib.parse.unquote(self.path.split('/')[3])
                with lock:
                    active+=1;seen=max(active,peak)
                    # The file is complete before N15 can see the new peak: the test reads it then.
                    (root/'peak.tmp').write_text(str(seen));os.replace(root/'peak.tmp',root/'peak');peak=seen
                if name=='N15':
                    while peak<16:time.sleep(.005)
                else:
                    while not (root/'release').exists():time.sleep(.005)
                with lock:active-=1
                self.reply(dict(node=name,outbound=name,ok=True,connect_ms=1,latency_ms=100+int(name[1:]),status=204))
        class Server(http.server.ThreadingHTTPServer):request_queue_size=64
        server=Server(('127.0.0.1',0),Handler);print(server.server_port,flush=True);server.serve_forever()
        """, root.path]
        let pipe = Pipe(); server.standardOutput = pipe; server.standardError = FileHandle.nullDevice
        try server.run()
        defer { try? Data().write(to: release); server.terminate(); server.waitUntilExit() }
        var bytes = Data()
        while let byte = try pipe.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
            if byte == Data([10]) { break }; bytes.append(byte)
        }
        let port = try XCTUnwrap(Int(String(decoding: bytes, as: UTF8.self)))
        let attachment = E2ELaunch(host: "127.0.0.1", port: port, config: file, destination: "policy", ready: root.appendingPathComponent("ready"), nodeTests: nil)
        let core = Core(attachment: attachment, discoverExisting: false)
        defer { core.stopForQuit() }
        let deadline = Date().addingTimeInterval(5)
        while core.state != .running, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(core.state, .running)
        core.testNodes((0..<17).map { "N\($0)" })
        XCTAssertTrue(core.testingGlobalNodes)
        pump { core.nodeLatencies["N15"] != nil }
        XCTAssertEqual(core.nodeLatencies["N15"], 115)
        XCTAssertFalse(core.isGlobalNodeTesting("N15"))
        XCTAssertTrue(core.testingGlobalNodes, "Fast values must appear while the remaining nodes are waiting")
        XCTAssertLessThanOrEqual(core.testingNodes.count, 16)
        XCTAssertEqual(try String(contentsOf: peak, encoding: .utf8), "16")
        let status = try await APIClient(port: port).status()
        XCTAssertGreaterThan(status.pid, 0, "Control requests must stay responsive while all probe slots are occupied")
        try Data().write(to: release)
        pump { !core.testingGlobalNodes && core.testingNodes.isEmpty }
        XCTAssertEqual((0..<17).compactMap { core.nodeLatencies["N\($0)"] }.count, 17)
        XCTAssertNil(core.lastActionError)
    }

    @MainActor private func pump(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(condition())
    }
}
