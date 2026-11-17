import SluiceMenuKit
import SwiftUI
import XCTest
@testable import SluiceApp

final class SignInSnapshot: XCTestCase {
    @MainActor func testRenderSignIn() throws {
        guard let out = ProcessInfo.processInfo.environment["SNAPSHOT_OUT"] else { throw XCTSkip("set SNAPSHOT_OUT") }
        let r = ImageRenderer(content: AccountSignInView {}.foregroundStyle(DS.ink))
        r.scale = 2
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(r.cgImage))
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
    }

    @MainActor func testRenderMenuMark() throws {
        guard let out = ProcessInfo.processInfo.environment["SNAPSHOT_OUT"] else { throw XCTSkip("set SNAPSHOT_OUT") }
        let view = HStack(spacing: 20) {
            SluiceMark().fill(Color.black).frame(width: 15, height: 15)
            SluiceMark().fill(Color.black).frame(width: 60, height: 60)
        }.padding(10).background(Color.white)
        let r = ImageRenderer(content: view)
        r.scale = 4
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(r.cgImage))
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out.replacingOccurrences(of: ".png", with: "-mark.png")))
    }

    @MainActor func testRenderMenuBarLabel() throws {
        guard let out = ProcessInfo.processInfo.environment["SNAPSHOT_OUT"] else { throw XCTSkip("set SNAPSHOT_OUT") }
        let layout = MenuBarLayout(mode: .iconAndSpeed, font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold))
        let images = ["R", "G", "D"].map { MenuBarLabel.image(layout: layout, upload: "12 KB/s", download: "1.4 MB/s", modeMark: $0, showsMode: true, dark: false, ink: .black) }
        let canvas = NSImage(size: NSSize(width: (layout.imageSize.width + 12) * 3, height: 22), flipped: false) { _ in
            NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 999, height: 99).fill()
            for (i, image) in images.enumerated() { image.draw(at: NSPoint(x: CGFloat(i) * (layout.imageSize.width + 12), y: 0), from: .zero, operation: .sourceOver, fraction: 1) }
            return true
        }
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(canvas.size.width) * 8, pixelsHigh: 176, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = canvas.size
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        canvas.draw(at: .zero, from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out.replacingOccurrences(of: ".png", with: "-menubar.png")))
    }

    @MainActor func testRenderUpdateWindow() throws {
        guard let out = ProcessInfo.processInfo.environment["SNAPSHOT_OUT"] else { throw XCTSkip("set SNAPSHOT_OUT") }
        let driver = SluiceUpdateDriver()
        driver.previewPhase(.found(version: "0.1.4", notes: "· 菜单栏显示出站模式字母与网速\n· 全新的软件更新窗口\n· 修复从访达再次打开时主窗口消失", size: "32 MB"))
        let r = ImageRenderer(content: UpdateView(driver: driver).foregroundStyle(DS.ink))
        r.scale = 2
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(r.cgImage))
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out.replacingOccurrences(of: ".png", with: "-update.png")))
    }

    @MainActor func testRenderJumpBarAndUpdateButtons() throws {
        guard let out = ProcessInfo.processInfo.environment["SNAPSHOT_OUT"] else { throw XCTSkip("set SNAPSHOT_OUT") }
        let driver = SluiceUpdateDriver()
        driver.previewPhase(.upToDate)
        let view = VStack(spacing: 20) {
            SettingsJumpBar { _ in }.frame(width: 760)
            UpdateView(driver: driver)
        }.padding(20).background(DS.page).foregroundStyle(DS.ink)
        let r = ImageRenderer(content: view)
        r.scale = 2
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(r.cgImage))
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out.replacingOccurrences(of: ".png", with: "-jump.png")))
    }

    @MainActor func testRenderUpdateEvents() throws {
        guard let out = ProcessInfo.processInfo.environment["SNAPSHOT_OUT"] else { throw XCTSkip("set SNAPSHOT_OUT") }
        Updater.shared.availableVersion = "0.1.5"
        let events = AppEvents()
        events.post(.info, title: "有新版本 0.1.5 可用", action: .init(title: "查看更新") {})
        let view = VStack(spacing: 12) {
            AppEventsView(events: events, showLogs: {})
            UpdateSettingsCard().glass()
        }.frame(width: 760).padding(20).background(DS.page).foregroundStyle(DS.ink)
        let r = ImageRenderer(content: view)
        r.scale = 2
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(r.cgImage))
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out.replacingOccurrences(of: ".png", with: "-updateevents.png")))
        Updater.shared.availableVersion = nil
    }
}
