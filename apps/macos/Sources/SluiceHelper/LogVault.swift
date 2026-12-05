import Compression
import Foundation
import SluiceHelperShared

/// How long the protected log store keeps what it archived (docs/design-notes.md “受保护的日志库”).
/// The only retention rule: the user-directory `sluice.log` is a working copy and keeps nothing.
struct LogVaultPolicy: Equatable {
    /// The current file is archived when it reaches this size.
    var activeLimit = 10 * 1024 * 1024
    /// Archives younger than this are never deleted, whatever their total size.
    var floor: TimeInterval = 72 * 3600
    /// Archives older than this are deleted.
    var keep: TimeInterval = 7 * 24 * 3600
    /// Between `floor` and `keep`, the oldest archives go while the total exceeds this.
    var cap = 1024 * 1024 * 1024

    static let standard = LogVaultPolicy()
}

/// Root-only protection of the store, by what XNU enforces (checked in the test VM, where
/// `sudo rm -rf` and `sudo mv` fail with EPERM): the folder and the current file are
/// append-only (`SF_APPEND`, `chflags sappnd`): new files and appended lines go in, nothing is
/// removed, truncated or renamed; an archive is immutable (`SF_IMMUTABLE`, `chflags schg`).
/// Only root sets or clears these. `SF_NOUNLINK` is not enforced by macOS and is not used.
/// The helper lifts a flag right before it removes something and puts it back after; a root
/// user who clears the flags on purpose can still delete. Injectable: tests are not root.
struct LogProtection {
    enum Kind: Equatable, Sendable { case folder, current, archive, none }

    var set: (_ path: String, _ kind: Kind) -> Bool

    static let mask = UInt32(SF_APPEND | SF_IMMUTABLE | SF_NOUNLINK)

    static let system = LogProtection { path, kind in
        var value = stat()
        guard lstat(path, &value) == 0 else { return false }
        let wanted: UInt32 = switch kind {
        case .folder, .current: UInt32(SF_APPEND)
        case .archive: UInt32(SF_IMMUTABLE)
        case .none: 0
        }
        let flags = value.st_flags & ~mask | wanted
        return flags == value.st_flags || lchflags(path, flags) == 0
    }

    /// Records calls instead of changing flags; for tests and non-root runs.
    static func recording(into calls: LockedCalls) -> LogProtection {
        LogProtection { path, kind in calls.append((path, kind)); return true }
    }
}

final class LockedCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(String, LogProtection.Kind)] = []
    func append(_ item: (String, LogProtection.Kind)) { lock.lock(); items.append(item); lock.unlock() }
    var all: [(path: String, kind: LogProtection.Kind)] { lock.lock(); defer { lock.unlock() }; return items.map { ($0.0, $0.1) } }
}

/// The archives of one stream (`core`, `events`) next to its current file: `core-<UTC>.log.gz`,
/// named by the time they were cut, which is also the time of their newest line.
enum LogArchive {
    static let stampFormat = "yyyyMMdd'T'HHmmss'Z'"

    static func formatter() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = stampFormat
        return f
    }

    /// `core-20261205T063000Z.log.gz` (or `-2` … when one second holds several) → its time.
    static func date(of name: String, stream: String) -> Date? {
        guard name.hasPrefix(stream + "-"), name.hasSuffix(".log.gz") || name.hasSuffix(".log") else { return nil }
        let stamp = name.dropFirst(stream.count + 1).prefix(16)
        return formatter().date(from: String(stamp))
    }

    struct Entry: Equatable {
        let name: String; let date: Date; let size: Int
        /// The `-2`, `-3` … of archives cut within the same second; 1 for the first.
        var sequence = 1
    }

    static func sequence(of name: String, stream: String) -> Int {
        let rest = name.dropFirst(stream.count + 1 + 16)
        guard rest.first == "-" else { return 1 }
        return Int(rest.dropFirst().prefix { $0.isNumber }) ?? 1
    }

    static func list(in directory: String, stream: String) -> [Entry] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return names.compactMap { name in
            guard let date = date(of: name, stream: stream) else { return nil }
            var value = stat()
            guard lstat(directory + "/" + name, &value) == 0, value.st_mode & S_IFMT == S_IFREG else { return nil }
            return Entry(name: name, date: date, size: Int(value.st_size), sequence: sequence(of: name, stream: stream))
        }.sorted { ($0.date, $0.sequence) < ($1.date, $1.sequence) }
    }

    /// Which archives the policy deletes now: past `keep`, then the oldest past `floor` while
    /// the rest still exceed `cap`. Nothing younger than `floor` is ever chosen.
    static func expired(_ entries: [Entry], policy: LogVaultPolicy, now: Date) -> [Entry] {
        var doomed: [Entry] = []
        var kept: [Entry] = []
        for entry in entries {
            if now.timeIntervalSince(entry.date) > policy.keep { doomed.append(entry) } else { kept.append(entry) }
        }
        var total = kept.reduce(0) { $0 + $1.size }
        for entry in kept where total > policy.cap && now.timeIntervalSince(entry.date) > policy.floor {
            doomed.append(entry)
            total -= entry.size
        }
        return doomed
    }
}

