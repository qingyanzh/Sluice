import Foundation

/// The shared list of each preset's apps and domains, kept by the server (`server/src/guard.rs`,
/// `GET /api/v1/guard/presets`, seeded from `website/guard/presets.json`; the static file is
/// the fallback). Every installation follows it: the app asks every ten minutes with the last
/// ETag (an unchanged list costs a 304), at once after a network change or after a report it
/// sent published something, and keeps the last list on disk. It adds to the built-in presets
/// and can retire entries: listed in `retired`/`retired-apps`, or simply no longer listed after
/// an earlier list had them. Guards made from a preset follow both ways, with a notice.
@MainActor final class GuardPresetFeed {
    static let shared = GuardPresetFeed()
    static var url: URL { LicenseManager.shared.apiBase.appendingPathComponent("v1/guard/presets") }
    static var fallbackURL: URL { LicenseManager.shared.website.appendingPathComponent("guard/presets.json") }
    static let interval: TimeInterval = 600
    private static let etagKey = "guard.presetFeed.etag"
    private var refreshing = false
    private let waitForNetwork: () async -> Void
    private let automaticRefresh: (() async -> Bool)?
    private let automaticAllowed: () -> Bool

    init(waitForNetwork: @escaping () async -> Void = { await NetworkGate.shared.wait() },
         automaticAllowed: @escaping () -> Bool = { E2ELaunch.current == nil },
         automaticRefresh: (() async -> Bool)? = nil) {
        self.waitForNetwork = waitForNetwork
        self.automaticAllowed = automaticAllowed
        self.automaticRefresh = automaticRefresh
    }

    /// The answer's shape:
    /// `{"version":1,"presets":{"chatgpt":{"domains":["…"],"apps":["…"],"companions":["…"],
    /// "app-prefixes":["com.openai."],"retired":["old.example"],"retired-apps":["com.old.app"]}}}`.
    struct Feed: Decodable, Equatable {
        struct Preset: Decodable, Equatable {
            let domains: [String]
            /// Bundle identifiers of the service's apps.
            var apps: [String]? = nil
            /// Shared hosts guarded only right after the service is used.
            var companions: [String]? = nil
            /// Bundle identifier prefixes the vendor owns.
            var appPrefixes: [String]? = nil
            /// Address ranges the service owns.
            var ips: [String]? = nil
            /// Domains and companion hosts no longer the service's.
            var retired: [String]? = nil
            var retiredApps: [String]? = nil
            var retiredIPs: [String]? = nil
            /// The vendor's code-signing Team IDs.
            var teams: [String]? = nil
            var retiredTeams: [String]? = nil

            enum CodingKeys: String, CodingKey {
                case domains, apps, companions, retired, ips, teams
                case appPrefixes = "app-prefixes", retiredApps = "retired-apps", retiredIPs = "retired-ips", retiredTeams = "retired-teams"
            }
        }
        let version: Int
        let presets: [String: Preset]
    }

    /// One preset's checked entries from the list.
    struct Entry: Equatable {
        var domains: [String] = []
        var apps: [String] = []
        var companions: [String] = []
        var appPrefixes: [String] = []
        var ips: [String] = []
        var retiredIPs: Set<String> = []
        /// Domains or companion hosts to drop: listed as retired, or listed before and not now.
        var retired: Set<String> = []
        var retiredApps: Set<String> = []
        var teams: [String] = []
        var retiredTeams: Set<String> = []
    }

    nonisolated(unsafe) private static var current: [String: Entry] = [:]
    nonisolated private static let lock = NSLock()
    private var task: Task<Void, Never>?
    private weak var core: Core?

    nonisolated static func entry(for id: String) -> Entry {
        lock.lock(); defer { lock.unlock() }
        return current[id] ?? Entry()
    }
    nonisolated static func domains(for id: String) -> [String] { entry(for: id).domains }
    nonisolated static func apps(for id: String) -> [String] { entry(for: id).apps }

