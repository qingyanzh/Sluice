import AppKit
import ServiceManagement
import SwiftUI
import SluiceMenuKit

/// A state that is on or off (follow the latest, pause updates, show a pane): a plain button,
/// its symbol in the accent while on and in the text colour while off; never greyed like a
/// disabled control, never a solid fill.
struct PageStateButton: View {
    let title: String
    let symbol: String
    let on: Bool
    var help: String = ""
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Label(LocalizedStringKey(title), systemImage: symbol)
                .foregroundStyle(on ? AnyShapeStyle(AccentRole.on.color) : AnyShapeStyle(.primary))
        }
        .actionHelp(title, detail: help)
        .accessibilityValue(on ? Text("开") : Text("关"))
    }
}

/// Whether the window's toolbar shows the items' names under their icons (`NSToolbar.displayMode`,
/// the user's right-click choice), for a page that fits its items to the toolbar's width.
struct ToolbarShowsTextReader: NSViewRepresentable {
    @Binding var showsText: Bool
    func makeNSView(context: Context) -> Probe { Probe(showsText: $showsText) }
    func updateNSView(_ probe: Probe, context: Context) { probe.showsText = $showsText; probe.watch() }

    final class Probe: NSView {
        var showsText: Binding<Bool>
        private weak var watched: NSToolbar?
        private var observation: NSKeyValueObservation?
        private var windowObservation: NSKeyValueObservation?
        init(showsText: Binding<Bool>) { self.showsText = showsText; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // The window gets its toolbar after this view, and SwiftUI may replace it later.
            windowObservation = window?.observe(\.toolbar, options: [.initial, .new]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.watch() }
            }
            watch()
        }
        /// Follows the window's current toolbar (the system may hand the window a new one).
        func watch() {
            guard let toolbar = window?.toolbar, toolbar !== watched else { return }
            watched = toolbar
            observation = toolbar.observe(\.displayMode, options: [.initial, .new]) { [weak self, weak toolbar] _, _ in
                DispatchQueue.main.async {
                    guard let self, let toolbar else { return }
                    let text = toolbar.displayMode != .iconOnly
                    guard self.showsText.wrappedValue != text else { return }
                    self.showsText.wrappedValue = text
                }
            }
        }
    }
}

/// The window's own items at the end of a page's bar (`PageBar`): on 活动 the panel, then the
/// notices. The takeover switches are the sidebar's on every page (12-18: the activity bar repeated
/// them, and the page said the takeover state four times).
struct WindowBarItems: View {
    let core: Core
    /// The panel button too: on the activity page only.
    var takeover = false
    var body: some View {
        if takeover {
            // The activity page opens the panel, where the traffic is watched (3.3).
            Button { core.showPanel() } label: { Label("面板", systemImage: "rectangle.split.3x1") }
                .actionHelp("面板", detail: "在单独的窗口中查看请求、DNS、客户端、流量与日志  ⌥⌘R")
        }
        NoticeStrip(events: core.events, toolbarButton: true)
    }
}

/// System Proxy as a toolbar switch: the system's toggle, filled with the accent when on (the
/// takeover is the one solid accent the design keeps), with the warning
/// colour when it is on but the core is not running.
struct SystemProxyToolbarSwitch: View {
    @Environment(Core.self) private var core
    var body: some View {
        TakeoverToolbarButton(title: "系统代理", icon: "network", on: core.displayedSystemProxyOn, warning: core.proxyWithoutCore) {
            core.setSystemProxy(!core.displayedSystemProxyOn)
        }
        .disabled(!core.canRequestTakeover || (core.summary.httpListen == nil && core.summary.socksListen == nil))
        .actionHelp("系统代理", detail: core.proxyWithoutCore ? "系统代理已开启，但 Sluice 未运行，网络请求将失败" : "将系统 HTTP/HTTPS/SOCKS 代理设置为 Sluice")
    }
}

/// A takeover switch in the activity page's toolbar, as the released 2.1.8 drew it
///: the toolbar's own capsule, never filled; on, its icon,
/// name and the state dot after it take the theme blue, the warning colour when it is on but not
/// doing its job; off, the dot is grey.
struct TakeoverToolbarButton: View {
    let title: String
    let icon: String
    let on: Bool
    var warning = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            // The name inside the capsule, not a `Label`: the toolbar would print a label's title
            // again under the item when it shows text.
            HStack(spacing: 8) {
                Image(systemName: icon); Text(LocalizedStringKey(title))
                // 2.1.8's state dot after the name (user, 2026-12-09): blue on, grey off, the
                // warning colour when on but not doing its job; the words alone read too faint.
                // The theme blue itself: in the window toolbar `.tint` resolves to the system
                // accent, not the theme's (user, 12-12).
                Circle().fill(warning ? AnyShapeStyle(Verdict.attention.color) : on ? AnyShapeStyle(AccentRole.on.color) : AnyShapeStyle(DS.ink2.opacity(0.5)))
                    .frame(width: 6, height: 6).frame(width: 10, height: 10)
                    .accessibilityHidden(true)
            }
                // 13 pt regular, as every other word in the window;
                // the toolbar would otherwise set its titles heavier.
                .font(DS.body)
                .foregroundStyle(warning ? AnyShapeStyle(Verdict.attention.color) : on ? AnyShapeStyle(AccentRole.on.color) : AnyShapeStyle(DS.ink))
                .animation(DS.highlight, value: on)
        }
        .tint(DS.accent)
        .accessibilityValue(on ? L("已开启") : L("已关闭"))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// The takeover switches at the foot of the main window's sidebar, from macOS 26.1: one row
