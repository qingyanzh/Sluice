import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

final class MitmSettingsTests: XCTestCase {
    func testReadsAndRewritesOnlyItsKeys() {
        let text = "[General]\nloglevel = info\n\n[MITM]\nhostname = a.test, *.b.test\nca-cert = /tmp/ca.crt\n# keep me\n\n[Rule]\nFINAL,DIRECT\n"
        var settings = MitmSettings(text)
        XCTAssertEqual(settings.hostnames, ["a.test", "*.b.test"])
        XCTAssertTrue(settings.enabled && !settings.httpCapture && settings.customCA && settings.active)
        settings.include("C.test"); settings.include("a.test"); settings.httpCapture = true; settings.enabled = false
        let out = RewriteMitmConfig.applying(settings, to: text)
        XCTAssertEqual(out, "[General]\nloglevel = info\n\n[MITM]\nhostname = a.test, *.b.test, c.test\nca-cert = /tmp/ca.crt\n# keep me\nenable = false\nhttp-capture = true\n\n[Rule]\nFINAL,DIRECT\n")
        let again = MitmSettings(out)
        XCTAssertFalse(again.enabled); XCTAssertTrue(again.httpCapture); XCTAssertFalse(again.active)
        XCTAssertEqual(RewriteMitmConfig.applying(again, to: out), out, "applying the same settings changes nothing")
    }

    func testAddsASectionWhenThereIsNoneAndUnexcludesAHost() {
        var settings = MitmSettings("[Rule]\nFINAL,DIRECT")
        XCTAssertTrue(settings.hostnames.isEmpty && !settings.active)
        settings.httpCapture = true
        XCTAssertEqual(RewriteMitmConfig.applying(settings, to: "[Rule]\nFINAL,DIRECT"), "[Rule]\nFINAL,DIRECT\n[MITM]\nhttp-capture = true\n")
        var excluded = MitmSettings("[MITM]\nhostname = *.x.test, -api.x.test\n")
        excluded.include("api.x.test")
        XCTAssertEqual(excluded.hostnames, ["*.x.test", "api.x.test"])
        let globs = MitmSettings("[MITM]\nhostname = *.gstatic.com, api.example.com:8443, -ads.gstatic.com\n")
        XCTAssertTrue(globs.covers("www.gstatic.com")); XCTAssertTrue(globs.covers("API.example.com"))
        XCTAssertFalse(globs.covers("ads.gstatic.com"), "an exclusion wins"); XCTAssertFalse(globs.covers("gstatic.com.evil.test"))
    }

    func testEachStateSaysOneThingToDoNext() {
        let now = Date(timeIntervalSince1970: 1_800_000_000), past = now.addingTimeInterval(-1)
        XCTAssertEqual(MitmCertificate.state(expires: past, trusted: true, now: now), .expired(past), "trust does not bring an expired one back")
        XCTAssertEqual(MitmCertificate.state(expires: now.addingTimeInterval(1), trusted: false, now: now), .untrusted)
        XCTAssertEqual(MitmCertificate.state(expires: nil, trusted: true, now: now), .trusted)

        let ready = MitmSettings("[MITM]\nhostname = a.test, -b.test\n"), none = MitmSettings("[MITM]\nhostname = -b.test\n")
        let off = MitmSettings("[MITM]\nhostname = a.test\nenable = false\n"), own = MitmSettings("[MITM]\nhostname = a.test\nca-p12 = x\n")
        let cases: [(MitmSettings, MitmCertificate.State, MitmReadiness.Step)] = [
            (ready, .missing, .generate), (ready, .expired(past), .renew), (ready, .untrusted, .trust), (off, .untrusted, .trust),
            (off, .trusted, .enable), (none, .trusted, .addHost), (ready, .trusted, .ready), (own, .missing, .ready), (own, .expired(past), .ready),
        ]
        for (settings, certificate, step) in cases {
            let readiness = MitmReadiness(settings, certificate: certificate)
            XCTAssertEqual(readiness.step, step)
            XCTAssertEqual(readiness.action == nil, step == .ready, "\(step)")
            XCTAssertFalse(readiness.title.isEmpty || readiness.detail.isEmpty)
        }
    }

    func testABroadWildcardWritesVisibleAPIExclusionsOnce() {
        XCTAssertTrue(["*", "*.com", "*:8443"].allSatisfy(MitmSettings.isBroad))
        XCTAssertFalse(["*.example.com", "a.test", "-*"].contains(where: MitmSettings.isBroad))

        var settings = MitmSettings("[MITM]\nhostname = api.openai.com\n")
        settings.include("*")
        XCTAssertEqual(settings.hostnames.last, "*")
        XCTAssertTrue(settings.hostnames.contains("-*.anthropic.com") && settings.hostnames.contains("-github.com"))
        XCTAssertFalse(settings.hostnames.contains("-*.openai.com"), "a host the list names is not excluded")
        XCTAssertFalse(settings.covers("api.anthropic.com")); XCTAssertTrue(settings.covers("api.openai.com"))
        XCTAssertTrue(settings.covers("www.example.com"))
        XCTAssertEqual(settings.listedAPIExclusions.count, MitmSettings.commonAPIExclusions.count - 1)

        // Removed exclusions stay removed while a wildcard is already there.
        settings.hostnames.removeAll { $0 == "-*.anthropic.com" }
        settings.include("*.com")
        XCTAssertFalse(settings.hostnames.contains("-*.anthropic.com"))

        // Specific hosts never bring them in; the editor sheet adds them the same way.
        var specific = MitmSettings("")
        specific.include("*.example.com")
        XCTAssertEqual(specific.hostnames, ["*.example.com"])
        var typed = MitmSettings("[MITM]\nhostname = a.test\n")
        typed.hostnames = ["a.test", "-*.openai.com", "*"]
        typed.excludeCommonAPIs(ifBroadenedFrom: ["a.test"])
        XCTAssertEqual(typed.hostnames.filter { $0 == "-*.openai.com" }.count, 1)
        XCTAssertEqual(typed.hostnames.suffix(3), ["a.test", "-*.openai.com", "*"])
    }

