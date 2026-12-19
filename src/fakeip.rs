//! Sluice's fake-IP addresses: while enhanced mode runs (the TUN or the system extension),
//! the system's DNS is Sluice's, which answers every name with an address from a reserved
//! range (`fake-ip-range`, 198.18.0.0/15 by default) and remembers which name it stands for.
//!
//! One [`Pool`] owns that table for the whole process, installed while enhanced mode runs
//! ([`install`]). Everything that turns an address a client used back into the name it
//! meant asks the installed pool (`Router::destination`), whatever the client came in
//! through: the TUN, the HTTP and SOCKS5 listeners, ICMP, the system extension. Before,
//! each entry point converted on its own and the proxy listeners did not at all, so an app
//! that resolved a name itself and then asked the proxy for the address had Sluice's own fake
//! address sent to a node (Gemini's sign-in, 2026-11-26).
//!
//! - Addresses are reused least recently used first (a DNS answer or a connection counts as a
//!   use), so an address an app still holds is not handed to another name while older ones
//!   are free.
//! - The table is kept in the profile owner's cache (`fake-ip.tsv`) and read back when
//!   enhanced mode starts again: an app that cached an answer across a restart of the core
//!   still reaches the name it meant.
//! - While no pool is installed nothing is treated as Sluice's: another app's TUN may use the
//!   same range then, and its addresses are left alone.

use parking_lot::{Mutex, RwLock};
use std::collections::{BTreeSet, HashMap};
use std::net::{IpAddr, Ipv4Addr};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

/// Offsets 0..3 are the network address, the TUN address and the DNS address; the last
/// address of the range is not used either.
const FIRST_OFFSET: u32 = 3;
/// How often a changed table is written back.
const PERSIST_EVERY: Duration = Duration::from_secs(30);
/// Larger files are not read back (a /8 table is well below this).
const MAX_FILE: usize = 64 << 20;
const FILE_NAME: &str = "fake-ip.tsv";

/// Where the table is kept: the profile owner's cache directory, written as that user.
#[derive(Clone, Debug)]
pub struct Store {
    pub path: PathBuf,
    pub uid: u32,
}

impl Store {
    /// The table's file for the profile at `profile`.
    pub fn for_profile(profile: &std::path::Path) -> std::io::Result<Store> {
        let (directory, uid) = crate::resource_cache::owner_for_profile(profile)?;
        Ok(Store { path: directory.join(FILE_NAME), uid })
    }
}

/// What the pool has done since it was installed, for `/v1/status` and diagnostics.
#[derive(Default)]
pub struct Stats {
    /// Names read back from the kept table at startup.
    pub restored: AtomicU64,
    /// Addresses not in the table that the client's own TLS/HTTP/QUIC name recovered.
    pub stale_named: AtomicU64,
    /// Addresses not in the table with no name to recover: refused.
    pub stale_refused: AtomicU64,
    /// Connections about to be sent to one of these addresses: refused (a bug elsewhere).
    pub dial_refused: AtomicU64,
    /// Names whose address was taken back for another name (the range was full).
    pub recycled: AtomicU64,
}

struct Entry {
    name: String,
    /// When it was last used (kept on disk, and read back in this order).
    used_ms: u64,
    /// Its place in the order of use: unique and increasing, so uses within the same
    /// millisecond are still ordered.
    seq: u64,
}

struct Table {
    by_name: HashMap<String, u32>,
    by_offset: HashMap<u32, Entry>,
    /// (sequence of last use, offset): the least recently used first.
    order: BTreeSet<(u64, u32)>,
    seq: u64,
    /// Where to look for a never-used offset next.
    next: u32,
    dirty: bool,
}

pub struct Pool {
    net: u32,
    prefix: u8,
    size: u32,
    table: Mutex<Table>,
    store: Option<Store>,
    stats: Stats,
}

