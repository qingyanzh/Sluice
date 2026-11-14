import AppKit
import Combine
import SluiceClaudeShared
import SluiceCodexShared
import SwiftUI

/// The page-header switch for a desktop card (the guard and account pages), the same pill as
/// the toolbar's system proxy and enhanced mode switches. Shares the setting with Settings.
struct DesktopCardToggle: View {
    let kind: DesktopCardKind
    @AppStorage private var on: Bool

    init(kind: DesktopCardKind) {
        self.kind = kind
        _on = AppStorage(wrappedValue: false, kind.enabledKey)
    }

    var body: some View {
        TogglePill(title: L("桌面卡片"), icon: "rectangle.on.rectangle", on: on) { on.toggle() }
            .help(L(on ? "隐藏桌面上的\(L(kind.title))" : "在桌面显示\(L(kind.title))"))
    }
}

/// Opens Sluice's windows from places outside its SwiftUI scenes (the desktop cards).
@MainActor enum AppWindows {
    static var showDashboard: (() -> Void)?
    static var showPane: ((Pane?) -> Void)?
}

/// The cards Sluice can pin to the desktop. Each has its own switch, size and place.
enum DesktopCardKind: String, CaseIterable, Identifiable {
    case guardStatus = "guard", accounts
    var id: String { rawValue }
    var enabledKey: String { "desktopCard.\(rawValue).enabled" }
    var sizeKey: String { "desktopCard.\(rawValue).size" }
    var originKey: String { "desktopCard.\(rawValue).origin" }
    var title: String { self == .guardStatus ? "出口守护卡片" : "账号卡片" }
}

/// The macOS desktop widget sizes, so Sluice's cards line up with the system's widgets.
enum DesktopCardSize: String, CaseIterable, Hashable {
    case small, medium, large
    var title: String {
        switch self {
        case .small: "小"
        case .medium: "中"
        case .large: "大"
        }
    }
    var size: CGSize {
        switch self {
        case .small: CGSize(width: 170, height: 170)
        case .medium: CGSize(width: 364, height: 170)
        case .large: CGSize(width: 364, height: 382)
        }
    }
    /// Inside a card, as in a widget.
    static let padding: CGFloat = 16
    /// Between cards, and from the screen edge, when a dragged card snaps.
    static let gap: CGFloat = 16
    /// Transparent room around the card for its shadow.
    static let margin: CGFloat = 18
}

/// A card on the desktop: above the desktop icons, below every app window, on every Space.
/// It never takes focus from the app in front, and it is moved by dragging its background.
final class DesktopCardPanel: NSPanel {
    /// Called when a drag of the card ends, to snap it into line.
    var dragEnded: (() -> Void)?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 364, height: 170),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        // The card draws its own shadow inside the panel's transparent margin.
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isFloatingPanel = false
        becomesKeyOnlyIfNeeded = true
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    /// The card itself, without the shadow margin.
    var cardFrame: NSRect { frame.insetBy(dx: DesktopCardSize.margin, dy: DesktopCardSize.margin) }
}

/// Shows, hides and places the desktop cards as their switches change.
@MainActor final class DesktopCards {
    static let shared = DesktopCards()
    private var panels: [DesktopCardKind: DesktopCardPanel] = [:]
    private var tokens: [DesktopCardKind: [NSObjectProtocol]] = [:]
    private weak var core: Core?
    private var defaultsObserver: AnyCancellable?
    private var screensObserver: AnyCancellable?
    private let defaults = UserDefaults.standard
    /// The card's top-left corner, kept while SwiftUI resizes the panel to its content.
    private var topLeft: [DesktopCardKind: NSPoint] = [:]