/// each, the system's switch on the right (the accent when on, the warning colour when the
/// system proxy is on without a running core). They belong to the window, not to a page.
struct SidebarTakeover: View {
    @Environment(Core.self) private var core
    /// The system list dims its rows in a window that is not in front; these rows follow it.
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        // Lined up with the system list above, measured on macOS 27: group
        // titles from 14 pt, row icons centred on 29 pt, row text from 46 pt, rows 32 pt tall.
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text("接管").font(DS.captionStrong).foregroundStyle(.tertiary).lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                // 设置 in the sidebar (user 12-18: “设置加在任务栏上”), on the takeover group's title
                // row: a row of its own left the list without room at the window's lowest height
                // (review 12-18: half rows at 760 pt).
                SidebarSettingsButton()
            }
            .padding(.leading, 2).padding(.top, 4)
            row("系统代理", icon: "network", on: core.displayedSystemProxyOn,
                enabled: core.canRequestTakeover && (core.summary.httpListen != nil || core.summary.socksListen != nil),
                detail: core.proxyWithoutCore ? "系统代理已开启，但 Sluice 未运行，网络请求将失败" : "将系统 HTTP/HTTPS/SOCKS 代理设置为 Sluice") {
                core.setSystemProxy($0)
            }
            .guideAnchor(.systemProxy)
            row("增强模式", icon: "shield.lefthalf.filled", on: core.displayedEnhancedModeOn,
                enabled: core.canRequestTakeover,
                detail: "增强模式以 root 权限运行内核，接管不遵循系统代理的应用（首次使用需批准辅助程序）") {
                core.requestEnhancedMode($0)
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 8)
    }

    private func row(_ title: String, icon: String, on: Bool, enabled: Bool, detail: String,
                     set: @escaping @MainActor (Bool) -> Void) -> some View {
        HStack(spacing: 4) {
            // The system's label levels, as the list's rows and titles use: a level lighter in a
            // window that is not in front, and unavailable reads as unavailable, as the toolbar's
            // switches do. The icons are drawn as the list's above
            // (13 pt, quiet ink); never blue: these are switches, not places.
            Image(systemName: icon).font(DS.body)
                .foregroundStyle(enabled ? AnyShapeStyle(DS.ink.opacity(0.72)) : AnyShapeStyle(.tertiary)).frame(width: 26)
            Text(LocalizedStringKey(title)).font(DS.body)
                .foregroundStyle(!enabled ? AnyShapeStyle(.tertiary) : appearsActive ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)).lineLimit(1)
            Spacer(minLength: 0)
            Toggle(LocalizedStringKey(title), isOn: Binding(get: { on }, set: set))
                .sluiceSwitch().labelsHidden()
                .tint(DS.accent)
                .disabled(!enabled)
                // Unavailable reads as unavailable, as its label beside it does: on the dark
                // sidebar glass the system's disabled switch kept a full white knob and read as
                // on (VM 12-17, todo 33).
                .opacity(enabled ? 1 : 0.45)
        }
        .padding(.leading, 4).frame(height: DS.navigationRowHeight)
        .actionHelp(title, detail: detail)
    }
}

/// 设置… at the foot of the sidebar, on the takeover group's title row: the settings window (⌘,).
struct SidebarSettingsButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button {
            openWindow(id: "settings"); NSApp.activate(ignoringOtherApps: true)
        } label: {
            Label("设置", systemImage: "gearshape").labelStyle(.iconOnly).font(DS.body)
                .frame(width: 26, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).foregroundStyle(DS.ink2)
        .actionHelp("设置", detail: "通用、网络接管、外观、菜单栏与桌面、扩展、隐私、账户与诊断  ⌘,")
    }
}

struct EnhancedModeToolbarSwitch: View {
    @Environment(Core.self) private var core
    var body: some View {
        TakeoverToolbarButton(title: "增强模式", icon: "shield.lefthalf.filled", on: core.displayedEnhancedModeOn) {
            core.requestEnhancedMode(!core.displayedEnhancedModeOn)
        }
        .disabled(!core.canRequestTakeover)
        .actionHelp("增强模式", detail: "增强模式以 root 权限运行内核，接管不遵循系统代理的应用（首次使用需批准辅助程序）")
    }
}
