import Darwin
import Foundation

struct ProfilePathError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// The profile a client may have this helper's core run, as the path to hand the core.
///
/// The core runs as the profile file's owner (`run --as-owner`; a root-owned profile runs
/// the whole core as root), so the file decides whose rights the core gets. Without this
/// check any account whose app can reach the helper could name another user's profile, or
/// any root-owned file, and get a core running as that user or as root reading it.
///
/// Accepted: an absolute path whose resolved file is a regular file with one link, owned by
/// the client's effective uid and not group/other-writable, under directories owned by root
/// or the client that no one else can rename entries in (root-owned sticky directories such
/// as /private/tmp are fine). The resolved path is returned so the core opens what was
/// checked. A root client (CLI tests) may name root-owned profiles, as before.
func acceptedProfilePath(_ raw: String, clientUID: uid_t) throws -> String {
    guard raw.hasPrefix("/"), !raw.utf8.contains(0) else {
        throw ProfilePathError("the profile path must be absolute")
    }
    guard let resolvedC = realpath(raw, nil) else {
        throw ProfilePathError("can't read the profile at \(raw): \(String(cString: strerror(errno)))")
    }
    let resolved = String(cString: resolvedC)
    free(resolvedC)

    var st = stat()
    guard lstat(resolved, &st) == 0 else {
        throw ProfilePathError("can't read the profile at \(resolved): \(String(cString: strerror(errno)))")
    }
    guard st.st_mode & S_IFMT == S_IFREG else { throw ProfilePathError("the profile at \(resolved) is not a regular file") }
    // A hard link lets anyone present a file they don't own (a root one, say) under their path.
    guard st.st_nlink == 1 else { throw ProfilePathError("the profile at \(resolved) has more than one link") }
    guard st.st_uid == clientUID else {
        throw ProfilePathError("the profile at \(resolved) belongs to uid \(st.st_uid), not to the app's user (uid \(clientUID))")
    }
    guard st.st_mode & 0o022 == 0 else {
        throw ProfilePathError("the profile at \(resolved) is writable by other users")
    }

    var directory = (resolved as NSString).deletingLastPathComponent
    while true {
        var dir = stat()
        guard lstat(directory, &dir) == 0, dir.st_mode & S_IFMT == S_IFDIR else {
            throw ProfilePathError("can't read the profile's folder \(directory)")
        }
        let owner = dir.st_uid
        guard owner == 0 || owner == clientUID else {
            throw ProfilePathError("the profile's folder \(directory) belongs to another user (uid \(owner))")
        }
        let sharedWrite = dir.st_mode & 0o022 != 0
        let sticky = dir.st_mode & 0o1000 != 0 // S_ISVTX
        guard !sharedWrite || (owner == 0 && sticky) else {
            throw ProfilePathError("the profile's folder \(directory) is writable by other users")
        }
        if directory == "/" { break }
        directory = (directory as NSString).deletingLastPathComponent
    }
    return resolved
}
