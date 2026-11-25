import AppKit
import Foundation

/// A profile bundle: every profile, the node library and the core's selection files in one
/// `.zip`, for a backup or a new Mac. The MITM CA and its key are never included.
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
    }

    struct Opened {
        let folder: URL
        let manifest: Manifest
    }

    struct Failure: LocalizedError { let errorDescription: String? }

    static let manifestName = "sluice-bundle.json"
    static let libraryName = "nodes.library"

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

    static func export(_ store: ProfileStore, active: String?, to zip: URL) async throws {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-bundle-\(UUID().uuidString)", isDirectory: true)
        let folder = staging.appendingPathComponent("Sluice", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for file in try currentFiles(store) { try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent(file.lastPathComponent)) }
        let manifest = Manifest(created: Date(), profiles: try store.names(), active: active)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: folder.appendingPathComponent(manifestName))
        try? FileManager.default.removeItem(at: zip)
        let (status, output) = await runTool("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--keepParent", folder.path, zip.path], timeout: 60)
        guard status == 0 else { throw Failure(errorDescription: L("无法写入配置包：") + output) }
        // Profiles hold node passwords: the bundle is the owner's alone.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: zip.path)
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
        let items = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        for item in items {
            let values = try item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, admits(item.lastPathComponent) else {
                throw Failure(errorDescription: L("配置包里有不认识的内容：") + item.lastPathComponent)
            }
        }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(manifestName)),
              let manifest = try? decoder.decode(Manifest.self, from: data) else {
            throw Failure(errorDescription: L("这不是 Sluice 配置包"))
        }
        guard manifest.format == 1 else { throw Failure(errorDescription: L("配置包来自更新版本的 Sluice，请先更新")) }
        guard !manifest.profiles.isEmpty else { throw Failure(errorDescription: L("配置包里没有配置")) }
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
    static func restore(_ bundle: Opened, into store: ProfileStore, check: (URL) async -> String?) async throws -> URL {
        for name in bundle.manifest.profiles {
            if let problem = await check(bundle.folder.appendingPathComponent(name + ".conf")) {
                throw Failure(errorDescription: String(format: L("配置「%@」没有通过检查，什么都没有改动：%@"), name, problem))
            }
        }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backup = store.baseDirectory.appendingPathComponent(".backup-\(stamp)", isDirectory: true)
        let current = try currentFiles(store)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for file in current { try FileManager.default.copyItem(at: file, to: backup.appendingPathComponent(file.lastPathComponent)) }
        let incoming = try FileManager.default.contentsOfDirectory(at: bundle.folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != manifestName }
        do {
            for file in current { try FileManager.default.removeItem(at: file) }
            for file in incoming { try FileManager.default.copyItem(at: file, to: store.baseDirectory.appendingPathComponent(file.lastPathComponent)) }
        } catch {
            // Put the previous set back as it was.
            for file in (try? FileManager.default.contentsOfDirectory(at: store.baseDirectory, includingPropertiesForKeys: nil)) ?? [] where admits(file.lastPathComponent) && file.lastPathComponent != manifestName {
                try? FileManager.default.removeItem(at: file)
            }
            for file in current { try? FileManager.default.copyItem(at: backup.appendingPathComponent(file.lastPathComponent), to: file) }
            throw Failure(errorDescription: L("恢复失败，已放回原来的配置：") + error.localizedDescription)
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
        let day = Date().formatted(.iso8601.year().month().day())
        panel.nameFieldStringValue = "Sluice 配置包 \(day).zip"
        panel.message = L("包含全部配置、节点库和节点选择，不含 HTTPS 解密证书的私钥。节点密码在里面，请妥善保管。")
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
        guard core.canChangeProfile else { return L("内核正在应用配置，请稍后再试") }
        do {
            let bundle = try await open(url)
            defer { try? FileManager.default.removeItem(at: bundle.folder) }
            let alert = NSAlert()
            alert.messageText = L("用配置包替换现在的全部配置？")
            alert.informativeText = String(format: L("配置包有 %lld 份配置（%@），创建于 %@。现在的全部配置和节点库会先备份到配置文件夹的 .backup 文件夹，再被替换。"),
                                           bundle.manifest.profiles.count, bundle.manifest.profiles.joined(separator: L("，")),
                                           bundle.manifest.created.formatted(date: .abbreviated, time: .shortened))
            alert.addButton(withTitle: L("替换"))
            alert.addButton(withTitle: L("取消"))
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            let store = try core.profiles()
            let backup = try await restore(bundle, into: store) { profile in
                let (status, output) = await runTool(binary.path, ["check", "--structure", profile.path], timeout: 30)
                return status == 0 ? nil : output.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            _ = core.appendLog(level: "INFO", message: "已从配置包恢复配置，原来的配置备份在 \(backup.path)")
            let target = bundle.manifest.active.flatMap { bundle.manifest.profiles.contains($0) ? $0 : nil } ?? bundle.manifest.profiles[0]
            if target == store.activeName { core.reload() } else { try await core.switchProfile(to: target) }
            return nil
        } catch { return error.localizedDescription }
    }
}
