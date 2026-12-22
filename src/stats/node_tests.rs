//! Every node test the core runs, kept by the core: the app's availability history and any
//! script read it from `/v1/nodes/history` instead of watching displayed values change.
//!
//! One record per test, whatever asked for it (`Source`): a failure is a record, and two equal
//! readings in a row are two records. The records of a profile directory live in
//! `node-tests.jsonl` beside the profiles (nodes belong to the whole app, not to one profile), so
//! the CLI's tests and those of a core started later count too. A record names the node and its
//! `identity` (protocol, server, port), so two profiles' different nodes of one name stay apart.
//!
//! The last `DETAIL_MS` are kept test by test; older tests are folded into one `Hour` per node
//! and hour (tests, failures, and the round trips' count and sum), which is all a two-week view
//! needs. So the history spans `RETENTION_MS` however often nodes are tested: a template that
//! checks every node twice every five minutes makes about 576 tests a node a day, which a cap on
//! records alone cut to a few days.
//!
//! No file work happens on the caller's thread, and recording never waits for a reader: `record`
//! hands the line to this history's writer thread, which appends it under the lock file
//! `node-tests.lock` (every process appends under it) and rewrites the file (hours plus the
//! detailed day) once it is twice what it was after the last rewrite and at least
//! `REWRITE_BYTES`. Only `query` reads the file; it blocks, so async callers run it with
//! `spawn_blocking`. A process that only tests (the CLI) never reads the file, and calls `flush`
//! before it exits.
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::io::{Read, Seek, SeekFrom, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use log::warn;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};

/// Two weeks, the span the app's history shows.
pub const RETENTION_MS: u64 = 14 * 24 * 3600 * 1000;
/// Kept test by test; older tests are kept as hours.
pub const DETAIL_MS: u64 = 24 * 3600 * 1000;
const HOUR_MS: u64 = 3600 * 1000;
/// Detailed records of one node: one every 42 s for a day. Past it, the oldest fold into hours.
pub const PER_NODE_LIMIT: usize = 2048;
/// Detailed records in all (about 50 MB of file); past it, the oldest fold into hours.
pub const TOTAL_LIMIT: usize = 200_000;
/// The file is not rewritten below this size.
pub const REWRITE_BYTES: u64 = 4 * 1024 * 1024;
pub const FILE_NAME: &str = "node-tests.jsonl";
const LOCK_NAME: &str = "node-tests.lock";

/// Wall-clock time in Unix ms; injected so tests never read the machine's clock.
pub type Clock = Arc<dyn Fn() -> u64 + Send + Sync>;

pub fn system_clock() -> Clock {
    Arc::new(crate::live::now_ms)
}

/// Who asked for a test. All of them measure the same way (`Router::test_node`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Source {
    /// A person asked, through the app (`source=manual` on the test endpoints).
    Manual,
    /// An automatic group's periodic check, or the app's own periodic test.
    Background,
    /// A script asked for its group to be checked again.
    Script,
    /// Any other client of the control API.
    Api,
    /// `sluice probe` and `sluice probe-group`.
    Cli,
}

impl Source {
    /// `source=` on the test endpoints: `manual` (a person asked in the app), `background` (the
    /// app's own periodic test); anything else is `api`.
    pub fn parse_api(value: Option<&str>) -> Self {
        match value {
            Some("manual") => Self::Manual,
            Some("background") => Self::Background,
            _ => Self::Api,
        }
    }
}

/// One test. The three readings are those of `router::Readings`; a failed test has none and an
/// `error` instead, and `rtt_unavailable` says why a passing test has no round trip.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Record {
    pub time_ms: u64,
    pub node: String,
    /// The node's protocol, server and port (`Router::node_identity`); none for groups and built-ins.
    #[serde(default)]
    pub identity: Option<String>,
    pub source: Source,
    /// The URL actually tested (for DIRECT, the site that counted).
    pub test_url: String,
    pub outbound: Option<String>,
    pub ok: bool,
    pub connect_ms: Option<u64>,
    pub first_response_ms: Option<u64>,
    pub rtt_ms: Option<u64>,
    pub rtt_unavailable: Option<String>,
    pub error: Option<String>,
}

