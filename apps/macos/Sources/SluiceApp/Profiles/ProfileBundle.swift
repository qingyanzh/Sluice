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
/// Restoring replaces the whole set rather than merging it: node, chain and group names are
/// unique across all profiles, so two sets cannot simply be added together. Before anything
/// changes, every profile in the bundle is checked by the core against the bundle's own node
/// library, and the current set is copied to `.backup-<time>` beside the profiles.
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
    }

    struct Opened {
        let folder: URL
        let manifest: Manifest
    }

    struct Failure: LocalizedError { let errorDescription: String? }

    static let manifestName = "sluice-bundle.json"
    static let libraryName = "nodes.library"
    static let localFilesFolder = "subscription-files"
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

    /// Runs in the caller's context: the store is not `Sendable`. The zip itself is `ditto`'s.
    nonisolated(nonsending) static func export(_ store: ProfileStore, active: String?, to zip: URL) async throws {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-bundle-\(UUID().uuidString)", isDirectory: true)
        let folder = staging.appendingPathComponent("Sluice", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for file in try currentFiles(store) { try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent(file.lastPathComponent)) }
        var manifest = Manifest(created: Date(), profiles: try store.names(), active: active)
        let carried = try copyLocalFiles(of: store, into: folder.appendingPathComponent(localFilesFolder, isDirectory: true))
        if !carried.isEmpty { manifest.format = 2; manifest.localFiles = carried }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: folder.appendingPathComponent(manifestName))
        try? FileManager.default.removeItem(at: zip)
        let (status, output) = await runTool("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--keepParent", folder.path, zip.path], timeout: 60)
        guard status == 0 else { throw Failure(errorDescription: L("无法写入配置包：") + output) }
        // Profiles hold node passwords: the bundle is the owner's alone.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: zip.path)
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
        for item in items {
            let values = try item.resourceValues(forKeys: Set(keys))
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
        guard manifest.format == 1 || manifest.format == 2 else { throw Failure(errorDescription: L("配置包来自更新版本的 Sluice，先更新")) }
        // Every bundled file is one the manifest names, and every named file is there.
        guard Set(bundledFiles) == Set((manifest.localFiles ?? [:]).values), Set(bundledFiles).count == bundledFiles.count else {
            throw Failure(errorDescription: L("配置包中的订阅文件与清单不符"))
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
        guard items.allSatisfy({ $0.lastPathComponent == localFilesFolder || allowed.contains($0.lastPathComponent) }) else {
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
    /// error message stops everything), then the current files go to `.backup-<time>`.
    /// Returns the backup folder.
    @discardableResult
    nonisolated(nonsending) static func restore(_ bundle: Opened, into store: ProfileStore,
                        publish: (Data?, URL) throws -> Void = { try ProfileFileEdits.write($0, to: $1) },
                        check: (URL) async -> String?) async throws -> URL {
        // Snapshot both sets before the first suspension. A check validates these
        // bytes only; later edits or additions must abort without replacing them.
        let checkedBundle = try read(bundle.folder)
        guard checkedBundle.manifest == bundle.manifest else { throw Failure(errorDescription: L("配置包在检查前已改变")) }
        let current = try currentFiles(store)
        let original = try Dictionary(uniqueKeysWithValues: current.map { ($0, try ProfileFileEdits.read($0)) })
        let entries = try FileManager.default.contentsOfDirectory(at: bundle.folder, includingPropertiesForKeys: nil)
        let incomingFiles = entries.filter { $0.lastPathComponent != manifestName && $0.lastPathComponent != localFilesFolder }
        var incoming = try Dictionary(uniqueKeysWithValues: incomingFiles.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        let localData = try Dictionary(uniqueKeysWithValues: Set((bundle.manifest.localFiles ?? [:]).values).map { name in
            (name, try Data(contentsOf: bundle.folder.appendingPathComponent(localFilesFolder).appendingPathComponent(name)))
        })
        for name in bundle.manifest.profiles {
            if let problem = await check(bundle.folder.appendingPathComponent(name + ".conf")) {
                throw Failure(errorDescription: String(format: L("配置「%@」未通过检查，未作任何修改：%@"), name, problem))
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
        // Unique backups also work for repeated restores in the same second.
        let backup = store.baseDirectory.appendingPathComponent(".backup-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for (url, bytes) in original {
            if let bytes { try bytes.write(to: backup.appendingPathComponent(url.lastPathComponent), options: .withoutOverwriting) }
        }
        if !localData.isEmpty {
            try FileManager.default.createDirectory(at: localFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        do { try ProfileFileEdits.apply(changes, publish: publish) }
        catch {
            // ProfileFileEdits reports rollback failures rather than claiming success;
            // this independent complete snapshot remains available in either case.
            throw Failure(errorDescription: L("恢复未完成，原配置备份在：") + backup.path + "\n" + error.localizedDescription)
        }
        return backup
    }

}

import SwiftUI
import UniformTypeIdentifiers

extension ProfileBundle {
    /// “导出配置包…”: asks where, then writes the bundle.
    @MainActor static func exportInteractively(core: Core) async -> String? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        // A file name is a machine format (ISO 8601), not DisplayFormat's.
        let day = MachineFormat.isoDay(Date())
        panel.nameFieldStringValue = "Sluice 配置包 \(day).zip"
        panel.message = L("包含全部配置、节点库、节点选择和本地订阅文件，不含 HTTPS 解密证书的私钥。文件包含节点密码，须妥善保管")
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            try await export(try core.profiles(), active: core.activeProfileName, to: url)
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return nil
        } catch { return error.localizedDescription }
    }

    /// “从配置包恢复…”: asks for the file, says what will happen, checks and restores, then
    /// moves the core to the restored set.
    @MainActor static func restoreInteractively(core: Core) async -> String? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        guard let binary = core.coreBinary else { return L("找不到 Sluice 内核") }
        guard core.canChangeProfile else { return L("内核正在应用配置，稍后重试") }
        do {
            let bundle = try await open(url)
            defer { try? FileManager.default.removeItem(at: bundle.folder) }
            let alert = NSAlert()
            alert.messageText = L("用配置包替换全部配置")
            alert.informativeText = String(format: L("配置包含 %lld 份配置（%@），创建于 %@。当前全部配置和节点库将先备份到配置文件夹的 .backup 文件夹，再被替换"),
                                           bundle.manifest.profiles.count, bundle.manifest.profiles.joined(separator: L("，")),
                                           DisplayFormat.dateTime(bundle.manifest.created))
            // Replacing every profile is destructive: 取消 is the default, 替换 marked destructive.
            alert.alertStyle = .warning
            alert.addButton(withTitle: L("替换")).hasDestructiveAction = true
            alert.addButton(withTitle: L("取消")).keyEquivalent = "\r"
            alert.buttons.first?.keyEquivalent = ""
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            let store = try core.profiles()
            let backup = try await restore(bundle, into: store) { profile in
                let (status, output) = await runTool(binary.path, ["check", "--structure", profile.path], timeout: 30)
                return status == 0 ? nil : output.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            _ = core.appendLog(level: "INFO", message: "已从配置包恢复配置，原配置已备份至 \(backup.path)")
            let target = bundle.manifest.active.flatMap { bundle.manifest.profiles.contains($0) ? $0 : nil } ?? bundle.manifest.profiles[0]
            if target == store.activeName { core.reload() } else { try await core.switchProfile(to: target) }
            return nil
        } catch { return error.localizedDescription }
    }
}
