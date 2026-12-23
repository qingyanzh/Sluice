import SluiceMenuKit
import AppKit
import Charts
import ServiceManagement
import SwiftUI

/// A search field shaped like the other glass controls.
struct SearchField: View {
    let prompt: String
    @Binding var text: String
    /// Fixed width; nil fills the available width.
    var width: CGFloat? = 240
    var onSubmit: (() -> Void)?
    @State private var focusRequest = 0
    /// The system's search field (no longer a drawn magnifier beside a plain field):
    /// its clear button and Escape are the system's; ⌘F puts the caret in it.
    var body: some View {
        SystemSearchField(prompt: prompt, text: $text, onSubmit: onSubmit, focusRequest: focusRequest)
            .accessibilityLabel(L(prompt))
            .background {
                Button("") { focusRequest += 1 }.keyboardShortcut("f").hidden().accessibilityHidden(true)
            }
            .frame(width: width)
            .frame(maxWidth: width == nil ? .infinity : nil)
    }
}

/// The system's search field (`NSSearchField`): its magnifier, clear button, Escape and focus ring
/// are the system's. In a toolbar item (placed where the page puts it; SwiftUI's `.searchable`
/// always sits at the far right) and in content (`SearchField`).
/// A search field that can hand a click to someone else instead of taking the keyboard (the
/// sidebar's field on a page with nothing to search opens the command palette). Only a click: the
/// window giving it the keyboard on its own must not open anything.
final class ClickReportingSearchField: NSSearchField {
    var onClick: (() -> Void)?
    private var typed = Date.distantPast
    override func textDidChange(_ notification: Notification) { typed = Date(); super.textDidChange(notification) }

    /// The profile was changed with the keyboard still in a search: a switch or a menu does not take
    /// it. ⌘Z undoes what was done last, which is no longer the typing, so the field lets go, unless
    /// people have typed on meanwhile.
    static func yield(in window: NSWindow) {
        guard let editor = window.firstResponder as? NSTextView, let field = editor.delegate as? ClickReportingSearchField,
              Date().timeIntervalSince(field.typed) > 1 else { return }
        window.makeFirstResponder(nil)
    }
    override func mouseDown(with event: NSEvent) {
        if let onClick { onClick() } else { super.mouseDown(with: event) }
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { onClick != nil || super.acceptsFirstMouse(for: event) }
}

struct SystemSearchField: NSViewRepresentable {
    let prompt: String
    @Binding var text: String
    /// Return in the field.
    var onSubmit: (() -> Void)?
    /// A change makes the field the window's first responder (⌘F).
    var focusRequest = 0
    /// A change gives the focus up, leaving the field.
    var blurRequest = 0
    /// The field took the keyboard (a click in it).
    var onBeginEditing: (() -> Void)? = nil
    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = ClickReportingSearchField()
        field.placeholderString = L(prompt)
        // VoiceOver reads a placeholder only while the field is empty.
        field.setAccessibilityLabel(L(prompt))
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        context.coordinator.focus = focusRequest
        context.coordinator.blur = blurRequest
        return field
    }
    func updateNSView(_ field: NSSearchField, context: Context) {
        let coordinator = context.coordinator
        coordinator.text = $text
        coordinator.onSubmit = onSubmit
        coordinator.onBeginEditing = onBeginEditing
        (field as? ClickReportingSearchField)?.onClick = onBeginEditing
        if field.placeholderString != L(prompt) {
            field.placeholderString = L(prompt)
            field.setAccessibilityLabel(L(prompt))
        }
        if field.stringValue != text { field.stringValue = text }
        if coordinator.focus != focusRequest {
            coordinator.focus = focusRequest
            DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        }
        if coordinator.blur != blurRequest {
            coordinator.blur = blurRequest
            DispatchQueue.main.async { if field.currentEditor() != nil { field.window?.makeFirstResponder(nil) } }
        }
    }
    @MainActor final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        var onSubmit: (() -> Void)?
        var onBeginEditing: (() -> Void)?
        var focus = 0
        var blur = 0
        init(text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { text.wrappedValue = field.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)), let onSubmit else { return false }
            onSubmit()
            return true
        }
    }
}