    func install(core: Core) {
        guard E2ELaunch.current == nil else { return }
        self.core = core
        if defaultsObserver == nil {
            defaultsObserver = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.apply() } }
        }
        if screensObserver == nil {
            // A display unplugged or rearranged: bring back cards left off every screen.
            screensObserver = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.bringBackStrandedCards() } }
        }
        apply()
    }

    private func bringBackStrandedCards() {
        for (kind, panel) in panels where !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(panel.cardFrame) }) {
            let corner = defaultTopLeft(kind)
            topLeft[kind] = corner
            panel.setFrameTopLeftPoint(corner)
        }
    }

    static func isEnabled(_ kind: DesktopCardKind, defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: kind.enabledKey)
    }

    static func setEnabled(_ kind: DesktopCardKind, _ on: Bool, defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: kind.enabledKey)
    }

    func apply() {
        guard let core else { return }
        for kind in DesktopCardKind.allCases {
            let on = Self.isEnabled(kind, defaults: defaults)
            if on, panels[kind] == nil { show(kind, core: core) }
            else if !on, let panel = panels.removeValue(forKey: kind) {
                tokens.removeValue(forKey: kind)?.forEach(NotificationCenter.default.removeObserver)
                panel.orderOut(nil)
            }
        }
    }

    private func show(_ kind: DesktopCardKind, core: Core) {
        let panel = DesktopCardPanel()
        let controller = NSHostingController(rootView: DesktopCardRoot(kind: kind).environmentObject(core))
        controller.sizingOptions = [.preferredContentSize]
        panel.contentViewController = controller
        panel.setContentSize(controller.view.fittingSize)
        let corner = savedTopLeft(kind) ?? defaultTopLeft(kind)
        topLeft[kind] = corner
        panel.setFrameTopLeftPoint(corner)
        panel.dragEnded = { [weak self, weak panel] in
            MainActor.assumeIsolated { if let panel { self?.snap(kind, panel) } }
        }
        let center = NotificationCenter.default
        tokens[kind] = [
            center.addObserver(forName: NSWindow.didResizeNotification, object: panel, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let corner = self?.topLeft[kind] else { return }
                    panel.setFrameTopLeftPoint(corner)
                }
            },
            center.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    let corner = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
                    self?.topLeft[kind] = corner
                    self?.defaults.set("\(Int(corner.x)),\(Int(corner.y))", forKey: kind.originKey)
                }
            },
        ]
        panels[kind] = panel
        panel.orderFrontRegardless()
    }

    /// Lines a dropped card up with the other cards and the screen edges it is close to.
    private func snap(_ kind: DesktopCardKind, _ panel: DesktopCardPanel) {
        guard let screen = panel.screen ?? NSScreen.main else { return }
        let others = panels.filter { $0.key != kind }.map { $0.value.cardFrame }
        let card = panel.cardFrame
        let origin = Self.snapped(card, to: others, in: screen.visibleFrame)
        guard origin != card.origin else { return }
        let target = NSRect(origin: NSPoint(x: origin.x - DesktopCardSize.margin, y: origin.y - DesktopCardSize.margin), size: panel.frame.size)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
            context.allowsImplicitAnimation = true
            panel.animator().setFrame(target, display: true)
        }
    }

    /// Where `card` (bottom-left origin) goes: each axis moves to the nearest aligned or
    /// stacked position next to another card, or to the screen's inset edge, within a few points.
    nonisolated static func snapped(_ card: CGRect, to others: [CGRect], in screen: CGRect,
                                    gap: CGFloat = DesktopCardSize.gap, threshold: CGFloat = 14) -> CGPoint {
        func nearest(_ value: CGFloat, _ targets: [CGFloat]) -> CGFloat {
            guard let best = targets.min(by: { abs($0 - value) < abs($1 - value) }), abs(best - value) <= threshold else { return value }
            return best
        }
        var xs = [screen.minX + gap, screen.maxX - gap - card.width]
        var ys = [screen.minY + gap, screen.maxY - gap - card.height]
        for other in others {
            xs += [other.minX, other.maxX - card.width, other.maxX + gap, other.minX - gap - card.width]
            ys += [other.minY, other.maxY - card.height, other.minY - gap - card.height, other.maxY + gap]
        }
        return CGPoint(x: nearest(card.minX, xs), y: nearest(card.minY, ys))
    }

    private func savedTopLeft(_ kind: DesktopCardKind) -> NSPoint? {
        guard let text = defaults.string(forKey: kind.originKey) else { return nil }
        let parts = text.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 2 else { return nil }
        let point = NSPoint(x: parts[0], y: parts[1])
        // A display that is gone takes its cards' places with it.
        return NSScreen.screens.contains { $0.frame.insetBy(dx: -1, dy: -1).contains(NSPoint(x: point.x + 40, y: point.y - 40)) } ? point : nil
    }

    /// Top right of the main display, a gap from the edges; the account card sits under the guard card.
    private func defaultTopLeft(_ kind: DesktopCardKind) -> NSPoint {
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin = DesktopCardSize.margin, gap = DesktopCardSize.gap
        let guardSize = DesktopCardSize(rawValue: defaults.string(forKey: DesktopCardKind.guardStatus.sizeKey) ?? "")?.size ?? DesktopCardSize.medium.size
        let size = DesktopCardSize(rawValue: defaults.string(forKey: kind.sizeKey) ?? "")?.size ?? DesktopCardSize.medium.size
        let below = kind == .accounts && Self.isEnabled(.guardStatus, defaults: defaults) ? guardSize.height + gap : 0
        return NSPoint(x: visible.maxX - gap - size.width - margin, y: visible.maxY - gap - below + margin)
    }
}

