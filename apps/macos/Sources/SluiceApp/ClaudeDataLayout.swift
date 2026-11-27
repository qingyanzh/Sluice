import AppKit
import Foundation

/// Where Claude desktop keeps each account, so that Claude opened any way (Dock, Spotlight, at
/// login) comes up on the account last chosen in Sluice, with no quit-and-reopen.
///
/// The account in use lives in Claude's own folders, `Application Support/Claude` and its
/// `Claude-3p` sibling, as ordinary folders. Every other account waits beside them in
/// `Application Support/Claude Accounts/` (`Default` for the original login, a UUID for each
/// saved one), outside Sluice's own data, so removing Sluice's files never takes an account.
/// Saved accounts from older versions, in `Sluice/ClaudeDesktop/`, move there once.
///
/// Switching, with Claude and everything running from these folders closed, moves the current
/// account's folders out and the target's in. Only renames on one volume are used (instant,
/// whatever the size; never a copy). Every destination is checked before anything moves.
/// Each account's folder carries its identity (`.sluice-account`), and `.active` records whose
/// folders are in Claude's place, written between moving out and moving in; a switch stopped
/// halfway is finished by the next one. Folders move only when the account changes. Before and
/// between moves, Claude must not be running and no process may run from a folder or hold its
/// storage lock. Nothing is deleted or overwritten.
struct ClaudeDataLayout {
    enum Failure: Error, Equatable {
        /// A folder is already where one would move to.
        case conflict(String)
        /// Claude, or something started from these folders (Claude Code), is still running.
        case inUse(String)
        /// The folders are on different volumes: a move would be a slow copy.
        case otherVolume
    }

    static let defaultSlot = "Default"
    static let siblings = ["", "-3p"]

    let support: URL
    var fm: FileManager = .default
    /// Whether a running process runs from the folder or holds its storage lock.
    var inUse: (URL) -> Bool = ClaudeDataLayout.processUses
    /// Whether Claude desktop is running (checked again right before each group of moves).
    var claudeRunning: () -> Bool = ClaudeDataLayout.claudeIsRunning

    /// `Application Support/Claude`: the folder Claude opens without arguments.
    var claude: URL { support.appendingPathComponent("Claude", isDirectory: true) }
    var root: URL { support.appendingPathComponent("Claude Accounts", isDirectory: true) }
    /// Where 2.0 and earlier kept saved accounts.
    var legacyRoot: URL { support.appendingPathComponent("Sluice/ClaudeDesktop", isDirectory: true) }
    private var marker: URL { root.appendingPathComponent(".active") }
    static let tagName = ".sluice-account"

    /// Where an account waits while another is in use (nil: the original login).
    func slot(_ id: UUID?) -> URL {
        root.appendingPathComponent(id?.uuidString ?? Self.defaultSlot, isDirectory: true)
    }

