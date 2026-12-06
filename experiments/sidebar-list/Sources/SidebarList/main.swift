// Can the main window's sidebar sit on the system `List(selection:)` + `.listStyle(.sidebar)`
// and still look like the sidebar the user kept (2f16c95, docs/design-system.md 7)?
// Fake pages only; nothing here touches the network or the Sluice core.
//
// Launch arguments (read through UserDefaults' argument domain):
//   -variant system | overlay | tint | appkit
//       system   the system's own rows and selection (baseline)
//       overlay  Sluice's rows and selection drawn in the row; the system highlight left alone
//       tint     as overlay, plus the public knobs that colour the highlight (.tint(.clear))
//       appkit   as overlay, with the backing NSTableView's selectionHighlightStyle = .none
//                (the table is found by walking the window's view tree)
//   -bottom inset | bar | stack   the fixed top and bottom: .safeAreaInset, .safeAreaBar, or a
//                            VStack around the list (what Sluice does today)
//   -jump naive | deferred   jumping into the collapsed group: select then expand in one update,
//                            or expand first and select on the next run-loop turn
//   -scheme light | dark     forced appearance
//   -inactiveGray YES        the selection marker turns grey while the window is inactive
//   -selftest YES            drive the window with synthesized key events, log, screenshot, quit
//   -shots <dir>             where the self test writes its screenshots
import AppKit
import SwiftUI

// MARK: Settings from the launch arguments

enum Variant: String { case system, overlay, tint, appkit }
enum BottomMode: String { case inset, bar, stack }

let defaults = UserDefaults.standard
let variant = Variant(rawValue: defaults.string(forKey: "variant") ?? "") ?? .appkit
let bottomMode = BottomMode(rawValue: defaults.string(forKey: "bottom") ?? "") ?? .inset
let forcedScheme: ColorScheme? = switch defaults.string(forKey: "scheme") {
case "dark": .dark
case "light": .light
default: nil
}
let inactiveGray = defaults.bool(forKey: "inactiveGray")
enum JumpMode: String { case naive, async, delay, noanim }
let jumpMode = JumpMode(rawValue: defaults.string(forKey: "jump") ?? "") ?? .delay
let revealSelection = defaults.object(forKey: "reveal") == nil || defaults.bool(forKey: "reveal")
let axFix = defaults.object(forKey: "axfix") == nil || defaults.bool(forKey: "axfix")
let onlyJump = defaults.string(forKey: "only") == "jump"
let selfTest = defaults.bool(forKey: "selftest")
let shotsDir = defaults.string(forKey: "shots") ?? FileManager.default.currentDirectoryPath
let tag = "\(variant.rawValue)-\(bottomMode.rawValue)-\(defaults.string(forKey: "scheme") ?? "auto")\(inactiveGray ? "-gray" : "")-jump-\(jumpMode.rawValue)"

func log(_ s: String) {
    print("[\(tag)] \(s)")
    fflush(stdout)
}

// MARK: Colours copied from Sluice's DesignSystem.swift (Clear / Slate & Sapphire, light and dark)

private func rgb(_ v: Int, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: a)
}
private func dyn(_ light: NSColor, _ dark: NSColor) -> Color {
    Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua]) == .darkAqua ? dark : light })
}

enum DS {
    static let navigationRowHeight: CGFloat = 32
    static let smallRadius: CGFloat = 9
    static let sidebarGroupGap: CGFloat = 8
    static let sidebarMinWidth: CGFloat = 176
    static let sidebarWidth: CGFloat = 212
    static let spring = Animation.spring(response: 0.32, dampingFraction: 0.82)
    static let ink = dyn(rgb(0x1D232C), rgb(0xE9EBEF))
    static let ink3 = dyn(rgb(0x5A5F66), rgb(0x9AA2B3))
    static let accent = dyn(rgb(0x3464C1), rgb(0x84ACF5))
    static let accentGradient = LinearGradient(colors: [dyn(rgb(0x3B7AD3), rgb(0x3F7CD2)), dyn(rgb(0x2F5DBF), rgb(0x3561C2))],
                                               startPoint: .top, endPoint: .bottom)
    static let selectionOnPage = dyn(rgb(0xFAFAF8), rgb(0x26272B))
    static let hairline = dyn(rgb(0x101828, 0.075), NSColor.white.withAlphaComponent(0.07))
    static let sidebarWash = dyn(rgb(0xF5F5F3, 0.6), rgb(0x1B2029, 0.82))
    static let navigation = Font.system(size: 14, weight: .medium)
    static let navigationSelected = Font.system(size: 14, weight: .semibold)
    static let captionStrong = Font.subheadline.weight(.medium)
    static let footnote = Font.subheadline
}