/// The tests of one node in one hour, older than `DETAIL_MS`.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Hour {
    /// The hour's start, Unix ms.
    pub hour_ms: u64,
    pub node: String,
    pub tests: u64,
    pub failures: u64,
    /// Passing tests with a round trip, and their round trips' sum.
    pub rtt_count: u64,
    pub rtt_total_ms: u64,
}

impl Hour {
    fn add(&mut self, record: &Record) {
        self.tests += 1;
        if !record.ok {
            self.failures += 1;
        }
        if let Some(ms) = record.rtt_ms {
            self.rtt_count += 1;
            self.rtt_total_ms += ms;
        }
    }

    fn merge(&mut self, other: &Hour) {
        self.tests += other.tests;
        self.failures += other.failures;
        self.rtt_count += other.rtt_count;
        self.rtt_total_ms += other.rtt_total_ms;
    }
}

/// A line of the file: a test, or an hour a rewrite folded.
#[derive(Deserialize)]
#[serde(untagged)]
enum Line {
    Record(Record),
    Hour(Hour),
}

/// Records by node within the limits, and the hours folded from older ones.
#[derive(Default)]
struct Store {
    nodes: HashMap<String, VecDeque<Record>>,
    hours: HashMap<String, BTreeMap<u64, Hour>>,
    total: usize,
}

impl Store {
    fn insert(&mut self, record: Record, now: u64) {
        if record.time_ms + RETENTION_MS < now {
            return;
        }
        if record.time_ms + DETAIL_MS < now {
            self.fold(&record);
            return;
        }
        let list = self.nodes.entry(record.node.clone()).or_default();
        list.push_back(record);
        self.total += 1;
        if list.len() > PER_NODE_LIMIT {
            let oldest = list.pop_front().expect("over the limit");
            self.total -= 1;
            self.fold(&oldest);
        }
        while self.total > TOTAL_LIMIT && self.fold_oldest() {}
    }

    fn fold(&mut self, record: &Record) {
        let hour_ms = record.time_ms - record.time_ms % HOUR_MS;
        self.hours
            .entry(record.node.clone())
            .or_default()
            .entry(hour_ms)
            .or_insert_with(|| Hour { hour_ms, node: record.node.clone(), ..Hour::default() })
            .add(record);
    }

    fn add_hour(&mut self, hour: Hour, now: u64) {
        if hour.hour_ms + HOUR_MS + RETENTION_MS < now {
            return;
        }
        let hours = self.hours.entry(hour.node.clone()).or_default();
        match hours.get_mut(&hour.hour_ms) {
            Some(existing) => existing.merge(&hour),
            None => {
                hours.insert(hour.hour_ms, hour);
            }
        }
    }

    fn fold_oldest(&mut self) -> bool {
        let Some(node) = self.nodes.iter().filter_map(|(n, l)| l.front().map(|r| (r.time_ms, n))).min().map(|(_, n)| n.clone()) else { return false };
        let list = self.nodes.get_mut(&node).expect("listed");
        let oldest = list.pop_front().expect("listed");
        if list.is_empty() {
            self.nodes.remove(&node);
        }
        self.total -= 1;
        self.fold(&oldest);
        true
    }

    /// Folds what left the detailed day, drops what left the retention.
    fn expire(&mut self, now: u64) {
        let detail = now.saturating_sub(DETAIL_MS);
        let mut aged = Vec::new();
        for list in self.nodes.values_mut() {
            while list.front().is_some_and(|r| r.time_ms < detail) {
                aged.push(list.pop_front().expect("checked"));
            }
        }
        self.nodes.retain(|_, list| !list.is_empty());
        self.total = self.nodes.values().map(VecDeque::len).sum();
        for record in &aged {
            self.fold(record);
        }
        let kept = now.saturating_sub(RETENTION_MS);
        for hours in self.hours.values_mut() {
            hours.retain(|start, _| start + HOUR_MS > kept);
        }
        self.hours.retain(|_, hours| !hours.is_empty());
    }

