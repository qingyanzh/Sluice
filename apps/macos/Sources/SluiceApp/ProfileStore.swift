import Foundation

/// File names are profile names plus `.conf` (case-insensitive). All file
/// operations stay in this directory; existing extension spelling is preserved.
final class ProfileStore {
    static let activeNameKey = "activeProfileName"
    let baseDirectory: URL
    private let defaults: UserDefaults
    private let files = FileManager.default
    private(set) var activeName: String

    enum StoreError: LocalizedError {
        case invalidName, duplicateName, missingProfile, activeProfile

        var errorDescription: String? {
            switch self {
            case .invalidName: "名称不能为空，不能以点开头或结尾，不能包含路径或特殊字符，不能以 .conf 结尾（扩展名自动添加）"
            case .duplicateName: "已存在同名配置，请使用其他名称"
            case .missingProfile: "找不到这个配置文件，请刷新列表"
            case .activeProfile: "不能删除当前使用的配置，请先切换到其他配置"
            }
        }
    }

    /// With no profile yet, the first one (`Default`) is a copy of `seed`, by default the
    /// `sluice.conf` beside the profiles directory.
    init(baseDirectory: URL, defaults: UserDefaults = .standard, seed source: URL? = nil) throws {
        self.baseDirectory = baseDirectory
        self.defaults = defaults
        activeName = ""
        try files.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        if try names().isEmpty {
            try validateAvailableName("Default")
            let source = source ?? baseDirectory.deletingLastPathComponent().appendingPathComponent("sluice.conf")
            // Copy the bytes rather than the file entry, so even a symlink becomes an
            // independent profile. The original is never modified.
            try Data(contentsOf: source).write(to: url(for: "Default"), options: .withoutOverwriting)
        }
        let available = try names()
        let saved = defaults.string(forKey: Self.activeNameKey)
        guard let selected = available.first(where: { $0 == saved }) ?? available.first else {
            throw StoreError.missingProfile
        }
        activeName = selected
        defaults.set(activeName, forKey: Self.activeNameKey)
    }

    static func validateName(_ name: String) throws {
        let forbidden = CharacterSet(charactersIn: "/\\:<>\"|?*").union(.controlCharacters)
        guard !name.isEmpty, name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.hasPrefix("."), !name.hasSuffix("."),
              !name.lowercased().hasSuffix(".conf"), name.utf8.count <= 240,
              name.rangeOfCharacter(from: forbidden) == nil else { throw StoreError.invalidName }
    }

    private func profileFiles() throws -> [URL] {
        try files.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            .filter { url in
                guard url.pathExtension.lowercased() == "conf",
                      (try? Self.validateName(url.deletingPathExtension().lastPathComponent)) != nil else { return false }
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                return values.isRegularFile == true && values.isSymbolicLink != true
            }
            .sorted {
                if ($0.pathExtension == "conf") != ($1.pathExtension == "conf") { return $0.pathExtension == "conf" }
                return $0.lastPathComponent < $1.lastPathComponent
            }
    }

