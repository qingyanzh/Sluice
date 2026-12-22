//! The record of the DNS settings changed, kept so a crash or the next start can restore them.

use super::*;

/// Survives a crash so the next start can put the user's DNS settings back.
pub(super) const DNS_BACKUP: &str = "/var/tmp/sluice-dns-backup";

pub(super) const DNS_JOURNAL_LIMIT: u64 = 1024 * 1024;

pub(super) fn validate_dns_file(file: &std::fs::File) -> Result<()> {
    use std::os::unix::fs::MetadataExt;
    let metadata = file.metadata()?;
    anyhow::ensure!(
        metadata.is_file() && metadata.uid() == unsafe { libc::geteuid() } && metadata.mode() & 0o022 == 0 && metadata.nlink() == 1,
        "unsafe DNS journal ownership, permissions or file type"
    );
    Ok(())
}

/// /var/tmp is public: never follow links, read devices/FIFOs, or trust user-owned files.
pub(super) fn read_dns_journal(path: &str) -> Result<Option<String>> {
    use std::io::Read;
    use std::os::unix::fs::OpenOptionsExt;
    let file = match std::fs::OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK).open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    validate_dns_file(&file)?;
    anyhow::ensure!(file.metadata()?.len() <= DNS_JOURNAL_LIMIT, "DNS journal exceeds size limit");
    let mut text = String::new();
    file.take(DNS_JOURNAL_LIMIT + 1).read_to_string(&mut text)?;
    anyhow::ensure!(text.len() as u64 <= DNS_JOURNAL_LIMIT, "DNS journal exceeds size limit");
    Ok(Some(text))
}

/// Publish a complete private journal without overwriting anything at the public name.
pub(super) fn write_dns_journal(path: &str, text: &str) -> Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    anyhow::ensure!(text.len() as u64 <= DNS_JOURNAL_LIMIT, "DNS journal exceeds size limit");
    let temporary = format!("{path}.{:032x}.tmp", rand::random::<u128>());
    let mut file = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC).open(&temporary)?;
    let result: std::io::Result<()> = (|| {
        file.write_all(text.as_bytes())?;
        file.sync_all()?;
        // link(2), unlike rename, fails if a file or symlink appeared at path.
        std::fs::hard_link(&temporary, path)?;
        Ok(())
    })();
    let cleanup = std::fs::remove_file(&temporary);
    result?;
    cleanup?;
    Ok(())
}

/// Shared with SluiceHelper. Never unlink the lock file: the inode is the lock.
/// SystemGuard retains it until DNS restoration and teardown have completed.
pub(super) fn dns_journal_lock(path: &str) -> Result<std::fs::File> {
    use std::os::fd::AsRawFd;
    use std::os::unix::fs::OpenOptionsExt;
    let file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK)
        .open(path)?;
    validate_dns_file(&file)?;
    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Err(std::io::Error::last_os_error()).context("DNS journal is owned by a running core or recovery");
    }
    Ok(file)
}

pub(super) fn owns_dns_journal(path: &str, generation: &str) -> bool {
    read_dns_journal(path).is_ok_and(|text| text.as_deref() == Some(generation))
}

/// The DNS journal file and its lock. Whoever holds the lock owns tunnel DNS: the core for
/// its lifetime, netops for a core that runs as a user, or SluiceHelper's recovery.
pub struct DnsJournal {
    pub(super) path: String,
}

impl DnsJournal {
    pub fn system() -> Self {
        DnsJournal { path: DNS_BACKUP.to_string() }
    }
    pub fn at(path: impl Into<String>) -> Self {
        DnsJournal { path: path.into() }
    }
    pub(crate) fn lock(&self) -> Result<std::fs::File> {
        dns_journal_lock(&format!("{}.lock", self.path))
    }
    pub(crate) fn read(&self) -> Result<Option<String>> {
        read_dns_journal(&self.path)
    }
    pub(crate) fn write(&self, text: &str) -> Result<()> {
        write_dns_journal(&self.path, text)
    }
    /// Removes the journal if it is still `generation`; whether it is gone.
    pub(crate) fn clear(&self, generation: &str) -> bool {
        if !owns_dns_journal(&self.path, generation) {
            return false;
        }
        std::fs::remove_file(&self.path).is_ok()
    }
}

/// One journal line per network service: its name, then its manual DNS servers (none means
/// automatic).
pub(crate) fn parse_dns_journal(text: &str) -> Vec<(String, Vec<String>)> {
    text.lines()
        .filter_map(|l| {
            let mut parts = l.split('\t');
            Some((parts.next()?.to_string(), parts.filter(|s| !s.is_empty()).map(String::from).collect()))
        })
        .collect()
}

/// Restoring a backup older versions left (they pointed every network service at the
/// fake-IP resolver); this version never changes a physical service's DNS.
pub(super) fn set_dns(service: &str, servers: &[String]) -> Result<()> {
    let mut args = vec!["-setdnsservers", service];
    if servers.is_empty() {
        args.push("Empty");
    } else {
        args.extend(servers.iter().map(String::as_str));
    }
    sh("networksetup", &args).map(|_| ())
}

/// Restores DNS, retrying briefly; the backup file is kept unless every service was
/// restored, so the next start can finish the job.
pub(super) fn restore_dns(backup: &[(String, Vec<String>)], generation: &str) {
    if !journal::owns(generation) {
        return;
    }
    // Restore services together before the shutdown watchdog can terminate us.
    // Each command is bounded to 2 s; one retry stays within the 8 s exit budget.
    if restore_dns_services(backup, &set_dns, std::time::Duration::from_millis(300)) {
        journal::clear(generation);
    }
}

pub(super) fn restore_dns_services(
    backup: &[(String, Vec<String>)],
    set: &(impl Fn(&str, &[String]) -> Result<()> + Sync),
    retry_delay: std::time::Duration,
) -> bool {
    std::thread::scope(|scope| {
        let workers: Vec<_> = backup
            .iter()
            .map(|(service, servers)| {
                scope.spawn(move || {
                    let mut result = set(service, servers);
                    if result.is_err() {
                        std::thread::sleep(retry_delay);
                        result = set(service, servers);
                    }
                    if let Err(error) = result {
                        warn!("restore DNS for {service}: {error:#}; backup kept in {DNS_BACKUP}");
                        crate::problem::set(
                            "restore",
                            Some(
                                crate::problem::Problem::new(crate::problem::Code::NetworkRestoreFailed)
                                    .about("interface", service.as_str())
                                    .raw(format!("{error:#}")),
                            ),
                        );
                        false
                    } else {
                        true
                    }
                })
            })
            .collect();
        let mut all_ok = true;
        for worker in workers {
            if !worker.join().unwrap_or(false) {
                all_ok = false;
            }
        }
        all_ok
    })
}

/// Puts DNS back if a previous run died without cleaning up.
pub fn restore_stale_backup() {
    let Ok(_lock) = journal::lock() else { return };
    restore_stale_backup_locked();
}

pub(super) fn restore_stale_backup_locked() {
    let Ok(Some(text)) = journal::read() else { return };
    let backup = parse_dns_journal(&text);
    warn!("restoring DNS settings left over from a previous run");
    restore_dns(&backup, &text);
}
