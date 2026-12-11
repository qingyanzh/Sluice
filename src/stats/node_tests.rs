//! Every node test the core runs, kept by the core: the app's availability history and any
//! script read it from `/v1/nodes/history` instead of watching displayed values change.
//!
//! One record per test, whatever asked for it (`Source`): a failure is a record, and two equal
//! readings in a row are two records. The records of a profile directory live in
//! `node-tests.jsonl` beside the profiles (nodes belong to the whole app, not to one profile), so
//! the CLI's tests and those of a core started later count too. Every process appends under the
//! lock file `node-tests.lock` and reads what the others appended before it answers; the file is
//! rewritten without expired records once it holds twice what is kept.
//!
//! Kept: `RETENTION_MS` back from the newest record, at most `PER_NODE_LIMIT` records per node and
//! `TOTAL_LIMIT` in all (the oldest go first).
use std::collections::{HashMap, VecDeque};
use std::io::{Read, Seek, SeekFrom, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

use log::warn;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};

/// Two weeks, the span the app's history shows.
pub const RETENTION_MS: u64 = 14 * 24 * 3600 * 1000;
/// Two weeks of a group checked every ten minutes, with room for manual tests.
pub const PER_NODE_LIMIT: usize = 2048;
pub const TOTAL_LIMIT: usize = 200_000;
pub const FILE_NAME: &str = "node-tests.jsonl";
const LOCK_NAME: &str = "node-tests.lock";

/// Who asked for a test. All of them measure the same way (`Router::test_node`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Source {
    /// A person asked, through the app (`source=manual` on the test endpoints).
    Manual,
    /// An automatic group's periodic check.
    Background,
    /// A script asked for its group to be checked again.
    Script,
    /// Any other client of the control API.
    Api,
    /// `sluice probe` and `sluice probe-group`.
    Cli,
}

impl Source {
    pub fn parse_api(value: Option<&str>) -> Self {
        if value == Some("manual") { Self::Manual } else { Self::Api }
    }
}

/// One test. The three readings are those of `router::Readings`; a failed test has none and an
/// `error` instead, and `rtt_unavailable` says why a passing test has no round trip.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Record {
    pub time_ms: u64,
    pub node: String,
    pub source: Source,
    pub test_url: String,
    pub outbound: Option<String>,
    pub ok: bool,
    pub connect_ms: Option<u64>,
    pub first_response_ms: Option<u64>,
    pub rtt_ms: Option<u64>,
    pub rtt_unavailable: Option<String>,
    pub error: Option<String>,
}

#[derive(Default)]
struct Inner {
    file: Option<PathBuf>,
    /// The file's inode and how many of its bytes are already in `nodes`.
    inode: u64,
    seen: u64,
    /// Lines in the file, kept or not: when they reach twice what is kept, it is rewritten.
    lines: usize,
    nodes: HashMap<String, VecDeque<Record>>,
    total: usize,
    newest: u64,
    /// `newest` when expired records were last dropped; they are dropped at most hourly.
    expired_at: u64,
}

#[derive(Default)]
pub struct History {
    inner: Mutex<Inner>,
}

/// The history file for a profile: beside it, shared by every profile in that directory.
pub fn path_for(config: &str) -> Option<PathBuf> {
    let config = Path::new(config);
    if !config.is_file() { return None; }
    Some(config.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new(".")).join(FILE_NAME))
}

impl History {
    /// Keeps records in `file` from now on, after reading what it already holds. The same file
    /// again changes nothing; another file replaces what is in memory.
    pub fn attach(&self, file: PathBuf) {
        let mut inner = self.inner.lock();
        if inner.file.as_ref() == Some(&file) { return; }
        *inner = Inner { file: Some(file), ..Inner::default() };
        if let Err(error) = inner.with_lock(libc::LOCK_SH, |inner, data| inner.catch_up(data)) {
            warn!("node test history: {error:#}");
        }
    }

    pub fn record(&self, record: Record) {
        let mut inner = self.inner.lock();
        if inner.file.is_some() {
            let line = match serde_json::to_string(&record) { Ok(line) => line + "\n", Err(_) => return };
            let result = inner.with_lock(libc::LOCK_EX, |inner, data| {
                inner.catch_up(data)?;
                data.seek(SeekFrom::End(0))?;
                data.write_all(line.as_bytes())?;
                inner.seen += line.len() as u64;
                inner.lines += 1;
                inner.insert(record.clone());
                if inner.lines > 2 * inner.total + 1024 { inner.rewrite()?; }
                Ok(())
            });
            match result {
                Ok(()) => return,
                Err(error) => warn!("node test history: {error:#}"),
            }
        }
        inner.insert(record);
    }

