import AppKit
import Foundation

/// Every six hours (and shortly after launch), looks for apps of a guarded service that its
/// guard does not list yet, and adds them at once. An app is the service's when its bundle
/// identifier is in the preset or under one of the vendor's prefixes (`EgressGuardPreset.owns`).
/// Candidates come from three places, so a helper living outside /Applications is found too:
/// running apps, the programs behind recent connections, and app bundles in the usual folders
/// (including Application Support and dot folders, where tools such as Claude Code and Codex
/// keep theirs).
@MainActor final class GuardAppScan {
    static let shared = GuardAppScan()
    static let interval: TimeInterval = 6 * 3600
    /// How often guarded apps' recent connections are checked for hosts outside the list.
    static let hostInterval: TimeInterval = 600
    private var task: Task<Void, Never>?
    private var hostTask: Task<Void, Never>?
    private weak var core: Core?

    func start(core: Core) {
        self.core = core
        guard task == nil else { return }
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(40))
            while !Task.isCancelled {
                if let core = self?.core { await GuardUsageReporter.shared.sendIfDue(core.guardSettings.entries) }
                await self?.scan()
                try? await Task.sleep(for: .seconds(Self.interval))
            }
        }
        hostTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(90))
            while !Task.isCancelled {
                await self?.reportHosts()
                try? await Task.sleep(for: .seconds(Self.hostInterval))
            }
        }
    }

    /// Hosts a guarded app reached that its preset does not cover: sent to the server, which
    /// publishes one for everyone once enough installations saw it. The app's own connections
    /// are guarded by the app match already; the list makes browsers and tools covered too.
    func reportHosts() async {
        guard let core, !core.guardSettings.entries.isEmpty else { return }
        let presets = core.guardSettings.entries.compactMap(\.preset)
        var items: [GuardReporter.Item] = []
        var bundles: [String: String?] = [:]
        for connection in core.connections.suffix(500) {
            guard let path = connection.processPath else { continue }
            let bundle = bundles[path] ?? Self.bundleID(ofExecutable: path)?.lowercased()
            bundles[path] = bundle
            guard let bundle, let preset = presets.first(where: { $0.owns(app: bundle) }) else { continue }
            let host = Self.host(of: connection.target)
            guard GuardPresetFeed.isDomain(host), !Self.covered(host, by: preset.domains + preset.companions) else { continue }
            items.append(.init(preset: preset.id, kind: "host", value: host))
        }
        await GuardReporter.shared.send(items)
    }

    nonisolated static func host(of target: String) -> String {
        var host = target
        if host.hasPrefix("["), let end = host.firstIndex(of: "]") { return String(host[host.index(after: host.startIndex)..<end]) }
        if let colon = host.lastIndex(of: ":"), host[host.index(after: colon)...].allSatisfy(\.isNumber) { host = String(host[..<colon]) }
        return host.lowercased()
    }

    nonisolated static func covered(_ host: String, by suffixes: [String]) -> Bool {
        suffixes.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Adds every missed app it finds; returns what it added, per guard.
    @discardableResult
    func scan() async -> [String: [String]] {
        guard let core, core.canChangeProfile, !core.guardSettings.entries.isEmpty else { return [:] }
        let path = core.configPath, generation = core.controlGeneration
        let paths = (core.connections.compactMap(\.processPath) + core.activeConnections.compactMap(\.processPath))
        // A running helper (Claude Helper inside Claude.app) is judged by the core as its outermost
        // app, which the guard already names: take that, not the helper's own identifier, or the
        // scan reports an app as unguarded that is guarded all along.
        let running = NSWorkspace.shared.runningApplications.compactMap { app in
            app.bundleURL.flatMap(GuardableApp.outermostApp).flatMap(GuardableApp.bundleID(ofApp:)) ?? app.bundleIdentifier
        }
        let found = await Task.detached(priority: .utility) {
            Self.installedBundleIDs(in: Self.folders) + paths.compactMap(Self.bundleID(ofExecutable:))
        }.value
        guard !Task.isCancelled, core.configPath == path, core.controlGeneration == generation, core.canChangeProfile else { return [:] }
        let candidates = Set((running + found).map { $0.lowercased() })
        var added: [String: [String]] = [:]
        let error = await core.updateGuard { settings in
            for index in settings.entries.indices {
                guard let preset = settings.entries[index].preset else { continue }
                let missing = Self.missedApps(candidates, preset: preset, entry: settings.entries[index])
                guard !missing.isEmpty else { continue }
                settings.entries[index].apps += missing
                added[L(preset.title)] = missing
            }
        }
        // Found apps are reported even when this guard had them, so other installations get them.
        let findings = presets(for: core).flatMap { preset in
            candidates.filter { preset.owns(app: $0) && !preset.apps.contains($0) }.map { GuardReporter.Item(preset: preset.id, kind: "app", value: $0) }
        }
        await GuardReporter.shared.send(findings)
        guard error == nil, !added.isEmpty else { return [:] }
        let names = added.flatMap { title, ids in ids.map { "\(title)：\(Self.displayName(ofBundle: $0))" } }.sorted()
        core.appendLog(level: "APP", message: "egress guard found unguarded apps: " + added.map { "\($0.key) +\($0.value.joined(separator: ","))" }.joined(separator: "; "))
        AppEvents.shared.post(NoticeCatalog.guardAppsAdded(names))
        return added
    }

    private func presets(for core: Core) -> [EgressGuardPreset] { core.guardSettings.entries.compactMap(\.preset) }

    /// Candidates that belong to the preset's vendor and the guard does not list yet.
    nonisolated static func missedApps(_ candidates: Set<String>, preset: EgressGuardPreset, entry: EgressGuardSettings.Entry) -> [String] {
        let listed = Set(entry.apps.map { $0.lowercased() })
        let retired = GuardPresetFeed.entry(for: preset.id).retiredApps
        return candidates.filter { preset.owns(app: $0) && !listed.contains($0) && !retired.contains($0) }.sorted()
    }

    /// Where apps live: the usual folders, plus Application Support and the dot folders tools
    /// install into (Claude Code's `claude.app`, Codex's computer-use helper).
    nonisolated static var folders: [(URL, Int)] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [(URL(fileURLWithPath: "/Applications"), 3), (home.appendingPathComponent("Applications"), 3),
                (home.appendingPathComponent("Library/Application Support"), 5),
                (home.appendingPathComponent(".codex"), 4), (home.appendingPathComponent(".claude"), 4),
                (home.appendingPathComponent(".local"), 6), (home.appendingPathComponent(".cursor"), 4)]
    }

    /// Bundle identifiers of the outermost apps under each folder, down to its depth.
    nonisolated static func installedBundleIDs(in folders: [(URL, Int)]) -> [String] {
        var ids: [String] = []
        let fm = FileManager.default
        for (root, depth) in folders {
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                             options: [.skipsPackageDescendants, .skipsHiddenFiles]) else { continue }
            for case let url as URL in walker {
                if walker.level > depth { walker.skipDescendants(); continue }
                guard url.pathExtension == "app" else { continue }
                if let id = Bundle(url: url)?.bundleIdentifier { ids.append(id) }
            }
        }
        return ids
    }

    /// The bundle identifier of the outermost `.app` around an executable, as the core judges it.
    nonisolated static func bundleID(ofExecutable path: String) -> String? { GuardableApp.bundleID(forExecutable: path) }

    nonisolated static func displayName(ofBundle id: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return id }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}


