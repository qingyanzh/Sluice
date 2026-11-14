import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

@MainActor final class AppPickerTests: XCTestCase {
    func testSearchMatchesNameOrBundleIdentifier() {
        let app = GuardableApp(bundleID: "com.tencent.meeting", name: "腾讯会议", path: "/Applications/TencentMeeting.app")
        XCTAssertTrue(app.matches(""))
        XCTAssertTrue(app.matches("腾讯"))
        XCTAssertTrue(app.matches("tencent"))
        XCTAssertFalse(app.matches("zoom"))
    }

    func testInstalledAppsAreListedOnceAndSorted() async {
        let apps = await GuardableApp.installed()
        XCTAssertFalse(apps.isEmpty, "the system's own apps are always there")
        XCTAssertEqual(Set(apps.map(\.bundleID)).count, apps.count)
        XCTAssertTrue(apps.contains { $0.bundleID == "com.apple.safari" })
    }

    func testPickerRenders() async throws {
        guard let folder = ProcessInfo.processInfo.environment["SLUICE_ACTION_SNAPSHOTS"] else { return }
        let view = AppPicker(title: "添加要守护的应用", multiple: true, taken: ["com.apple.safari"]) { _ in }.background(Backdrop())
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 480, height: 540), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        try await Task.sleep(for: .seconds(1.5))
        hosting.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent("app-picker.png"))
        window.contentView = nil
    }
}
