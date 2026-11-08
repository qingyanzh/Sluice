import XCTest
import SwiftUI
@testable import SluiceApp

final class NetworkFeatureTests: XCTestCase {
    @MainActor func testIPv6TogglePreservesIPv4CacheAndOnlyLooksUpIPv6WhenEnabled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("base.conf")
        let text = "[General]\nipv6=true\n[Rule]\nFINAL,DIRECT\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        let suite = "IPToggleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(file.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        actor Lookups {
            var calls: [IPFamily] = []
            func fetch(_ family: IPFamily) throws -> PublicIPInfo {
                calls.append(family)
                let ip = family == .ipv4 ? "192.0.2.1" : "2001:db8::1"
                return try JSONDecoder().decode(PublicIPInfo.self, from: Data("{\"ip\":\"\(ip)\",\"policy\":\"DIRECT\",\"provider\":\"fixture\"}".utf8))
            }
        }
        let lookups = Lookups()
        let key = core.ipInfoRouteKey
        await core.refreshIPInfo(lookup: { try await lookups.fetch($0) })
        XCTAssertEqual(core.publicIPAddresses[.ipv4]?.ip, "192.0.2.1")
        let activeFile = URL(fileURLWithPath: core.configPath)
        try ConfigText.setGeneral("ipv6", "false", in: text).write(to: activeFile, atomically: true, encoding: .utf8)
        core.refreshSummary()
        XCTAssertEqual(core.ipInfoRouteKey, key)
        await core.refreshIPInfo(lookup: { try await lookups.fetch($0) })
        XCTAssertEqual(core.publicIPAddresses[.ipv4]?.ip, "192.0.2.1")
        XCTAssertNil(core.publicIPAddresses[.ipv6])
        XCTAssertFalse(core.loadingIPInfo)
        try text.write(to: activeFile, atomically: true, encoding: .utf8)
        core.refreshSummary()
        await core.refreshIPInfo(lookup: { try await lookups.fetch($0) })
        let calls = await lookups.calls
        XCTAssertEqual(calls.filter { $0 == .ipv4 }.count, 1)
        XCTAssertEqual(calls.filter { $0 == .ipv6 }.count, 2)
        XCTAssertEqual(core.publicIPAddresses[.ipv6]?.ip, "2001:db8::1")
    }

    func testIPv6UsesProfileDefaultAndRoundTripsSwitchWithoutChangingOtherSettings() {
        let original = "[General]\napi-listen=127.0.0.1:9\n[Rule]\nFINAL,DIRECT\n"
        XCTAssertTrue(ConfigSummary(text: original).ipv6Enabled)
        let off = ConfigText.setGeneral("ipv6", "false", in: original)
        XCTAssertFalse(ConfigSummary(text: off).ipv6Enabled)
        XCTAssertTrue(off.contains("api-listen=127.0.0.1:9"))
        XCTAssertTrue(off.contains("FINAL,DIRECT"))
        XCTAssertTrue(ConfigSummary(text: ConfigText.setGeneral("ipv6", "true", in: off)).ipv6Enabled)
    }

    func testRelayLatencyUsesComposedRouteAndKeepsHopOrder() {
        let group = PolicyGroup(group: "Chain", type: "relay", selected: "Entry", options: [
            GroupOption(name: "Entry", latencyMs: 12), GroupOption(name: "Exit", latencyMs: 34)])
        let lookup = PolicyLatencyLookup(groups: [group], measurements: ["Chain": 287, "Entry": 12, "Exit": 34])
        XCTAssertEqual(PolicyOrganization(document: StructuredConfig(""), groups: [group], nodes: []).chain(from: "Chain"), ["Chain", "Entry", "Exit"])
        XCTAssertEqual(lookup.leaf("Chain"), "Chain")
        XCTAssertEqual(lookup.latency("Chain"), 287)
        XCTAssertEqual(MenuPolicyPresentation.selectionLabel(group, lookup: lookup), "Entry → Exit")
        let candidates = MenuPolicyPresentation.testCandidates(groups: [group], nodes: [], preferred: ["Chain"])
        XCTAssertTrue(candidates.contains("Chain"))
    }

