import XCTest
import Combine
@testable import SluiceApp

final class IPRegionTranslatorTests: XCTestCase {
    private let place = IPRegionTranslationRequest(countryCode: "GH", countryName: "Ghana", regionCode: "UE", region: "Upper East Region")

    private actor Transport {
        var calls = 0
        let body: Data
        let status: Int
        init(_ text: String = "上東部大区 | 加纳", status: Int = 200, quota: Bool = false) {
            self.status = status
            body = try! JSONSerialization.data(withJSONObject: ["responseStatus": 200, "quotaFinished": quota,
                                                               "responseData": ["translatedText": text]])
        }
        func fetch(_ request: URLRequest) async throws -> (Data, Int) {
            calls += 1
            try await Task.sleep(for: .milliseconds(5))
            return (body, status)
        }
    }

    func testRequestContainsOnlyPlaceNamesAndCountryContext() throws {
        let request = try XCTUnwrap(IPRegionTranslator.request(for: place))
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(url.host, "api.mymemory.translated.net")
        XCTAssertEqual(url.scheme, "https")
        let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(Set(query.map(\.name)), ["q", "langpair", "mt"])
        XCTAssertEqual(query.first { $0.name == "q" }?.value, "Upper East Region | Ghana")
        XCTAssertEqual(query.first { $0.name == "langpair" }?.value, "en|zh-CN")
        XCTAssertLessThanOrEqual(request.timeoutInterval, 6)
        XCTAssertNil(IPRegionTranslator.request(for: .init(countryCode: "GH", countryName: "Ghana", regionCode: nil, region: "A | B")))
        XCTAssertNil(IPRegionTranslator.request(for: .init(countryCode: "GH", countryName: "Ghana", regionCode: nil, region: "192.0.2.1")))
        XCTAssertNil(IPRegionTranslator.request(for: .init(countryCode: "GH", countryName: "Ghana", regionCode: nil, region: String(repeating: "a", count: 501))))
        XCTAssertEqual(IPRegionTranslator.regionName(from: "  上東部大区 ｜ 加纳  "), "上东部大区")
        XCTAssertEqual(IPRegionTranslator.regionName(from: "大阪府 | 日本"), "大阪府")
        for bad in ["Upper East Region | Ghana", "上东部大区", "<html>错误</html> | 加纳", "上东部大区 | 加纳 | 其他", "上东部\n大区 | 加纳"] {
            XCTAssertNil(IPRegionTranslator.regionName(from: bad), bad)
        }
    }

