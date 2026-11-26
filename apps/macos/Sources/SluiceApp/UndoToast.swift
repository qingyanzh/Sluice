import SwiftUI

/// A deletion that can be taken back: the profile text before and after it. Deleting acts at
/// once (no confirmation dialog) and the window offers 撤销 for a few seconds, as iOS does.
struct UndoOffer: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let path: String
    let before: String
    let after: String
}

extension Core {
    /// Offers to undo a deletion that just turned `before` into `after` in the current profile.
    func offerUndo(_ title: String, before: String, after: String) {
        undoOffer = UndoOffer(title: L(title), path: configPath, before: before, after: after)
    }

    /// Puts the profile back as it was before the deletion, if nothing changed it since.
    func undo(_ offer: UndoOffer) async {
        undoOffer = nil
        guard configPath == offer.path else { lastActionError = L("已切换到其他配置，无法撤销"); return }
        guard readConfig() == offer.after else { lastActionError = L("配置在删除后又被修改，无法撤销"); return }
        if let error = await saveConfig(offer.before, expected: offer.after) {
            lastActionError = L("没有撤销：\(error)")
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