impl Pool {
    /// A pool kept in memory only.
    pub fn new(net: Ipv4Addr, prefix: u8) -> Pool {
        let size = 1u32 << (32 - u32::from(prefix));
        Pool {
            net: u32::from(net) & !(size - 1),
            prefix,
            size,
            table: Mutex::new(Table { by_name: HashMap::new(), by_offset: HashMap::new(), order: BTreeSet::new(), seq: 0, next: FIRST_OFFSET, dirty: false }),
            store: None,
            stats: Stats::default(),
        }
    }

    /// A pool kept in `store`, starting from what it holds for the same range. A missing,
    /// unreadable or foreign file starts empty (and is replaced on the first write).
    pub fn open(net: Ipv4Addr, prefix: u8, store: Store) -> Pool {
        let mut pool = Pool::new(net, prefix);
        match read_store(&store.path) {
            Ok(Some(text)) => {
                let restored = pool.load(&text);
                pool.stats.restored.store(restored as u64, Ordering::Relaxed);
                if restored > 0 {
                    log::info!("fake IPs: {restored} names kept from the last run ({})", store.path.display());
                }
            }
            Ok(None) => {}
            Err(error) => log::warn!("fake IPs: not reading {}: {error}", store.path.display()),
        }
        pool.store = Some(store);
        pool
    }

    /// The range as written in the profile.
    pub fn range(&self) -> String {
        format!("{}/{}", Ipv4Addr::from(self.net), self.prefix)
    }

    pub fn addr(&self, offset: u32) -> Ipv4Addr {
        Ipv4Addr::from(self.net + offset)
    }

    pub fn contains(&self, ip: Ipv4Addr) -> bool {
        u32::from(ip) & !(self.size - 1) == self.net
    }

    pub fn contains_ip(&self, ip: &IpAddr) -> bool {
        match ip {
            IpAddr::V4(v4) => self.contains(*v4),
            IpAddr::V6(v6) => v6.to_ipv4_mapped().is_some_and(|v4| self.contains(v4)),
        }
    }

    pub fn stats(&self) -> &Stats {
        &self.stats
    }