// MARK: Fake pages

enum Page: String, CaseIterable, Identifiable, Hashable {
    case activity, requests, logs, policy, nodes, rule, egressGuard
    case ruleSets, modules, scripts, rewrite, dns, service
    var id: String { rawValue }
    var title: String {
        switch self {
        case .activity: "活动"
        case .requests: "请求"
        case .logs: "日志"
        case .policy: "策略"
        case .nodes: "节点"
        case .rule: "规则"
        case .egressGuard: "出口守护"
        case .ruleSets: "规则集"
        case .modules: "模块"
        case .scripts: "脚本"
        case .rewrite: "重写与解密"
        case .dns: "DNS"
        case .service: "代理服务"
        }
    }
    var icon: String {
        switch self {
        case .activity: "gauge.with.needle"
        case .requests: "arrow.up.arrow.down.circle"
        case .logs: "doc.text"
        case .policy: "signpost.right"
        case .nodes: "globe.asia.australia"
        case .rule: "line.3.horizontal.decrease.circle"
        case .egressGuard: "lock.shield"
        case .ruleSets: "tray.2"
        case .modules: "puzzlepiece.extension"
        case .scripts: "chevron.left.forwardslash.chevron.right"
        case .rewrite: "arrow.triangle.swap"
        case .dns: "network"
        case .service: "point.3.filled.connected.trianglepath.dotted"
        }
    }
    static let overview: [Page] = [.activity, .requests, .logs]
    static let proxy: [Page] = [.policy, .nodes, .rule, .egressGuard]
    static let advanced: [Page] = [.ruleSets, .modules, .scripts, .rewrite, .dns, .service]
    static let numbered: [Page] = overview + proxy
}

@Observable final class Nav {
    var selection: Page? = .activity {
        didSet {
            // A page inside the collapsed group is never hidden: jumping there opens the group.
            if let selection, Page.advanced.contains(selection), !advancedExpanded { advancedExpanded = true }
            log("selection -> \(selection?.rawValue ?? "nil")")
        }
    }
    var advancedExpanded = defaults.bool(forKey: "expanded")
    /// A jump from a menu, ⌘K or a link. Expanding and selecting in the same update leaves the
    /// outline view with no selected row (the row does not exist yet when the selection is set).
    func go(_ p: Page) {
        guard Page.advanced.contains(p), !advancedExpanded else { selection = p; return }
        switch jumpMode {
        case .naive: selection = p                      // didSet expands in the same update
        case .async:
            advancedExpanded = true
            DispatchQueue.main.async { self.selection = p }
        case .delay:                                    // after the disclosure animation
            advancedExpanded = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { self.selection = p }
        case .noanim:
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { advancedExpanded = true }
            DispatchQueue.main.async { self.selection = p }
        }
    }
    var systemProxy = false
    var enhanced = true
}

let nav = Nav()

// MARK: App

@main
struct SidebarListApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Window("侧栏实验 – \(tag)", id: "main") {
            MainView().environment(nav)
                .preferredColorScheme(forcedScheme)
        }
        .defaultSize(width: 760, height: 640)
        .commands {
            SidebarCommands()
            CommandMenu("前往") {
                ForEach(Array(Page.numbered.enumerated()), id: \.1) { i, p in
                    Button(p.title) { nav.go(p) }
                        .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")))
                }
                Divider()
                Menu("高级") {
                    ForEach(Page.advanced) { p in
                        if p == .dns {
                            Button(p.title) { nav.go(p) }.keyboardShortcut("d", modifiers: [.command, .option])
                        } else {
                            Button(p.title) { nav.go(p) }
                        }
                    }
                }
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        if let o = defaults.string(forKey: "origin")?.split(separator: ",").compactMap({ Double($0) }), o.count == 2 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { SelfTest.window?.setFrameTopLeftPoint(NSPoint(x: o[0], y: o[1])) }
        }
        if selfTest { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { SelfTest.run() } }
    }
}