/// gzip (RFC 1952) around the Compression framework's raw DEFLATE (`COMPRESSION_ZLIB`), so
/// archives open with `zcat` and Rust's `flate2`.
enum Gzip {
    static func compress(_ data: Data) -> Data? {
        var out = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3])
        let capacity = data.count + data.count / 16 + 4096
        var deflated = Data(count: capacity)
        let written = deflated.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                          src.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(bitPattern: 1)!, data.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 || data.isEmpty else { return nil }
        if data.isEmpty { out.append(contentsOf: [3, 0]) } else { out.append(deflated.prefix(written)) }
        var crc = crc32(data), size = UInt32(truncatingIfNeeded: data.count)
        withUnsafeBytes(of: &crc) { out.append(contentsOf: $0) }   // little endian on Apple platforms
        withUnsafeBytes(of: &size) { out.append(contentsOf: $0) }
        return out
    }

    private static let table: [UInt32] = (0..<256).map { n in
        (0..<8).reduce(UInt32(n)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    }

    static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(UInt32.max) { table[Int(($0 ^ UInt32($1)) & 0xff)] ^ ($0 >> 8) }
    }
}

/// One stream of the protected store: the current file (`core.log`) and its archives. Safe to
/// share between the core's pipe reader and the app's `appendLog`; reopening checks inode
/// identity so outside interference heals on the next write. Opening never follows a planted
/// file or directory symlink.
///
/// A new run appends to the current file after a marker line, so the core restarts that
/// network changes and profile switches cause do not cut the log into many small archives.
final class RotatingCoreLog: @unchecked Sendable {
    let path: String
    let directory: String
    let stream: String
    let policy: LogVaultPolicy
    private let protection: LogProtection
    private let now: () -> Date
    private let lock = NSLock()
    private var handle: FileHandle?
    private var size = 0

    var limit: Int { policy.activeLimit }

    init(path: String, policy: LogVaultPolicy = .standard, protection: LogProtection = .system,
         now: @escaping () -> Date = Date.init, runMarker: String? = nil) throws {
        precondition(policy.activeLimit > 0)
        self.path = path
        let url = URL(fileURLWithPath: path)
        self.directory = url.deletingLastPathComponent().path
        self.stream = url.deletingPathExtension().lastPathComponent
        self.policy = policy
        self.protection = protection
        self.now = now
        lock.lock(); defer { lock.unlock() }
        try ensureDirectory()
        try adoptPreviousFile()
        var st = stat()
        if lstat(path, &st) == 0, Int(st.st_size) >= policy.activeLimit { try archiveCurrent() }
        try reopenIfNeeded()
        prune()
        if let runMarker { try writeLocked(Data(((size > 0 ? "\n" : "") + runMarker + "\n").utf8)) }
    }

    deinit { try? handle?.close() }

    convenience init(path: String, limit: Int, protection: LogProtection = .system, runMarker: String? = nil) throws {
        var policy = LogVaultPolicy.standard
        policy.activeLimit = limit
        try self.init(path: path, policy: policy, protection: protection, runMarker: runMarker)
    }

    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        var st = stat()
        guard lstat(directory, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
              st.st_uid == geteuid(), st.st_mode & 0o022 == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        _ = protection.set(directory, .folder)
    }

    /// Before the store, a full `core.log` moved to `core.previous.log`. It becomes an archive.
    private func adoptPreviousFile() throws {
        let previous = directory + "/" + stream + ".previous.log"
        guard let data = readOwnFile(previous) else { return }
        try store(data.suffix(4 * policy.activeLimit))
        remove(previous)
    }

