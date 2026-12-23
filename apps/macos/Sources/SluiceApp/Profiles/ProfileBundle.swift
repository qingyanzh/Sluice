import AppKit
import Foundation
import SluiceMenuKit

/// A profile bundle: every profile, the node library, the core's selection files and the local
/// files that library subscriptions read, in one `.zip`, for a backup or a new Mac. The MITM CA
/// and its key are never included.
///
/// A local subscription is written in the library as an absolute `file://` address, which
/// names this Mac's user folder. The bundle carries each such file in `subscription-files/`
/// and records the address it came from; restoring puts the files in the restored set's own
/// `subscription-files` folder and points the library there.
///
/// Scripts, Map Local answers, rule sets, modules and node keys that a profile names by a path
/// beside it travel in `profile-files/` under that same path, and are restored to it. The core says
/// which they are (`sluice local-files`, `src/local_files.rs`). A file named by a full path is not
/// carried: that path means nothing on another Mac.
///
/// Restoring replaces the whole set rather than merging it: node, chain and group names are
/// unique across all profiles, so two sets cannot simply be added together. Before anything
/// changes, every profile in the bundle is checked by the core against the bundle's own node
/// library, and the current set is copied to `.backup-<id>` beside the profiles.
///
/// The files are replaced all or none. A profile that fails the check does not stop that once the
/// person has been told: it is restored as it was exported, only not opened. Leaving it out would
/// lose it, from the set and often from this Mac, since the bundle is a copy of what is here.
enum ProfileBundle {
    struct Manifest: Codable, Equatable {
        var format = 1
        var created: Date
        var profiles: [String]
        var active: String?
        /// Local subscription files in the bundle: the path the library read → the name in
        /// `subscription-files/`. A bundle with files is format 2, which older versions refuse
        /// with "update first" instead of losing the files.
        var localFiles: [String: String]? = nil
        /// Files the profiles name beside themselves: their paths in `profile-files/`, and from the
        /// profiles' folder. A bundle with them is format 3.
        var files: [String]? = nil
    }

    /// One entry of `sluice local-files`.
    struct Reference: Decodable, Equatable {
        let section: String
        let reference: String
        /// From the profiles' folder; nil for a file outside it.
        let path: String?
    }

    /// The core's answer for one profile or the node library.
    typealias References = (URL) async throws -> [Reference]

    struct Opened {
        let folder: URL
        let manifest: Manifest
    }

    struct Failure: LocalizedError { let errorDescription: String? }

    static let manifestName = "sluice-bundle.json"
    static let libraryName = "nodes.library"
    static let localFilesFolder = "subscription-files"
    static let profileFilesFolder = "profile-files"
    static let localFileLimit = 32 << 20

    /// Files a bundle may carry: profiles, the node library and per-profile core state.
    static func admits(_ name: String) -> Bool {
        guard !name.hasPrefix("."), !name.contains("/") else { return false }
        return name == libraryName || name == manifestName || name.hasSuffix(".conf")
            || name.hasSuffix(".conf.selections.json") || name.hasSuffix(".conf.selection-nodes.json") || name.hasSuffix(".conf.node-regions.json")
    }

    /// The files of the current set: each profile, its state files, the node library.
    static func currentFiles(_ store: ProfileStore) throws -> [URL] {
        var files: [URL] = []
        for name in try store.names() {
            files.append(store.url(for: name))
            files += store.stateURLs(for: name).filter { FileManager.default.fileExists(atPath: $0.path) }
        }
        let library = store.baseDirectory.appendingPathComponent(libraryName)
        if FileManager.default.fileExists(atPath: library.path) { files.append(library) }
        return files
    }

