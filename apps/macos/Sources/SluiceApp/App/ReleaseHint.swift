import Foundation

/// How a release reaches running apps: Sluice's gateway puts the newest published build on
/// every API reply, and the requests the app already makes (the shared guard list every ten
/// minutes, the licence every hour) notice it. The header only says when to look; what is
/// offered and installed still comes from the signed update feed through Sparkle.
enum ReleaseHint {
    static let header = "X-Sluice-Latest-Build"

    static func build(in response: URLResponse?) -> UInt64? {
        (response as? HTTPURLResponse)?.value(forHTTPHeaderField: header).flatMap { UInt64($0) }
    }
}

/// Whether an announced build is worth an update check.
struct ReleaseHintGate {
    /// The same build is asked about again only after this long (a failed check, a feed
    /// that does not carry it yet).
    static let retry: TimeInterval = 3600

    let current: UInt64
    private var found: UInt64 = 0
    private var asked: (build: UInt64, at: Date)?

    init(current: UInt64) { self.current = current }

    func wants(_ build: UInt64, now: Date) -> Bool {
        guard build > current, build > found else { return false }
        guard let asked, asked.build == build else { return true }
        return now.timeIntervalSince(asked.at) >= Self.retry
    }

    mutating func asking(_ build: UInt64, now: Date) { asked = (build, now) }

    /// Sparkle already has this build: reminding is left to its daily check.
    mutating func found(_ build: UInt64) { found = max(found, build) }
}

/// Reads the header off every request made through `URLSession.sluiceServers`.
final class ReleaseHintObserver: NSObject, URLSessionTaskDelegate {
    private let received: @Sendable (UInt64) -> Void

    init(received: @escaping @Sendable (UInt64) -> Void = { build in
        Task { @MainActor in Updater.shared.released(build: build) }
    }) {
        self.received = received
        super.init()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        if let build = ReleaseHint.build(in: task.response) { received(build) }
    }
}

/// One system notification for each new version, however often it is found again.
enum UpdateAnnouncement {
    static let key = "update.announcedVersion"

    static func claim(_ version: String, defaults: UserDefaults) -> Bool {
        guard defaults.string(forKey: key) != version else { return false }
        defaults.set(version, forKey: key)
        return true
    }
}