    /// Records since `since_ms` (inclusive), of `nodes` or of every node, oldest first.
    pub fn query(&self, nodes: &[String], since_ms: u64) -> Vec<Record> {
        let mut inner = self.inner.lock();
        if inner.file.is_some() {
            if let Err(error) = inner.with_lock(libc::LOCK_SH, |inner, data| inner.catch_up(data)) {
                warn!("node test history: {error:#}");
            }
        }
        let since_ms = since_ms.max(inner.newest.saturating_sub(RETENTION_MS));
        let mut records: Vec<Record> = inner.nodes.iter()
            .filter(|(node, _)| nodes.is_empty() || nodes.contains(node))
            .flat_map(|(_, list)| list.iter().filter(|r| r.time_ms >= since_ms).cloned())
            .collect();
        records.sort_by(|a, b| a.time_ms.cmp(&b.time_ms).then_with(|| a.node.cmp(&b.node)));
        records
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize { self.inner.lock().total }
}

impl Inner {
    fn insert(&mut self, record: Record) {
        self.newest = self.newest.max(record.time_ms);
        let cutoff = self.newest.saturating_sub(RETENTION_MS);
        let list = self.nodes.entry(record.node.clone()).or_default();
        list.push_back(record);
        self.total += 1;
        while list.len() > PER_NODE_LIMIT {
            list.pop_front();
            self.total -= 1;
        }
        if self.newest >= self.expired_at + 3600 * 1000 {
            self.expire(cutoff);
            self.expired_at = self.newest;
        }
        while self.total > TOTAL_LIMIT && self.drop_oldest() {}
    }

    fn drop_oldest(&mut self) -> bool {
        let Some(node) = self.nodes.iter().filter_map(|(n, l)| l.front().map(|r| (r.time_ms, n))).min().map(|(_, n)| n.clone()) else { return false };
        let list = self.nodes.get_mut(&node).expect("listed");
        list.pop_front();
        if list.is_empty() { self.nodes.remove(&node); }
        self.total -= 1;
        true
    }

    fn expire(&mut self, cutoff: u64) {
        for list in self.nodes.values_mut() { list.retain(|r| r.time_ms >= cutoff); }
        self.nodes.retain(|_, list| !list.is_empty());
        self.total = self.nodes.values().map(VecDeque::len).sum();
    }

    /// Opens the file under the shared lock file, creating both owned by the profile's user.
    fn with_lock<T>(&mut self, mode: libc::c_int, work: impl FnOnce(&mut Self, &mut std::fs::File) -> std::io::Result<T>) -> anyhow::Result<T> {
        let path = self.file.clone().expect("attached");
        let lock = open_shared(&path.with_file_name(LOCK_NAME), false)?;
        if unsafe { libc::flock(lock.as_raw_fd(), mode) } != 0 { return Err(std::io::Error::last_os_error().into()); }
        let mut data = open_shared(&path, true)?;
        // The lock is released when `lock` closes.
        Ok(work(self, &mut data)?)
    }

    /// Reads what other processes appended, or everything again when the file was rewritten.
    fn catch_up(&mut self, data: &mut std::fs::File) -> std::io::Result<()> {
        let meta = data.metadata()?;
        if meta.ino() != self.inode || meta.len() < self.seen {
            let file = self.file.take();
            *self = Inner { file, inode: meta.ino(), ..Inner::default() };
        }
        if meta.len() == self.seen { return Ok(()); }
        data.seek(SeekFrom::Start(self.seen))?;
        let mut bytes = Vec::new();
        data.read_to_end(&mut bytes)?;
        // Only whole lines: another process may be between its write and its newline.
        let Some(end) = bytes.iter().rposition(|b| *b == b'\n') else { return Ok(()) };
        let mut skipped = 0;
        for line in bytes[..end].split(|b| *b == b'\n').filter(|l| !l.is_empty()) {
            self.lines += 1;
            match serde_json::from_slice::<Record>(line) {
                Ok(record) => self.insert(record),
                Err(_) => skipped += 1,
            }
        }
        if skipped > 0 { warn!("node test history: skipped {skipped} unreadable line(s)"); }
        self.seen += end as u64 + 1;
        Ok(())
    }

    /// Writes only what is kept, then swaps it in. Called with the exclusive lock held.
    fn rewrite(&mut self) -> std::io::Result<()> {
        let path = self.file.clone().expect("attached");
        let tmp = path.with_extension(format!("tmp-{}", std::process::id()));
        let mut records: Vec<&Record> = self.nodes.values().flatten().collect();
        records.sort_by_key(|r| r.time_ms);
        let mut bytes = Vec::new();
        for record in &records {
            serde_json::to_writer(&mut bytes, record).map_err(std::io::Error::other)?;
            bytes.push(b'\n');
        }
        let result = (|| {
            let mut file = open_shared(&tmp, true)?;
            file.set_len(0)?;
            file.write_all(&bytes)?;
            file.sync_all()?;
            std::fs::rename(&tmp, &path)?;
            Ok::<_, std::io::Error>(file.metadata()?.ino())
        })();
        match result {
            Ok(inode) => {
                (self.inode, self.seen, self.lines) = (inode, bytes.len() as u64, records.len());
                Ok(())
            }
            Err(error) => { let _ = std::fs::remove_file(&tmp); Err(error) }
        }
    }
}

/// A file a root core creates must stay writable by the profile's user (as `reload::write_shared`).
fn open_shared(path: &Path, append: bool) -> std::io::Result<std::fs::File> {
    let mut options = std::fs::OpenOptions::new();
    options.read(true).create(true).mode(0o644);
    if append { options.append(true); } else { options.write(true); }
    let file = options.open(path)?;
    if crate::sysnet::is_root() {
        if let Some(owner) = path.parent().and_then(|dir| std::fs::metadata(dir).ok()) {
            let meta = file.metadata()?;
            if meta.uid() != owner.uid() && unsafe { libc::fchown(file.as_raw_fd(), owner.uid(), owner.gid()) } != 0 {
                return Err(std::io::Error::last_os_error());
            }
        }
    }
    Ok(file)
}

#[cfg(test)]
#[path = "node_tests_tests.rs"]
mod tests;