    pub fn len(&self) -> usize {
        self.table.lock().by_offset.len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// The name `ip` stands for; a connection to it counts as a use.
    pub fn lookup(&self, ip: Ipv4Addr) -> Option<String> {
        if !self.contains(ip) {
            return None;
        }
        let offset = u32::from(ip) - self.net;
        let mut table = self.table.lock();
        let name = table.by_offset.get(&offset)?.name.clone();
        touch(&mut table, offset, crate::live::now_ms());
        Some(name)
    }

    /// The address for `name`: its own if it has one, else a never-used one, else the one
    /// used least recently (taken back from its name).
    pub fn alloc(&self, name: &str) -> Ipv4Addr {
        let name = name.trim_end_matches('.').to_ascii_lowercase();
        let now = crate::live::now_ms();
        let mut table = self.table.lock();
        if let Some(&offset) = table.by_name.get(&name) {
            touch(&mut table, offset, now);
            return self.addr(offset);
        }
        let offset = match self.fresh_offset(&mut table) {
            Some(offset) => offset,
            None => {
                let (_, offset) = table.order.pop_first().expect("a full table has entries");
                if let Some(old) = table.by_offset.remove(&offset) {
                    table.by_name.remove(&old.name);
                }
                self.stats.recycled.fetch_add(1, Ordering::Relaxed);
                offset
            }
        };
        table.seq += 1;
        let seq = table.seq;
        table.by_name.insert(name.clone(), offset);
        table.by_offset.insert(offset, Entry { name, used_ms: now, seq });
        table.order.insert((seq, offset));
        table.dirty = true;
        self.addr(offset)
    }

    fn capacity(&self) -> u32 {
        self.size.saturating_sub(FIRST_OFFSET + 1)
    }

    /// A never-used offset, or None when every usable one is taken.
    fn fresh_offset(&self, table: &mut Table) -> Option<u32> {
        if table.by_offset.len() as u32 >= self.capacity() {
            return None;
        }
        loop {
            let offset = table.next;
            table.next = if offset + 1 >= self.size - 1 { FIRST_OFFSET } else { offset + 1 };
            if !table.by_offset.contains_key(&offset) {
                return Some(offset);
            }
        }
    }

    /// Reads a kept table; lines for another range, or malformed, are skipped. Returns how
    /// many names were taken.
    fn load(&self, text: &str) -> usize {
        let mut lines = text.lines();
        if lines.next() != Some(&header(&self.range())) {
            return 0;
        }
        let mut rows: Vec<(u64, u32, &str)> = lines
            .filter_map(|line| {
                let mut fields = line.splitn(3, '\t');
                let (offset, used, name) = (fields.next()?.parse::<u32>().ok()?, fields.next()?.parse::<u64>().ok()?, fields.next()?);
                ((FIRST_OFFSET..self.size - 1).contains(&offset) && valid_name(name)).then_some((used, offset, name))
            })
            .collect();
        rows.sort_by_key(|(used, offset, _)| (*used, *offset));
        let mut table = self.table.lock();
        for (used_ms, offset, name) in rows {
            if table.by_offset.contains_key(&offset) || table.by_name.contains_key(name) {
                continue;
            }
            table.seq += 1;
            let seq = table.seq;
            table.by_name.insert(name.to_string(), offset);
            table.by_offset.insert(offset, Entry { name: name.to_string(), used_ms, seq });
            table.order.insert((seq, offset));
        }
        // Never-used offsets are looked for after the highest kept one first.
        table.next = table.by_offset.keys().max().map_or(FIRST_OFFSET, |m| if m + 1 >= self.size - 1 { FIRST_OFFSET } else { m + 1 });
        table.by_offset.len()
    }

    fn render(&self) -> Option<String> {
        let mut table = self.table.lock();
        if !table.dirty {
            return None;
        }
        table.dirty = false;
        let mut text = header(&self.range());
        text.push('\n');
        for (_, offset) in &table.order {
            let Some(entry) = table.by_offset.get(offset) else { continue };
            text.push_str(&format!("{offset}\t{}\t{}\n", entry.used_ms, entry.name));
        }
        Some(text)
    }

    /// Writes the table back if it changed. A failed write marks it changed again.
    pub fn flush(&self) -> std::io::Result<bool> {
        let Some(store) = &self.store else { return Ok(false) };
        let Some(text) = self.render() else { return Ok(false) };
        match crate::resource_cache::atomic_write(&store.path, text.as_bytes(), store.uid, None) {
            Ok(()) => Ok(true),
            Err(error) => {
                self.table.lock().dirty = true;
                Err(error)
            }
        }
    }

    /// The pool's state for `/v1/status`.
    pub fn status_json(&self) -> serde_json::Value {
        let s = &self.stats;
        serde_json::json!({
            "range": self.range(),
            "names": self.len(),
            "kept": self.store.as_ref().map(|s| s.path.display().to_string()),
            "restored": s.restored.load(Ordering::Relaxed),
            "stale_named": s.stale_named.load(Ordering::Relaxed),
            "stale_refused": s.stale_refused.load(Ordering::Relaxed),
            "dial_refused": s.dial_refused.load(Ordering::Relaxed),
            "recycled": s.recycled.load(Ordering::Relaxed),
        })
    }
}

fn touch(table: &mut Table, offset: u32, now: u64) {
    table.seq += 1;
    let seq = table.seq;
    let Some(entry) = table.by_offset.get_mut(&offset) else { return };
    // The order in memory is exact; the kept copy only needs it roughly, so a name in steady
    // use does not make the whole table be written every 30 seconds.
    let stale_on_disk = now.saturating_sub(entry.used_ms) > 600_000;
    let previous = std::mem::replace(&mut entry.seq, seq);
    entry.used_ms = now;
    table.order.remove(&(previous, offset));
    table.order.insert((seq, offset));
    table.dirty |= stale_on_disk;
}

fn header(range: &str) -> String {
    format!("# sluice fake-ip v1 {range}")
}

/// A name as DNS gave it: letters, digits, `-`, `_` and `.`, nothing that could break a line.
fn valid_name(name: &str) -> bool {
    !name.is_empty() && name.len() <= 253 && name.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
}

/// The kept table, if there is one: a regular file, not through a symbolic link.
fn read_store(path: &std::path::Path) -> std::io::Result<Option<String>> {
    use std::io::Read;
    use std::os::unix::fs::OpenOptionsExt;
    let file = match std::fs::OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW).open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error),
    };
    let meta = file.metadata()?;
    if !meta.is_file() {
        return Err(std::io::Error::other("not a regular file"));
    }
    if meta.len() as usize > MAX_FILE {
        return Err(std::io::Error::other("too large"));
    }
    let mut text = String::new();
    file.take(MAX_FILE as u64).read_to_string(&mut text)?;
    Ok(Some(text))
}

