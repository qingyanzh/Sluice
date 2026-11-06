import AppKit
import Sparkle
import SwiftUI

/// Sparkle's update flow in Sluice's own window instead of the stock AppKit alerts:
/// checking, what's new, download and unpack progress, then install and relaunch.
@MainActor
final class SluiceUpdateDriver: NSObject, SPUUserDriver, ObservableObject {
    enum Phase: Equatable {
        case checking
        case found(version: String, notes: String, size: String?)
        case downloading(Double?)
        case extracting(Double)
        case ready
        case installing
        case upToDate
        case failed(String)
        case installed
    }

    @Published private(set) var phase: Phase = .checking
    private var window: NSWindow?
    private var choice: ((SPUUserUpdateChoice) -> Void)?
    private var cancel: (() -> Void)?
    private var acknowledge: (() -> Void)?
    private var expected: UInt64 = 0
    private var received: UInt64 = 0

    /// For previews and snapshot tests.
    func previewPhase(_ next: Phase) { phase = next }

    /// Shows an update found in the background; false when none is waiting.
    @discardableResult
    func presentPending() -> Bool {
        guard choice != nil, case .found = phase else { return false }
        present(phase)
        return true
    }

    // MARK: actions from the window

    func install() { reply(.install) }
    func later() { reply(.dismiss); close() }
    func skip() { reply(.skip); Updater.shared.availableVersion = nil; close() }
    func cancelDownload() { cancel?(); cancel = nil; close() }
    func done() { acknowledge?(); acknowledge = nil; close() }

    private func reply(_ value: SPUUserUpdateChoice) {
        let reply = choice
        choice = nil
        reply?(value)
    }

    // MARK: SPUUserDriver

    nonisolated func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        // Info.plist already turns daily checks on; never send a system profile.
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    nonisolated func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        MainActor.assumeIsolated { cancel = cancellation; present(.checking) }
    }

    nonisolated func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        let version = appcastItem.displayVersionString
        let notes = Self.plainText(appcastItem.itemDescription)
        let length = appcastItem.contentLength
        let background = !state.userInitiated
        let downloaded = state.stage == .downloaded || state.stage == .installing
        MainActor.assumeIsolated {
            choice = reply
            let found = Phase.found(version: version, notes: notes, size: length > 0 ? ByteCountFormatter.string(fromByteCount: Int64(length), countStyle: .file) : nil)
            Updater.shared.availableVersion = version
            Updater.shared.availableReady = downloaded
            if background && window == nil {
                // Found by a scheduled check: say so inside the app (banner, menu, Settings)
                // and wait, rather than putting a window in front of whatever the person is doing.
                phase = found
            } else {
                present(found)
            }
        }
    }

    nonisolated func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {
        let notes = Self.plainText(String(data: downloadData.data, encoding: .utf8))
        MainActor.assumeIsolated {
            if case .found(let version, let old, let size) = phase, !notes.isEmpty, notes != old {
                phase = .found(version: version, notes: notes, size: size)
            }
        }
    }

    nonisolated func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}

    nonisolated func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        MainActor.assumeIsolated { acknowledge = acknowledgement; present(.upToDate) }
    }

    nonisolated func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        let message = (error as NSError).localizedDescription
        MainActor.assumeIsolated { acknowledge = acknowledgement; present(.failed(message)) }
    }

    nonisolated func showDownloadInitiated(cancellation: @escaping () -> Void) {
        MainActor.assumeIsolated { cancel = cancellation; expected = 0; received = 0; present(.downloading(nil)) }
    }

    nonisolated func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        MainActor.assumeIsolated { expected = expectedContentLength; phase = .downloading(expected > 0 ? 0 : nil) }
    }

    nonisolated func showDownloadDidReceiveData(ofLength length: UInt64) {
        MainActor.assumeIsolated {
            received += length
            if expected > 0 { phase = .downloading(min(1, Double(received) / Double(expected))) }
        }
    }

    nonisolated func showDownloadDidStartExtractingUpdate() {
        MainActor.assumeIsolated { cancel = nil; phase = .extracting(0) }
    }

    nonisolated func showExtractionReceivedProgress(_ progress: Double) {
        MainActor.assumeIsolated { phase = .extracting(progress) }
    }

    nonisolated func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        MainActor.assumeIsolated { choice = reply; present(.ready) }
    }

    nonisolated func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        MainActor.assumeIsolated { phase = .installing }
    }

    nonisolated func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        MainActor.assumeIsolated { Updater.shared.availableVersion = nil; acknowledge = acknowledgement; present(.installed) }
    }

    nonisolated func showUpdateInFocus() {
        MainActor.assumeIsolated { window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    }

    nonisolated func dismissUpdateInstallation() {
        MainActor.assumeIsolated {
            // Keep the in-app notice only while a choice is still pending.
            if choice == nil, window != nil { Updater.shared.availableVersion = nil }
            choice = nil; cancel = nil; close()
        }
    }

    // MARK: window

    private func present(_ next: Phase) {
        withAnimation(DS.spring) { phase = next }
        if window == nil {
            let host = NSHostingController(rootView: UpdateView(driver: self).foregroundStyle(DS.ink))
            let w = NSWindow(contentViewController: host)
            w.title = L("软件更新")
            w.styleMask = [.titled, .closable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isMovableByWindowBackground = true
            w.backgroundColor = NSColor(DS.page)
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func close() {
        window?.delegate = nil
        window?.close()
        window = nil
    }

    /// Release notes are HTML in the appcast; show them as plain paragraphs.
    nonisolated static func plainText(_ html: String?) -> String {
        guard let html, !html.isEmpty else { return "" }
        let data = Data(html.utf8)
        if let text = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.html,
                                                                    .characterEncoding: String.Encoding.utf8.rawValue],
                                              documentAttributes: nil).string {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return html
    }
}

extension SluiceUpdateDriver: NSWindowDelegate {
    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            // Closing the window means "not now" while a choice is pending.
            if choice != nil { reply(.dismiss) }
            if let acknowledge { acknowledge(); self.acknowledge = nil }
            window = nil
        }
    }
}

