import SluiceMenuKit
import AppKit
import Charts
import ServiceManagement
import SwiftUI

/// The main window's inspector (`.inspector` on the split view's detail column, as Apple places it):
/// the window owns the column and the switch above it; the page on screen gives what it shows.
/// At window level the toolbar gets a section above the column, so the switch sits over the
/// inspector and the page's own items stay over the content.
@Observable @MainActor final class WindowInspector {
    /// Who supplies the content now (a page's name); nil when the page on screen has none.
    private(set) var owner: String?
    private(set) var content: AnyView?
    var isPresented = false
    /// What the switch says in its help.
    private(set) var help = ""
    /// Told when people show or hide the inspector, so the page keeps its choice.
    @ObservationIgnored private var remember: ((Bool) -> Void)?
    /// The window the column is in (`WindowInspectorColumn`).
    @ObservationIgnored fileprivate weak var window: NSWindow?
    @ObservationIgnored private var widthLimit: NSLayoutConstraint?

    /// The page on screen offers an inspector: what it shows, and whether people left it open.
    func attach(_ owner: String, shown: Bool, help: String, remember: @escaping (Bool) -> Void) {
        if self.owner != owner {
            if shown { keepWindowWidth() }
            Self.atOnce { self.owner = owner; isPresented = shown }
            showed[owner] = shown
            setColumnCollapsed(!shown)
        }
        // Unchanged values are not set again: each set tells the window to update.
        if self.help != help { self.help = help }
        self.remember = remember
    }
    /// Whether each page's inspector showed when the page was last on screen.
    @ObservationIgnored private var showed: [String: Bool] = [:]

    /// Called just before the window changes to the page `next` belongs to (nil: a page without
    /// an inspector): the column opens or closes now, beside the page being left. AppKit lays the
    /// whole window out as a column opens or closes; done once the new page was there, that page
    /// was laid out twice, and a switch between a page with an inspector and one without held the
    /// app 8 to 18 % longer (模块 and 节点: 300 ms instead of 246; VM release build). Nothing is drawn in between.
    func prepare(for next: String?) {
        guard let next else {
            if owner != nil { setColumnCollapsed(true) }
            return
        }
        guard owner == nil, showed[next] == true else { return }
        keepWindowWidth()
        setColumnCollapsed(false)
        // A page that turns out to have nothing to inspect now (its last guard was removed).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            if let self, self.owner == nil { self.setColumnCollapsed(true) }
        }
    }
    func show(_ owner: String, _ view: some View) {
        guard self.owner == owner else { return }
        content = AnyView(view)
    }
    func detach(_ owner: String) {
        guard self.owner == owner else { return }
        Self.atOnce { self.owner = nil; content = nil }
        remember = nil
        // On the next turn, and only if no page took the column meanwhile: from one page with an
        // inspector to another it stays open, never closed and opened again.
        DispatchQueue.main.async { [weak self] in
            if let self, self.owner == nil { self.setColumnCollapsed(true) }
        }
    }
    /// The column opened or closed in AppKit at once, before SwiftUI asks for it: SwiftUI's own
    /// request comes animated whatever its transaction says, and the window laid itself out on
    /// every frame of the slide, the largest part of a switch between a page with an inspector
    /// and one without (659 samples, VM release build). Finding the column already where it
    /// should be, SwiftUI has nothing left to animate.
    /// The column as the switch says, after the window changed size: resized while it is still being
    /// laid out (at launch, with traffic already on the page), AppKit folds the column by itself and
    /// tells no one, so the switch said open over nothing until another page was visited (VM 12-21,
    /// 3.0.5 as well).
    func matchColumn() {
        guard owner != nil else { return }
        // Its room comes from the page, as when a page brings it: nothing else holds the window's
        // width since it has no widest.
        if isPresented { keepWindowWidth() }
        setColumnCollapsed(!isPresented)
    }
    private func setColumnCollapsed(_ collapsed: Bool) {
        guard let window else { return }
        for split in SplitColumnsKeepWindow.controllers(in: window) {
            for item in split.splitViewItems where item.behavior == .inspector && item.isCollapsed != collapsed {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    context.allowsImplicitAnimation = false
                    item.isCollapsed = collapsed
                }
            }
        }
    }
    /// A page that comes or goes brings its inspector with it at once; only people's own switch
    /// slides it. Sliding in with a page, the column pushed the whole split view aside and the
    /// sidebar moved up to 25 pt under the pointer and back (12-19, `WindowTourTests`).
    private static func atOnce(_ change: () -> Void) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
    }
    /// A column that comes without an animation takes its room by widening the window, whatever its
    /// `collapseBehavior` says (1180 pt became 1280 on the first page with an inspector;
    /// `perf.sh` checks it). Until it is laid out the content may not grow, so the page gives way.
    private func keepWindowWidth(for seconds: TimeInterval = 0.2) {
        guard widthLimit == nil, let content = window?.contentView, content.bounds.width > 0 else { return }
        let limit = content.widthAnchor.constraint(lessThanOrEqualToConstant: content.bounds.width)
        limit.isActive = true
        widthLimit = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            self?.widthLimit?.isActive = false
            self?.widthLimit = nil
        }
    }
    /// The window moved to another page: an inspector that is not that page's goes with the page
    /// it belonged to (DNS, 模块 and others showed the nodes or policy inspector). The
    /// window decides this, not each page's disappearance, which a kept page never has.
    func keep(only owner: String?) {
        guard let current = self.owner, current != owner else { return }
        detach(current)
    }
    func toggle() { set(!isPresented) }
    func set(_ shown: Bool) {
        if shown { keepWindowWidth(for: 0.6) }
        isPresented = shown; remember?(shown)
        if let owner { showed[owner] = shown }
    }
}