    func testBatchCannotTurnDirectMembersIntoAChainAndDoesNotPartiallyEdit() throws {
        let text = "[Proxy Group]\nA=select,Entry,Exit\nB=select,DIRECT,Entry\n[Rule]\nFINAL,A\n"
        var document = StructuredConfig(text)
        var patch = StructuredConfig.BatchPatch(); patch.groupType = "relay"
        XCTAssertThrowsError(try document.applyBatch(patch, to: Set(document.groups.map(\.id)), in: "Proxy Group"))
        XCTAssertEqual(document.serialise(), text)
        XCTAssertThrowsError(try document.applyBatch(patch, to: [document.groups[0].id], in: "Proxy Group"))
        XCTAssertEqual(document.serialise(), text)
    }

    func testCountryFlagLocalizationAndStrictFamilyValidation() throws {
        let json = #"{"ip":"2001:db8::1","country":"Japan","country_code":"JP","region":"东京","city":"东京","isp":"Example Network","policy":"Chain","provider":"ipwho.is"}"#
        let info = try JSONDecoder().decode(PublicIPInfo.self, from: Data(json.utf8))
        XCTAssertEqual(info.flag, "🇯🇵")
        XCTAssertEqual(info.location(english: false), "日本 · 东京")
        XCTAssertEqual(info.location(english: true), "Japan · 东京")
        XCTAssertTrue(IPFamily.ipv6.matches(info.ip)); XCTAssertFalse(IPFamily.ipv4.matches(info.ip))
        XCTAssertTrue(IPFamily.ipv4.matches("192.0.2.1")); XCTAssertFalse(IPFamily.ipv4.matches("not an IP"))
        XCTAssertFalse(IPFamily.ipv6.matches("invalid:address"))
        let unknown = try JSONDecoder().decode(PublicIPInfo.self, from: Data(json.replacingOccurrences(of: "JP", with: "??").utf8))
        XCTAssertNil(unknown.flag)
        let taiwan = try JSONDecoder().decode(PublicIPInfo.self, from: Data(#"{"ip":"203.0.113.9","country":"Taiwan","country_code":"TW","policy":"DIRECT","provider":"fixture"}"#.utf8))
        XCTAssertEqual(taiwan.flag, "🇨🇳")
        XCTAssertEqual(taiwan.location(english: false), "中国台湾")
        let taiwanWithoutCode = try JSONDecoder().decode(PublicIPInfo.self, from: Data(#"{"ip":"203.0.113.10","country":"Taiwan","region":"臺北市","city":"臺北","policy":"DIRECT","provider":"fixture"}"#.utf8))
        XCTAssertEqual(taiwanWithoutCode.flag, "🇨🇳")
        XCTAssertEqual(taiwanWithoutCode.location(english: false), "中国台湾 · 台北市 · 台北")
        let mixed = try JSONDecoder().decode(PublicIPInfo.self, from: Data(#"{"ip":"192.0.2.7","country":"美国","country_code":"US","region":"加利福尼亚州","city":"聖荷西","policy":"DIRECT","provider":"fixture"}"#.utf8))
        XCTAssertEqual(mixed.location(english: false), "美国 · 加利福尼亚州", "Outside China only the state/province is shown")
        XCTAssertEqual(mixed.location(english: true), "United States · 加利福尼亚州 · 聖荷西")
        func place(_ code: String, _ region: String, _ city: String) throws -> String {
            let json = #"{"ip":"192.0.2.8","country_code":"\#(code)","region":"\#(region)","city":"\#(city)","policy":"DIRECT","provider":"fixture"}"#
            return try JSONDecoder().decode(PublicIPInfo.self, from: Data(json.utf8)).location(english: false)
        }
        XCTAssertEqual(try place("US", "俄勒冈州", "Boardman"), "美国 · 俄勒冈州")
        XCTAssertEqual(try place("US", "Oregon", "Boardman"), "美国", "A state without a Chinese name is dropped")
        XCTAssertEqual(try place("AU", "昆士蘭州", "布里斯班"), "澳大利亚 · 昆士兰州")
        XCTAssertEqual(try place("SG", "中区社区发展理事会", "新加坡"), "新加坡")
        XCTAssertEqual(try place("CN", "江苏省", "南京"), "中国大陆 · 江苏省 · 南京")
        XCTAssertEqual(try place("HK", "香港", "九龍"), "香港 · 九龙", "Hong Kong keeps its city like the mainland")
        XCTAssertEqual(PublicIPInfo.simplified("東京都"), "东京都"); XCTAssertEqual(PublicIPInfo.simplified("昆士蘭州"), "昆士兰州")
        XCTAssertEqual(LocalIPAddress(interface: "en0", address: "192.0.2.1").family, .ipv4)
        XCTAssertNotEqual(LocalIPAddress(interface: "en0", address: "192.0.2.1").displayName, "Wi-Fi", "The BSD identifier alone cannot identify Wi-Fi")

    }

    @MainActor func testIPDetailsFitNarrowWideAndDarkLayouts() async throws {
        let json = #"{"ip":"2001:db8:1234:5678:abcd:ef01:2345:6789","country":"日本","country_code":"JP","region":"东京","city":"东京","isp":"Example Network","policy":"Chain","provider":"fixture"}"#
        let ipv6 = try JSONDecoder().decode(PublicIPInfo.self, from: Data(json.utf8))
        let ipv4 = try JSONDecoder().decode(PublicIPInfo.self, from: Data(json.replacingOccurrences(of: ipv6.ip, with: "203.0.113.42").utf8))
        let locals = [LocalIPAddress(interface: "en0", address: "192.168.1.12", interfaceName: "Wi-Fi", interfaceSymbol: "wifi"),
                      LocalIPAddress(interface: "en0", address: ipv6.ip, interfaceName: "Wi-Fi", interfaceSymbol: "wifi")]
        for width: CGFloat in [480, 800, 1160] {
            for dark in [false, true] {
                let content = IPInfoContent(addresses: [.ipv4: ipv4, .ipv6: ipv6], errors: [:], loading: [], ipv6Enabled: true, local: locals)
                    .padding(20).background(DS.page).environment(\.colorScheme, dark ? .dark : .light)
                let controller = NSHostingController(rootView: content)
                let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 620), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
                panel.isReleasedWhenClosed = false; panel.contentView = controller.view
                controller.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(60))
                controller.view.layoutSubtreeIfNeeded()
                XCTAssertLessThanOrEqual(controller.view.fittingSize.width, width + 1)
                XCTAssertLessThanOrEqual(controller.view.fittingSize.height, 620)
                if let directory = ProcessInfo.processInfo.environment["SLUICE_UI_PREVIEW_DIRECTORY"],
                   let image = controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds) {
                    controller.view.cacheDisplay(in: controller.view.bounds, to: image)
                    try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("ip-details-\(Int(width))-\(dark ? "dark" : "light").png"))
                }
                panel.close()
            }
        }
    }

    func testFailedLookupsRetryQuicklyWhileSuccessfulAddressesStayCached() {
        let then = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(IPLookupFreshness.needsRefresh(last: nil, failed: false, now: then))
        XCTAssertFalse(IPLookupFreshness.needsRefresh(last: then, failed: true, now: then.addingTimeInterval(29)))
        XCTAssertTrue(IPLookupFreshness.needsRefresh(last: then, failed: true, now: then.addingTimeInterval(30)))
        XCTAssertFalse(IPLookupFreshness.needsRefresh(last: then, failed: false, now: then.addingTimeInterval(299)))
        XCTAssertTrue(IPLookupFreshness.needsRefresh(last: then, failed: false, now: then.addingTimeInterval(300)))
    }

    func testPublicIPDetailsDecodeIPv6AndDeduplicateRegionNames() throws {
        let json = #"{"ip":"2001:db8::1","country":"Example","region":"City","city":"City","isp":"Network","policy":"Chain","provider":"ipwho.is"}"#
        let info = try JSONDecoder().decode(PublicIPInfo.self, from: Data(json.utf8))
        XCTAssertEqual(info.ip, "2001:db8::1")
        XCTAssertEqual(info.location, "Example · City")
        XCTAssertEqual(info.isp, "Network")
        let unavailable = try JSONDecoder().decode(PublicIPInfo.self, from: Data(#"{"ip":"192.0.2.1","policy":"DIRECT","provider":"ipwho.is"}"#.utf8))
        XCTAssertEqual(unavailable.location, "")
    }
}