/// One card: its content at the chosen size, on the card surface, with its own menu.
private struct DesktopCardRoot: View {
    let kind: DesktopCardKind
    @AppStorage private var size: DesktopCardSize
    @AppStorage("appearance") private var appearance = Appearance.system

    init(kind: DesktopCardKind) {
        self.kind = kind
        _size = AppStorage(wrappedValue: .medium, kind.sizeKey)
    }

    var body: some View {
        let inset = DesktopCardSize.padding
        Group {
            switch kind {
            case .guardStatus: GuardDesktopCard(size: size)
            case .accounts: AccountsDesktopCard(size: size)
            }
        }
        .frame(width: size.size.width - inset * 2, height: size.size.height - inset * 2, alignment: .topLeading)
        .clipped()
        .padding(inset)
        .background(WindowDragArea())
        .glass()
        // Room for the card's shadow inside the transparent panel.
        .padding(DesktopCardSize.margin)
        .contextMenu {
            Picker("大小", selection: $size) {
                ForEach(DesktopCardSize.allCases, id: \.self) { Text(L($0.title)).tag($0) }
            }
            Divider()
            Button(kind == .guardStatus ? "打开出口守护" : "打开账号管理") { AppWindows.showPane?(kind == .guardStatus ? .egressGuard : .extensions) }
            Button("隐藏此卡片") { DesktopCards.setEnabled(kind, false) }
        }
        .preferredColorScheme(appearance.scheme)
        .tint(DS.accent)
    }
}

/// Lets the card's background move the panel (it has no title bar); dropping it snaps it.
private struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            window.performDrag(with: event)
            (window as? DesktopCardPanel)?.dragEnded?()
        }
        override var mouseDownCanMoveWindow: Bool { true }
    }
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}
}

/// Asks before a switch that quits and reopens the desktop app.
@MainActor private func confirmSwitch(to label: String, message: String) -> Bool {
    let alert = NSAlert()
    alert.messageText = String(format: L("切换到 %@？"), label)
    alert.informativeText = L(message)
    alert.addButton(withTitle: L("退出并切换"))
    alert.addButton(withTitle: L("取消"))
    NSApp.activate(ignoringOtherApps: true)
    return alert.runModal() == .alertFirstButtonReturn
}

/// A row that opens something: content, then a faint chevron.
private struct OpensRow<Content: View>: View {
    let help: String
    let action: () -> Void
    @ViewBuilder var content: Content
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                content
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(DS.ink3)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L(help))
    }
}

// MARK: Egress guard

/// The guard at a glance: the page hero's state, each service's badge and the newest
/// refusals, which open in the dashboard. Small: state only; medium: state beside services;
/// large: everything, with the last three refusals.
struct GuardDesktopCard: View {
    @EnvironmentObject private var core: Core
    @ObservedObject private var state = EgressGuardState.shared
    let size: DesktopCardSize

