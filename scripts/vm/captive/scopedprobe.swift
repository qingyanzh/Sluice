// Does what macOS's captive probe does: resolve and fetch http://captive.apple.com/hotspot-detect.html
// with the connection bound to one interface (Network.framework `requiredInterface`), so name
// resolution uses that interface's scoped resolver. Prints the address used and the page.
import Foundation
import Network

let name = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "en0"
let monitor = NWPathMonitor()
let sem = DispatchSemaphore(value: 0)
var interface: NWInterface?
monitor.pathUpdateHandler = { path in interface = path.availableInterfaces.first { $0.name == name }; sem.signal() }
monitor.start(queue: .global())
sem.wait(); monitor.cancel()
guard let interface else { print("RESULT no-interface \(name)"); exit(2) }
let params = NWParameters.tcp
params.requiredInterface = interface
let conn = NWConnection(host: "captive.apple.com", port: 80, using: params)
let start = Date()
func finish(_ s: String, _ code: Int32) { print(String(format: "RESULT %@ (%.1fs)", s, Date().timeIntervalSince(start))); exit(code) }
conn.stateUpdateHandler = { state in
    switch state {
    case .ready:
        let remote = conn.currentPath?.remoteEndpoint.map { "\($0)" } ?? "?"
        let req = "GET /hotspot-detect.html HTTP/1.1\r\nHost: captive.apple.com\r\nConnection: close\r\n\r\n"
        conn.send(content: req.data(using: .utf8), completion: .contentProcessed { _ in })
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
            let text = String(decoding: data ?? Data(), as: UTF8.self)
            let kind = text.contains("<TITLE>Success</TITLE>") ? "success" : (text.contains("Captive portal") ? "portal" : "other")
            finish("\(kind) via \(remote)", kind == "other" ? 1 : 0)
        }
    case .waiting(let e): finish("waiting \(e)", 3)
    case .failed(let e): finish("failed \(e)", 3)
    default: break
    }
}
conn.start(queue: .global())
DispatchQueue.global().asyncAfter(deadline: .now() + 15) { finish("timeout", 4) }
dispatchMain()
