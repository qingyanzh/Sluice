import SwiftUI
import XCTest
@testable import SluiceApp

/// The main menu is the one complete list of commands, and every other place takes its commands
/// from the same definitions (`AppCommand`). These checks read the sources:
/// a context menu, a toolbar or the command palette that names a command itself fails here.
@MainActor final class CommandSourceLintTests: XCTestCase {
    private func sources() throws -> [(name: String, text: String)] {
        try SourceTree.files().map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
    }

    /// The text between the brace that opens after `start` and the brace that closes it.
    private func blocks(in text: String, after marker: String) -> [String] {
        var out: [String] = []
        var search = text.startIndex
        while let found = text.range(of: marker, range: search..<text.endIndex) {
            search = found.upperBound
            guard let open = text[found.upperBound...].firstIndex(of: "{") else { break }
            var depth = 0
            var index = open
            while index < text.endIndex {
                if text[index] == "{" { depth += 1 }
                if text[index] == "}" { depth -= 1; if depth == 0 { break } }
                index = text.index(after: index)
            }
            out.append(String(text[open..<min(index, text.endIndex)]))
        }
        return out
    }

    /// String literals in `text`.
    private func literals(_ text: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: #""((?:[^"\\\n]|\\.)*)""#)
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } }
    }

    private var commandNames: Set<String> {
        Set(AppCommand.catalog.flatMap { [$0.title, $0.shortTitle] }).subtracting(Pane.allCases.map(\.title))
    }

    /// The menu bar's status menu takes its commands (switches, modes, panel, reload…) from
    /// `AppCommand` too: a row that spells a command's name or a shortcut itself fails here, so
    /// the status menu can never show "⌘S" where the main menu says ⌥⌘S.
    func testStatusMenuTakesItsCommandsFromTheDefinitions() throws {
        // The whole folder, so a part of the menu moved to another file there stays checked.
        let files = SourceTree.files().filter { $0.deletingLastPathComponent().lastPathComponent == "MenuBar" }
        let text = try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
        XCTAssertFalse(blocks(in: text, after: "func menuNeedsUpdate(").isEmpty, "the menu is built outside the MenuBar folder")
        // Row titles: `add(to: menu, "…")`, `submenu(in: menu, title: "…")`, `NSMenuItem(title: L("…"))`.
        let titles = try NSRegularExpression(pattern: #"(?:add\(to: \w+, |title: (?:L\()?)"([^"]+)""#)
        let named = titles.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } }
        XCTAssertTrue(Set(["出站模式", "全局出口", "订阅", "网络质量", "功能", "检查更新…", "退出"]).isSubset(of: named),
                      "the title pattern no longer matches the menu code")
        XCTAssertEqual(named.filter { commandNames.contains($0) }, [], "status menu titles come from `AppCommand`")
        let keys = try NSRegularExpression(pattern: #"key: "[^"]+""#)
        let own = keys.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
        XCTAssertEqual(own, [#"key: "q""#], "only the system's Quit has a shortcut outside the command list")
    }

    /// Right-click menus draw the commands through `ContextCommands` (or the request and
    /// policy-group menus built on the same definitions), never a button of their own.
    func testContextMenusTakeTheirCommandsFromTheDefinitions() throws {
        var found: [String] = []
        for (name, text) in try sources() {
            for marker in [".contextMenu", "RowContextMenu {"] {
                for block in blocks(in: text, after: marker) {
                    for own in ["Button(", "addAction(", "Menu(\""] where block.contains(own) {
                        found.append("\(name): \(own) in a context menu")
                    }
                }
            }
        }
        XCTAssertEqual(found, [], "context menus show `ContextCommands` (Commands.swift)")
    }

    /// Toolbar items label their commands with `CommandLabel` or the command's title.
    func testToolbarsNameNoCommandThemselves() throws {
        var found: [String] = []
        for (name, text) in try sources() {
            for block in blocks(in: text, after: "var toolbarItems") + blocks(in: text, after: "func toolbarItems(") {
                for literal in literals(block) where commandNames.contains(literal) {
                    found.append("\(name): \"\(literal)\"")
                }
            }
        }
        XCTAssertEqual(found, [], "toolbar items take the command's name from `AppCommand`")
    }

    /// The palette's actions are main-menu commands: no title of its own.
    func testPaletteNamesItsActionsFromTheDefinitions() throws {
        let file = try XCTUnwrap(sources().first { $0.name == "CommandPalette.swift" }?.text)
        let text = try XCTUnwrap(blocks(in: file, after: "static func commands(").first)
        let own = literals(text).filter { commandNames.contains($0) }
        XCTAssertEqual(own, [], "⌘K titles come from `AppCommand`")
        XCTAssertNil(text.range(of: #"\btitle: ""#, options: .regularExpression), "a palette entry with a title of its own")
    }

    /// One id and one shortcut per command, and none of the shortcuts macOS or the HIG keeps for
    /// standard commands (HIG, Keyboards: Standard keyboard shortcuts; SwiftUI's own menu items).
    func testShortcutsAreUniqueAndLeaveTheStandardOnesAlone() {
        let catalog = AppCommand.catalog
        XCTAssertEqual(Set(catalog.map(\.id)).count, catalog.count, "two commands share an id")
        func key(_ s: KeyboardShortcut) -> String { "\(s.modifiers.rawValue)-\(s.key.character)" }
        let keyed = catalog.compactMap { command in command.shortcut.map { (key($0), command.id) } }
        let duplicates = Dictionary(grouping: keyed, by: \.0).filter { $0.value.count > 1 }.map { $0.value.map(\.1) }
        XCTAssertEqual(duplicates, [], "two commands share a shortcut")
        let reserved: [KeyboardShortcut] = [
            "z", "x", "c", "v", "a", "w", "q", "h", "m", ",", "s", "o", "p", "t", "e", "g", "d", "b", "i", "u", "j", "l",
        ].map { KeyboardShortcut(KeyEquivalent($0)) } + [
            KeyboardShortcut("z", modifiers: [.command, .shift]), KeyboardShortcut("g", modifiers: [.command, .shift]),
            KeyboardShortcut("s", modifiers: [.command, .shift]), KeyboardShortcut("t", modifiers: [.command, .option]),
            KeyboardShortcut("i", modifiers: [.command, .option]), KeyboardShortcut("f", modifiers: [.command, .option]),
            KeyboardShortcut("s", modifiers: [.command, .control]), KeyboardShortcut("f", modifiers: [.command, .control]),
            KeyboardShortcut("i", modifiers: [.command, .control]), KeyboardShortcut("q", modifiers: [.command, .control]),
            KeyboardShortcut("h", modifiers: [.command, .option]), KeyboardShortcut("m", modifiers: [.command, .option]),
            KeyboardShortcut("w", modifiers: [.command, .option]), KeyboardShortcut("/", modifiers: [.command, .shift]),
        ]
        let taken = Set(reserved.map(key))
        // ⌘F is the standard Find, which the app provides as 编辑 → 查找; ⌃⌘I the standard Show
        // Inspector, which the app provides as 显示 → 显示检查器 (in place of `InspectorCommands`).
        let clashes = catalog.filter { $0.id != AppCommand.find.id && $0.id != AppCommand.inspector.id }.compactMap { c in c.shortcut.flatMap { taken.contains(key($0)) ? c.id : nil } }
        XCTAssertEqual(clashes, [], "a command takes a standard shortcut")
    }

    /// A context menu shows every command the object offers, the ones that cannot run disabled
    ///, and keeps separators only between groups.
    func testContextMenusShowWhatCannotRunDisabled() {
        var set = CommandSet()
        set.set(.edit) {}
        set.set(.moveUp, enabled: false) {}
        set.set(.delete, enabled: false, title: "删除（仍被使用）") {}
        let shown = ContextCommands.shown([.separator, .command(.edit), .separator, .command(.moveUp), .command(.moveDown), .separator, .command(.delete), .separator], set)
        XCTAssertEqual(shown.map { if case .command(let c) = $0 { c.id } else { "|" } }, ["object.edit", "|", "object.moveUp", "|", "object.delete"])
    }

    /// A destructive command runs only after its confirmation, by every way in.
    @MainActor func testDestructiveCommandsRunOnlyOnceConfirmed() {
        let saved = Confirmation.ask
        defer { Confirmation.ask = saved }
        var asked: [Confirmation.Question] = []
        var answer = false
        Confirmation.ask = { question, perform in asked.append(question); if answer { perform() } }
        var deleted = 0
        var set = CommandSet()
        let question = Confirmation.Question(title: "删除策略组「香港」", message: "将从当前配置中移除此策略组。", button: "删除")
        set.set(.delete, confirm: .alert(question)) { deleted += 1 }
        XCTAssertTrue(set[.delete]?.destructive == true)
        set[.delete]?.perform()
        XCTAssertEqual(deleted, 0, "cancelled: nothing deleted")
        answer = true
        set[.delete]?.perform()
        XCTAssertEqual(deleted, 1)
        XCTAssertEqual(asked, [question, question])
    }

    /// Each object's context menu lists the commands it is given; one that
    /// cannot run is disabled there, never missing (`ContextCommands`).
    func testContextMenusOfferTheSpecCommands() {
        func ids(_ entries: [CommandEntry]) -> Set<String> {
            Set(entries.compactMap { if case .command(let c) = $0 { c.id } else { nil } })
        }
        let spec: [(String, [CommandEntry], [AppCommand])] = [
            ("规则", RuleView.rowMenu, [.edit, .toggleEnabled, .moveUp, .moveDown, .delete, .showHitRequests]),
            ("节点", NodesView.rowMenu, [.useInGroup, .setGlobalExit, .showDetails, .edit, .copyName, .copyServer, .delete]),
            ("订阅", NodesView.sourceMenu, [.edit, .rename, .copyAddress, .delete, .showSourceOnly, .testLatency]),
            ("策略组", PolicyView.groupMenu, [.selectNode, .testLatency, .edit, .duplicateGroup, .overrideGroup, .delete,
                                                  .setDefaultExit, .relatedRule, .groupReferences]),
            ("策略组成员", PolicyView.memberMenu, [.useInGroup, .testLatency, .showInNodes, .copyName]),
        ]
        for (object, menu, wanted) in spec {
            let missing = wanted.map(\.id).filter { !ids(menu).contains($0) }
            XCTAssertEqual(missing, [], "\(object)的右键菜单缺少 3.4 规定的命令")
        }
    }

    /// Every object's menu runs in one order: what it does, where else it is, what it copies, and
    /// last and alone what takes it away.
    func testContextMenusRunInOneOrder() {
        let menus: [(String, [CommandEntry])] = [
            ("规则", RuleView.rowMenu), ("节点", NodesView.rowMenu), ("来源", NodesView.sourceMenu), ("策略组", PolicyView.groupMenu),
            ("策略组成员", PolicyView.memberMenu), ("规则集", RuleSetsView.rowMenu), ("守护", GuardServicesList.rowMenu), ("模块", ModulesView.rowMenu),
        ]
        let last = Set([AppCommand.delete, .removeGuard].map(\.id))
        for (object, menu) in menus {
            let groups = menu.split { if case .separator = $0 { true } else { false } }.map { $0.compactMap { if case .command(let c) = $0 { c } else { nil } } }
            for (index, group) in groups.enumerated() {
                if group.contains(where: { last.contains($0.id) }) { XCTAssertTrue(group.count == 1 && index == groups.count - 1, "\(object): what takes it away is last and alone") }
                let copies = group.filter { $0.title.hasPrefix("拷贝") }
                if !copies.isEmpty {
                    XCTAssertEqual(copies.count, group.count, "\(object): copying is a group of its own")
                    XCTAssertTrue(groups[(index + 1)...].joined().allSatisfy { last.contains($0.id) }, "\(object): copying comes just before what takes it away")
                }
            }
        }
    }

    /// The menus written as functions of a view, too, are lists of commands.
    func testMenusOfAViewAreCommands() throws {
        var found: [String] = []
        for (name, text) in try sources() {
            for marker in ["func exitMenu(", "func appMenu(", "private var commands: some View"] {
                for block in blocks(in: text, after: marker) where block.contains("Button(") { found.append("\(name): \(marker)") }
            }
        }
        XCTAssertEqual(found, [], "build the menu with ContextCommands")
    }

    /// ⌫ runs the object's delete command, never the deletion itself: the command carries the
    /// confirmation, and a handler that deletes directly skips it.
    func testDeleteKeyRunsTheConfirmedCommand() throws {
        var offenders: [String] = []
        for file in SourceTree.files() {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() where line.contains(".onDeleteCommand") {
                let window = lines[i..<min(lines.count, i + 5)].joined(separator: "\n")
                if !window.contains("[.delete]") { offenders.append("\(file.lastPathComponent):\(i + 1)") }
            }
        }
        XCTAssertEqual(offenders, [], "an onDeleteCommand that does not run the delete command")
    }
}