    private func legacySlot(_ id: UUID) -> URL {
        legacyRoot.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func sibling(_ base: URL, _ suffix: String) -> URL {
        suffix.isEmpty ? base : base.deletingLastPathComponent().appendingPathComponent(base.lastPathComponent + suffix, isDirectory: true)
    }

    private func exists(_ url: URL) -> Bool {
        fm.fileExists(atPath: url.path) || (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    /// The account whose folders are in Claude's place (nil: the original login): the identity
    /// in Claude's folder, else the record (a folder Claude just created for a new account), else
    /// the original login (before the first switch).
    var current: UUID? {
        if let tag = tag(of: claude) { return tag.id }
        guard let text = try? String(contentsOf: marker, encoding: .utf8) else { return nil }
        return UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private struct Tag { let id: UUID? }
    private func tag(of folder: URL) -> Tag? {
        guard let text = try? String(contentsOf: folder.appendingPathComponent(Self.tagName), encoding: .utf8) else { return nil }
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if name == Self.defaultSlot { return Tag(id: nil) }
        return UUID(uuidString: name).map { Tag(id: $0) }
    }
    private func writeTag(_ id: UUID?, in folder: URL) {
        guard exists(folder) else { return }
        try? (id?.uuidString ?? Self.defaultSlot).write(to: folder.appendingPathComponent(Self.tagName), atomically: true, encoding: .utf8)
    }

    /// An account's folder as it is now: Claude's own while in use, else where it waits (an
    /// older version's place until it has moved).
    func directory(_ id: UUID?) -> URL {
        if id == current { return claude }
        if let id, !exists(slot(id)), exists(legacySlot(id)) { return legacySlot(id) }
        return slot(id)
    }

    /// Every account's folders as they are now: Claude's own, those waiting beside them, and
    /// any an older version left in `Sluice/ClaudeDesktop/`.
    var accountFolders: [URL] {
        let waiting = [root, legacyRoot].flatMap { folder in
            ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
                .map { folder.appendingPathComponent($0, isDirectory: true) }
        }
        return (Self.siblings.map { sibling(claude, $0) } + waiting).filter { url in
            var directory: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
        }
    }

    /// Moves saved accounts left in `Sluice/ClaudeDesktop/` beside Claude's folder. Skips any
    /// still in use or already present at the new place.
    func adoptLegacy() throws {
        guard let names = try? fm.contentsOfDirectory(atPath: legacyRoot.path) else { return }
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for name in names {
            let id = name.hasSuffix("-3p") ? String(name.dropLast(3)) : name
            guard UUID(uuidString: id) != nil else { continue }
            let from = legacyRoot.appendingPathComponent(name, isDirectory: true)
            let to = root.appendingPathComponent(name, isDirectory: true)
            guard !exists(to), !inUse(from) else { continue }
            try sameVolume(from, root)
            try fm.moveItem(at: from, to: to)
        }
    }

    /// Puts `id`'s folders in Claude's place (nil: the original login). Call only while Claude is
    /// closed; refuses while anything runs from the folders involved. An account never opened
    /// has no folders: Claude creates them.
    func activate(_ id: UUID?) throws {
        try adoptLegacy()
        let previous = current
        let incoming = Self.siblings.map { (sibling(slot(id), $0), sibling(claude, $0)) }.filter { exists($0.0) }
        // Already in place: nothing moves (the usual case each time Claude quits or Sluice starts).
        // Recorded but still waiting means a switch stopped before moving in: finish it.
        if previous == id && incoming.isEmpty { return }
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let outgoing = previous == id ? [] : Self.siblings.map { (sibling(claude, $0), sibling(slot(previous), $0)) }.filter { exists($0.0) }
        // Everything is checked before the first move.
        for (from, to) in outgoing + incoming {
            if inUse(from) { throw Failure.inUse(from.path) }
            try sameVolume(from, to.deletingLastPathComponent())
        }
        for (_, to) in outgoing where exists(to) { throw Failure.conflict(to.path) }
        let leaving = Set(outgoing.map(\.0.path))
        for (_, to) in incoming where exists(to) && !leaving.contains(to.path) { throw Failure.conflict(to.path) }
        // A folder waiting under one account's name must carry that account's identity.
        if let waiting = incoming.first?.0, let tag = tag(of: waiting), tag.id != id { throw Failure.conflict(waiting.path) }

        guard !claudeRunning() else { throw Failure.inUse(claude.path) }
        writeTag(previous, in: claude)
        for (from, to) in outgoing { try fm.moveItem(at: from, to: to) }
        if let id { try id.uuidString.write(to: marker, atomically: true, encoding: .utf8) }
        else if exists(marker) { try fm.removeItem(at: marker) }
        guard !claudeRunning() else { throw Failure.inUse(claude.path) }
        for (from, to) in incoming { try fm.moveItem(at: from, to: to) }
        writeTag(id, in: claude)
    }

    private func sameVolume(_ a: URL, _ b: URL) throws {
        let key: Set<URLResourceKey> = [.volumeIdentifierKey]
        guard let x = try a.resourceValues(forKeys: key).volumeIdentifier as? NSObject,
              let y = try b.resourceValues(forKeys: key).volumeIdentifier as? NSObject,
              x.isEqual(y) else { throw Failure.otherVolume }
    }

    static func claudeIsRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.anthropic.claudefordesktop").isEmpty
    }

    /// True when a process of this user runs from the folder or names it on its command line
    /// (Claude's helpers, the Claude Code it installs there), or holds the folder's storage lock.
    /// Errs on the side of "in use".
    static func processUses(_ folder: URL) -> Bool {
        if holdsLock(folder) { return true }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-xww", "-o", "command="]
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return true }
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        guard process.terminationStatus == 0 else { return true }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").contains { names(folder, in: $0) }
    }

    /// Any process holding the browser storage lock or the single-instance lock in the folder.
    static func holdsLock(_ folder: URL) -> Bool {
        let files = ["Local Storage/leveldb/LOCK", "Cookies"].map { folder.appendingPathComponent($0).path }
            .filter { FileManager.default.fileExists(atPath: $0) }
        guard !files.isEmpty else { return false }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-t", "--"] + files
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return true }
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        // lsof exits 1 when nothing has them open; anything else unexpected counts as in use.
        if process.terminationStatus == 1 && data.isEmpty { return false }
        return !data.isEmpty || process.terminationStatus != 0
    }

    /// A command line inside the folder, or with the folder itself as an argument
    /// (`--user-data-dir=<folder>`); never a sibling that only starts with the same name
    /// ("Claude Accounts", "Claude-3p").
    static func names(_ folder: URL, in line: Substring) -> Bool {
        let path = folder.standardizedFileURL.path
        return line.contains(path + "/") || line.hasSuffix(path) || line.contains(path + " -")
    }
}
