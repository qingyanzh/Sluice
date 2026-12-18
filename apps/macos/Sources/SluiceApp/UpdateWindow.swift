import AppKit
import SluiceMenuKit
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
    private let events: AppEvents
    /// A background check found this version (set by `Updater`; tests leave it out).
    var announce: ((String) -> Void)?
    var isPresenting: Bool { window != nil }

    init(events: AppEvents? = nil) {
        self.events = events ?? .shared
        super.init()
    }
    private var choice: ((SPUUserUpdateChoice) -> Void)?
    private var cancel: (() -> Void)?
    @Published private(set) var retryTermination: (() -> Void)?
    private var acknowledge: (() -> Void)?
    private var expected: UInt64 = 0
    private var received: UInt64 = 0

    /// For previews and snapshot tests.
    func previewPhase(_ next: Phase) { phase = next }

    /// Shows an update found in the background; false when none is waiting.
    @discardableResult
    func presentPending() -> Bool {
        guard choice != nil || retryTermination != nil else { return false }
        switch phase { case .found, .ready, .installing: break; default: return false }
        present(phase)
        return true
    }

    /// An update automatic updates already downloaded: install now, or leave it for the next quit.
    func offerDownloaded(install: @escaping () -> Void) {
        choice = { if $0 == .install { install() } }
        present(.ready)
    }

    // MARK: actions from the window

    func install() {
        if let retryTermination { retryTermination() } else { reply(.install) }
    }
    func later() { reply(.dismiss); close() }
    func skip() { reply(.skip); Updater.shared.availableVersion = nil; close() }
    func cancelDownload() { let callback = cancel; cancel = nil; close(); callback?() }
    func done() { let callback = acknowledge; acknowledge = nil; close(); callback?() }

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
            let found = Phase.found(version: version, notes: notes, size: length > 0 ? DisplayFormat.bytes(unsigned: length, precision: .detail) : nil)
            Updater.shared.availableVersion = version
            Updater.shared.availableReady = downloaded
            if background && window == nil {
                phase = found
                announce?(version)
                events.post(NoticeCatalog.updateAvailable(version, notes: notes),
                                      action: .init(title: L("查看更新")) { [weak self] in _ = self?.presentPending() })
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
        MainActor.assumeIsolated {
            if window == nil { phase = .upToDate; acknowledgement() }
            else { acknowledge = acknowledgement; present(.upToDate) }
        }
    }

    nonisolated func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        let message = (error as NSError).localizedDescription
        MainActor.assumeIsolated {
            if window == nil {
                phase = .failed(message)
                events.post(NoticeCatalog.updateCheckFailed(raw: message))
                acknowledgement()
            } else { acknowledge = acknowledgement; present(.failed(message)) }
        }
    }

    nonisolated func showDownloadInitiated(cancellation: @escaping () -> Void) {
        MainActor.assumeIsolated { cancel = cancellation; expected = 0; received = 0; phase = .downloading(nil) }
    }

    nonisolated func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        MainActor.assumeIsolated { expected = expectedContentLength; phase = .downloading(expected > 0 ? 0 : nil) }
    }

    nonisolated func showDownloadDidReceiveData(ofLength length: UInt64) {
        MainActor.assumeIsolated {
            received = ByteCount.adding(received, length)
            if expected > 0 { phase = .downloading(min(1, Double(received) / Double(expected))) }
        }
    }

    nonisolated func showDownloadDidStartExtractingUpdate() {
        MainActor.assumeIsolated { cancel = nil; phase = .extracting(0) }
    }

    nonisolated func showExtractionReceivedProgress(_ progress: Double) {
        MainActor.assumeIsolated { phase = .extracting(Self.progress(progress)) }
    }

    nonisolated func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        MainActor.assumeIsolated {
            choice = reply
            if window == nil {
                phase = .ready
                events.post(NoticeCatalog.updateReady,
                                      action: .init(title: L("查看更新")) { [weak self] in _ = self?.presentPending() })
            } else { present(.ready) }
        }
    }

    nonisolated func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        MainActor.assumeIsolated {
            retryTermination = applicationTerminated ? nil : retryTerminatingApplication
            phase = .installing
        }
    }

    nonisolated func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        MainActor.assumeIsolated {
            Updater.shared.availableVersion = nil
            if window == nil {
                phase = .installed
                events.post(NoticeCatalog.updateInstalled)
                acknowledgement()
            } else { acknowledge = acknowledgement; present(.installed) }
        }
    }

    nonisolated func showUpdateInFocus() {
        MainActor.assumeIsolated { _ = presentPending(); window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    }

    nonisolated func dismissUpdateInstallation() {
        MainActor.assumeIsolated {
            // Keep the in-app notice only while a choice is still pending.
            if choice == nil, window != nil { Updater.shared.availableVersion = nil }
            choice = nil; cancel = nil; retryTermination = nil; close()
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

    nonisolated static func progress(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 0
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
            header
            VStack(spacing: 12) {
                content
                buttons
            }
            .padding(.horizontal, 24).padding(.top, 16).padding(.bottom, 20)
        }
        .frame(width: 480)
        // The app's form surface: light grey, the notes a white card on it (visual direction 2).
        .background(DS.formPage)
        .animation(DS.spring, value: driver.phase)
    }

    private var current: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }

    /// Icon over a soft wash of the outcome's colour (none while nothing has been decided), the
    /// title, and what is changing.
    private var header: some View {
        VStack(spacing: 12) {
            ZStack {
                // No coloured glow behind the icon: “up to date” is the quiet state (user 12-18).
                Image(nsImage: NSApplication.shared.applicationIconImage ?? NSImage(named: NSImage.applicationIconName)!)
                    .resizable().frame(width: 72, height: 72)
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                if let badge {
                    Image(systemName: badge.0).font(DS.footnote).fontWeight(.bold).foregroundStyle(.white)
                        .frame(width: 26, height: 26).background(badge.1, in: Circle())
                        .overlay(Circle().strokeBorder(DS.formPage, lineWidth: 2.5))
                        .offset(x: 28, y: 28)
                        .transition(.float)
                }
            }
            .frame(height: 92)
            Text(title).font(DS.display).multilineTextAlignment(.center)
            versionLine
            Text(subtitle).font(DS.body).foregroundStyle(DS.ink2).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 20)
        }
        .padding(.top, 24).padding(.bottom, 4)
        .frame(maxWidth: .infinity)
    }

    /// How the check came out, once it has: up to date or installed is fine, an update that
    /// could not finish needs attention. Checking, an update found and its download are no
    /// verdict, so they carry no colour (design-system.md 6.4).
    private var verdict: Verdict? {
        switch driver.phase {
        case .failed: .attention
        case .upToDate, .installed: .ok
        default: nil
        }
    }

    private var tint: Color { verdict?.color ?? .clear }

    /// The verdict's symbol on the app icon.
    /// Only a failure marks the icon; the title says the rest.
    private var badge: (String, Color)? {
        verdict == .attention ? ("exclamationmark", Verdict.attention.color) : nil
    }

    /// "1.4.0 → 1.5.0" for a found update, with the download size.
    @ViewBuilder private var versionLine: some View {
        if case .found(let v, _, let size) = driver.phase {
            HStack(spacing: 8) {
                chip(current, strong: false)
                Image(systemName: "arrow.right").font(DS.footnote).fontWeight(.bold).foregroundStyle(DS.ink2)
                chip(v, strong: true)
                if let size { Text(size).font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit() }
            }
        }
    }

    /// A version: the new one in primary ink and a heavier weight, not in the accent (a capsule
    /// is no place for it, design-system.md 6.4).
    private func chip(_ text: String, strong: Bool) -> some View {
        Text(text).font(strong ? DS.captionStrong : DS.footnote).monospacedDigit()
            .foregroundStyle(strong ? DS.ink : DS.ink2)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .overlay(Capsule().strokeBorder(DS.hairline, lineWidth: 0.75))
    }

    private var title: String {
        switch driver.phase {
        case .checking: L("正在检查更新…")
        case .found: L("新版本可用")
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
        case .found: L("安装时 Sluice 将自动重新打开，代理将短暂中断")
        case .downloading, .extracting: L("可继续使用 Sluice，下载完成后提示安装")
        case .ready: L("安装时 Sluice 将退出并自动重新打开，代理将短暂中断")
        case .installing: L("Sluice 将在安装后重新打开")
        case .upToDate: String(format: L("Sluice %@ 已是最新版本"), current)
        case .failed(let message): message
        case .installed: String(format: L("当前版本：Sluice %@"), current)
        }
    }

    /// Release notes split into lines; list markers become bullets.
    static func noteLines(_ notes: String) -> [(heading: Bool, text: String)] {
        notes.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { line in
            for marker in ["•", "-", "*", "·", "◦"] where line.hasPrefix(marker) {
                return (false, line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces))
            }
            return (line.count <= 24 && !line.hasSuffix("。") && !line.hasSuffix("."), line)
        }
    }

    @ViewBuilder private var content: some View {
        switch driver.phase {
        case .found(_, let notes, _) where !notes.isEmpty:
            VStack(alignment: .leading, spacing: 12) {
                Text("更新内容").font(DS.bodyStrong).foregroundStyle(DS.ink)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(Self.noteLines(notes).enumerated()), id: \.offset) { _, line in
                            if line.heading {
                                Text(line.text).font(DS.bodyStrong).foregroundStyle(DS.ink).padding(.top, 4)
                            } else {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Circle().fill(DS.ink2).frame(width: 5, height: 5).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
                                    Text(line.text).font(DS.body).foregroundStyle(DS.ink).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }.scrollBarRoom()
                .frame(maxHeight: 200)
            }
            .padding(16)
            .background(DS.formCard, in: RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DS.radius, style: .continuous).strokeBorder(DS.hairline))
        case .downloading(let progress):
            progressBar(progress)
        case .extracting(let progress):
            progressBar(progress)
        case .checking, .installing:
            ProgressView().controlSize(.small).padding(.vertical, 8)
        default:
            EmptyView()
        }
    }

    private func progressBar(_ value: Double?) -> some View {
        VStack(spacing: 8) {
            if let value {
                let value = SluiceUpdateDriver.progress(value)
                // The app's one bar (`ThemeBar`): the system's bar drew grey here.
                ThemeBar(fraction: value, fill: AccentRole.progress.color)
                Text(verbatim: DisplayFormat.percent(value, rounding: .down)).font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit()
            } else {
                ProgressView().progressViewStyle(.linear).tint(DS.accent)
            }
        }
        .padding(16)
        .background(DS.formCard, in: RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DS.radius, style: .continuous).strokeBorder(DS.hairline))
    }

    /// Dialog actions as every sheet has them (`SheetFooter`): at the right, the main one last;
    /// 跳过此版本 at the left. Full-width equal capsules set this window apart from the others.
    @ViewBuilder private var buttons: some View {
        HStack(spacing: DS.inline) {
            if case .found = driver.phase {
                Button("跳过此版本") { driver.skip() }.inlineLink(faint: true)
            }
            Spacer(minLength: 0)
            switch driver.phase {
            case .found:
                Button("稍后") { driver.later() }.glassButton().keyboardShortcut(.cancelAction)
                Button("下载并安装") { driver.install() }.glassButton(prominent: true).keyboardShortcut(.defaultAction)
            case .checking, .downloading:
                Button("取消") { driver.cancelDownload() }.glassButton().keyboardShortcut(.cancelAction)
            case .ready:
                Button("稍后") { driver.later() }.glassButton().keyboardShortcut(.cancelAction)
                Button("安装并重新打开") { driver.install() }.glassButton(prominent: true).keyboardShortcut(.defaultAction)
            case .upToDate, .installed:
                Button("完成") { driver.done() }.glassButton(prominent: true).keyboardShortcut(.defaultAction)
            case .failed:
                Button("关闭") { driver.done() }.glassButton().keyboardShortcut(.cancelAction)
                Button("前往下载页") {
                    NSWorkspace.shared.open(LicenseManager.shared.website.appendingPathComponent("download.html"))
                    driver.done()
                }.glassButton(prominent: true).keyboardShortcut(.defaultAction)
            case .installing:
                if driver.retryTermination != nil {
                    Button("安装并重新打开") { driver.install() }.glassButton(prominent: true).keyboardShortcut(.defaultAction)
                }
            case .extracting:
                EmptyView()
            }
        }
        .padding(.top, 4)
    }
}
