//! Shared, owner-scoped resource caches. Privileged and ordinary cores use the
//! profile owner's cache; cache replacement is deferred until a build succeeds.
use anyhow::{Context, Result};
use std::{
    cell::RefCell,
    ffi::{CStr, CString},
    fs::{File, OpenOptions},
    io::{self, Read, Write},
    os::{
        fd::{AsRawFd, FromRawFd},
        unix::fs::{MetadataExt, OpenOptionsExt},
    },
    path::{Path, PathBuf},
};

/// Who a profile belongs to. A privileged core runs as root without the user's
/// environment, so everything the profile means by "the user's files" comes from here,
/// never from `HOME` or the working directory of whichever process loads it.
#[derive(Clone)]
struct Owner {
    uid: u32,
    directory: PathBuf,
    home: Option<PathBuf>,
    profile_dir: Option<PathBuf>,
}
struct Pending {
    path: PathBuf,
    bytes: Vec<u8>,
    uid: u32,
    modified: Option<std::time::SystemTime>,
}
tokio::task_local! {
    static OWNER: Owner;
    static WRITES: RefCell<Vec<Pending>>;
}

/// The home folder of `uid` from the password database (`getpwuid_r`: safe from any thread).
pub(crate) fn home(uid: u32) -> io::Result<PathBuf> {
    let mut user = std::mem::MaybeUninit::<libc::passwd>::uninit();
    let mut found = std::ptr::null_mut();
    let mut buffer = vec![0u8; 16384];
    loop {
        let code = unsafe { libc::getpwuid_r(uid, user.as_mut_ptr(), buffer.as_mut_ptr().cast(), buffer.len(), &mut found) };
        if code == libc::ERANGE && buffer.len() < 1024 * 1024 {
            buffer.resize(buffer.len() * 2, 0);
            continue;
        }
        if code != 0 {
            return Err(io::Error::from_raw_os_error(code));
        }
        if found.is_null() {
            return Err(io::Error::new(io::ErrorKind::NotFound, "profile owner has no home directory"));
        }
        let user = unsafe { user.assume_init() };
        if user.pw_dir.is_null() {
            return Err(io::Error::new(io::ErrorKind::NotFound, "profile owner has no home directory"));
        }
        return Ok(PathBuf::from(unsafe { CStr::from_ptr(user.pw_dir) }.to_string_lossy().into_owned()));
    }
}

fn profile_owner(path: &Path) -> io::Result<Owner> {
    let uid = std::fs::metadata(path)?.uid();
    let owner_home = home(uid);
    let directory = if let Some(directory) = std::env::var_os("SLUICE_CACHE_DIR") {
        let directory = PathBuf::from(directory);
        if !directory.is_absolute() {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "SLUICE_CACHE_DIR must be absolute"));
        }
        directory
    } else {
        owner_home.as_ref().map_err(|e| io::Error::new(e.kind(), e.to_string()))?.join("Library/Caches/Sluice")
    };
    let parent = path.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new("."));
    Ok(Owner { uid, directory, home: owner_home.ok(), profile_dir: std::path::absolute(parent).ok() })
}

/// The home folder of the user the loaded profile belongs to. Outside a profile scope it
/// is this process's user: `HOME` when it is absolute, else the password database. Never
/// a relative path, so a missing `HOME` cannot make paths depend on the working directory.
pub fn user_home() -> io::Result<PathBuf> {
    if let Ok(home) = OWNER.try_with(|owner| owner.home.clone()) {
        return home.ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "the profile's owner has no home directory"));
    }
    if let Some(home) = std::env::var_os("HOME").map(PathBuf::from).filter(|home| home.is_absolute()) {
        return Ok(home);
    }
    home(unsafe { libc::geteuid() })
}

/// A path written in a profile: `~/…` is the profile owner's home, a relative path is
/// the profile's folder, an absolute path is itself. The same file whether the core runs
/// as the user, as root under the helper, or as `sluice check` on a sibling copy.
pub fn profile_path(written: &str) -> io::Result<PathBuf> {
    if written == "~" {
        return user_home();
    }
    if let Some(rest) = written.strip_prefix("~/") {
        return Ok(user_home()?.join(rest));
    }
    let path = PathBuf::from(written);
    if path.is_absolute() {
        return Ok(path);
    }
    match OWNER.try_with(|owner| owner.profile_dir.clone()) {
        Ok(Some(dir)) => Ok(dir.join(path)),
        _ => std::path::absolute(&path),
    }
}

