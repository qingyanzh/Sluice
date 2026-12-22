import AppKit
import XCTest

/// A window that draws as the one in front: off screen it is never key, and a window at the back is
/// drawn grey, which hid colours from review for a month.
final class FrontWindow: NSWindow {
    var front = false
    override var isKeyWindow: Bool { front || super.isKeyWindow }
    override var isMainWindow: Bool { front || super.isMainWindow }
    @objc(_hasActiveAppearance) func activeLook() -> Bool { front }
    @objc(_hasKeyAppearance) func keyLook() -> Bool { front }
    @objc(_hasMainAppearance) func mainLook() -> Bool { front }
    @objc(hasKeyAppearance) func keyLook2() -> Bool { front }
    @objc(hasMainAppearance) func mainLook2() -> Bool { front }
    @objc(_hasActiveControls) func activeControls() -> Bool { front }

    /// The window as the window server draws it, off screen too.
    func shoot(_ file: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l\(windowNumber)", file.path]
        try process.run()
        process.waitUntilExit()
    }
}
