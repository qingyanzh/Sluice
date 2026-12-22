import SwiftUI

/// A deletion the window offers to take back for a few seconds, as iOS does: deleting one thing acts
/// at once, without a confirmation. `restore` puts back exactly what it changed and refuses if
/// something changed it since; it returns why it could not.
struct UndoOffer: Identifiable, Equatable {
    let id = UUID()
    let title: String
    /// Nil when the deletion was one edit of the current profile: 编辑 → 撤销 holds it already
    /// (`UndoableEdit`), and the toast's button takes the same one back.
    let restore: (@MainActor () async -> String?)?
    static func == (a: UndoOffer, b: UndoOffer) -> Bool { a.id == b.id }
}

/// One saved change of the current profile, which 编辑 → 撤销 and 重做 go back and forth over.
struct UndoableEdit: Identifiable, Equatable {
    let id = UUID()
    /// What was done, as the menu says it (“撤销添加规则”).
    let title: String
    let path: String
    let before: String
    let after: String
}

/// What the window's undo manager is told, one at a time (`Core.undoSignal`).
enum UndoSignal: Equatable {
    case edited(UndoableEdit)
    /// The profile changed in a way no undo covers (another profile chosen, a rename that moved
    /// saved selections with it, a failed undo): what was recorded no longer applies.
    case cleared(UUID)
    /// The toast's 撤销, for an edit the undo manager holds.
    case undo(UUID)
}

extension Core {
    /// Offers to undo a deletion that was just saved as an edit of the current profile.
    func offerUndo(_ title: String) { undoOffer = UndoOffer(title: L(title), restore: nil) }

    func offerUndo(_ title: String, restore: @escaping @MainActor () async -> String?) {
        undoOffer = UndoOffer(title: L(title), restore: restore)
    }

    func undo(_ offer: UndoOffer) async {
        guard undoneOffer != offer.id else { return }
        undoneOffer = offer.id
        undoneOfferRestores = offer.restore != nil
        if undoOffer?.id == offer.id { undoOffer = nil }
        guard let restore = offer.restore else { undoSignal = .undo(UUID()); return }
        if let error = await restore() {
            fail(L("撤销"), message: error)
        } else {
            configRevision += 1
        }
    }

    /// Writes one side of an edit back (`undoing`: the text before it), if the profile is still as
    /// the other side left it.
    func replay(_ edit: UndoableEdit, undoing: Bool) async {
        let action = undoing ? L("撤销") : L("重做")
        let (from, to) = undoing ? (edit.after, edit.before) : (edit.before, edit.after)
        let error: String? = if configPath != edit.path {
            L("已切换到其他配置，无法撤销或重做")
        } else if readConfig() != from {
            L("配置之后又被修改，无法撤销或重做")
        } else {
            await saveConfig(to, expected: from, undo: .keep)
        }
        if let error {
            undoSignal = .cleared(UUID())
            fail(action, message: error)
            return
        }
        undoOffer = nil
        for line in ConfigText.lines(of: "Subscription", in: to) { rememberSubscription(line.prefix { $0 != "=" }.trimmingCharacters(in: .whitespaces)) }
        configRevision += 1
    }
}

/// How a saved profile change is undone.
enum ProfileUndo {
    /// Recorded for 编辑 → 撤销 under this name.
    case named(String)
    /// Part of an undo or a redo: the undo manager has it already.
    case keep
    /// Not undoable here: it belongs to a larger change with its own way back, or the page has its
    /// own (the text editor, the history).
    case none
}

/// The undo offer at the bottom of the window: what happened, 撤销, and a close mark. It leaves
/// by itself after eight seconds, or when the next deletion replaces it.
struct UndoToast: View {
    @Environment(Core.self) private var core

    var body: some View {
        VStack {
            Spacer()
            if let offer = core.undoOffer {
                HStack(spacing: 12) {
                    Image(systemName: "trash").font(DS.body).foregroundStyle(DS.ink2)
                    Text(offer.title).font(DS.bodyStrong).foregroundStyle(DS.ink)
                    // ⌘Z is 编辑 → 撤销 (`UndoMenuBridge`), which also works after the toast leaves.
                    // Undoing acts in place: a system push button, not accent words.
                    Button("撤销") { Task { await core.undo(offer) } }
                        .glassButton()
                    Button { core.undoOffer = nil } label: { Image(systemName: "xmark").font(DS.footnote) }
                        .buttonStyle(.borderless).foregroundStyle(DS.ink2).actionHelp("关闭", detail: "不撤销")
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(DS.floating, in: Capsule())
                .overlay(Capsule().strokeBorder(DS.hairline, lineWidth: 0.75))
                .shadow(color: .black.opacity(0.12), radius: 18, y: 6)
                .padding(.bottom, 20)
                .transition(.float)
                .task(id: offer.id) {
                    try? await Task.sleep(for: .seconds(8))
                    if core.undoOffer?.id == offer.id { withAnimation(DS.spring) { core.undoOffer = nil } }
                }
            }
        }
        .animation(DS.spring, value: core.undoOffer?.id)
        .allowsHitTesting(core.undoOffer != nil)
    }
}

/// Hands every saved change of the profile to the window's `UndoManager`, so 编辑 → 撤销 (⌘Z) and
/// 重做 (⇧⌘Z) name it and go over it like any Mac app's. A deletion that reaches beyond the profile
/// (`UndoOffer.restore`: the node library) has an undo of its own and no redo.
struct UndoMenuBridge: ViewModifier {
    @Environment(Core.self) private var core
    @Environment(\.undoManager) private var undoManager

    func body(content: Content) -> some View {
        content
            .onChange(of: core.undoSignal) { _, signal in
                guard let undoManager, let signal else { return }
                switch signal {
                case .edited(let edit): Self.register(edit, undoing: true, core: core, in: undoManager)
                case .cleared: undoManager.removeAllActions(withTarget: core)
                case .undo: if undoManager.canUndo { undoManager.undo() }
                }
            }
            .onChange(of: core.configPath) { undoManager?.removeAllActions(withTarget: core) }
            .onChange(of: core.undoOffer?.id) { previous, _ in
                guard let undoManager else { return }
                guard let offer = core.undoOffer else {
                    // Taken back from the toast: nothing left for the menu to undo.
                    if let previous, core.undoneOffer == previous, core.undoneOfferRestores { undoManager.removeAllActions(withTarget: core) }
                    return
                }
                guard offer.restore != nil else { return }
                undoManager.removeAllActions(withTarget: core)
                undoManager.registerUndo(withTarget: core) { core in
                    Task { @MainActor in await core.undo(offer) }
                }
                undoManager.setActionName(offer.title)
            }
    }

    /// Registered again the other way round while it runs, which is how an `UndoManager` makes a redo.
    static func register(_ edit: UndoableEdit, undoing: Bool, core: Core, in manager: UndoManager) {
        manager.registerUndo(withTarget: core) { [weak manager] core in
            if let manager { register(edit, undoing: !undoing, core: core, in: manager) }
            Task { @MainActor in await core.replay(edit, undoing: undoing) }
        }
        manager.setActionName(L(edit.title))
    }
}
