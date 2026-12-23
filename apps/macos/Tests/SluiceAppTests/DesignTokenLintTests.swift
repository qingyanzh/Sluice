import AppKit
import XCTest
@testable import SluiceApp

/// The design standard says every radius, button style and text
/// style comes from `DS`. This reads the app's sources and fails on a new exception, so the
/// interface cannot drift back one literal at a time.
final class DesignTokenLintTests: XCTestCase {
    private func sources() throws -> [(String, String)] {
        let files = SourceTree.files().filter { $0.lastPathComponent != "DesignSystem.swift" }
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

    /// An icon-only button is the system's `.borderless` (or a round bordered button), never
    /// `.plain`: a plain one draws no press and reads as a picture, not a control.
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
        XCTAssertEqual(found, [], "use .buttonStyle(.borderless) for an icon-only button")
    }

    /// Buttons are the system's: bordered in content through
    /// `glassButton`/`glassMenu`, `.borderless` for a bare symbol, `.link` for words, `.plain` for a
    /// whole-row tap. Glass is chosen in one place (`SystemGlass.swift`: the toolbar and desktop
    /// cards), so a view never asks for `.glass` itself.
    func testButtonsAreSystemButtons() throws {
        let forbidden = [".buttonStyle(.glass", "glassEffect(.regular.interactive"]
        var found: [String] = []
        for (name, text) in try sources() where name != "SystemGlass.swift" {
            for (number, line) in text.components(separatedBy: "\n").enumerated() where forbidden.contains(where: line.contains) {
                found.append("\(name):\(number + 1)")
            }
        }
        XCTAssertEqual(found, [], "use glassButton / glassMenu (bordered in content, glass on the control layer)")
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
    /// Files still being reworked by the activity-page session (docs/development.md);
    /// it migrates them to the tokens itself. Remove a name once its file passes.
    private static let migrating: Set<String> = []

    /// Effects the system draws itself (scroll edges, the toolbar's backing, scrollers) follow
    /// the system, so they change with it. A view that overrides one
    /// must be registered there with its reason, one table row per spelling and file; a row
    /// whose override is gone fails too, so the table stays the true list.
    func testSystemDefaultOverridesAreRegistered() throws {
        let overrides = ["scrollEdgeEffectStyle(", "scrollEdgeEffectHidden(", "preferredScrollEdgeEffectStyle",
                         "NSScrollEdgeEffectStyle", "toolbarBackgroundVisibility(", "scrollerStyle =",
                         // What keeps the system's surfaces, materials and
                         // inactive-window selection from showing.
                         "ignoresSafeArea(", "effect.isHidden", "scrollContentBackground(.hidden)",
                         "isEmphasized: Bool { get { true }",
                         // The sidebar table's own selection turned off.
                         "selectionHighlightStyle = .none", "drawSelection(in", "method_exchangeImplementations("]
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../..").standardized
        let section = try String(contentsOf: root.appendingPathComponent("apps/macos/Tests/system-overrides.md"), encoding: .utf8)
        let row = try NSRegularExpression(pattern: #"^\| `([^`]+)` \| `([^`]+)` \| [^|]*\S[^|]* \|"#, options: .anchorsMatchLines)
        let registered = Set(row.matches(in: section, range: NSRange(section.startIndex..., in: section)).map {
            "\((section as NSString).substring(with: $0.range(at: 1))) in \((section as NSString).substring(with: $0.range(at: 2)))"
        })
        XCTAssertFalse(section.isEmpty, "the override table in apps/macos/Tests/system-overrides.md was not found")
        let files = SourceTree.files()
        var used: Set<String> = []
        var unregistered: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (number, line) in lines.enumerated() where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                for spelling in overrides where line.contains(spelling) {
                    let key = "\(spelling) in \(file.lastPathComponent)"
                    used.insert(key)
                    if !registered.contains(key) { unregistered.append("\(file.lastPathComponent):\(number + 1) \(spelling)") }
                }
            }
        }
        XCTAssertEqual(unregistered, [], "overrides of a system default: use the default, or register the reason in apps/macos/Tests/system-overrides.md")
        XCTAssertEqual(registered.subtracting(used).sorted(), [], "rows in apps/macos/Tests/system-overrides.md whose override is gone")
    }

