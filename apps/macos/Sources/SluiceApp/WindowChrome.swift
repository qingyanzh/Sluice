import AppKit
import SwiftUI

// The windows' top band (docs/design-system.md 3.2), drawn by the app, not by the system toolbar.
//
// User 12-18: the toolbar's items stood over the inspector (“检查器上面应该只有折叠按钮，其他的应该在
// 主窗口上方”), the search belonged at the top of the sidebar, the sidebar's switch at its right
// edge, and switching pages was slow. Measured the same day (release-like real window, debug
// build): every page switch removed and added the page's toolbar items, and the window's layout
// pass spent about 80 ms of each switch in it, the toolbar's own layout 35–50 ms; even the page kept
// alive (活动) took 250 ms. The system toolbar lays its items out over the whole window, so it
// cannot end the page's items at the inspector's edge either.
//
// So the band is three columns of our own, each the height of the system's unified toolbar
// (`barHeight`, the window buttons centred in it by an empty unified toolbar, `WindowBand`):
// - the sidebar's: the window buttons (the system's) and the sidebar switch at its right edge;
// - the page's (`PageBar`): the title on the left, the page's items ending at the page's right
//   edge, the window's notices after them;
// - the inspector's: its switch alone, at the right.
// A page switch swaps one SwiftUI view for another; the system toolbar never changes.

extension DS {
    /// The height of the window's top band: the system's unified toolbar, whose window buttons
    /// are centred in it (measured 52 pt, macOS 27).
    static let barHeight: CGFloat = 52
    /// The window buttons' width from the window's left edge, which a folded sidebar's band
    /// leaves clear (measured: the zoom button ends at 76 pt).
    static let windowButtonsWidth: CGFloat = 84
}

/// Gives the window the system's unified title band without a single toolbar item: an empty
/// toolbar keeps the window buttons centred in a band as tall as the toolbar's, and the band's
/// content is the app's own. The title is not shown (the page bar shows the page's).
struct WindowBand: NSViewRepresentable {
    /// The empty toolbar's identifier: the window's (`main`, `panel`, `settings`), which the test
    /// VM's timing scripts find the window by.
    var id = "main"
    func makeNSView(context: Context) -> Probe { Probe(id: id) }
    func updateNSView(_ view: Probe, context: Context) { view.apply() }
    final class Probe: NSView {
        let id: String
        init(id: String) { self.id = id; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        private var observation: NSKeyValueObservation?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            // SwiftUI may hand the window a toolbar of its own later (or take ours away).
            observation = window?.observe(\.toolbar, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.apply() }
            }
        }
        func apply() {
            guard let window else { return }
            if window.toolbar == nil {
                let toolbar = NSToolbar(identifier: id)
                toolbar.allowsUserCustomization = false
                toolbar.showsBaselineSeparator = false
                window.toolbar = toolbar
            }
            if window.toolbarStyle != .unified { window.toolbarStyle = .unified }
            if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
            if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
        }
    }
}

/// An empty stretch of a band: drags the window, and a double click zooms it, as the system's
/// title bar does.
struct BandBackground: View {
    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                guard let window = NSApp.keyWindow else { return }
                if UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") == "Minimize" { window.miniaturize(nil) }
                else { window.zoom(nil) }
            })
            .allowsWindowActivationEvents(true)
            .accessibilityHidden(true)
    }
}

/// A control in a band: the system's glass, an icon alone in a circle (a `Label` shows its
/// symbol), the size of the system toolbar's items. Text controls (the takeover switches, a
/// segmented choice) keep their words.
struct BandControls: ViewModifier {
    func body(content: Content) -> some View {
        content
            .environment(\.inBand, true)
            .labelStyle(.iconOnly)
            .buttonStyle(BandButtonStyle())
            .menuStyle(.button)
            .menuIndicator(.hidden)
            // The segmented choices as tall as the band's buttons.
            .controlSize(.large)
    }
}

extension EnvironmentValues {
    /// The control is in a window's band (`BandControls`): a control that is a bare symbol in a
    /// page takes the band's glass there, as its neighbours.
    @Entry var inBand = false
}

/// A symbol-only control: the band's glass in a band, the system's borderless button elsewhere.
struct BandOrBorderless: ViewModifier {
    @Environment(\.inBand) private var inBand
    func body(content: Content) -> some View {
        if inBand { content.buttonStyle(BandButtonStyle()) } else { content.buttonStyle(.borderless) }
    }
}

// MARK: the sidebar switch

/// Whether the window's sidebar shows, and the switch that folds it: one object the sidebar's
/// band and a folded sidebar's page bar both read.
@Observable @MainActor final class SidebarState {
    var visibility: NavigationSplitViewVisibility = .all
    /// The window has a sidebar now (the panel always does since 12-18).
    var available = true
    var folded: Bool { visibility == .detailOnly }
    func toggle() { withAnimation(DS.spring) { visibility = folded ? .all : .detailOnly } }
}

extension EnvironmentValues {
    /// The window's sidebar (main window, panel, settings); nil where there is none.
    @Entry var windowSidebar: SidebarState? = nil
}

