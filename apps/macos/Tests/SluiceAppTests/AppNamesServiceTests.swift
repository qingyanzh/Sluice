import XCTest
@testable import SluiceApp

final class AppNamesServiceTests: XCTestCase {
    func testSystemServicesAndToolsGetReadableNames() {
        let named = { (zh: String, en: String) in Localization.isEnglish ? en : zh }
        XCTAssertEqual(AppNames.serviceName("apsd", path: "/System/Library/PrivateFrameworks/ApplePushService.framework/apsd"), named("Apple 推送服务", "Apple Push Service"))
        XCTAssertEqual(AppNames.serviceName("com.apple.WebKit.Networking", path: nil), named("网页内容（WebKit）", "Web Content (WebKit)"))
        XCTAssertTrue(AppNames.serviceName("someunknownd", path: "/usr/libexec/someunknownd")?.hasPrefix("someunknownd") == true, "marked as a system service")
        XCTAssertNil(AppNames.serviceName("curl", path: "/usr/bin/curl"), "a tool people run keeps its own name")
        XCTAssertNil(AppNames.serviceName("mytool", path: "/Users/x/bin/mytool"))
    }

    func testAnInterpreterIsNamedByTheScriptItRuns() {
        XCTAssertEqual(AppNames.script(in: ["node", "--no-warnings", "/opt/homebrew/lib/node_modules/@google/gemini-cli/bundle/gemini.js"]), "@google/gemini-cli")
        XCTAssertEqual(AppNames.script(in: ["python3", "-u", "/Users/x/tools/fetch.py"]), "fetch")
        XCTAssertNil(AppNames.script(in: ["node"]), "a REPL runs no script")
        let key = "node" + AppNames.scriptSeparator + "@google/gemini-cli"
        XCTAssertEqual(AppNames.display(key), "Gemini CLI（node）")
        XCTAssertEqual(AppNames.executable(key), "node", "a PROCESS-NAME rule names the executable")
        XCTAssertNotNil(AppNames.arguments(of: Int(getpid())), "this process's own arguments can be read")
    }

    func testNestedProductsDeveloperToolsAndVendorDaemonsAreNamedForWhatTheyAre() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("appnames-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        func app(_ path: String, id: String, name: String) throws -> String {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundleName": name, "CFBundlePackageType": "APPL"]
            try (plist as NSDictionary).write(to: url.appendingPathComponent("Contents/Info.plist"))
            return url.path
        }
        // Claude Code installed in Sluice's own folder is Claude Code, not Sluice.
        let claude = try app("Library/Application Support/Sluice/ClaudeDesktop/x/claude.app", id: "com.anthropic.claude-code", name: "Claude Code")
        XCTAssertEqual(AppNames.nestedProduct(on: claude + "/Contents/MacOS/claude")?.name, "Claude Code")
        // Codex CLI nested inside the desktop app is the CLI, not the app around it.
        let outer = try app("Applications/ChatGPT.app", id: "com.openai.codex", name: "ChatGPT")
        _ = try app("Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app", id: "com.openai.codex.cli", name: "ChatGPT")
        XCTAssertEqual(AppNames.nestedProduct(on: outer + "/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")?.name, "Codex CLI")
        XCTAssertNil(AppNames.nestedProduct(on: outer + "/Contents/MacOS/ChatGPT"))
        XCTAssertTrue(AppNames.isDeveloperTool("/Applications/Xcode.app/Contents/Developer/usr/libexec/git-core/git-remote-http"))
        XCTAssertFalse(AppNames.isDeveloperTool("/Applications/Xcode.app/Contents/MacOS/Xcode"))
        XCTAssertNil(AppNames.vendorApplication(for: "/Users/x/Library/Application Support/Sluice/Extensions/a/SluiceClaudeExtension"))
    }
}

final class NodeRegionTests: XCTestCase {
    func testNamesPointToTheirRegion() {
        XCTAssertEqual(NodeRegion.code(for: "美国 Verizon 63.67 · 主线 AnyTLS"), "US")
        XCTAssertEqual(NodeRegion.code(for: "TW-Balancer-01"), "TW")
        XCTAssertEqual(NodeRegion.code(for: "🇯🇵 Tokyo 01"), "JP")
        XCTAssertEqual(NodeRegion.code(for: "UK 02"), "GB")
        XCTAssertEqual(NodeRegion.code(for: "香港 IPLC 03"), "HK")
        XCTAssertNil(NodeRegion.code(for: "Fast-B2-1"))
        XCTAssertNil(NodeRegion.code(for: "Balancer-B1-3"))
        XCTAssertEqual(NodeRegion.flag(for: "SG 01"), "🇸🇬"); XCTAssertNil(NodeRegion.flag(for: "TW 01"))
    }

    /// A long session sees many short-lived clients; their icons are not all kept for good.
    func testTheIconCacheStaysBounded() {
        for i in 0..<(AppNames.iconLimit + 200) { _ = AppNames.icon(AppNames.devicePrefix + "10.9.\(i / 256).\(i % 256)") }
        XCTAssertLessThanOrEqual(AppNames.cachedIconCount, 2 * AppNames.iconLimit)
    }

    /// Icons and names are worked out outside the shared lock (they read bundles on disk), so
    /// lookups from many threads at once finish, and a path reported meanwhile is not undone.
    func testLookupsFromManyThreadsFinish() {
        let path = "/System/Applications/Calculator.app/Contents/MacOS/Calculator"
        DispatchQueue.concurrentPerform(iterations: 64) { i in
            let name = "SluiceTestTool\(i % 8)"
            _ = AppNames.client(name: name, path: path, ownRequest: false)
            _ = AppNames.icon(name)
            _ = AppNames.display(name)
            _ = AppNames.path(name)
        }
        XCTAssertEqual(AppNames.path("SluiceTestTool0"), path)
    }
}