    /// Whole lines of `bytes`, parsed into the store; returns how many bytes were whole lines.
    fn load(&mut self, bytes: &[u8], now: u64) -> usize {
        // Only whole lines: another process may be between its write and its newline.
        let Some(end) = bytes.iter().rposition(|b| *b == b'\n') else { return 0 };
        let mut skipped = 0;
        for line in bytes[..end].split(|b| *b == b'\n').filter(|l| !l.is_empty()) {
            match serde_json::from_slice::<Line>(line) {
                Ok(Line::Record(record)) => self.insert(record, now),
                Ok(Line::Hour(hour)) => self.add_hour(hour, now),
                Err(_) => skipped += 1,
            }
        }
        if skipped > 0 {
            warn!("node test history: skipped {skipped} unreadable line(s)");
        }
        end + 1
    }
}

enum Job {
    Append(String),
    /// Answered once every earlier append is in the file.
    Flush(std::sync::mpsc::SyncSender<()>),
}

struct Writer {
    path: PathBuf,
    jobs: std::sync::mpsc::Sender<Job>,
}

/// Where this process has read the file up to.
#[derive(Default)]
struct Reader {
    path: Option<PathBuf>,
    /// The file's inode and how many of its bytes are already in the store.
    inode: u64,
    seen: u64,
}

pub struct History {
    clock: Clock,
    /// Held only to clone the sender: `record` never waits behind a reader.
    writer: Mutex<Option<Writer>>,
    /// Held for a whole catch-up, by `query` only.
    reader: Mutex<Reader>,
    store: Mutex<Store>,
}

/// What `query` gives: the detailed records, oldest first, and the hours before them.
#[derive(Debug, Default, PartialEq)]
pub struct Span {
    pub records: Vec<Record>,
    pub hours: Vec<Hour>,
}

impl Default for History {
    fn default() -> Self {
        Self::new(system_clock())
    }
}

/// The history file for a profile: beside it, shared by every profile in that directory.
pub fn path_for(config: &str) -> Option<PathBuf> {
    let config = Path::new(config);
    if !config.is_file() {
        return None;
    }
    Some(config.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new(".")).join(FILE_NAME))
}

impl History {
    pub fn new(clock: Clock) -> Self {
        Self { clock, writer: Mutex::default(), reader: Mutex::default(), store: Mutex::default() }
    }

    pub fn now_ms(&self) -> u64 {
        (self.clock)()
    }

    /// Keeps records in `file` from now on. Reads nothing: the file is read when someone asks.
    /// The same file again changes nothing; another file replaces what is in memory.
    pub fn attach(&self, path: PathBuf) {
        let mut writer = self.writer.lock();
        if writer.as_ref().is_some_and(|w| w.path == path) {
            return;
        }
        let (jobs, receiver) = std::sync::mpsc::channel();
        let (thread_path, clock) = (path.clone(), self.clock.clone());
        if let Err(error) = std::thread::Builder::new().name("node-test-history".into()).spawn(move || write_loop(&thread_path, &clock, receiver)) {
            warn!("node test history: no writer thread: {error}");
            return;
        }
        *writer = Some(Writer { path: path.clone(), jobs });
        *self.reader.lock() = Reader { path: Some(path), ..Reader::default() };
        *self.store.lock() = Store::default();
    }

    fn jobs(&self) -> Option<std::sync::mpsc::Sender<Job>> {
        self.writer.lock().as_ref().map(|w| w.jobs.clone())
    }

    /// Never waits for the file or for a reader: the line goes to the writer thread.
    pub fn record(&self, record: Record) {
        match self.jobs() {
            Some(jobs) => match serde_json::to_string(&record) {
                Ok(line) => {
                    let _ = jobs.send(Job::Append(line));
                }
                Err(error) => warn!("node test history: {error}"),
            },
            None => self.store.lock().insert(record, self.now_ms()),
        }
    }

