import Foundation

/// Contains public place names only, never the detected IP, ISP or policy.
struct IPRegionTranslationRequest: Equatable, Sendable {
    let countryCode: String
    let countryName: String
    let regionCode: String?
    let region: String
    var key: String { [countryCode, regionCode ?? "", region].joined(separator: "\n") }
}

/// Optional background enrichment. Cache failures briefly and successful names for 90 days.
actor IPRegionTranslator {
    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, Int)
    static let shared = IPRegionTranslator(cacheURL: defaultCacheURL)
    static let maxEntries = 128
    static let maxCacheBytes = 64 * 1024
    private static var defaultCacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Sluice/ip-region-translations-v1.json")
    }
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 6
        configuration.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: configuration)
    }()
    private struct Entry: Codable {
        let text: String
        let expires: Date
    }
    private enum Outcome: Sendable { case translated(String), failed, quota }
    private let cacheURL: URL?
    private let fetch: Fetch
    private var cache: [String: Entry]
    private var failures: [String: Date] = [:]
    private var inFlight: [String: Task<Outcome, Never>] = [:]
    private var cooldownUntil = Date.distantPast

    init(cacheURL: URL? = nil, fetch: Fetch? = nil) {
        self.cacheURL = cacheURL
        self.fetch = fetch ?? { request in
            let (data, response) = try await Self.session.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        if let cacheURL, let size = try? cacheURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size <= Self.maxCacheBytes, let data = try? Data(contentsOf: cacheURL),
           let entries = try? JSONDecoder().decode([String: Entry].self, from: data) {
            cache = Dictionary(uniqueKeysWithValues: entries.filter {
                $0.key.utf8.count <= 512 && $0.value.expires > Date() && Self.validName($0.value.text)
            }.sorted { $0.value.expires > $1.value.expires }.prefix(Self.maxEntries).map { ($0.key, $0.value) })
        } else { cache = [:] }
    }

    func translate(_ place: IPRegionTranslationRequest, now: Date = Date()) async -> String? {
        guard let request = Self.request(for: place) else { return nil }
        if let entry = cache[place.key], entry.expires > now { return entry.text }
        // Parallel IPv4/IPv6 exits often share a region. One request serves both.
        if let pending = inFlight[place.key] {
            if case .translated(let text) = await pending.value { return text }
            return nil
        }
        guard cooldownUntil <= now, (failures[place.key] ?? .distantPast) <= now else { return nil }
        let fetch = self.fetch
        let task = Task<Outcome, Never> {
            do {
                let (data, status) = try await fetch(request)
                guard status != 429 else { return .quota }
                guard status == 200, data.count <= 65_536,
                      let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .failed }
                if body["quotaFinished"] as? Bool == true || body["responseStatus"] as? Int == 429 { return .quota }
                guard body["responseStatus"] as? Int == 200,
                      let result = body["responseData"] as? [String: Any],
                      let text = result["translatedText"] as? String,
                      let name = Self.regionName(from: text) else { return .failed }
                return .translated(name)
            } catch { return .failed }
        }
        inFlight[place.key] = task
        let outcome = await task.value
        inFlight[place.key] = nil
        switch outcome {
        case .translated(let name):
            failures[place.key] = nil
            cache[place.key] = Entry(text: name, expires: now.addingTimeInterval(90 * 86400))
            persist(now: now)
            return name
        case .quota: cooldownUntil = now.addingTimeInterval(3600)
        case .failed: break
        }
        failures = failures.filter { $0.value > now }
        if failures.count >= Self.maxEntries { failures.removeAll() }
        failures[place.key] = now.addingTimeInterval(900)
        return nil
    }

    static func request(for place: IPRegionTranslationRequest) -> URLRequest? {
        guard place.countryCode.range(of: #"^[A-Z]{2}$"#, options: .regularExpression) != nil,
              !place.region.isEmpty, !place.countryName.isEmpty,
              place.region.contains(where: { $0.isLetter }),
              !place.region.contains("|"), !place.countryName.contains("|"),
              !place.region.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !place.countryName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let text = place.region + " | " + place.countryName
        guard text.utf8.count <= 500 else { return nil }
        var components = URLComponents(string: "https://api.mymemory.translated.net/get")!
        components.queryItems = [URLQueryItem(name: "q", value: text),
                                 URLQueryItem(name: "langpair", value: "en|zh-CN"),
                                 URLQueryItem(name: "mt", value: "1")]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func regionName(from translated: String) -> String? {
        let parts = translated.replacingOccurrences(of: "｜", with: "|").components(separatedBy: "|")
        guard parts.count == 2 else { return nil }
        let region = PublicIPInfo.simplified(parts[0].trimmingCharacters(in: .whitespacesAndNewlines))
        let country = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard validName(region), validName(country) else { return nil }
        return region
    }

    private static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 80 && name.contains(where: { $0.isLetter })
            && name.unicodeScalars.contains(where: { (0x3400...0x9FFF).contains($0.value) })
            && !name.contains(where: { "<>|&\\/".contains($0) })
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private func persist(now: Date) {
        cache = Dictionary(uniqueKeysWithValues: cache.filter { $0.value.expires > now }
            .sorted { $0.value.expires > $1.value.expires }.prefix(Self.maxEntries).map { ($0.key, $0.value) })
        guard let cacheURL else { return }
        // Keep the on-disk cache bounded even with unusually long place names.
        while let data = try? JSONEncoder().encode(cache) {
            if data.count <= Self.maxCacheBytes {
                do {
                    try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: cacheURL, options: .atomic)
                } catch { /* Optional cache must not affect IP detection. */ }
                return
            }
            guard let oldest = cache.min(by: { $0.value.expires < $1.value.expires })?.key else { return }
            cache[oldest] = nil
        }
    }
}
