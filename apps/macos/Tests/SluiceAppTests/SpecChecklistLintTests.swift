import XCTest

/// The rows of `docs/design-system.md` 6.9 (逐页检查清单) and 7.2 that can be decided from the
/// sources. Each test names the row it keeps; the rest of the checklist needs a person (or the
/// VM) and stays prose. Exceptions are registered, with a reason and an exit, in
/// `apps/macos/Tests/design-token-backlog.md` (counted per file) or in the lists below.
final class SpecChecklistLintTests: XCTestCase {
    /// The source text of each file.
    private func texts() throws -> [(name: String, text: String)] {
        try SpecLint.sources().map { ($0.name, $0.lines.joined(separator: "\n")) }
    }

    /// SwiftUI view types: name → (file, declaration through `var body`, whole body).
    private func viewTypes(_ files: [(name: String, text: String)]) throws -> [String: (file: String, head: Substring, body: Substring)] {
        let declaration = try NSRegularExpression(pattern: #"struct (\w+)\b[^{]*:\s*(?:[\w.]+,\s*)*View\b[^{]*\{"#)
        var types: [String: (String, Substring, Substring)] = [:]
        for (name, text) in files {
            for match in declaration.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text), let symbol = Range(match.range(at: 1), in: text) else { continue }
                let open = text.index(before: range.upperBound)
                let body = SpecLint.braced(text, from: open)
                let head = body.range(of: "var body").map { body[..<$0.lowerBound] } ?? body
                types[String(text[symbol])] = types[String(text[symbol])] ?? (name, head, body)
            }
        }
        return types
    }

    // MARK: 6.9 崩溃

    /// Table rows a `Table` inserts (expanding a group, searching) and menu items are built
    /// outside the window's environment, so a view among them that reads `Core` from it crashes
    /// ("No Observable object of type Core found", policy page 12-11). Followed from every table
    /// column, context menu and `Menu` through the views they build (`TableCellEnvironmentTests`
    /// covers the `…Cell` types by name).
    func testColumnAndMenuContentTakesCoreFromOutside() throws {
        let files = try texts()
        let types = try viewTypes(files)
        let built = try NSRegularExpression(pattern: #"(?<![\w.])([A-Z]\w*)\s*\("#)
        func views(in text: Substring) -> [String] {
            let string = String(text)
            return built.matches(in: string, range: NSRange(string.startIndex..., in: string)).compactMap {
                Range($0.range(at: 1), in: string).map { String(string[$0]) }
            }.filter { types[$0] != nil }
        }
        var found: Set<String> = []
        for (name, text) in files {
            var roots: [Substring] = []
            for marker in [#"(?<![\w.])TableColumn\("#, #"\.contextMenu\("#, #"(?<![\w.])Menu\("#] {
                var search = text.startIndex
                while let hit = text.range(of: marker, options: .regularExpression, range: search..<text.endIndex) {
                    search = hit.upperBound
                    if let closure = SpecLint.trailingClosure(text, afterParenAt: text.index(before: hit.upperBound)) { roots.append(closure) }
                }
            }
            for marker in [#"\.contextMenu\s*\{"#, #"(?<![\w.])Menu\s*\{"#] {
                var search = text.startIndex
                while let hit = text.range(of: marker, options: .regularExpression, range: search..<text.endIndex) {
                    search = hit.upperBound
                    roots.append(SpecLint.braced(text, from: text.index(before: hit.upperBound)))
                }
            }
            for root in roots {
                var queue = views(in: root), seen: Set<String> = []
                while let type = queue.popLast() {
                    guard seen.insert(type).inserted, let view = types[type] else { continue }
                    if view.head.contains("@Environment(Core.self)") { found.insert("\(name): \(type) (\(view.file))") }
                    queue += views(in: view.body)
                }
            }
        }
        XCTAssertEqual(found.sorted(), [], "a view in a table column or a menu takes Core (or what it needs) as a parameter (design-system.md 6.9 崩溃)")
    }

    // MARK: 6.9 弹框

    /// Views that still present more than one `.sheet(item:)`, with when they go.
    private static let severalSheets: [String: String] = [
        // The nodes page and its subscriptions view are being reworked in their own session (12-11);
        // that rework merges each into one enum `.sheet(item:)`.
        "NodesView": "节点页整改合并后收成一个枚举",
        "SubscriptionsView": "节点页整改合并后收成一个枚举",
    ]

    /// One `.sheet(item:)` per view: with several, one sometimes failed to open (policy page).
    /// A view with more than one sheet puts them in one enum (`StructuredConfigEditors.Editing`).
    func testOneSheetItemPerView() throws {
        var found: [String] = [], stale: [String] = []
        for (name, type) in try viewTypes(texts()).sorted(by: { $0.key < $1.key }) {
            let code = type.body.components(separatedBy: "\n").filter { !SpecLint.isComment($0) }.joined(separator: "\n")
            let count = code.components(separatedBy: ".sheet(item:").count - 1
            if count > 1, Self.severalSheets[name] == nil { found.append("\(type.file): \(name) has \(count)") }
            if count <= 1, Self.severalSheets[name] != nil { stale.append(name) }
        }
        XCTAssertEqual(found, [], "merge the sheets into one enum .sheet(item:) (design-system.md 6.9 弹框)")
        XCTAssertEqual(stale, [], "remove these from severalSheets: they have one sheet now")
    }

    // MARK: 6.9 窗口

    /// Windows the system may bring back at launch, and why.
    private static let restored: [String: String] = [
        "\"main\"": "主窗口",
        // Requests, DNS, clients, traffic and the log: a working window people keep open beside the
        // main one, as Activity Monitor's, and expect back after a relaunch.
        "PanelWindow.id": "面板是常开的工作窗口",
    ]

    /// Every other window opens only when asked: the system restored the policy flow window at
    /// every launch (12-11). Each `Window` scene other than the listed ones says
    /// `.restorationBehavior(.disabled)`.
    func testAuxiliaryWindowsAreNotRestored() throws {
        let text = try XCTUnwrap(texts().first { $0.name == "SluiceApp.swift" }?.text)
        let scene = try NSRegularExpression(pattern: #"(?<![\w.])Window\([^,]+, id: ([^)]+)\)"#)
        let matches = scene.matches(in: text, range: NSRange(text.startIndex..., in: text))
        XCTAssertGreaterThanOrEqual(matches.count, 4, "the app's Window scenes were not found")
        var found: [String] = []
        for (index, match) in matches.enumerated() {
            let id = (text as NSString).substring(with: match.range(at: 1))
            let end = index + 1 < matches.count ? matches[index + 1].range.location : (text as NSString).length
            let declaration = (text as NSString).substring(with: NSRange(location: match.range.location, length: end - match.range.location))
            let restores = !declaration.contains(".restorationBehavior(.disabled)")
            if restores != (Self.restored[id] != nil) { found.append(id) }
        }
        XCTAssertEqual(found, [], "auxiliary windows say .restorationBehavior(.disabled); a window that is restored is listed in `restored` (design-system.md 6.9 窗口)")
    }

    // MARK: 6.9 数据

    /// A decision compares facts, not the words shown for them: `worded == L("操作未完成")`
    /// broke as soon as the wording or the language changed. Comparing with a Chinese literal or
    /// with `L(…)` fails unless registered.
    func testDecisionsDoNotCompareDisplayText() throws {
        try SpecLint.assertOnlyRegistered(
            check: "显示文字比较",
            pattern: #"(?:==|!=)\s*(?:L\(\s*)?"[^"]*\p{Han}|(?:(?<![\w.])L\([^)]*\)|"[^"]*\p{Han}[^"]*")\s*(?:==|!=)"#,
            owners: [], why: "compare a fact (a code, a flag), not display text (design-system.md 6.9 数据)")
    }

    // MARK: 6.9 英文

    /// AppKit shows a `String` as it is: a Chinese literal set as a window, menu item or alert
    /// title stays Chinese in the English interface. So does `Text(verbatim: "…")`. These take
    /// `L(…)` (SwiftUI's own `Text("…")`, `Button("…")` look the literal up themselves).
    func testAppKitAndVerbatimTextGoThroughL() throws {
        try SpecLint.assertOnlyRegistered(
            check: "未经 L",
            pattern: #"(?:NSMenuItem\(title: *|\.(?:title|toolTip|messageText|informativeText|placeholderString|prompt|message|label|stringValue) = *|addButton\(withTitle: *|Text\(verbatim: *)"[^"]*\p{Han}"#,
            owners: [], folders: ["SluiceApp", "SluiceMenuBar", "SluiceMenuKit"],
            why: "wrap text people read in L(…) (design-system.md 6.9 英文)")
    }

    // MARK: 6.9 数字

    /// Percentages go through `DisplayFormat.percent`: it floors what remains and rounds up what
    /// is used, says "<1%" and never 0% or 100% too early, and removes the float error that made
    /// 1 − 0.92 read 7% (nodes page). A `%d%%` or an interpolated `Int(x * 100)` does none of it.
    func testPercentagesGoThroughDisplayFormat() throws {
        try SpecLint.assertOnlyRegistered(
            check: "百分比", pattern: #"%(?:d|ld|lld|\.0f)%%|\\\(Int\([^"]*\* *100"#,
            owners: [], folders: ["SluiceApp", "SluiceMenuBar"],
            why: "write percentages with DisplayFormat.percent (design-system.md 6.7, 6.9 数字)")
    }

    // MARK: 7.2 表格页第 2 条

    /// Every column of a `Table` has a `customizationID`, so people choose columns from the
    /// header's menu and the table keeps their choice (7.2 table pages, item 2). Counted per file:
    /// columns without an id are registered until that page is reworked.
    func testTableColumnsCanBeChosen() throws {
        let column = try NSRegularExpression(pattern: #"(?<![\w.])TableColumn\("#)
        var found: [String: [String]] = [:]
        for (name, lines) in try SpecLint.sources() {
            let code = lines.filter { !SpecLint.isComment($0) }.joined(separator: "\n")
            let columns = column.numberOfMatches(in: code, range: NSRange(code.startIndex..., in: code))
            let ids = code.components(separatedBy: ".customizationID(").count - 1
            if columns > ids { found[name] = Array(repeating: name, count: columns - ids) }
        }
        try SpecLint.assertRegistered(check: "列可选", found: found,
                                      why: "give each TableColumn a customizationID (design-system.md 7.2)")
    }
}
