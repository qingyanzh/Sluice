import AppKit
import SwiftUI

/// A script's source: the system's text view with line numbers, its find bar and an undo of its own.
struct ScriptCodeEditor: NSViewRepresentable {
    @Binding var text: String
    var editable = true
    /// The line the last check or run failed at.
    var errorLine: Int?
    /// Goes to a line; asked again by a new count.
    var jump: (line: Int, count: Int)?
    /// Line and column of the insertion point, counted from 1.
    @Binding var place: ScriptPlace
    /// The find bar is open, so Esc is its.
    @Binding var finding: Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = ScriptScrollView()
        let view = SourceTextView(frame: .zero)
        view.setUp(in: scroll)
        view.delegate = context.coordinator
        view.textContainerInset = NSSize(width: 6, height: 8)
        view.setAccessibilityLabel(L("脚本源码"))
        view.string = text
        // Setting the text leaves the insertion point at its end.
        view.setSelectedRange(NSRange(location: 0, length: 0))
        ScriptSyntax.colour(view)
        scroll.verticalRulerView = LineNumberRuler(textView: view)
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        scroll.findBarChanged = { [weak coordinator = context.coordinator] shown in coordinator?.findBar(shown) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView else { return }
        if view.isEditable != editable { view.isEditable = editable }
        if coordinator.known != text {
            // Another source (loaded, reverted, a template): what was undone belongs to the old one.
            coordinator.known = text
            view.string = text
            view.setSelectedRange(NSRange(location: 0, length: 0))
            coordinator.undo.removeAllActions()
            ScriptSyntax.colour(view)
            scroll.verticalRulerView?.needsDisplay = true
        }
        if coordinator.shownError != errorLine {
            coordinator.shownError = errorLine
            Self.mark(errorLine, in: view)
            (scroll.verticalRulerView as? LineNumberRuler)?.errorLine = errorLine
            scroll.verticalRulerView?.needsDisplay = true
        }
        if let jump, coordinator.shownJump != jump.count, !text.isEmpty {
            coordinator.shownJump = jump.count
            if let range = ConfigEditor.Coordinator.range(ofLine: jump.line, in: view.string as NSString) {
                view.setSelectedRange(NSRange(location: range.location, length: 0))
                view.scrollRangeToVisible(range)
                view.window?.makeFirstResponder(view)
            }
        }
    }

    /// Tints the line, and leaves the insertion point where people are typing.
    static func mark(_ line: Int?, in view: NSTextView) {
        guard let layout = view.layoutManager else { return }
        let text = view.string as NSString
        layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: text.length))
        guard let line, let range = ConfigEditor.Coordinator.range(ofLine: line, in: text) else { return }
        layout.addTemporaryAttribute(.backgroundColor, value: NSColor(Verdict.problem.color).withAlphaComponent(0.16), forCharacterRange: range)
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ScriptCodeEditor
        /// The text the view and the model last agreed on.
        var known: String
        var shownError: Int?
        var shownJump = 0
        let undo = UndoManager()
        init(_ parent: ScriptCodeEditor) { self.parent = parent; known = parent.text }

        /// Its own, so ⌘Z here never reaches the profile's (`UndoMenuBridge`).
        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        func textDidChange(_ note: Notification) {
            guard let view = note.object as? NSTextView else { return }
            known = view.string
            parent.text = view.string
            ScriptSyntax.colour(view)
            if shownError != nil { ScriptCodeEditor.mark(shownError, in: view) }
        }
        func textViewDidChangeSelection(_ note: Notification) {
            guard let view = note.object as? NSTextView else { return }
            let place = ScriptPlace(view.string as NSString, at: view.selectedRange().location)
            // Selection also changes while SwiftUI updates the view.
            DispatchQueue.main.async { [self] in if parent.place != place { parent.place = place } }
        }
        func findBar(_ shown: Bool) {
            DispatchQueue.main.async { [self] in if parent.finding != shown { parent.finding = shown } }
        }
        /// Return keeps the line's indent; Tab indents by two spaces.
        func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                view.insertText("\n" + ScriptPlace.indent(view.string as NSString, before: view.selectedRange().location), replacementRange: view.selectedRange())
                return true
            case #selector(NSResponder.insertTab(_:)):
                view.insertText("  ", replacementRange: view.selectedRange())
                return true
            default: return false
            }
        }
    }
}