/// The switch itself: one glass circle, as every other band control.
struct SidebarSwitchButton: View {
    let sidebar: SidebarState
    var body: some View {
        Button { sidebar.toggle() } label: {
            Label(L(sidebar.folded ? "显示边栏" : "隐藏边栏"), systemImage: "sidebar.left")
        }
        .modifier(BandControls())
        .actionHelp(sidebar.folded ? "显示边栏" : "隐藏边栏", detail: "⌃⌘S")
    }
}

/// The sidebar column's band: the window buttons (the system's) on the left, the switch at the
/// right edge (user 12-18: “任务栏的折叠按钮应该靠右”).
struct SidebarBand: View {
    let sidebar: SidebarState
    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: DS.windowButtonsWidth)
            SidebarSwitchButton(sidebar: sidebar)
        }
        .padding(.trailing, 12)
        .frame(height: DS.barHeight)
        .background(BandBackground())
    }
}

// MARK: the window's search, at the top of the sidebar

/// The search at the top of the sidebar (user 12-18: “把搜索框移动到任务栏最上面”): it searches the
/// page on screen, which says what it searches; on a page with nothing to search it opens the
/// command search (⌘K: pages, groups, nodes, actions). One field for the window, so it never
/// moves as pages change.
@Observable @MainActor final class WindowSearch {
    private(set) var owner: String?
    private(set) var prompt = ""
    /// What the field shows: the page's text.
    private(set) var text = ""
    @ObservationIgnored private var binding: Binding<String>?
    /// Bumped to put the keyboard in the field (⌘F).
    var focusRequest = 0
    var searchesPage: Bool { owner != nil }

    func attach(_ owner: String, prompt: String, text: Binding<String>) {
        if self.owner != owner { self.owner = owner }
        if self.prompt != prompt { self.prompt = prompt }
        binding = text
        if self.text != text.wrappedValue { self.text = text.wrappedValue }
    }
    func detach(_ owner: String) {
        guard self.owner == owner else { return }
        self.owner = nil; prompt = ""; binding = nil; text = ""
    }
    /// Typed in the field: to the page.
    func type(_ value: String) {
        if text != value { text = value }
        binding?.wrappedValue = value
    }
    /// Changed by the page itself (a jump that searches for a host).
    func pageChanged(_ owner: String, _ value: String) {
        guard self.owner == owner, text != value else { return }
        text = value
    }
}

extension EnvironmentValues {
    /// The window's search (main window, panel); nil where there is none.
    @Entry var windowSearch: WindowSearch? = nil
}

/// The field at the top of the sidebar: the system's search field.
struct SidebarSearchField: View {
    let search: WindowSearch
    /// Opens the command search, on a page that has nothing to search.
    var openCommands: (() -> Void)?
    var body: some View {
        Group {
            if search.searchesPage {
                SystemSearchField(prompt: search.prompt, text: Binding(get: { search.text }, set: { search.type($0) }),
                                  focusRequest: search.focusRequest)
                    .id(search.owner)
            } else if let openCommands {
                // The command search in the same field: a click opens ⌘K.
                SystemSearchField(prompt: "搜索页面与操作  ⌘K", text: .constant(""))
                    .allowsHitTesting(false)
                    .overlay { Color.clear.contentShape(Rectangle()).onTapGesture(perform: openCommands) }
                    .actionHelp("搜索与命令", detail: "查找页面、策略组、节点和操作  ⌘K")
            } else {
                Color.clear
            }
        }
        .frame(height: 28)
        .padding(.horizontal, 12).padding(.bottom, 8)
    }
}

/// A page's search, kept by the page and shown in the window's field at the top of the sidebar
/// while the page is on screen. Draws nothing where it is declared (in the page's bar items).
struct PageSearch: View {
    let id: String
    let prompt: String
    let text: Binding<String>
    /// Kept for the call sites; the sidebar's field has one width.
    var full = true
    @Environment(\.windowSearch) private var search
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onAppear { search?.attach(id, prompt: prompt, text: text) }
            .onChange(of: prompt) { search?.attach(id, prompt: prompt, text: text) }
            .onChange(of: text.wrappedValue) { _, value in search?.pageChanged(id, value) }
            .onDisappear { search?.detach(id) }
            .accessibilityHidden(true)
    }
}

// MARK: the page's bar

/// What the page on screen puts in its bar: its title (`PaneHeader`) and its items
/// (`PageToolbar`). Collected from the page by the window's `PageBarHost`.
struct PageBarContent {
    var title: String?
    var items: AnyView?
}

struct PageBarKey: PreferenceKey {
    static let defaultValue = PageBarContent()
    static func reduce(value: inout PageBarContent, nextValue: () -> PageBarContent) {
        let next = nextValue()
        if let title = next.title { value.title = title }
        // Items declared at more than one place of a page (the page's own, a part's) line up
        // in the order they are declared.
        if let items = next.items { value.items = value.items.map { first in AnyView(HStack(spacing: 8) { first; items }) } ?? items }
    }
}

