import AppKit
import SwiftUI

extension View {
    /// A sheet has an initial size and lower bounds, while its content and native
    /// window remain free to grow. Updating a form must not reset a user's size.
    @ViewBuilder func resizableSheet(width: CGFloat, minWidth: CGFloat? = nil,
                        minHeight: CGFloat = 280, idealHeight: CGFloat = 440) -> some View {
        // Sheets and popovers scroll without a scroll bar column (it is thick with a mouse
        // attached): the content is short and the window's edge already frames it.
        let content = frame(minWidth: minWidth ?? min(width, 480), idealWidth: width, maxWidth: .infinity,
              minHeight: minHeight, idealHeight: idealHeight, maxHeight: .infinity, alignment: .topLeading)
            .scrollIndicators(.hidden)
        Group {
            if #available(macOS 15.0, *) { content.presentationSizing(.fitted) }
            else { content }
        }
        .background(SheetResizeObserver(minimum: NSSize(width: minWidth ?? min(width, 480), height: minHeight)))
    }
}

extension View {
    /// A form sheet that is exactly as tall as its fields and buttons: no empty band under the
    /// footer. Width stays resizable.
    @ViewBuilder func fittedSheet(width: CGFloat) -> some View {
        let content = frame(minWidth: min(width, 480), idealWidth: width, maxWidth: .infinity, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
            .scrollIndicators(.hidden)
        if #available(macOS 15.0, *) { content.presentationSizing(.fitted) } else { content }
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