/// Sends what this installation found to the shared list (`POST /api/v1/guard/reports`):
/// bundle identifiers of a guarded vendor's apps and hosts guarded apps reached outside the
/// list. Only those, under a random installation id with no account; each item at most once a
/// day. Off when “共享发现” is turned off (`guard.shareFindings`).
@MainActor struct GuardReportDelivery {
    var waitForNetwork: () async -> Void = { await NetworkGate.shared.wait() }
    var transmit: (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.sluiceServers.data(for: $0) }

    func send(_ request: URLRequest, allowed: () -> Bool) async -> (Data, URLResponse)? {
        guard !Task.isCancelled, allowed() else { return nil }
        await waitForNetwork()
        guard !Task.isCancelled, allowed() else { return nil }
        guard let reply = try? await transmit(request), !Task.isCancelled, allowed() else { return nil }
        return reply
    }
}

@MainActor final class GuardReporter {
    static let shared = GuardReporter()
    static let enabledKey = "guard.shareFindings"
    private static let installKey = "guard.installID"
    private static let sentKey = "guard.reportedAt"
    private let defaults: UserDefaults
    private let delivery: GuardReportDelivery
    private var sending = false
    private var allowed: Bool { E2ELaunch.current == nil && (defaults.object(forKey: Self.enabledKey) as? Bool ?? true) }

    init(defaults: UserDefaults = .standard, delivery: GuardReportDelivery? = nil) {
        self.defaults = defaults; self.delivery = delivery ?? .init()
    }

    struct Item: Hashable, Encodable { let preset: String; let kind: String; let value: String }

    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    static var installID: String {
        installationID(in: .standard)
    }

