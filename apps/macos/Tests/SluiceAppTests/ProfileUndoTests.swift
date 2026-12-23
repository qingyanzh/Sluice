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
        core.offerUndo("已删除规则")
        XCTAssertNil(core.undoFailure, "the next offer takes its place")
    }
}