struct MainView: View {
    @Environment(Nav.self) private var nav
    @State private var note = ""
    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: DS.sidebarMinWidth, ideal: DS.sidebarWidth, max: DS.sidebarWidth + 40)
        } detail: {
            VStack(alignment: .leading, spacing: 12) {
                Text(nav.selection?.title ?? "（无）").font(.title2.weight(.semibold))
                Text("做法：\(variant.rawValue)  底部：\(bottomMode.rawValue)").font(.callout).foregroundStyle(.secondary)
                TextField("Tab 焦点测试", text: $note).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                Spacer()
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: Sidebar

struct SidebarView: View {
    @Environment(Nav.self) private var nav
    var custom: Bool { variant != .system }

    var body: some View {
        @Bindable var nav = nav
        let list = ScrollViewReader { proxy in List(selection: $nav.selection) {
            if custom {
                Section { rows(Page.overview) } header: { header("概览") }
                Section { rows(Page.proxy) } header: { header("代理") }
                Section(isExpanded: $nav.advancedExpanded) { rows(Page.advanced) } header: { header("高级") }
            } else {
                Section("概览") { systemRows(Page.overview) }
                Section("代理") { systemRows(Page.proxy) }
                Section("高级", isExpanded: $nav.advancedExpanded) { systemRows(Page.advanced) }
            }
        }
        .listStyle(.sidebar)
        .animation(DS.spring, value: nav.selection)
        // A page chosen from a menu, ⌘K or a link may be scrolled out of view: the outline view
        // only takes the selection for a row it has made, so bring the row into view first.
        .onChange(of: nav.selection) { _, new in
            if revealSelection, let new { proxy.scrollTo(new.id) }
        }
        }

        let styled = Group {
            if custom {
                let base = list
                    .environment(\.defaultMinListRowHeight, 0)
                    .scrollContentBackground(.hidden)
                    .background { if variant == .appkit { TableFinder() } }
                if variant == .tint { base.tint(.clear) } else { base }
            } else {
                list
            }
        }
        Group {
            switch bottomMode {
            case .inset:
                styled
                    .safeAreaInset(edge: .top, spacing: 0) { ProfileBlock() }
                    .safeAreaInset(edge: .bottom, spacing: 0) { BottomBlock() }
            case .bar:
                styled
                    .safeAreaBar(edge: .top) { ProfileBlock() }
                    .safeAreaBar(edge: .bottom) { BottomBlock() }
            case .stack:
                VStack(spacing: 0) {
                    ProfileBlock()
                    styled
                    BottomBlock()
                }
            }
        }
        .background { if custom { DS.sidebarWash.ignoresSafeArea() } }
    }

    private func header(_ title: String) -> some View {
        Text(title).font(DS.captionStrong).foregroundStyle(DS.ink3).lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }

    private func systemRows(_ pages: [Page]) -> some View {
        ForEach(pages) { p in Label(p.title, systemImage: p.icon).tag(p) }
    }

    private func rows(_ pages: [Page]) -> some View {
        ForEach(pages) { p in
            SidebarRow(page: p, on: nav.selection == p)
                .tag(p)
                .listRowInsets(EdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4))
                .listRowSeparator(.hidden)
        }
    }
}

struct SidebarRow: View {
    let page: Page
    let on: Bool
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: page.icon)
                .symbolVariant(on && scheme == .dark ? .fill : .none)
                .font(.body)
                .foregroundStyle(on ? DS.accent : DS.ink.opacity(0.72))
                .frame(width: 20, height: 20)
                // The symbol's own name ("Gauge With A Needle") would be read before the page name.
                .accessibilityHidden(axFix)
            Text(page.title).font(on ? DS.navigationSelected : DS.navigation).lineLimit(1)
            Spacer(minLength: 0)
        }
        .foregroundStyle(DS.ink)
        .padding(.leading, 12).padding(.trailing, 8).frame(height: DS.navigationRowHeight)
        .background { if on { SidebarSelection() } }
        .contentShape(Rectangle())
    }
}