    func testConcurrentCallsShareOneRequestAndCacheSurvivesRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("translations.json")
        let transport = Transport()
        let translator = IPRegionTranslator(cacheURL: cache, fetch: { try await transport.fetch($0) })
        let place = self.place
        let results = await withTaskGroup(of: String?.self) { group in
            for _ in 0..<8 { group.addTask { await translator.translate(place) } }
            var names: [String?] = []
            for await name in group { names.append(name) }
            return names
        }
        XCTAssertTrue(results.allSatisfy { $0 == "上东部大区" })
        let calls = await transport.calls
        XCTAssertEqual(calls, 1)
        let restartedTransport = Transport(status: 503)
        let restarted = IPRegionTranslator(cacheURL: cache, fetch: { try await restartedTransport.fetch($0) })
        let cached = await restarted.translate(place)
        XCTAssertEqual(cached, "上东部大区")
        let restartCalls = await restartedTransport.calls
        XCTAssertEqual(restartCalls, 0)
        let expired = await restarted.translate(place, now: Date().addingTimeInterval(91 * 86400))
        XCTAssertNil(expired)
        let expiredCalls = await restartedTransport.calls
        XCTAssertEqual(expiredCalls, 1)
    }

    func testFailuresBackOffAndQuotaStopsOtherRequests() async {
        let now = Date()
        let failing = Transport(status: 503)
        let translator = IPRegionTranslator(fetch: { try await failing.fetch($0) })
        let first = await translator.translate(place, now: now)
        let repeated = await translator.translate(place, now: now.addingTimeInterval(899))
        XCTAssertNil(first); XCTAssertNil(repeated)
        let beforeRetry = await failing.calls
        XCTAssertEqual(beforeRetry, 1)
        _ = await translator.translate(place, now: now.addingTimeInterval(901))
        let afterRetry = await failing.calls
        XCTAssertEqual(afterRetry, 2)
        let limited = Transport(quota: true)
        let quota = IPRegionTranslator(fetch: { try await limited.fetch($0) })
        _ = await quota.translate(place, now: now)
        let other = IPRegionTranslationRequest(countryCode: "UZ", countryName: "Uzbekistan", regionCode: "QA", region: "Qashqadaryo Region")
        _ = await quota.translate(other, now: now.addingTimeInterval(3599))
        let quotaCalls = await limited.calls
        XCTAssertEqual(quotaCalls, 1)
        _ = await quota.translate(other, now: now.addingTimeInterval(3601))
        let resumedCalls = await limited.calls
        XCTAssertEqual(resumedCalls, 2)
    }

    func testPersistentCacheStaysBounded() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("cache.json")
        let transport = Transport()
        let translator = IPRegionTranslator(cacheURL: file, fetch: { try await transport.fetch($0) })
        for index in 0..<(IPRegionTranslator.maxEntries + 3) {
            _ = await translator.translate(.init(countryCode: "GH", countryName: "Ghana", regionCode: nil, region: "Region \(index)"))
        }
        let data = try Data(contentsOf: file)
        XCTAssertLessThanOrEqual(data.count, IPRegionTranslator.maxCacheBytes)
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(entries.count, IPRegionTranslator.maxEntries)
    }

    func testKnownChineseAndCityStateNamesDoNotNeedTranslation() throws {
        for (country, code, region) in [("US", "MA", "Massachusetts"), ("GH", "UE", "上东部大区"), ("CN", "JS", "Jiangsu"), ("SG", "01", "Central")] {
            let json = ["ip": "192.0.2.1", "country_code": country, "region_code": code, "region": region, "policy": "DIRECT", "provider": "fixture"]
            let info = try JSONDecoder().decode(PublicIPInfo.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertNil(info.regionTranslationRequest, country)
        }
        let json = #"{"ip":"192.0.2.1","country_code":"GH","region_code":"UE","region":"Upper East Region","policy":"DIRECT","provider":"fixture"}"#
        var info = try JSONDecoder().decode(PublicIPInfo.self, from: Data(json.utf8))
        XCTAssertNotNil(info.regionTranslationRequest)
        info.translatedRegion = "上东部大区"
        XCTAssertEqual(info.location(english: false), "加纳 · 上东部大区")
        XCTAssertEqual(info.location(english: true), "Ghana · Upper East Region")
    }

    private actor Gate {
        var continuation: CheckedContinuation<String?, Never>?
        func wait() async -> String? { await withCheckedContinuation { continuation = $0 } }
        func finish() { continuation?.resume(returning: "上东部大区"); continuation = nil }
    }

    @MainActor func testTranslationNeverBlocksIPAndOldResultsCannotOverwriteNewExit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("base.conf")
        try "[General]\nipv6=false\n[Rule]\nFINAL,DIRECT\n".write(to: config, atomically: true, encoding: .utf8)
        let suite = "RegionTranslation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(config.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        let gate = Gate()
        let started = expectation(description: "translation started")
        let json = #"{"ip":"192.0.2.1","country_code":"GH","region_code":"UE","region":"Upper East Region","policy":"DIRECT","provider":"fixture"}"#
        let first = try JSONDecoder().decode(PublicIPInfo.self, from: Data(json.utf8))
        await core.refreshIPInfo(lookup: { _ in first }, translate: { _ in started.fulfill(); return await gate.wait() })
        XCTAssertEqual(core.publicIPAddresses[.ipv4]?.ip, first.ip)
        XCTAssertFalse(core.loadingIPInfo, "A stalled translator must not keep IP detection loading")
        await fulfillment(of: [started], timeout: 1)
        let changed = try JSONDecoder().decode(PublicIPInfo.self, from: Data(#"{"ip":"192.0.2.2","country_code":"US","region_code":"MA","policy":"DIRECT","provider":"fixture"}"#.utf8))
        await core.refreshIPInfo(force: true, lookup: { _ in changed })
        await gate.finish()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(core.publicIPAddresses[.ipv4]?.ip, changed.ip)
        XCTAssertNil(core.publicIPAddresses[.ipv4]?.translatedRegion)
        let published = expectation(description: "translation published")
        let observation = ObservationWatch.value({ core.publicIPAddresses[.ipv4]?.translatedRegion }) { region in
            if region == "上东部大区" { published.fulfill() }
        }
        await core.refreshIPInfo(force: true, lookup: { _ in first }, translate: { _ in "上东部大区" })
        await fulfillment(of: [published], timeout: 1)
        observation.cancel()
        XCTAssertEqual(core.publicIPAddresses[.ipv4]?.location(english: false), "加纳 · 上东部大区")
    }
}
