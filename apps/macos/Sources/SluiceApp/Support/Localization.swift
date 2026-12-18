import AppKit
import SwiftUI

/// The interface is written in Chinese; the Chinese text is the key into
/// `Localizable.strings`. SwiftUI looks up string literals itself. Text that arrives as a
/// `String` (titles passed to components, menu items, errors) goes through `L`, which also
/// translates strings built from a template such as "已用 %@".
enum Localization {
    /// The language the app was launched in.
    /// An unbundled development build has no localizations and would read as English while
    /// every string stays Chinese; only a bundle that ships English can be English.
    #if DEBUG
    /// A snapshot fixture may render one view in English (`rendering(english:)`); the app never
    /// sets one, so it keeps the language it was launched in. Debug builds only.
    static var isEnglish: Bool { fixtureTable != nil || launchedEnglish }

    /// The English table a test renders with, set only around one fixture.
    nonisolated(unsafe) private static var fixtureTable: Table?

    /// Runs `body` with `L` and `isEnglish` answering in English from `table`, then restores
    /// the language before it. For tests: an XCTest host has no bundle that ships English.
    static func rendering<T>(english table: Table, _ body: () throws -> T) rethrows -> T {
        lock.lock(); let previous = fixtureTable; fixtureTable = table; cache.removeAll(); lock.unlock()
        defer { lock.lock(); fixtureTable = previous; cache.removeAll(); lock.unlock() }
        return try body()
    }

    private static var activeTable: Table { fixtureTable ?? Table(table: table, templates: templates) }
    #else
    static var isEnglish: Bool { launchedEnglish }
    private static var activeTable: Table { Table(table: table, templates: templates) }
    #endif
    private static let launchedEnglish = usesEnglish(in: .main)

    /// Whether the English table has exactly this key (no template or line-by-line fallback):
    /// for text that has a phrase of its own only in some cases.
    static func has(_ key: String) -> Bool {
        guard isEnglish else { return false }
        return activeTable.table[key] != nil
    }

    /// A count with its noun, singular in English for one ("1 node", not "1 nodes"): the key's
    /// "%lld" written as 1 is looked up first ("1 个节点" = "1 node").
    static func count(_ key: String, _ n: Int) -> String {
        if n == 1 {
            let one = key.replacingOccurrences(of: "%lld", with: "1")
            let text = L(one)
            if text != one { return text }
        }
        return String(format: L(key), n)
    }

    /// English text that starts a line starts with a capital ("subscription “A”…" as a title).
    static func sentence(_ text: String) -> String {
        guard isEnglish, let first = text.first, first.isLowercase else { return text }
        return first.uppercased() + text.dropFirst()
    }

    /// A key the English table always has. Whether the bundle's table is loaded is whether
    /// looking it up finds an entry: a missing key comes back as the `value` given for it, a
    /// marker no table holds, so nothing compares the interface's words.
    private static let probe = "系统代理"
    private static let missing = "\u{2063}sluice-missing-translation"

    static func usesEnglish(in bundle: Bundle) -> Bool {
        bundle.localizations.contains { $0.hasPrefix("en") }
            && bundle.preferredLocalizations.first?.hasPrefix("en") == true
            // An XCTest host has English metadata without the app's translations.
            // Derived labels must use the same language as the page's actual strings.
            && bundle.localizedString(forKey: probe, value: missing, table: "Localizable") != missing
    }

    private static let table: [String: String] = {
        guard launchedEnglish, let url = Bundle.main.url(forResource: "Localizable", withExtension: "strings"),
              let dictionary = NSDictionary(contentsOf: url) as? [String: String] else { return [:] }
        return Table.expanded(dictionary)
    }()

    private static let templates = Table.templates(of: table)

    /// The English table and its placeholder templates, apart from the bundle so tests can
    /// translate with a table of their own (`Table(…).lookup`).
    struct Table {
        let table: [String: String]
        let templates: [(regex: NSRegularExpression, value: String, weight: Int, key: String)]

        init(_ dictionary: [String: String]) {
            table = Self.expanded(dictionary)
            templates = Self.templates(of: table)
        }

