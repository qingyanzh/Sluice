import Foundation
import UniformTypeIdentifiers

/// One line of the rewrite page's table: an entry of the profile, or the head of its kind.
struct RewriteRow: Identifiable, Equatable {
    /// The entry's words without its switch, so a row stays itself when it is switched or moved.
    let id: String
    let kind: RewriteEntry.Kind
    /// The entry's line in the profile; nil for a head.
    let line: Int?
    let raw: String
    /// Nil when the page cannot read the line: shown as written, and edited in the profile.
    let entry: RewriteEntry?
    let enabled: Bool
    var count = 0
    var isHead: Bool { line == nil }
}

/// The rewrite sections as text: every change touches only the lines it is about.
enum RewriteRules {
    /// The entries under a head for each kind that has any.
    static func rows(in text: String) -> [RewriteRow] {
        let document = ProfilePageConfig(text: text)
        return RewriteEntry.Kind.allCases.flatMap { kind -> [RewriteRow] in
            var seen: [String: Int] = [:]
            let rows = document.entries(in: kind.rawValue).map { entry -> RewriteRow in
                let words = switched(entry.value, kind: kind, on: true)
                seen[words, default: 0] += 1
                let parsed = RewriteEntry(kind: kind, line: entry.value)
                return RewriteRow(id: "\(kind.rawValue)|\(seen[words]!)|\(words)", kind: kind, line: entry.id, raw: entry.value, entry: parsed,
                                  enabled: parsed?.enabled ?? (words == entry.value))
            }
            return rows.isEmpty ? [] : [RewriteRow(id: kind.rawValue, kind: kind, line: nil, raw: "", entry: nil, enabled: true, count: rows.count)] + rows
        }
    }

    /// `raw` switched on or off: `[Map Local]` has named options and takes the switch as one; the
    /// others lead with it (`src/rewrite.rs`).
    static func switched(_ raw: String, kind: RewriteEntry.Kind, on: Bool) -> String {
        guard kind == .local else { return (on ? "" : "enabled=false ") + RewriteEntry.unswitched(raw).rest }
        guard let space = raw.firstIndex(where: \.isWhitespace), let options = MapLocalOptions(String(raw[space...])) else { return raw }
        let kept = options.parts.filter { ProfilePageConfig.keyValue($0)?.0 != "enabled" }
        if on, kept.count == options.parts.count { return raw }
        guard options.spaced else { return raw[..<space] + " " + kept.joined(separator: ",") + (on ? "" : ", enabled=false") }
        // One option alone would be read in the other spelling.
        return ([String(raw[..<space])] + kept + (on ? kept.count == 1 ? ["enabled=true"] : [] : ["enabled=false"])).joined(separator: " ")
    }

    static func setting(_ rows: [RewriteRow], on: Bool, in text: String) -> String {
        var document = StructuredConfig(text)
        document.replaceEntries(rows.compactMap { row in row.line.map { ($0, switched(row.raw, kind: row.kind, on: on)) } })
        return document.serialise()
    }

    static func removing(_ rows: [RewriteRow], in text: String) -> String {
        var document = StructuredConfig(text)
        document.removeEntries(at: Set(rows.compactMap(\.line)))
        return document.serialise()
    }

    /// The profile with `moving` put above the row at `gap`; nil when they cannot go there (another
    /// kind's rows) or would not move.
    static func moved(_ moving: Set<RewriteRow.ID>, to gap: Int, rows: [RewriteRow], in text: String) -> String? {
        let chosen = rows.filter { moving.contains($0.id) }
        guard let kind = chosen.first?.kind, chosen.allSatisfy({ $0.kind == kind && !$0.isHead }),
              let first = rows.firstIndex(where: { $0.kind == kind && !$0.isHead }), let last = rows.lastIndex(where: { $0.kind == kind }),
              (first...last + 1).contains(gap) else { return nil }
        let above = rows[first..<gap].last { !moving.contains($0.id) }
        let below = rows[gap..<max(gap, last + 1)].first { !moving.contains($0.id) }
        // The same order is no move, though a comment between the lines would be passed.
        let stay = rows[first...last].map(\.id)
        let next = rows[first..<gap].filter { !moving.contains($0.id) } + chosen + rows[gap..<max(gap, last + 1)].filter { !moving.contains($0.id) }
        guard next.map(\.id) != stay else { return nil }
        var document = StructuredConfig(text)
        let lines = Set(chosen.compactMap(\.line))
        let changed = if let below { document.moveLines(lines, before: below.line, in: kind.rawValue) }
            else if let above { document.moveLines(lines, after: above.line, in: kind.rawValue) } else { false }
        return changed ? document.serialise() : nil
    }

