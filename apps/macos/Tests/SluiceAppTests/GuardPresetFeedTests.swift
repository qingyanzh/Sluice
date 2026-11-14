import XCTest
@testable import SluiceApp

final class GuardPresetFeedTests: XCTestCase {
    override func tearDown() {
        GuardPresetFeed.accept(Data(#"{"version":1,"presets":{}}"#.utf8))
        super.tearDown()
    }

    func testTheOnlineListOnlyAddsCheckedDomains() {
        let json = #"{"version":1,"presets":{"chatgpt":{"domains":["New-Edge.OpenAI.com","bad domain","..",".x.com","chatgpt.com"]}}}"#
        XCTAssertEqual(GuardPresetFeed.accept(Data(json.utf8)), true, "something new")
        XCTAssertEqual(GuardPresetFeed.domains(for: "chatgpt"), ["chatgpt.com", "new-edge.openai.com"])
        let preset = EgressGuardPreset.all.first { $0.id == "chatgpt" }!
        XCTAssertTrue(preset.domains.contains("new-edge.openai.com"), "merged into the preset")
        XCTAssertEqual(preset.domains.filter { $0 == "chatgpt.com" }.count, 1, "no duplicates")
        XCTAssertEqual(GuardPresetFeed.accept(Data(json.utf8)), false, "the same list again brings nothing new")
        XCTAssertNil(GuardPresetFeed.accept(Data(#"{"version":2,"presets":{}}"#.utf8)), "an unknown format is ignored")
        XCTAssertNil(GuardPresetFeed.accept(Data("not json".utf8)))
    }

    func testTheWebsiteListIsValidAndCoversThePresets() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../website/guard/presets.json").standardized
        let feed = try JSONDecoder().decode(GuardPresetFeed.Feed.self, from: Data(contentsOf: url))
        XCTAssertEqual(feed.version, 1)
        for preset in EgressGuardPreset.builtIn where !preset.domains.isEmpty {
            XCTAssertNotNil(feed.presets[preset.id], "\(preset.id) is in the online list")
        }
        XCTAssertTrue(feed.presets.values.flatMap(\.domains).allSatisfy(GuardPresetFeed.isDomain))
    }

    func testCommonPresetsComeFirst() {
        XCTAssertTrue(EgressGuardPreset.builtIn.contains { $0.id == "netflix" && !$0.isCommon })
        XCTAssertTrue(EgressGuardPreset.builtIn.first?.isCommon == true)
        XCTAssertTrue(EgressGuardPreset.commonIDs.isSubset(of: Set(EgressGuardPreset.builtIn.map(\.id))))
    }
}
