import SluiceMenuKit
import SwiftUI

/// The save bar of a page edited in place (DNS, 代理服务; `formSaveBar`): how many settings
/// are changed, 还原, and 保存并应用 (⌘S; “保存” while the core is not running, since nothing is
/// applied then). One batch of changes is written, and the core reloaded, once. Shown only while
/// something is changed.
struct FormSaveRow: View {
    let changes: Int
    let saving: Bool
    /// Why it cannot be saved yet (a field that does not check), shown in place of the count.
    var problem: String? = nil
    let running: Bool
    let revert: () -> Void
    let save: () -> Void
    @Environment(Core.self) private var core
    /// Only the page on screen answers ⌘S: a page kept alive out of sight must not (a kept page's
    /// section saved its own stale copy of the profile).
    @Environment(\.pageActive) private var pageActive

    var body: some View {
        HStack(spacing: DS.inline) {
            if let problem {
                Label(problem, systemImage: Verdict.attention.mark).foregroundStyle(Verdict.attention.color)
                    .font(DS.footnote).lineLimit(2)
            } else {
                Text(verbatim: String(format: L("已修改 %@ 项"), DisplayFormat.count(changes))).font(DS.footnote).foregroundStyle(DS.ink2)
            }
            Spacer(minLength: DS.inline)
            if saving { ProgressView().controlSize(.small) }
            Button(L("还原"), action: revert).disabled(saving)
            Button(running ? L("保存并应用") : L("保存"), action: commit)
                .keyboardShortcut(pageActive ? KeyboardShortcut("s", modifiers: .command) : nil)
                .buttonStyle(ThemeButtonStyle(prominent: true))
                .disabled(saving || problem != nil || !core.canChangeProfile)
                .appHelp(running ? L("写入当前配置并让内核重新载入") : L("写入当前配置，内核运行时生效"))
        }
        .transition(.opacity)
    }

    /// The field being typed in is finished first: left with the keyboard, it kept its own undo, and
    /// ⌘Z took back the typing instead of the change just saved.
    private func commit() {
        NSApp.keyWindow?.makeFirstResponder(nil)
        save()
    }
}

extension View {
    /// `FormSaveRow` at the foot of a `WideForm`, over whatever part of the page is in view, while
    /// something is unsaved or was refused. As the form's last row it was below the window's edge
    /// just when a switch near the top read as if it were already in effect.
    func formSaveBar(_ shown: Bool, error: String?, @ViewBuilder row: () -> FormSaveRow) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            if shown || error != nil {
                VStack(alignment: .leading, spacing: DS.gap) {
                    if let error { ErrorText(raw: error) }
                    if shown { row() }
                }
                // Its words and buttons on the lines of the cards' own.
                .padding(.horizontal, DS.pageMargin + DS.formCardInset).padding(.vertical, DS.formRowInset)
                .frame(maxWidth: DS.formMaxWidth)
                .frame(maxWidth: .infinity)
                .background(DS.tableGround)
                .overlay(alignment: .top) { DS.hairline.frame(height: 1) }
                .themeButtons()
                .transition(.opacity)
            }
        }
        .motion(DS.spring, value: shown)
    }
}

/// Whether an edit can be saved: the one rule for every form and editing sheet. A change is the
/// value as it would be written differing from what was opened, as the in-place pages decide it
/// (an edited setting back at its saved value is no change: `Core.formDrafts` drops it and
/// `FormSaveRow` goes away); save is offered only for a change that checks. A new entry has
/// nothing to differ from, so it can be added once it checks (a prefilled one too).
enum EditedForm {
    /// `opened` is what the editor opened with, as it would be written; nil until it is known.
    static func isChanged<Value: Equatable>(_ edited: Value, opened: Value?, isNew: Bool) -> Bool {
        isNew || opened.map { $0 != edited } == true
    }
    static func canSave<Value: Equatable>(_ edited: Value, opened: Value?, isNew: Bool, valid: Bool) -> Bool {
        valid && isChanged(edited, opened: opened, isNew: isNew)
    }
}

extension Core {
    /// A page's unsaved settings for the current profile, kept while people visit other pages
    /// (a page left and come back to keeps what was typed). Nil when nothing is changed.
    func formDraft(_ page: String) -> [String: String]? { formDrafts["\(page)|\(configPath)"] }
    func setFormDraft(_ page: String, _ values: [String: String]?) { formDrafts["\(page)|\(configPath)"] = values }
    /// A page's settings were saved in the profile at `path` as `value` gives them: only what was
    /// typed since stays a draft. The page stays usable while it saves, and another profile may be
    /// in use by the end.
    func formSaved(_ page: String, path: String, as value: (String) -> String?) {
        let left = formDrafts["\(page)|\(path)"]?.filter { value($0.key) != $0.value } ?? [:]
        formDrafts["\(page)|\(path)"] = left.isEmpty ? nil : left
    }
}

/// A table's column choices as stored data, in the app's store (`core.preferences`, as
/// `@AppStorage` keeps it, same key, so what people chose stays). Not `@AppStorage`: a `Data` value
/// there reads as changed on every write to the store under any key, so each page switch (which
/// stores the page) re-evaluated every page holding one, kept pages behind the current one
/// included, with their rows, sort and tables (measured in the panel). This reads its key
/// once and changes only when its own value does. For keys only the view itself writes.
@MainActor @propertyWrapper struct StoredData: DynamicProperty {
    @Environment(Core.self) private var core
    @State private var box: Box

    init(_ key: String) { _box = State(initialValue: Box(key: key)) }

    var wrappedValue: Data {
        get { box.read(core.preferences) }
        nonmutating set { box.write(newValue, core.preferences) }
    }
    var projectedValue: Binding<Data> {
        let box = box, store = core.preferences
        return Binding(get: { box.read(store) }, set: { box.write($0, store) })
    }

    @Observable @MainActor final class Box {
        @ObservationIgnored let key: String
        @ObservationIgnored private var value: Data?
        @ObservationIgnored private var store: UserDefaults?
        /// The one observed part: bumped by a write that changes the value.
        private var revision = 0
        init(key: String) { self.key = key }
        func read(_ defaults: UserDefaults) -> Data {
            _ = revision
            if value == nil || store !== defaults { store = defaults; value = defaults.data(forKey: key) ?? Data() }
            return value ?? Data()
        }
        func write(_ new: Data, _ defaults: UserDefaults) {
            guard new != read(defaults) else { return }
            value = new
            defaults.set(new, forKey: key)
            revision += 1
        }
    }
}
