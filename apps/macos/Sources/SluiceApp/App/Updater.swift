import Sparkle
import SwiftUI
import Darwin

enum UpdateFeed {
    static let paths = ["/downloads/appcast.xml", "/downloads/appcast-arm64.xml", "/downloads/appcast-x86_64.xml"]

    static func isOfficial(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "sluice.top" && url.port == nil
            && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil
            && paths.contains(url.path)
    }

    static func selected(_ url: URL, appleSilicon: Bool) -> URL {
        guard isOfficial(url) else { return url }
        return url.deletingLastPathComponent().appendingPathComponent(appleSilicon ? "appcast-arm64.xml" : "appcast-x86_64.xml")
    }

    static var appleSilicon: Bool {
        #if arch(arm64)
        return true
        #else
        // Detect the hardware even when an Intel build runs under Rosetta.
        var value: Int32 = 0
        var size = MemoryLayout.size(ofValue: value)
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
        #endif
    }
}

/// Sparkle calls its delegate on the main thread; `@preconcurrency` checks that at run time.
@MainActor final class UpdateFeedDelegate: NSObject, @preconcurrency SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        Updater.shared.installingUpdate = true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        Updater.shared.installingUpdate = false
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        let configured = UserDefaults.standard.string(forKey: "SUFeedURL")
            ?? Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String
        guard let value = configured,
              let url = URL(string: value) else { return nil }
        return UpdateFeed.selected(url, appleSilicon: UpdateFeed.appleSilicon).absoluteString
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let build = item.versionString
        Updater.shared.found(build: build)
    }

    /// With automatic updates on, Sparkle downloads in the background and talks to no user
    /// driver: the update waited silently for the next quit, which for an app that stays in
    /// the menu bar could be weeks, so a release looked as if it was never offered. Announce
    /// it and let the person install it right away.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let version = item.displayVersionString
        let notes = SluiceUpdateDriver.plainText(item.itemDescription)
        Updater.shared.downloaded(version: version, notes: notes, install: immediateInstallHandler)
        return true
    }
}

struct UpdateInfo: Equatable {
    let version: String
    let build: String?
    let channel: String

    init(info: [String: Any], feedURL: URL?, isAppBundle: Bool = true) {
        version = isAppBundle ? info["CFBundleShortVersionString"] as? String ?? "开发版本" : "开发版本"
        build = isAppBundle ? info["CFBundleVersion"] as? String : nil
        if let feedURL {
            // The official feed on sluice.top (or the older GitHub releases feed).
            let official = feedURL.scheme == "https" && feedURL.query == nil
                && (UpdateFeed.isOfficial(feedURL)
                    || (feedURL.host == "github.com" && feedURL.path == "/qingyanzh/Sluice/releases/latest/download/appcast.xml"))
            channel = official ? "稳定版" : "自定义"
        } else {
            channel = "未配置"
        }
    }
}