/// Tests: run `future` with an isolated cache directory owned by this process's user.
#[cfg(test)]
pub(crate) async fn with_test_directory<T>(directory: PathBuf, future: impl std::future::Future<Output = T>) -> T {
    OWNER.scope(Owner { uid: unsafe { libc::geteuid() }, directory, home: None, profile_dir: None }, future).await
}

/// Synchronous consumers such as diagnostic export use the same profile-owner cache.
pub(crate) fn directory_for_profile(path: &Path) -> io::Result<PathBuf> {
    Ok(profile_owner(path)?.directory)
}

/// The profile owner's cache directory and uid, for a file written later from tasks that do
/// not carry the profile's scope (the fake-IP table, written while the core runs).
pub(crate) fn owner_for_profile(path: &Path) -> io::Result<(PathBuf, u32)> {
    let owner = profile_owner(path)?;
    Ok((owner.directory, owner.uid))
}

pub async fn with_profile<T>(path: &str, future: impl std::future::Future<Output = Result<T>>) -> Result<T> {
    let owner = profile_owner(Path::new(path)).with_context(|| format!("read profile owner {path}"))?;
    OWNER.scope(owner, future).await
}

pub fn directory() -> PathBuf {
    OWNER.try_with(|owner| owner.directory.clone()).unwrap_or_else(|_| legacy_directory())
}

fn legacy_directory() -> PathBuf {
    if let Some(directory) = std::env::var_os("SLUICE_CACHE_DIR") {
        return directory.into();
    }
    std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(std::env::temp_dir).join("Library/Caches/Sluice")
}

/// Old privileged builds may have a separate cache. It remains a read-only
/// fallback; all new writes go to the profile owner's shared cache.
pub fn candidates(path: &Path) -> Vec<PathBuf> {
    let mut paths = vec![path.to_path_buf()];
    if unsafe { libc::geteuid() } == 0 && OWNER.try_with(|owner| owner.uid != 0).unwrap_or(false) {
        if let Some(name) = path.file_name() {
            let old = legacy_directory().join(name);
            if old != path {
                paths.push(old);
            }
        }
    }
    paths
}

pub async fn transaction<T>(future: impl std::future::Future<Output = Result<T>>) -> Result<T> {
    if WRITES.try_with(|_| ()).is_ok() {
        return future.await;
    }
    WRITES
        .scope(RefCell::new(Vec::new()), async {
            let value = future.await?;
            let writes = WRITES.with(|writes| writes.take());
            for write in writes {
                if let Err(error) = atomic_write(&write.path, &write.bytes, write.uid, write.modified) {
                    log::warn!("cannot persist resource cache: {error}; previous cache retained");
                }
            }
            Ok(value)
        })
        .await
}

pub fn needs_owner_repair(path: &Path) -> bool {
    (unsafe { libc::geteuid() }) == 0
        && OWNER
            .try_with(|owner| owner.uid != 0 && path.parent() == Some(owner.directory.as_path()) && std::fs::metadata(path).is_ok_and(|meta| meta.uid() == 0))
            .unwrap_or(false)
}

pub fn discard_pending() {
    let _ = WRITES.try_with(|writes| writes.borrow_mut().clear());
}

pub fn read(path: &Path) -> io::Result<Vec<u8>> {
    if let Some(bytes) = WRITES.try_with(|writes| writes.borrow().iter().rev().find(|w| w.path == path).map(|w| w.bytes.clone())).ok().flatten() {
        return Ok(bytes);
    }
    // Non-blocking open: a FIFO planted in the cache would otherwise block here, before
    // the file type is checked. Reads of a regular file are unaffected by the flag.
    let file = OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(path)?;
    let metadata = file.metadata()?;
    if !metadata.is_file() || metadata.nlink() != 1 || metadata.len() > 32 << 20 {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "invalid cache file"));
    }
    let mut bytes = Vec::new();
    file.take((32 << 20) + 1).read_to_end(&mut bytes)?;
    if bytes.len() > 32 << 20 {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "cache file too large"));
    }
    Ok(bytes)
}

