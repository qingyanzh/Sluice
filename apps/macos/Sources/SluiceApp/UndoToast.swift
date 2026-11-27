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
        undoOffer = nil
        if let error = await offer.restore() {
            lastActionError = String(format: L("没有撤销：%@"), error)
        } else {
            configRevision += 1
        }
    }
}

/// The undo offer at the bottom of the window: what happened, 撤销, and a close mark. It leaves
/// by itself after eight seconds, or when the next deletion replaces it.
struct UndoToast: View {
    @EnvironmentObject private var core: Core
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack {
            Spacer()
            if let offer = core.undoOffer {
                HStack(spacing: 14) {
                    Image(systemName: "trash").font(DS.small).foregroundStyle(DS.ink2)
                    Text(offer.title).font(DS.smallStrong).foregroundStyle(DS.ink)
                    Button("撤销") { Task { await core.undo(offer) } }
                        .buttonStyle(.plain).font(DS.smallStrong).foregroundStyle(DS.accent)
                        .keyboardShortcut("z", modifiers: .command)
                    Button { core.undoOffer = nil } label: { Image(systemName: "xmark").font(DS.caption) }
                        .buttonStyle(.plain).foregroundStyle(DS.ink3).actionHelp("关闭", detail: "不撤销")
                }
                .padding(.horizontal, 18).padding(.vertical, 11)
                .background(DS.floating, in: Capsule())
                .overlay(Capsule().strokeBorder(DS.hairline, lineWidth: 0.75))
                .shadow(color: .black.opacity(0.12), radius: 18, y: 6)
                .padding(.bottom, 24)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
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
