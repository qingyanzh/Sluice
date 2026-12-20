import Foundation
import Darwin
import SluiceClaudeShared

@main
enum ClaudeExtensionMain {
    static func main() async {
        let reply: ClaudeExtensionReply
        do {
            var input = Data()
            while let chunk = try FileHandle.standardInput.read(upToCount: 65_537 - input.count), !chunk.isEmpty {
                input.append(chunk)
                guard input.count <= 65_536 else { throw ClaudeUsage.Failure(message: "扩展请求过大") }
            }
            let request = try JSONDecoder().decode(ClaudeExtensionRequest.self, from: input)
            guard request.protocolVersion == 1 else { throw ClaudeUsage.Failure(message: "扩展协议不兼容，更新扩展") }
            switch request.action {
            case .status:
                reply = ClaudeExtensionReply(capabilities: ClaudeExtensionReply.requiredCapabilities)
            case .desktopStatus:
                guard let directory = request.directory, directory.isFileURL else { throw ClaudeUsage.Failure.desktopLoginPending }
                reply = try await Task.detached {
                    ClaudeExtensionReply(desktopStatus: try ClaudeDesktopUsage.loginStatus(in: directory, allowInteraction: request.allowInteraction == true))
                }.value
            case .desktopUsage:
                guard let directory = request.directory, directory.isFileURL else { throw ClaudeUsage.Failure.missing }
                let interaction = request.allowInteraction == true
                let pid = request.requiredDesktopPID
                reply = try await ClaudeExtensionReply(desktopUsage: ClaudeDesktopUsage.query(directory: directory, cachedBilling: request.cachedBilling,
                    readSession: { try ClaudeDesktopUsage.session(in: $0, readPassword: { try ClaudeDesktopUsage.storagePassword(allowInteraction: interaction) }) },
                    readAPI: { try ClaudeDesktopAPI.read(in: $0, allowInteraction: interaction) },
                    requireDesktop: {
                        if let pid, pid <= 0 || kill(pid, 0) != 0 { throw ClaudeUsage.Failure.desktopNotRunning }
                    }))
            case .codeUsage:
                guard let source = request.source else { throw ClaudeUsage.Failure.missing }
                reply = try await ClaudeExtensionReply(usage: ClaudeUsage.query(source))
            case .resolveSource:
                guard let directory = request.directory, directory.isFileURL else { throw ClaudeUsage.Failure.missing }
                let source = try ClaudeUsage.source(at: directory)
                try await ClaudeUsage.validate(source)
                reply = ClaudeExtensionReply(source: source)
            }
        } catch is DecodingError {
            reply = ClaudeExtensionReply(error: "请求与 Claude 扩展不兼容，更新扩展")
        } catch {
            reply = ClaudeExtensionReply(error: (error as? ClaudeUsage.Failure)?.message ?? "扩展操作失败，检查授权或网络后重试")
        }
        do {
            var data = try JSONEncoder().encode(reply)
            data.append(10)
            try FileHandle.standardOutput.write(contentsOf: data)
        } catch {}
    }
}
