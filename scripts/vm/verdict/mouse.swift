// A real mouse for the test VM's window checks (`docs/acceptance.md` 1.1.2): System Events'
// `click at` does not reach SwiftUI table rows or drags, a CGEvent does. Built by verdict.sh.
//   mouse click x y [cmd]   — a left click at screen points, ⌘ held when asked
//   mouse drag x1 y1 x2 y2  — press, move in steps, release
import CoreGraphics
import Foundation
let a = CommandLine.arguments
func post(_ type: CGEventType, _ p: CGPoint, flags: CGEventFlags = []) {
    let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
    e?.flags = flags
    e?.post(tap: .cghidEventTap)
}
switch a[1] {
case "click":
    let p = CGPoint(x: Double(a[2])!, y: Double(a[3])!)
    let flags: CGEventFlags = a.count > 4 && a[4] == "cmd" ? .maskCommand : []
    post(.mouseMoved, p); usleep(80_000)
    post(.leftMouseDown, p, flags: flags); usleep(60_000)
    post(.leftMouseUp, p, flags: flags)
case "drag":
    let from = CGPoint(x: Double(a[2])!, y: Double(a[3])!), to = CGPoint(x: Double(a[4])!, y: Double(a[5])!)
    post(.mouseMoved, from); usleep(100_000)
    post(.leftMouseDown, from); usleep(300_000)
    let steps = 25
    for i in 1...steps {
        let t = Double(i) / Double(steps)
        post(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)); usleep(30_000)
    }
    usleep(300_000)
    post(.leftMouseUp, to)
default: FileHandle.standardError.write(Data("usage: mouse click x y [cmd] | mouse drag x1 y1 x2 y2\n".utf8)); exit(2)
}