    /// The main window's pages must reach under the toolbar: the system draws its scroll-edge
    /// effect only where content passes beneath it. A clip on the page container cut every page
    /// off at the toolbar's edge, so no page had the effect (found).
    func testMainWindowPagesAreNotClippedAtTheToolbar() throws {
        let views = try String(contentsOf: SourceTree.file("Views.swift"), encoding: .utf8)
        let clips = views.components(separatedBy: "\n").enumerated()
            .filter { !$0.element.trimmingCharacters(in: .whitespaces).hasPrefix("//") && $0.element.contains(".clipped(") }
            .map { "Views.swift:\($0.offset + 1)" }
        XCTAssertEqual(clips, [], "the main window's page container must not clip: content has to pass under the toolbar")
    }

    /// The system draws the sidebar switch of every split view: the theme's button style, set at
    /// the window's root, drew it as a capsule with words (“隐藏边栏”).
    func testSplitViewsKeepTheSystemsButtons() throws {
        for name in ["Views.swift", "PanelView.swift", "SettingsViews.swift"] {
            let lines = try String(contentsOf: SourceTree.file(name), encoding: .utf8).components(separatedBy: "\n")
            let start = try XCTUnwrap(lines.firstIndex { $0.contains("        NavigationSplitView(") }, name)
            let end = try XCTUnwrap(lines[start...].dropFirst().firstIndex { $0 == "        }" }, name)
            let after = lines[(end + 1)...].first { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            XCTAssertEqual(after?.trimmingCharacters(in: .whitespaces), ".buttonStyle(.automatic)", "\(name): the split view's own buttons")
        }
    }

    /// Every table draws the app's rows (`CardRowView`: stripes to the last row, hover, a wash for the
    /// selection) under the app's titles (`CardHeaderCell`). SwiftUI's `Table` can draw neither, and
    /// a table with the system's own stripes or titles is another app's.
    func testEveryTableDrawsTheSharedRowsAndTitles() throws {
        let forbidden = try NSRegularExpression(pattern: #"(^|[^\w.])Table\(|TableColumn\("[^"]*"|alternatingRowBackgrounds|usesAlternatingRowBackgroundColors|: NSTableHeaderCell|: NSTableRowView"#)
        var found: [String] = []
        // `Localization.Table` is a table of words.
        for (name, text) in try sources() where name != "Localization.swift" {
            for (number, line) in text.components(separatedBy: "\n").enumerated() where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                if line.contains("class CardHeaderCell") || line.contains("class CardRowView") { continue }
                if forbidden.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil { found.append("\(name):\(number + 1)") }
            }
            if text.contains("NSTableViewDelegate"), !text.contains("CardRowView()") { found.append("\(name): no CardRowView") }
        }
        XCTAssertEqual(found, [], "use CardTable, or CardRowView and CardHeaderCell in a native table")
    }

    /// Table headers are the system's, translucent as Finder's:
    /// no header cell draws its own background or highlight, and no header gets its own height.
    func testTableHeadersAreDrawnByTheSystem() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../..").standardized
        let dir = root.appendingPathComponent("apps/macos/Sources")
        let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        var found: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            var inHeaderCell = false
            for (index, line) in lines.enumerated() {
                if line.contains("class "), line.contains(": NSTableHeaderCell") { inHeaderCell = true }
                else if line.hasPrefix("}") { inHeaderCell = false }
                let ownDrawing = inHeaderCell && (line.contains("func draw(withFrame") || line.contains("func highlight("))
                let ownHeight = line.range(of: #"[hH]eader(View)?\??\.frame\.size\.height"#, options: .regularExpression) != nil
                    || line.contains("NSTableHeaderView(frame:")
                if ownDrawing || ownHeight { found.append("\(file.lastPathComponent):\(index + 1)") }
            }
        }
        XCTAssertEqual(found, [], "table headers are the system's: no own background, highlight or height")
    }

