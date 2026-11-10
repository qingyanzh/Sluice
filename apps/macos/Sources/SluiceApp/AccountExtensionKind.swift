import Foundation

enum AccountExtensionKind {
    case codex, claude

    var identifier: String { self == .codex ? "codex-desktop" : "claude-desktop" }
    var executableName: String { self == .codex ? "SluiceCodexExtension" : "SluiceClaudeExtension" }
    var locationKey: String { "extensions.\(identifier).installDirectory" }
    var enabledKey: String { "extensions.\(identifier).enabled" }
    var feed: URL { URL(string: "https://sluice.top/extensions/\(identifier)/manifest.json")! }
    var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Sluice/Extensions/\(identifier)")
    }

    func directory(in parent: URL) -> URL {
        parent.lastPathComponent == identifier ? parent : parent.appendingPathComponent(identifier, isDirectory: true)
    }

    func trusts(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == feed.host && (url.port == nil || url.port == 443)
            && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil
            && url.path.hasPrefix("/extensions/\(identifier)/")
            && !url.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
    }
}