/// Sparkle 2 updater. The feed URL, public EdDSA key and daily check interval come from
/// Info.plist (written by scripts/build-app.sh); it only starts inside a real app bundle.
/// Besides the daily check, it looks as soon as a server reply announces a newer build.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()
    /// Sparkle's termination is a restart: preserve the active kill switch automatically.
    var installingUpdate = false

    private let updater: SPUUpdater?
    /// Kept alive here: SPUUpdater holds its user driver weakly.
    private let driver = SluiceUpdateDriver()
    /// Sparkle holds its delegate weakly.
    private let feedDelegate = UpdateFeedDelegate()
    @Published private(set) var canCheck = false
    @Published private(set) var lastCheck: Date?
    @Published private(set) var sessionInProgress = false
    /// A newer version found by a background check, waiting for the person to look at it.
    @Published var availableVersion: String?
    /// Whether that version is already downloaded and installs when Sluice quits.
    @Published var availableReady = false
    /// Installs the downloaded version now and relaunches (set while one waits for quit).
    private var installDownloaded: (() -> Void)?
    private var hints = ReleaseHintGate(current: (Bundle.main.infoDictionary?["CFBundleVersion"] as? String).flatMap { UInt64($0) } ?? .max)
    /// Download and install updates without asking (Sparkle's automatic updates).
    @Published var automaticUpdates = false {
        didSet { if updater?.automaticallyDownloadsUpdates != automaticUpdates { updater?.automaticallyDownloadsUpdates = automaticUpdates } }
    }

    var isAvailable: Bool { updater != nil }
    var info: UpdateInfo {
        UpdateInfo(info: Bundle.main.infoDictionary ?? [:], feedURL: updater?.feedURL,
                   isAppBundle: Bundle.main.bundleURL.pathExtension == "app")
    }

    private init() {
        guard E2ELaunch.current == nil, Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else {
            updater = nil
            #if DEBUG
            // Debug builds only: pretend a background check found this version, to review the notices.
            availableVersion = ProcessInfo.processInfo.environment["SLUICE_PREVIEW_UPDATE"]
            #endif
            return
        }
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: feedDelegate)
        self.updater = updater
        driver.announce = { [weak self] version in self?.announce(version, downloaded: false) }
        do { try updater.start() } catch { NSLog("Sluice: updater failed to start: \(error)") }
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
        updater.publisher(for: \.lastUpdateCheckDate).assign(to: &$lastCheck)
        updater.publisher(for: \.sessionInProgress).assign(to: &$sessionInProgress)
        automaticUpdates = updater.automaticallyDownloadsUpdates
        // Daily checks are scheduled by Sparkle; also look shortly after each launch, quietly.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, let updater = self.updater, updater.canCheckForUpdates, !updater.sessionInProgress else { return }
            updater.checkForUpdatesInBackground()
        }
    }

    /// A server reply named the newest published build.
    func released(build: UInt64) {
        guard let updater, updater.automaticallyChecksForUpdates, updater.canCheckForUpdates,
              !updater.sessionInProgress, hints.wants(build, now: Date()) else { return }
        hints.asking(build, now: Date())
        updater.checkForUpdatesInBackground()
    }

    func found(build: String) {
        if let build = UInt64(build) { hints.found(build) }
    }

    /// Tells the person about a version found in the background: the bell alone is easy to
    /// miss for an app that lives in the menu bar.
    private func announce(_ version: String, downloaded: Bool) {
        guard UpdateAnnouncement.claim(version, defaults: .standard) else { return }
        ScriptNotificationPresenter.shared.deliverUpdate(version: version, downloaded: downloaded)
    }

    /// The notification was clicked. A downloaded version asks before it restarts Sluice.
    func openFromNotification() {
        if let installDownloaded { driver.offerDownloaded(install: installDownloaded) }
        else { showAvailable() }
    }

    func checkForUpdates() {
        // A version already downloaded in the background installs now.
        if let installDownloaded { installDownloaded(); return }
        // A version already found in the background opens straight away.
        if availableVersion != nil, driver.presentPending() { return }
        updater?.checkForUpdates()
    }

    /// An update automatic updates downloaded: shown in settings, the menu and the events.
    func downloaded(version: String, notes: String, install: @escaping () -> Void) {
        let installProtected = { [weak self] in self?.installingUpdate = true; install() }
        installDownloaded = installProtected
        availableVersion = version
        availableReady = true
        announce(version, downloaded: true)
        AppEvents.shared.post(NoticeCatalog.updateDownloaded(version, notes: notes.isEmpty ? nil : notes),
                              action: .init(title: L("立即安装")) { installProtected() })
    }

    /// Opens the waiting update found in the background.
    func showAvailable() {
        if !driver.presentPending() { checkForUpdates() }
    }
}

struct CheckForUpdatesButton: View {
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        Button("检查更新…", systemImage: "arrow.down.circle") { updater.checkForUpdates() }
            .disabled(!updater.canCheck)
    }
}
