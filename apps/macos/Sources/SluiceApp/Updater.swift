import Sparkle
import SwiftUI

struct UpdateInfo: Equatable {
    let version: String
    let channel: String

    init(info: [String: Any], feedURL: URL?) {
        let release = info["CFBundleShortVersionString"] as? String
        let build = info["CFBundleVersion"] as? String
        version = release.map { version in
            build.map { "\(version) (\($0))" } ?? version
        } ?? "开发版本"
        if let feedURL {
            // The official feed on sluice.top (or the older GitHub releases feed).
            let official = feedURL.scheme == "https" && feedURL.query == nil
                && ((feedURL.host == "sluice.top" && feedURL.path == "/downloads/appcast.xml")
                    || (feedURL.host == "github.com" && feedURL.path == "/qingyanzh/Sluice/releases/latest/download/appcast.xml"))
            channel = official ? "稳定版" : "自定义"
        } else {
            channel = "未配置"
        }
    }
}

/// Sparkle 2 updater. The feed URL, public EdDSA key and daily check interval come from
/// Info.plist (written by scripts/build-app.sh); it only starts inside a real app bundle.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    private let updater: SPUUpdater?
    /// Kept alive here: SPUUpdater holds its user driver weakly.
    private let driver = SluiceUpdateDriver()
    @Published private(set) var canCheck = false
    @Published private(set) var lastCheck: Date?
    @Published private(set) var sessionInProgress = false
    /// A newer version found by a background check, waiting for the person to look at it.
    @Published var availableVersion: String?
    /// Whether that version is already downloaded and installs when Sluice quits.
    @Published var availableReady = false
    /// Download and install updates without asking (Sparkle's automatic updates).
    @Published var automaticUpdates = false {
        didSet { if updater?.automaticallyDownloadsUpdates != automaticUpdates { updater?.automaticallyDownloadsUpdates = automaticUpdates } }
    }

    var isAvailable: Bool { updater != nil }
    var info: UpdateInfo {
        UpdateInfo(info: Bundle.main.infoDictionary ?? [:], feedURL: updater?.feedURL)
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
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: nil)
        self.updater = updater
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

    func checkForUpdates() {
        // A version already found in the background opens straight away.
        if availableVersion != nil, driver.presentPending() { return }
        updater?.checkForUpdates()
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