#[cfg_attr(test, allow(dead_code))]
static CURRENT: RwLock<Option<Arc<Pool>>> = RwLock::new(None);

#[cfg(test)]
thread_local! {
    /// Tests install a pool for their own thread only: they run at the same time.
    static TEST_POOL: std::cell::RefCell<Option<Arc<Pool>>> = const { std::cell::RefCell::new(None) };
}

/// The pool of the enhanced mode that runs now, if any.
pub fn current() -> Option<Arc<Pool>> {
    #[cfg(test)]
    {
        TEST_POOL.with(|pool| pool.borrow().clone())
    }
    #[cfg(not(test))]
    {
        CURRENT.read().clone()
    }
}

/// Whether `ip` is one of the addresses of the running enhanced mode.
pub fn is_ours(ip: &IpAddr) -> bool {
    current().is_some_and(|pool| pool.contains_ip(ip))
}

/// Holds `pool` installed; dropping it writes the table back and uninstalls it.
pub struct Installed(Arc<Pool>);

/// Makes `pool` the process's pool while the returned value lives, and keeps its table
/// written back every 30 seconds.
pub fn install(pool: Arc<Pool>) -> Installed {
    #[cfg(test)]
    TEST_POOL.with(|slot| *slot.borrow_mut() = Some(pool.clone()));
    #[cfg(not(test))]
    {
        *CURRENT.write() = Some(pool.clone());
    }
    report(&pool, None);
    if pool.store.is_some() && tokio::runtime::Handle::try_current().is_ok() {
        let weak = Arc::downgrade(&pool);
        tokio::spawn(async move {
            let mut every = tokio::time::interval(PERSIST_EVERY);
            every.tick().await;
            loop {
                every.tick().await;
                let Some(pool) = weak.upgrade() else { break };
                persist(&pool);
            }
        });
    }
    Installed(pool)
}

impl Installed {
    pub fn pool(&self) -> &Arc<Pool> {
        &self.0
    }
}

impl Drop for Installed {
    fn drop(&mut self) {
        persist(&self.0);
        #[cfg(test)]
        TEST_POOL.with(|slot| {
            if slot.borrow().as_ref().is_some_and(|p| Arc::ptr_eq(p, &self.0)) {
                *slot.borrow_mut() = None;
            }
        });
        #[cfg(not(test))]
        {
            let mut current = CURRENT.write();
            if current.as_ref().is_some_and(|p| Arc::ptr_eq(p, &self.0)) {
                *current = None;
            }
        }
        crate::capability::set("fake-ip", "off", "");
    }
}

fn persist(pool: &Pool) {
    match pool.flush() {
        Ok(_) => report(pool, None),
        Err(error) => report(pool, Some(&error)),
    }
}

