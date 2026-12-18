import XCTest
@testable import SluiceApp

@MainActor final class UpdateFeedTests: XCTestCase {
    func testDelegateExposesSparklesOptionalSelector() {
        XCTAssertTrue(UpdateFeedDelegate().responds(to: NSSelectorFromString("feedURLStringForUpdater:")))
        XCTAssertTrue(UpdateFeedDelegate().responds(to: NSSelectorFromString("updater:willInstallUpdate:")))
        XCTAssertTrue(UpdateFeedDelegate().responds(to: NSSelectorFromString("updater:didAbortWithError:")))
    }

    func testSelectsNativePackageForEveryOfficialFeed() {
        for path in UpdateFeed.paths {
            let url = URL(string: "https://sluice.top\(path)")!
            XCTAssertEqual(UpdateFeed.selected(url, appleSilicon: true).absoluteString, "https://sluice.top/downloads/appcast-arm64.xml")
            XCTAssertEqual(UpdateFeed.selected(url, appleSilicon: false).absoluteString, "https://sluice.top/downloads/appcast-x86_64.xml")
            XCTAssertEqual(UpdateInfo(info: [:], feedURL: url).channel, "稳定版")
        }
    }

    func testPreservesCustomAndLegacyGithubFeeds() {
        for value in ["https://updates.example.com/appcast.xml", "https://github.com/qingyanzh/Sluice/releases/latest/download/appcast.xml",
                      "http://sluice.top/downloads/appcast.xml", "https://sluice.top/downloads/beta.xml",
                      "https://sluice.top/downloads/appcast.xml?channel=beta", "https://sluice.top:8443/downloads/appcast.xml",
                      "https://sluice.top/downloads/appcast.xml#beta"] {
            let url = URL(string: value)!
            XCTAssertEqual(UpdateFeed.selected(url, appleSilicon: true), url)
            XCTAssertEqual(UpdateFeed.selected(url, appleSilicon: false), url)
        }
    }
}
