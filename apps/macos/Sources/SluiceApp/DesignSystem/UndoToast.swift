import SwiftUI

/// A deletion the window offers to take back for a few seconds, as iOS does: deleting one thing acts
/// at once, without a confirmation. `restore` puts back exactly what it changed and refuses if
/// something changed it since; it returns why it could not.
struct UndoOffer: Identifiable, Equatable {
    let id = UUID()
    let title: String
    /// The deletion as one edit of the current profile, which 编辑 → 撤销 holds already: the
    /// toast's button takes back this one and no other.
    var edit: UndoableEdit?
    /// Puts back a deletion that reaches beyond the profile; nil with `edit`.
    var restore: (@MainActor () async -> String?)?
    static func == (a: UndoOffer, b: UndoOffer) -> Bool { a.id == b.id }
}

/// An undo or a redo that could not be done, said where the offer to undo stands: the bell alone
/// only showed a dot, and whoever pressed ⌘Z saw nothing happen.
struct UndoFailure: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let reason: String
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
    /// The toast's 撤销, for this edit.
    case undo(UndoableEdit)
}

extension Core {
    /// Offers to undo a deletion just saved as an edit of the current profile, which left it as
    /// `after`. Not when something else was saved while the core applied it: the offer would be to
    /// take back a step that is no longer the last.
    func offerUndo(_ title: String, after: String) {
        undoFailure = nil
        guard let edit = lastEdit, edit.after == after, edit.path == configPath else { return }
        undoOffer = UndoOffer(title: L(title), edit: edit)
    }

    /// The profile moved on: a deletion offered back is no longer its last step.
    func withdrawUndoOffer() { if undoOffer?.edit != nil { undoOffer = nil } }

    func offerUndo(_ title: String, restore: @escaping @MainActor () async -> String?) {
        undoFailure = nil
        undoOffer = UndoOffer(title: L(title), restore: restore)
    }

    func undo(_ offer: UndoOffer) async {
        guard undoneOffer != offer.id else { return }
        undoneOffer = offer.id
        undoneOfferRestores = offer.restore != nil
        if undoOffer?.id == offer.id { undoOffer = nil }
        if let edit = offer.edit { undoSignal = .undo(edit) }
        guard let restore = offer.restore else { return }
        if let error = await restore() {
            undoFailed(Self.refused(offer.title, undoing: true), undoing: true, error)
        } else {
            configRevision += 1
        }
    }

    /// Said in the window, where the offer to undo stands, and on the bell.
    private func undoFailed(_ title: String, undoing: Bool, _ error: String) {
        undoOffer = nil
        undoFailure = UndoFailure(title: title, reason: NoticeCatalog.sentence(error))
        fail(undoing ? L("撤销") : L("重做"), message: error)
    }
    private static func refused(_ what: String, undoing: Bool) -> String {
        String(format: undoing ? L("无法撤销“%@”") : L("无法重做“%@”"), L(what))
    }

    /// Goes back or forward over an edit, after those asked for before it: each is checked by the
    /// core before it is written, so ⌘Z pressed twice asks for the second while the profile does
    /// not read as the first will leave it.
    func queueReplay(_ replay: UndoReplay) {
        withdrawUndoOffer()
        replays.append(replay)
        guard replays.count == 1 else { return }
        Task {
            while let next = replays.first {
                switch await self.replay(next.edit, undoing: next.undoing) {
                case .done: replays.removeFirst()
                // What was asked for after it started from what it would have left.
                case .refused: UndoMenuBridge.putBack(replays, core: self); replays = []
                case .stale: replays = []
                }
            }
        }
    }

    enum ReplayOutcome { case done, refused, stale }

    /// Writes one side of an edit back (`undoing`: the text before it), if the profile is still as
    /// the other side left it. `refused`: nothing was written, and it can be asked for again.
    @discardableResult func replay(_ edit: UndoableEdit, undoing: Bool) async -> ReplayOutcome {
        let (from, to) = undoing ? (edit.after, edit.before) : (edit.before, edit.after)
        guard configPath == edit.path else { return forget(edit, undoing: undoing, L("已切换到其他配置")) }
        guard readConfig() == from else { return forget(edit, undoing: undoing, L("配置之后又被修改，未覆盖新的修改")) }
        // A core on its way up (an undone port restarts it) has read the profile already, or not yet.
        let starting = state == .starting || restarting || validatingStart
        let error = starting ? L("内核正在启动或应用配置，稍后重试") : await saveConfig(to, expected: from, undo: .keep)
        let now = (try? String(contentsOfFile: edit.path, encoding: .utf8)) ?? ""
        if let error, now != to {
            guard now == from, configPath == edit.path else { return forget(edit, undoing: undoing, error) }
            undoFailed(Self.refused(edit.title, undoing: undoing), undoing: undoing, error)
            return .refused
        }
        undoOffer = nil
        undoFailure = nil
        for line in ConfigText.lines(of: "Subscription", in: to) { rememberSubscription(line.prefix { $0 != "=" }.trimmingCharacters(in: .whitespaces)) }
        configRevision += 1
        // Written, but the core still runs the profile as it was.
        if let error { undoFailed(String(format: undoing ? L("已撤销“%@”，但未能应用") : L("已重做“%@”，但未能应用"), L(edit.title)), undoing: undoing, error) }
        return .done
    }

    /// The profile is not what the recorded steps go back and forth over any more.
    private func forget(_ edit: UndoableEdit, undoing: Bool, _ error: String) -> ReplayOutcome {
        undoSignal = .cleared(UUID())
        undoFailed(Self.refused(edit.title, undoing: undoing), undoing: undoing, error)
        return .stale
    }
}

