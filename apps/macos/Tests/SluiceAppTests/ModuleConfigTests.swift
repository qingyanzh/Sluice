import XCTest
@testable import SluiceApp

final class ModuleConfigTests: XCTestCase {
    func testModuleFieldsCannotInjectSectionsOrBecomeComments() {
        for name in ["#hidden", ";hidden", "//hidden", "[General]", "A\n[General]", "A=B", "A,B"] {
            XCTAssertNotNil(ModuleEntry(name: name, location: "module.sgmodule").problem, name)
        }
        for location in ["a\n[General]\nscripting=false", "a\r[Rule]", "a\".sgmodule"] {
            XCTAssertNotNil(ModuleEntry(name: "Module", location: location).problem, location)
        }
        let allowed = ModuleEntry(name: "Module", location: "/tmp/path with spaces,a.sgmodule")
        XCTAssertNil(allowed.problem)
        XCTAssertEqual(ModuleEntry.parse(allowed.line), allowed)
    }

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

final class ConfigLineInjectionTests: XCTestCase {
    func testLineSeparatorsAreRejectedByEveryTextEditorBoundary() throws {
        for separator in ["\n", "\r", "\r\n", "\u{2028}", "\u{2029}"] {
            let injected = "Safe" + separator + "[General]"
            XCTAssertThrowsError(try SubscriptionChanges.validateName(injected))
            XCTAssertNotNil(NodeLibrary.nameProblem(injected, library: "", profiles: []))
            XCTAssertNotNil(ModuleEntry(name: injected, location: "a.sgmodule").problem)
            XCTAssertNotNil(ModuleEntry(name: "Module", location: injected).problem)
            var lan = LanSettings(); lan.user = injected; lan.password = "secret"
            XCTAssertNotNil(lan.problem)
            lan.user = "user"; lan.password = injected
            XCTAssertNotNil(lan.problem)
            lan.password = "secret"; lan.allowedIPs = injected
            XCTAssertNotNil(lan.problem)
            XCTAssertThrowsError(try RequestRules.adding(type: "PROCESS-NAME", value: injected, policy: "DIRECT", to: ""))
            XCTAssertThrowsError(try RequestRules.adding(type: "DOMAIN", value: "safe.test", policy: injected, to: ""))
            var usage = PolicyGroupUse(); usage.ruleType = "PROCESS-NAME"; usage.value = injected
            XCTAssertThrowsError(try PolicyChanges.associate("DIRECT", usage: usage, in: ""))
            var group = StructuredConfig.Group(); group.name = injected; group.members = ["DIRECT"]
            XCTAssertThrowsError(try PolicyChanges.upsert(group, originalName: nil, usage: .init(), in: "", knownGroups: []))
            var mapping = StructuredConfig.Group.NetworkMapping(); mapping.pattern = injected
            group.name = "Group"; group.type = "subnet"; group.members = []; group.defaultPolicy = "DIRECT"; group.networkMappings = [mapping]
            XCTAssertNotNil(group.strategyValidationError)
        }
    }
}