/// The window's inspector: the system's inspector column on the window's split view, so the
/// toolbar gives it a section of its own with its switch alone in it.
/// Attached to the split view, not to the detail column: there its section of the
/// toolbar took the page's items, it widened the window as it opened, and every page switch laid
/// the window out again. The main window and the panel use the same one, filled by the page on
/// screen (`WindowInspector`).
struct WindowInspectorColumn: ViewModifier {
    let inspector: WindowInspector
    /// The width the column first takes (`DS.inspectorWidth`, the panel's `DS.panelInspectorWidth`).
    var idealWidth: CGFloat = DS.inspectorWidth

    static let widthRange: ClosedRange<Double> = 280...460

    func body(content: Content) -> some View {
        content
            .environment(\.windowInspector, inspector)
            .background(HostWindow { inspector.window = $0 })
            .inspector(isPresented: Binding(
                get: { inspector.owner != nil && inspector.isPresented },
                // The system writes here too, on its own, while it lays the column out for another
                // page: taken for people's choice, that closed the inspector for good, and in the
                // panel the column closed and opened without end. Only a drag of its edge is
                // people's; the switch and ⌃⌘I go through `toggle`.
                set: { shown in
                    guard inspector.owner != nil, shown != inspector.isPresented, NSApp.currentEvent?.type == .leftMouseDragged else { return }
                    inspector.set(shown)
                })) {
                column
                    .inspectorColumnWidth(min: Self.widthRange.lowerBound, ideal: Double(idealWidth), max: Self.widthRange.upperBound)
                    .toolbar {
                        // Only over an open inspector: a page with none kept a switch that did
                        // nothing, and a closed one has its switch among the page's items.
                        if inspector.owner != nil, inspector.isPresented {
                            ToolbarSpacer(.flexible)
                            ToolbarItem(placement: .primaryAction) { InspectorSwitchButton(inspector: inspector) }
                        }
                    }
            }
    }

    private var column: some View {
        Group {
            if let content = inspector.content { content } else { Color.clear }
        }
        // The inks of the page beside it.
        .foregroundStyle(DS.ink)
        .labeledContentStyle(InkLabeledContent())
        .themeButtons()
        // The inspector scrolls without a bar, as the pages do (`pageScroll`).
        .pageScroll()
        // The column's width is the column's, never its content's.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The page's own background under the column, its groups drawn as the page's.
        .scrollContentBackground(.hidden)
        .background { InspectorSurface().ignoresSafeArea() }
    }
}

/// Tells which window a view is in.
struct HostWindow: NSViewRepresentable {
    let found: (NSWindow?) -> Void
    final class Reader: NSView {
        var found: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); found?(window) }
    }
    func makeNSView(context: Context) -> Reader { let view = Reader(); view.found = found; return view }
    func updateNSView(_ view: Reader, context: Context) {}
}

struct WindowInspectorKey: EnvironmentKey { static let defaultValue: WindowInspector? = nil }

/// The inspector column's background: the colour the page beside it renders in. The split view's
/// content column is the window background in light mode and a step lighter in dark mode (both
/// sampled in the test VM, macOS 27.2: #FFFFFF and #2F2F2F against #282828 for the plain window
/// background); no system colour drawn in the inspector renders as that step (the window, control
/// and text backgrounds all came out #282828, the inspector's own material #363636), so the step
/// is laid over the window background here. 12-15, user: “右侧边栏背景能否和主窗口的一致”.
struct InspectorSurface: View {
    // The settings pages' light grey: the inspector's groups are white cards on it (`CardFormStyle`).
    var body: some View { DS.formPage }
}

extension EnvironmentValues {
    /// The window's inspector (main window, panel); nil in windows without one.
    var windowInspector: WindowInspector? {
        get { self[WindowInspectorKey.self] }
        set { self[WindowInspectorKey.self] = newValue }
    }
}