/// `fake-ip` in the core's capabilities: kept across restarts, or memory only and why.
fn report(pool: &Pool, error: Option<&std::io::Error>) {
    match (&pool.store, error) {
        (Some(store), None) => crate::capability::set("fake-ip", "persistent", format!("{} in {}", pool.range(), store.path.display())),
        (Some(store), Some(error)) => crate::capability::set("fake-ip", "memory", format!("{}: cannot write {}: {error}", pool.range(), store.path.display())),
        (None, _) => crate::capability::set("fake-ip", "memory", pool.range()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    fn pool(prefix: u8) -> Pool {
        Pool::new(Ipv4Addr::new(198, 18, 0, 0), prefix)
    }

    #[derive(Clone, Debug)]
    enum Op {
        Alloc(usize, bool),
        Lookup(u32),
    }

    proptest! {
        /// Any sequence of allocations and lookups on a small table behaves like a plain
        /// least-recently-used map from names to addresses: a name keeps its address, a new
        /// name takes a never-used address or the least recently used one, and an address
        /// names back the name that holds it (a lookup counts as use).
        #[test]
        fn the_table_is_a_least_recently_used_map(ops in proptest::collection::vec(
            prop_oneof![(0usize..24, any::<bool>()).prop_map(|(n, upper)| Op::Alloc(n, upper)), (0u32..16).prop_map(Op::Lookup)], 1..200)) {
            let p = pool(28); // 16 addresses, 12 usable
            let capacity = 16 - FIRST_OFFSET as usize - 1;
            let mut owner: std::collections::HashMap<u32, String> = Default::default();
            let mut recency: Vec<String> = Vec::new(); // least recent first
            let touch = |recency: &mut Vec<String>, name: &str| { recency.retain(|n| n != name); recency.push(name.to_string()); };
            for op in ops {
                match op {
                    Op::Alloc(n, upper) => {
                        let name = format!("host{n}.example");
                        let asked = if upper { format!("{}.", name.to_ascii_uppercase()) } else { name.clone() };
                        let ip = p.alloc(&asked);
                        let offset = u32::from(ip) - u32::from(Ipv4Addr::new(198, 18, 0, 0));
                        prop_assert!((FIRST_OFFSET..15).contains(&offset), "{ip} is a usable address");
                        if let Some((&held, _)) = owner.iter().find(|(_, n)| **n == name) {
                            prop_assert_eq!(offset, held, "{} keeps its address", name);
                        } else if owner.len() == capacity {
                            let oldest = recency.remove(0);
                            let (&taken, _) = owner.iter().find(|(_, n)| **n == oldest).unwrap();
                            prop_assert_eq!(offset, taken, "{} takes {}'s address, the least recently used", name, oldest);
                            owner.insert(taken, name.clone());
                        } else {
                            prop_assert!(!owner.contains_key(&offset), "{} gets a free address", name);
                            owner.insert(offset, name.clone());
                        }
                        touch(&mut recency, &name);
                    }
                    Op::Lookup(offset) => {
                        let found = p.lookup(Ipv4Addr::from(u32::from(Ipv4Addr::new(198, 18, 0, 0)) + offset));
                        prop_assert_eq!(found.as_ref(), owner.get(&offset));
                        if let Some(name) = found { touch(&mut recency, &name); }
                    }
                }
                prop_assert_eq!(p.len(), owner.len());
            }
        }
    }

    #[test]
    fn names_keep_their_address_and_addresses_name_them_back() {
        let p = pool(15);
        let a = p.alloc("Gemini.Google.com.");
        assert_eq!(a, Ipv4Addr::new(198, 18, 0, 3), "the first three addresses are the network's, the TUN's and the DNS's");
        assert_eq!(p.alloc("gemini.google.com"), a, "the same name, case and trailing dot aside");
        assert_eq!(p.lookup(a).as_deref(), Some("gemini.google.com"));
        assert_eq!(p.lookup(Ipv4Addr::new(198, 18, 0, 9)), None, "an address never handed out");
        assert_eq!(p.lookup(Ipv4Addr::new(10, 0, 0, 3)), None, "outside the range");
        assert!(p.contains_ip(&"::ffff:198.18.0.3".parse().unwrap()));
    }

    /// A /29 has four usable addresses (3..=6). When they are all taken, the one used least
    /// recently goes to the new name, not simply the oldest handed out: an address an app
    /// keeps connecting to stays its name's.
    #[test]
    fn a_full_range_takes_back_the_address_used_least_recently() {
        let p = Pool::new(Ipv4Addr::new(10, 0, 0, 0), 29);
        let names = ["a.test", "b.test", "c.test", "d.test"];
        let addrs: Vec<_> = names.iter().map(|n| p.alloc(n)).collect();
        assert_eq!(addrs.iter().map(|a| a.octets()[3]).collect::<Vec<_>>(), [3, 4, 5, 6]);
        assert_eq!(p.lookup(addrs[0]).as_deref(), Some("a.test"), "a connection to a.test is a use (same millisecond or not)");
        let e = p.alloc("e.test");
        assert_eq!(e, addrs[1], "b.test was used least recently");
        assert_eq!(p.lookup(addrs[1]).as_deref(), Some("e.test"));
        assert_eq!(p.lookup(addrs[0]).as_deref(), Some("a.test"));
        assert_eq!(p.stats().recycled.load(Ordering::Relaxed), 1);
        assert_eq!(p.len(), 4);
    }

    #[test]
    fn the_table_is_kept_and_read_back_for_the_same_range_only() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-fakeip-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        let store = Store { path: dir.join(FILE_NAME), uid: unsafe { libc::geteuid() } };
        let first = Pool::open(Ipv4Addr::new(198, 18, 0, 0), 15, store.clone());
        let gemini = first.alloc("gemini.google.com");
        let accounts = first.alloc("accounts.google.com");
        assert!(first.flush().unwrap(), "changed: written");
        assert!(!first.flush().unwrap(), "unchanged: not written again");
        let again = Pool::open(Ipv4Addr::new(198, 18, 0, 0), 15, store.clone());
        assert_eq!(again.lookup(gemini).as_deref(), Some("gemini.google.com"), "an app's cached answer still works after a restart");
        assert_eq!(again.alloc("accounts.google.com"), accounts, "and a name keeps its address");
        assert_ne!(again.alloc("new.example"), gemini, "a new name takes a free address");
        assert_eq!(again.stats().restored.load(Ordering::Relaxed), 2);
        let other_range = Pool::open(Ipv4Addr::new(10, 0, 0, 0), 16, store.clone());
        assert!(other_range.is_empty(), "a table for another range is not used");
        // Damaged lines are skipped, not trusted.
        std::fs::write(
            &store.path,
            format!(
                "{}\n5\t1\tok.example\nx\t1\tbad.example\n6\t1\tbad name\n7\t1\n1\t1\treserved.example\n5\t2\tsame-offset.example\n",
                header("198.18.0.0/15")
            ),
        )
        .unwrap();
        let damaged = Pool::open(Ipv4Addr::new(198, 18, 0, 0), 15, store.clone());
        assert_eq!(damaged.len(), 1);
        assert_eq!(damaged.lookup(Ipv4Addr::new(198, 18, 0, 5)).as_deref(), Some("ok.example"));
        // A symbolic link in its place is not followed.
        std::fs::remove_file(&store.path).unwrap();
        std::os::unix::fs::symlink(dir.join("elsewhere"), &store.path).unwrap();
        std::fs::write(dir.join("elsewhere"), format!("{}\n5\t1\tlinked.example\n", header("198.18.0.0/15"))).unwrap();
        assert!(Pool::open(Ipv4Addr::new(198, 18, 0, 0), 15, store).is_empty());
    }

    #[tokio::test]
    async fn only_the_installed_pool_is_ours_and_uninstalling_ends_it() {
        assert!(current().is_none());
        let fake: IpAddr = "198.18.0.3".parse().unwrap();
        assert!(!is_ours(&fake), "with no enhanced mode the range may be another app's");
        let installed = install(Arc::new(pool(15)));
        assert!(is_ours(&fake) && !is_ours(&"203.0.113.1".parse().unwrap()));
        assert!(installed.pool().status_json()["names"].is_number());
        drop(installed);
        assert!(current().is_none() && !is_ours(&fake));
    }
}