    func testNotesAreWordedAndToned() throws {
        let json = #"{"id":1,"time_ms":1763000000000,"network":"https","target":"a.test:443","policy":"P","rule":"FINAL","outbound":"JP","process":null,"src":null,"peak_up":2048,"peak_down":900000,"rule_ms":3,"connect_ms":120,"notes":[{"kind":"rule","node":"HK","detail":"FINAL"},{"kind":"failed","node":"HK","ms":40,"detail":"refused"},{"kind":"retry","node":"JP"},{"kind":"connected","node":"JP","ms":120}]}"#
        let c = try JSONDecoder().decode(Connection.self, from: Data(json.utf8))
        XCTAssertEqual([c.peakUp, c.peakDown], [2048, 900000]); XCTAssertEqual(c.ruleMs, 3); XCTAssertEqual(c.connectMs, 120)
        XCTAssertEqual(c.notes.map(\.tone), ["ok", "fail", "warn", "ok"])
        XCTAssertEqual(c.notes[1].text, L("经 HK 连接失败（40 ms）：refused"))
        XCTAssertEqual(c.notes[3].text, L("经 JP 建立连接，耗时 120 ms"))
        let row = DashboardRequest(c)
        XCTAssertEqual(row.notes.count, 4)
        XCTAssertEqual(row.peakDown, 900000)
    }

    func testRequestMenuOffersDecryptionOnlyForUndecryptedNamedHTTPS() throws {
        let https = #"{"id":2,"time_ms":1,"network":"https","target":"shop.test:443","policy":"P","rule":"FINAL","outbound":"JP","process":null,"src":null}"#
        let facts = RequestFacts(try JSONDecoder().decode(Connection.self, from: Data(https.utf8)))
        XCTAssertTrue(RequestMenu.entries(for: facts, policies: [], canEditRules: true, canClose: false).contains(.action("解密此主机的 HTTPS（MITM）", enabled: true, .decrypt("shop.test"))))
        var decrypted = facts; decrypted.httpID = 2
        XCTAssertFalse(RequestMenu.entries(for: decrypted, policies: [], canEditRules: true, canClose: false).contains { if case .action(_, _, .decrypt) = $0 { true } else { false } })
        let address = #"{"id":3,"time_ms":1,"network":"https","target":"1.2.3.4:443","policy":"P","rule":"FINAL","outbound":"JP","process":null,"src":null}"#
        XCTAssertFalse(RequestMenu.entries(for: RequestFacts(try JSONDecoder().decode(Connection.self, from: Data(address.utf8))), policies: [], canEditRules: true, canClose: false)
            .contains { if case .action(_, _, .decrypt) = $0 { true } else { false } }, "an IP address has no host name to decrypt")
    }

    /// SLUICE_PAGE_SNAPSHOTS writes the timing tab and the MITM popover.
    @MainActor func testTimingTabAndPopoverRender() throws {
        guard let folder = ProcessInfo.processInfo.environment["SLUICE_PAGE_SNAPSHOTS"] else { throw XCTSkip("snapshots only") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "MitmRender.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = root.appendingPathComponent("base.conf")
        try "[MITM]\nhostname = api.example.com, *.gstatic.com\nhttp-capture = true\n[Rule]\nFINAL,DIRECT\n".write(to: config, atomically: true, encoding: .utf8)
        defaults.set(config.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        let json = #"{"id":1,"time_ms":1763000000000,"end_ms":1763000004200,"network":"https","target":"www.gstatic.com:443","policy":"Proxy","rule":"DOMAIN-SUFFIX,gstatic.com","outbound":"JP 02","process":null,"internal":true,"src":null,"up":417,"down":4096,"peak_up":2048,"peak_down":91000,"rule_ms":3,"connect_ms":184,"notes":[{"kind":"rule","node":"HK 01","detail":"DOMAIN-SUFFIX,gstatic.com"},{"kind":"timeout","node":"HK 01","ms":10000},{"kind":"retry","node":"JP 02"},{"kind":"connected","node":"JP 02","ms":184}]}"#
        let row = DashboardRequest(try JSONDecoder().decode(Connection.self, from: Data(json.utf8)))
        func shoot(_ view: some View, _ size: NSSize, _ name: String) throws {
            let host = NSHostingView(rootView: view.environment(core).foregroundStyle(DS.ink).background(DS.surface))
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: size.width, height: size.height), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host; window.orderBack(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep); window.orderOut(nil)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
        }
        try shoot(RequestInspector(row: row, active: false, initialTab: .timing).frame(width: 1000, height: 380), NSSize(width: 1000, height: 380), "dashboard-timing.png")
        try shoot(MitmPopover(settings: MitmSettings("[MITM]\nhostname = *.gstatic.com\nenable = false\n"), suggestedHost: "www.gstatic.com"), NSSize(width: 380, height: 420), "mitm-popover.png")
    }
}