    /// Waits until every record so far is in the file (blocking). A process that exits after
    /// testing calls it, or its last records may never be written.
    pub fn flush(&self) {
        let Some(jobs) = self.jobs() else { return };
        let (done, wait) = std::sync::mpsc::sync_channel(1);
        if jobs.send(Job::Flush(done)).is_ok() {
            let _ = wait.recv();
        }
    }

    /// Records since `since_ms` (inclusive), of `nodes` or of every node, oldest first, and the
    /// hours before the detailed day. Reads the file: blocking.
    pub fn query(&self, nodes: &[String], since_ms: u64) -> Span {
        let now = self.now_ms();
        {
            let mut reader = self.reader.lock();
            if reader.path.is_some() {
                self.flush();
                if let Err(error) = reader.catch_up(&self.store, now) {
                    warn!("node test history: {error:#}");
                }
            }
        }
        let mut store = self.store.lock();
        store.expire(now);
        let wanted = |node: &String| nodes.is_empty() || nodes.contains(node);
        let mut records: Vec<Record> =
            store.nodes.iter().filter(|(node, _)| wanted(node)).flat_map(|(_, list)| list.iter().filter(|r| r.time_ms >= since_ms).cloned()).collect();
        records.sort_by(|a, b| a.time_ms.cmp(&b.time_ms).then_with(|| a.node.cmp(&b.node)));
        let mut hours: Vec<Hour> = store
            .hours
            .iter()
            .filter(|(node, _)| wanted(node))
            .flat_map(|(_, hours)| hours.values().filter(|h| h.hour_ms + HOUR_MS > since_ms).cloned())
            .collect();
        hours.sort_by(|a, b| a.hour_ms.cmp(&b.hour_ms).then_with(|| a.node.cmp(&b.node)));
        Span { records, hours }
    }

    /// `query` with every test folded into its node's hour, the detailed day too: a list of every
    /// node shows a day in 24 hours each, and a day's tests one by one can be tens of megabytes.
    pub fn query_hours(&self, nodes: &[String], since_ms: u64) -> Vec<Hour> {
        let span = self.query(nodes, since_ms);
        let mut folded: BTreeMap<(u64, String), Hour> = BTreeMap::new();
        for hour in span.hours {
            folded
                .entry((hour.hour_ms, hour.node.clone()))
                .or_insert_with(|| Hour { hour_ms: hour.hour_ms, node: hour.node.clone(), ..Hour::default() })
                .merge(&hour);
        }
        for record in span.records {
            let hour_ms = record.time_ms / HOUR_MS * HOUR_MS;
            folded.entry((hour_ms, record.node.clone())).or_insert_with(|| Hour { hour_ms, node: record.node.clone(), ..Hour::default() }).add(&record);
        }
        folded.into_values().collect()
    }
}

impl Reader {
    /// Reads what any process appended since, or the whole file again after a rewrite.
    fn catch_up(&mut self, store: &Mutex<Store>, now: u64) -> anyhow::Result<()> {
        let path = self.path.clone().expect("attached");
        let _lock = lock(&path, libc::LOCK_SH)?;
        let mut data = match std::fs::File::open(&path) {
            Ok(data) => data,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(e.into()),
        };
        let meta = data.metadata()?;
        let fresh = meta.ino() != self.inode || meta.len() < self.seen;
        if fresh {
            (self.inode, self.seen) = (meta.ino(), 0);
        }
        if meta.len() == self.seen && !fresh {
            return Ok(());
        }
        data.seek(SeekFrom::Start(self.seen))?;
        let mut bytes = Vec::new();
        data.read_to_end(&mut bytes)?;
        // Parsed outside the store's lock: a record arriving meanwhile is not held up.
        let mut loaded = Store::default();
        self.seen += loaded.load(&bytes, now) as u64;
        let mut store = store.lock();
        if fresh {
            *store = loaded;
        } else {
            for (_, list) in loaded.nodes {
                for record in list {
                    store.insert(record, now);
                }
            }
            for (_, hours) in loaded.hours {
                for (_, hour) in hours {
                    store.add_hour(hour, now);
                }
            }
        }
        Ok(())
    }
}

