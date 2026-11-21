import XCTest
@testable import SluiceApp

final class ModuleConfigTests: XCTestCase {
    func testLinesRoundTripWithQuotesArgumentsAndIntervals() {
        let line = "广告 = \"https://e.example/a b.sgmodule\", enabled=false, argument=\"policy=%E8%8A%82%E7%82%B9%20%E9%80%89%E6%8B%A9&n=3\", update-interval=3600"
        let entry = ModuleEntry.parse(line)!
        XCTAssertEqual(entry.name, "广告")
        XCTAssertEqual(entry.location, "https://e.example/a b.sgmodule")
        XCTAssertFalse(entry.enabled)
        XCTAssertEqual(entry.arguments.map(\.0), ["policy", "n"])
        XCTAssertEqual(entry.arguments.map(\.1), ["节点 选择", "3"])
        XCTAssertEqual(entry.updateInterval, 3600)
        XCTAssertEqual(ModuleEntry.parse(entry.line), entry)
        XCTAssertTrue(entry.isRemote)
        XCTAssertEqual(ModuleEntry(name: "本地", location: "ads.sgmodule").line, "本地 = ads.sgmodule")
    }

    func testTheSectionHoldsExactlyTheEntriesAndKeepsEverythingElse() {
        let text = "[General]\nloglevel = info\n\n[Module]\n# 我的模块\nA = a.sgmodule\nB = b.sgmodule\n\n[Rule]\nFINAL,DIRECT\n"
        var entries = ModuleConfig.entries(in: text)
        XCTAssertEqual(entries.map(\.name), ["A", "B"])
        entries.swapAt(0, 1)
        entries[0].enabled = false
        let reordered = ModuleConfig.setting(entries, in: text)
        XCTAssertTrue(reordered.contains("[Module]\n# 我的模块\nB = b.sgmodule, enabled=false\nA = a.sgmodule\n\n[Rule]\nFINAL,DIRECT"), reordered)
        XCTAssertTrue(reordered.hasPrefix("[General]\nloglevel = info\n"))
        let added = ModuleConfig.setting([ModuleEntry(name: "C", location: "c.sgmodule")], in: "[Rule]\nFINAL,DIRECT\n")
        XCTAssertTrue(added.hasSuffix("[Module]\nC = c.sgmodule\n"), added)
        let removed = ModuleConfig.setting([], in: "[Module]\nA = a.sgmodule\n[Rule]\nFINAL,DIRECT\n")
        XCTAssertEqual(removed, "[Rule]\nFINAL,DIRECT\n")
        XCTAssertEqual(ModuleConfig.uniqueName("A", in: entries), "A 2")
        XCTAssertEqual(ModuleConfig.uniqueName("a=b,c", in: []), "a b c")
    }

    func testStatusDecodesWhatTheCoreSends() throws {
        let json = #"[{"name":"A","location":"a.sgmodule","enabled":true,"title":"Ads","description":null,"arguments":[["policy","REJECT","Proxy"]],"lines":3,"error":null,"skipped":null}]"#
        let status = try JSONDecoder().decode([ModuleStatus].self, from: Data(json.utf8))
        XCTAssertEqual(status[0].title, "Ads")
        XCTAssertEqual(status[0].arguments, [["policy", "REJECT", "Proxy"]])
        XCTAssertEqual(status[0].lines, 3)
    }
}