        fileprivate init(table: [String: String], templates: [(regex: NSRegularExpression, value: String, weight: Int, key: String)]) {
            self.table = table; self.templates = templates
        }

        /// Multi-line messages also translate line by line, so each line is a key of its own.
        static func expanded(_ source: [String: String]) -> [String: String] {
            var dictionary = source
            for (key, value) in source where key.contains("\n") {
                let keys = key.components(separatedBy: "\n"), values = value.components(separatedBy: "\n")
                guard keys.count == values.count else { continue }
                for (k, v) in zip(keys, values) where !k.isEmpty && dictionary[k] == nil { dictionary[k] = v }
            }
            return dictionary
        }

        /// Keys with placeholders, as regular expressions that capture each placeholder.
        static func templates(of table: [String: String]) -> [(regex: NSRegularExpression, value: String, weight: Int, key: String)] {
            let specifier = try! NSRegularExpression(pattern: "%(?:@|lld|ld|d|u|llu|f|\\.\\d+f)")
            return table.compactMap { key, value in
                // A template needs real words around its placeholders; "%@：%@" alone would
                // swallow every sentence with a colon.
                guard key.contains("%"), key.unicodeScalars.contains(where: isIdeograph) else { return nil }
                let range = NSRange(key.startIndex..., in: key)
                var pattern = "^"
                var last = key.startIndex
                for match in specifier.matches(in: key, range: range) {
                    let r = Range(match.range, in: key)!
                    pattern += NSRegularExpression.escapedPattern(for: String(key[last..<r.lowerBound]).replacingOccurrences(of: "%%", with: "%"))
                    pattern += "(.+?)"
                    last = r.upperBound
                }
                pattern += NSRegularExpression.escapedPattern(for: String(key[last...]).replacingOccurrences(of: "%%", with: "%")) + "$"
                guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return nil }
                let fixed = specifier.stringByReplacingMatches(in: key, range: range, withTemplate: "").count
                return (regex, value, fixed, key)
            }
            // The template with the most fixed text wins; ties by key, so the choice does not
            // change from launch to launch with the dictionary's order.
            .sorted { $0.weight != $1.weight ? $0.weight > $1.weight : $0.key < $1.key }
        }

        func lookup(_ text: String) -> String {
            if let exact = table[text] { return exact }
            // Multi-line messages: translate line by line.
            if text.contains("\n") {
                return text.split(separator: "\n", omittingEmptySubsequences: false).map { lookup(String($0)) }.joined(separator: "\n")
            }
            // Labels joined with " · " (kind · hint · usage): each part, when every part has its
            // English. Otherwise a template for the whole text comes first: “覆盖 %lld 个应用 ·
            // %lld 个域名” is one key, and translating only some parts left half the line Chinese.
            var partly: String?
            if text.contains(" · ") {
                let parts = text.components(separatedBy: " · ")
                let translated = parts.map { lookup($0) }
                if translated != parts {
                    let joined = translated.joined(separator: " · ")
                    if !joined.unicodeScalars.contains(where: isChinese) { return joined }
                    partly = joined
                }
            }
            let range = NSRange(text.startIndex..., in: text)
            for (regex, value, _, key) in templates {
                // After a partial split only a template of the whole line (one with “ · ” itself)
                // may take it: “香港 01 · 3 个节点” keeps its parts, “%@ 个节点” must not swallow it.
                if partly != nil, !key.contains(" · ") { continue }
                guard let match = regex.firstMatch(in: text, range: range) else { continue }
                var parts: [String] = []
                for i in 1..<match.numberOfRanges {
                    parts.append(Range(match.range(at: i), in: text).map { translateInner(String(text[$0])) } ?? "")
                }
                return fill(value, with: parts)
            }
            return partly ?? text
        }

