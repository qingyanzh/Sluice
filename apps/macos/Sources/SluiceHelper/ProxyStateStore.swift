import Darwin
import Foundation

/// The helper owns this journal. It is not read from a caller-provided path and
/// survives a daemon restart between takeover and restoration.
struct ProxyStateStore {
    let directory: URL
    let owner: uid_t
    var checkAncestors = false
    private var file: URL { directory.appendingPathComponent("system-proxy.plist") }

    static var live: Self {
        Self(directory: URL(fileURLWithPath: "/Library/Application Support/Sluice/ProxyState"), owner: 0, checkAncestors: true)
    }

    private func metadata(_ path: String) throws -> stat? {
        var value = stat()
        if lstat(path, &value) == 0 { return value }
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private func prepare() throws {
        if checkAncestors {
            var path = directory.deletingLastPathComponent()
            while path.path != "/" {
                if let value = try metadata(path.path) {
                    guard value.st_mode & S_IFMT == S_IFDIR, value.st_uid == owner, value.st_mode & 0o022 == 0 else {
                        throw HelperSystemProxy.Failure(errorDescription: "系统代理备份目录的上级路径不安全。")
                    }
                }
                path.deleteLastPathComponent()
            }
        }
        if try metadata(directory.path) == nil {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        guard let value = try metadata(directory.path), value.st_mode & S_IFMT == S_IFDIR,
              value.st_uid == owner, value.st_mode & 0o077 == 0 else {
            throw HelperSystemProxy.Failure(errorDescription: "系统代理备份目录必须由辅助程序拥有且仅所有者可访问。")
        }
    }

    private func openExisting() throws -> Int32? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var value = stat()
        guard fstat(fd, &value) == 0, value.st_mode & S_IFMT == S_IFREG,
              value.st_uid == owner, value.st_mode & 0o077 == 0, value.st_nlink == 1,
              value.st_size <= 4 * 1024 * 1024 else {
            close(fd)
            throw HelperSystemProxy.Failure(errorDescription: "系统代理备份文件的权限或类型不安全。")
        }
        return fd
    }

    func load() throws -> [String: HelperSystemProxy.Snapshot] {
        try prepare()
        guard let fd = try openExisting() else { return [:] }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let data = try handle.readToEnd() ?? Data()
        let value = try PropertyListSerialization.propertyList(from: data, format: nil)
        guard let root = value as? [String: Any], root["version"] as? Int == 1,
              let services = root["services"] as? [String: [String: Any]] else {
            throw HelperSystemProxy.Failure(errorDescription: "系统代理备份格式无效，未修改网络设置。")
        }
        var snapshots: [String: HelperSystemProxy.Snapshot] = [:]
        for (id, service) in services {
            guard let original = service["original"] as? [String: Any], let applied = service["applied"] as? [String: Any] else {
                throw HelperSystemProxy.Failure(errorDescription: "系统代理备份内容无效，未修改网络设置。")
            }
            snapshots[id] = .init(original: original, applied: applied)
        }
        return snapshots
    }

    func save(_ snapshots: [String: HelperSystemProxy.Snapshot]) throws {
        try prepare()
        if let fd = try openExisting() { close(fd) }
        if snapshots.isEmpty {
            if try metadata(file.path) != nil { try FileManager.default.removeItem(at: file) }
            return
        }
        let services = snapshots.mapValues { ["original": $0.original, "applied": $0.applied] }
        let data = try PropertyListSerialization.data(fromPropertyList: ["version": 1, "services": services], format: .binary, options: 0)
        let temporary = directory.appendingPathComponent(".proxy-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(temporary.path, file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