    static func installationID(in defaults: UserDefaults) -> String {
        if let id = defaults.string(forKey: installKey) { return id }
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: installKey)
        return id
    }

    /// Items not sent within the last day.
    nonisolated static func unsent(_ items: [Item], sent: [String: Double], now: Double) -> [Item] {
        var seen = Set<Item>()
        return items.filter { item in seen.insert(item).inserted && now - (sent["\(item.preset)|\(item.kind)|\(item.value)"] ?? 0) >= 86400 }
    }

    func send(_ items: [Item]) async {
        guard !Task.isCancelled, allowed, !sending, !items.isEmpty else { return }
        sending = true
        defer { sending = false }
        var sent = defaults.dictionary(forKey: Self.sentKey) as? [String: Double] ?? [:]
        let now = Date().timeIntervalSince1970
        sent = sent.filter { now - $0.value < 86400 }
        let batch = Array(Self.unsent(items, sent: sent, now: now).prefix(50))
        guard !batch.isEmpty else { defaults.set(sent, forKey: Self.sentKey); return }
        struct Body: Encodable { let device: String; let items: [Item] }
        var request = URLRequest(url: LicenseManager.shared.apiBase.appendingPathComponent("v1/guard/reports"), timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(LicenseManager.appVersion, forHTTPHeaderField: "X-Sluice-Version")
        request.httpBody = try? JSONEncoder().encode(Body(device: Self.installationID(in: defaults), items: batch))
        guard let (data, response) = await delivery.send(request, allowed: { self.allowed }),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return }
        // A different send may have finished while this one awaited HTTP.
        var latest = defaults.dictionary(forKey: Self.sentKey) as? [String: Double] ?? [:]
        latest = latest.filter { now - $0.value < 86400 }
        for item in batch { latest["\(item.preset)|\(item.kind)|\(item.value)"] = now }
        defaults.set(latest, forKey: Self.sentKey)
        // Something became part of the shared list: take it now rather than at the next poll.
        if let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let published = reply["published"] as? [Any], !published.isEmpty {
            GuardPresetFeed.shared.refreshNow()
        }
    }
}

/// Which guards this installation uses, once a day (`POST /api/v1/guard/usage`): the preset of
/// each guard and whether it takes over the route, under the same random installation id as
/// the findings and no account. Guards of one's own (not from a preset) are not named. Off
/// when “共享使用统计” is turned off (`guard.shareUsage`).
@MainActor final class GuardUsageReporter {
    static let shared = GuardUsageReporter()
    static let enabledKey = "guard.shareUsage"
    private static let sentKey = "guard.usageSentAt"
    private let defaults: UserDefaults
    private let delivery: GuardReportDelivery
    private var sending = false
    private var allowed: Bool { E2ELaunch.current == nil && (defaults.object(forKey: Self.enabledKey) as? Bool ?? true) }

    init(defaults: UserDefaults = .standard, delivery: GuardReportDelivery? = nil) {
        self.defaults = defaults; self.delivery = delivery ?? .init()
    }

    struct Item: Equatable, Encodable { let preset: String; let route: Bool }

    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    /// The presets in use, each once; a guard that takes over the route counts as one.
    nonisolated static func items(_ entries: [EgressGuardSettings.Entry]) -> [Item] {
        var seen: [String: Bool] = [:]
        var order: [String] = []
        for entry in entries {
            guard let id = entry.preset?.id else { continue }
            if seen[id] == nil { order.append(id) }
            seen[id] = (seen[id] ?? false) || entry.route
        }
        return order.map { Item(preset: $0, route: seen[$0] ?? false) }
    }

    func sendIfDue(_ entries: [EgressGuardSettings.Entry], now: Date = .now) async {
        guard !Task.isCancelled, allowed, !sending, now.timeIntervalSince1970 - defaults.double(forKey: Self.sentKey) >= 86400 else { return }
        sending = true
        defer { sending = false }
        struct Body: Encodable { let device: String; let presets: [Item] }
        var request = URLRequest(url: LicenseManager.shared.apiBase.appendingPathComponent("v1/guard/usage"), timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(LicenseManager.appVersion, forHTTPHeaderField: "X-Sluice-Version")
        request.httpBody = try? JSONEncoder().encode(Body(device: GuardReporter.installationID(in: defaults), presets: Self.items(entries)))
        guard let (_, response) = await delivery.send(request, allowed: { self.allowed }),
              (200..<300).contains((response as? HTTPURLResponse)?.statusCode ?? 0) else { return }
        defaults.set(now.timeIntervalSince1970, forKey: Self.sentKey)
    }
}
