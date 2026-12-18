import AppKit
import SwiftUI

extension View {
    /// A sheet has an initial size and lower bounds, while its content and native
    /// window remain free to grow. Updating a form must not reset a user's size.
    ///
    /// The sheet owns its margin (`DS.sheetInset`) so every dialog has the same edges; callers
    /// never pad their root. A dialog that lays out its own fixed header and footer around a
    /// scrolling area passes `inset: false` and uses `DS.sheetInset` for those edges itself.
    @ViewBuilder func resizableSheet(width: CGFloat, minWidth: CGFloat? = nil,
                        minHeight: CGFloat = 280, idealHeight: CGFloat = 440, inset: Bool = true) -> some View {
        let content = padding(inset ? DS.sheetInset : 0).frame(minWidth: minWidth ?? min(width, 480), idealWidth: width, maxWidth: .infinity,
              minHeight: minHeight, idealHeight: idealHeight, maxHeight: .infinity, alignment: .topLeading)
            .background(DS.sheet).environment(\.onCard, true).environment(\.onFormCard, true).textFieldStyle(FormCardFieldStyle())
        Group {
            content.presentationSizing(.fitted)
        }
        .background(SheetResizeObserver(minimum: NSSize(width: minWidth ?? min(width, 480), height: minHeight)))
    }
}

extension View {
    /// A form sheet that is exactly as tall as its fields and buttons: no empty band under the
    /// footer. Width stays resizable.
    ///
    /// The sheet window is sized once when it opens; content that grows afterwards (a check that
    /// finishes, a summary that appears, a choice that reveals more fields) used to overflow both
    /// ends until an edge was dragged. The window now follows the content's height.
    ///
    /// Like `resizableSheet`, the sheet supplies the `DS.sheetInset` margin.
    @ViewBuilder func fittedSheet(width: CGFloat) -> some View {
        FittedSheet(width: width) { self.padding(DS.sheetInset) }
    }
}

private struct FittedSheet<Content: View>: View {
    let width: CGFloat
    @ViewBuilder let content: Content
    @State private var height: CGFloat = 0
    @State private var maximumHeight = max(1, (NSScreen.main?.visibleFrame.height ?? 900) - 40)

    var body: some View {
        let sized = ScrollView(.vertical) {
            content.frame(minWidth: min(width, 480), idealWidth: width, maxWidth: .infinity, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
            .frame(minWidth: min(width, 480), idealWidth: width, maxWidth: .infinity)
            .frame(height: height > 0 ? min(height, maximumHeight) : nil)
            .background(DS.sheet).environment(\.onCard, true).environment(\.onFormCard, true).textFieldStyle(FormCardFieldStyle())
            .background(SheetHeightFollower(height: height) { limit in
                if abs(maximumHeight - limit) > 0.5 { maximumHeight = limit }
            })
        sized.presentationSizing(.fitted)
    }
}

/// Keeps a sheet window as tall as its content (`FittedSheet`), up to the screen's height.
private struct SheetHeightFollower: NSViewRepresentable {
    let height: CGFloat
    let limitChanged: (CGFloat) -> Void
    func makeNSView(context: Context) -> FollowerView { FollowerView() }
    func updateNSView(_ view: FollowerView, context: Context) { view.limitChanged = limitChanged; view.follow(height) }

    final class FollowerView: NSView {
        var limitChanged: ((CGFloat) -> Void)?
        private var screenObserver: NSObjectProtocol?
        private var wanted: CGFloat = 0
        func follow(_ height: CGFloat) {
            guard height > 0, abs(height - wanted) > 0.5 else { return }
            wanted = height
            // After this layout pass: resizing a window from inside its own update loops.
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
            screenObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.apply() } }
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }
        isolated deinit { if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) } }
        private func apply() {
            guard let window, wanted > 0 else { return }
            let limit = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? wanted
            let available = max(1, limit - 40)
            limitChanged?(available)
            let target = min(wanted, available)
            let current = window.contentLayoutRect.height
            guard abs(current - target) > 0.5 else { return }
            window.setContentSize(NSSize(width: window.contentLayoutRect.width, height: target))
        }
    }
}

struct SheetResizeObserver: NSViewRepresentable {
    let minimum: NSSize
    func makeNSView(context: Context) -> ResizeView { ResizeView(minimum: minimum) }
    func updateNSView(_ view: ResizeView, context: Context) { view.minimum = minimum; view.scheduleConfiguration() }

    final class ResizeView: NSView {
        private var scheduled = false
        var minimum: NSSize
        init(minimum: NSSize) { self.minimum = minimum; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); scheduleConfiguration() }
        func scheduleConfiguration() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                scheduled = false
                guard let window else { return }
                Self.configure(window, minimum: minimum)
            }
        }
        static func configure(_ window: NSWindow, minimum: NSSize) {
            if !window.styleMask.contains(.resizable) { window.styleMask.insert(.resizable) }
            if window.contentMinSize != minimum { window.contentMinSize = minimum }
            let maximum = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            if window.contentMaxSize != maximum { window.contentMaxSize = maximum }
        }
    }
}
