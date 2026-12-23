import XCTest

/// The interface rules that can be decided from the sources. Each test names the row it keeps; the rest of the checklist needs a person (or the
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

    /// A sheet closes once its save is done, and what was typed during the save goes with it: a
    /// sheet that cannot be closed while it saves cannot be typed in either. (The script editor
    /// stays open and keeps such edits, `ScriptEditorModel.save`.)
    func testSheetsAreNotEditableWhileTheySave() throws {
        let flag = try NSRegularExpression(pattern: #"interactiveDismissDisabled\((\w+)\)"#)
        var found: [String] = []
        for (name, type) in try viewTypes(texts()) {
            let body = String(type.body)
            for match in flag.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
                let busy = String(body[Range(match.range(at: 1), in: body)!])
                if !body.contains(".disabled(\(busy))") { found.append("\(name): \(busy)") }
            }
        }
        XCTAssertEqual(found, [], "add .disabled(…) for the time of the save")
    }

    // MARK: 6.9 崩溃

    /// Table rows a `Table` inserts (expanding a group, searching) and menu items are built
    /// outside the window's environment, so a view among them that reads `Core` from it crashes
    /// ("No Observable object of type Core found", policy page). Followed from every table
    /// column, context menu (its trailing closures and the `menu:` / `menuItems:` arguments) and
    /// `Menu`, through the view types they build and the `func …-> some View` / `var …: some View`
    /// members of the same file they call (`TableCellEnvironmentTests` covers `…Cell` by name).
    ///
    /// Not followed (a person checks these on the page): a member defined in another file (an
    /// extension elsewhere), a view handed in as a value (`AnyView`, a closure parameter), and
    /// `@Environment` reads of other observable types.
    func testColumnAndMenuContentTakesCoreFromOutside() throws {
        let files = try texts()
        let types = try viewTypes(files)
        // View-building members per file: `func name(…) -> some View {` and `var name: some View {`.
        let member = try NSRegularExpression(pattern: #"(?:func (\w+)\b[^{\n]*->\s*some View|var (\w+)\s*:\s*some View)\s*\{"#)
        var members: [String: [String: Substring]] = [:]
        for (name, text) in files {
            for match in member.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text),
                      let symbol = Range(match.range(at: match.range(at: 1).location != NSNotFound ? 1 : 2), in: text) else { continue }
                // `body` is each view type's own, followed through the type.
                guard text[symbol] != "body" else { continue }
                members[name, default: [:]][String(text[symbol])] = SpecLint.braced(text, from: text.index(before: range.upperBound))
            }
        }
        let typeUse = try NSRegularExpression(pattern: #"(?<![\w.])([A-Z]\w*)\s*\("#)
        let memberUse = try NSRegularExpression(pattern: #"(?<![\w.])(?:self\.)?([a-z]\w*)\b"#)
        /// What a piece of code builds: view types anywhere, members of its own file.
        func built(in text: Substring, file: String) -> [(key: String, file: String, body: Substring, reads: Bool)] {
            let string = String(text)
            let range = NSRange(string.startIndex..., in: string)
            var out: [(String, String, Substring, Bool)] = []
            for match in typeUse.matches(in: string, range: range) {
                guard let r = Range(match.range(at: 1), in: string), let view = types[String(string[r])] else { continue }
                out.append((String(string[r]), view.file, view.body, view.head.contains("@Environment(Core.self)")))
            }
            for match in memberUse.matches(in: string, range: range) {
                guard let r = Range(match.range(at: 1), in: string), let body = members[file]?[String(string[r])] else { continue }
                out.append(("\(file).\(string[r])", file, body, false))
            }
            return out
        }
        /// A call's argument list and the closures written after it (`{ … } menu: { … }`).
        func call(_ text: String, paren: String.Index) -> Substring? {
            var depth = 0, index = paren
            while index < text.endIndex {
                if text[index] == "(" { depth += 1 } else if text[index] == ")" { depth -= 1; if depth == 0 { break } }
                index = text.index(after: index)
            }
            guard index < text.endIndex else { return nil }
            var end = text.index(after: index)
            // Trailing closures, the first bare, later ones labelled.
            while let open = text[end...].firstIndex(where: { !$0.isWhitespace }), text[open] == "{"
                    || text[open...].range(of: #"^\w+:\s*\{"#, options: .regularExpression) != nil {
                let brace = text[open...].firstIndex(of: "{")!
                end = SpecLint.braced(text, from: brace).endIndex
            }
            return text[paren..<end]
        }
        var found: Set<String> = []
        for (name, text) in files {
            var roots: [Substring] = []
            for marker in [#"(?<![\w.])TableColumn\("#, #"\.contextMenu\("#, #"(?<![\w.])Menu\("#] {
                var search = text.startIndex
                while let hit = text.range(of: marker, options: .regularExpression, range: search..<text.endIndex) {
                    search = hit.upperBound
                    if let whole = call(text, paren: text.index(before: hit.upperBound)) { roots.append(whole) }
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
                var queue = built(in: root, file: name), seen: Set<String> = []
                while let next = queue.popLast() {
                    guard seen.insert(next.key).inserted else { continue }
                    if next.reads { found.insert("\(name): \(next.key) (\(next.file))") }
                    queue += built(in: next.body, file: next.file)
                }
            }
        }
        XCTAssertEqual(found.sorted(), [], "a view in a table column or a menu takes Core (or what it needs) as a parameter")
    }

    // MARK: 6.9 弹框

    /// Views that still present more than one `.sheet(item:)`, with when they go.
    private static let severalSheets: [String: String] = [
        // The subscriptions view (a source on the nodes page) still has four; the nodes page
        // itself has one since its rework.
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
        XCTAssertEqual(found, [], "merge the sheets into one enum .sheet(item:)")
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
    /// every launch. Each `Window`, `WindowGroup` or `UtilityWindow` scene in the app,
    /// other than the listed ones, says `.restorationBehavior(.disabled)`; a scene without an id
    /// is keyed by its title. (`Settings` scenes are not restored by the system.)
    func testAuxiliaryWindowsAreNotRestored() throws {
        let scene = try NSRegularExpression(pattern: #"(?<![\w.])(?:Window|WindowGroup|UtilityWindow)\((?:[^()\n]|\([^()\n]*\))*\)\s*\{"#)
        let idPattern = try NSRegularExpression(pattern: #"id: ([^,)]+(?:\.\w+)?)"#)
        var scenes = 0
        var found: [String] = []
        for (name, text) in try texts() where text.contains("some Scene") {
            let ns = text as NSString
            let matches = scene.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for (index, match) in matches.enumerated() {
                scenes += 1
                let head = ns.substring(with: match.range)
                let id = idPattern.firstMatch(in: head, range: NSRange(location: 0, length: (head as NSString).length))
                    .map { (head as NSString).substring(with: $0.range(at: 1)) } ?? head
                let end = index + 1 < matches.count ? matches[index + 1].range.location : ns.length
                let declaration = ns.substring(with: NSRange(location: match.range.location, length: end - match.range.location))
                let restores = !declaration.contains(".restorationBehavior(.disabled)")
                if restores != (Self.restored[id] != nil) { found.append("\(name): \(id)") }
            }
        }
        XCTAssertGreaterThanOrEqual(scenes, 4, "the app's window scenes were not found")
        XCTAssertEqual(found, [], "auxiliary windows say .restorationBehavior(.disabled); a window that is restored is listed in `restored`")
    }

    // MARK: 6.9 数据

    /// A decision compares facts, not the words shown for them: `worded == L("操作未完成")`
    /// broke as soon as the wording or the language changed. Comparing with a Chinese literal or
    /// with `L(…)` fails unless registered.
    func testDecisionsDoNotCompareDisplayText() throws {
        try SpecLint.assertOnlyRegistered(
            check: "显示文字比较",
            pattern: #"(?:==|!=)\s*(?:L\(\s*)?"[^"]*\p{Han}|(?:(?<![\w.])L\([^)]*\)|"[^"]*\p{Han}[^"]*")\s*(?:==|!=)"#,
            owners: [], why: "compare a fact (a code, a flag), not display text")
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
            why: "wrap text people read in L(…)")
    }

    // MARK: 6.9 数字

    /// Percentages go through `DisplayFormat.percent`: it floors what remains and rounds up what
    /// is used, says "<1%" and never 0% or 100% too early, and removes the float error that made
    /// 1 − 0.92 read 7% (nodes page). Caught: a `%d%%` / `%.1f%%` / `%@%%` format and any scaling
    /// by 100 (`x * 100`, `100 * x`, interpolated or not). A value scaled for a control that takes
    /// 0–100 (`QuotaBar`) is registered with that reason.
    func testPercentagesGoThroughDisplayFormat() throws {
        try SpecLint.assertOnlyRegistered(
            check: "百分比", pattern: #"%(?:d|ld|lld|@|\.\d+f|f)%%|\* *100(?![\d.])|(?<![\w.])100(?:\.0)? *\*"#,
            owners: [], folders: ["SluiceApp", "SluiceMenuBar"],
            why: "write percentages with DisplayFormat.percent")
    }

    // MARK: 7.2 表格页第 2 条

    /// Every column of a `Table` has a `customizationID`, so people choose columns from the
    /// header's menu and the table keeps their choice. Checked column by
    /// column: each `TableColumn(…)` with its closure and the modifiers chained after it, up to
    /// the next column. Columns still without one are registered per file until the page is
    /// reworked.
    func testTableColumnsCanBeChosen() throws {
        var found: [String: [String]] = [:]
        for (name, lines) in try SpecLint.sources() {
            let code = lines.map { SpecLint.isComment($0) ? "" : $0 }
            for (number, line) in code.enumerated() where line.range(of: #"(?<![\w.])TableColumn\("#, options: .regularExpression) != nil {
                // The column's statement: until the next column, the rows, or a closing brace
                // indented less than the column (the end of the builder).
                let indent = line.prefix { $0 == " " }.count
                var end = number + 1
                while end < code.count {
                    let next = code[end], trimmed = next.trimmingCharacters(in: .whitespaces)
                    if next.range(of: #"(?<![\w.])TableColumn\("#, options: .regularExpression) != nil || next.contains("} rows:")
                        || (trimmed.hasPrefix("}") && next.prefix { $0 == " " }.count < indent) { break }
                    end += 1
                }
                let statement = code[number..<min(end, code.count)].joined(separator: "\n")
                if !statement.contains(".customizationID(") { found[name, default: []].append("\(name):\(number + 1)") }
            }
        }
        try SpecLint.assertRegistered(check: "列可选", found: found,
                                      why: "give each TableColumn a customizationID")
    }

    // MARK: 6.9 文案

    /// A tool's neutral voice: no "请" in what the interface says ("草稿已更新，
    /// 请关闭后重新编辑" was such a line). Existing ones are registered per file and come down as
    /// each page is reworked; a new one fails.
    func testTextDoesNotSayPlease() throws {
        try SpecLint.assertOnlyRegistered(
            check: "请", pattern: #""(?:[^"\\\n]|\\.)*请(?!求)(?:[^"\\\n]|\\.)*""#,
            owners: [], folders: ["SluiceApp", "SluiceMenuBar", "SluiceMenuKit"],
            why: "state what happened and what to do without 请")
    }

    /// 本机 is this Mac (its network, address, logs); what the user owns is 本地. The word alone as a label or a fallback ("来源 · 本机", `?? L("本机")`) read as "the
    /// user's own" on the rules and policy pages. A bare "本机" literal is registered with
    /// what it labels; "本机网络", "本机 IP" and other phrases say which sense they mean.
    func testThisMacIsNotTheUsersOwn() throws {
        try SpecLint.assertOnlyRegistered(
            check: "本机", pattern: #""本机""#, owners: [], folders: ["SluiceApp", "SluiceMenuBar", "SluiceMenuKit"],
            why: "write 本地 for the user's own rules, groups, nodes and files")
    }
}
