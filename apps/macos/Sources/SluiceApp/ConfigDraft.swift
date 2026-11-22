import Foundation

/// Owned by the window, so navigating away never discards an editor draft.
@MainActor
final class ConfigDraft: ObservableObject {
    @Published var text = "" {
        didSet { if text != oldValue { document = StructuredConfig(text) } }
    }
    private(set) var document = StructuredConfig("")
    @Published var saved = ""
    @Published var path = ""
    @Published var message: (String, Bool)?
    @Published var busy = false
    @Published var changedOnDisk = false
    var hasChanges: Bool { text != saved }

    /// Unsaved edits of other profiles, by path. The command palette and the menu bar can switch
    /// profiles without asking about the draft; its edits are kept here and come back when that
    /// profile is opened again (unless its file changed meanwhile, which is then reported).
    private var others: [String: (text: String, saved: String)] = [:]

    func refresh(path: String, disk: String) {
        if self.path != path {
            if hasChanges, !self.path.isEmpty { others[self.path] = (text, saved) }
            self.path = path
            if let kept = others.removeValue(forKey: path) {
                text = kept.text
                saved = kept.saved
                changedOnDisk = disk != kept.saved
            } else {
                text = disk
                saved = disk
                changedOnDisk = false
            }
        } else if !hasChanges {
            text = disk
            saved = disk
            changedOnDisk = false
        } else {
            changedOnDisk = disk != saved
        }
    }

    func restore(_ disk: String) {
        text = disk
        saved = disk
        changedOnDisk = false
        message = nil
    }
}
