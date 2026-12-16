import XCTest
@testable import SluiceApp

final class GuardPresetFeedTests: XCTestCase {
    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: GuardPresetFeed.pendingKey)
        GuardPresetFeed.accept(Data(#"{"version":1,"presets":{}}"#.utf8), remember: false)
    }

    override func tearDown() {
        GuardPresetFeed.accept(Data(#"{"version":1,"presets":{}}"#.utf8), remember: false)
        UserDefaults.standard.removeObject(forKey: GuardPresetFeed.pendingKey)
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
        XCTAssertNil(GuardPresetFeed.accept(Data(#"{"version":1,"presets":{}}"#.utf8)), "an empty list never drops everything")
        XCTAssertTrue(GuardPresetFeed.domains(for: "chatgpt").contains("new-edge.openai.com"), "the last good list stays")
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

    func testMuseCoversItsAccountLoginAndSharedResourcesAndUpdatesOldGuards() throws {
        let muse = EgressGuardPreset.builtIn.first { $0.id == "muse" }!
        let covered = { (host: String, domains: [String]) in domains.contains { host == $0 || host.hasSuffix("." + $0) } }
        for host in ["muse.ai", "api.muse.ai", "api.meta.ai", "accountscenter.meta.com", "auth.meta.com",
                     "work.meta.com", "www.facebook.com", "graph.facebook.com", "accountscenter.instagram.com", "auth.oculus.com", "secure.oculus.com"] {
            XCTAssertTrue(covered(host, muse.domains), host)
        }
        for host in ["static.xx.fbcdn.net", "connect.facebook.net", "lookaside.fbsbx.com", "scontent.cdninstagram.com",
                     "auth.oculus.com", "www.messenger.com", "web.whatsapp.com", "www.threads.com"] {
            XCTAssertTrue(covered(host, muse.domains), "Meta-owned resource must be protected even without a recent Muse visit: \(host)")
        }
        XCTAssertTrue(muse.apps.contains("com.meta.endo"), "Muse.app reports com.meta.endo, not its display name")
        XCTAssertFalse(covered("meta.com.attacker.example", muse.domains))
        XCTAssertFalse(covered("notmeta.com", muse.domains))
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../website/guard/presets.json").standardized
        let data = try Data(contentsOf: url)
        let feed = try JSONDecoder().decode(GuardPresetFeed.Feed.self, from: data)
        XCTAssertEqual(Set(feed.presets["muse"]!.domains), Set(muse.domains))
        XCTAssertEqual(Set(feed.presets["muse"]!.apps ?? []), Set(muse.apps))
        XCTAssertEqual(Set(feed.presets["muse"]!.companions ?? []), Set(muse.companions))
        GuardPresetFeed.accept(data, remember: false)
        let old = EgressGuardSettings("[Egress Guard]\nmuse = domains=\"muse.ai,meta.ai\", policy=Proxy, expect-ip=203.0.113.1\n").entries[0]
        let next = try XCTUnwrap(GuardPresetFeed.reconciled(old, with: muse, feed: GuardPresetFeed.entry(for: "muse"))).entry
        XCTAssertTrue(next.apps.contains("com.meta.endo"), "a domain-only Muse guard gains desktop protection without a new exit")
        XCTAssertTrue(Set(next.domains).isSuperset(of: muse.domains))
        XCTAssertTrue(Set(next.companions).isSuperset(of: muse.companions))
        XCTAssertEqual(next.policy, old.policy)
        XCTAssertEqual(next.expect, old.expect)
    }

    func testAddressesAreNotDomains() {
        // Fake IPs and Google addresses were once reported as hosts for an admin to approve.
        for address in ["198.18.0.46", "142.251.154.1", "10.0.0.1", "::1"] {
            XCTAssertFalse(GuardPresetFeed.isDomain(address), address)
        }
        XCTAssertTrue(GuardPresetFeed.isDomain("antigravity-hub-auto-updater-974169037036.us-central1.run.app"))
        XCTAssertTrue(GuardPresetFeed.isDomain("chatgpt.com"))
    }

    func testDuetSharesTheClaudeGuardAndPreservesExistingExits() throws {
        // Claude Duet is its own app now (com.anthropic.aibo.macOS) on the same Claude account
        // and domains: listed in the one Claude guard, never a guard of its own.
        let claude = try XCTUnwrap(EgressGuardPreset.builtIn.first { $0.id == "claude" })
        XCTAssertTrue(claude.title.contains("Duet"), "Duet is visible in the shared preset")
        XCTAssertFalse(EgressGuardPreset.builtIn.contains { $0.id == "duet" }, "one account keeps one guard")
        XCTAssertTrue(claude.owns(app: "com.anthropic.aibo.macOS"), "the Duet app is the Claude guard's")
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../website/guard/presets.json").standardized
        let data = try Data(contentsOf: url)
        let feed = try JSONDecoder().decode(GuardPresetFeed.Feed.self, from: data)
        let published = try XCTUnwrap(feed.presets["claude"])
        XCTAssertEqual(Set(published.domains), Set(claude.domains))
        XCTAssertEqual(Set(published.apps ?? []), Set(claude.apps))
        XCTAssertEqual(Set(published.companions ?? []), Set(claude.companions))
        XCTAssertEqual(Set(published.teams ?? []), Set(claude.teams))
        XCTAssertEqual(Set(published.appPrefixes ?? []), Set(claude.appPrefixes))
        XCTAssertNil(feed.presets["duet"])
        GuardPresetFeed.accept(data, remember: false)

        for route in [false, true] {
            var old = EgressGuardSettings.Entry(name: "claude", domains: ["claude.ai", "anthropic.com"],
                                                policy: route ? "" : "既有出口", expect: ["203.0.113.9"])
            old.route = route
            old.nodes = route ? ["原有节点"] : []
            old.exitFamily = "ipv4"
            let next = try XCTUnwrap(GuardPresetFeed.reconciled(old, with: claude, feed: GuardPresetFeed.entry(for: "claude"))).entry
            XCTAssertEqual(next.name, old.name)
            XCTAssertEqual(next.title, claude.title)
            XCTAssertEqual(next.policy, old.policy)
            XCTAssertEqual(next.expect, old.expect)
            XCTAssertEqual(next.route, old.route)
            XCTAssertEqual(next.nodes, old.nodes)
            XCTAssertEqual(next.exitFamily, old.exitFamily)
            XCTAssertNil(GuardPresetFeed.reconciled(next, with: claude, feed: GuardPresetFeed.entry(for: "claude")))

            var settings = EgressGuardSettings("")
            settings.entries = [next]
            let reloaded = EgressGuardSettings(settings.applied(to: ""))
            XCTAssertEqual(reloaded.entries, [next])
            for host in ["claude.ai", "api.anthropic.com", "claudeusercontent.com", "assets.claude.com"] {
                XCTAssertEqual(reloaded.entry(covering: host)?.name, "claude", host)
            }
            for host in ["notclaude.ai", "claude.ai.attacker.example", "duet.example"] {
                XCTAssertNil(reloaded.entry(covering: host), host)
            }
        }
    }

    func testClaudeCodeAndItsTelemetryAreGuarded() {
        let claude = EgressGuardPreset.builtIn.first { $0.id == "claude" }!
        XCTAssertTrue(claude.apps.contains("com.anthropic.claude-code"), "Claude Code is its own app bundle")
        XCTAssertTrue(claude.companions.contains("datadoghq.com"), "Claude Code reports to Datadog: guarded right after it reaches Anthropic")
        // A guard made before the preset knew Claude Code is offered it, and nothing it already has.
        let old = EgressGuardSettings.Entry(name: "claude", apps: ["com.anthropic.claudefordesktop"],
                                            domains: ["claude.ai", "anthropic.com"], policy: "Proxy", expect: [])
        XCTAssertEqual(claude.missingApps(in: old), ["com.anthropic.aibo.macos", "com.anthropic.claude-code", "npm:@anthropic-ai/claude-code", "exe:sluiceclaudeextension"])
        XCTAssertTrue(claude.missingCompanions(in: old).contains("datadoghq.com"))
        XCTAssertFalse(claude.missingDomains(in: old).contains("api.anthropic.com"), "covered by anthropic.com")
    }

    func testPresetsCarryTheBundleIDsTheAppsReallyReport() {
        let apps = { (id: String) in Set(EgressGuardPreset.builtIn.first { $0.id == id }!.apps) }
        // Telegram reaches its servers by IP address: without the right bundle nothing guards it.
        XCTAssertTrue(apps("telegram").isSuperset(of: ["com.tdesktop.telegram", "ru.keepcoder.telegram"]))
        XCTAssertTrue(apps("gemini").contains("com.google.geminimacos"))
        XCTAssertTrue(apps("chatgpt").isSuperset(of: ["com.openai.codex", "com.openai.codex.cli", "com.openai.sky.cuaservice"]))
        XCTAssertTrue(apps("claude").isSuperset(of: ["com.anthropic.claudefordesktop", "com.anthropic.claude-code"]))
        let gemini = EgressGuardPreset.builtIn.first { $0.id == "gemini" }!
        XCTAssertTrue(gemini.domains.contains("cloudcode-pa.googleapis.com"), "the Gemini CLI's API with a Google sign-in")
    }

    @MainActor func testInstalledMuseUsesItsSystemApplicationIcon() throws {
        let installed = URL(fileURLWithPath: "/Applications/Muse.app")
        guard Bundle(url: installed)?.bundleIdentifier == "com.meta.endo" else { throw XCTSkip("Muse is not installed on this Mac") }
        let preset = try XCTUnwrap(EgressGuardPreset.builtIn.first { $0.id == "muse" })
        let iconSource = try XCTUnwrap(preset.applicationURL, "the registered Muse bundle must supply the preset's icon")
        XCTAssertEqual(Bundle(url: iconSource)?.bundleIdentifier, "com.meta.endo")
        let icon = AppLookup.icon(iconSource.path)
        XCTAssertGreaterThan(icon.size.width, 0)
    }

    /// On a Mac with these apps installed, each one's real bundle identifier is in its preset.
    func testInstalledServiceAppsAreCoveredByTheirPreset() throws {
        let names = ["ChatGPT": "chatgpt", "Claude": "claude", "Gemini": "gemini", "Telegram": "telegram", "Cursor": "cursor",
                     "Windsurf": "windsurf", "Perplexity": "perplexity", "Comet": "perplexity", "Poe": "poe",
                     "Spotify": "spotify", "Discord": "discord", "Muse": "muse"]
        var checked = 0
        for (name, preset) in names {
            let url = URL(fileURLWithPath: "/Applications/\(name).app")
            guard let id = Bundle(url: url)?.bundleIdentifier?.lowercased() else { continue }
            checked += 1
            let apps = EgressGuardPreset.builtIn.first { $0.id == preset }!.apps
            XCTAssertTrue(apps.contains(id), "\(name).app reports \(id), missing from the \(preset) preset")
        }
        if checked == 0 { throw XCTSkip("none of the services' apps are installed here") }
    }

    func testTheOnlineListCanAddCheckedApps() {
        let json = #"{"version":1,"presets":{"claude":{"domains":["claude.ai"],"apps":["com.example.new-app","not a bundle","com.anthropic.claude-code"]}}}"#
        XCTAssertEqual(GuardPresetFeed.accept(Data(json.utf8)), true)
        XCTAssertEqual(GuardPresetFeed.apps(for: "claude"), ["com.anthropic.claude-code", "com.example.new-app"])
        let claude = EgressGuardPreset.all.first { $0.id == "claude" }!
        XCTAssertEqual(claude.apps.filter { $0 == "com.anthropic.claude-code" }.count, 1, "no duplicates")
        XCTAssertTrue(claude.apps.contains("com.example.new-app"))
        XCTAssertEqual(GuardPresetFeed.accept(Data(json.utf8)), false, "nothing new the second time")
    }

    func testTheWebsiteListCarriesEveryBuiltInDomainAndApp() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../website/guard/presets.json").standardized
        let feed = try JSONDecoder().decode(GuardPresetFeed.Feed.self, from: Data(contentsOf: url))
        for preset in EgressGuardPreset.builtIn where !preset.domains.isEmpty {
            let online = feed.presets[preset.id]
            XCTAssertEqual(Set(preset.domains).subtracting(online?.domains ?? []), [], "\(preset.id) domains in presets.json")
        }
        let claude = try XCTUnwrap(feed.presets["claude"])
        XCTAssertTrue(claude.apps?.contains("com.anthropic.claude-code") == true)
        XCTAssertTrue((claude.apps ?? []).allSatisfy(GuardPresetFeed.isAppID))
    }

    func testCompanionsAreWrittenAndReadBack() {
        var entry = EgressGuardSettings.Entry(name: "chatgpt", apps: ["com.openai.chat"], domains: ["chatgpt.com"], policy: "P", expect: ["203.0.113.0/28"])
        entry.companions = ["statsigapi.net", "browser-intake-datadoghq.com"]
        XCTAssertTrue(entry.line.contains(#"companions="statsigapi.net,browser-intake-datadoghq.com""#), entry.line)
        let read = EgressGuardSettings("[Egress Guard]\n\(entry.line)\n").entries.first
        XCTAssertEqual(read?.companions, entry.companions)
        let preset = EgressGuardPreset.builtIn.first { $0.id == "chatgpt" }!
        XCTAssertEqual(preset.entry(policy: "P", expect: ["203.0.113.0/28"]).companions, preset.companions, "a new guard takes the preset's companions")
    }

    func testGuardsFollowThePresetBothWays() throws {
        let preset = EgressGuardPreset.builtIn.first { $0.id == "claude" }!
        let old = EgressGuardSettings.Entry(name: "claude", apps: ["com.anthropic.claudefordesktop", "com.old.retired"],
                                            domains: ["claude.ai", "old.anthropic-mirror.example"], policy: "P", expect: ["203.0.113.0/28"])
        var feed = GuardPresetFeed.Entry()
        feed.retired = ["old.anthropic-mirror.example"]
        feed.retiredApps = ["com.old.retired"]
        let (next, summary) = try XCTUnwrap(GuardPresetFeed.reconciled(old, with: preset, feed: feed))
        XCTAssertTrue(next.apps.contains("com.anthropic.claude-code"))
        XCTAssertFalse(next.apps.contains("com.old.retired"), "a retired app is dropped")
        XCTAssertFalse(next.domains.contains("old.anthropic-mirror.example"), "a retired domain is dropped")
        XCTAssertTrue(next.domains.contains("anthropic.com"))
        XCTAssertTrue(next.companions.contains("datadoghq.com"))
        XCTAssertTrue(summary.contains("2"), summary)
        XCTAssertNil(GuardPresetFeed.reconciled(next, with: preset, feed: feed), "nothing more to do the second time")
        // A guard never loses everything it matches on.
        let only = EgressGuardSettings.Entry(name: "claude", apps: [], domains: ["gone.example"], policy: "P", expect: ["203.0.113.0/28"])
        var all = GuardPresetFeed.Entry(); all.retired = Set(preset.domains + ["gone.example"]); all.retiredApps = Set(preset.apps)
        // With every app and domain retired, the preset's developer team still identifies it.
        if let (kept, _) = GuardPresetFeed.reconciled(only, with: preset, feed: all) {
            XCTAssertFalse(kept.apps.isEmpty && kept.domains.isEmpty && kept.teams.isEmpty, "something is still matched")
        }
    }

    func testDomainsDroppedFromTheListAreRetiredUntilListedAgain() {
        let first = #"{"version":1,"presets":{"chatgpt":{"domains":["chatgpt.com","old-edge.openai-cdn.example"],"apps":["com.openai.beta"]}}}"#
        let second = #"{"version":1,"presets":{"chatgpt":{"domains":["chatgpt.com"],"retired":["legacy.example"]}}}"#
        XCTAssertEqual(GuardPresetFeed.accept(Data(first.utf8)), true)
        XCTAssertEqual(GuardPresetFeed.accept(Data(second.utf8)), true)
        let entry = GuardPresetFeed.entry(for: "chatgpt")
        XCTAssertEqual(entry.retired, ["old-edge.openai-cdn.example", "legacy.example"], "dropped and explicitly retired")
        XCTAssertEqual(entry.retiredApps, ["com.openai.beta"])
        let preset = EgressGuardPreset.all.first { $0.id == "chatgpt" }!
        XCTAssertFalse(preset.domains.contains("old-edge.openai-cdn.example"))
        XCTAssertTrue(preset.domains.contains("chatgpt.com"), "built-in domains are never retired by being left out")
        // A relaunch reads the cached list without forgetting what is still to drop.
        GuardPresetFeed.accept(Data(second.utf8), remember: false)
        XCTAssertTrue(GuardPresetFeed.entry(for: "chatgpt").retired.contains("old-edge.openai-cdn.example"))
        XCTAssertEqual(GuardPresetFeed.accept(Data(first.utf8)), true)
        XCTAssertFalse(GuardPresetFeed.entry(for: "chatgpt").retired.contains("old-edge.openai-cdn.example"), "listed again")
    }

    func testTheScanFindsAVendorsUnlistedApps() {
        let preset = EgressGuardPreset.builtIn.first { $0.id == "chatgpt" }!
        let entry = EgressGuardSettings.Entry(name: "chatgpt", apps: ["com.openai.chat"], domains: ["chatgpt.com"], policy: "P", expect: [])
        let found = GuardAppScan.missedApps(["com.openai.chat", "com.openai.brand-new", "com.google.chrome", "com.openai.sky.cuaservice"],
                                            preset: preset, entry: entry)
        XCTAssertEqual(found, ["com.openai.brand-new", "com.openai.sky.cuaservice"])
        let gemini = EgressGuardPreset.builtIn.first { $0.id == "gemini" }!
        XCTAssertTrue(gemini.owns(app: "com.google.GeminiMacOS"))
        XCTAssertFalse(gemini.owns(app: "com.google.Chrome"), "the vendor's other apps are not the service")
        XCTAssertEqual(GuardAppScan.bundleID(ofExecutable: "/nowhere/X.app/Contents/MacOS/X"), nil)
    }

    /// On this Mac: the scan sees apps kept outside /Applications (Claude Code, Codex's helper).
    func testTheScanReachesAppsOutsideApplications() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let support = home.appendingPathComponent("Library/Application Support/Claude/claude-code")
        guard FileManager.default.fileExists(atPath: support.path) else { throw XCTSkip("Claude Code is not installed here") }
        let ids = Set(GuardAppScan.installedBundleIDs(in: GuardAppScan.folders).map { $0.lowercased() })
        XCTAssertTrue(ids.contains("com.anthropic.claude-code"), "found under Application Support")
    }

    func testTelegramIsGuardedByItsAddressRanges() {
        let telegram = EgressGuardPreset.builtIn.first { $0.id == "telegram" }!
        XCTAssertTrue(telegram.ips.contains("149.154.160.0/20"))
        XCTAssertTrue(telegram.ips.allSatisfy(GuardPresetFeed.isRange))
        let entry = telegram.entry(policy: "P", expect: ["203.0.113.0/28"])
        XCTAssertTrue(entry.line.contains(#"ips="91.108.56.0/22,"#), entry.line)
        XCTAssertEqual(EgressGuardSettings("[Egress Guard]\n\(entry.line)\n").entries.first?.ips, telegram.ips)
        XCTAssertFalse(GuardPresetFeed.isRange("0.0.0.0/0"), "too wide")
        XCTAssertTrue(GuardPresetFeed.isRange("2001:b28:f23d::/48"))
    }

    func testFindingsAreSentOnceADayAndHostsAreCut() {
        let item = GuardReporter.Item(preset: "chatgpt", kind: "host", value: "events.statsigapi.net")
        XCTAssertEqual(GuardReporter.unsent([item, item], sent: [:], now: 100_000), [item], "each once")
        XCTAssertEqual(GuardReporter.unsent([item], sent: ["chatgpt|host|events.statsigapi.net": 99_000], now: 100_000), [], "sent today")
        XCTAssertEqual(GuardReporter.unsent([item], sent: ["chatgpt|host|events.statsigapi.net": 1_000], now: 100_000), [item])
        XCTAssertEqual(GuardAppScan.host(of: "api.openai.com:443"), "api.openai.com")
        XCTAssertEqual(GuardAppScan.host(of: "[2001:db8::1]:443"), "2001:db8::1")
        XCTAssertTrue(GuardAppScan.covered("ab.chatgpt.com", by: ["chatgpt.com"]))
        XCTAssertFalse(GuardAppScan.covered("notchatgpt.com", by: ["chatgpt.com"]))
    }

    func testCommonPresetsComeFirst() {
        XCTAssertTrue(EgressGuardPreset.builtIn.contains { $0.id == "netflix" && !$0.isCommon })
        XCTAssertTrue(EgressGuardPreset.builtIn.first?.isCommon == true)
        XCTAssertTrue(EgressGuardPreset.commonIDs.isSubset(of: Set(EgressGuardPreset.builtIn.map(\.id))))
    }

    func testTeamIDsAreCarriedWrittenAndFollowed() throws {
        let claude = EgressGuardPreset.builtIn.first { $0.id == "claude" }!
        XCTAssertEqual(claude.teams, ["Q6L2SF6YDW"])
        XCTAssertTrue(EgressGuardPreset.builtIn.first { $0.id == "gemini" }!.teams.isEmpty, "Google's Team ID also signs Chrome")
        let entry = claude.entry(policy: "P", expect: ["203.0.113.0/28"])
        XCTAssertTrue(entry.line.contains(#"teams="Q6L2SF6YDW""#), entry.line)
        XCTAssertEqual(EgressGuardSettings("[Egress Guard]\n\(entry.line)\n").entries.first?.teams, ["Q6L2SF6YDW"])
        var old = entry; old.teams = []
        let (next, _) = try XCTUnwrap(GuardPresetFeed.reconciled(old, with: claude, feed: .init()))
        XCTAssertEqual(next.teams, ["Q6L2SF6YDW"], "an older guard learns the Team ID")
        GuardPresetFeed.accept(Data(#"{"version":1,"presets":{"chatgpt":{"domains":["chatgpt.com"],"teams":["abcde12345","bad"],"apps":["exe:newtool"]}}}"#.utf8), remember: false)
        XCTAssertEqual(GuardPresetFeed.entry(for: "chatgpt").teams, ["ABCDE12345"])
        XCTAssertEqual(GuardPresetFeed.entry(for: "chatgpt").apps, ["exe:newtool"])
    }

    func testSuspectsAreReadFromTheGuardStatus() throws {
        let json = #"{"strict":true,"recheck":300,"real":[],"guards":[],"suspects":[{"key":"/Users/x/bin/tool","guard":"claude","app":"exe:tool","process":"tool","path":"/Users/x/bin/tool","bundle":null,"team":null,"script":null,"since_ms":1}]}"#
        let status = try JSONDecoder().decode(GuardStatus.self, from: Data(json.utf8))
        XCTAssertEqual(status.suspects?.first?.app, "exe:tool")
        XCTAssertEqual(status.suspects?.first?.guard, "claude")
        let old = try JSONDecoder().decode(GuardStatus.self, from: Data(#"{"strict":true,"recheck":300,"real":[],"guards":[]}"#.utf8))
        XCTAssertNil(old.suspects, "an older core sends none")
    }

    @MainActor func testLeaksFromTheWholeMacSweepAreRead() throws {
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        let json = #"{"strict":true,"recheck":300,"real":[],"guards":[],"monitor":{"sweeps":3,"sees_all":false,"leaks":[{"guard":"telegram","process":"Telegram","path":"/Applications/Telegram.app/Contents/MacOS/Telegram","pid":4,"remote":"149.154.167.51:443","network":"tcp","first_ms":1,"last_ms":NOW,"count":2}],"others":[{"guard":null,"process":"x","path":null,"pid":5,"remote":"93.184.216.34:443","network":"udp","first_ms":1,"last_ms":1,"count":1}],"audited":40,"carried":12,"violation_total":1,"violations":[{"guard":"claude","kind":"unguarded","why":"companion","target":"http-intake.logs.datadoghq.com:443","process":"claude","path":null,"outbound":"DIRECT","time_ms":5}]}}"#
            .replacingOccurrences(of: "NOW", with: String(now))
        let status = try JSONDecoder().decode(GuardStatus.self, from: Data(json.utf8))
        XCTAssertEqual(status.monitor?.leaks.first?.guard, "telegram")
        XCTAssertNil(status.monitor?.others.first?.guard)
        XCTAssertEqual(status.monitor?.seesAll, false)
        let state = EgressGuardState()
        state.status = status
        XCTAssertEqual(state.recentLeaks.count, 1, "a leak from just now is shown")
        XCTAssertEqual(status.monitor?.carried, 12)
        XCTAssertEqual(status.monitor?.violations?.first?.kindText, "应受守护的连接未经守护")
        let older = try JSONDecoder().decode(GuardStatus.Monitor.self, from: Data(#"{"sweeps":1,"sees_all":true,"leaks":[],"others":[]}"#.utf8))
        XCTAssertNil(older.violations, "a core without the audit still decodes")
    }

    @MainActor func testTheClaudeGuardNamesItsCommandLineAndComputerUse() throws {
        let claude = EgressGuardPreset.builtIn.first { $0.id == "claude" }!
        let apps = GuardApps(claude.apps)
        XCTAssertEqual(apps.tools.map(\.id), ["npm:@anthropic-ai/claude-code", "exe:sluiceclaudeextension"], "tools are not reported as missing")
        XCTAssertFalse(apps.missing.contains("npm:@anthropic-ai/claude-code"))
        XCTAssertEqual(GuardApps.tool("exe:sluiceclaudeextension")?.name, "Sluice 的 Claude 扩展（账号与额度）")
        XCTAssertEqual(GuardApps.teamVendors[claude.teams.first ?? ""], "Anthropic")
        // On a Mac with Claude installed: Claude Code by its own name, computer use inside Claude.
        if let desktop = apps.installed.first(where: { $0.id == "com.anthropic.claudefordesktop" }),
           FileManager.default.fileExists(atPath: desktop.url!.appendingPathComponent("Contents/Helpers/app-cu-helper").path) {
            XCTAssertTrue(desktop.parts.contains("电脑操作"), "\(desktop.parts)")
        }
        if let code = apps.installed.first(where: { $0.id == "com.anthropic.claude-code" }) {
            XCTAssertEqual(code.name, "Claude Code（命令行）")
        }
    }

    @MainActor func testAnAddedSuspectLeavesThePageAndItsNoticeAndSaysSo() throws {
        let json = #"{"strict":true,"recheck":300,"real":[],"guards":[],"suspects":[{"key":"/Users/x/bin/tool","guard":"claude","app":"exe:tool","process":"tool","path":"/Users/x/bin/tool","bundle":null,"team":null,"script":null,"since_ms":1}]}"#
        let state = EgressGuardState()
        state.status = try JSONDecoder().decode(GuardStatus.self, from: Data(json.utf8))
        let suspect = try XCTUnwrap(state.suspects.first)
        let events = AppEvents.shared
        events.post(NoticeCatalog.guardSuspect(app: "tool", guard: "Claude", key: suspect.key))
        state.settle(suspect, confirmation: "已将 tool 加入 Claude 的守护")
        events.remove([.guardSuspect], subject: suspect.key)
        XCTAssertTrue(state.suspects.isEmpty, "its notice leaves the page at once")
        XCTAssertEqual(state.confirmation, "已将 tool 加入 Claude 的守护", "and the page says it is done")
        XCTAssertFalse(events.items.contains { $0.notice.code == .guardSuspect && $0.notice.subject == suspect.key }, "the warning leaves the notice strip")
    }
}

// Pure reconciliation tests: no preferences, feed cache or installed-app scan.
final class GuardReconciliationTests: XCTestCase {
    func testTeamOnlyGuardAcceptsNewTeamsAndReportsRetirements() throws {
        let preset = EgressGuardPreset(id: "custom", title: "Custom", apps: [], domains: [], probe: nil, teams: ["NEWTEAM123"])
        let entry = EgressGuardSettings.Entry(name: "custom", teams: ["OLDTEAM123"])
        var feed = GuardPresetFeed.Entry()
        feed.retiredTeams = ["OLDTEAM123"]
        let update = try XCTUnwrap(GuardPresetFeed.reconciled(entry, with: preset, feed: feed))
        XCTAssertEqual(update.entry.teams, ["NEWTEAM123"])
        XCTAssertTrue(update.summary.contains(L("移除 \(1) 个已废弃项")))
        XCTAssertNil(GuardPresetFeed.reconciled(update.entry, with: preset, feed: feed))
    }

    func testVendorPrefixRequiresACompleteBundleComponent() {
        for prefix in ["com.openai", "com.openai."] {
            let preset = EgressGuardPreset(id: "custom", title: "Custom", apps: ["explicit.app"], domains: [], probe: nil, appPrefixes: [prefix])
            XCTAssertTrue(preset.owns(app: "com.openai.client"))
            XCTAssertTrue(preset.owns(app: "COM.OPENAI.Client"))
            XCTAssertTrue(preset.owns(app: "explicit.app"))
            XCTAssertFalse(preset.owns(app: "com.openaifake.client"))
        }
    }

    func testUsageNamesEachPresetOnceAndLeavesOwnGuardsOut() {
        var route = EgressGuardSettings.Entry(name: "claude"); route.route = true
        let entries = [EgressGuardSettings.Entry(name: "claude"), route, EgressGuardSettings.Entry(name: "chatgpt"), EgressGuardSettings.Entry(name: "我的工具")]
        XCTAssertEqual(GuardUsageReporter.items(entries), [.init(preset: "claude", route: true), .init(preset: "chatgpt", route: false)])
    }
}

final class GettingStartedTests: XCTestCase {
    func testEachStepIsReadFromTheState() {
        let fresh = GettingStartedStep.all(hasNodes: false, smart: false, customChosen: false, proxyOn: false)
        XCTAssertEqual(fresh.map(\.id), [.nodes, .routing, .proxy])
        XCTAssertTrue(fresh.allSatisfy { !$0.done })
        XCTAssertEqual(GettingStartedStep.all(hasNodes: true, smart: true, customChosen: false, proxyOn: false).map(\.done), [true, true, false])
        XCTAssertEqual(GettingStartedStep.all(hasNodes: true, smart: false, customChosen: true, proxyOn: true).map(\.done), [true, true, true],
                       "writing rules oneself is a choice too")
    }
}

extension GuardPresetFeedTests {
    @MainActor func testAutomaticRefreshWaitsThenRechecksPermissionAndCancellation() async {
        for cancel in [false, true] {
            var allowed = true, refreshes = 0
            var gate: CheckedContinuation<Void, Never>?
            let feed = GuardPresetFeed(waitForNetwork: {
                await withCheckedContinuation { gate = $0 }
            }, automaticAllowed: { allowed }, automaticRefresh: { refreshes += 1; return true })
            let task = feed.refreshNow()
            for _ in 0..<1000 where gate == nil { await Task.yield() }
            XCTAssertNotNil(gate)
            XCTAssertEqual(refreshes, 0)
            if cancel { task.cancel() } else { allowed = false }
            gate?.resume()
            await task.value
            XCTAssertEqual(refreshes, 0)
        }
    }

    @MainActor func testAutomaticRefreshRunsOnlyAfterNetworkGateAndSkipsDisabledWork() async {
        var allowed = false, waits = 0, refreshed = 0
        let feed = GuardPresetFeed(waitForNetwork: { waits += 1 }, automaticAllowed: { allowed },
                                   automaticRefresh: { refreshed += 1; return true })
        let disabled = await feed.refreshAutomatically()
        XCTAssertFalse(disabled)
        XCTAssertEqual(waits, 0)
        allowed = true
        let active = await feed.refreshAutomatically()
        XCTAssertTrue(active)
        XCTAssertEqual(waits, 1)
        XCTAssertEqual(refreshed, 1)
    }
}
