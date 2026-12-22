import AppKit
import Combine
import UniformTypeIdentifiers

enum DiagnosticsExportState: Equatable {
    case idle
    case exporting
    case exported(URL)
    case failed(String)

    var isExporting: Bool { self == .exporting }
}

/// Shared by Settings and the menu so feedback survives pane navigation.
@MainActor
final class DiagnosticsExporter: ObservableObject {
    static let shared = DiagnosticsExporter()
    @Published private(set) var state: DiagnosticsExportState = .idle

    typealias Export = (APIClient?, URL?, String, URL) async throws -> URL
    /// Where the bundle went, or nil when people cancelled saving it.
    typealias Present = (URL) async throws -> URL?
    private let write: Export
    private let present: Present

    init(present: @escaping Present = DiagnosticsExporter.saveBundle,
         write: @escaping Export = DiagnosticsExporter.writeBundle) {
        self.write = write
        self.present = present
    }

    func dismiss() {
        guard !state.isExporting else { return }
        state = .idle
    }

    /// `report` is the app's own part (`AppDiagnosticsReport`). It is written to the log folder
    /// as `app-report.txt` for the length of the export: the core copies that folder into the
    /// bundle's `logs/` through its redaction, so the app's events and log get the same
    /// treatment as the core's. The file is removed again afterwards.
    func export(api: APIClient?, binary: URL?, configPath: String, report: String? = nil, reportFolder: URL = Core.logDir) async {
        guard !state.isExporting else { return }
        state = .exporting
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let output = Core.logDir.appendingPathComponent("Sluice-diag-\(stamp)-\(UUID().uuidString.prefix(6)).zip")
        let reportFile = reportFolder.appendingPathComponent(AppDiagnosticsReport.fileName)
        if let report {
            try? FileManager.default.createDirectory(at: reportFolder, withIntermediateDirectories: true)
            try? Data(report.utf8).write(to: reportFile, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: reportFile.path)
        }
        defer { if report != nil { try? FileManager.default.removeItem(at: reportFile) } }
        do {
            let file = try await write(api, binary, configPath, output)
            if let saved = try await present(file) {
                state = .exported(saved)
            } else {
                // Cancelled: nothing was exported (Cancel still said 已导出 and opened
                // Finder on the bundle left in the log folder).
                try? FileManager.default.removeItem(at: file)
                state = .idle
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    nonisolated static func writeBundle(api: APIClient?, binary: URL?, configPath: String, output: URL) async throws -> URL {
        try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            return try await collectBundle(api: api, binary: binary, configPath: configPath, output: output)
        }.value
    }

    private nonisolated static func collectBundle(api: APIClient?, binary: URL?, configPath: String, output: URL) async throws -> URL {
        let file: URL
        if let api {
            do {
                let exported = try await api.exportDiagnostics()
                // A root core writes under root's home, which this app can neither read
                // nor move; the CLI then exports the same bundle as the signed-in user.
                let folder = exported.deletingLastPathComponent().path
                if FileManager.default.isReadableFile(atPath: exported.path), FileManager.default.isWritableFile(atPath: folder) {
                    file = exported
                } else {
                    file = try await exportWithCLI(binary: binary, configPath: configPath, output: output)
                }
            } catch let error as APIError where error.status == 404 {
                // Older cores have CLI export but no diagnostics endpoint.
                file = try await exportWithCLI(binary: binary, configPath: configPath, output: output)
            }
        } else {
            file = try await exportWithCLI(binary: binary, configPath: configPath, output: output)
        }
        guard FileManager.default.isReadableFile(atPath: file.path) else {
            throw APIError(message: "导出完成，但无法读取诊断文件，可重试")
        }
        return file
    }

    private static func saveBundle(_ file: URL) async throws -> URL? {
        let panel = NSSavePanel()
        panel.title = L("导出诊断信息")
        panel.nameFieldStringValue = file.lastPathComponent
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        // A sheet on the window that asked, as every Mac save dialog (it floated beside it).
        let response = await withCheckedContinuation { continuation in
            if let window = NSApp.keyWindow {
                panel.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            } else {
                panel.begin { continuation.resume(returning: $0) }
            }
        }
        guard response == .OK, let destination = panel.url else { return nil }
        do { return try await moveBundle(file, to: destination) }
        catch {
            NSWorkspace.shared.activateFileViewerSelecting([file])
            throw error
        }
    }

    nonisolated static func moveBundle(_ file: URL, to destination: URL) async throws -> URL {
        try await Task.detached(priority: .utility) {
            guard file.standardizedFileURL != destination.standardizedFileURL else { return file }
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: file)
            } else {
                try FileManager.default.moveItem(at: file, to: destination)
            }
            return destination
        }.value
    }

