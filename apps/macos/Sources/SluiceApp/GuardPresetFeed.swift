import Foundation

/// The online list of each preset's domains (`https://sluice.top/guard/presets.json`, served
/// from `website/guard/presets.json`). Services add domains over time; the list is read once a
/// day, kept on disk, and only ever adds to the built-in domains. Guards made from a preset
/// pick up the new domains on their own, with a notice.
@MainActor final class GuardPresetFeed {
    static let shared = GuardPresetFeed()
    static let url = URL(string: "https://sluice.top/guard/presets.json")!
    static let interval: TimeInterval = 24 * 3600

    /// The answer's shape: `{"version":1,"presets":{"chatgpt":{"domains":["…"]}}}`.
    struct Feed: Decodable, Equatable {
        struct Preset: Decodable, Equatable { let domains: [String] }
        let version: Int
        let presets: [String: Preset]
    }

    nonisolated(unsafe) private static var extra: [String: [String]] = [:]
    private static let lock = NSLock()
    private var task: Task<Void, Never>?
    private weak var core: Core?

    /// Domains the online list has for a preset, already checked.
    nonisolated static func domains(for id: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return extra[id] ?? []
    }

    private static var cacheURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sluice/guard-presets.json")
    }
    private static let fetchedKey = "guard.presetFeed.fetchedAt"

    func start(core: Core) {
        self.core = core
        guard task == nil else { return }
        if let data = try? Data(contentsOf: Self.cacheURL) { Self.accept(data) }
        task = Task { [weak self] in
            // Let the network settle after launch, then check daily (sooner after a failure).
            try? await Task.sleep(for: .seconds(20))
            while !Task.isCancelled {
                let last = UserDefaults.standard.double(forKey: Self.fetchedKey)
                var wait = Self.interval
                if Date().timeIntervalSince1970 - last >= Self.interval {
                    wait = await self?.refresh() == true ? Self.interval : 3600
                }
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    /// Fetches the list; true when it was read (changed or not).
    @discardableResult
    func refresh() async -> Bool {
        var request = URLRequest(url: Self.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue(LicenseManager.appVersion, forHTTPHeaderField: "X-Sluice-Version")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 512 * 1024,
              let added = Self.accept(data) else { return false }
        try? FileManager.default.createDirectory(at: Self.cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: Self.cacheURL, options: .atomic)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.fetchedKey)
        if added { await updateGuards() }
        return true
    }

    /// Reads a list and keeps its valid domains; nil when it is not a list, else whether it
    /// brought domains not known before.
    @discardableResult
    nonisolated static func accept(_ data: Data) -> Bool? {
        guard let feed = try? JSONDecoder().decode(Feed.self, from: data), feed.version == 1 else { return nil }
        var parsed: [String: [String]] = [:]
        for (id, preset) in feed.presets {
            let domains = preset.domains.map { $0.lowercased().trimmingCharacters(in: .whitespaces) }.filter(isDomain)
            parsed[id] = Array(Set(domains)).sorted().prefix(300).map { $0 }
        }
        lock.lock(); defer { lock.unlock() }
        let before = extra
        extra = parsed
        return parsed.contains { id, domains in !Set(domains).isSubset(of: Set(before[id] ?? [])) }
    }

    nonisolated static func isDomain(_ text: String) -> Bool {
        text.count <= 253 && text.contains(".") && !text.hasPrefix(".") && !text.hasSuffix(".")
            && text.unicodeScalars.allSatisfy { CharacterSet.lowercaseLetters.contains($0) && $0.isASCII || CharacterSet.decimalDigits.contains($0) || $0 == "." || $0 == "-" }
    }

    /// Adds the new domains to guards made from a preset, and says so.
    private func updateGuards() async {
        guard let core, core.canChangeProfile else { return }
        var added: [(String, Int)] = []
        let error = await core.updateGuard { settings in
            for index in settings.entries.indices {
                guard let preset = settings.entries[index].preset else { continue }
                let missing = preset.missingDomains(in: settings.entries[index])
                guard !missing.isEmpty else { continue }
                settings.entries[index].domains += missing
                added.append((L(preset.title), missing.count))
            }
        }
        guard error == nil, !added.isEmpty else { return }
        core.appendLog(level: "APP", message: "egress guard domain list updated: " + added.map { "\($0.0) +\($0.1)" }.joined(separator: ", "))
        AppEvents.shared.post(.info, title: L("出口守护域名已更新"),
                              hint: added.map { L("\($0.0) 新增 \($0.1) 个") }.joined(separator: " · "), key: "guard.presetFeed")
    }
}