/// Where the insertion point is.
struct ScriptPlace: Equatable {
    var line = 1
    var column = 1
    init() {}
    init(_ text: NSString, at location: Int) {
        let location = min(location, text.length)
        let start = text.lineRange(for: NSRange(location: location, length: 0)).location
        var before = 0
        text.enumerateSubstrings(in: NSRange(location: 0, length: start), options: [.byLines, .substringNotRequired]) { _, _, _, _ in before += 1 }
        line = before + 1
        column = location - start + 1
    }
    /// The blanks the line at `location` begins with, up to it.
    static func indent(_ text: NSString, before location: Int) -> String {
        let start = text.lineRange(for: NSRange(location: location, length: 0)).location
        return String(text.substring(with: NSRange(location: start, length: location - start)).prefix { $0 == " " || $0 == "\t" })
    }
}

/// Text kept as typed (a script, the profile) with the system's find bar. In it ⌘F, ⌘G and ⇧⌘G are
/// the bar's: the menu's 查找 is the page's search.
final class SourceTextView: NSTextView {
    /// Fills `scroll`, growing downwards, with nothing corrected or replaced while typing.
    func setUp(in scroll: NSScrollView) {
        autoresizingMask = [.width]
        isVerticallyResizable = true
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textContainer?.widthTracksTextView = true
        scroll.documentView = self
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        // The ruler draws its edge past its own bounds, over what is above and below the text.
        scroll.clipsToBounds = true
        isRichText = false
        allowsUndo = true
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        drawsBackground = false
    }

    /// 编辑 → 查找 while such a text has the keyboard; false when none has.
    static func find(in window: NSWindow) -> Bool {
        guard let view = window.firstResponder as? SourceTextView else { return false }
        view.perform(.showFindInterface)
        return true
    }
    private func perform(_ action: NSTextFinder.Action) {
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        performTextFinderAction(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let keys = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        guard window?.firstResponder === self || enclosingScrollView?.isFindBarVisible == true else { return super.performKeyEquivalent(with: event) }
        let action: NSTextFinder.Action? = switch (event.charactersIgnoringModifiers?.lowercased(), keys) {
        case ("f", .command): .showFindInterface
        case ("f", [.command, .option]): .showReplaceInterface
        case ("g", .command): .nextMatch
        case ("g", [.command, .shift]): .previousMatch
        default: nil
        }
        guard let action else { return super.performKeyEquivalent(with: event) }
        perform(action)
        return true
    }
}

private final class ScriptScrollView: NSScrollView {
    var findBarChanged: (Bool) -> Void = { _ in }
    override var isFindBarVisible: Bool { didSet { if isFindBarVisible != oldValue { findBarChanged(isFindBarVisible) } } }
}

/// JavaScript set quietly, as the profile editor sets its text: keywords and Sluice's own objects
/// stand out by weight, strings and comments step back.
@MainActor enum ScriptSyntax {
    /// Longer sources are set plain: matching them on every key would be felt.
    static let limit = 200_000
    static let body = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    static let strong = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)

    enum Token { case quiet, keyword }
    /// Comments and strings first, so nothing inside them reads as a keyword. The pattern is
    /// constant and always compiles.
    private static let pattern = try! NSRegularExpression(pattern: #"(//[^\n]*|/\*[\s\S]*?(?:\*/|\z)|"(?:\\.|[^"\\\n])*"?|'(?:\\.|[^'\\\n])*'?|`(?:\\[\s\S]|[^`\\])*`?)|(\$[A-Za-z]\w*|\b(?:async|await|break|case|catch|class|const|continue|default|delete|do|else|export|extends|false|finally|for|function|if|import|in|instanceof|let|new|null|of|return|static|super|switch|this|throw|true|try|typeof|undefined|var|void|while|yield)\b)"#)

    static func tokens(_ text: String) -> [(range: NSRange, token: Token)] {
        pattern.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map { match in
            (match.range, match.range(at: 1).location != NSNotFound ? .quiet : .keyword)
        }
    }

    static func colour(_ view: NSTextView) {
        guard let storage = view.textStorage else { return }
        storage.beginEditing()
        storage.setAttributes([.font: body, .foregroundColor: NSColor(DS.ink)], range: NSRange(location: 0, length: storage.length))
        if storage.length <= limit {
            for (range, token) in tokens(storage.string) {
                switch token {
                case .quiet: storage.addAttribute(.foregroundColor, value: NSColor(DS.ink2), range: range)
                case .keyword: storage.addAttribute(.font, value: strong, range: range)
                }
            }
        }
        storage.endEditing()
        view.typingAttributes = [.font: body, .foregroundColor: NSColor(DS.ink)]
    }
}