/// Sluice's `SidebarSelection`, copied: a soft lift with a short accent marker on its leading edge.
struct SidebarSelection: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.appearsActive) private var active
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous)
        let marker = (inactiveGray && !active) ? AnyShapeStyle(Color.secondary) : AnyShapeStyle(DS.accentGradient)
        if scheme == .dark {
            shape.fill(Color.white.opacity(0.10))
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.18), .white.opacity(0.05)], startPoint: .top, endPoint: .bottom), lineWidth: 0.75))
                .overlay(alignment: .leading) { Capsule().fill(marker).frame(width: 3, height: 16).padding(.leading, 4) }
        } else {
            shape.fill(DS.selectionOnPage)
                .overlay(shape.strokeBorder(DS.hairline, lineWidth: 0.5))
                .overlay(alignment: .leading) { Capsule().fill(marker).frame(width: 3, height: 16).padding(.leading, 4) }
                .shadow(color: .black.opacity(0.06), radius: 3, y: 1)
        }
    }
}

struct ProfileBlock: View {
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "slider.horizontal.3").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(DS.accentGradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text("Default").font(DS.navigationSelected).foregroundStyle(DS.ink)
                HStack(spacing: 4) {
                    Circle().fill(Color.gray).frame(width: 6, height: 6)
                    ViewThatFits(in: .horizontal) {
                        Text("已停止 · 自定义").lineLimit(1).fixedSize()
                        Text("已停止").lineLimit(1)
                    }
                    .font(DS.footnote).foregroundStyle(DS.ink3)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 4)
            Image(systemName: "chevron.up.chevron.down").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink3)
        }
        .padding(.horizontal, 12).frame(height: 40)
        .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 8)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

struct BottomBlock: View {
    @Environment(Nav.self) private var nav
    var body: some View {
        @Bindable var nav = nav
        VStack(alignment: .leading, spacing: 2) {
            Divider().opacity(0.5).padding(.horizontal, 4)
            Text("接管").font(DS.captionStrong).foregroundStyle(DS.ink3)
                .padding(.leading, 12).padding(.top, 8).padding(.bottom, 2)
                .accessibilityAddTraits(.isHeader)
            toggleRow("系统代理", icon: "network", isOn: $nav.systemProxy)
            toggleRow("增强模式", icon: "shield.lefthalf.filled", isOn: $nav.enhanced)
            Divider().opacity(0.5).padding(.horizontal, 4).padding(.vertical, 4)
            Button { log("settings clicked") } label: {
                HStack(spacing: 8) {
                    Image(systemName: "gearshape").font(.body).foregroundStyle(DS.ink.opacity(0.78)).frame(width: 20, height: 20)
                    Text("设置").font(DS.navigation)
                    Spacer(minLength: 0)
                    Text("⌘,").font(DS.footnote).foregroundStyle(DS.ink3)
                }
                .foregroundStyle(DS.ink)
                .padding(.horizontal, 12).frame(height: DS.navigationRowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        // Icons line up with the list rows above (the list insets its rows by 16 + 4).
        .padding(.leading, 20).padding(.trailing, 12).padding(.bottom, 12)
    }

    private func toggleRow(_ title: String, icon: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.body).foregroundStyle(DS.ink.opacity(0.78)).frame(width: 20, height: 20)
            Text(title).font(DS.navigation).foregroundStyle(DS.ink)
            Spacer(minLength: 0)
            Toggle(title, isOn: isOn).toggleStyle(.switch).controlSize(.mini).labelsHidden().tint(DS.accent)
        }
        .padding(.horizontal, 12).frame(height: DS.navigationRowHeight)
    }
}

// MARK: The AppKit route: find the list's table and turn its highlight off

/// Walks the window's view tree for the table behind the sidebar `List`. Uses only public AppKit
/// (`NSTableView.selectionHighlightStyle`), but relies on SwiftUI's private view structure:
/// that the sidebar list is an `NSTableView` (or subclass) under this window.
struct TableFinder: NSViewRepresentable {
    func makeNSView(context: Context) -> FinderView { FinderView() }
    func updateNSView(_ view: FinderView, context: Context) { view.apply() }

    final class FinderView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { self.apply() }
        }
        func apply() {
            guard let root = window?.contentView, let table = SelfTest.findTable(in: root) else { return }
            if table.selectionHighlightStyle != .none {
                log("table \(type(of: table)) style \(table.style.rawValue) highlight \(table.selectionHighlightStyle.rawValue) -> none")
                table.selectionHighlightStyle = .none
            }
        }
    }
}