    var body: some View {
        let settings = core.guardSettings
        let overall = EgressGuardPresentation.overall(settings, core: core, state: state)
        Group {
            switch size {
            case .small: small(settings, overall)
            case .medium: medium(settings, overall)
            case .large: large(settings, overall)
            }
        }
        .task(id: core.state) {
            guard core.state == .running else { return }
            while !Task.isCancelled {
                await core.refreshGuardStatus()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    /// ["3 个服务", "已拦截 12 次"].
    private func countLines(_ settings: EgressGuardSettings) -> [String] {
        guard !settings.entries.isEmpty else { return [L("还没有守护的服务")] }
        let blocked = (state.status?.guards ?? []).reduce(0) { $0 + $1.blocked }
        return [L("\(settings.entries.count) 个服务"), L("已拦截 \(blocked) 次")]
    }
    private func counts(_ settings: EgressGuardSettings) -> String { countLines(settings).joined(separator: " · ") }

    private func title(_ overall: EgressGuardPresentation.Overall) -> some View {
        Text(L(overall.title)).font(DS.heading).lineLimit(1)
            .contentTransition(.opacity).animation(DS.spring, value: overall.title)
    }

    private func small(_ settings: EgressGuardSettings, _ overall: EgressGuardPresentation.Overall) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            StateOrb(symbol: overall.icon, tone: overall.tone, pulsing: overall.protecting, size: 38)
            Spacer(minLength: 6)
            title(overall)
            Text(counts(settings)).font(DS.caption).foregroundStyle(DS.ink2).lineLimit(2)
            if let block = EgressGuardPresentation.latestBlock(state.status) {
                OpensRow(help: "在面板中显示", action: { open(block) }) {
                    Text(verbatim: block.host).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func medium(_ settings: EgressGuardSettings, _ overall: EgressGuardPresentation.Overall) -> some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                StateOrb(symbol: overall.icon, tone: overall.tone, pulsing: overall.protecting, size: 38)
                Spacer(minLength: 6)
                title(overall)
                ForEach(countLines(settings), id: \.self) { Text($0).font(DS.caption).foregroundStyle(DS.ink2).lineLimit(1) }
            }
            .frame(width: 118, alignment: .leading)
            .frame(maxHeight: .infinity, alignment: .topLeading)
            VStack(alignment: .leading, spacing: 0) {
                if settings.entries.isEmpty {
                    Spacer(minLength: 0)
                    Button("添加守护") { AppWindows.showPane?(.egressGuard) }.glassButton(prominent: true)
                } else {
                    // Two services and the newest refusal, or three services; the count is on the left.
                    let block = EgressGuardPresentation.latestBlock(state.status)
                    services(settings.entries, limit: block == nil ? 3 : 2, more: false)
                    Spacer(minLength: 6)
                    if let block { blockRow(block) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func large(_ settings: EgressGuardSettings, _ overall: EgressGuardPresentation.Overall) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                StateOrb(symbol: overall.icon, tone: overall.tone, pulsing: overall.protecting)
                VStack(alignment: .leading, spacing: 3) {
                    title(overall)
                    Text(overall.subline).font(DS.caption).foregroundStyle(DS.ink2).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            if settings.entries.isEmpty {
                Button("添加守护") { AppWindows.showPane?(.egressGuard) }.glassButton(prominent: true)
            } else {
                services(settings.entries, limit: 4)
                let blocks = latestBlocks(3)
                if !blocks.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("最近拦截").font(DS.smallStrong).foregroundStyle(DS.ink3)
                        ForEach(blocks) { block in blockRow(block) }
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func latestBlocks(_ count: Int) -> [GuardStatus.Block] {
        Array((state.status?.guards ?? []).flatMap(\.recent).sorted { $0.timeMs > $1.timeMs }.prefix(count))
    }

    private func services(_ entries: [EgressGuardSettings.Entry], limit: Int, more: Bool = true) -> some View {
        let shown = Array(entries.prefix(limit))
        return VStack(spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, entry in
                let (text, tone) = EgressGuardPresentation.badge(state.status?.status(of: entry.name), running: core.state == .running)
                HStack(spacing: 8) {
                    GuardIcon(entry: entry, size: 16)
                    Text(verbatim: L(entry.title)).font(DS.small).lineLimit(1)
                    Spacer(minLength: 4)
                    StatusBadge(text: L(text), tone: tone)
                }
                .padding(.vertical, 5)
                if index < shown.count - 1 { Divider().opacity(0.4) }
            }
            if more, entries.count > shown.count {
                Divider().opacity(0.4)
                Text(L("另有 \(entries.count - shown.count) 个服务")).font(DS.caption).foregroundStyle(DS.ink3)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 1)
        .background(DS.well, in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
    }

    private func blockRow(_ block: GuardStatus.Block) -> some View {
        OpensRow(help: "在面板中显示", action: { open(block) }) {
            Group {
                if let url = block.appURL {
                    Image(nsImage: AppLookup.icon(url.path)).resizable()
                } else {
                    Image(systemName: "app.dashed").foregroundStyle(DS.ink3)
                }
            }
            .frame(width: 16, height: 16)
            Text(verbatim: block.host).font(DS.small).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            Text(block.time).font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
        }
    }

    private func open(_ block: GuardStatus.Block) {
        core.dashboardFocus = DashboardFocus(requestID: block.requestID, host: block.host)
        AppWindows.showDashboard?()
    }
}

// MARK: Accounts

/// One account tool as the card shows it.
struct AccountSummary {
    struct Choice: Identifiable { let id: String; let label: String; let enabled: Bool }
    let tool: AccountTool
    let name: String
    let account: String
    let detail: String?
    let quotas: [SavedAccountQuota]
    let status: (text: String, tone: Color)?
    let busy: Bool
    /// "切换", or "打开" while the app is not running.
    let switchTitle: String
    let choices: [Choice]
    let choose: (String) -> Void

    /// The quota closest to running out, for the one figure a small card has room for.
    var tightest: SavedAccountQuota? { quotas.filter { $0.remaining != nil }.min { ($0.remaining ?? 0) < ($1.remaining ?? 0) } }
}

/// The account in use for ChatGPT and Claude, what is left of its quota, and a switch menu.
/// Small: one line each; medium: side by side with quota bars; large: stacked, with resets.
struct AccountsDesktopCard: View {
    let size: DesktopCardSize
    /// Fixed accounts in place of the extensions' (layout tests and previews).
    var preview: [AccountSummary]? = nil
    @ObservedObject private var codex = CodexExtensionManager.shared
    @ObservedObject private var claude = CodexExtensionManager.claude
    @ObservedObject private var refresher = AccountUsageRefresh.shared
    @AppStorage("claudeDesktop.profiles") private var storedProfiles = Data()
    @AppStorage("claudeDesktop.lastOpened") private var lastOpened = ""
    @AppStorage("claudeDesktop.defaultLabel") private var defaultLabel = "默认账户"
    @AppStorage("claudeDesktop.directUsage") private var storedUsage = Data()
    /// The Claude account open now ("default" or a profile id), nil when Claude isn't running.
    @State private var claudeCurrent: String?
    @State private var claudeOpening = false
    @State private var claudeError: String?

    private var showCodex: Bool { codex.installed && codex.enabled }
    private var showClaude: Bool { claude.installed && claude.enabled }

    var body: some View {
        let summaries = preview ?? ((showCodex ? [codexSummary] : []) + (showClaude ? [claudeSummary] : []))
        Group {
            if summaries.isEmpty { empty }
            else {
                switch size {
                case .small:
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(summaries.enumerated()), id: \.offset) { index, summary in
                            if index > 0 { Spacer(minLength: 8); Divider().opacity(0.4); Spacer(minLength: 8) }
                            smallRow(summary)
                        }
                        Spacer(minLength: 0)
                    }
                case .medium:
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(Array(summaries.enumerated()), id: \.offset) { index, summary in
                            if index > 0 { Divider().opacity(0.4) }
                            column(summary)
                        }
                    }
                case .large:
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(summaries.enumerated()), id: \.offset) { index, summary in
                            if index > 0 { Divider().opacity(0.4) }
                            section(summary)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .task(id: showCodex) {
            if showCodex && codex.snapshot == nil && !codex.busy { await codex.perform(CodexExtensionRequest(.status)) }
        }
        .task(id: showClaude) {
            while showClaude && !Task.isCancelled {
                await detectClaude()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 8) {
            IconTile(symbol: "person.crop.rectangle.stack", size: 30)
            Text("账号切换").font(DS.heading)
            if size != .small {
                Text("在“扩展”中安装并启用账号管理后显示").font(DS.caption).foregroundStyle(DS.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("打开扩展") { AppWindows.showPane?(.extensions) }.glassButton()
        }
    }

    // MARK: Sizes

    private func smallRow(_ summary: AccountSummary) -> some View {
        Menu { menuItems(summary) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    summary.tool.icon(size: 18)
                    Text(verbatim: summary.name).font(DS.caption).foregroundStyle(DS.ink3)
                    Spacer(minLength: 2)
                    if let quota = summary.tightest, let remaining = quota.remaining {
                        Text(String(format: "%.0f%%", remaining)).font(DS.smallStrong.monospacedDigit()).foregroundStyle(quota.tint)
                            .help(quota.title)
                    } else if summary.busy {
                        ProgressView().controlSize(.mini)
                    }
                }
                Text(verbatim: summary.account).font(DS.smallStrong).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.tail)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .disabled(summary.busy)
        .help(L("点按切换账号"))
    }

    private func column(_ summary: AccountSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                summary.tool.icon(size: 18)
                Text(verbatim: subtitle(summary)).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1)
                Spacer(minLength: 2)
                switchMenu(summary, compact: true)
            }
            Text(verbatim: summary.account).font(DS.smallStrong).lineLimit(1).truncationMode(.tail)
                .help(summary.account)
            if summary.quotas.isEmpty || summary.status?.tone == DS.fail {
                statusLine(summary)
            } else {
                ForEach(Array(summary.quotas.prefix(2).enumerated()), id: \.offset) { _, quota in SavedAccountQuotaRow(quota: quota, compact: true) }
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func section(_ summary: AccountSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                summary.tool.icon(size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: summary.account).font(DS.labelStrong).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: subtitle(summary)).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1)
                }
                Spacer(minLength: 6)
                switchMenu(summary, compact: false)
            }
            ForEach(Array(summary.quotas.enumerated()), id: \.offset) { _, quota in SavedAccountQuotaRow(quota: quota) }
            statusLine(summary)
        }
    }

    private func subtitle(_ summary: AccountSummary) -> String {
        [summary.name, summary.detail.map(L)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder private func statusLine(_ summary: AccountSummary) -> some View {
        if let status = summary.status {
            HStack(spacing: 6) {
                if summary.busy { ProgressView().controlSize(.mini) }
                Text(verbatim: status.text).font(DS.caption).foregroundStyle(status.tone).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func switchMenu(_ summary: AccountSummary, compact: Bool) -> some View {
        let enabled = !summary.busy && summary.choices.contains(where: \.enabled)
        return Group {
            if compact {
                // A small round affordance in the column's header, like a widget's.
                Menu { menuItems(summary) } label: {
                    Image(systemName: "arrow.left.arrow.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(DS.ink2)
                        .frame(width: 24, height: 24).background(DS.well, in: Circle())
                        .overlay(Circle().strokeBorder(DS.hairline, lineWidth: 0.5))
                        .contentShape(Circle())
                        .accessibilityLabel(summary.switchTitle)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            } else {
                Menu { menuItems(summary) } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: summary.switchTitle)
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(DS.ink3)
                    }
                }
                .glassMenu()
            }
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .help(summary.switchTitle)
    }

    @ViewBuilder private func menuItems(_ summary: AccountSummary) -> some View {
        ForEach(summary.choices) { choice in
            Button(choice.label) { summary.choose(choice.id) }.disabled(!choice.enabled)
        }
        if !summary.choices.isEmpty { Divider() }
        Button("管理账号…") { AppWindows.showPane?(.extensions) }
    }

    // MARK: ChatGPT

    private var codexSummary: AccountSummary {
        let snapshot = codex.snapshot
        let current = snapshot?.accounts.first { $0.id == snapshot?.currentID }
        let others = (snapshot?.accounts ?? []).filter { $0.id != snapshot?.currentID }
        let status: (text: String, tone: Color)? = codex.busy ? (L(codex.progressMessage), DS.ink2)
            : codex.error.map { (L($0), DS.fail) }
            ?? snapshot?.credentialWarning.map { (L($0), DS.warn) }
        return AccountSummary(
            tool: .chatGPT, name: "ChatGPT",
            account: current?.label ?? L(snapshot == nil ? "读取中…" : "当前账号未保存"),
            detail: current?.plan, quotas: current.map(codexQuotas) ?? [], status: status, busy: codex.busy,
            switchTitle: L("切换"),
            choices: others.map { account in
                .init(id: account.id, label: account.label,
                      enabled: snapshot.map { CodexAccountSwitching.canSwitch(to: account.id, in: $0) } ?? false)
            },
            choose: { id in if let account = others.first(where: { $0.id == id }) { switchCodex(to: account) } })
    }

    private func codexQuotas(_ account: CodexAccount) -> [SavedAccountQuota] {
        if account.usesAPIKey { return [] }
        if account.usage.isEmpty { return [SavedAccountQuota(title: L("五小时额度"), remaining: nil), SavedAccountQuota(title: L("周额度"), remaining: nil)] }
        return account.usage.map {
            SavedAccountQuota(title: CodexQuotaPresentation($0).title, remaining: $0.remainingPercent,
                              resetsAt: $0.resetsAt, windowMinutes: $0.windowMinutes)
        }
    }

    private func switchCodex(to account: CodexAccount) {
        guard confirmSwitch(to: account.label, message: "请先保存工作并结束独立的 Codex CLI 任务\nSluice 会重开 ChatGPT 并保留本地对话文件") else { return }
        Task { await codex.perform(CodexExtensionRequest(.activate, accountID: account.id)) }
    }

    // MARK: Claude

    private var profiles: [ClaudeAccountProfile] {
        (try? JSONDecoder().decode([ClaudeAccountProfile].self, from: storedProfiles)) ?? []
    }
    private var usage: [String: ClaudeAccountUsageEntry] {
        (try? JSONDecoder().decode([String: ClaudeAccountUsageEntry].self, from: storedUsage)) ?? [:]
    }

    private var claudeSummary: AccountSummary {
        let profiles = profiles, usage = usage
        let keys = (defaultLabel.isEmpty ? [] : ["default"]) + profiles.map(\.id.uuidString)
        func label(_ key: String) -> String {
            let entry = usage[key]
            if entry?.usesCodeLogin != true, let email = entry?.email, !email.isEmpty { return email }
            if entry?.authentication == "apiKey" { return "API Key" }
            if entry?.authentication == "console" { return "Claude API" }
            if key == "default" { return defaultLabel.isEmpty ? L("默认账户") : L(defaultLabel) }
            return profiles.first { $0.id.uuidString == key }?.label ?? L("待获取邮箱")
        }
        func quotas(_ key: String) -> [SavedAccountQuota] {
            guard let entry = usage[key], entry.usesCodeLogin != true, !entry.usesAPIBilling else { return [] }
            let snapshot = entry.snapshot
            return [
                SavedAccountQuota(title: L("五小时额度"), remaining: snapshot?.session?.remaining, resetsAt: snapshot?.session?.reset, windowMinutes: 300),
                SavedAccountQuota(title: L("周额度"), remaining: snapshot?.week?.remaining, resetsAt: snapshot?.week?.reset, windowMinutes: 10_080),
            ]
        }
        let shown = claudeCurrent ?? (lastOpened.isEmpty ? nil : lastOpened)
        let busy = claudeOpening || claude.busy || refresher.isRefreshingSavedClaude
        let status: (text: String, tone: Color)? = claudeOpening ? (L("正在切换…"), DS.ink2)
            : claudeError.map { (L($0), DS.fail) }
            ?? (claudeCurrent == nil && shown != nil ? (L("Claude 未运行，显示上次打开的账号"), DS.ink3) : nil)
        return AccountSummary(
            tool: .claude, name: "Claude",
            account: shown.map(label) ?? L(keys.isEmpty ? "还没有保存账号" : "Claude 未运行"),
            detail: shown.flatMap { usage[$0]?.plan }, quotas: shown.map(quotas) ?? [], status: status, busy: busy,
            switchTitle: L(claudeCurrent == nil ? "打开" : "切换"),
            choices: keys.filter { $0 != claudeCurrent }.map { .init(id: $0, label: label($0), enabled: true) },
            choose: { key in switchClaude(to: key, label: label(key)) })
    }

    private func detectClaude() async {
        guard !claudeOpening else { return }
        if let active = await ClaudeDesktopSession.activeProfile(profiles.map(\.id)) {
            claudeCurrent = active.id?.uuidString ?? "default"
        } else {
            claudeCurrent = nil
        }
    }

    private func switchClaude(to key: String, label: String) {
        let running = claudeCurrent != nil
        if running { guard confirmSwitch(to: label, message: "请先保存工作，Sluice 会退出并重开 Claude") else { return } }
        claudeError = nil
        claudeOpening = true
        Task {
            defer { claudeOpening = false }
            do {
                try await ClaudeDesktopSession.open(profile: key == "default" ? nil : UUID(uuidString: key), replacingCurrent: running)
                lastOpened = key
                claudeCurrent = key
            } catch {
                claudeError = (error as? ClaudeDesktopSession.Failure)?.message ?? "无法打开 Claude 账户目录，请检查权限"
                await detectClaude()
            }
        }
    }
}