/// The page's own items in its bar (docs/design-system.md 3.2): declared where the page knows
/// them, drawn by the window's `PageBarHost`. Only the page on screen declares any.
struct PageToolbar<Items: View>: ViewModifier {
    let items: Items
    @Environment(\.pageActive) private var active
    func body(content: Content) -> some View {
        content.preference(key: PageBarKey.self, value: PageBarContent(items: active ? AnyView(items) : nil))
    }
}

extension PageToolbar {
    init(@ViewBuilder items: () -> Items) { self.items = items() }
}

/// One item of a page's bar. `gap` is kept for the call sites: every item is its own glass.
struct PageItem<Content: View>: View {
    let id: String
    var gap = true
    let content: Content
    init(_ id: String, gap: Bool = true, @ViewBuilder content: () -> Content) { self.id = id; self.gap = gap; self.content = content() }
    var body: some View { content }
}

/// Side-by-side views of one page (最近/活动, 全部/路由/系统/问题, the outbound mode): the
/// system's segmented control by name when there is room, else one menu.
struct PageChoice<Value: Hashable>: View {
    let id: String
    let title: String
    let options: [(value: Value, name: String)]
    let selection: Binding<Value>
    let expanded: Bool
    var help: String = ""
    var symbol = "line.3.horizontal.decrease"
    var enabled = true

    var body: some View {
        if expanded {
            Picker(LocalizedStringKey(title), selection: selection) { choices }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .disabled(!enabled)
                .actionHelp(title, detail: help)
        } else {
            Menu {
                Picker(LocalizedStringKey(title), selection: selection) { choices }
                    .pickerStyle(.inline).labelsHidden()
            } label: {
                Label(LocalizedStringKey(title), systemImage: symbol)
            }
            .toolbarMenu(indicator: false)
            .disabled(!enabled)
            .actionHelp(title, detail: help)
        }
    }

    @ViewBuilder private var choices: some View {
        ForEach(options.indices, id: \.self) { index in
            Text(LocalizedStringKey(options[index].name)).tag(options[index].value)
        }
    }
}

/// The bar over a page: a folded sidebar's switch, the page's title, its items, the window's
/// notices (and on 活动 the panel and the takeover switches), and the inspector's switch while
/// the inspector is closed. Its right end is the page's: the inspector has a band of its own.
struct PageBar: View {
    let content: PageBarContent
    /// The window's own items after the page's (the notices; the takeover on 活动).
    let window: AnyView?
    let sidebar: SidebarState?
    let inspector: WindowInspector?
    var body: some View {
        HStack(spacing: 8) {
            if let sidebar, sidebar.available, sidebar.folded {
                Color.clear.frame(width: DS.windowButtonsWidth - 8, height: 1)
                SidebarSwitchButton(sidebar: sidebar)
            }
            if let title = content.title {
                Text(L(title)).font(DS.toolbarTitle).foregroundStyle(DS.ink)
                    .lineLimit(1).fixedSize()
                    .padding(.leading, sidebar?.folded == true ? 2 : DS.gutter - 8)
                    .allowsHitTesting(false)
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                content.items
                window
                if let inspector, inspector.owner != nil, !inspector.isPresented {
                    InspectorSwitchButton(inspector: inspector)
                }
            }
            .modifier(BandControls())
            .fixedSize()
        }
        .padding(.leading, 8).padding(.trailing, 12)
        .frame(height: DS.barHeight)
        .background(BandBackground())
    }
}

/// The inspector's switch, in the page's bar while it is closed and alone over it while open.
struct InspectorSwitchButton: View {
    let inspector: WindowInspector
    var body: some View {
        Button { withAnimation(DS.spring) { inspector.toggle() } } label: {
            Label(L(inspector.isPresented ? "隐藏检查器" : "显示检查器"), systemImage: "sidebar.right")
        }
        .modifier(BandControls())
        .actionHelp(inspector.isPresented ? "隐藏检查器" : "显示检查器", detail: inspector.help)
    }
}

/// Puts the page's bar over a page in the window (main window, panel, settings): the room for it
/// at the page's top, the bar drawn from what the page declared (`PageBarKey`). The page's
/// scroll view passes under it with the system's scroll edge, as under a toolbar.
struct PageBarHost: ViewModifier {
    /// The window's items after the page's.
    var window: AnyView? = nil
    /// The window's notices under the bar (`WindowNotices`).
    var notices: AnyView? = nil
    /// The page's name, where the page declares none of its own (`PaneHeader`).
    var title: String? = nil
    @Environment(\.windowSidebar) private var sidebar
    @Environment(\.windowInspector) private var inspector
    func body(content: Content) -> some View {
        content
            .safeAreaBar(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    Color.clear.frame(height: DS.barHeight).allowsHitTesting(false)
                    notices
                }
            }
            .overlayPreferenceValue(PageBarKey.self, alignment: .top) { declared in
                PageBar(content: PageBarContent(title: declared.title ?? title, items: declared.items),
                        window: window, sidebar: sidebar, inspector: inspector)
            }
    }
}

/// The inspector column's band: its switch alone, at the right.
struct InspectorBand: View {
    let inspector: WindowInspector
    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            InspectorSwitchButton(inspector: inspector)
        }
        .padding(.trailing, 12)
        .frame(height: DS.barHeight)
        .background(BandBackground())
    }
}
