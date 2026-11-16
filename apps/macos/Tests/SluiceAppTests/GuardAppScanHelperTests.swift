import XCTest
@testable import SluiceApp

final class GuardAppScanHelperTests: XCTestCase {
    /// A helper app inside an app (Claude Helper.app in Claude.app) is the outer app to the core,
    /// so the scan must not report it as an app of its own.
    func testAHelperInsideAnAppIsTheOuterApp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("scan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func bundle(_ path: URL, id: String) throws {
            let contents = path.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL", "CFBundleExecutable": "x"]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        }
        let outer = root.appendingPathComponent("Claude.app")
        let helper = outer.appendingPathComponent("Contents/Frameworks/Claude Helper.app")
        try bundle(outer, id: "com.anthropic.claudefordesktop")
        try bundle(helper, id: "com.anthropic.claudefordesktop.helper")
        XCTAssertEqual(GuardAppScan.bundleID(ofExecutable: helper.appendingPathComponent("Contents/MacOS/x").path), "com.anthropic.claudefordesktop")
        XCTAssertEqual(GuardAppScan.bundleID(ofExecutable: outer.appendingPathComponent("Contents/MacOS/x").path), "com.anthropic.claudefordesktop")
        // The one rule, shared by the scan, the running-app list and the app picker.
        XCTAssertEqual(GuardableApp.outermostApp(helper)?.lastPathComponent, "Claude.app")
        XCTAssertEqual(GuardableApp.outermostApp(helper).flatMap(GuardableApp.bundleID(ofApp:)), "com.anthropic.claudefordesktop")
        XCTAssertNil(GuardableApp.outermostApp(URL(fileURLWithPath: "/usr/bin/curl")), "a tool is no app")
    }
}
