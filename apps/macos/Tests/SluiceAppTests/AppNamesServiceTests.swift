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
}