    private nonisolated static func exportWithCLI(binary: URL?, configPath: String, output: URL) async throws -> URL {
        guard let binary else { throw APIError(message: "找不到 Sluice 内核，重新安装完整的 Sluice.app") }
        return try await Task.detached {
            let process = Process()
            process.executableURL = binary
            process.arguments = ["diag", "export", output.path]
                + (FileManager.default.fileExists(atPath: configPath) ? [configPath] : [])
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw APIError(message: message.isEmpty ? "诊断导出失败（退出码 \(process.terminationStatus)）" : message)
            }
            return output
        }.value
    }
}

/// The app's part of a diagnostics bundle: recent events with their details, so an event can be
/// matched to what the user did, and the tail of the log list the Logs page shows. Both live
/// only in memory and were missing from bundles before.
enum AppDiagnosticsReport {
    static let fileName = "app-report.txt"
    static let logLimit = 3000

    @MainActor static func text(core: Core, events: AppEvents? = nil, now: Date = Date()) -> String {
        let state = "state: \(core.state)  profile: \(core.activeProfileName ?? "-")  config: \(core.configPath)"
        return text(events: (events ?? .shared).items, logs: core.logs, header: state, now: now)
    }

    static func text(events: [AppEvent], logs: [LogLine], header: String, now: Date = Date()) -> String {
        let clock = ISO8601DateFormatter()
        clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var out = "Sluice app report \(clock.string(from: now))\n"
        out += "app: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-"))\n"
        out += header + "\n\n"
        out += "--- events (\(events.count), newest first) ---\n"
        for event in events.sorted(by: { $0.date > $1.date }) {
            out += "\(clock.string(from: event.date)) [\(event.level.rawValue)] \(event.title)"
            if event.count > 1 { out += " ×\(event.count)" }
            if let resolved = event.resolvedAt { out += "  resolved \(clock.string(from: resolved))" }
            // `failed`/`app.action_failed` without a reason are errors the catalog does not name yet.
            out += "  key=\(event.key)\n"
            if let hint = event.hint, !hint.isEmpty { out += "    hint: \(hint)\n" }
            if let detail = event.detail, !detail.isEmpty {
                out += detail.split(separator: "\n", omittingEmptySubsequences: false).map { "    | \($0)" }.joined(separator: "\n") + "\n"
            }
        }
        let tail = logs.suffix(logLimit)
        out += "\n--- log (last \(tail.count) of \(logs.count)) ---\n"
        for line in tail { out += "\(line.time) \(line.level) \(line.message)\n" }
        return out
    }
}

extension Core {
    /// Saves a diagnostics bundle. Returns why it failed, for the caller to show; the notice of an
    /// earlier failure goes, since this export says afresh how things are.
    func exportDiagnostics(with exporter: DiagnosticsExporter = .shared, reportFolder: URL = Core.logDir) async -> String? {
        events.remove([.actionFailed], subject: L("导出诊断信息"))
        await exporter.export(api: state == .running ? api : nil, binary: coreBinary, configPath: configPath,
                              report: AppDiagnosticsReport.text(core: self), reportFolder: reportFolder)
        guard case .failed(let message) = exporter.state else { return nil }
        return message
    }
}
