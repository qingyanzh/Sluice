import XCTest

/// The design language (`docs/design-language.md`) says every radius, button style and text
/// style comes from `DS`. This reads the app's sources and fails on a new exception, so the
/// interface cannot drift back one literal at a time.
final class DesignTokenLintTests: XCTestCase {
    private func sources() throws -> [(String, String)] {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/SluiceApp").standardized
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "DesignSystem.swift" }
        return try files.map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
    }

    /// Each segment of `GlassSegmented` takes all the width it is offered, so a call without a
    /// width of its own stretches across its whole row (the profile page's 概况 / 配置文本 did).
    /// Every call states one: a fixed width, a maximum, or `maxWidth: .infinity` where filling a
    /// column is meant.
    func testSegmentedControlsHaveAWidth() throws {
        var found: [String] = []
        for (name, text) in try sources() {
            let lines = text.components(separatedBy: "\n")
            for (number, line) in lines.enumerated() where line.contains("GlassSegmented(") && !line.contains("struct GlassSegmented") {
                let following = lines[number..<min(lines.count, number + 4)].joined(separator: "\n")
                if !following.contains(".frame(width:") && !following.contains(".frame(maxWidth:") { found.append("\(name):\(number + 1)") }
            }
        }
        XCTAssertEqual(found, [], "give GlassSegmented a width")
    }

    /// Radii of 5 pt and more are tokens (`DS.radius`, `smallRadius`, `controlRadius`,
    /// `tagRadius`); smaller ones draw bars and thumbnails and stay as they are.
    func testCornerRadiiComeFromTokens() throws {
        let literal = try NSRegularExpression(pattern: #"cornerRadius: ([0-9]+(?:\.[0-9]+)?)"#)
        var found: [String] = []
        for (name, text) in try sources() {
            for (number, line) in text.components(separatedBy: "\n").enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                for match in literal.matches(in: line, range: range) {
                    let value = Double((line as NSString).substring(with: match.range(at: 1))) ?? 0
                    if value >= 5 { found.append("\(name):\(number + 1)") }
                }
            }
        }
        XCTAssertEqual(found, [], "use a DS radius token")
    }

    /// Liquid Glass comes from one place. On macOS 26 every push button and pull-down is the
    /// system's own glass control, chosen in `SystemGlass.swift` (so height, font and shape are
    /// the system's, as in Finder); the hand-drawn `Legacy…` styles only stand in before
    /// macOS 26, and raw `glassEffect` is used only by the shared surfaces. A page that draws
    /// its own glass button or calls a legacy style directly drifts from the system look.
    func testGlassComesFromTheSystemStyles() throws {
        let owners: [String: [String]] = [
            #"\.buttonStyle\(\.glass"#: ["SystemGlass.swift"],
            "Legacy(Primary|Secondary|Tinted)CapsuleStyle|LegacyRoundIconStyle": ["SystemGlass.swift", "Components.swift"],
            #"\.glassEffect\("#: ["SystemGlass.swift", "Components.swift"],
        ]
        var found: [String] = []
        for (name, text) in try sources() {
            for (number, line) in text.components(separatedBy: "\n").enumerated() {
                for (pattern, allowed) in owners where line.range(of: pattern, options: .regularExpression) != nil && !allowed.contains(name) {
                    found.append("\(name):\(number + 1) \(pattern)")
                }
            }
        }
        XCTAssertEqual(found, [], "use glassButton / glassMenu / the shared surfaces (SystemGlass.swift)")
    }

    /// A SwiftUI `Menu` left with no style of its own is drawn as the system's filled grey
    /// pop-up, not as the glass buttons beside it (the request details' 复制 / 新建规则 / 筛选
    /// were). Every menu says what it is (a submenu among a menu's items is marked `// submenu`): `glassMenu`, `tintedMenu`, `roundMenu`, or an explicit
    /// `menuStyle` for a row that is itself the menu, `toolbarMenu` for a window toolbar item.
    func testMenusDeclareTheirStyle() throws {
        let menu = try NSRegularExpression(pattern: #"(^|[^A-Za-z.])Menu\s*(\(|\{)"#)
        var found: [String] = []
        for (name, text) in try sources() {
            let lines = text.components(separatedBy: "\n")
            for (number, line) in lines.enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                // A submenu inside a menu's items is drawn by the menu it opens from: marked `// submenu`.
                guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("let "), !trimmed.hasPrefix("var "), !line.hasSuffix("// submenu"),
                      menu.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil else { continue }
                let following = lines[number..<min(lines.count, number + 25)].joined(separator: "\n")
                if following.range(of: #"glassMenu|tintedMenu|roundMenu|toolbarMenu|menuStyle"#, options: .regularExpression) == nil {
                    found.append("\(name):\(number + 1)")
                }
            }
        }
        XCTAssertEqual(found, [], "give the menu glassMenu / tintedMenu / roundMenu")
    }

    /// An icon-only button is `InlineIconStyle` (or a round glass button), never `.plain`: a plain
    /// one can be hit only on its glyph, below the 20 × 20 pt macOS asks of a control (the
    /// guard editor's 13 pt "minus" was).
    func testIconButtonsHaveAHitArea() throws {
        var found: [String] = []
        for (name, text) in try sources() {
            let lines = text.components(separatedBy: "\n")
            for (number, line) in lines.enumerated() where line.contains(".buttonStyle(.plain)") {
                var start = number
                while start > max(0, number - 8), !lines[start].contains("Button") { start -= 1 }
                let block = lines[start...number].joined(separator: "\n")
                guard block.contains("Button") else { continue }
                let label = block.components(separatedBy: "label:").dropFirst().joined(separator: "label:")
                let body = label.isEmpty ? block : label
                if body.contains("Image(systemName"),
                   body.range(of: #"Text\(|Label\(|HStack|VStack|rowHighlight|padding\(\.horizontal, *1[0-9]"#, options: .regularExpression) == nil {
                    found.append("\(name):\(number + 1)")
                }
            }
        }
        XCTAssertEqual(found, [], "use InlineIconStyle for an icon-only button")
    }

    /// Buttons use the app's styles (`glassButton`, `RoundIconStyle`, `inlineLink`, …); `.plain`
    /// stays for whole-row taps.
    func testNoSystemButtonStyles() throws {
        let forbidden = [".buttonStyle(.bordered", ".buttonStyle(.borderless", ".buttonStyle(.link", ".buttonStyle(.borderedProminent", "textFieldStyle(.roundedBorder"]
        var found: [String] = []
        for (name, text) in try sources() {
            for (number, line) in text.components(separatedBy: "\n").enumerated() where forbidden.contains(where: line.contains) {
                found.append("\(name):\(number + 1)")
            }
        }
        XCTAssertEqual(found, [], "use the app's button and field styles")
    }

    /// Text uses `DS` type tokens; a point size of its own is only for a symbol or emoji
    /// (the line or the one before it names an `Image`, a flag, or a glyph sized from `size`).
    func testTextUsesTypeTokens() throws {
        var found: [String] = []
        for (name, text) in try sources() {
            let lines = text.components(separatedBy: "\n")
            for (number, line) in lines.enumerated() where line.contains("Text(") && line.contains(".font(.system(size:") {
                if line.contains("flag") || line.contains("emoji") || line.contains("size *") { continue }
                found.append("\(name):\(number + 1)")
            }
        }
        XCTAssertEqual(found, [], "text uses a DS type token")
    }

    /// An icon-only button has a spoken name: `actionHelp` (name and tooltip) or an
    /// `accessibilityLabel`. `appHelp` only adds a hint, so VoiceOver would read the symbol's
    /// name ("minus circle fill").
    /// Files still being reworked by the activity-page session (docs/development.md, 2026-12-04);
    /// it migrates them to the tokens itself. Remove a name once its file passes.
    private static let migrating: Set<String> = []

    /// `docs/design-system.md` 6.6 is the only source of the type scale: each role is a macOS
    /// text style. The `DS` token of every row must be written as that style, and point sizes
    /// appear in `DS` only for the listed exceptions.
    func testTypeTokensAreTheSpecTable() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../..").standardized
        let spec = try String(contentsOf: root.appendingPathComponent("docs/design-system.md"), encoding: .utf8)
        let tokens = try String(contentsOf: root.appendingPathComponent("apps/macos/Sources/SluiceApp/DesignSystem.swift"), encoding: .utf8)
        let section = spec.components(separatedBy: "### 6.6").dropFirst().first?.components(separatedBy: "### 6.7").first ?? ""
        let row = try NSRegularExpression(pattern: #"^\| [^|]+ \| `([A-Za-z]+)` \| `\.([a-z0-9]+)`"#, options: .anchorsMatchLines)
        let rows = row.matches(in: section, range: NSRange(section.startIndex..., in: section)).map {
            ((section as NSString).substring(with: $0.range(at: 1)), (section as NSString).substring(with: $0.range(at: 2)))
        }
        XCTAssertGreaterThanOrEqual(rows.count, 9, "the type table in design-system.md 6.6 was not found")
        var wrong: [String] = []
        for (token, style) in rows {
            let line = tokens.components(separatedBy: "\n").first { $0.contains("static let \(token) = ") } ?? ""
            if !(line.contains("Font.\(style)") || line.contains("(.\(style),")) { wrong.append("\(token) should be .\(style): \(line.trimmingCharacters(in: .whitespaces))") }
        }
        XCTAssertEqual(wrong, [], "DS type tokens differ from docs/design-system.md 6.6")
        let exceptions = ["navigation", "navigationSelected", "micro", "regionCode"]
        let sized = tokens.components(separatedBy: "\n").filter { $0.contains("Font.system(size:") || $0.contains(".system(size:") }
            .filter { line in !exceptions.contains { line.contains("static let \($0) = ") } }
        XCTAssertEqual(sized, [], "point sizes in DS outside the exceptions of design-system.md 6.6")
    }

    /// Views take type from `DS` only: no point sizes (symbols follow their line's style).
    func testViewsWriteNoPointSizes() throws {
        let literal = try NSRegularExpression(pattern: #"\.system\(size:|DS\.figure\(|DS\.figureUnit\(|systemFont\(ofSize: *[0-9]"#)
        var found: [String] = []
        for (name, text) in try sources() where !Self.migrating.contains(name) {
            for (number, line) in text.components(separatedBy: "\n").enumerated()
            where literal.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil && !line.contains("TODO(type)")
                // A glyph inside a fixed-size tile scales with the tile (design-system.md 6.6).
                && !line.contains("size: size *") && !line.contains("size: max(13, size *") {
                found.append("\(name):\(number + 1)")
            }
        }
        XCTAssertEqual(found, [], "use DS type tokens (docs/design-system.md 6.6)")
    }

    /// Padding and stack spacing written as numbers stay on the grid (design-system.md 6.6):
    /// 0, 2, 4, 8, 12, 16, 20, 24, 32.
    func testSpacingIsOnTheGrid() throws {
        let allowed: Set<Double> = [0, 2, 4, 8, 12, 16, 20, 24, 32]
        let padding = try NSRegularExpression(pattern: #"\.padding\((?:[^()]*?, *)?(-?[0-9]+(?:\.[0-9]+)?)\)|spacing: *(-?[0-9]+(?:\.[0-9]+)?)"#)
        var found: [String] = []
        for (name, text) in try sources() where !Self.migrating.contains(name) {
            for (number, line) in text.components(separatedBy: "\n").enumerated() {
                for match in padding.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                    for group in 1...2 where match.range(at: group).location != NSNotFound {
                        let value = abs(Double((line as NSString).substring(with: match.range(at: group))) ?? 0)
                        if !allowed.contains(value) { found.append("\(name):\(number + 1) \(value)") }
                    }
                }
            }
        }
        XCTAssertEqual(found, [], "spacing off the grid (docs/design-system.md 6.6)")
    }

    func testIconOnlyButtonsHaveAName() throws {
        let iconLabel = try NSRegularExpression(pattern: #"label:\s*\{\s*Image\(systemName:[^\n]*?\)[^}\n]*\}"#)
        var found: [String] = []
        for (name, text) in try sources() {
            let ns = text as NSString
            for match in iconLabel.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let end = match.range.location + match.range.length
                let after = ns.substring(with: NSRange(location: end, length: min(320, ns.length - end)))
                if after.contains("actionHelp") || after.contains("accessibilityLabel") { continue }
                let before = ns.substring(to: match.range.location)
                if before.suffix(400).contains("accessibilityLabel") { continue }
                found.append("\(name):\(before.components(separatedBy: "\n").count)")
            }
        }
        XCTAssertEqual(found, [], "name icon-only buttons with actionHelp or accessibilityLabel")
    }

    /// Popovers open on the sheet surface with `onCard` set (`solidPopover`). A bare `.popover`
    /// draws the system's frosted material, and every selection inside it takes the page's warm
    /// tone instead of the card's white.
    func testPopoversUseTheSolidSurface() throws {
        var found: [String] = []
        for (name, text) in try sources() where name != "Components.swift" {
            for (number, line) in text.components(separatedBy: "\n").enumerated() where line.contains(".popover(") {
                found.append("\(name):\(number + 1)")
            }
        }
        XCTAssertEqual(found, [], "use solidPopover")
    }

    /// Every sheet goes through the shared shell (`resizableSheet` / `fittedSheet`, or its own
    /// `DS.sheet` background with `onCard`). A dialog that pads and sizes itself skips the sheet
    /// surface and `onCard`, so its selected rows and buttons draw the page's colours (the policy
    /// group's member list did). The presented view is followed to its definition and checked.
    func testSheetsUseTheSharedShell() throws {
        let files = try sources()
        func block(from open: String.Index, in text: String) -> String? {
            var depth = 0
            var i = open
            while i < text.endIndex {
                if text[i] == "{" { depth += 1 } else if text[i] == "}" { depth -= 1; if depth == 0 { return String(text[open...i]) } }
                i = text.index(after: i)
            }
            return nil
        }
        // Views by type name (global), and properties or functions that build one, by file.
        let declaration = try NSRegularExpression(pattern: #"(?:struct (\w+)\b[^{]*:\s*View|(?:var|func) (\w+)\b[^{]*some View)[^{]*\{"#)
        var types: [String: String] = [:]
        var members: [String: [String: String]] = [:]
        for (file, text) in files {
            let ns = text as NSString
            for match in declaration.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let isType = match.range(at: 1).location != NSNotFound
                let symbol = ns.substring(with: match.range(at: isType ? 1 : 2))
                let open = text.index(text.startIndex, offsetBy: match.range.location + match.range.length - 1)
                guard let body = block(from: open, in: text) else { continue }
                if isType { types[symbol] = types[symbol] ?? body } else { members[file, default: [:]][symbol] = members[file]?[symbol] ?? body }
            }
        }
        // What a closure builds: a view type's initialiser (`GroupMembersSheet(`), or a property or
        // function of the same file used as a view (`{ uninstallSheet }`, `nameSheet(profile)`).
        let built = try NSRegularExpression(pattern: #"(?:^|[^.\w])([A-Za-z_]\w*)\s*(?=[({}]|$)"#, options: .anchorsMatchLines)
        func views(_ text: String, file: String) -> [String] {
            let ns = text as NSString
            return built.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap {
                let symbol = ns.substring(with: $0.range(at: 1))
                return symbol.first!.isUppercase ? types[symbol] : members[file]?[symbol]
            }
        }
        func shelled(_ body: String) -> Bool {
            body.contains("resizableSheet(") || body.contains("fittedSheet(")
                || (body.range(of: #"DS\.sheet\b"#, options: .regularExpression) != nil && body.contains("onCard, true"))
        }
        /// The closure, or the view it builds (a wrapper may hand over to the dialog itself), has a shell.
        func rooted(_ body: String, file: String, depth: Int = 0) -> Bool {
            if shelled(body) { return true }
            guard depth < 2 else { return false }
            return views(body, file: file).contains { rooted($0, file: file, depth: depth + 1) }
        }
        var found: [String] = []
        for (name, text) in files {
            var search = text.startIndex
            while let call = text.range(of: ".sheet(", range: search..<text.endIndex) {
                search = call.upperBound
                let lineStart = text[..<call.lowerBound].lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
                if text[lineStart..<call.lowerBound].contains("//") { continue }
                let line = text[..<call.lowerBound].components(separatedBy: "\n").count
                // The trailing closure follows the call's closing parenthesis.
                var depth = 1
                var i = call.upperBound
                while i < text.endIndex, depth > 0 {
                    if text[i] == "(" { depth += 1 } else if text[i] == ")" { depth -= 1 }
                    i = text.index(after: i)
                }
                guard let open = text[i...].firstIndex(of: "{"), let closure = block(from: open, in: text), rooted(closure, file: name)
                else { found.append("\(name):\(line)"); continue }
            }
        }
        XCTAssertEqual(found, [], "present sheets through resizableSheet or fittedSheet")
    }

    /// Text fields with a placeholder use `QuietTextField`: macOS ignores a prompt's colour on an
    /// unfocused field and draws it nearly as bright as text.
    func testPromptedFieldsUseQuietTextField() throws {
        var found: [String] = []
        for (name, text) in try sources() where name != "Components.swift" {
            for (number, line) in text.components(separatedBy: "\n").enumerated() where line.contains("TextField(") && line.contains("prompt:") && !line.contains("QuietTextField(") {
                found.append("\(name):\(number + 1)")
            }
        }
        XCTAssertEqual(found, [], "use QuietTextField for a field with a placeholder")
    }

    /// A view's body runs on every redraw (a menu choice, a hover, a live tick). Grouping every
    /// token event, decoding account JSON or reading the config file there made the accounts
    /// and requests pages stutter; these go through the caches instead (`TokenUsageStore.report`,
    /// `weekTotal(_:key:matching:)`, `DecodedJSON`, `ClaudeAccountTimeline.current`).
    func testViewsDoNoHeavyWorkWhileTheyRedraw() throws {
        let forbidden = ["TokenReport.make(", "ClaudeAccountTimeline.load()", "decode([ClaudeAccountProfile]",
                         "decode([String: ClaudeAccountUsageEntry]", "decode([Profile]", "decode([String: UsageEntry]",
                         "ProfileKind.of(core.readConfig())", "MitmSettings(readConfig())"]
        let allowed: Set<String> = ["TokenUsage.swift", "TokenUsageView.swift", "AccountUsageRefresh.swift", "ClaudeQuotaAlert.swift", "MitmSettings.swift"]
        var found: [String] = []
        for (name, text) in try sources() where !allowed.contains(name) && text.contains(": View {") {
            for (number, line) in text.components(separatedBy: "\n").enumerated() where forbidden.contains(where: line.contains) {
                found.append("\(name):\(number + 1)")
            }
        }
        XCTAssertEqual(found, [], "use the cached report, decoder or config")
    }

    /// One motion per kind of feedback (docs/design-language.md, "Motion"): a press sinks through
    /// `pressFeedback`, whose animation covers only the press (an `.animation(value: isPressed)` on
    /// a whole button also animated the selection the click made, so one list faded while the
    /// next snapped); hover and selection fade with `DS.highlight`, never a spring or a duration
    /// of their own.
    func testFeedbackUsesTheSharedMotion() throws {
        let press = try NSRegularExpression(pattern: #"\.animation\([^)]*\)?[^)]*value: configuration\.isPressed|\.scaleEffect\(configuration\.isPressed"#)
        let hover = try NSRegularExpression(pattern: #"\.animation\((\.easeOut\(duration: [0-9.]+\)|\.easeInOut\(duration: [0-9.]+\)|DS\.spring), value: (hover|hovering|hovered|selected|isSelected|chosen)\)"#)
        var found: [String] = []
        for (name, text) in try sources() {
            for (number, line) in text.components(separatedBy: "\n").enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                if press.firstMatch(in: line, range: range) != nil || hover.firstMatch(in: line, range: range) != nil {
                    found.append("\(name):\(number + 1)")
                }
            }
        }
        XCTAssertEqual(found, [], "use pressFeedback for presses and DS.highlight for hover and selection")
    }

    /// Reorderable lists all drag the same way (`reorderRow`: above or below the row, a parting
    /// slot with an insertion line, the selection along), and live figures all move the same way
    /// (`liveFigure`). The system `onMove`, a drop "onto" a row and a figure animated on its own
    /// each gave one list or number a behaviour the others did not have.
    func testListsAndFiguresMoveTheSharedWay() throws {
        let forbidden = [".onMove {", ".onMove(perform", ".dropDestination(", ".draggable(", "contentTransition(.numericText", "AnimatedMetricNumber"]
        let allowed: Set<String> = ["ListReorder.swift"]
        var found: [String] = []
        for (name, text) in try sources() where !allowed.contains(name) {
            for (number, line) in text.components(separatedBy: "\n").enumerated() where forbidden.contains(where: line.contains) {
                if name == "Components.swift", line.contains(".numericText(value: value)") { continue }
                found.append("\(name):\(number + 1)")
            }
        }
        XCTAssertEqual(found, [], "use reorderRow for reordering and liveFigure for changing figures")
    }

    /// Things appear one of three ways (docs/design-language.md, "Motion"): in-flow content with
    /// `.reveal`, marks and floating bars with `.float`, content swapped in place with `.opacity`.
    /// Sliding a block from its own top edge or popping a badge from nothing gave each its own.
    func testAppearingUsesTheSharedTransitions() throws {
        let forbidden = try NSRegularExpression(pattern: #"\.transition\([^)]*(\.move\(edge: \.(top|bottom)\)|\.scale)"#)
        var found: [String] = []
        for (name, text) in try sources() {
            for (number, line) in text.components(separatedBy: "\n").enumerated()
            where forbidden.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                found.append("\(name):\(number + 1)")
            }
        }
        XCTAssertEqual(found, [], "use .reveal, .float or .opacity")
    }

    /// The copy glossary (docs/design-language.md, "Copy"): one term per concept and a tool's
    /// neutral voice. Checked in every interface string of the app and the menu kit; comments
    /// are not interface text. A new exception means the glossary or the text is wrong.
    func testCopyFollowsTheGlossary() throws {
        let banned = ["走代理", "走默认出口", "兜底", "最前面", "最后面", "精确域名", "域名及子域名", "网址正则", "反激活",
                      "知道了", "推荐新手", "开箱即用", "试试", "帮你", "我们", "您", "你"]
        // "保存中…" is "正在保存…".
        let progressive = try NSRegularExpression(pattern: #"\p{Han}中…"#)
        let literal = try NSRegularExpression(pattern: #""((?:[^"\\\n]|\\.)*)""#)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources").standardized
        var found: [String] = []
        for folder in ["SluiceApp", "SluiceMenuKit"] {
            let directory = root.appendingPathComponent(folder)
            for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                for (number, line) in text.components(separatedBy: "\n").enumerated() {
                    let code = line.trimmingCharacters(in: .whitespaces)
                    if code.hasPrefix("//") { continue }
                    for match in literal.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                        guard let range = Range(match.range(at: 1), in: line) else { continue }
                        let words = String(line[range])
                        let hit = banned.first(where: words.contains)
                            ?? (progressive.firstMatch(in: words, range: NSRange(words.startIndex..., in: words)) != nil ? "…中…" : nil)
                        if let hit { found.append("\(file.lastPathComponent):\(number + 1) 「\(hit)」 \(words.prefix(30))") }
                    }
                }
            }
        }
        XCTAssertEqual(found, [], "follow the copy glossary in docs/design-language.md")
    }

    /// A key written twice in the English table: the later line silently wins, so a fix to the
    /// first one never shows (two keys already disagreed: "Edit Rule" / "Edit Rules").
    func testTranslationKeysAreWrittenOnce() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Localization/en.lproj/Localizable.strings").standardized
        let key = try NSRegularExpression(pattern: #"^"((?:[^"\\]|\\.)*)"\s*="#, options: .anchorsMatchLines)
        let text = try String(contentsOf: file, encoding: .utf8)
        var seen = Set<String>(), repeated: [String] = []
        for match in key.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range(at: 1), in: text) else { continue }
            if !seen.insert(String(text[range])).inserted { repeated.append(String(text[range])) }
        }
        XCTAssertEqual(repeated, [], "write each key once in en.lproj/Localizable.strings")
    }
}
