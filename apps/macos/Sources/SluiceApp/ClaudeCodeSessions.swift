import Foundation

/// One list of Claude desktop Code sessions for every saved account, so a session left when one
/// account runs out continues on another.
///
/// Claude lists the Code sessions of the account and organization signed in, from
/// `claude-code-sessions/<account>/<organization>/` in the folder it opened (`local_<id>.json`
/// entries, `deleted_<id>` marks, `archived-sessions.idx`, …). The conversations themselves are
/// in `~/.claude/projects`, shared by every account already.
///
/// Claude keeps that place private: it writes there only through real folders. Below its data
/// folder no symbolic link is followed for writing (`mkdirPrivate` opens the folder with
/// `O_NOFOLLOW` and refuses a link as a planted path), files with more than one hard link are
/// refused, and every save is written beside the file and renamed over it. So the list cannot be
/// shared by pointing places at one folder; it is never linked. Instead the one list *moves*:
/// with Claude closed, right before it opens a folder, every account's place is gathered into
/// that folder's place (its home) as real folders and files. Claude then reads and writes it as
/// its own, and the next switch gathers it into the next account's folder. Only one account is
/// open at a time, so one copy suffices.
///
/// The home is the place of the account last signed in to that folder (`config.json`,
/// `lastKnownAccountUuid`) under its organization (the place already there, else the one
/// organization Claude keeps settings for, `dxt:allowlistEnabled:<organization>`). A folder
/// never signed in, or with no single organization, has no home yet: the list then waits in
/// `Claude Accounts/.code-sessions` and is gathered from there next time.
///
/// Gathering is renames on one volume: when the home is empty the list moves in whole, else item
/// by item; an item already there under the same name is merged (`archived-sessions.idx`,
/// `scheduled-tasks.json`), or the more recent kept and the other set aside in
/// `Claude Accounts/.code-sessions-set-aside/`; an identical copy is the same item and dropped
/// (as when an earlier version gave every account a copy of one list). Nothing else is removed. Before a place is first
/// gathered, a whole copy of it is kept in `.code-sessions-set-aside/before-gathering/`. Each
/// step is a rename that leaves the list whole, so an interrupted gathering is finished by the
/// next. Links an earlier version made (to a `Claude Accounts/.code-sessions`) are removed; what
/// they pointed at is gathered like any place. Turned off, every place stays where it is.
struct ClaudeCodeSessions {
    struct Result: Equatable {
        /// Places whose list was gathered into the home.
        var gathered = 0
        /// Items moved into the home.
        var moved = 0
        /// Items kept aside because the home had a more recent one.
        var setAside = 0
        /// Items identical to the one already home, dropped as the same item twice.
        var duplicates = 0
        /// Places copied to `before-gathering` before their first gathering.
        var backedUp = 0
        /// Links from an earlier version removed.
        var unlinked = 0
    }

    /// On by default; off with `defaults write dev.sluice.Sluice claudeDesktop.carryCodeSessions -bool false`.
    /// A new name: 2.0.6's `claudeDesktop.shareCodeSessions` was turned off to undo its links,
    /// which this version does by itself, so that setting is not carried over.
    static let enabledKey = "claudeDesktop.carryCodeSessions"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    static let archiveIndex = "archived-sessions.idx"
    static let scheduledTasks = "scheduled-tasks.json"
    static let sessionsFolder = "claude-code-sessions"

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
    /// Where the list waits while no folder has a home for it.
    var staging: URL { accounts.appendingPathComponent(".code-sessions", isDirectory: true) }
    var aside: URL { accounts.appendingPathComponent(".code-sessions-set-aside", isDirectory: true) }
    var backups: URL { aside.appendingPathComponent("before-gathering", isDirectory: true) }

    /// Where a place's copy from before its first gathering is kept.
    func backup(of place: URL) -> URL {
        if place.standardizedFileURL.path == staging.standardizedFileURL.path {
            return backups.appendingPathComponent("waiting", isDirectory: true)
        }
        return backups.appendingPathComponent(place.deletingLastPathComponent().lastPathComponent, isDirectory: true)
            .appendingPathComponent(place.lastPathComponent, isDirectory: true)
    }