    /// The file's bytes if it is a regular file of ours with one link; nil otherwise.
    private func readOwnFile(_ file: String) -> Data? {
        let fd = open(file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let reader = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == geteuid(), st.st_nlink == 1 else { return nil }
        // An old, unbounded log keeps its newest part only.
        let budget = UInt64(4 * policy.activeLimit)
        if UInt64(st.st_size) > budget { try? reader.seek(toOffset: UInt64(st.st_size) - budget) }
        return try? reader.readToEnd() ?? Data()
    }

    /// Writes one archive, named by the time it is cut, and protects it.
    private func store(_ data: Data) throws {
        guard !data.isEmpty else { return }
        let formatter = LogArchive.formatter()
        let stamp = formatter.string(from: now())
        let compressed = Gzip.compress(data)
        let suffix = compressed == nil ? ".log" : ".log.gz"
        var name = "\(stream)-\(stamp)\(suffix)", n = 2
        while FileManager.default.fileExists(atPath: directory + "/" + name) { name = "\(stream)-\(stamp)-\(n)\(suffix)"; n += 1 }
        let target = directory + "/" + name
        let fd = open(target, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let out = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try out.write(contentsOf: compressed ?? data)
            try out.synchronize()
            try out.close()
        } catch { unlink(target); throw error }
        _ = protection.set(target, .archive)
    }

    /// The current file becomes an archive; the next write opens a new one.
    private func archiveCurrent() throws {
        try? handle?.close(); handle = nil
        if let data = readOwnFile(path) { try store(data) }
        let failure = remove(path)
        if failure != 0, failure != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO) }
        size = 0
        prune()
    }

    /// Deletes what the policy no longer keeps, and protects every archive it keeps (also
    /// ones another helper version or a person put there); the only place that removes archives.
    private func prune() {
        let entries = LogArchive.list(in: directory, stream: stream)
        let doomed = LogArchive.expired(entries, policy: policy, now: now())
        for entry in doomed { remove(directory + "/" + entry.name) }
        for entry in entries where !doomed.contains(entry) { _ = protection.set(directory + "/" + entry.name, .archive) }
    }

    /// The only way the store loses a file: lift its flag and the folder's for the unlink.
    /// Returns 0 or the unlink's errno.
    @discardableResult
    private func remove(_ file: String) -> Int32 {
        _ = protection.set(file, .none)
        _ = protection.set(directory, .none)
        let result = unlink(file) == 0 ? 0 : errno
        _ = protection.set(directory, .folder)
        return result
    }

    private func reopenIfNeeded() throws {
        var named = stat(), opened = stat()
        if let handle, lstat(path, &named) == 0,
           fstat(handle.fileDescriptor, &opened) == 0,
           named.st_dev == opened.st_dev, named.st_ino == opened.st_ino {
            size = Int(opened.st_size)
            return
        }
        try? handle?.close(); handle = nil
        try ensureDirectory()
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
              opened.st_uid == geteuid(), opened.st_nlink == 1 else {
            close(fd); throw CocoaError(.fileWriteNoPermission)
        }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        size = Int(opened.st_size)
        _ = protection.set(path, .current)
    }

    func write(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        try writeLocked(data)
    }

    /// Marks the start of a run, on a line of its own.
    func mark(_ marker: String) throws {
        lock.lock(); defer { lock.unlock() }
        try reopenIfNeeded()
        try writeLocked(Data(((size > 0 ? "\n" : "") + marker + "\n").utf8))
    }

    private func writeLocked(_ data: Data) throws {
        var offset = 0
        do {
            while offset < data.count {
                try reopenIfNeeded()
                if size >= limit { try archiveCurrent(); try reopenIfNeeded() }
                let count = min(data.count - offset, limit - size)
                try handle?.write(contentsOf: data.subdata(in: offset..<(offset + count)))
                size += count; offset += count
            }
        } catch {
            try? handle?.close(); handle = nil
            throw error
        }
    }
}

/// One writer per stream for the helper's lifetime, shared by the core's pipe and `appendLog`.
/// Creation is retried on the next use when the folder could not be prepared.
enum LogStreams {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var writers: [HelperLogStream: RotatingCoreLog] = [:]

    static func path(_ stream: HelperLogStream, directory: String) -> String { directory + "/" + stream.rawValue + ".log" }

    static func writer(_ stream: HelperLogStream, directory: String) throws -> RotatingCoreLog {
        lock.lock(); defer { lock.unlock() }
        if let writer = writers[stream] { return writer }
        let writer = try RotatingCoreLog(path: path(stream, directory: directory))
        writers[stream] = writer
        return writer
    }

    /// Validates an `appendLog` request; the stream name and size come from a client.
    static func append(stream name: String, data: Data, directory: String) -> String? {
        guard let stream = HelperLogStream(rawValue: name) else { return "unknown log stream" }
        guard data.count <= HelperLogStream.maxChunk else { return "log chunk too large" }
        do { try writer(stream, directory: directory).write(data); return nil }
        catch { return "log write failed: \(error.localizedDescription)" }
    }
}
