import Darwin
import Foundation

/// Watches the directory itself, not each profile's contents. Finder copies,
/// external renames and removals therefore update every profile picker/menu.
final class ProfileDirectoryMonitor: @unchecked Sendable {
    private let directory: URL
    private let changed: @MainActor () -> Void
    private let queue = DispatchQueue(label: "sluice.profile-directory", qos: .utility)
    private var directorySource: DispatchSourceFileSystemObject?
    private var parentSource: DispatchSourceFileSystemObject?
    private var directoryIdentity: FileIdentity?
    private var pending: DispatchWorkItem?

    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    init(directory: URL, changed: @escaping @MainActor () -> Void) {
        self.directory = directory
        self.changed = changed
        queue.async { [weak self] in
            guard let self else { return }
            parentSource = watch(directory.deletingLastPathComponent())
            ensureDirectorySource()
            notify()
        }
    }

    private func watch(_ url: URL) -> DispatchSourceFileSystemObject? {
        let descriptor = open(url.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .attrib], queue: queue)
        source.setEventHandler { [weak self] in self?.scheduleRefresh() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    private func ensureDirectorySource() {
        var value = stat()
        let exists = lstat(directory.path, &value) == 0 && (value.st_mode & S_IFMT) == S_IFDIR
        let identity = exists ? FileIdentity(device: value.st_dev, inode: value.st_ino) : nil
        guard identity != directoryIdentity || (identity != nil && directorySource == nil) else { return }
        directorySource?.cancel()
        directorySource = nil
        directoryIdentity = identity
        if identity != nil { directorySource = watch(directory) }
    }

    private func scheduleRefresh() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            ensureDirectorySource()
            notify()
        }
        pending = work
        queue.asyncAfter(deadline: .now() + .milliseconds(120), execute: work)
    }

    private func notify() {
        let changed = changed
        Task { @MainActor in changed() }
    }

    deinit {
        pending?.cancel()
        directorySource?.cancel()
        parentSource?.cancel()
    }
}