    func names() throws -> [String] {
        Array(Set(try profileFiles().map { $0.deletingPathExtension().lastPathComponent }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func url(for name: String) -> URL {
        let filename = (try? profileFiles())?.first { $0.deletingPathExtension().lastPathComponent == name }?.lastPathComponent
        return baseDirectory.appendingPathComponent(filename ?? name + ".conf")
    }

    func selectionsURL(for name: String) -> URL { url(for: name).appendingPathExtension("selections.json") }
    /// The core's record of which server each chosen node is (see `SelectionFiles`).
    func selectionNodesURL(for name: String) -> URL { url(for: name).appendingPathExtension("selection-nodes.json") }
    /// Files kept beside a profile that follow it when it is copied, renamed or deleted.
    func stateURLs(for name: String) -> [URL] { [selectionsURL(for: name), selectionNodesURL(for: name), url(for: name).appendingPathExtension("node-regions.json")] }

    func validateAvailableName(_ name: String) throws {
        try Self.validateName(name)
        let filename = name + ".conf"
        guard try !files.contentsOfDirectory(atPath: baseDirectory.path).contains(where: {
            $0.caseInsensitiveCompare(filename) == .orderedSame
        }) else { throw StoreError.duplicateName }
    }

    private func existingURL(_ name: String) throws -> URL {
        try Self.validateName(name)
        guard try names().contains(name) else { throw StoreError.missingProfile }
        return url(for: name)
    }

    func create(name: String, contents: String) throws {
        try validateAvailableName(name)
        try Data(contents.utf8).write(to: url(for: name), options: .withoutOverwriting)
    }

    func duplicate(_ name: String, as newName: String,
                   publish: (Data?, URL) throws -> Void = { try ProfileFileEdits.write($0, to: $1) }) throws {
        let source = try existingURL(name)
        try validateAvailableName(newName)
        let pairs = [(source, url(for: newName))] + Array(zip(stateURLs(for: name), stateURLs(for: newName)))
        // Even an orphaned target sidecar belongs to the user, not this operation.
        // Refuse all conflicts before writing rather than deleting targets during rollback.
        let changes = try pairs.compactMap { from, to -> ProfileFileEdits.Change? in
            guard try ProfileFileEdits.read(to) == nil else { throw StoreError.duplicateName }
            guard let data = try ProfileFileEdits.read(from) else { return nil }
            return .init(url: to, original: nil, updated: data)
        }
        try ProfileFileEdits.apply(changes, publish: publish)
    }

    func read(_ name: String) throws -> String {
        try String(contentsOf: existingURL(name), encoding: .utf8)
    }

    func replace(_ name: String, contents: String, expected: String) throws {
        let destination = try existingURL(name)
        guard try String(contentsOf: destination, encoding: .utf8) == expected else {
            throw APIError(message: "目标配置已被其他操作修改，未覆盖，请刷新后重试")
        }
        ProfileHistory.record(previous: expected, of: destination)
        try contents.write(to: destination, atomically: true, encoding: .utf8)
    }

    func rename(_ name: String, to newName: String) throws {
        let source = try existingURL(name)
        if name == newName { return }
        try validateAvailableName(newName)
        // Resolved before the move: they follow the profile's actual file name (`Travel.CONF`),
        // which cannot be found once that file has gone.
        let fromState = stateURLs(for: name), toState = stateURLs(for: newName)
        try files.moveItem(at: source, to: url(for: newName))
        var moved: [(URL, URL)] = []
        do {
            for (from, to) in zip(fromState, toState) where files.fileExists(atPath: from.path) {
                try files.moveItem(at: from, to: to)
                moved.append((from, to))
            }
        } catch {
            for (from, to) in moved { try? files.moveItem(at: to, to: from) }
            try? files.moveItem(at: url(for: newName), to: source)
            throw error
        }
        if activeName == name {
            activeName = newName
            defaults.set(newName, forKey: Self.activeNameKey)
        }
    }

    func delete(_ name: String,
                publish: (Data?, URL) throws -> Void = { try ProfileFileEdits.write($0, to: $1) }) throws {
        let source = try existingURL(name)
        guard name != activeName else { throw StoreError.activeProfile }
        let changes = try (stateURLs(for: name) + [source]).compactMap { url -> ProfileFileEdits.Change? in
            guard let original = try ProfileFileEdits.read(url) else { return nil }
            return .init(url: url, original: original, updated: nil)
        }
        try ProfileFileEdits.apply(changes, publish: publish)
    }

    func activate(_ name: String) throws {
        let source = try existingURL(name)
        // The editor and core both require a readable UTF-8 configuration.
        _ = try String(contentsOf: source, encoding: .utf8)
        activeName = name
        defaults.set(name, forKey: Self.activeNameKey)
    }
}

/// The core's state beside a profile: `<profile>.selections.json` (group → chosen option)
/// and `<profile>.selection-nodes.json` (chosen node → which server it is).
struct SelectionFiles {
    let config: URL
    var selections: URL { config.appendingPathExtension("selections.json") }
    var nodes: URL { config.appendingPathExtension("selection-nodes.json") }

    /// Renames groups and options in both files, as when a subscription or a managed
    /// profile's groups get new names. Missing files are left alone.
    func changes(_ map: (String) -> String) throws -> [ProfileFileEdits.Change] {
        try [selections, nodes].compactMap { url in
            let original = try ProfileFileEdits.read(url)
            guard let original else { return nil }
            let saved = try JSONDecoder().decode([String: String].self, from: original)
            let renamed = Dictionary(saved.map { (map($0.key), url == selections ? map($0.value) : $0.value) }, uniquingKeysWith: { _, last in last })
            return ProfileFileEdits.Change(url: url, original: original, updated: try JSONEncoder().encode(renamed))
        }
    }

    func rename(_ map: (String) -> String) throws {
        try ProfileFileEdits.apply(changes(map))
    }

}

/// Where a profile's groups and rules come from.
enum ProfileKind: Equatable {
    /// Written in the profile itself.
    case custom
    /// From a Sluice template (`template=true`), with nodes from the other subscriptions.
    case smart(template: String)

    static func of(_ text: String) -> ProfileKind {
        let lines = ConfigText.lines(of: "Subscription", in: text)
        if let template = lines.first(where: { $0.replacingOccurrences(of: " ", with: "").contains("template=true") }),
           let equal = template.firstIndex(of: "=") {
            return .smart(template: StructuredConfig.trim(String(template[..<equal])))
        }
        return .custom
    }

    /// The subscriptions whose groups and rules the profile follows.
    var followed: [String] {
        switch self {
        case .custom: []
        case .smart(let template): [template]
        }
    }

    var label: String {
        switch self {
        case .custom: "自定义"
        case .smart: "智能配置"
        }
    }
}

/// Prepare every byte before publishing a group of profile/library/state file changes.
/// Synchronous on the caller's actor: no suspended app operation can interleave writes.
/// This rolls back write errors; it does not promise crash-atomic multi-file storage.
enum ProfileFileEdits {
    struct Change {
        let url: URL
        let original: Data?
        let updated: Data?
    }
    static func read(_ url: URL) throws -> Data? {
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw APIError(message: L("配置或状态文件不是普通文件：") + url.lastPathComponent)
            }
            return try Data(contentsOf: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return nil
        }
    }
    static func write(_ data: Data?, to url: URL) throws {
        if let data { try data.write(to: url, options: .atomic) }
        else if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
    static func apply(_ changes: [Change], publish: (Data?, URL) throws -> Void = { try write($0, to: $1) }) throws {
        guard Set(changes.map { $0.url.standardizedFileURL }).count == changes.count else {
            throw APIError(message: L("配置或状态文件存在重复目标"))
        }
        for change in changes {
            guard try read(change.url) == change.original else {
                throw APIError(message: L("配置或状态文件已被其他操作修改：") + change.url.lastPathComponent)
            }
        }
        var attempted: [Change] = []
        do {
            for change in changes {
                guard try read(change.url) == change.original else {
                    throw APIError(message: L("配置或状态文件已被其他操作修改：") + change.url.lastPathComponent)
                }
                attempted.append(change)
                try publish(change.updated, change.url)
            }
        } catch {
            var failures: [String] = []
            for change in attempted.reversed() {
                do { try write(change.original, to: change.url) }
                catch { failures.append(change.url.lastPathComponent + ": " + error.localizedDescription) }
            }
            if !failures.isEmpty {
                throw APIError(message: error.localizedDescription + "\n" + L("部分文件无法恢复，请从迁移备份恢复：") + failures.joined(separator: "；"))
            }
            throw error
        }
    }
}
