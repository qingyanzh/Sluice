import SwiftUI

/// A deletion that can be taken back. Deleting acts at once (no confirmation dialog) and the
/// window offers 撤销 for a few seconds, as iOS does. `restore` puts back exactly what the
/// deletion changed (a profile, or the node library and the profiles that referred to the
/// item) and refuses if something changed it since; it returns why it could not.
struct UndoOffer: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let restore: @MainActor () async -> String?
    static func == (a: UndoOffer, b: UndoOffer) -> Bool { a.id == b.id }
}

extension Core {
    /// Offers to undo a deletion that just turned `before` into `after` in the current profile.
    func offerUndo(_ title: String, before: String, after: String) {
        let path = configPath
        offerUndo(title) { [weak self] in
            guard let self else { return nil }
            guard self.configPath == path else { return L("已切换到其他配置，无法撤销") }
            guard self.readConfig() == after else { return L("配置在删除后又被修改，无法撤销") }
            return await self.saveConfig(before, expected: after)
        }
    }

    func offerUndo(_ title: String, restore: @escaping @MainActor () async -> String?) {
        undoOffer = UndoOffer(title: L(title), restore: restore)
    }

    func undo(_ offer: UndoOffer) async {
        guard undoneOffer != offer.id else { return }
        undoneOffer = offer.id
        if undoOffer?.id == offer.id { undoOffer = nil }
        if let error = await offer.restore() {
            fail(L("撤销"), message: error)
        } else {
            configRevision += 1
        }
    }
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
                    // Undoing acts in place: a system push button, not accent words (design-system.md 6.1).
                    Button("撤销") { Task { await core.undo(offer) } }
                        .glassButton()
                    Button { core.undoOffer = nil } label: { Image(systemName: "xmark").font(DS.footnote) }
                        .buttonStyle(InlineIconStyle()).foregroundStyle(DS.ink3).actionHelp("关闭", detail: "不撤销")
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

/// Hands each undoable deletion to the window's `UndoManager`, so 编辑 → 撤销 (⌘Z) names and
/// takes it back like any Mac app's undo (design-system.md 3.4). The offer stays the one record
/// of what can be undone: its `restore` still refuses when the profile changed since. Only the
/// existing deletions are offered; nothing new becomes undoable, and there is no redo (taking
/// back an undo would be a new deletion, not a restore).
struct UndoMenuBridge: ViewModifier {
    @Environment(Core.self) private var core
    @Environment(\.undoManager) private var undoManager

    func body(content: Content) -> some View {
        content.onChange(of: core.undoOffer?.id) { previous, _ in
            guard let undoManager else { return }
            guard let offer = core.undoOffer else {
                // Taken back from the toast: nothing left for the menu to undo.
                if let previous, core.undoneOffer == previous { undoManager.removeAllActions(withTarget: core) }
                return
            }
            // One deletion at a time, as the toast: the newest replaces the one before.
            undoManager.removeAllActions(withTarget: core)
            undoManager.registerUndo(withTarget: core) { core in
                Task { @MainActor in await core.undo(offer) }
            }
            undoManager.setActionName(offer.title)
        }
    }
}