    /// Type tokens are macOS text styles: point sizes appear in `DS` only for the listed exceptions.
    func testTypeTokensAreTextStyles() throws {
        let tokens = try String(contentsOf: SourceTree.file("DesignSystem.swift"), encoding: .utf8)
        let exceptions = ["navigation", "regionCode", "leadFigure"]
        let sized = tokens.components(separatedBy: "\n").filter { $0.contains("Font.system(size:") || $0.contains(".system(size:") }
            .filter { line in !exceptions.contains { line.contains("static let \($0) = ") } }
        XCTAssertEqual(sized, [], "point sizes in DS outside the exceptions")
    }

    /// Views take type from `DS` only: no point sizes (symbols follow their line's style).
    func testViewsWriteNoPointSizes() throws {
        let literal = try NSRegularExpression(pattern: #"\.system\(size:|DS\.figure\(|DS\.figureUnit\(|systemFont\(ofSize: *[0-9]"#)
        var found: [String] = []
        for (name, text) in try sources() where !Self.migrating.contains(name) {
            for (number, line) in text.components(separatedBy: "\n").enumerated()
            where literal.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil && !line.contains("TODO(type)")
                // A glyph inside a fixed-size tile scales with the tile.
                && !line.contains("size: size *") && !line.contains("size: max(13, size *") {
                found.append("\(name):\(number + 1)")
            }
        }
        XCTAssertEqual(found, [], "use DS type tokens")
    }

    /// Padding and stack spacing written as numbers stay on the grid:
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
        XCTAssertEqual(found, [], "spacing off the grid")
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

    /// A field's title is not drawn, and VoiceOver does not read it once the field has a prompt or
    /// a style of its own (seen in the test VM: the ports, the decryption host and every sheet's
    /// fields had no name).
    func testTextFieldsHaveAName() throws {
        let field = try NSRegularExpression(pattern: #"\b(Quiet)?(Text|Secure)Field\((L\(|"|text:|EgressGuardSettings|defaultGroupName)"#)
        var found: [String] = []
        for (name, text) in try sources() where name != "Components.swift" {
            let lines = text.components(separatedBy: "\n")
            for (number, line) in lines.enumerated() where field.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                if !lines[number...min(number + 4, lines.count - 1)].joined().contains(".accessibilityLabel(") { found.append("\(name):\(number + 1)") }
            }
        }
        XCTAssertEqual(found, [], "give the field an accessibilityLabel")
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

    /// A view's body runs on every redraw (a menu choice, a hover, a live tick). Grouping every
    /// token event, decoding account JSON or reading the config file there made the accounts
    /// and requests pages stutter; these go through the caches instead (`TokenUsageStore.report`,
    /// `DecodedJSON`, `ClaudeAccountTimeline.current`).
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

    /// One motion per kind of feedback: a press sinks through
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

    /// One word and one symbol for one thing:
    /// - 刷新 reads a list or a figure again; 重新检测 tests again (an exit, the network, a certificate).
    /// - 删除 ends the thing itself; 移除 takes it out of a list or a group that goes on.
    /// - A question over a window is the system alert (`.alert`, `Confirmation.ask`): the title says the
    ///   action and its object, the button repeats the verb, 取消 comes last. `NSAlert` by hand only
    ///   where no window may be there: quitting, a link, the Helper, the status menu, a restore.
    /// - “…” means a window or a sheet to fill in follows, not that a question does.
    /// - 更多 is `ellipsis`; the circled one read as another control.
    /// The system's disclosure group opens by its arrow alone: a click on its words did nothing.
    func testDisclosureGroupsOpenByTheirWords() throws {
        for (name, text) in try sources() where text.contains("DisclosureGroup(") {
            XCTAssertEqual(text.components(separatedBy: "DisclosureGroup(").count, text.components(separatedBy: ".disclosureGroupStyle(.words)").count, name)
        }
    }

    func testOneWordAndOneSymbolForOneThing() throws {
        let forbidden = ["立即检测", "重新检查", ".confirmationDialog(", "ellipsis.circle", "\"移除…\"", "\"取消授权…\"", "\"移除账号…\"", "\"移除模块…\"", "\"删除…\""]
        let ownAlerts: Set<String> = ["Commands.swift", "URLCommand.swift", "SluiceApp.swift", "Helper.swift", "ProfileBundle.swift", "ClaudeQuotaAlert.swift"]
        var found: [String] = []
        for (name, text) in try sources() {
            for (number, line) in text.components(separatedBy: "\n").enumerated() where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                if forbidden.contains(where: line.contains) || (line.contains("NSAlert()") && !ownAlerts.contains(name)) { found.append("\(name):\(number + 1)") }
            }
        }
        XCTAssertEqual(found, [], "see the rules above")
    }

    /// A thing or an action has one symbol everywhere (`Symbols`), a judgement its verdict's own
    /// (`Verdict.mark`): a warning was drawn with four signs, a node with two, 更新 with two.
    func testOneSymbolForOneThing() throws {
        let owned = [#""server.rack""#, #""square.stack""#, #""square.stack.3d.up""#, #""arrow.triangle.2.circlepath""#, #""arrow.down.circle""#, #""line.3.horizontal.decrease"#,
                     #""minus.circle.fill""#, #""exclamationmark.triangle"#, #""exclamationmark.circle"#, #""exclamationmark.octagon"#, #""xmark.octagon"#,
                     #"icon: "globe", section: "节点""#, #"EmptyState(icon: "magnifyingglass""#, #""sidebar.right""#, #""arrow.left.and.right""#, #"icon: "arrow.right""#]
        // `Verdict` itself; the log's sidebar names its kinds.
        let allowed: Set<String> = ["Symbols.swift", "ActivityOverview.swift", "LogsView.swift"]
        // Not moved to the shared names yet: being rewritten elsewhere. Take a file out as it is done.
        let pending: Set<String> = ["RewriteView.swift", "MitmSettings.swift"]
        var found: [String] = []
        for (name, text) in try sources() where !allowed.contains(name) && !pending.contains(name) {
            for (number, line) in text.components(separatedBy: "\n").enumerated()
            where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") && owned.contains(where: line.contains) { found.append("\(name):\(number + 1)") }
        }
        XCTAssertEqual(found, [], "take the symbol from Symbols, or a judgement's from Verdict.mark")
    }

    /// Every empty pane, list and inspector is an `EmptyState`, the usual reasons through its named
    /// forms, so loading, nothing yet, no match, nothing selected and not running read alike.
    /// “暂无” is for what is not there yet; what a search hides is “无匹配的…”.
    func testEmptyStatesUseTheSharedView() throws {
        let pending: Set<String> = ["RewriteView.swift"]
        var found: [String] = []
        for (name, text) in try sources() where !pending.contains(name) {
            for (number, line) in text.components(separatedBy: "\n").enumerated() where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                if ["ContentUnavailableView", "EmptyLabel(", "暂无匹配"].contains(where: line.contains) { found.append("\(name):\(number + 1)") }
            }
        }
        XCTAssertEqual(found, [], "use EmptyState and its named forms")
    }

    /// English: an empty state's title is a sentence, not a headline, everywhere, and a prompt fits
    /// the search field it is in (“Search pages, nodes and”).
    @MainActor func testEnglishEmptyStatesAndPromptsReadAlike() throws {
        let title = try NSRegularExpression(pattern: #"(?:EmptyState\(icon: [^"]*(?:"[^"]*")?, title: |\.(?:noMatch|noSearchMatch|noSelection|loading)\()(.*)"#)
        let words = try NSRegularExpression(pattern: #""([^"]*\p{Han}[^"]*)""#)
        let prompt = try NSRegularExpression(pattern: #"PageSearch\(id: "([^"]+)", prompt: "([^"]+)""#)
        let names: Set<String> = ["Sluice", "DNS", "HTTP", "HTTPS", "API"]
        var found: [String] = []
        let files = try sources()
        try EnglishFixture.run {
            for (name, text) in files {
                for line in text.components(separatedBy: "\n") {
                    let all = NSRange(line.startIndex..., in: line)
                    if let match = title.firstMatch(in: line, range: all) {
                        let rest = (line as NSString).substring(with: match.range(at: 1)).components(separatedBy: "detail:")[0]
                        for one in words.matches(in: rest, range: NSRange(rest.startIndex..., in: rest)) {
                            let english = L((rest as NSString).substring(with: one.range(at: 1)))
                            if english.split(separator: " ").dropFirst().contains(where: { $0.first!.isUppercase && !names.contains(String($0)) }) { found.append("\(name): \(english)") }
                        }
                    }
                    if let match = prompt.firstMatch(in: line, range: all) {
                        let panel = (line as NSString).substring(with: match.range(at: 1)).hasPrefix("panel.")
                        let english = L((line as NSString).substring(with: match.range(at: 2)))
                        // The field less its magnifier and its clear button.
                        let room = (panel ? DS.toolbarSearchWidth : DS.sidebarWidth - 24) - 40
                        if NSAttributedString(string: english, attributes: [.font: DS.appKitFont(.body)]).size().width > room { found.append("\(name): “\(english)” is cut") }
                    }
                }
            }
        }
        XCTAssertEqual(found, [])
    }

    /// Leaving a dialog is 取消 where something typed is dropped, 关闭 where its action is run again
    /// and again, 稍后 for an update, 完成 where there was only something to see.
    func testLeavingADialogSaysWhatItDoes() throws {
        let title = try NSRegularExpression(pattern: #"(?:SheetCancelButton\(title|cancelTitle): "([^"]+)""#)
        for (name, text) in try sources() where name != "Sheets.swift" {
            for match in title.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                XCTAssertTrue(["取消", "关闭", "稍后", "完成"].contains((text as NSString).substring(with: match.range(at: 1))), name)
            }
        }
    }

    /// A dialog's buttons are `SheetFooter`, `SheetDoneFooter` or `SheetButtons` with
    /// `SheetCancelButton` and `SheetMainButton`: 取消 before the main button, which is last, one
    /// distance between them, Esc and Return. A sheet's parts stand `spacing: 16` apart.
    func testDialogsShareTheirButtonsAndSpacing() throws {
        // The sign-in window's one wide button is its page's; the palette closes on Esc and has no
        // buttons; the archive names the default button of a system alert.
        let allowed: Set<String> = ["Sheets.swift", "License.swift", "CommandPalette.swift", "HTTPArchive.swift"]
        var found: [String] = []
        for (name, text) in try sources() {
            let lines = text.components(separatedBy: "\n")
            for (number, line) in lines.enumerated() where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                if !allowed.contains(name), line.contains(".keyboardShortcut(.cancelAction)") || line.contains(".keyboardShortcut(.defaultAction)") { found.append("\(name):\(number + 1)") }
                if line.contains("SheetHeader("), let stack = lines[max(0, number - 3)..<number].last(where: { $0.contains("VStack(") }),
                   !stack.contains("spacing: 16"), !stack.contains("spacing: 0") { found.append("\(name):\(number + 1) spacing") }
            }
        }
        XCTAssertEqual(found, [], "use the shared dialog buttons, and 16 between a sheet's parts")
    }

    /// Hover help is the app's (`appHelp`, `actionHelp`): one delay, one look, and what the person
    /// hid stays hidden in it, which the system's own does not know. The system's stays on window
    /// toolbar items and menu items, which cannot hold the app's.
    func testHoverHelpIsTheApps() throws {
        let allowed: Set<String> = ["PanelView.swift", "PanelCommands.swift", "SystemGlass.swift"]
        var found: [String] = []
        for (name, text) in try sources() where !allowed.contains(name) {
            for (number, line) in text.components(separatedBy: "\n").enumerated()
            where line.range(of: #"(^\s*|[)}])\.help\("#, options: .regularExpression) != nil { found.append("\(name):\(number + 1)") }
        }
        XCTAssertEqual(found, [], "use appHelp or actionHelp")
    }

    /// Everything moves with `DS.spring` or fades with `DS.highlight`, through `withMotion` and
    /// `.motion`, which stay still with Reduce Motion: six durations were written by hand and most
    /// calls ignored the setting.
    func testMotionGoesThroughTheTwoTokens() throws {
        let forbidden = try NSRegularExpression(pattern: #"withAnimation\(|\.animation\((?!DS\.motion|group\.members\.count)|\.ease(In|Out|InOut)\(duration|\.linear\(duration|context\.duration = [^\n]*0?\.\d"#)
        var found: [String] = []
        for (name, text) in try sources() where name != "DesignSystem.swift" {
            for (number, line) in text.components(separatedBy: "\n").enumerated() where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                if forbidden.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil { found.append("\(name):\(number + 1)") }
            }
        }
        XCTAssertEqual(found, [], "use withMotion(DS.spring or DS.highlight) or .motion(_:value:)")
    }

    /// Reorderable lists all drag the same way, and live figures all move the same way
    /// (`liveFigure`). A system `Table` reorders with the system's row drag
    /// (12.1: `TableRow(…).draggable` and the rows' insertion drop, `{ index, … in`), so its
    /// selection, insertion line and drag image are the table's; every other list uses
    /// `reorderRow` (above or below the row, a parting slot with an insertion line, the selection
    /// along). The system `onMove`, a drop "onto" a row and a figure animated on its own each
    /// gave one list or number a behaviour the others did not have.
    func testListsAndFiguresMoveTheSharedWay() throws {
        let forbidden = [".onMove {", ".onMove(perform", ".dropDestination(", ".draggable(", "contentTransition(.numericText", "AnimatedMetricNumber"]
        let allowed: Set<String> = ["ListReorder.swift"]
        var found: [String] = []
        for (name, text) in try sources() where !allowed.contains(name) {
            let table = text.contains("Table(of:")
            for (number, line) in text.components(separatedBy: "\n").enumerated() where forbidden.contains(where: line.contains) {
                if name == "Components.swift", line.contains(".numericText(value: value)") { continue }
                if table, line.contains("TableRow("), line.contains(".draggable(") { continue }
                if table, line.contains(".dropDestination(for:"), line.contains("{ index,") { continue }
                found.append("\(name):\(number + 1)")
            }
        }
        XCTAssertEqual(found, [], "a Table reorders with TableRow.draggable and an insertion drop; other lists use reorderRow; figures use liveFigure")
    }

    /// Things appear one of three ways: in-flow content with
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

    /// The copy glossary: one term per concept and a tool's
    /// neutral voice. Checked in every interface string of the app and the menu kit; comments
    /// are not interface text. A new exception means the glossary or the text is wrong.
    func testCopyFollowsTheGlossary() throws {
        let banned = ["走代理", "走默认出口", "兜底", "最前面", "最后面", "精确域名", "域名及子域名", "网址正则", "反激活",
                      "知道了", "推荐新手", "开箱即用", "试试", "帮你", "我们", "您", "你",
                      // The user's own rules, groups, nodes and files are 本地; 本机 is this Mac only (8).
                      "本机规则", "在本机修改", "本机策略组", "本机节点", "本机配置",
                      // Speed is said by a reading's colour alone: no speed words, not even in counts.
                      "偏慢", "过慢", "测速", "机场"]
        // "保存中…" is "正在保存…".
        let progressive = try NSRegularExpression(pattern: #"\p{Han}中…"#)
        let literal = try NSRegularExpression(pattern: #""((?:[^"\\\n]|\\.)*)""#)
        var found: [String] = []
        for folder in ["SluiceApp", "SluiceMenuKit"] {
            for file in SourceTree.files(folder) {
                let text = try String(contentsOf: file, encoding: .utf8)
                for (number, line) in text.components(separatedBy: "\n").enumerated() {
                    let code = line.trimmingCharacters(in: .whitespaces)
                    // Search synonyms are what people type, not what the interface says.
                    if code.hasPrefix("//") || code.contains("keywords:") { continue }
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
        XCTAssertEqual(found, [], "follow the copy glossary")
    }

    /// A test that did not pass reads "失败" in every reading and count: a refused
    /// connection written "超时" was not true. What went wrong is a reason ("连接超时", "连接被拒绝"),
    /// written only in an inspector's 原因 row (`NodeTestFailure`), so "超时" stays allowed inside
    /// a reason; as a reading ("超时"), a count ("N 个超时") or a row's title it is not.
    func testAFailedTestIsCalledFailed() throws {
        let literal = try NSRegularExpression(pattern: #""((?:[^"\\\n]|\\.)*)""#)
        let verdict = try NSRegularExpression(pattern: #"^超时$|个超时|节点超时|超时 ·|· 超时"#)
        var found: [String] = []
        for folder in ["SluiceApp", "SluiceMenuKit", "SluiceMenuBar"] {
            for file in SourceTree.files(folder) {
                let text = try String(contentsOf: file, encoding: .utf8)
                // Text matched against the core's own words (`.contains("超时")`) is not interface text.
                for (number, line) in text.components(separatedBy: "\n").enumerated()
                where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") && !line.contains(".contains(\"超时\")") {
                    for match in literal.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                        guard let range = Range(match.range(at: 1), in: line) else { continue }
                        let words = String(line[range])
                        if verdict.firstMatch(in: words, range: NSRange(words.startIndex..., in: words)) != nil {
                            found.append("\(file.lastPathComponent):\(number + 1) \(words.prefix(30))")
                        }
                    }
                }
            }
        }
        XCTAssertEqual(found, [], "a reading or count says 失败; 超时 is a reason (原因)")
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

    // MARK: Colour meanings and number formats

    /// The verdict colours (green, orange, red) say only how a check came out, and come only
    /// from `Verdict.color`: a view maps what an owner decided to a `Verdict`. Written anywhere
    /// else they drift into policy actions (REJECT red, DIRECT green), counts and settings, where
    /// a red dot reads as "this rule is broken".
    func testVerdictColorsComeFromVerdict() throws {
        try assertOnlyRegistered(
            check: "判定色", pattern: #"DS\.(ok|warn|warnFill|fail)\b"#,
            owners: [("ActivityOverview.swift", "enum Verdict")],
            why: "take the colour from Verdict(...).color")
    }

    /// The accent marks a switch or choice that is on, a link, progress and the unread mark (the
    /// roles of `AccentRole`), and nothing else: not a list's selection or keyboard focus (the
    /// system's colours, `SystemMark`), not a label ("默认出口"), an ordinary icon (a group's document icon), a capsule
    /// (the chain's last "HK"), a count or a chart series. System controls take it through
    /// `.tint(DS.accent)`; the shared styles own the rest.
    func testAccentStaysOnSelectionSwitchesAndLinks() throws {
        try assertOnlyRegistered(
            check: "强调色", pattern: #"DS\.(accent|accentSolid)\b|Color\.accentColor"#,
            owners: [("SystemGlass.swift", "")],
            exempt: #"\.tint\(DS\.accent\)"#,
            why: "the accent is for selection, switches and links only")
    }

    /// Each accent role is used only in the files reviewed for it: the
    /// roles name the allowed uses, but a role can still be reached for anywhere, so a new file
    /// that takes one, or a file that takes it more often, fails here until it is reviewed and
    /// its count written below. A count that drops must come down too.
    func testAccentRolesAreUsedOnlyWhereReviewed() throws {
        let reviewed: [String: [String: Int]] = [
            // Words that open something.
            "link": ["ActivityInspector.swift": 1, "Components.swift": 1, "ProxyChainView.swift": 1, "NodeCells.swift": 1],
            // What is in use now among many: the node a group uses (its tag, its dot, the check).
            "current": ["NodeInspector.swift": 1, "NodesTableCells.swift": 1],
            // Switches, states and hand-drawn choices that are on (radios, checks, chosen cards).
            "on": ["EgressGuardEditor.swift": 3,
                   "NodePicker.swift": 1, "PanelCommands.swift": 2, "PolicyGroupEditor.swift": 1, "SettingsViews.swift": 1, "ToolbarControls.swift": 1],
            // The notifications' unread mark.
            "unread": ["AppEvents.swift": 2],
            // The filled part of a share or progress bar.
            "progress": ["AccountManagementComponents.swift": 2, "ExitList.swift": 1, "NodeBrowser.swift": 1, "RunCard.swift": 1, "UpdateWindow.swift": 1],
            // A chart's chosen mark, the one data colour.
            "data": ["TokenUsageView.swift": 1, "TrafficHero.swift": 3],
        ]
        let use = try NSRegularExpression(pattern: #"AccentRole\.(\w+)"#)
        var found: [String: [String: Int]] = [:]
        for (name, lines) in try SpecLint.sources() where name != "SystemGlass.swift" {
            for line in lines where !SpecLint.isComment(line) {
                for match in use.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                    found[(line as NSString).substring(with: match.range(at: 1)), default: [:]][name, default: 0] += 1
                }
            }
        }
        var problems: [String] = []
        for role in Set(found.keys).union(reviewed.keys).sorted() {
            let files = found[role, default: [:]], allowed = reviewed[role, default: [:]]
            for name in Set(files.keys).union(allowed.keys).sorted() where files[name, default: 0] != allowed[name, default: 0] {
                problems.append("AccentRole.\(role) in \(name): \(files[name, default: 0]) uses, \(allowed[name, default: 0]) reviewed")
            }
        }
        XCTAssertEqual(problems, [], "an accent use outside the reviewed files: check it, then update the count here")
    }

    /// Dates, durations, bytes, percentages and big numbers are written one way across the
    /// app, by `DisplayFormat` in the interface language. A view that
    /// formats on its own picks the system region instead ("更新于：11/20, 2:58 PM" on a Chinese
    /// page) or its own digits ("0.00 M" for no tokens). Formats a machine reads (file names,
    /// ledger keys, other programs' log stamps) have their one place too, `MachineFormat`.
    func testNumbersAndDatesAreFormattedInOnePlace() throws {
        try assertOnlyRegistered(
            check: "格式",
            pattern: #"(?<![A-Za-z0-9])DateFormatter\(\)|RelativeDateTimeFormatter|ByteCountFormatter|NumberFormatter|DateComponentsFormatter|MeasurementFormatter|\.formatted\(|Text\(.*,\s*(format|style):|String\(format:.*%[0-9]*\.?[0-9]*f|\\\([^"]*\) ms\b"#,
            owners: [("DisplayFormat.swift", ""), ("RateUnitFormatter.swift", ""), ("MachineFormat.swift", "")],
            folders: ["SluiceApp", "SluiceMenuKit", "SluiceMenuBar"],
            why: "format numbers and dates with DisplayFormat")
    }

    /// A control that works is never drawn in the faint ink (`inkFaint`): a
    /// text button in it, a style that rests in it until hovered, or the faint link once
    /// drawn in it read as disabled. The faint ink is for
    /// placeholders, empty states and a disabled control.
    func testWorkingControlsAreNotHintGrey() throws {
        try assertOnlyRegistered(
            check: "提示灰控件", pattern: #"Button\((L\()?"[^"]*"\)?.*DS\.inkFaint|hovering[^?]*\? *\(?(hovering \? )?DS\.ink2? : DS\.inkFaint"#,
            owners: [],
            why: "draw a working control in ink or ink2; inkFaint is for empty and unavailable")
    }

    /// A selected row's colour is the system's: text in a row that is
    /// selected takes the hierarchical styles, which follow the window's active and inactive
    /// selection. Forcing white left white text on the grey selection of an inactive window.
    /// `foregroundColor` skips the app's `foregroundStyle(Color)`, which gives way to the selected
    /// row's text colour.
    func testTextColoursGoThroughTheSelectionAwareStyle() throws {
        try assertOnlyRegistered(
            check: "旧着色", pattern: #"\.foregroundColor\("#, owners: [],
            why: "use .foregroundStyle(colour): it turns with a selected row")
    }

    func testSelectedRowsKeepTheSystemColour() throws {
        try assertOnlyRegistered(
            check: "选中纯白", pattern: #"\.increased \? [^:]*(Color\.white|NSColor\.white|\.white)\b"#,
            owners: [],
            why: "in a selected row use .primary / .secondary (cellForeground), not white")
    }

    private func assertOnlyRegistered(check: String, pattern: String, owners: [(file: String, block: String)],
                                      exempt: String? = nil, folders: [String] = ["SluiceApp"], why: String,
                                      file: StaticString = #filePath, line: UInt = #line) throws {
        try SpecLint.assertOnlyRegistered(check: check, pattern: pattern, owners: owners, exempt: exempt, folders: folders, why: why, file: file, line: line)
    }
}