/// The writer thread: appends each line, answers flushes, rewrites the file when it has grown.
/// Ends when its history is dropped or attached elsewhere.
fn write_loop(path: &Path, clock: &Clock, jobs: std::sync::mpsc::Receiver<Job>) {
    // The size after the last rewrite; unknown until the first append.
    let mut base: Option<u64> = None;
    for job in jobs {
        match job {
            Job::Flush(done) => {
                let _ = done.send(());
            }
            Job::Append(line) => {
                if let Err(error) = append(path, &line, clock, &mut base) {
                    warn!("node test history: {error:#}");
                }
            }
        }
    }
}

fn append(path: &Path, line: &str, clock: &Clock, base: &mut Option<u64>) -> anyhow::Result<()> {
    let _lock = lock(path, libc::LOCK_EX)?;
    let mut file = open_shared(path, true)?;
    let len = file.metadata()?.len();
    let mut bytes = Vec::with_capacity(line.len() + 2);
    // A line left half-written (a crash mid-append) must not swallow this one.
    if len > 0 {
        let mut last = [0u8];
        file.seek(SeekFrom::Start(len - 1))?;
        file.read_exact(&mut last)?;
        if last[0] != b'\n' {
            bytes.push(b'\n');
        }
    }
    bytes.extend_from_slice(line.as_bytes());
    bytes.push(b'\n');
    file.write_all(&bytes)?;
    let len = len + bytes.len() as u64;
    let base = base.get_or_insert(len);
    if len >= REWRITE_BYTES && len >= base.saturating_mul(2) {
        *base = rewrite(path, &mut file, clock())?;
    }
    Ok(())
}

/// Writes only what is kept, then swaps it in; returns the new size. Called with the lock held.
fn rewrite(path: &Path, file: &mut std::fs::File, now: u64) -> anyhow::Result<u64> {
    file.seek(SeekFrom::Start(0))?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes)?;
    let mut store = Store::default();
    store.load(&bytes, now);
    store.expire(now);
    let mut out = Vec::new();
    let mut hours: Vec<&Hour> = store.hours.values().flat_map(BTreeMap::values).collect();
    hours.sort_by_key(|h| h.hour_ms);
    for hour in hours {
        serde_json::to_writer(&mut out, hour)?;
        out.push(b'\n');
    }
    let mut records: Vec<&Record> = store.nodes.values().flatten().collect();
    records.sort_by_key(|r| r.time_ms);
    for record in records {
        serde_json::to_writer(&mut out, record)?;
        out.push(b'\n');
    }
    let tmp = path.with_extension(format!("tmp-{}", std::process::id()));
    let result = (|| {
        let mut new = open_shared(&tmp, true)?;
        new.set_len(0)?;
        new.write_all(&out)?;
        new.sync_all()?;
        std::fs::rename(&tmp, path)
    })();
    if let Err(error) = result {
        let _ = std::fs::remove_file(&tmp);
        return Err(error.into());
    }
    Ok(out.len() as u64)
}

/// The lock file beside the history, never renamed, so every process locks the same inode.
fn lock(path: &Path, mode: libc::c_int) -> std::io::Result<std::fs::File> {
    let lock = open_shared(&path.with_file_name(LOCK_NAME), false)?;
    if unsafe { libc::flock(lock.as_raw_fd(), mode) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    // Released when the returned file closes.
    Ok(lock)
}

/// A file a root core creates must stay writable by the profile's user (as `reload::write_shared`).
fn open_shared(path: &Path, append: bool) -> std::io::Result<std::fs::File> {
    let mut options = std::fs::OpenOptions::new();
    options.read(true).create(true).mode(0o644);
    if append {
        options.append(true);
    } else {
        options.write(true);
    }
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
mod tests;
