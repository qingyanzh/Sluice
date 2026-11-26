import Foundation

/// Folders macOS privacy protection (TCC) keeps from processes the user has not allowed:
/// the Sluice core run as root by the Helper (enhanced mode) cannot read files in them and
/// gets "Operation not permitted", whatever its privileges.
enum ProtectedFolder {
    /// (path component under the home folder, name as Finder shows it)
    private static let folders: [(String, String)] = [
        ("Desktop", "桌面"), ("Documents", "文稿"), ("Downloads", "下载"),
        ("Library/Mobile Documents", "iCloud 云盘"), ("Library/CloudStorage", "云存储"),
    ]

    /// The protected folder `path` lies in, by its Finder name, for any user's home
    /// (`/Users/<name>/Desktop/…`) or a `file://` URL.
    static func name(of path: String) -> String? {
        var path = path
        if path.hasPrefix("file://") { path = URL(string: path)?.path ?? path }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 3, parts[0] == "Users" else { return nil }
        let rest = parts.dropFirst(2).joined(separator: "/") + "/"
        return folders.first { rest.hasPrefix($0.0 + "/") }.map(\.1)
    }

    /// The first protected file path named in an error message, with its folder's name.
    static func file(in message: String) -> (path: String, folder: String)? {
        guard let range = message.range(of: #"/Users/[^/\s:]+/[^:\n]+?\.[A-Za-z0-9]+"#, options: .regularExpression) else { return nil }
        let path = String(message[range])
        return name(of: path).map { (path, $0) }
    }
}
