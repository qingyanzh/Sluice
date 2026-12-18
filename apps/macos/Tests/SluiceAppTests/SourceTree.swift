import Foundation

/// The Swift sources the source checks read. A source folder (`SluiceApp`) keeps its files in
/// feature subfolders; a file is still known by its name, wherever it sits in the folder.
enum SourceTree {
    /// `apps/macos/Sources`.
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources").standardizedFileURL

    /// Every `.swift` file anywhere under `Sources/<folder>`, sorted by file name.
    static func files(_ folder: String = "SluiceApp") -> [URL] {
        guard let enumerator = FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil) else { return [] }
        return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// One file by its name (`NodeBrowser.swift`), or as `<folder>/<file name>`
    /// (`SluiceMenuKit/MenuBar.swift`); a bare name is in `SluiceApp`. Whatever subfolder holds it.
    static func file(_ name: String) -> URL {
        let parts = name.split(separator: "/", maxSplits: 1).map(String.init)
        let (folder, file) = parts.count == 2 ? (parts[0], parts[1]) : ("SluiceApp", name)
        return files(folder).first { $0.lastPathComponent == file } ?? root.appendingPathComponent(folder).appendingPathComponent(file)
    }

    /// `<folder>/<file name>` for a file under `Sources`, without its subfolders.
    static func key(_ url: URL) -> String {
        let relative = url.standardizedFileURL.path.dropFirst(root.path.count + 1)
        return "\(relative.split(separator: "/")[0])/\(url.lastPathComponent)"
    }
}
