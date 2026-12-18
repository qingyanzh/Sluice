import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// Draws the update window in each phase to PNGs for a look (SLUICE_REVIEW_UPDATE=<folder>).
final class UpdateWindowRenderTests: XCTestCase {
    @MainActor func testUpdateWindowPhases() throws {
        guard let folder = ProcessInfo.processInfo.environment["SLUICE_REVIEW_UPDATE"] else { throw XCTSkip("set SLUICE_REVIEW_UPDATE") }
        let phases: [(String, SluiceUpdateDriver.Phase)] = [
            ("found", .found(version: "3.0.3", notes: "改进\n• 菜单栏打开时不再跳动\n• 切换页面更流畅\n修复\n• 删除订阅后不再残留", size: "26.9 MB")),
            ("downloading", .downloading(0.42)), ("upToDate", .upToDate), ("failed", .failed("无法连接 sluice.top，检查网络后重试")),
        ]
        for dark in [false, true] {
            for (name, phase) in phases {
                let driver = SluiceUpdateDriver()
                driver.previewPhase(phase)
                let view = UpdateView(driver: driver).environment(\.colorScheme, dark ? .dark : .light)
                let host = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 480, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                let size = host.fittingSize
                window.setContentSize(size); host.frame = NSRect(origin: .zero, size: size); host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
                host.cacheDisplay(in: host.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("update-\(name)-\(dark ? "dark" : "light").png"))
            }
        }
    }
}
