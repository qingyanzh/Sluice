import Foundation

/// One list of Claude desktop Code sessions for every saved account, so a session left when one
/// account runs out continues on another.
///
/// Claude lists the Code sessions of the account and organization signed in, from
/// `claude-code-sessions/<account>/<organization>/` in the account's folder (`local_<id>.json`
/// entries, `deleted_<id>` marks, `archived-sessions.idx`, …). The conversations themselves are
/// in `~/.claude/projects`, shared by every account already. Here every such place, in every
/// account's folder, becomes a symbolic link to one folder beside the accounts,
/// `Claude Accounts/.code-sessions`, which Claude then reads and writes itself: one copy of each
/// session, archived, deleted, renamed and continued alike in every account, however the account
/// was switched. The link's target is absolute and outside the account folders, so it holds
/// wherever the folders move.
///
/// Run only while Claude is closed. Sharing a place moves its entries into the shared folder
/// (renames on one volume); an item already there under the same name is merged
/// (`archived-sessions.idx`), or the newer one is kept and the other set aside in
/// `Claude Accounts/.code-sessions-set-aside/`. Nothing is deleted. Before a place is first
/// merged, a whole copy of it is kept in `.code-sessions-set-aside/before-sharing/<account>/<organization>`,
/// so the lists as they were can be put back in one step. A place Claude turned back
/// into an ordinary folder is merged and linked again next time; a link left pointing at a
/// `Claude Accounts/.code-sessions` that no longer exists (the home folder moved: a new Mac, a
/// renamed user) is pointed at the current one. An account Claude knows (`config.json`) but that
/// has not used Code yet is linked ahead, so its first Code tab already lists every session.
/// Turned off, each link becomes an ordinary folder again holding a copy of the shared sessions.
struct ClaudeCodeSessionShare {
    struct Result: Equatable {
        /// Places that became links.
        var linked = 0
        /// Items moved into the shared folder.
        var moved = 0
        /// Items kept aside because the shared folder had a newer one.
        var setAside = 0
        /// Places copied to `before-sharing` before their first merge.
        var backedUp = 0
        /// Links that pointed at a shared folder no longer there, pointed at this one.
        var repaired = 0
    }

    /// On by default; off with `defaults write dev.sluice.Sluice claudeDesktop.shareCodeSessions -bool false`.
    static let enabledKey = "claudeDesktop.shareCodeSessions"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    static let archiveIndex = "archived-sessions.idx"
    static let scheduledTasks = "scheduled-tasks.json"

    /// `Application Support`.
    let support: URL
    var fm: FileManager = .default
    /// Whether Claude desktop is running; checked before each place changes.
    var claudeRunning: () -> Bool = ClaudeDataLayout.claudeIsRunning
    /// Whether a process runs from an account folder or holds its storage lock (Claude Code that
    /// Claude started, a helper still exiting): the same check as moving the folders.
    var inUse: (URL) -> Bool = ClaudeDataLayout.processUses
    var now: () -> Date = Date.init

    var accounts: URL { support.appendingPathComponent("Claude Accounts", isDirectory: true) }
    var shared: URL { accounts.appendingPathComponent(".code-sessions", isDirectory: true) }
    var aside: URL { accounts.appendingPathComponent(".code-sessions-set-aside", isDirectory: true) }
    var backups: URL { aside.appendingPathComponent("before-sharing", isDirectory: true) }

    /// Where a place's copy from before its first merge is kept.
    func backup(of place: URL) -> URL {
        backups.appendingPathComponent(place.deletingLastPathComponent().lastPathComponent, isDirectory: true)
            .appendingPathComponent(place.lastPathComponent, isDirectory: true)
    }

