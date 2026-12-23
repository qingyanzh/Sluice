import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// 编辑 → 撤销 and 重做 over the current profile's saved changes (`UndoMenuBridge`, `Core.replay`).
@MainActor final class ProfileUndoTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let profile = directory.appendingPathComponent("undo.conf")
        try "[Rule]\nFINAL,DIRECT\n".write(to: profile, atomically: true, encoding: .utf8)
        suite = "ProfileUndoTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(profile.path, forKey: "configPath")
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: directory)
    }

    private func makeCore() -> Core { Core(defaults: defaults, profilesDirectory: directory.appendingPathComponent("profiles")) }

    func testEditsAreUndoneAndRedoneInOrderUnderTheirNames() {
        let core = makeCore(), manager = UndoManager()
        manager.groupsByEvent = false
        for (title, before, after) in [("添加规则", "a", "b"), ("移动规则", "b", "c")] {
            manager.beginUndoGrouping()
            UndoMenuBridge.register(UndoableEdit(title: title, path: core.configPath, before: before, after: after), undoing: true, core: core, in: manager)
            manager.endUndoGrouping()
        }
        XCTAssertEqual(manager.undoActionName, L("移动规则"))
        manager.undo()
        XCTAssertEqual(manager.undoActionName, L("添加规则"))
        XCTAssertEqual(manager.redoActionName, L("移动规则"))
        manager.redo()
        XCTAssertEqual(manager.undoActionName, L("移动规则"))
        XCTAssertFalse(manager.canRedo)
    }

    func testAnUndoNeverOverwritesALaterChangeOrAnotherProfile() async {
        let core = makeCore(), now = core.readConfig()
        await core.replay(UndoableEdit(title: "添加规则", path: core.configPath, before: "older", after: "not what is there"), undoing: true)
        XCTAssertEqual(core.readConfig(), now)
        guard case .cleared = core.undoSignal else { return XCTFail("the record no longer applies") }
        XCTAssertEqual(core.undoFailure?.title, "无法撤销“添加规则”", "said in the window, not only on the bell")
        XCTAssertEqual(core.undoFailure?.reason, "配置之后又被修改，未覆盖新的修改")
        core.undoSignal = nil
        await core.replay(UndoableEdit(title: "添加规则", path: "/another.conf", before: "older", after: now), undoing: true)
        XCTAssertEqual(core.readConfig(), now)
        guard case .cleared = core.undoSignal else { return XCTFail("the record is another profile's") }
    }

    func testAFailedRestoreSaysWhyUntilTheNextDeletion() async {
        let core = makeCore()
        core.offerUndo("已删除节点") { "节点库已更改" }
        let offer = core.undoOffer!
        await core.undo(offer)
        XCTAssertNil(core.undoOffer)
        XCTAssertEqual(core.undoFailure?.reason, "节点库已更改")
        core.offerUndo("已删除规则") { nil }
        XCTAssertNil(core.undoFailure, "the next offer takes its place")
    }

    // MARK: one after another

    private static let texts = ["DIRECT", "REJECT", "REJECT-DROP"].map { "[Rule]\nFINAL,\($0)\n" }

    /// The profile saved from A to B to C, both steps recorded as the window records them.
    private func steps(_ core: Core) async throws -> UndoManager {
        let manager = UndoManager()
        manager.groupsByEvent = false
        try Self.texts[0].write(toFile: core.configPath, atomically: true, encoding: .utf8)
        for (from, to) in [(0, 1), (1, 2)] {
            let error = await core.saveConfig(Self.texts[to], expected: Self.texts[from], undo: .named("编辑规则"))
            XCTAssertNil(error)
            guard case .edited(let edit) = core.undoSignal else { throw APIError(message: "not recorded") }
            manager.beginUndoGrouping()
            UndoMenuBridge.register(edit, undoing: true, core: core, in: manager)
            manager.endUndoGrouping()
        }
        core.undoSignal = nil
        // Checked by the core anew, as after a while: that is when a second ⌘Z finds the first unwritten.
        core.validatedConfigs = [:]
        return manager
    }
    private func idle(_ core: Core) async throws { try await settle { core.replays.isEmpty } }

    func testUndoPressedTwiceGoesBackTwiceAndForwardTwice() async throws {
        let core = try checkedCore(), manager = try await steps(core)
        manager.undo(); manager.undo()
        try await idle(core)
        XCTAssertEqual(core.readConfig(), Self.texts[0])
        XCTAssertNil(core.undoFailure)
        XCTAssertNil(core.undoSignal, "nothing is cleared")
        XCTAssertFalse(manager.canUndo)
        manager.redo(); manager.redo()
        try await idle(core)
        XCTAssertEqual(core.readConfig(), Self.texts[2])
        XCTAssertTrue(manager.canUndo && !manager.canRedo)
        // Back and forth faster than either is written.
        manager.undo(); manager.redo(); manager.undo()
        try await idle(core)
        XCTAssertEqual(core.readConfig(), Self.texts[1])
    }

    /// While the proxy mode is switching nothing is written, and nothing is lost either.
    func testAnUndoRefusedForNowCanBeAskedForAgain() async throws {
        let core = try checkedCore(), manager = try await steps(core)
        core.settingSystemProxy = true
        manager.undo(); manager.undo()
        try await idle(core)
        XCTAssertEqual(core.readConfig(), Self.texts[2])
        XCTAssertEqual(core.undoFailure?.title, "无法撤销“编辑规则”")
        XCTAssertNil(core.undoSignal, "nothing is cleared")
        XCTAssertTrue(manager.canUndo && !manager.canRedo, "both are to be undone still")
        core.settingSystemProxy = false
        core.state = .starting
        manager.undo()
        try await idle(core)
        XCTAssertEqual(core.readConfig(), Self.texts[2])
        XCTAssertFalse(manager.canRedo)
        core.state = .stopped
        manager.undo(); manager.undo()
        try await idle(core)
        XCTAssertEqual(core.readConfig(), Self.texts[0])
        core.settingSystemProxy = true
        manager.redo()
        try await idle(core)
        core.settingSystemProxy = false
        manager.redo(); manager.redo()
        try await idle(core)
        XCTAssertEqual(core.readConfig(), Self.texts[2], "a redo refused is a redo still")
    }

    /// Typing after ⌘Z drops what could be redone, the refused step with it: recorded anew.
    func testARefusedUndoSurvivesTyping() async throws {
        let core = try checkedCore(), manager = try await steps(core)
        core.settingSystemProxy = true
        manager.undo()
        manager.beginUndoGrouping(); manager.registerUndo(withTarget: self) { _ in }; manager.endUndoGrouping()
        try await idle(core)
        core.settingSystemProxy = false
        manager.undo()
        try await idle(core)
        XCTAssertEqual(core.readConfig(), Self.texts[1])
    }

    /// The file has the text before, but the core could not load it: undone, and said so.
    func testAnUndoWrittenButNotAppliedIsNotCalledRefused() async throws {
        let core = try checkedCore(), manager = try await steps(core)
        core.state = .running
        manager.undo()
        try await idle(core)
        XCTAssertEqual(core.readConfig(), Self.texts[1])
        XCTAssertEqual(core.undoFailure?.title, "已撤销“编辑规则”，但未能应用")
        XCTAssertNil(core.undoSignal, "nothing is cleared")
        XCTAssertTrue(manager.canUndo && manager.canRedo)
    }

    /// Changed by something else: only then are the recorded steps worth nothing.
    func testAProfileChangedOutsideClearsTheSteps() async throws {
        let core = try checkedCore(), manager = try await steps(core), theirs = "[Rule]\n# theirs\nFINAL,DIRECT\n"
        try theirs.write(toFile: core.configPath, atomically: true, encoding: .utf8)
        manager.undo(); manager.undo()
        try await idle(core)
        XCTAssertEqual(core.readConfig(), theirs)
        guard case .cleared = core.undoSignal else { return XCTFail("the steps no longer apply") }
    }

    // MARK: the toast's own deletion

    private func deleting(_ core: Core) async throws -> (before: String, after: String, offer: UndoOffer) {
        let before = "[Rule]\nDOMAIN,a.example,DIRECT\nFINAL,DIRECT\n", after = "[Rule]\nFINAL,DIRECT\n"
        try before.write(toFile: core.configPath, atomically: true, encoding: .utf8)
        let error = await core.saveConfig(after, expected: before, undo: .named("删除规则"))
        XCTAssertNil(error)
        core.offerUndo("已删除规则", after: after)
        return (before, after, try XCTUnwrap(core.undoOffer))
    }
    private func checkedCore() throws -> Core {
        try XCTSkipIf(Core.developmentCore == nil, "needs a built core (cargo build, or SLUICE_CORE)")
        let core = makeCore()
        core.findCore = { Core.developmentCore }
        return core
    }
    private func settle(_ done: () -> Bool) async throws {
        for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(25)) }
    }

    /// Another change, another profile or an undo from the menu: the toast's step is not the last
    /// one any more, and it goes.
    func testTheToastLeavesWhenItsDeletionIsNoLongerTheLastStep() async throws {
        let core = try checkedCore()
        let (before, after, offer) = try await deleting(core)
        XCTAssertEqual(offer.edit?.after, after)
        let later = "[Rule]\nDOMAIN,b.example,DIRECT\nFINAL,DIRECT\n"
        let error = await core.saveConfig(later, expected: after, undo: .named("添加规则"))
        XCTAssertNil(error)
        XCTAssertNil(core.undoOffer, "it would take back the rule just added")
        // Saved while the core was still applying the deletion: nothing to offer.
        core.offerUndo("已删除规则", after: after)
        XCTAssertNil(core.undoOffer)

        let next = try await deleting(core)
        await core.replay(try XCTUnwrap(next.offer.edit), undoing: true)
        XCTAssertEqual(core.readConfig(), before)
        XCTAssertNil(core.undoOffer)

        _ = try await deleting(core)
        core.configPath = directory.appendingPathComponent("other.conf").path
        XCTAssertNil(core.undoOffer)
    }

    /// The window's fields share its undo manager. Typing after the deletion is what ⌘Z takes back
    /// first; the toast takes back the deletion all the same, and leaves the typing.
    func testTheToastNeverUndoesTyping() async throws {
        let core = try checkedCore()
        let (before, _, offer) = try await deleting(core)
        let edit = try XCTUnwrap(offer.edit)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        field.allowsUndo = true
        window.contentView = field
        let manager = try XCTUnwrap(window.undoManager)
        XCTAssertTrue(field.undoManager === manager)
        manager.groupsByEvent = false
        func step(_ body: () -> Void) { manager.beginUndoGrouping(); body(); manager.endUndoGrouping() }

        step { UndoMenuBridge.register(edit, undoing: true, core: core, in: manager) }
        step { field.insertText("typed", replacementRange: NSRange(location: 0, length: 0)); field.breakUndoCoalescing() }
        UndoMenuBridge.takeBack(edit, core: core, in: manager)
        XCTAssertEqual(field.string, "typed")
        try await settle { core.readConfig() == before }
        XCTAssertEqual(core.readConfig(), before)
        XCTAssertTrue(manager.canUndo, "the typing can still be undone")
        manager.undo()
        XCTAssertEqual(field.string, "")
        XCTAssertFalse(manager.canUndo, "the deletion is not undone a second time")
    }

    private func open(_ view: some View) -> FrontWindow {
        let window = FrontWindow(contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.front = true
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        return window
    }

    /// A switch in a row is turned with the keyboard still in the search: ⌘Z is then the switch's.
    func testASearchLetsGoOnceTheProfileIsChanged() throws {
        let core = makeCore()
        let window = open(SystemSearchField(prompt: "搜索", text: .constant("")).modifier(UndoMenuBridge()).environment(core))
        defer { window.close() }
        let field = try XCTUnwrap(SearchFieldFinder.first(in: window))
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("text", replacementRange: NSRange(location: 0, length: 0))
        func change(_ title: String) {
            core.undoSignal = .edited(UndoableEdit(title: title, path: core.configPath, before: "a", after: "b"))
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        }
        change("one")
        XCTAssertNotNil(field.currentEditor(), "people type on while a change is saved")
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        change("two")
        XCTAssertNil(field.currentEditor())
        XCTAssertEqual(window.undoManager?.undoActionName, "two")
    }

    /// What is typed in the profile's text is undone there, never from another page.
    func testTheProfilesTextKeepsItsTypingToItself() throws {
        let window = open(ConfigEditor(text: .constant("[Rule]\n")))
        defer { window.close() }
        func find(_ view: NSView) -> NSTextView? { view as? NSTextView ?? view.subviews.lazy.compactMap(find).first }
        let view = try XCTUnwrap(window.contentView.flatMap(find))
        XCTAssertTrue(window.makeFirstResponder(view))
        view.insertText("typed", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(view.undoManager?.canUndo, true)
        XCTAssertEqual(window.undoManager?.canUndo, false)
    }

    /// With nothing over it, it goes through the manager, so 重做 has it.
    func testTheToastLeavesARedo() async throws {
        let core = try checkedCore()
        let (before, after, offer) = try await deleting(core)
        let edit = try XCTUnwrap(offer.edit), manager = UndoManager()
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        UndoMenuBridge.register(edit, undoing: true, core: core, in: manager)
        manager.endUndoGrouping()
        UndoMenuBridge.takeBack(edit, core: core, in: manager)
        try await settle { core.readConfig() == before }
        XCTAssertEqual(core.readConfig(), before)
        XCTAssertTrue(manager.canRedo)
        manager.redo()
        try await settle { core.readConfig() == after }
        XCTAssertEqual(core.readConfig(), after)
    }
}
