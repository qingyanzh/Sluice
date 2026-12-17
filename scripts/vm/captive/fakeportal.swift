// A captive portal for the test VM: DNS on <ip>:53 answers every A query with <ip> (like a
// portal that catches all names before login); HTTP on <ip>:80 serves a login page until
// GET /login, then Apple's "Success" page. With a third argument, a URL, the login page is a
// redirect there instead (a portal whose page lives on another, public address). Logs every
// request to stdout.
import Foundation
import Darwin

let ip = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "192.168.64.250"
let redirect = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : nil
var loggedIn = false
func say(_ s: String) { print("\(Date()) \(s)"); fflush(stdout) }

func bindSocket(_ type: Int32, _ port: UInt16) -> Int32 {
    let fd = socket(AF_INET, type, 0)
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian
    inet_pton(AF_INET, ip, &addr.sin_addr)
    let r = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    precondition(r == 0, "bind \(ip):\(port) failed: \(errno)")
    return fd
}

Thread.detachNewThread {
    let fd = bindSocket(SOCK_DGRAM, 53)
    var buf = [UInt8](repeating: 0, count: 1500)
    while true {
        var from = sockaddr_storage(); var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) } }
        guard n > 12 else { continue }
        var q = Array(buf[0..<n])
        // Question name for the log.
        var i = 12, labels: [String] = []
        while i < n, q[i] != 0 { let l = Int(q[i]); labels.append(String(decoding: q[(i+1)..<min(n, i+1+l)], as: UTF8.self)); i += l + 1 }
        let qtype = i + 2 < n ? Int(q[i+1]) << 8 | Int(q[i+2]) : 0
        let end = i + 5
        guard end <= n else { continue }
        say("DNS \(labels.joined(separator: ".")) type \(qtype)")
        var r = Array(q[0..<end])
        r[2] = 0x81; r[3] = 0x80          // response, recursion available, no error
        r[6] = 0; r[7] = qtype == 1 ? 1 : 0; r[8] = 0; r[9] = 0; r[10] = 0; r[11] = 0
        if qtype == 1 {
            var a = [UInt8](repeating: 0, count: 4); inet_pton(AF_INET, ip, &a)
            r += [0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 5, 0, 4] + a
        }
        q = r
        _ = withUnsafePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, q, q.count, 0, $0, len) } }
    }
}

let http = bindSocket(SOCK_STREAM, 80)
listen(http, 16)
while true {
    let c = accept(http, nil, nil)
    guard c >= 0 else { continue }
    var buf = [UInt8](repeating: 0, count: 4096)
    let n = read(c, &buf, buf.count)
    let request = n > 0 ? String(decoding: buf[0..<n], as: UTF8.self) : ""
    let line = request.split(separator: "\r\n").first.map(String.init) ?? ""
    let host = request.split(separator: "\r\n").first { $0.lowercased().hasPrefix("host:") }.map(String.init) ?? ""
    if line.hasPrefix("GET /login") { loggedIn = true }
    let body = loggedIn ? "<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>"
                        : "<html><head><title>Portal</title></head><body>Captive portal login <a href=\"http://\(ip)/login\">log in</a></body></html>"
    say("HTTP \(line) \(host) -> \(loggedIn ? "Success" : "portal")")
    let response = !loggedIn && redirect != nil
        ? "HTTP/1.1 302 Found\r\nLocation: \(redirect!)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        : "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    _ = response.withCString { write(c, $0, strlen($0)) }
    close(c)
}