    /// The account folder a place is in (`<folder>/claude-code-sessions/<account>/<organization>`).
    private func folder(of place: URL) -> URL {
        place.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// Refuses before anything changes when Claude, or anything run from these folders, is running.
    private func checkClosed(_ places: [URL]) throws {
        guard !claudeRunning() else { throw ClaudeDataLayout.Failure.inUse(places.first?.path ?? support.path) }
        var seen = Set<String>()
        for folder in places.map(folder(of:)) where seen.insert(folder.standardizedFileURL.path).inserted {
            if inUse(folder) { throw ClaudeDataLayout.Failure.inUse(folder.path) }
        }
    }

    /// Every `claude-code-sessions/<account>/<organization>` in the folders, as folder or link.
    func places(in folders: [URL]) -> [URL] {
        folders.flatMap { folder -> [URL] in
            let root = folder.appendingPathComponent("claude-code-sessions", isDirectory: true)
            return children(root).filter { isFolder($0) && Self.isName($0.lastPathComponent) }.flatMap { account in
                children(account).filter { Self.isName($0.lastPathComponent) && (isFolder($0) || isLink($0)) }
            }
        }
    }

    /// Whether a place is a link to the shared folder.
    func isShared(_ place: URL) -> Bool {
        guard let target = try? fm.destinationOfSymbolicLink(atPath: place.path) else { return false }
        return URL(fileURLWithPath: target).standardizedFileURL.path == shared.standardizedFileURL.path
    }

    /// A link Sluice made to a shared folder that is no longer there: the same
    /// `Claude Accounts/.code-sessions` under another home folder.
    func isStale(_ place: URL) -> Bool {
        guard let target = try? fm.destinationOfSymbolicLink(atPath: place.path), !isShared(place) else { return false }
        let url = URL(fileURLWithPath: target).standardizedFileURL
        return url.lastPathComponent == shared.lastPathComponent
            && url.deletingLastPathComponent().lastPathComponent == accounts.lastPathComponent
            && !fm.fileExists(atPath: url.path)
    }

    /// Places Claude will use but has not made yet: an account signed in to a folder
    /// (`lastKnownAccountUuid`) with no place at all, under each organization Claude has
    /// settings for (`dxt:allowlistEnabled:<organization>`).
    func expectedPlaces(in folders: [URL]) -> [URL] {
        folders.flatMap { folder -> [URL] in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("config.json")),
                  let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let account = config["lastKnownAccountUuid"] as? String, Self.isName(account) else { return [] }
            let sessions = folder.appendingPathComponent("claude-code-sessions/\(account)", isDirectory: true)
            guard children(sessions).isEmpty else { return [] }
            let prefix = "dxt:allowlistEnabled:"
            return Set(config.keys.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
                .filter(Self.isName).sorted().map { sessions.appendingPathComponent($0, isDirectory: true) }
        }
    }

    /// Links every place in the folders to the shared folder, merging what each holds; repairs
    /// links left from another home folder and links accounts that have not used Code yet.
    @discardableResult
    func share(_ folders: [URL]) throws -> Result {
        var result = Result()
        let all = places(in: folders)
        let pending = all.filter { !isLink($0) }, stale = all.filter(isStale)
        let missing = expectedPlaces(in: folders)
        guard !(pending.isEmpty && stale.isEmpty && missing.isEmpty) else { return result }
        try checkClosed(pending + stale + missing)
        try fm.createDirectory(at: shared, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let batch = aside.appendingPathComponent(Self.stamp(now()), isDirectory: true)
        for place in pending.sorted(by: { $0.path < $1.path }) {
            guard !claudeRunning() else { throw ClaudeDataLayout.Failure.inUse(place.path) }
            let keep = batch.appendingPathComponent(place.deletingLastPathComponent().lastPathComponent, isDirectory: true)
                .appendingPathComponent(place.lastPathComponent, isDirectory: true)
            // The first time only: a place Claude turned back into a folder holds just what was
            // written since, and the copy from before sharing stays the one to go back to.
            let copy = backup(of: place)
            if !exists(copy) {
                try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try fm.copyItem(at: place, to: copy)
                result.backedUp += 1
            }
            try merge(place, into: shared, aside: keep, result: &result)
            // Everything has moved out; an empty folder is all that is removed.
            guard (try? fm.contentsOfDirectory(atPath: place.path))?.isEmpty == true else {
                throw ClaudeDataLayout.Failure.conflict(place.path)
            }
            try fm.removeItem(at: place)
            try fm.createSymbolicLink(at: place, withDestinationURL: shared)
            result.linked += 1
        }
        for place in stale {
            guard !claudeRunning() else { throw ClaudeDataLayout.Failure.inUse(place.path) }
            try fm.removeItem(at: place)   // the link only; what it pointed to is gone
            try fm.createSymbolicLink(at: place, withDestinationURL: shared)
            result.repaired += 1
        }
        for place in missing where !exists(place) {
            guard !claudeRunning() else { throw ClaudeDataLayout.Failure.inUse(place.path) }
            try fm.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createSymbolicLink(at: place, withDestinationURL: shared)
            result.linked += 1
        }
        return result
    }

    /// Turns every link to the shared folder back into an ordinary folder holding a copy of the
    /// shared sessions. The shared folder stays.
    @discardableResult
    func unshare(_ folders: [URL]) throws -> Int {
        var count = 0
        let linked = places(in: folders).filter { isShared($0) || isStale($0) }
        guard !linked.isEmpty else { return 0 }
        try checkClosed(linked)
        for place in linked {
            guard !claudeRunning() else { throw ClaudeDataLayout.Failure.inUse(place.path) }
            let copy = place.deletingLastPathComponent().appendingPathComponent(".sluice-\(UUID().uuidString)", isDirectory: true)
            try fm.copyItem(at: shared, to: copy)
            try fm.removeItem(at: place)   // the link only
            try fm.moveItem(at: copy, to: place)
            count += 1
        }
        return count
    }

    /// Moves `source`'s items into `destination`. On the same name: folders merge item by item,
    /// the archive index and the scheduled tasks take both lists, a session entry keeps the more
    /// recent activity, any other file the newer one; what is not kept goes to `aside` (a list
    /// already merged goes there too but is not counted as set aside).
    private func merge(_ source: URL, into destination: URL, aside: URL, result: inout Result) throws {
        for name in ((try? fm.contentsOfDirectory(atPath: source.path)) ?? []).sorted() {
            let from = source.appendingPathComponent(name), to = destination.appendingPathComponent(name)
            if !exists(to) {
                try fm.moveItem(at: from, to: to)
                result.moved += 1
                continue
            }
            if isFolder(from) && isFolder(to) {
                try merge(from, into: to, aside: aside.appendingPathComponent(name, isDirectory: true), result: &result)
                if (try? fm.contentsOfDirectory(atPath: from.path))?.isEmpty == true { try fm.removeItem(at: from) }
                continue
            }
            if let merged = Self.mergedList(name, from, to) {
                try write(merged, to: to)
                try setAside(from, in: aside, result: &result, counted: false)
                continue
            } else if newer(from, than: to) {
                // The one here is older: set it aside and take the newer.
                try setAside(to, in: aside, result: &result)
                try fm.moveItem(at: from, to: to)
                result.moved += 1
                continue
            }
            try setAside(from, in: aside, result: &result)
        }
    }

    private func setAside(_ item: URL, in folder: URL, result: inout Result, counted: Bool = true) throws {
        if counted { result.setAside += 1 }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var target = folder.appendingPathComponent(item.lastPathComponent)
        while exists(target) { target = folder.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(item.lastPathComponent)") }
        try fm.moveItem(at: item, to: target)
    }

    /// `from` is more recent than `to`: by the session's last activity for entries, else by
    /// modification date.
    private func newer(_ from: URL, than to: URL) -> Bool {
        if from.lastPathComponent.hasPrefix("local_"), let a = Self.activity(from), let b = Self.activity(to) { return a > b }
        return modified(from) > modified(to)
    }

    static func activity(_ entry: URL) -> Double? {
        guard let data = try? Data(contentsOf: entry),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return (json["lastActivityAt"] as? NSNumber)?.doubleValue
    }

    /// Two copies of a list file in one, or nil when the file is not one of them or either copy
    /// is not in the expected shape (then the newer copy wins as for any file).
    /// - `archived-sessions.idx`: both `archived` lists.
    /// - `scheduled-tasks.json`: both `scheduledTasks` lists (one task per `id`, else per
    ///   content), and both `recordedSkips`.
    /// Other fields come from both, the destination's version where both have one.
    static func mergedList(_ name: String, _ from: URL, _ to: URL) -> Data? {
        func read(_ url: URL) -> [String: Any]? {
            (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
        guard let theirs = read(from), var mine = read(to) else { return nil }
        func union(_ key: String, identity: (Any) -> String?) -> Bool {
            if theirs[key] == nil { return true }
            guard let other = theirs[key] as? [Any], let own = (mine[key] ?? [Any]()) as? [Any] else { return false }
            var seen = Set<String>()
            var list: [Any] = []
            for item in own + other {
                guard let id = identity(item) else { return false }
                if seen.insert(id).inserted { list.append(item) }
            }
            mine[key] = list
            return true
        }
        switch name {
        case archiveIndex:
            guard union("archived", identity: { $0 as? String }) else { return nil }
        case scheduledTasks:
            let identity: (Any) -> String? = { item in
                if let id = (item as? [String: Any])?["id"] as? String { return "id:" + id }
                return (try? JSONSerialization.data(withJSONObject: item, options: [.sortedKeys, .fragmentsAllowed]))
                    .map { "json:" + String(decoding: $0, as: UTF8.self) }
            }
            guard union("scheduledTasks", identity: identity) else { return nil }
            if let other = theirs["recordedSkips"] {
                guard let skips = other as? [String: Any], let own = (mine["recordedSkips"] ?? [String: Any]()) as? [String: Any] else { return nil }
                mine["recordedSkips"] = own.merging(skips) { kept, _ in kept }
            }
        default:
            return nil
        }
        // A field only the other copy has is kept too.
        for (key, value) in theirs where mine[key] == nil { mine[key] = value }
        return try? JSONSerialization.data(withJSONObject: mine, options: [.prettyPrinted, .sortedKeys])
    }

    /// Written whole beside the target, then swapped in.
    private func write(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".sluice-\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        do { _ = try fm.replaceItemAt(url, withItemAt: temporary) }
        catch { try? fm.removeItem(at: temporary); throw error }
    }

    private func children(_ url: URL) -> [URL] {
        ((try? fm.contentsOfDirectory(atPath: url.path)) ?? []).sorted().map { url.appendingPathComponent($0) }
    }
    private func isLink(_ url: URL) -> Bool {
        (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil
    }
    private func isFolder(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values?.isDirectory == true && values?.isSymbolicLink != true
    }
    private func exists(_ url: URL) -> Bool {
        fm.fileExists(atPath: url.path) || isLink(url)
    }
    private func modified(_ url: URL) -> Date {
        ((try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date) ?? .distantPast
    }

    /// An account or organization id: one path component, no dot (so no hidden or temporary names).
    static func isName(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 128 && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}