        /// A captured placeholder may itself be translatable text (a status, a unit).
        private func translateInner(_ text: String) -> String {
            guard text.unicodeScalars.contains(where: isChinese) else { return text }
            return lookup(text)
        }
    }

    nonisolated(unsafe) private static var cache: [String: String] = [:]
    private static let lock = NSLock()

    static func isIdeograph(_ scalar: Unicode.Scalar) -> Bool { (0x4E00...0x9FFF).contains(scalar.value) }
    static func isChinese(_ scalar: Unicode.Scalar) -> Bool { (0x4E00...0x9FFF).contains(scalar.value) || (0x3000...0x303F).contains(scalar.value) || (0xFF00...0xFFEF).contains(scalar.value) }

    static func translate(_ text: String) -> String {
        guard isEnglish, !text.isEmpty, text.unicodeScalars.contains(where: isChinese) else { return text }
        lock.lock(); defer { lock.unlock() }
        if let hit = cache[text] { return hit }
        let result = lookup(text)
        if cache.count > 4000 { cache.removeAll() }
        cache[text] = result
        return result
    }

    private static func lookup(_ text: String) -> String { activeTable.lookup(text) }

    fileprivate static func fill(_ value: String, with parts: [String]) -> String {
        // `%@`, `%lld`… in order, or positional `%2$@`, `%1$lld` (translations often reorder).
        let specifier = try! NSRegularExpression(pattern: "%(?:(\\d+)\\$)?(?:@|lld|ld|d|u|llu|f|\\.\\d+f)")
        var result = ""
        var last = value.startIndex
        var index = 0
        for match in specifier.matches(in: value, range: NSRange(value.startIndex..., in: value)) {
            let r = Range(match.range, in: value)!
            result += value[last..<r.lowerBound]
            var slot = index
            if let position = Range(match.range(at: 1), in: value).flatMap({ Int(value[$0]) }) { slot = position - 1 } else { index += 1 }
            result += parts.indices.contains(slot) ? parts[slot] : ""
            last = r.upperBound
        }
        result += value[last...]
        return result.replacingOccurrences(of: "%%", with: "%")
    }
}

/// Translates interface text that is not a string literal.
func L(_ text: String) -> String { Localization.translate(text) }

extension View {
    /// Typesets in the interface's own language. SwiftUI otherwise makes every line taller when
    /// the user's preferred languages include a tall script (Thai, Hindi, Arabic, Vietnamese),
    /// even for Latin and Chinese text, and fixed-size surfaces such as the desktop cards overflow.
    @ViewBuilder func appTypesetting() -> some View {
        typesettingLanguage(Locale.Language(identifier: Localization.isEnglish ? "en" : "zh-Hans"))
    }
}

// String-valued titles go through `L`; literals keep SwiftUI's own lookup.
extension Text {
    init(_ content: String) { self.init(verbatim: L(content)) }
}
extension Button where Label == Text {
    init(_ title: String, action: @escaping () -> Void) { self.init(action: action) { Text(verbatim: L(title)) } }
    init(_ title: String, role: ButtonRole?, action: @escaping () -> Void) { self.init(role: role, action: action) { Text(verbatim: L(title)) } }
}
extension SwiftUI.Label where Title == Text, Icon == Image {
    init(_ title: String, systemImage: String) { self.init { Text(verbatim: L(title)) } icon: { Image(systemName: systemImage) } }
}
extension Toggle where Label == Text {
    init(_ title: String, isOn: Binding<Bool>) { self.init(isOn: isOn) { Text(verbatim: L(title)) } }
}

/// The language the user picked; applied at the next launch through AppleLanguages.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system, chinese, english
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: L("跟随系统")
        case .chinese: "简体中文"
        case .english: "English"
        }
    }
    static var current: AppLanguage {
        let stored = UserDefaults.standard.array(forKey: "AppleLanguages") as? [String]
        guard UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?["AppleLanguages"] != nil,
              let first = stored?.first else { return .system }
        return first.hasPrefix("en") ? .english : .chinese
    }
    /// Stores the choice and relaunches the app so every view and menu picks it up.
    @MainActor func apply() {
        switch self {
        case .system: UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        case .chinese: UserDefaults.standard.set(["zh-Hans"], forKey: "AppleLanguages")
        case .english: UserDefaults.standard.set(["en"], forKey: "AppleLanguages")
        }
        UserDefaults.standard.synchronize()
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.6; /usr/bin/open \"$0\"", path]
        try? task.run()
        NSApp.terminate(nil)
    }
}