pub fn age(path: &Path) -> Option<std::time::Duration> {
    if let Some(modified) = WRITES.try_with(|writes| writes.borrow().iter().rev().find(|w| w.path == path).map(|w| w.modified)).ok().flatten() {
        return modified.map(|time| time.elapsed().ok()).unwrap_or(Some(std::time::Duration::ZERO));
    }
    std::fs::metadata(path).ok()?.modified().ok()?.elapsed().ok()
}

pub fn write(path: &Path, bytes: &[u8]) -> io::Result<()> {
    write_dated(path, bytes, None)
}

pub fn write_dated(path: &Path, bytes: &[u8], modified: Option<std::time::SystemTime>) -> io::Result<()> {
    let uid = OWNER.try_with(|owner| owner.uid).unwrap_or_else(|_| unsafe { libc::geteuid() });
    if WRITES.try_with(|writes| writes.borrow_mut().push(Pending { path: path.into(), bytes: bytes.to_vec(), uid, modified })).is_ok() {
        return Ok(());
    }
    atomic_write(path, bytes, uid, modified)
}

pub(crate) fn atomic_write(path: &Path, bytes: &[u8], uid: u32, modified: Option<std::time::SystemTime>) -> io::Result<()> {
    let parent = path.parent().ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "missing cache directory"))?;
    let privileged = unsafe { libc::geteuid() } == 0 && uid != 0;
    // Create privileged cache directories relative to an already-open, user-owned
    // parent. A user must not redirect a root mkdir/chown through a parent symlink.
    let directory = if privileged {
        let base = parent.parent().ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "missing cache parent"))?;
        let base = OpenOptions::new().read(true).custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW).open(base)?;
        if base.metadata()?.uid() != uid {
            return Err(io::Error::new(io::ErrorKind::PermissionDenied, "cache parent belongs to another user"));
        }
        let name =
            CString::new(parent.file_name().ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "missing cache directory name"))?.as_encoded_bytes())?;
        let created = unsafe { libc::mkdirat(base.as_raw_fd(), name.as_ptr(), 0o700) } == 0;
        if !created && io::Error::last_os_error().kind() != io::ErrorKind::AlreadyExists {
            return Err(io::Error::last_os_error());
        }
        let fd = unsafe { libc::openat(base.as_raw_fd(), name.as_ptr(), libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        let directory = unsafe { File::from_raw_fd(fd) };
        if (created || directory.metadata()?.uid() == 0) && unsafe { libc::fchown(fd, uid, !0) } != 0 {
            return Err(io::Error::last_os_error());
        }
        directory
    } else {
        std::fs::create_dir_all(parent)?;
        OpenOptions::new().read(true).custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW).open(parent)?
    };
    // Pin the directory descriptor. Neither temporary writes nor rename may
    // follow a planted file/directory symlink, and root must leave user-owned files.
    if directory.metadata()?.uid() != uid {
        return Err(io::Error::new(io::ErrorKind::PermissionDenied, "cache directory belongs to another user"));
    }
    let name = CString::new(path.file_name().ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "missing cache name"))?.as_encoded_bytes())?;
    let temporary = CString::new(format!(".sluice-cache-{:016x}.tmp", rand::random::<u64>())).unwrap();
    let fd = unsafe { libc::openat(directory.as_raw_fd(), temporary.as_ptr(), libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW, 0o600) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let mut file = unsafe { File::from_raw_fd(fd) };
    let result = (|| {
        if privileged && unsafe { libc::fchown(fd, uid, !0) } != 0 {
            return Err(io::Error::last_os_error());
        }
        file.write_all(bytes)?;
        if let Some(modified) = modified {
            file.set_modified(modified)?;
        }
        file.sync_all()?;
        if unsafe { libc::renameat(directory.as_raw_fd(), temporary.as_ptr(), directory.as_raw_fd(), name.as_ptr()) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    })();
    if result.is_err() {
        unsafe {
            libc::unlinkat(directory.as_raw_fd(), temporary.as_ptr(), 0);
        }
    }
    result
}

pub(crate) fn owner_uid() -> u32 {
    OWNER.try_with(|owner| owner.uid).unwrap_or_else(|_| unsafe { libc::geteuid() })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[tokio::test]
    async fn failed_or_cancelled_transaction_never_replaces_last_good_bytes() {
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-cache-transaction-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&root).unwrap();
        let path = root.join("nodes.txt");
        write(&path, b"old nodes").unwrap();
        let result: Result<()> = transaction(async {
            write(&path, b"candidate nodes")?;
            assert_eq!(read(&path)?, b"candidate nodes");
            assert_eq!(std::fs::read(&path)?, b"old nodes");
            anyhow::bail!("router validation failed");
        })
        .await;
        assert!(result.is_err());
        assert_eq!(read(&path).unwrap(), b"old nodes");
        let (started, ready) = tokio::sync::oneshot::channel();
        let target = path.clone();
        let task = tokio::spawn(transaction(async move {
            write(&target, b"cancelled download")?;
            let _ = started.send(());
            std::future::pending::<Result<()>>().await
        }));
        ready.await.unwrap();
        task.abort();
        let _ = task.await;
        assert_eq!(read(&path).unwrap(), b"old nodes");
        transaction(async {
            write(&path, b"new validated nodes")?;
            Ok(())
        })
        .await
        .unwrap();
        assert_eq!(read(&path).unwrap(), b"new validated nodes");
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    }

    #[tokio::test]
    async fn profile_owner_scope_is_shared_and_does_not_escape_to_other_tasks() {
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-cache-owner-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&root).unwrap();
        let profile = root.join("profile.conf");
        std::fs::write(&profile, "[Rule]\nFINAL,DIRECT\n").unwrap();
        let uid = std::fs::metadata(&profile).unwrap().uid();
        let expected = std::env::var_os("SLUICE_CACHE_DIR").map(PathBuf::from).unwrap_or_else(|| home(uid).unwrap().join("Library/Caches/Sluice"));
        assert_eq!(directory_for_profile(&profile).unwrap(), expected);
        with_profile(profile.to_str().unwrap(), async {
            assert_eq!(directory(), expected);
            assert_eq!(OWNER.with(|owner| owner.uid), uid);
            assert!(tokio::spawn(async { OWNER.try_with(|_| ()).is_err() }).await.unwrap());
            Ok(())
        })
        .await
        .unwrap();
        assert!(OWNER.try_with(|_| ()).is_err());
    }

    /// The helper's root core has no `HOME` and runs in another folder: paths written in a
    /// profile must still name the owner's files, the same ones `sluice check` reads.
    #[tokio::test]
    async fn profile_paths_come_from_the_owner_and_the_profile_folder() {
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-profile-paths-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&root).unwrap();
        let profile = root.join("profile.conf");
        std::fs::write(&profile, "[Rule]\nFINAL,DIRECT\n").unwrap();
        let owner_home = home(std::fs::metadata(&profile).unwrap().uid()).unwrap();
        let folder = std::path::absolute(&root.0).unwrap();
        with_profile(profile.to_str().unwrap(), async {
            assert_eq!(user_home()?, owner_home);
            assert_eq!(profile_path("~/Library/x")?, owner_home.join("Library/x"));
            assert_eq!(profile_path("ca.crt")?, folder.join("ca.crt"));
            assert_eq!(profile_path("/abs/ca.crt")?, PathBuf::from("/abs/ca.crt"));
            Ok(())
        })
        .await
        .unwrap();
        assert!(user_home().unwrap().is_absolute(), "outside a profile it is never relative");
    }

    #[tokio::test]
    async fn the_default_mitm_ca_is_read_from_the_profile_owner() {
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-profile-ca-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&root).unwrap();
        let profile = root.join("profile.conf");
        std::fs::write(&profile, "[Rule]\nFINAL,DIRECT\n").unwrap();
        let owner_home = home(std::fs::metadata(&profile).unwrap().uid()).unwrap();
        let expected = owner_home.join("Library/Application Support/Sluice");
        with_profile(profile.to_str().unwrap(), async {
            assert_eq!(crate::mitm::default_dir()?, expected);
            // A relative ca-cert is the profile folder's, whatever the working directory.
            let (cert, key) = crate::mitm::Ca::generate()?;
            std::fs::write(root.join("own.crt"), cert)?;
            std::fs::write(root.join("own.key"), key)?;
            let cfg = crate::mitm::MitmConfig {
                hostnames: vec!["example.com".into()],
                ca_cert: Some("own.crt".into()),
                ca_key: Some("own.key".into()),
                ..Default::default()
            };
            assert!(crate::mitm::Mitm::new(&cfg)?.is_some());
            Ok(())
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    #[ignore = "runs as root with SUDO_UID; writes only to an isolated temporary cache"]
    async fn privileged_writer_keeps_cache_readable_by_the_profile_owner() {
        use std::os::unix::process::CommandExt;
        assert_eq!(unsafe { libc::geteuid() }, 0);
        let uid: u32 = std::env::var("SUDO_UID").unwrap().parse().unwrap();
        assert_ne!(uid, 0);
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-root-cache-{}", rand::random::<u64>())));
        let base = root.join("user-caches");
        std::fs::create_dir_all(&base).unwrap();
        let base_file = File::open(&base).unwrap();
        assert_eq!(unsafe { libc::fchown(base_file.as_raw_fd(), uid, !0) }, 0);
        let directory = base.join("Sluice");
        let path = directory.join("nodes.txt");
        OWNER
            .scope(
                Owner { uid, directory: directory.clone(), home: None, profile_dir: None },
                transaction(async {
                    write(&path, b"shared nodes")?;
                    Ok(())
                }),
            )
            .await
            .unwrap();
        assert_eq!(std::fs::metadata(&directory).unwrap().uid(), uid);
        assert_eq!(std::fs::metadata(&path).unwrap().uid(), uid);
        let output = std::process::Command::new("/bin/cat").arg(&path).uid(uid).output().unwrap();
        assert!(output.status.success());
        assert_eq!(output.stdout, b"shared nodes");
        // Repair ownership left by earlier privileged builds without truncating
        // the file, then verify an ordinary process can still consume it.
        for target in [&directory, &path] {
            let file = File::open(target).unwrap();
            assert_eq!(unsafe { libc::fchown(file.as_raw_fd(), 0, !0) }, 0);
        }
        OWNER
            .scope(
                Owner { uid, directory, home: None, profile_dir: None },
                transaction(async {
                    assert!(needs_owner_repair(&path));
                    write(&path, b"repaired shared nodes")?;
                    Ok(())
                }),
            )
            .await
            .unwrap();
        let output = std::process::Command::new("/bin/cat").arg(&path).uid(uid).output().unwrap();
        assert!(output.status.success());
        assert_eq!(output.stdout, b"repaired shared nodes");
        assert_eq!(std::fs::metadata(&path).unwrap().uid(), uid);
    }

    #[test]
    fn cache_writes_do_not_follow_symlinks_or_leave_readable_secrets() {
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-cache-links-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&root).unwrap();
        let victim = root.join("victim");
        std::fs::write(&victim, b"untouched").unwrap();
        let cache = root.join("cache");
        std::os::unix::fs::symlink(&victim, &cache).unwrap();
        assert!(read(&cache).is_err());
        write(&cache, b"secret nodes").unwrap();
        assert_eq!(std::fs::read(&victim).unwrap(), b"untouched");
        assert_eq!(read(&cache).unwrap(), b"secret nodes");
        let link = root.join("linked-directory");
        std::os::unix::fs::symlink(&*root, &link).unwrap();
        assert!(write(&link.join("unsafe"), b"no").is_err());
        assert!(!root.join("unsafe").exists());
    }

    #[test]
    fn a_fifo_in_the_cache_is_refused_without_blocking() {
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-cache-fifo-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&root).unwrap();
        let fifo = root.join("fifo");
        let name = CString::new(fifo.as_os_str().as_encoded_bytes()).unwrap();
        assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0);
        // No writer ever opens it: a blocking open would hang the test here.
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let _ = tx.send(read(&fifo).is_err());
        });
        assert_eq!(rx.recv_timeout(std::time::Duration::from_secs(5)), Ok(true));
    }
}