    /// One place up or down within its kind.
    static func stepped(_ id: RewriteRow.ID, by step: Int, rows: [RewriteRow], in text: String) -> String? {
        rows.firstIndex { $0.id == id }.flatMap { moved([id], to: step < 0 ? $0 - 1 : $0 + 2, rows: rows, in: text) }
    }
}

/// What an address turns into when a rewrite is made from a request.
struct RewriteAddress: Equatable {
    enum Scope: Hashable { case path, host }
    /// `https://host:port`, and the path after it without its query.
    let origin: String
    let path: String

    init?(_ url: String) {
        let address = url.prefix { $0 != "?" && $0 != "#" }
        guard let scheme = address.range(of: "://"), !address.contains(where: \.isWhitespace) else { return nil }
        let slash = address[scheme.upperBound...].firstIndex(of: "/") ?? address.endIndex
        guard slash > scheme.upperBound else { return nil }
        origin = String(address[..<slash])
        path = slash == address.endIndex ? "/" : String(address[slash...])
    }

    /// The path with any query, or everything on the host.
    func pattern(_ scope: Scope) -> String {
        scope == .host ? "^" + Self.escaped(origin) + "/(.*)" : "^" + Self.escaped(origin + path) + "(\\?.*)?$"
    }
    /// The same address, for people to change; `$` starts a capture group there.
    func replacement(_ scope: Scope) -> String {
        origin + (scope == .host ? "/" : path.replacingOccurrences(of: "$", with: "$$")) + "$1"
    }
    private static func escaped(_ text: String) -> String {
        text.reduce(into: "") { out, char in
            if "\\.+*?()|[]{}^$".contains(char) { out.append("\\") }
            out.append(char)
        }
    }
}

/// The files `[Map Local]` answers with, kept beside the profile so that its entries name them by a
/// relative path.
enum RewriteFiles {
    static let folder = "Map Local"

    /// `api.example.com-items.json`: only characters that need no quoting anywhere.
    static func name(for address: RewriteAddress, contentType: String?) -> String {
        let host = address.origin.components(separatedBy: "://").last ?? ""
        let last = address.path.split(separator: "/").last.map(String.init) ?? "index"
        let words = "\(host)-\(last)".map { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) ? $0 : "-" }
        var name = String(words.suffix(80)).trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        if !last.contains("."), let type = contentType?.prefix(while: { $0 != ";" }), let ending = UTType(mimeType: type.trimmingCharacters(in: .whitespaces))?.preferredFilenameExtension {
            name += "." + ending
        }
        return name
    }

    /// Writes `data` under `name`, or `name 2`, `name 3`… when taken; an existing file is never replaced.
    static func write(_ data: Data, name: String, profile: String) throws -> URL {
        let directory = URL(fileURLWithPath: profile).deletingLastPathComponent().appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = (name as NSString).deletingPathExtension, ending = (name as NSString).pathExtension
        for number in 1...999 {
            let file = directory.appendingPathComponent((number == 1 ? base : "\(base) \(number)") + (ending.isEmpty ? "" : "." + ending))
            do {
                try data.write(to: file, options: .withoutOverwriting)
                return file
            } catch CocoaError.fileWriteFileExists { continue }
        }
        throw CocoaError(.fileWriteFileExists)
    }
}

/// A rewrite being made or edited, against the profile it was opened from. The panel makes one from
/// a request and shows `RewriteEditorSheet`.
struct RewriteEdit: Identifiable {
    let id = UUID()
    /// The entry's line; nil for a new one.
    var line: Int?
    var entry: RewriteEntry
    let snapshot: String
    let path: String
    /// Map Remote: a URL rewrite that sends the request to another address.
    var remote = false
    /// The request it was made from.
    var address: RewriteAddress?
    /// The recorded response body, to be written to a file on save.
    var recorded: (data: Data, name: String)?
    /// Why the recorded response could not be used.
    var notice: String?
    /// The request it was made from, for a test.
    var sample = RewriteSample()

    init(line: Int? = nil, entry: RewriteEntry, snapshot: String, path: String, remote: Bool = false) {
        self.line = line; self.entry = entry; self.snapshot = snapshot; self.path = path; self.remote = remote
        if remote { self.entry.action = "header" }
    }

