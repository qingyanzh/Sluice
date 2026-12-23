import AppKit
import SwiftUI

/// A long text to read: the system's text view, so megabytes scroll and select as they should (one
/// SwiftUI `Text` lays all of it out at once). Matches of a search are marked and stepped through.
struct CodeText: NSViewRepresentable {
    let text: String
    var query = ""
    var current = 0
    var matches: Binding<Int> = .constant(0)
    /// Marked at most: a one-letter search of a long body finds as many places as it has lines.
    static let limit = 2_000

    static func ranges(of query: String, in text: String) -> [NSRange] {
        guard !query.isEmpty else { return [] }
        let whole = text as NSString
        var out: [NSRange] = [], from = 0
        while from < whole.length, out.count < limit {
            let found = whole.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: NSRange(location: from, length: whole.length - from))
            guard found.location != NSNotFound, found.length > 0 else { break }
            out.append(found); from = found.location + found.length
        }
        return out
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.clipsToBounds = true
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false; view.isRichText = false; view.drawsBackground = false
        view.textContainerInset = NSSize(width: 8, height: 8)
        view.font = .monospacedSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .regular)
        view.textColor = NSColor(DS.ink)
        view.setAccessibilityLabel(L("正文"))
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        context.coordinator.show(self, in: view)
    }

    @MainActor final class Coordinator {
        private var text: String?
        private var query = ""
        private var current = -1
        private var ranges: [NSRange] = []

        func show(_ parent: CodeText, in view: NSTextView) {
            let changed = text != parent.text
            if changed { text = parent.text; view.string = parent.text }
            if changed || query != parent.query {
                query = parent.query; current = -1
                mark(ranges, nil, in: view)
                ranges = CodeText.ranges(of: query, in: parent.text)
                mark(ranges, NSColor(DS.rowHover), in: view)
                let count = ranges.count, binding = parent.matches
                DispatchQueue.main.async { if binding.wrappedValue != count { binding.wrappedValue = count } }
            }
            guard current != parent.current, ranges.indices.contains(parent.current) else { return }
            if ranges.indices.contains(current) { mark([ranges[current]], NSColor(DS.rowHover), in: view) }
            current = parent.current
            mark([ranges[current]], NSColor(DS.rowSelected), in: view)
            if !query.isEmpty { view.scrollRangeToVisible(ranges[current]) }
        }
        private func mark(_ ranges: [NSRange], _ color: NSColor?, in view: NSTextView) {
            guard let storage = view.textStorage, !ranges.isEmpty else { return }
            storage.beginEditing()
            for range in ranges where NSMaxRange(range) <= storage.length {
                if let color { storage.addAttribute(.backgroundColor, value: color, range: range) } else { storage.removeAttribute(.backgroundColor, range: range) }
            }
            storage.endEditing()
        }
    }
}
