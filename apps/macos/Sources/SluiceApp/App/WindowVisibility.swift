import AppKit
import SwiftUI

enum MonitoringPolicy {
    static func shouldPoll(state: Core.State) -> Bool {
        state == .starting || state == .running
    }

    static func shouldFollowEvents(state: Core.State, windowVisible: Bool) -> Bool {
        state == .running && windowVisible
    }

    static func maintenanceDue(windowVisible: Bool, tick: Int) -> Bool {
        windowVisible || tick % 10 == 0
    }
}

/// Window ordering/occlusion can change without SwiftUI's onDisappear firing.
struct WindowVisibilityObserver: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> VisibilityView { VisibilityView(changed: changed) }
    func updateNSView(_ nsView: VisibilityView, context: Context) {}

    final class VisibilityView: NSView {
        private let changed: (Bool) -> Void
        private var observers: [NSObjectProtocol] = []

        init(changed: @escaping (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            if let window {
                for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                             NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification] {
                    observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                        let closing = note.name == NSWindow.willCloseNotification
                        MainActor.assumeIsolated {
                            guard closing else { self?.reportVisibility(); return }
                            // SwiftUI then takes the toolbar away; with the keyboard still in it (its
                            // search, a view's button) AppKit lays the window out within that very
                            // layout and stops the app (⌘W in the panel, macOS 27.2).
                            self?.window?.makeFirstResponder(nil)
                            self?.changed(false)
                        }
                    })
                }
            }
            // Don't publish from a representable update.
            DispatchQueue.main.async { [weak self] in self?.reportVisibility() }
        }

        private func reportVisibility() {
            changed(window.map { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) } ?? false)
        }

        isolated deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }
}

/// Keeps the window's frame when one of its split view's columns opens or closes: the sidebar
/// and the inspector take their width from the page beside them. AppKit's default grows the
/// window for an inspector that opens (the test VM's window went from 1180 to 1280 pt on the
/// first page with an inspector), and the sidebar and page moved with it (“侧边栏
/// 还会自己动”). The split view items are SwiftUI's, made as columns first appear, so they are
/// set again on each `generation` (a page change).
struct SplitColumnsKeepWindow: NSViewRepresentable {
    let generation: AnyHashable
    /// Called once a change of the window's size, or of its columns', has settled.
    var resized: () -> Void = {}
    func makeNSView(context: Context) -> NSView { Watcher() }

    /// Applies again once a change of the window's size has settled, which moves the columns too,
    /// or once the columns have moved by themselves.
    final class Watcher: NSView {
        var settled: () -> Void = {}
        private var tokens: [any NSObjectProtocol] = []
        private var changes = 0
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens = []
            guard let window else { return }
            tokens.append(NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.changed() }
            })
            // Any split view's: the window's are made after this view, and more than once.
            tokens.append(NotificationCenter.default.addObserver(forName: NSSplitView.didResizeSubviewsNotification, object: nil, queue: .main) { [weak self] note in
                nonisolated(unsafe) let split = note.object as? NSSplitView // posted on the main thread
                MainActor.assumeIsolated { if let self, let split, split.window === self.window { self.changed() } }
            })
        }
        /// Acts once nothing has changed for a moment: a column that slides open or closed is left alone.
        private func changed() {
            changes += 1
            let now = changes
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, now == changes, let window else { return }
                SplitColumnsKeepWindow.apply(window)
                settled()
            }
        }
        isolated deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
    }
    func updateNSView(_ view: NSView, context: Context) {
        (view as? Watcher)?.settled = resized
        DispatchQueue.main.async { [weak view] in
            guard let window = view?.window else { return }
            Self.apply(window)
            if PerformanceProbe.enabled { Self.dump(window) }
        }
        // Once more after a column has finished opening: until then its item is still collapsed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak view] in
            if let window = view?.window { Self.apply(window) }
        }
    }

    /// The split view controllers under the window's content view (SwiftUI's are not in the
    /// window's view controller tree; each is its split view's delegate).
    static func controllers(in window: NSWindow) -> [NSSplitViewController] {
        var found: [NSSplitViewController] = []
        // The window's split views sit near the top of its tree: no deeper than this, and never
        // inside a page's scroll views (tables with thousands of rows).
        func walk(_ view: NSView, _ depth: Int) {
            if let split = view as? NSSplitView, let controller = split.delegate as? NSSplitViewController,
               !found.contains(where: { $0 === controller }) { found.append(controller) }
            guard depth < 12, !(view is NSScrollView) else { return }
            for child in view.subviews { walk(child, depth + 1) }
        }
        if let content = window.contentView { walk(content.superview ?? content, 0) }
        return found
    }

    /// “840+340”: where a column starts in its split view, and its width.
    private static func place(_ view: NSView, in split: NSSplitView) -> String {
        let frame = view.convert(view.bounds, to: split)
        return "\(Int(frame.minX))+\(Int(frame.width))\(view.isHiddenOrHasHiddenAncestor ? " hidden" : "")\(view.window == nil ? " out" : "")"
    }

    static func dump(_ window: NSWindow) {
        for split in controllers(in: window) {
            let items = split.splitViewItems.map { "\($0.behavior.rawValue)/\($0.collapseBehavior.rawValue)/\($0.isCollapsed)/\(Int($0.minimumThickness))-\(Int($0.maximumThickness))/\(Self.place($0.viewController.view, in: split.splitView))" }
            FileHandle.standardError.write(Data("perf split \(Int(split.splitView.bounds.width)): \(items.joined(separator: ","))\n".utf8))
        }
    }

    static func apply(_ window: NSWindow) {
        for split in controllers(in: window) {
            for item in split.splitViewItems where item.behavior != .default
                && item.collapseBehavior != .preferResizingSiblingsWithFixedSplitView {
                item.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
            }
            keepSidebarWidth(split)
        }
    }

    /// The main window's sidebar has one width (`DS.sidebarWidth`); this helper is the main window's only. AppKit saves the divider under
    /// the split view's autosave name and restores it past the column's limits: a sidebar once
    /// squeezed to 140 pt by a narrow window came back at 140 on every launch, its rows cut to
    /// "Egress Gu…". Not saving it, and setting the divider back where it moved.
    static func keepSidebarWidth(_ split: NSSplitViewController) {
        guard let index = split.splitViewItems.firstIndex(where: { $0.behavior == .sidebar }) else { return }
        let item = split.splitViewItems[index]
        guard !item.isCollapsed else { return }
        // SwiftUI leaves the item at AppKit's defaults (140 pt minimum, no maximum) whatever the
        // column's width says, so the limits are set here.
        if item.minimumThickness != DS.sidebarWidth { item.minimumThickness = DS.sidebarWidth }
        if item.maximumThickness != DS.sidebarWidth { item.maximumThickness = DS.sidebarWidth }
        split.splitView.autosaveName = nil
        if abs(item.viewController.view.frame.width - DS.sidebarWidth) > 0.5 {
            split.splitView.setPosition(DS.sidebarWidth, ofDividerAt: index)
        }
    }

    /// Forgets the main window's saved divider (see `keepSidebarWidth`), before the window is made.
    static func forgetSavedSidebar(_ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: "NSSplitView Subview Frames main, SidebarNavigationSplitView")
    }
}