    private static var cacheURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sluice/guard-presets.json")
    }
    private static let fetchedKey = "guard.presetFeed.fetchedAt"
    /// What earlier lists retired and guards have yet to drop, per preset, kept across launches.
    nonisolated static let pendingKey = "guard.presetFeed.pendingRetired"
    /// For each preset with pending retirements, the profiles that have already applied them.
    nonisolated static let retiredAppliedKey = "guard.presetFeed.retiredApplied"
    private var retryScheduled = false

    func start(core: Core) {
        self.core = core
        guard task == nil else { return }
        if let data = try? Data(contentsOf: Self.cacheURL) { Self.accept(data, remember: false) }
        task = Task { [weak self] in
            // Let the network settle after launch, then check every 24 hours (sooner after a failure).
            try? await Task.sleep(for: .seconds(20))
            // Guards made from an older preset take what the presets learned or retired since,
            // even when the list itself has not changed.
            await self?.updateGuards()
            while !Task.isCancelled {
                let elapsed = Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: Self.fetchedKey)
                var wait = Self.interval - elapsed
                if elapsed >= Self.interval {
                    wait = await self?.refreshAutomatically() == true ? Self.interval : 120
                }
                try? await Task.sleep(for: .seconds(max(30, wait)))
            }
        }
    }

    /// Asks for the list now (a network change, a report that published something).
    @discardableResult
    func refreshNow() -> Task<Void, Never> {
        Task { [weak self] in _ = await self?.refreshAutomatically() }
    }

    @discardableResult
    func refreshAutomatically() async -> Bool {
        guard !Task.isCancelled, automaticAllowed() else { return false }
        await waitForNetwork()
        guard !Task.isCancelled, automaticAllowed() else { return false }
        if let automaticRefresh { return await automaticRefresh() }
        return await refresh()
    }

    /// Fetches the list from the server, or the static copy when the server cannot answer;
    /// true when it was read (changed, or unchanged since the last ETag).
    @discardableResult
    func refresh() async -> Bool {
        guard !refreshing else { return false }
        refreshing = true
        defer { refreshing = false }
        let defaults = UserDefaults.standard
        let cached = FileManager.default.fileExists(atPath: Self.cacheURL.path)
        for (url, conditional) in [(Self.url, true), (Self.fallbackURL, false)] {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.setValue(LicenseManager.appVersion, forHTTPHeaderField: "X-Sluice-Version")
            if conditional, cached, let etag = defaults.string(forKey: Self.etagKey) { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
            guard let (data, response) = try? await URLSession.sluiceServers.data(for: request), let http = response as? HTTPURLResponse else { continue }
            if http.statusCode == 304 {
                defaults.set(Date().timeIntervalSince1970, forKey: Self.fetchedKey)
                await updateGuards()
                return true
            }
            guard http.statusCode == 200, data.count < 512 * 1024, let changed = Self.accept(data) else { continue }
            try? FileManager.default.createDirectory(at: Self.cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: Self.cacheURL, options: .atomic)
            defaults.set(conditional ? http.value(forHTTPHeaderField: "ETag") : nil, forKey: Self.etagKey)
            defaults.set(Date().timeIntervalSince1970, forKey: Self.fetchedKey)
            // Reconciled after every successful read, changed or not: a change that could not be
            // applied earlier (the profile was busy) is applied now.
            _ = changed
            await updateGuards()
            return true
        }
        return false
    }

    /// Reads a list and keeps its valid entries; nil when it is not a list, else whether it
    /// changed anything. With `remember`, what an earlier list had and this one dropped is
    /// remembered as retired until guards have dropped it.
    @discardableResult
    nonisolated static func accept(_ data: Data, remember: Bool = true) -> Bool? {
        guard let feed = try? JSONDecoder().decode(Feed.self, from: data), feed.version == 1 else { return nil }
        // A list with nothing in it is a broken list, not a request to drop everything.
        if remember && feed.presets.isEmpty { return nil }
        let clean = { (values: [String]?, valid: (String) -> Bool, limit: Int) -> [String] in
            Array(Set((values ?? []).map { $0.lowercased().trimmingCharacters(in: .whitespaces) }.filter(valid))).sorted().prefix(limit).map { $0 }
        }
        var parsed: [String: Entry] = [:]
        for (id, preset) in feed.presets {
            var entry = Entry()
            entry.domains = clean(preset.domains, isDomain, 300)
            entry.apps = clean(preset.apps, isAppID, 40)
            entry.companions = clean(preset.companions, isDomain, 60)
            entry.appPrefixes = clean(preset.appPrefixes, isBundlePrefix, 20)
            entry.retired = Set(clean(preset.retired, isDomain, 300))
            entry.retiredApps = Set(clean(preset.retiredApps, isAppID, 40))
            entry.ips = clean(preset.ips, isRange, 200)
            entry.retiredIPs = Set(clean(preset.retiredIPs, isRange, 200))
            entry.teams = clean(preset.teams, isTeam, 10).map { $0.uppercased() }
            entry.retiredTeams = Set(clean(preset.retiredTeams, isTeam, 10).map { $0.uppercased() })
            parsed[id] = entry
        }
        lock.lock()
        let before = current
        // Still to drop from earlier lists, also when only the cached list is read at launch.
        var pending = pendingRetired()
        if remember {
            // Dropped from the list since the last one: retired too, unless built in.
            for (id, old) in before {
                let new = parsed[id] ?? Entry()
                let builtIn = EgressGuardPreset.builtIn.first { $0.id == id }
                let gone = Set(old.domains + old.companions).subtracting(new.domains + new.companions)
                    .subtracting((builtIn?.domains ?? []) + (builtIn?.companions ?? []))
                let goneApps = Set(old.apps).subtracting(new.apps).subtracting(builtIn?.apps ?? [])
                if !gone.isEmpty { pending[id, default: [:]]["domains", default: []].formUnion(gone) }
                if !goneApps.isEmpty { pending[id, default: [:]]["apps", default: []].formUnion(goneApps) }
            }
            // Listed again: no longer retired.
            for (id, entry) in parsed {
                pending[id]?["domains"]?.subtract(entry.domains + entry.companions)
                pending[id]?["apps"]?.subtract(entry.apps)
            }
        }
        for (id, sets) in pending {
            parsed[id, default: Entry()].retired.formUnion(sets["domains"] ?? [])
            parsed[id, default: Entry()].retiredApps.formUnion(sets["apps"] ?? [])
        }
        current = parsed
        lock.unlock()
        if remember { savePendingRetired(pending) }
        return parsed != before
    }

    nonisolated static func pendingRetired() -> [String: [String: Set<String>]] {
        guard let data = UserDefaults.standard.data(forKey: pendingKey),
              let raw = try? JSONDecoder().decode([String: [String: [String]]].self, from: data) else { return [:] }
        return raw.mapValues { $0.mapValues(Set.init) }
    }

    nonisolated private static func savePendingRetired(_ pending: [String: [String: Set<String>]]) {
        let raw = pending.mapValues { $0.mapValues { Array($0).sorted() }.filter { !$0.value.isEmpty } }.filter { !$0.value.isEmpty }
        UserDefaults.standard.set(try? JSONEncoder().encode(raw), forKey: pendingKey)
    }

    /// An app as a guard names it: a bundle identifier, or a tool run by an interpreter
    /// (`npm:@google/gemini-cli`, `script:name`).
    nonisolated static func isAppID(_ text: String) -> Bool {
        for prefix in ["npm:", "script:", "exe:"] where text.hasPrefix(prefix) {
            let rest = text.dropFirst(prefix.count)
            return !rest.isEmpty && rest.count <= 120 && rest.unicodeScalars.allSatisfy { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || "@/._-".unicodeScalars.contains($0) }
        }
        return isBundleID(text)
    }

    /// A reverse-DNS bundle identifier such as com.anthropic.claude-code.
    nonisolated static func isBundleID(_ text: String) -> Bool {
        text.count <= 155 && text.split(separator: ".").count >= 2 && !text.hasPrefix(".") && !text.hasSuffix(".")
            && text.unicodeScalars.allSatisfy { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "." || $0 == "-" || $0 == "_" }
    }

    /// An IPv4 or IPv6 range no wider than /8, as the core accepts it.
    nonisolated static func isRange(_ text: String) -> Bool {
        let parts = text.split(separator: "/")
        guard parts.count == 2, let prefix = Int(parts[1]), prefix >= 8 else { return false }
        var v4 = in_addr(), v6 = in6_addr()
        let address = String(parts[0])
        return (inet_pton(AF_INET, address, &v4) == 1 && prefix <= 32) || (inet_pton(AF_INET6, address, &v6) == 1 && prefix <= 128)
    }

    /// A code-signing Team ID: ten letters and digits.
    nonisolated static func isTeam(_ text: String) -> Bool {
        text.count == 10 && text.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
    }

    /// A bundle identifier prefix: at least a vendor's two labels, such as `com.openai.`.
    nonisolated static func isBundlePrefix(_ text: String) -> Bool {
        isBundleID(text.hasSuffix(".") ? String(text.dropLast()) : text)
    }

    /// A host name, never an address: the last label holds a letter, so an IP (a fake IP of the
    /// tunnel included) is neither reported nor taken from the feed as a domain.
    nonisolated static func isDomain(_ text: String) -> Bool {
        text.count <= 253 && text.contains(".") && !text.hasPrefix(".") && !text.hasSuffix(".")
            && text.unicodeScalars.allSatisfy { CharacterSet.lowercaseLetters.contains($0) && $0.isASCII || CharacterSet.decimalDigits.contains($0) || $0 == "." || $0 == "-" }
            && text.split(separator: ".").last?.contains(where: \.isLetter) == true
    }

    /// One guard brought in line with its preset: new apps, domains and companion hosts
    /// added, retired ones removed. Nil when nothing changes; a guard always keeps something
    /// to match on.
    nonisolated static func reconciled(_ entry: EgressGuardSettings.Entry, with preset: EgressGuardPreset,
                                       feed: Entry) -> (entry: EgressGuardSettings.Entry, summary: String)? {
        var next = entry
        let apps = preset.missingApps(in: entry), domains = preset.missingDomains(in: entry)
        let companions = preset.missingCompanions(in: entry), ips = preset.missingIPs(in: entry)
        let teams = preset.missingTeams(in: entry)
        next.teams += teams
        let retiredTeams = next.teams.filter { feed.retiredTeams.contains($0) }.count
        next.teams.removeAll { feed.retiredTeams.contains($0) }
        next.apps += apps
        next.domains += domains
        next.companions += companions
        next.ips += ips
        let retiredIPs = next.ips.filter { feed.retiredIPs.contains($0) }.count
        next.ips.removeAll { feed.retiredIPs.contains($0) }
        let counts = (next.apps.count, next.domains.count, next.companions.count)
        next.apps.removeAll { feed.retiredApps.contains($0.lowercased()) }
        next.domains.removeAll { feed.retired.contains($0.lowercased()) }
        next.companions.removeAll { feed.retired.contains($0.lowercased()) }
        if next.domains.isEmpty { next.companions = [] }
        if next.apps.isEmpty && next.domains.isEmpty && next.ips.isEmpty && next.teams.isEmpty { return nil }
        guard next != entry else { return nil }
        let removed = (counts.0 - next.apps.count) + (counts.1 - next.domains.count) + (counts.2 - next.companions.count) + retiredIPs + retiredTeams
        var parts: [String] = []
        // Counts through `Localization.count` (singular in English); parts joined as a list.
        if !apps.isEmpty { parts.append(Localization.count("新增 %lld 个应用", apps.count)) }
        if !domains.isEmpty || !companions.isEmpty { parts.append(Localization.count("新增 %lld 个域名", domains.count + companions.count)) }
        if !ips.isEmpty { parts.append(Localization.count("新增 %lld 个地址段", ips.count)) }
        if !teams.isEmpty { parts.append(Localization.count("新增 %lld 个开发者签名", teams.count)) }
        if removed > 0 { parts.append(Localization.count("移除 %lld 个已废弃项", removed)) }
        return (next, L(preset.title) + (Localization.isEnglish ? ": " : " ") + parts.joined(separator: Localization.isEnglish ? ", " : "、"))
    }

    /// Brings guards made from a preset in line with it, and says what changed.
    func updateGuards() async {
        guard let core else { return }
        // Busy (starting, reloading, switching): try again shortly rather than at the next
        // daily check, so the guards do not miss what the list added or retired.
        guard core.canChangeProfile else {
            guard !retryScheduled else { return }
            retryScheduled = true
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(60))
                self?.retryScheduled = false
                await self?.updateGuards()
            }
            return
        }
        var changes: [String] = []
        var applied: Set<String> = []
        let error = await core.updateGuard { settings in
            for index in settings.entries.indices {
                guard let preset = settings.entries[index].preset else { continue }
                applied.insert(preset.id)
                guard let (entry, summary) = Self.reconciled(settings.entries[index], with: preset, feed: Self.entry(for: preset.id)) else { continue }
                settings.entries[index] = entry
                changes.append(summary)
            }
        }
        guard error == nil else { return }
        // Retirements are done once every profile's guards have dropped them: only the active
        // profile is reconciled here, so the others take them when they become active.
        var done = UserDefaults.standard.dictionary(forKey: Self.retiredAppliedKey) as? [String: [String]] ?? [:]
        var pending = Self.pendingRetired()
        let profiles = Set(core.profileNames)
        for id in applied where pending[id] != nil {
            var profilesDone = Set(done[id] ?? []).intersection(profiles)
            if let active = core.activeProfileName { profilesDone.insert(active) }
            if profiles.isSubset(of: profilesDone) { pending[id] = nil; done[id] = nil } else { done[id] = Array(profilesDone).sorted() }
        }
        for id in done.keys where pending[id] == nil { done[id] = nil }
        Self.savePendingRetired(pending)
        UserDefaults.standard.set(done, forKey: Self.retiredAppliedKey)
        guard !changes.isEmpty else { return }
        core.appendLog(level: "APP", message: "egress guard presets applied: " + changes.joined(separator: "; "))
        AppEvents.shared.post(NoticeCatalog.guardPresetsUpdated(changes))
    }
}