    /// The account folder a place is in (`<folder>/claude-code-sessions/<account>/<organization>`).
    private func folder(of place: URL) -> URL {
        place.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// Every `claude-code-sessions/<account>/<organization>` in the folders, as folder or link.
    func places(in folders: [URL]) -> [URL] {
        folders.flatMap { folder -> [URL] in
            let root = folder.appendingPathComponent(Self.sessionsFolder, isDirectory: true)
            return children(root).filter { isFolder($0) && Self.isName($0.lastPathComponent) }.flatMap { account in
                children(account).filter { Self.isName($0.lastPathComponent) && (isFolder($0) || isLink($0)) }
            }
        }
    }

    /// The place Claude will list for the folder: its last account's, under its organization.
    /// Nil when that cannot be told (never signed in, several organizations and no place).
    func home(in folder: URL) -> URL? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("config.json")),
              let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let account = config["lastKnownAccountUuid"] as? String, Self.isName(account) else { return nil }
        let base = folder.appendingPathComponent("\(Self.sessionsFolder)/\(account)", isDirectory: true)
        let prefix = "dxt:allowlistEnabled:"
        let organizations = Set(config.keys.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }.filter(Self.isName))
        let present = children(base).filter { Self.isName($0.lastPathComponent) && (isFolder($0) || isLink($0)) }
        if present.count == 1 { return present[0] }
        if !present.isEmpty {
            let known = present.filter { organizations.contains($0.lastPathComponent) }
            return known.count == 1 ? known[0] : nil
        }
        return organizations.count == 1 ? base.appendingPathComponent(organizations.first!, isDirectory: true) : nil
    }

    /// A link an earlier version made: to a `Claude Accounts/.code-sessions`, here or under
    /// another home folder.
    func isOurLink(_ place: URL) -> Bool {
        guard let target = try? fm.destinationOfSymbolicLink(atPath: place.path) else { return false }
        let url = URL(fileURLWithPath: target).standardizedFileURL
        return url.lastPathComponent == staging.lastPathComponent
            && url.deletingLastPathComponent().lastPathComponent == accounts.lastPathComponent
    }

    /// Refuses before anything changes when Claude, or anything run from these folders, is running.
    private func checkClosed(_ folders: [URL]) throws {
        guard !claudeRunning() else { throw ClaudeDataLayout.Failure.inUse(folders.first?.path ?? support.path) }
        var seen = Set<String>()
        for folder in folders where seen.insert(folder.standardizedFileURL.path).inserted {
            if inUse(folder) { throw ClaudeDataLayout.Failure.inUse(folder.path) }
        }
    }

    /// Gathers every account's list into the place Claude will list for `folder` (the folder it
    /// opens next), as real folders; removes links left by an earlier version.
    @discardableResult
    func gather(into folder: URL, from folders: [URL]) throws -> Result {
        var result = Result()
        let all = folders.contains { $0.standardizedFileURL.path == folder.standardizedFileURL.path } ? folders : folders + [folder]
        let home = home(in: folder) ?? staging
        let homePath = home.standardizedFileURL.path
        let found = places(in: all)
        if isLink(home), !isOurLink(home) { throw ClaudeDataLayout.Failure.conflict(home.path) }
        var links = found.filter(isOurLink)
        if isOurLink(home), !links.contains(where: { $0.standardizedFileURL.path == homePath }) { links.append(home) }
        var sources = found.filter { isFolder($0) && $0.standardizedFileURL.path != homePath }.sorted { $0.path < $1.path }
        if isFolder(staging), staging.standardizedFileURL.path != homePath { sources.insert(staging, at: 0) }
        guard !(links.isEmpty && sources.isEmpty) else { return result }
        try checkClosed((found + [home]).filter { $0.standardizedFileURL.path != staging.standardizedFileURL.path }.map(self.folder(of:)) + [folder])

        // A whole copy of each list before it is first gathered, the home's included.
        for place in sources + (isFolder(home) ? [home] : []) where !exists(backup(of: place)) {
            let copy = backup(of: place)
            try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.copyItem(at: place, to: copy)
            result.backedUp += 1
        }
        for link in links {
            guard !claudeRunning() else { throw ClaudeDataLayout.Failure.inUse(link.path) }
            try fm.removeItem(at: link)   // the link only; what it pointed at is gathered below
            result.unlinked += 1
        }
        let batch = aside.appendingPathComponent(Self.stamp(now()), isDirectory: true)
        for source in sources {
            guard !claudeRunning() else { throw ClaudeDataLayout.Failure.inUse(source.path) }
            if !exists(home) {
                // The usual case: the list moves in whole, one rename.
                try fm.createDirectory(at: home.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                result.moved += children(source).count
                try fm.moveItem(at: source, to: home)
            } else {
                let keep = batch.appendingPathComponent(source.deletingLastPathComponent().lastPathComponent, isDirectory: true)
                    .appendingPathComponent(source.lastPathComponent, isDirectory: true)
                try merge(source, into: home, aside: keep, result: &result)
                // Everything has moved out; an empty folder is all that is removed.
                guard (try? fm.contentsOfDirectory(atPath: source.path))?.isEmpty == true else {
                    throw ClaudeDataLayout.Failure.conflict(source.path)
                }
                try fm.removeItem(at: source)
            }
            result.gathered += 1
        }
        return result
    }

    /// Turned off: removes links an earlier version made, each place becoming an ordinary folder
    /// holding a copy of the list they pointed at. Nothing is gathered.
    @discardableResult
    func separate(_ folders: [URL]) throws -> Int {
        let linked = places(in: folders).filter(isOurLink)
        guard !linked.isEmpty else { return 0 }
        try checkClosed(linked.map(folder(of:)))
        for place in linked {
            guard !claudeRunning() else { throw ClaudeDataLayout.Failure.inUse(place.path) }
            let copy = place.deletingLastPathComponent().appendingPathComponent(".sluice-\(UUID().uuidString)", isDirectory: true)
            if isFolder(staging) { try fm.copyItem(at: staging, to: copy) }
            else { try fm.createDirectory(at: copy, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
            try fm.removeItem(at: place)   // the link only
            try fm.moveItem(at: copy, to: place)
        }
        return linked.count
    }

    /// Moves `source`'s items into `destination`. On the same name: identical files are one item
    /// (the copy in `source` is dropped; a whole copy of the place was kept before its first
    /// gathering), folders merge item by item,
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
            if !isFolder(from), !isFolder(to), !isLink(from), !isLink(to), fm.contentsEqual(atPath: from.path, andPath: to.path) {
                // The same item twice (copies of one list): the one already home stands for both.
                try fm.removeItem(at: from)
                result.duplicates += 1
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

/// Claude's own record of Code sessions it could not save (`main.log`: `[error] Failed to save
/// session …`). Claude carries on without a word when a save fails, and the session is missing
/// from the list once Claude restarts, so Sluice reads the log after Claude opens and quits.
enum ClaudeSessionSaveLog {
    static var file: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Claude/main.log")
    }
    static let checkedKey = "claudeDesktop.sessionSavesCheckedAt"

    /// Lines reporting a failed save logged at or after `since` (local time, as Claude writes).
    static func failures(in text: String, since: Date) -> [String] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return text.split(separator: "\n").compactMap { line -> String? in
            guard line.contains("[error] Failed to save session"), line.count > 19,
                  let date = formatter.date(from: String(line.prefix(19))), date >= since else { return nil }
            return String(line.prefix(400))
        }
    }

    /// The end of the log (at most the last 4 MB).
    static func tail(of url: URL = file) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 4_000_000 ? size - 4_000_000 : 0)
        return (try? handle.readToEnd()).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Posts one notice for failures since the last check, then moves the check forward.
    @MainActor
    static func check() async {
        let defaults = UserDefaults.standard
        let since = defaults.object(forKey: checkedKey) as? Date ?? .now.addingTimeInterval(-86_400)
        let now = Date.now
        let found = await Task.detached(priority: .utility) { tail().map { failures(in: $0, since: since) } ?? [] }.value
        defaults.set(now, forKey: checkedKey)
        guard let last = found.last else { return }
        AppEvents.shared.post(NoticeCatalog.claudeSessionsUnsaved(found.count, raw: last))
    }
}