    /// 本地映射 from a request: its address, and its response's status, type and body.
    static func mapLocal(_ exchange: HTTPExchange, snapshot: String, path: String) -> RewriteEdit {
        var edit = RewriteEdit(entry: RewriteEntry(kind: .local), snapshot: snapshot, path: path)
        edit.address = RewriteAddress(exchange.url)
        edit.sample = RewriteSample(exchange)
        edit.entry.pattern = edit.address?.pattern(.path) ?? ""
        if let status = exchange.status, (200...999).contains(status) { edit.entry.status = String(status) }
        let type = exchange.responseHeaders.first { $0.name.lowercased() == "content-type" }?.value.replacingOccurrences(of: "\"", with: "")
        // `|` separates headers in the entry.
        if let type, !type.contains("|"), ProfilePageConfig.singleLine(type) { edit.entry.headers = "Content-Type:\(type)" }
        guard let body = exchange.responseBody else {
            edit.notice = L("没有记录响应正文，填写要返回的内容或选择文件")
            return edit
        }
        if body.isEmpty { return edit }
        if body.dropped || body.truncated {
            edit.notice = L("响应正文过大或已让出内存，没有完整记录，填写要返回的内容或选择文件")
        } else if body.isOpaque {
            edit.notice = L("响应正文经过压缩且无法解开，填写要返回的内容或选择文件")
        } else if let address = edit.address {
            edit.entry.dataType = "file"
            edit.recorded = (body.data, RewriteFiles.name(for: address, contentType: type))
        }
        return edit
    }

    /// 远程映射 from a request: its address on both sides, for the new one to be typed over.
    static func mapRemote(_ exchange: HTTPExchange, snapshot: String, path: String) -> RewriteEdit {
        var edit = RewriteEdit(entry: RewriteEntry(kind: .url), snapshot: snapshot, path: path, remote: true)
        edit.address = RewriteAddress(exchange.url)
        edit.sample = RewriteSample(exchange)
        edit.rescope(.path)
        return edit
    }

    mutating func rescope(_ scope: RewriteAddress.Scope) {
        guard let address else { return }
        entry.pattern = address.pattern(scope)
        if remote { entry.replacement = address.replacement(scope) }
    }

    /// Still the request's own address on both sides: nothing is wrong yet, the new one is to be typed.
    var awaitsAddress: Bool {
        guard remote, let address else { return false }
        return [.path, .host].contains { address.replacement($0) == entry.replacement }
    }

    /// The entry as the core tries it before it is saved; a recorded body goes along, not yet a file.
    var draft: RewriteSample.Draft {
        var entry = entry
        entry.enabled = true
        if let recorded { entry.dataType = "base64"; entry.data = recorded.data.base64EncodedString() }
        let replaces = line.flatMap { line in ProfilePageConfig(text: snapshot).entries(in: entry.kind.rawValue).first { $0.id == line }?.value }
        return .init(section: entry.kind.rawValue, entry: entry.line, replaces: replaces)
    }

    /// What keeps it from being saved. A recorded body gets its file's name on save.
    var problem: String? {
        if awaitsAddress { return L("将替换 URL 改为新的地址") }
        var entry = entry
        if recorded != nil { entry.data = RewriteFiles.folder }
        return entry.problem
    }
}

extension Core {
    /// Writes the entry into the profile it was opened from, its recorded body to a file first (the
    /// check before saving reads it); the file goes again when the profile is not saved.
    func saveRewrite(_ edit: RewriteEdit) async -> String? {
        guard configPath == edit.path, readConfig() == edit.snapshot, canChangeProfile else { return L("配置已切换、更新或正在应用，关闭后重新编辑") }
        var entry = edit.entry, file: URL?
        if let recorded = edit.recorded {
            do { file = try RewriteFiles.write(recorded.data, name: recorded.name, profile: edit.path) } catch { return error.localizedDescription }
            entry.data = RewriteFiles.folder + "/" + file!.lastPathComponent
        }
        let text = ProfilePageConfig(text: edit.snapshot).setting(entry.line, at: edit.line, in: entry.kind.rawValue)
        let failure = await saveConfig(text, expected: edit.snapshot, undo: .named(edit.line == nil ? "添加重写" : "编辑重写"))
        if failure != nil, let file, readConfig() != text { try? FileManager.default.removeItem(at: file) }
        return failure
    }
}
