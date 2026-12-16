import AppKit
import SluiceWidgetShared
import XCTest
@testable import SluiceApp

/// The desktop widgets' data (`WidgetFeed`, `WidgetSnapshotStore`; design-system.md 9.4).
@MainActor final class WidgetFeedTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("widget-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// A snapshot rewritten with the same content is not a change: no file write, no reload.
    func testOnlyAChangedSnapshotIsWritten() throws {
        let url = try folder().appendingPathComponent(WidgetSnapshotStore.fileName)
        var snapshot = WidgetSnapshot(written: Date(timeIntervalSince1970: 100), guardStatus: nil,
                                      accounts: AccountsWidgetSnapshot(services: []), words: .init())
        XCTAssertTrue(try WidgetSnapshotStore.write(snapshot, to: url))
        snapshot.written = Date(timeIntervalSince1970: 200)
        XCTAssertFalse(try WidgetSnapshotStore.write(snapshot, to: url), "a new time alone is no change")
        snapshot.words.guardTitle = "Egress Guard"
        XCTAssertTrue(try WidgetSnapshotStore.write(snapshot, to: url))
        XCTAssertEqual(WidgetSnapshotStore.read(from: url)?.words.guardTitle, "Egress Guard")
    }

    /// The file is where the widget's sandbox exception lets it read (Entitlements/Widget.entitlements).
    func testTheSnapshotLivesWhereTheWidgetMayRead() throws {
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
        XCTAssertEqual(WidgetSnapshotStore.url(home: home).path, "/Users/someone/Library/Application Support/Sluice/Widgets/snapshot.json")
        let entitlements = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Entitlements/Widget.entitlements").standardizedFileURL, encoding: .utf8)
        XCTAssertTrue(entitlements.contains("/" + WidgetSnapshotStore.relativeFolder + "/"))
    }

    /// Quotas keep the account page's colours: the theme blue with room left, red when low,
    /// neutral before the first reading.
    func testQuotaTonesFollowTheAccountPage() {
        XCTAssertEqual(WidgetFeed.quota(SavedAccountQuota(title: "五小时额度", remaining: 72, windowMinutes: 300)).tone, .accent)
        XCTAssertEqual(WidgetFeed.quota(SavedAccountQuota(title: "周额度", remaining: 5, windowMinutes: 10_080)).tone, .problem)
        let unread = WidgetFeed.quota(SavedAccountQuota(title: "周额度", remaining: nil, windowMinutes: 10_080))
        XCTAssertEqual(unread.tone, .neutral)
        XCTAssertNil(unread.remaining)
        XCTAssertEqual(WidgetFeed.quota(SavedAccountQuota(title: "五小时额度", remaining: .nan, windowMinutes: 300)).remaining, nil)
    }

    func testVerdictsMapToWidgetTones() {
        XCTAssertEqual(WidgetFeed.tone(.ok), .ok)
        XCTAssertEqual(WidgetFeed.tone(.attention), .attention)
        XCTAssertEqual(WidgetFeed.tone(.problem), .problem)
        XCTAssertEqual(WidgetFeed.tone(.checking), .neutral)
    }

    func testRecommendedDomainsAreOfferedForOlderGuards() throws {
        let preset = try XCTUnwrap(EgressGuardPreset.all.first { $0.id == "chatgpt" })
        var entry = preset.entry(policy: "", expect: [])
        XCTAssertTrue(preset.missingDomains(in: entry).isEmpty)
        entry.domains = ["chatgpt.com", "openai.com"]
        XCTAssertTrue(preset.missingDomains(in: entry).contains("oaistatic.com"))
        XCTAssertFalse(preset.missingDomains(in: entry).contains("chatgpt.com"))
        XCTAssertEqual(Set(EgressGuardPreset.all.map(\.id)).count, EgressGuardPreset.all.count, "preset ids are unique")
    }

    /// The guard widget's network words come from the one verdict (2b): layers 1–3 in the
    /// verdict's short title, a failed exit and confirming never as “waiting for the network”.
    func testGuardCardWordsTheNetworkFromTheVerdict() {
        func verdict(_ c: NetworkVerdictPresentation.Conclusion) -> NetworkVerdictPresentation {
            NetworkVerdictPresentation(conclusion: c, origin: .core, evidence: [], exitNode: "HK 01", exitReason: nil)
        }
        let paused = L("未验证的连接继续暂停")
        for (c, title) in [(NetworkVerdictPresentation.Conclusion.disconnected, "等待联网"), (.captive, "需要网页认证"), (.internetDown, "外网不可达")] {
            let line = GuardDesktopLines.quietLine(verdict(c), held: 3)
            XCTAssertTrue(line.hasPrefix(L(title)) && line.hasSuffix(paused), "\(c): \(line)")
            XCTAssertTrue(verdict(c).networkDown, "\(c) holds the guard's unverified connections")
            XCTAssertEqual(EgressGuardPresentation.badge(nil, running: true, network: verdict(c)).0, L(title), "\(c)")
        }
        for c in [NetworkVerdictPresentation.Conclusion.exitFailed, .confirming(nil), .confirming(.exit), .normal] {
            XCTAssertFalse(verdict(c).networkDown, "\(c) is not a network outage")
            XCTAssertEqual(GuardDesktopLines.quietLine(verdict(c), held: 0), L("近期无拦截"), "\(c)")
            XCTAssertEqual(GuardDesktopLines.quietLine(verdict(c), held: 2), GuardStatus.heldDetail(2), "\(c)")
            XCTAssertNotEqual(EgressGuardPresentation.badge(nil, running: true, network: verdict(c)).0, L("等待联网"), "\(c)")
        }
    }
}