/// One press of 撤销 or 重做 over an edit, and the undo manager that has moved it to its other side.
struct UndoReplay {
    let edit: UndoableEdit
    let undoing: Bool
    weak var manager: UndoManager?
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

/// The undo offer at the bottom of the window: what happened, 撤销, and a close mark; or why an undo
/// could not be done. It leaves by itself after eight seconds, or when the next one replaces it.
struct UndoToast: View {
    /// The page shown: why an undo failed is about the page it was asked on, and leaves with it.
    var page: Pane?
    @Environment(Core.self) private var core

    var body: some View {
        VStack {
            Spacer()
            if let failure = core.undoFailure {
                bar(id: failure.id, close: { core.undoFailure = nil }) {
                    Image(systemName: Verdict.attention.mark).font(DS.body).foregroundStyle(Verdict.attention.color).accessibilityHidden(true)
                    // As wide as its words; a long reason wraps.
                    ViewThatFits(in: .horizontal) {
                        words(failure).fixedSize().frame(maxWidth: 420)
                        words(failure).frame(width: 420, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                .task(id: failure.id) { AccessibilityNotification.Announcement(failure.title + L("，") + failure.reason).post() }
            } else if let offer = core.undoOffer {
                bar(id: offer.id, close: { core.undoOffer = nil }, closeHelp: "不撤销") {
                    Image(systemName: "trash").font(DS.body).foregroundStyle(DS.ink2)
                    Text(offer.title).font(DS.bodyStrong).foregroundStyle(DS.ink)
                    // ⌘Z is 编辑 → 撤销 (`UndoMenuBridge`), which also works after the toast leaves.
                    // Undoing acts in place: a system push button, not accent words.
                    Button("撤销") { Task { await core.undo(offer) } }
                        .glassButton()
                }
            }
        }
        .motion(DS.spring, value: core.undoFailure?.id ?? core.undoOffer?.id)
        .allowsHitTesting(core.undoOffer != nil || core.undoFailure != nil)
        .onChange(of: page) { core.undoFailure = nil }
    }

    private func words(_ failure: UndoFailure) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: failure.title).font(DS.bodyStrong).foregroundStyle(DS.ink)
            Text(verbatim: failure.reason).font(DS.footnote).foregroundStyle(DS.ink2)
        }
        .accessibilityElement(children: .combine)
    }

    private func bar(id: UUID, close: @escaping () -> Void, closeHelp: String = "", @ViewBuilder _ content: () -> some View) -> some View {
        let shape = RoundedRectangle(cornerRadius: DS.radius, style: .continuous)
        return HStack(spacing: 12) {
            content()
            Button(action: close) { Image(systemName: "xmark").font(DS.footnote) }
                .buttonStyle(.borderless).foregroundStyle(DS.ink2).actionHelp("关闭", detail: closeHelp)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(DS.floating, in: shape)
        .overlay(shape.strokeBorder(DS.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(0.12), radius: 18, y: 6)
        .padding(.horizontal, DS.gutter).padding(.bottom, 20)
        .transition(.float)
        .task(id: id) {
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { withMotion(DS.spring) { close() } }
        }
        .id(id)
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
                case .edited(let edit):
                    Self.register(edit, undoing: true, core: core, in: undoManager)
                    NSApp.windows.first { $0.undoManager === undoManager }.map(ClickReportingSearchField.yield)
                case .cleared: undoManager.removeAllActions(withTarget: core)
                case .undo(let edit): Self.takeBack(edit, core: core, in: undoManager)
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
            if !core.puttingBack { core.queueReplay(UndoReplay(edit: edit, undoing: undoing, manager: manager)) }
        }
        manager.setActionName(L(edit.title))
        manager.setActionUserInfoValue(edit.id, forKey: editKey)
    }

    /// Which edit an action of the undo manager is.
    private static let editKey = UndoManager.UserInfoKey(rawValue: "sluice.edit")

    /// The toast's 撤销: through the manager, so 重做 has it, when the edit is what the manager
    /// would undo next. The window's fields share the manager: with typing on top of the edit, the
    /// edit alone is taken back and the typing left. The manager cannot drop one action from its
    /// middle, so the profile's other steps go with it.
    static func takeBack(_ edit: UndoableEdit, core: Core, in manager: UndoManager) {
        if manager.canUndo, manager.undoActionUserInfoValue(forKey: editKey) as? UUID == edit.id { manager.undo(); return }
        manager.removeAllActions(withTarget: core)
        core.queueReplay(UndoReplay(edit: edit, undoing: true, manager: manager))
    }

    /// Steps that were not taken, back where they were, the last asked for first: the manager goes
    /// over them the other way with nothing written. One it has dropped meanwhile (typing drops
    /// what could be redone) is recorded anew when it is still to be undone.
    static func putBack(_ replays: [UndoReplay], core: Core) {
        core.puttingBack = true
        defer { core.puttingBack = false }
        for replay in replays.reversed() {
            guard let manager = replay.manager else { continue }
            if replay.undoing {
                if manager.canRedo, manager.redoActionUserInfoValue(forKey: editKey) as? UUID == replay.edit.id { manager.redo(); continue }
                manager.beginUndoGrouping()
                register(replay.edit, undoing: true, core: core, in: manager)
                manager.endUndoGrouping()
            } else if manager.canUndo, manager.undoActionUserInfoValue(forKey: editKey) as? UUID == replay.edit.id {
                manager.undo()
            }
        }
    }
}
