import Darwin
import Foundation

enum FeedbackAttachments {
    static let maxCount = 5
    static let maxUploadBytes = 8 * 1024 * 1024

    static func payload(diagnostics: URL, attachments: [URL]) async throws -> Data {
        try await Task.detached(priority: .utility) {
            guard attachments.count <= maxCount else { throw APIError(message: L("最多添加 5 个附件")) }
            let diagnosticData = try readFile(diagnostics, limit: maxUploadBytes, limitError: L("诊断信息超过 8 MB，请先导出为文件再通过邮件发送"))
            guard !attachments.isEmpty else { return diagnosticData }

            let work = FileManager.default.temporaryDirectory.appendingPathComponent("Sluice-feedback-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: work) }

            let bundle = work.appendingPathComponent("Report", isDirectory: true)
            let folder = bundle.appendingPathComponent("Attachments", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try diagnosticData.write(to: bundle.appendingPathComponent("Sluice-diag.zip"))
            let limitError = L("诊断包和附件打包后须在 8 MB 以内，请移除部分附件后重试")
            var remaining = maxUploadBytes
            for (index, url) in attachments.enumerated() {
                let hasAccess = url.startAccessingSecurityScopedResource()
                defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
                let data = try readFile(url, limit: remaining, limitError: L("附件原始大小合计不能超过 8 MB"))
                remaining -= data.count
                // Number the entries so two files with the same name both survive.
                let filename = "\(index + 1)-\(url.lastPathComponent)"
                try data.write(to: folder.appendingPathComponent(filename))
            }

            let archive = work.appendingPathComponent("Report.zip")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-c", "-k", "--norsrc", "--noextattr", "--noqtn", bundle.path, archive.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw APIError(message: L("无法打包反馈附件，请重试")) }
            return try readFile(archive, limit: maxUploadBytes, limitError: limitError)
        }.value
    }

    private static func readFile(_ url: URL, limit: Int, limitError: String) throws -> Data {
        // Inspect the open descriptor and read at most one byte beyond the limit.
        // A symlink, directory or pipe must never add unexpected content to a report.
        let descriptor = url.isFileURL ? open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) : -1
        let unreadable = APIError(message: L("无法读取文件：\(url.lastPathComponent)"))
        guard descriptor >= 0 else { throw unreadable }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw unreadable }
        guard info.st_size <= limit else { throw APIError(message: limitError) }
        var data = Data()
        while let chunk = try file.read(upToCount: min(64 * 1024, limit - data.count + 1)), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= limit else { throw APIError(message: limitError) }
        }
        return data
    }
}