    /// Whether a bundle may write `path` below the profiles' folder: plain names all the way, and
    /// none of the files or folders Sluice keeps there itself.
    static func isPlainPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let first = parts.first?.lowercased(), let last = parts.last?.lowercased(),
              parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && $0.rangeOfCharacter(from: .controlCharacters) == nil }) else { return false }
        if parts.count == 1 { return !admits(last) && last != localFilesFolder && last != profileFilesFolder }
        return first != localFilesFolder && first != profileFilesFolder
    }

    /// The regular file at `path` below `base`, reached through real folders only: a link there
    /// could lead anywhere. nil when nothing is there.
    static func readBeside(_ base: URL, _ path: String) throws -> Data? {
        var folder = base
        for part in path.split(separator: "/").dropLast() {
            folder.appendPathComponent(String(part), isDirectory: true)
            guard let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return nil }
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw Failure(errorDescription: L("路径中有链接或同名文件，未作任何修改：") + path)
            }
        }
        return try ProfileFileEdits.read(base.appendingPathComponent(path))
    }

    /// Copies what the profiles and the library name beside them into `target`. Returns the paths
    /// carried, and the references left out: outside the folder, hidden, missing or too large.
    nonisolated(nonsending) static func copyProfileFiles(of store: ProfileStore, into target: URL,
                                                         references: References) async throws -> (carried: [String], leftOut: [String]) {
        var sources = try store.names().map { store.url(for: $0) }
        let library = store.baseDirectory.appendingPathComponent(libraryName)
        if FileManager.default.fileExists(atPath: library.path) { sources.append(library) }
        var carried: [String] = [], leftOut: [String] = []
        for source in sources {
            for entry in try await references(source) {
                // The library's local subscriptions travel in `subscription-files`.
                if source == library, entry.section == "Subscription" { continue }
                guard let path = entry.path, isPlainPath(path), let data = try? readBeside(store.baseDirectory, path), data.count <= localFileLimit else {
                    if !leftOut.contains(entry.reference) { leftOut.append(entry.reference) }
                    continue
                }
                guard !carried.contains(where: { $0.lowercased() == path.lowercased() }) else { continue }
                let copy = target.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try data.write(to: copy)
                carried.append(path)
            }
        }
        return (carried, leftOut)
    }

    /// Every file below `folder`, as paths from it; refused when one is a link, hidden or too large.
    static func bundledPaths(in folder: URL, below prefix: String = "") throws -> [String] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey]
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys)).flatMap { item -> [String] in
            let values = try item.resourceValues(forKeys: keys)
            let path = prefix + item.lastPathComponent
            if values.isDirectory == true, values.isSymbolicLink != true { return try bundledPaths(in: item, below: path + "/") }
            guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) <= localFileLimit, isPlainPath(path) else {
                throw Failure(errorDescription: L("配置包包含无法识别的内容：") + profileFilesFolder + "/" + path)
            }
            return [path]
        }
    }

    /// Runs in the caller's context: the store is not `Sendable`. The zip itself is `ditto`'s.
    /// Returns the files the profiles name that are not in the bundle.
    @discardableResult
    nonisolated(nonsending) static func export(_ store: ProfileStore, active: String?, to zip: URL,
                                               references: References = { _ in [] }) async throws -> [String] {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-bundle-\(UUID().uuidString)", isDirectory: true)
        let folder = staging.appendingPathComponent("Sluice", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for file in try currentFiles(store) { try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent(file.lastPathComponent)) }
        var manifest = Manifest(created: Date(), profiles: try store.names(), active: active)
        let carried = try copyLocalFiles(of: store, into: folder.appendingPathComponent(localFilesFolder, isDirectory: true))
        if !carried.isEmpty { manifest.format = 2; manifest.localFiles = carried }
        let files = try await copyProfileFiles(of: store, into: folder.appendingPathComponent(profileFilesFolder, isDirectory: true), references: references)
        if !files.carried.isEmpty { manifest.format = 3; manifest.files = files.carried.sorted() }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: folder.appendingPathComponent(manifestName))
        try? FileManager.default.removeItem(at: zip)
        let (status, output) = await runTool("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--keepParent", folder.path, zip.path], timeout: 60)
        guard status == 0 else { throw Failure(errorDescription: L("无法写入配置包：") + output) }
        // Profiles hold node passwords: the bundle is the owner's alone.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: zip.path)
        return files.leftOut
    }

    /// The local files the library's subscriptions read, as absolute paths. A file that is
    /// missing or unreadable is left out: it is already broken here, and the bundle still
    /// restores everything else.
    static func localFiles(library text: String) -> [String] {
        var seen = Set<String>()
        return NodeLibrary.contents(of: text).subscriptions.compactMap { source in
            guard let url = URL(string: source.url), url.isFileURL, seen.insert(url.path).inserted else { return nil }
            return url.path
        }
    }

    /// Copies each local subscription file into `target` under a unique name and returns
    /// original path → that name.
    static func copyLocalFiles(of store: ProfileStore, into target: URL) throws -> [String: String] {
        let library = store.baseDirectory.appendingPathComponent(libraryName)
        guard let text = try? String(contentsOf: library, encoding: .utf8) else { return [:] }
        var carried: [String: String] = [:]
        for path in localFiles(library: text) {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), data.count <= localFileLimit else { continue }
            if carried.isEmpty { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
            let name = uniqueName(for: (path as NSString).lastPathComponent, taken: Set(carried.values))
            try data.write(to: target.appendingPathComponent(name))
            carried[path] = name
        }
        return carried
    }

    /// `name`, or `name 2`, `name 3`… (before the extension) when taken. Only plain file names
    /// are produced; anything else becomes `subscription`.
    static func uniqueName(for name: String, taken: Set<String>, exists: (String) -> Bool = { _ in false }) -> String {
        let plain = name.isEmpty || name.hasPrefix(".") || name.contains("/") ? "subscription" : name
        let ext = (plain as NSString).pathExtension
        let base = (plain as NSString).deletingPathExtension
        var candidate = plain
        var number = 2
        while taken.contains(candidate) || exists(candidate) {
            candidate = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
            number += 1
        }
        return candidate
    }

    /// `library` with every subscription that read one of `moved`'s paths pointed at its new file.
    static func relocating(_ library: String, moved: [String: URL]) -> String {
        var text = library
        for source in NodeLibrary.contents(of: library).subscriptions {
            guard let url = URL(string: source.url), url.isFileURL, let target = moved[url.path],
                  let updated = NodeLibrary.replacingPath(of: source.name, with: target.absoluteString, in: text) else { continue }
            text = updated
        }
        return text
    }

    /// Unpacks `zip` into a private temporary folder and checks it holds only bundle files.
    static func open(_ zip: URL) async throws -> Opened {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-bundle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let (status, output) = await runTool("/usr/bin/ditto", ["-x", "-k", "--norsrc", zip.path, staging.path], timeout: 60)
        guard status == 0 else { throw Failure(errorDescription: L("无法读取配置包：") + output) }
        let top = try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isDirectoryKey])
        let folder = top.count == 1 && (try? top[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true ? top[0] : staging
        return try read(folder)
    }

    /// The bundle in `folder`, refused when it holds anything but bundle files or links.
    static func read(_ folder: URL) throws -> Opened {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey]
        let items = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)
        var bundledFiles: [String] = []
        var profileFiles: [String] = []
        for item in items {
            let values = try item.resourceValues(forKeys: Set(keys))
            if item.lastPathComponent == profileFilesFolder, values.isDirectory == true, values.isSymbolicLink != true {
                profileFiles = try bundledPaths(in: item)
                continue
            }
            if item.lastPathComponent == localFilesFolder, values.isDirectory == true, values.isSymbolicLink != true {
                for file in try FileManager.default.contentsOfDirectory(at: item, includingPropertiesForKeys: keys) {
                    let fileValues = try file.resourceValues(forKeys: Set(keys))
                    guard fileValues.isRegularFile == true, fileValues.isSymbolicLink != true, !file.lastPathComponent.hasPrefix("."),
                          (fileValues.fileSize ?? 0) <= localFileLimit else {
                        throw Failure(errorDescription: L("配置包包含无法识别的内容：") + localFilesFolder + "/" + file.lastPathComponent)
                    }
                    bundledFiles.append(file.lastPathComponent)
                }
                continue
            }
            guard values.isRegularFile == true, values.isSymbolicLink != true, admits(item.lastPathComponent) else {
                throw Failure(errorDescription: L("配置包包含无法识别的内容：") + item.lastPathComponent)
            }
        }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(manifestName)),
              let manifest = try? decoder.decode(Manifest.self, from: data) else {
            throw Failure(errorDescription: L("此文件不是 Sluice 配置包"))
        }
        guard (1...3).contains(manifest.format) else { throw Failure(errorDescription: L("配置包来自更新版本的 Sluice，先更新")) }
        // Every bundled file is one the manifest names, and every named file is there.
        guard Set(bundledFiles) == Set((manifest.localFiles ?? [:]).values), Set(bundledFiles).count == bundledFiles.count else {
            throw Failure(errorDescription: L("配置包中的订阅文件与清单不符"))
        }
        let listed = manifest.files ?? []
        guard Set(profileFiles) == Set(listed), Set(listed.map { $0.lowercased() }).count == listed.count else {
            throw Failure(errorDescription: L("配置包中的引用文件与清单不符"))
        }
        guard !manifest.profiles.isEmpty else { throw Failure(errorDescription: L("配置包中无配置")) }
        let expectedProfiles = Set(manifest.profiles.map { $0 + ".conf" })
        let actualProfiles = Set(items.filter { $0.pathExtension.lowercased() == "conf" }.map(\.lastPathComponent))
        guard expectedProfiles == actualProfiles,
              Set(manifest.profiles.map { $0.lowercased() }).count == manifest.profiles.count,
              Set(items.map { $0.lastPathComponent.lowercased() }).count == items.count,
              manifest.active.map({ manifest.profiles.contains($0) }) ?? true else {
            throw Failure(errorDescription: L("配置包中的配置与清单不符或名称冲突"))
        }
        let allowed = expectedProfiles.union([libraryName, manifestName]).union(expectedProfiles.flatMap { [$0 + ".selections.json", $0 + ".selection-nodes.json", $0 + ".node-regions.json"] })
        guard items.allSatisfy({ [localFilesFolder, profileFilesFolder].contains($0.lastPathComponent) || allowed.contains($0.lastPathComponent) }) else {
            throw Failure(errorDescription: L("配置包中的状态文件不属于清单中的配置"))
        }
        for name in manifest.profiles {
            try ProfileStore.validateName(name)
            guard FileManager.default.fileExists(atPath: folder.appendingPathComponent(name + ".conf").path) else {
                throw Failure(errorDescription: String(format: L("配置包缺少配置「%@」"), name))
            }
        }
        return Opened(folder: folder, manifest: manifest)
    }

    /// Replaces the current set with `bundle`: `check` runs on each bundled profile first (an
    /// error message stops everything, but for the profiles in `accepting`, known to fail), then
    /// the current files go to `.backup-<id>`.
    /// Returns the backup folder.
    @discardableResult
    nonisolated(nonsending) static func restore(_ bundle: Opened, into store: ProfileStore, accepting: Set<String> = [],
                        publish: (Data?, URL) throws -> Void = { try ProfileFileEdits.write($0, to: $1) },
                        check: (URL) async -> String?) async throws -> URL {
        // Snapshot both sets before the first suspension. A check validates these
        // bytes only; later edits or additions must abort without replacing them.
        let checkedBundle = try read(bundle.folder)
        guard checkedBundle.manifest == bundle.manifest else { throw Failure(errorDescription: L("配置包在检查前已改变")) }
        let current = try currentFiles(store)
        let original = try Dictionary(uniqueKeysWithValues: current.map { ($0, try ProfileFileEdits.read($0)) })
        let entries = try FileManager.default.contentsOfDirectory(at: bundle.folder, includingPropertiesForKeys: nil)
        let incomingFiles = entries.filter { ![manifestName, localFilesFolder, profileFilesFolder].contains($0.lastPathComponent) }
        var incoming = try Dictionary(uniqueKeysWithValues: incomingFiles.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        let localData = try Dictionary(uniqueKeysWithValues: Set((bundle.manifest.localFiles ?? [:]).values).map { name in
            (name, try Data(contentsOf: bundle.folder.appendingPathComponent(localFilesFolder).appendingPathComponent(name)))
        })
        let bundledFolder = bundle.folder.appendingPathComponent(profileFilesFolder, isDirectory: true)
        let files = try Dictionary(uniqueKeysWithValues: (bundle.manifest.files ?? []).map { ($0, try Data(contentsOf: bundledFolder.appendingPathComponent($0))) })
        // Another file of that name belongs to the user, and the restored profile would run with it
        // instead of its own without anyone noticing: neither is replaced nor used in silence.
        let taken = try files.filter { path, data in try readBeside(store.baseDirectory, path).map { $0 != data } ?? false }.keys.sorted()
        guard taken.isEmpty else {
            throw Failure(errorDescription: L("配置文件夹中已有内容不同的同名文件，未作任何修改。移走或改名后重试：") + taken.joined(separator: L("、")))
        }
        for name in bundle.manifest.profiles {
            if let problem = await check(bundle.folder.appendingPathComponent(name + ".conf")), !accepting.contains(name) {
                throw Failure(errorDescription: String(format: L("配置「%@」未通过检查，未作任何修改：%@"), name, reason(problem)))
            }
        }
        let checkedEntries = try FileManager.default.contentsOfDirectory(at: bundle.folder, includingPropertiesForKeys: nil)
        guard Set(try currentFiles(store)) == Set(current), Set(checkedEntries) == Set(entries),
              try read(bundle.folder).manifest == bundle.manifest else { throw Failure(errorDescription: L("检查期间配置集合已改变，未覆盖")) }
        for (url, bytes) in original where try ProfileFileEdits.read(url) != bytes {
            throw Failure(errorDescription: L("检查期间配置已改变，未覆盖：") + url.lastPathComponent)
        }
        for (name, bytes) in incoming where try Data(contentsOf: bundle.folder.appendingPathComponent(name)) != bytes {
            throw Failure(errorDescription: L("检查期间配置包已改变，未覆盖：") + name)
        }
        for (name, bytes) in localData where try Data(contentsOf: bundle.folder.appendingPathComponent(localFilesFolder).appendingPathComponent(name)) != bytes {
            throw Failure(errorDescription: L("检查期间订阅文件已改变，未覆盖：") + name)
        }
        for (path, bytes) in files where try Data(contentsOf: bundledFolder.appendingPathComponent(path)) != bytes {
            throw Failure(errorDescription: L("检查期间配置包已改变，未覆盖：") + path)
        }
        let localFolder = store.baseDirectory.appendingPathComponent(localFilesFolder, isDirectory: true)
        if FileManager.default.fileExists(atPath: localFolder.path) {
            let values = try localFolder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw Failure(errorDescription: L("订阅文件夹不是普通目录")) }
        }
        var changes: [ProfileFileEdits.Change] = []
        var moved: [String: URL] = [:]
        var reserved = Set<String>()
        var carriedTargets: [String: URL] = [:]
        for (path, name) in (bundle.manifest.localFiles ?? [:]).sorted(by: { $0.key < $1.key }) {
            if let target = carriedTargets[name] { moved[path] = target; continue }
            let data = localData[name]!
            let existing = { (candidate: String) in
                if reserved.contains(candidate.lowercased()) { return true }
                let url = localFolder.appendingPathComponent(candidate)
                guard FileManager.default.fileExists(atPath: url.path) else { return false }
                return (try? ProfileFileEdits.read(url)) != data
            }
            let target = localFolder.appendingPathComponent(uniqueName(for: name, taken: [], exists: existing))
            if try ProfileFileEdits.read(target) == nil {
                changes.append(.init(url: target, original: nil, updated: data))
            }
            reserved.insert(target.lastPathComponent.lowercased())
            moved[path] = target
            carriedTargets[name] = target
        }
        if let data = incoming[libraryName], !moved.isEmpty {
            guard let library = String(data: data, encoding: .utf8) else { throw Failure(errorDescription: L("节点库不是 UTF-8 文件")) }
            incoming[libraryName] = Data(relocating(library, moved: moved).utf8)
        }
        let targets = Set(current.map(\.lastPathComponent)).union(incoming.keys)
        guard Set(targets.map { $0.lowercased() }).count == targets.count else {
            throw Failure(errorDescription: L("配置包与当前配置的文件名大小写冲突，未覆盖"))
        }
        for name in targets.sorted() {
            let url = store.baseDirectory.appendingPathComponent(name)
            let previous = try ProfileFileEdits.read(url)
            guard previous == nil || original.keys.contains(url) else {
                throw Failure(errorDescription: L("目标状态文件已存在且不属于当前配置，未覆盖：") + name)
            }
            changes.append(.init(url: url, original: previous, updated: incoming[name]))
        }
        var restoredFiles: [URL] = []
        for (path, data) in files.sorted(by: { $0.key < $1.key }) {
            let existing = try readBeside(store.baseDirectory, path)
            guard existing == nil || existing == data else { throw Failure(errorDescription: L("检查期间配置已改变，未覆盖：") + path) }
            guard existing == nil else { continue }
            let url = store.baseDirectory.appendingPathComponent(path)
            changes.append(.init(url: url, original: nil, updated: data))
            restoredFiles.append(url)
        }
        // Unique backups also work for repeated restores in the same second.
        let backup = store.baseDirectory.appendingPathComponent(".backup-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for (url, bytes) in original {
            if let bytes { try bytes.write(to: backup.appendingPathComponent(url.lastPathComponent), options: .withoutOverwriting) }
        }
        if !localData.isEmpty {
            try FileManager.default.createDirectory(at: localFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        for url in restoredFiles {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        do { try ProfileFileEdits.apply(changes, publish: publish) }
        catch {
            // ProfileFileEdits reports rollback failures rather than claiming success;
            // this independent complete snapshot remains available in either case.
            throw Failure(errorDescription: L("恢复未完成，原配置备份在：") + backup.path + "\n" + error.localizedDescription)
        }
        // Keys may be among them.
        for url in restoredFiles { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        return backup
    }

    /// The files the bundled profiles name that neither the bundle nor `store` has: a bundle from an
    /// older version, or files that were left out of it.
    nonisolated(nonsending) static func missingFiles(_ bundle: Opened, in store: ProfileStore, references: References) async throws -> [String] {
        let carried = Set(bundle.manifest.files ?? [])
        var missing: [String] = []
        for name in bundle.manifest.profiles {
            for entry in try await references(bundle.folder.appendingPathComponent(name + ".conf")) {
                let there = if let path = entry.path {
                    carried.contains(path) || ((try? readBeside(store.baseDirectory, path)) ?? nil) != nil
                } else { FileManager.default.fileExists(atPath: URL(string: entry.reference).flatMap { $0.isFileURL ? $0.path : nil } ?? entry.reference) }
                if !there, !missing.contains(entry.reference) { missing.append(entry.reference) }
            }
        }
        return missing
    }

    /// `References` from the core.
    static func references(by binary: URL) -> References {
        { source in
            let (status, output) = await runTool(binary.path, ["local-files", source.path], timeout: 30)
            guard status == 0, let found = try? JSONDecoder().decode([Reference].self, from: Data(output.utf8)) else {
                throw Failure(errorDescription: L("无法读取配置引用的文件：") + output.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return found
        }
    }
}

import SwiftUI
import UniformTypeIdentifiers

extension ProfileBundle {
    /// “导出配置包…”: asks where, writes the bundle, then says what it lacks and which of its
    /// profiles do not pass the core's check now, rather than leave that to the day it is needed.
    @MainActor static func exportInteractively(core: Core) async {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        // A file name is a machine format (ISO 8601), not DisplayFormat's.
        let day = MachineFormat.isoDay(Date())
        panel.nameFieldStringValue = "Sluice 配置包 \(day).zip"
        panel.message = L("包含全部配置、节点库、节点选择、本地订阅文件，以及配置旁被引用的脚本、Map Local 文件、规则集、模块和密钥，不含 HTTPS 解密证书的私钥。其中有节点密码，脚本等文件也可能含私密内容，须妥善保管")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard let binary = core.coreBinary else { throw Failure(errorDescription: L("找不到 Sluice 内核")) }
            let store = try core.profiles()
            let leftOut = try await export(store, active: core.activeProfileName, to: url, references: references(by: binary))
            NSWorkspace.shared.activateFileViewerSelecting([url])
            let unusable = await unusable(try store.names(), in: store.baseDirectory, check: check(by: binary))
            if let report = exportReport(leftOut: leftOut, unusable: unusable) { say(report.title, report.text) }
        } catch { failed(L("导出配置包"), error, core: core) }
    }

    /// “从配置包恢复…”: asks for the file, checks it, says what will happen, restores, then moves the
    /// core to the restored set. Whatever stops it is said in a dialog: the bell alone left a click
    /// on 替换 without an answer.
    @MainActor static func restoreInteractively(core: Core) async {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard let binary = core.coreBinary else { throw Failure(errorDescription: L("找不到 Sluice 内核")) }
            guard core.canChangeProfile else { throw Failure(errorDescription: L("内核正在应用配置，稍后重试")) }
            let bundle = try await open(url)
            defer { try? FileManager.default.removeItem(at: bundle.folder) }
            let store = try core.profiles()
            let missing = try await missingFiles(bundle, in: store, references: references(by: binary))
            let unusable = await unusable(bundle.manifest.profiles, in: bundle.folder, check: check(by: binary))
            let candidates = try usable(bundle.manifest, without: unusable)
            let alert = NSAlert()
            alert.messageText = L("用配置包替换全部配置")
            alert.informativeText = question(bundle.manifest, missing: missing, unusable: unusable, opening: candidates[0])
            // Replacing every profile is destructive: 取消 is the default, 替换 marked destructive.
            alert.alertStyle = .warning
            alert.addButton(withTitle: L("替换")).hasDestructiveAction = true
            alert.addButton(withTitle: L("取消")).keyEquivalent = "\r"
            alert.buttons.first?.keyEquivalent = ""
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let backup = try await restore(bundle, into: store, accepting: Set(unusable.map(\.name)), check: check(by: binary))
            _ = core.appendLog(level: "INFO", message: "已从配置包恢复配置，原配置已备份至 \(backup.path)")
            core.refreshProfiles()
            if candidates[0] == store.activeName { core.reload(); return }
            // The profile in use may be gone with the old set: then any that opens will do.
            let choices = bundle.manifest.profiles.contains(store.activeName) ? [candidates[0]] : candidates
            var refusal: Error?
            for name in choices {
                do { try await core.switchProfile(to: name); break } catch { refusal = refusal ?? error }
            }
            if let refusal {
                throw Failure(errorDescription: String(format: L("配置已恢复，但未能启用「%@」"), candidates[0]) + "\n" + refusal.localizedDescription)
            }
        } catch { failed(L("从配置包恢复"), error, core: core) }
    }

    @MainActor private static func say(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: L("好"))
        alert.runModal()
    }
    /// In a dialog now, and on the bell for later.
    @MainActor private static func failed(_ action: String, _ error: Error, core: Core) {
        core.fail(action, message: error.localizedDescription)
        say(NoticeCatalog.actionFailed(action, raw: nil).title, explanation(error.localizedDescription))
    }
    /// The core's refusal in words; the app's own message whole, with the profiles it lists.
    static func explanation(_ raw: String) -> String {
        CoreProblem.said(in: raw) == nil ? NoticeCatalog.peopleLines(raw) : NoticeCatalog.sentence(raw)
    }

    // MARK: profiles that do not pass the check

    struct Unusable: Equatable {
        let name: String
        /// Why, in words.
        let reason: String
    }

    /// The core's check of one profile file beside its node library: its output when it fails.
    static func check(by binary: URL) -> (URL) async -> String? {
        { profile in
            let (status, output) = await runTool(binary.path, ["check", "--structure", profile.path], timeout: 30)
            return status == 0 ? nil : output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    nonisolated(nonsending) static func unusable(_ names: [String], in folder: URL, check: (URL) async -> String?) async -> [Unusable] {
        var found: [Unusable] = []
        for name in names {
            if let output = await check(folder.appendingPathComponent(name + ".conf")) { found.append(.init(name: name, reason: reason(output))) }
        }
        return found
    }

    static func reason(_ output: String) -> String {
        guard let problem = CoreProblem.said(in: output) else { return NoticeCatalog.shortReason(output) }
        return (problem.line.map { String(format: L("第 %lld 行"), $0) + L("：") } ?? "") + NoticeCatalog.why(problem)
    }

    /// The profiles that can be opened after a restore, the one that was in use first. With none the
    /// restore would leave nothing to run, so it does not begin.
    static func usable(_ manifest: Manifest, without unusable: [Unusable]) throws -> [String] {
        let broken = Set(unusable.map(\.name))
        let names = manifest.profiles.filter { !broken.contains($0) }
        guard !names.isEmpty else { throw Failure(errorDescription: L("配置包中没有能通过检查的配置，未作任何修改") + "\n" + list(unusable)) }
        return names.filter { $0 == manifest.active } + names.filter { $0 != manifest.active }
    }

    static func question(_ manifest: Manifest, missing: [String], unusable: [Unusable], opening: String) -> String {
        var parts = [String(format: L("配置包含 %lld 份配置（%@），创建于 %@。当前全部配置和节点库将先备份到配置文件夹的 .backup 文件夹，再被替换"),
                            manifest.profiles.count, manifest.profiles.joined(separator: L("，")), DisplayFormat.dateTime(manifest.created))]
        if !unusable.isEmpty {
            parts.append(L("以下配置未通过检查，将原样恢复，修正后才能启用：") + "\n" + list(unusable))
            if let active = manifest.active, active != opening { parts.append(String(format: L("导出时使用的「%@」不能启用，恢复后改用「%@」"), active, opening)) }
        }
        if !missing.isEmpty { parts.append(L("配置引用的以下文件不在配置包和本机中，放回之前相关配置可能无法载入：") + "\n" + missing.joined(separator: "\n")) }
        return parts.joined(separator: "\n\n")
    }

    static func exportReport(leftOut: [String], unusable: [Unusable]) -> (title: String, text: String)? {
        var parts: [String] = []
        if !unusable.isEmpty { parts.append(L("以下配置未通过检查，已原样放入配置包，恢复后需修正才能启用：") + "\n" + list(unusable)) }
        if !leftOut.isEmpty {
            parts.append(L("仅包含配置文件夹内的文件。以下文件不在其中、不存在或过大，恢复到其他 Mac 后需自行放回：") + "\n" + leftOut.joined(separator: "\n"))
        }
        guard !parts.isEmpty else { return nil }
        let title = unusable.isEmpty ? String(format: L("配置包已导出，%lld 个文件未包含"), leftOut.count)
            : Localization.count("配置包已导出，%lld 份配置未通过检查", unusable.count)
        return (title, parts.joined(separator: "\n\n"))
    }

    private static func list(_ unusable: [Unusable]) -> String { unusable.map { $0.name + L("：") + $0.reason }.joined(separator: "\n") }
}