struct UpdateView: View {
    @ObservedObject var driver: SluiceUpdateDriver

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApplication.shared.applicationIconImage ?? NSImage(named: NSImage.applicationIconName)!)
                .resizable().frame(width: 64, height: 64)
                .padding(.top, 28)
            Text(title).font(DS.title).padding(.top, 12)
            Text(subtitle).font(DS.small).foregroundStyle(DS.ink2).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 6).padding(.horizontal, 12)
            content.padding(.top, 18)
            buttons.padding(.top, 20).padding(.bottom, 24)
        }
        .padding(.horizontal, 28)
        .frame(width: 460)
        .background(DS.page)
        .animation(DS.spring, value: driver.phase)
    }

    private var current: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }

    private var title: String {
        switch driver.phase {
        case .checking: L("正在检查更新…")
        case .found(let v, _, _): String(format: L("Sluice %@ 可用"), v)
        case .downloading: L("正在下载更新…")
        case .extracting: L("正在准备安装…")
        case .ready: L("更新已准备好")
        case .installing: L("正在安装…")
        case .upToDate: L("已是最新版本")
        case .failed: L("无法完成更新")
        case .installed: L("更新完成")
        }
    }

    private var subtitle: String {
        switch driver.phase {
        case .checking: L("正在连接 sluice.top")
        case .found(_, _, let size): String(format: L("当前版本 %@"), current) + (size.map { " · " + String(format: L("下载 %@"), $0) } ?? "")
        case .downloading, .extracting: L("可以继续使用 Sluice，完成后会提示你安装")
        case .ready: L("安装时 Sluice 会退出并自动重新打开，代理会短暂断开")
        case .installing: L("Sluice 会在安装后重新打开")
        case .upToDate: String(format: L("Sluice %@ 是目前的最新版本"), current)
        case .failed(let message): message
        case .installed: String(format: L("现在运行的是 Sluice %@"), current)
        }
    }

    @ViewBuilder private var content: some View {
        switch driver.phase {
        case .found(_, let notes, _) where !notes.isEmpty:
            VStack(alignment: .leading, spacing: 8) {
                Text("更新内容").font(DS.smallStrong).foregroundStyle(DS.ink2)
                ScrollView {
                    Text(notes).font(DS.small).foregroundStyle(DS.ink)
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                .frame(maxHeight: 180)
            }
            .padding(16)
            .glass()
        case .downloading(let progress):
            progressBar(progress)
        case .extracting(let progress):
            progressBar(progress)
        case .checking, .installing:
            ProgressView().controlSize(.small)
        case .upToDate, .installed:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 28)).foregroundStyle(DS.ok)
                .transition(.scale.combined(with: .opacity))
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 26)).foregroundStyle(DS.warn)
        default:
            EmptyView()
        }
    }

    private func progressBar(_ value: Double?) -> some View {
        VStack(spacing: 6) {
            if let value {
                ProgressView(value: value).tint(DS.accent)
                Text("\(Int(value * 100))%").font(DS.caption).foregroundStyle(DS.ink3).monospacedDigit()
            } else {
                ProgressView().progressViewStyle(.linear).tint(DS.accent)
            }
        }
    }

    /// Dialog actions: full-width, equal buttons, the main one on the right.
    @ViewBuilder private var buttons: some View {
        let primary = PrimaryCapsuleStyle(large: true, fill: true)
        let secondary = SecondaryCapsuleStyle(large: true, fill: true)
        VStack(spacing: 12) {
            switch driver.phase {
            case .found:
                HStack(spacing: 10) {
                    Button("稍后") { driver.later() }.buttonStyle(secondary).keyboardShortcut(.cancelAction)
                    Button("下载并安装") { driver.install() }.buttonStyle(primary).keyboardShortcut(.defaultAction)
                }
                Button("跳过此版本") { driver.skip() }.buttonStyle(.link).font(DS.small).foregroundStyle(DS.ink3)
            case .checking, .downloading:
                Button("取消") { driver.cancelDownload() }.buttonStyle(secondary).keyboardShortcut(.cancelAction)
            case .ready:
                HStack(spacing: 10) {
                    Button("稍后") { driver.later() }.buttonStyle(secondary).keyboardShortcut(.cancelAction)
                    Button("安装并重新打开") { driver.install() }.buttonStyle(primary).keyboardShortcut(.defaultAction)
                }
            case .upToDate, .installed:
                Button("完成") { driver.done() }.buttonStyle(primary).keyboardShortcut(.defaultAction)
            case .failed:
                HStack(spacing: 10) {
                    Button("关闭") { driver.done() }.buttonStyle(secondary).keyboardShortcut(.cancelAction)
                    Button("前往下载页") {
                        NSWorkspace.shared.open(LicenseManager.shared.website.appendingPathComponent("download.html"))
                        driver.done()
                    }.buttonStyle(primary).keyboardShortcut(.defaultAction)
                }
            case .extracting, .installing:
                EmptyView()
            }
        }
    }
}