// MARK: Self test: synthesized keys, screenshots, accessibility tree

enum SelfTest {
    static var window: NSWindow? { NSApp.windows.first { $0.identifier?.rawValue.contains("main") == true || $0.title.hasPrefix("侧栏实验") } }

    static func findTable(in view: NSView) -> NSTableView? {
        if let t = view as? NSTableView { return t }
        for v in view.subviews { if let t = findTable(in: v) { return t } }
        return nil
    }
    static func findSplit(in view: NSView) -> NSSplitView? {
        if let s = view as? NSSplitView { return s }
        for v in view.subviews { if let s = findSplit(in: v) { return s } }
        return nil
    }

    static func key(_ code: UInt16, _ chars: String, _ mods: NSEvent.ModifierFlags = []) {
        guard let w = window else { return }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: w.windowNumber, context: nil, characters: chars,
                                        charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                NSApp.sendEvent(e)
            }
        }
    }
    static let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
    static let up = String(UnicodeScalar(NSUpArrowFunctionKey)!)
    static let left = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
    static let right = String(UnicodeScalar(NSRightArrowFunctionKey)!)

    static func shot(_ name: String) {
        guard let w = window else { return }
        let path = "\(shotsDir)/\(tag)-\(name).png"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l", "\(w.windowNumber)", path]
        try? p.run(); p.waitUntilExit()
        log("shot \(name) status \(p.terminationStatus)")
    }

    static func responder() -> String {
        guard let r = window?.firstResponder else { return "nil" }
        return String(describing: type(of: r))
    }

    static func tableState() -> String {
        guard let root = window?.contentView, let t = findTable(in: root) else { return "no table" }
        return "\(type(of: t)) selectedRow \(t.selectedRow) highlight \(t.selectionHighlightStyle.rawValue) style \(t.style.rawValue) rowView \(t.selectedRow >= 0 ? String(describing: type(of: t.rowView(atRow: t.selectedRow, makeIfNecessary: false) as Any)) : "-")"
    }

    /// The accessibility tree as VoiceOver gets it (NSAccessibility, from the window down).
    static func dumpAX(_ e: Any, depth: Int = 0, into out: inout [String]) {
        guard depth < 14, let el = e as? NSAccessibilityProtocol else { return }
        let obj = e as AnyObject
        let role = (obj.accessibilityRole?() ?? nil)?.rawValue ?? "?"
        let label = (obj.accessibilityLabel?() ?? nil) ?? ""
        let title = (obj.accessibilityTitle?() ?? nil) ?? ""
        let value = (obj.accessibilityValue?() ?? nil).map { "\($0)" } ?? ""
        let selected = (obj.isAccessibilitySelected?() ?? false)
        do {
            out.append(String(repeating: "  ", count: depth) + "\(role) label=\"\(label)\" title=\"\(title)\" value=\"\(value)\"\(selected ? " SELECTED" : "")")
        }
        _ = el
        let kids = (obj.accessibilityChildren?() ?? nil) ?? []
        for k in kids { dumpAX(k, depth: depth + 1, into: &out) }
    }

    static func ax(_ label: String) {
        guard let w = window else { return }
        var out: [String] = []
        dumpAX(w, into: &out)
        if let root = w.contentView, let t = findTable(in: root) { out.append("--- from the table"); dumpAX(t, into: &out) }
        let path = "\(shotsDir)/\(tag)-ax-\(label).txt"
        try? out.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        log("ax \(label): \(out.count) lines")
    }

    static func run() {
        var steps: [(String, () -> Void)] = []
        func step(_ name: String, _ f: @escaping () -> Void) { steps.append((name, f)) }
        step("size") { window?.setContentSize(NSSize(width: 760, height: 640)); window?.center() }
        if onlyJump {
            step("jump") { key(2, "d", [.command, .option]) }
            step("wait") {}
            step("scroll") { if let root = window?.contentView, let t = findTable(in: root) { t.scrollRowToVisible(t.selectedRow >= 0 ? t.selectedRow : 0); log("visible rows \(t.rows(in: t.visibleRect)) of \(t.numberOfRows)") } }
            step("check") { log("jump \(jumpMode.rawValue): selection \(nav.selection?.rawValue ?? "nil") \(tableState())") }
            step("down") { key(125, down); log("down after jump: \(nav.selection?.rawValue ?? "nil")") }
            step("quit") { NSApp.terminate(nil) }
        }
        step("initial") { shot("1-initial"); log("table: \(tableState())") }
        step("focus list") {
            if let root = window?.contentView, let t = findTable(in: root) { window?.makeFirstResponder(t) }
            log("responder \(responder())")
        }
        step("down") { key(125, down); log("after down: \(nav.selection?.rawValue ?? "nil") \(tableState())") }
        step("down") { key(125, down); log("after down: \(nav.selection?.rawValue ?? "nil")") }
        step("down x2") { key(125, down); key(125, down); log("after down x2: \(nav.selection?.rawValue ?? "nil")") }
        step("shot keys") { shot("2-after-arrows"); log("table: \(tableState())") }
        step("up") { key(126, up); log("after up: \(nav.selection?.rawValue ?? "nil")") }
        step("cmd5") { key(23, "5", .command); log("after ⌘5: \(nav.selection?.rawValue ?? "nil")") }
        step("opt-cmd-d") { key(2, "d", [.command, .option]); log("after ⌥⌘D: \(nav.selection?.rawValue ?? "nil") expanded \(nav.advancedExpanded)") }
        step("shot dns") { shot("3-jump-into-collapsed"); log("table: \(tableState())") }
        step("arrows in group") { key(125, down); log("after down: \(nav.selection?.rawValue ?? "nil")") }
        step("ax") { ax("dns-selected") }
        step("tab") {
            key(48, "\t"); log("after tab responder \(responder())")
            if let root = window?.contentView, let t = findTable(in: root) {
                log("table.nextValidKeyView \(t.nextValidKeyView.map { String(describing: type(of: $0)) } ?? "nil") autorecalc \(window?.autorecalculatesKeyViewLoop ?? false)")
            }
        }
        step("selectNextKeyView") { window?.selectNextKeyView(nil); log("after selectNextKeyView responder \(responder())") }
        step("shot tab") { shot("4-after-tab") }
        step("shift-tab") { key(48, "\t", .shift); log("after shift-tab responder \(responder())") }
        step("collapse") {
            nav.selection = .nodes
            withAnimation { nav.advancedExpanded = false }
            log("collapsed; selection \(nav.selection?.rawValue ?? "nil")")
        }
        step("shot collapsed") { shot("5-collapsed") }
        step("inactive") {
            let other = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 200, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
            other.title = "其他窗口"
            other.isReleasedWhenClosed = false
            other.makeKeyAndOrderFront(nil)
            helper = other
            log("main is key: \(window?.isKeyWindow ?? false)")
        }
        step("shot inactive") { shot("6-inactive") }
        step("reactivate") { helper?.close(); window?.makeKeyAndOrderFront(nil) }
        step("narrow") {
            if let root = window?.contentView, let s = findSplit(in: root) { s.setPosition(100, ofDividerAt: 0) }
        }
        step("shot narrow") { shot("7-narrowest"); logWidth() }
        step("wide") {
            if let root = window?.contentView, let s = findSplit(in: root) { s.setPosition(600, ofDividerAt: 0) }
        }
        step("shot wide") { shot("8-widest"); logWidth() }
        step("short window") {
            if let w = window { var f = w.frame; f.size.height = 420; w.setFrame(f, display: true) }
            if let root = window?.contentView, let s = findSplit(in: root) { s.setPosition(212, ofDividerAt: 0) }
            nav.advancedExpanded = true
        }
        step("shot short") { shot("9-short-window-expanded") }
        step("scroll to end") {
            if let root = window?.contentView, let t = findTable(in: root) { t.scrollRowToVisible(t.numberOfRows - 1) }
        }
        step("shot short scrolled") { shot("10-short-window-scrolled") }
        step("quit") { NSApp.terminate(nil) }

        if onlyJump { steps = Array(steps.prefix(6)) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { log("watchdog exit"); exit(0) }
        var i = 0
        func next() {
            guard i < steps.count else { return }
            let (_, f) = steps[i]; i += 1
            f()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { next() }
        }
        next()
    }

    static var helper: NSWindow?

    static func logWidth() {
        guard let root = window?.contentView, let s = findSplit(in: root), let first = s.arrangedSubviews.first else { return }
        log("sidebar width \(first.frame.width)")
    }
}
