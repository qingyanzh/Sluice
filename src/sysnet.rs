//! macOS system network changes for TUN mode: routes and DNS, undone on drop.

use std::net::{IpAddr, SocketAddr};
use std::num::NonZeroU32;
use std::process::Command;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};

use anyhow::{anyhow, bail, Context, Result};
use ipnet::IpNet;
use log::{info, warn};

static STOPPING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

pub fn request_shutdown() {
    STOPPING.store(true, std::sync::atomic::Ordering::Relaxed);
    if let Some(owned) = OWNED_ROUTES.lock().as_ref() {
        owned.reclaim_cancelled.store(true, Ordering::Release);
    }
}

fn check_startup() -> Result<()> {
    if STOPPING.load(std::sync::atomic::Ordering::Relaxed) {
        bail!("shutdown during TUN setup");
    }
    Ok(())
}

/// Survives a crash so the next start can put the user's DNS settings back.
const DNS_BACKUP: &str = "/var/tmp/sluice-dns-backup";

const DNS_JOURNAL_LIMIT: u64 = 1024 * 1024;

fn validate_dns_file(file: &std::fs::File) -> Result<()> {
    use std::os::unix::fs::MetadataExt;
    let metadata = file.metadata()?;
    anyhow::ensure!(
        metadata.is_file() && metadata.uid() == unsafe { libc::geteuid() } && metadata.mode() & 0o022 == 0 && metadata.nlink() == 1,
        "unsafe DNS journal ownership, permissions or file type"
    );
    Ok(())
}

/// /var/tmp is public: never follow links, read devices/FIFOs, or trust user-owned files.
fn read_dns_journal(path: &str) -> Result<Option<String>> {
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
fn write_dns_journal(path: &str, text: &str) -> Result<()> {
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
fn dns_journal_lock(path: &str) -> Result<std::fs::File> {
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

fn owns_dns_journal(path: &str, generation: &str) -> bool {
    read_dns_journal(path).is_ok_and(|text| text.as_deref() == Some(generation))
}

/// The DNS journal file and its lock. Whoever holds the lock owns tunnel DNS: the core for
/// its lifetime, netops for a core that runs as a user, or SluiceHelper's recovery.
pub struct DnsJournal {
    path: String,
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

/// The journal as this core reaches it: the file itself when root, else netops, so the file
/// always belongs to root, the one owner SluiceHelper's recovery trusts.
mod journal {
    use super::*;
    use crate::privileged::{self, JournalOp};

    /// The lock, held by the caller (root) or by netops until it exits (`None`).
    pub(super) fn lock() -> Result<Option<std::fs::File>> {
        if privileged::remote() {
            privileged::journal(JournalOp::Lock)?;
            return Ok(None);
        }
        DnsJournal::system().lock().map(Some)
    }

    pub(super) fn read() -> Result<Option<String>> {
        if privileged::remote() {
            return Ok(serde_json::from_str(&privileged::journal(JournalOp::Read)?)?);
        }
        DnsJournal::system().read()
    }

    pub(super) fn owns(generation: &str) -> bool {
        read().is_ok_and(|text| text.as_deref() == Some(generation))
    }

    pub(super) fn clear(generation: &str) {
        if privileged::remote() {
            let _ = privileged::journal(JournalOp::Clear { generation: generation.to_string() });
        } else {
            DnsJournal::system().clear(generation);
        }
    }
}

/// Runs a network tool. Ones that change the system go through `privileged` (to netops when
/// this core is not root); reads run here.
fn sh(cmd: &str, args: &[&str]) -> Result<String> {
    if crate::privileged::is_change(cmd, args) {
        return crate::privileged::exec(cmd, args, || run_local(cmd, args));
    }
    run_local(cmd, args)
}

/// Runs a network tool in this process.
pub(crate) fn run_local(cmd: &str, args: &[&str]) -> Result<String> {
    // Network tools occasionally hang during service changes. Never let one prevent
    // the remaining routes/DNS services from being restored on shutdown.
    use std::process::Stdio;
    let mut child = Command::new(cmd).args(args).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().with_context(|| format!("run {cmd}"))?;
    // Drain pipes while waiting: a large route table can exceed the pipe buffer.
    fn drain<R: std::io::Read + Send + 'static>(mut pipe: R) -> std::thread::JoinHandle<std::io::Result<Vec<u8>>> {
        std::thread::spawn(move || {
            let mut data = Vec::new();
            pipe.read_to_end(&mut data)?;
            Ok(data)
        })
    }
    let stdout = drain(child.stdout.take().unwrap());
    let stderr = drain(child.stderr.take().unwrap());
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
    while child.try_wait()?.is_none() {
        if std::time::Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            bail!("{cmd} timed out");
        }
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    let status = child.wait()?;
    let stdout = stdout.join().map_err(|_| anyhow!("{cmd} stdout reader failed"))??;
    let stderr = stderr.join().map_err(|_| anyhow!("{cmd} stderr reader failed"))??;
    if !status.success() {
        bail!("{cmd} {}: {}", args.join(" "), String::from_utf8_lossy(&stderr).trim());
    }
    Ok(String::from_utf8_lossy(&stdout).into_owned())
}

pub fn is_root() -> bool {
    unsafe { libc::geteuid() == 0 }
}

/// Name of the interface already holding `ip`, if any (e.g. another proxy's TUN).
pub fn interface_with_address(ip: &str) -> Option<String> {
    let out = sh("ifconfig", &[]).ok()?;
    let mut iface = None;
    for line in out.lines() {
        if !line.starts_with(['\t', ' ']) {
            iface = line.split(':').next().map(str::to_string);
        } else if line.trim().starts_with(&format!("inet {ip} ")) {
            return iface;
        }
    }
    None
}

/// Names of other VPN / network-extension services macOS reports as connected.
pub fn connected_vpns() -> Vec<String> {
    let out = sh("scutil", &["--nc", "list"]).unwrap_or_default();
    out.lines().filter(|l| l.contains("(Connected)")).map(|l| l.split('"').nth(1).unwrap_or(l.trim()).to_string()).collect()
}

/// The interface Sluice's own connections leave by: the physical one under any VPN
/// (see `policy::physical_network`), else whatever holds the default route.
pub fn default_interface() -> Result<String> {
    let physical = crate::policy::physical_network().interface;
    if !physical.is_empty() {
        return Ok(physical);
    }
    let out = sh("route", &["-n", "get", "default"])?;
    out.lines()
        .find_map(|l| l.trim().strip_prefix("interface:").map(|s| s.trim().to_string()))
        .ok_or_else(|| anyhow::Error::new(crate::problem::Cause::new(crate::problem::Code::TunNoDefaultRoute, "no default route; are you online?")))
}

pub fn if_index(name: &str) -> Option<NonZeroU32> {
    let c = std::ffi::CString::new(name).ok()?;
    NonZeroU32::new(unsafe { libc::if_nametoindex(c.as_ptr()) })
}

/// The DNS servers of the physical network (not those a VPN pushes), else every resolver
/// the system uses, skipping any inside `exclude` (our own fake DNS).
pub fn system_dns(exclude: impl Fn(IpAddr) -> bool) -> Vec<SocketAddr> {
    let mut servers: Vec<SocketAddr> = Vec::new();
    for ip in crate::policy::physical_network().dns {
        let addr = SocketAddr::new(ip, 53);
        if !exclude(ip) && !ip.is_loopback() && !servers.contains(&addr) {
            servers.push(addr);
        }
    }
    if !servers.is_empty() {
        return servers;
    }
    let out = sh("scutil", &["--dns"]).unwrap_or_default();
    for line in out.lines() {
        let line = line.trim();
        if !line.starts_with("nameserver[") {
            continue;
        }
        if let Some(ip) = nameserver_address(line) {
            let addr = SocketAddr::new(ip, 53);
            if !exclude(ip) && !ip.is_loopback() && !servers.contains(&addr) {
                servers.push(addr);
            }
        }
    }
    servers
}

fn nameserver_address(line: &str) -> Option<IpAddr> {
    let (key, value) = line.trim().split_once(':')?;
    key.starts_with("nameserver[").then_some(())?;
    value.trim().parse().ok()
}

/// Restoring a backup older versions left (they pointed every network service at the
/// fake-IP resolver); this version never changes a physical service's DNS.
fn set_dns(service: &str, servers: &[String]) -> Result<()> {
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
fn restore_dns(backup: &[(String, Vec<String>)], generation: &str) {
    if !journal::owns(generation) {
        return;
    }
    // Restore services together before the shutdown watchdog can terminate us.
    // Each command is bounded to 2 s; one retry stays within the 8 s exit budget.
    if restore_dns_services(backup, &set_dns, std::time::Duration::from_millis(300)) {
        journal::clear(generation);
    }
}

fn restore_dns_services(backup: &[(String, Vec<String>)], set: &(impl Fn(&str, &[String]) -> Result<()> + Sync), retry_delay: std::time::Duration) -> bool {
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

/// Raises the open-file limit toward the hard limit: busy machines (or a routing loop)
/// can open thousands of sockets, and running out would also break cleanup.
pub fn raise_fd_limit() {
    unsafe {
        let mut lim = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
        if libc::getrlimit(libc::RLIMIT_NOFILE, &mut lim) != 0 {
            return;
        }
        let want = lim.rlim_max.min(65536);
        if lim.rlim_cur < want {
            lim.rlim_cur = want;
            if libc::setrlimit(libc::RLIMIT_NOFILE, &lim) == 0 {
                info!("open-file limit raised to {want}");
            }
        }
    }
}

/// Puts DNS back if a previous run died without cleaning up.
pub fn restore_stale_backup() {
    let Ok(_lock) = journal::lock() else { return };
    restore_stale_backup_locked();
}

fn restore_stale_backup_locked() {
    let Ok(Some(text)) = journal::read() else { return };
    let backup = parse_dns_journal(&text);
    warn!("restoring DNS settings left over from a previous run");
    restore_dns(&backup, &text);
}

/// Routes and DNS pointing the system at the TUN, reverted when dropped.
pub struct SystemGuard {
    routes: Vec<String>,
    tun: String,
    /// A fresh token per enhanced-mode lifetime; cancellation never crosses into a new run.
    reclaim_cancelled: Arc<AtomicBool>,
    dns_backup: Vec<(String, Vec<String>)>,
    dns_journal: Option<String>,
    /// The tunnel's DNS key is published (`TUNNEL_DNS_KEY`).
    tunnel_dns: bool,
    /// `None` when netops holds it for this core.
    _dns_lock: Option<std::fs::File>,
    /// Interface we added an interface-scoped default route for, to remove on exit.
    scoped_default: Option<String>,
    excluded_routes4: Vec<String>,
    /// Gateway mode's IP forwarding, turned back off before routes are removed.
    pub forwarding: Option<ForwardingGuard>,
}

/// Validate route exceptions before any route or DNS mutation. More-specific
/// routes can override the two /1 takeover routes without replacing defaults.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct RoutePlan {
    pub included4: Vec<String>,
    pub included6: Vec<String>,
    pub excluded4: Vec<String>,
    pub excluded6: Vec<String>,
    /// Hold IPv6 back while it is not carried (`[Egress Guard] block-ipv6-bypass`): blackhole
    /// routes on the tunnel rather than nothing, so IPv6 that appears later cannot go around it.
    pub capture_ipv6: bool,
    /// The profile turns IPv6 off (`[General] ipv6 = false`): never carried, even on a network
    /// that has it. Routed in only to be refused, apps would retry server after server.
    pub refuse_ipv6: bool,
}

impl RoutePlan {
    pub fn new(fake_cidr: &str, included: &[String], excluded: &[String]) -> Result<Self> {
        let fake: IpNet = fake_cidr.parse().context("invalid fake-ip-range")?;
        if !fake.addr().is_ipv4() {
            bail!("fake-ip-range must be IPv4");
        }
        if !(8..=24).contains(&fake.prefix_len()) {
            bail!("fake-ip-range prefix must be between /8 and /24");
        }
        let mut plan = Self::default();
        let mut seen = std::collections::HashMap::new();
        for (kind, routes) in [("tun-included-routes", included), ("tun-excluded-routes", excluded)] {
            for value in routes {
                let net: IpNet = value.parse().with_context(|| format!("{kind}: invalid CIDR {value:?}"))?;
                if net.prefix_len() <= 1 {
                    bail!("{kind}: {value} must be more specific than /1");
                }
                let net = net.trunc();
                if net.addr().is_ipv4() && (net.contains(&fake.network()) || fake.contains(&net.network())) {
                    bail!("{kind}: {net} overlaps fake-ip-range {fake}");
                }
                if let Some(previous) = seen.insert(net, kind) {
                    if previous == kind {
                        bail!("{kind}: duplicate route {net}");
                    }
                    bail!("route {net} is configured as both included and excluded");
                }
                let target = match (kind, net.addr().is_ipv4()) {
                    ("tun-included-routes", true) => &mut plan.included4,
                    ("tun-included-routes", false) => &mut plan.included6,
                    ("tun-excluded-routes", true) => &mut plan.excluded4,
                    _ => &mut plan.excluded6,
                };
                target.push(net.to_string());
            }
        }
        Ok(plan)
    }
}

/// Address given to the TUN for IPv6 (unique local, never routed off the machine).
pub const TUN_ADDR6: &str = "fdfe:dcba:9876::1";
/// The tunnel's address while IPv6 is held back: link-local, so it claims no IPv6 network.
pub const TUN_LINK6: &str = "fe80::1";

#[derive(Debug, PartialEq, Eq)]
enum ScopedRouteChange {
    Unchanged,
    Added,
    Repaired,
}

/// Compare the real route table with the physical snapshot, rather than merely
/// checking presence. Updating an existing route does not transfer its ownership.
fn scoped_default6(iface: &str, gw: &str, mut run: impl FnMut(&str, &[&str]) -> Result<String>) -> Result<ScopedRouteChange> {
    let table = run("netstat", &["-rn", "-f", "inet6"])?;
    let existing = table.lines().find_map(|line| {
        let cols: Vec<_> = line.split_whitespace().collect();
        (cols.len() >= 4 && cols[0] == "default" && cols[2].contains('I') && cols[3] == iface).then(|| cols[1])
    });
    // netstat may print a zone on a link-local gateway; -ifscope already names it.
    let address = |value: &str| value.split('%').next().unwrap_or(value).parse::<std::net::Ipv6Addr>().ok();
    if existing.is_some_and(|old| old == gw || address(old).is_some_and(|old| Some(old) == address(gw))) {
        return Ok(ScopedRouteChange::Unchanged);
    }
    let (verb, change) = if existing.is_some() { ("change", ScopedRouteChange::Repaired) } else { ("add", ScopedRouteChange::Added) };
    run("route", &["-n", verb, "-inet6", "-ifscope", iface, "-net", "default", gw])?;
    info!("updated IPv6 default route scoped to {iface} via {gw}");
    Ok(change)
}

fn default_gateway() -> Option<String> {
    let out = sh("route", &["-n", "get", "default"]).ok()?;
    out.lines().find_map(|l| l.trim().strip_prefix("gateway:").map(|s| s.trim().to_string()))
}

/// Whether `netstat -rn` output has a `default` row with the I (interface-scoped) flag on `iface`.
fn has_scoped_default(table: &str, iface: &str) -> bool {
    table.lines().any(|l| {
        let cols: Vec<&str> = l.split_whitespace().collect();
        cols.len() >= 4 && cols[0] == "default" && cols[2].contains('I') && cols[3] == iface
    })
}

/// Sockets bound to `iface` (IP_BOUND_IF) need a default route scoped to it. macOS only
/// keeps one for non-primary interfaces; for the primary one the scoped lookup falls back
/// to the global table, where our /1 routes via the TUN win and the kernel refuses the
/// mismatch with ENETUNREACH. Adds the scoped default if missing; returns whether it did.
fn ensure_scoped_default(iface: &str) -> Result<bool> {
    // `route get -ifscope` exits 0 even when nothing matches, so read the table instead.
    let table = sh("netstat", &["-rn", "-f", "inet"])?;
    if has_scoped_default(&table, iface) {
        return Ok(false);
    }
    // The physical gateway, never a VPN's: another tunnel may hold the global default.
    let physical = crate::policy::physical_network();
    let gateway = if physical.interface == iface { physical.router.map(|r| r.to_string()) } else { default_gateway() };
    match gateway {
        Some(gw) => sh("route", &["-n", "add", "-ifscope", iface, "-net", "default", &gw])?,
        None => sh("route", &["-n", "add", "-ifscope", iface, "-net", "default", "-interface", iface])?,
    };
    info!("added default route scoped to {iface} for Sluice's own connections");
    Ok(true)
}

/// Interfaces given a scoped default for DIRECT policies with `interface=` while enhanced
/// mode runs; removed with the other routes.
static BOUND_SCOPED: parking_lot::Mutex<Vec<String>> = parking_lot::Mutex::new(Vec::new());

/// Enhanced mode's /1 routes would otherwise win the lookup for a socket bound to another
/// interface (a VPN's `utun`) and the kernel would refuse it. Adds a default route scoped to
/// `iface` once, if it has none.
pub fn ensure_bound_scoped_default(iface: &str) -> Result<()> {
    let mut added = BOUND_SCOPED.lock();
    if added.iter().any(|i| i == iface) {
        return Ok(());
    }
    let table = sh("netstat", &["-rn", "-f", "inet"])?;
    if !has_scoped_default(&table, iface) {
        sh("route", &["-n", "add", "-ifscope", iface, "-net", "default", "-interface", iface])?;
        info!("added default route scoped to {iface} for a DIRECT policy bound to it");
        added.push(iface.to_string());
    }
    Ok(())
}

/// Runs every `route delete` command concurrently, so one slow command cannot
/// delay the rest beyond the shutdown budget. Each is still bounded by `sh`'s
/// 2 s timeout; with N routes the total is max(2 s) instead of N × 2 s.
fn delete_routes(commands: &[Vec<String>]) {
    std::thread::scope(|scope| {
        for args in commands {
            scope.spawn(move || {
                let refs: Vec<&str> = args.iter().map(String::as_str).collect();
                if let Err(e) = sh("route", refs.as_slice()) {
                    warn!("route delete failed: {e:#}");
                }
            });
        }
    });
}

/// The physical interface and gateway enhanced mode pinned its own connections to.
static PINNED: parking_lot::Mutex<Option<(String, Option<std::net::IpAddr>)>> = parking_lot::Mutex::new(None);
/// The two halves of the IPv6 space: routed into the tunnel while the network has IPv6, held
/// back as blackholes on it while it has none.
pub const HELD_IPV6: [&str; 2] = ["::/1", "8000::/1"];
/// More specific than the normal halves: stay in place throughout a replacement or failure.
pub const IPV6_BARRIER: [&str; 4] = ["::/2", "4000::/2", "8000::/2", "c000::/2"];

/// What enhanced mode does with IPv6. It follows the physical network (`ipv6net`) for as long
/// as enhanced mode runs, both ways and in place: the Mac must never look more IPv6-capable
/// than the network it is on, or apps try IPv6, read the tunnel's refusals as "that server is
/// down" and keep cycling through IPv6 servers (WeChat images that never load).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ipv6Mode {
    /// The network has IPv6: routed into the tunnel, which holds a unique-local address.
    Captured,
    /// The network has none and `block-ipv6-bypass` is on: blackhole routes on the tunnel,
    /// which holds only a link-local address. Apps get "no route to host" at once, as on the
    /// network itself, and IPv6 that turns up later cannot leave around the tunnel before it
    /// is captured. Bound to the tunnel, the routes go with it even when the core and netops
    /// are killed. Measured in the test VM: EHOSTUNREACH in 0 ms for TCP and UDP, getaddrinfo
    /// IPv4 only.
    Held,
    /// The network has none and bypass blocking is off: nothing of Sluice's.
    Off,
}

impl Ipv6Mode {
    /// The mode for the network's settled reach. While a new IPv6 settles, the mode stays.
    /// IPv6 Sluice does not carry (none on the network, or `ipv6 = false`) is held back or left
    /// alone, never routed in to be refused.
    pub fn for_reach(current: Ipv6Mode, reach: crate::ipv6net::Reach, hold: bool, refuse: bool) -> Ipv6Mode {
        match reach {
            crate::ipv6net::Reach::Usable if !refuse => Ipv6Mode::Captured,
            crate::ipv6net::Reach::Settling if !refuse => current,
            _ if hold => Ipv6Mode::Held,
            _ => Ipv6Mode::Off,
        }
    }
    fn name(self) -> &'static str {
        match self {
            Ipv6Mode::Captured => "captured",
            Ipv6Mode::Held => "held",
            Ipv6Mode::Off => "off",
        }
    }
}

/// Enhanced mode's IPv6: the mode and everything that mode put in place, to undo it.
struct Ipv6Routes {
    tun: String,
    egress: String,
    hold_when_absent: bool,
    refuse: bool,
    included: Vec<String>,
    excluded: Vec<String>,
    mode: Ipv6Mode,
    tracker: crate::ipv6net::Tracker,
    /// The IPv6 router the captured routes went through.
    gateway: Option<String>,
    captured: Vec<String>,
    excluded_added: Vec<String>,
    /// The egress interface whose scoped IPv6 default route we added (for Sluice's own IPv6).
    scoped: Option<String>,
    held: Vec<String>,
    barrier: Vec<String>,
    link_address: bool,
    address: Option<&'static str>,
}

static IPV6: parking_lot::Mutex<Option<Ipv6Routes>> = parking_lot::Mutex::new(None);

type Run<'a> = dyn FnMut(&str, &[&str]) -> Result<String> + 'a;

impl Ipv6Routes {
    fn new(tun: &str, egress: &str, plan: &RoutePlan) -> Self {
        Ipv6Routes {
            tun: tun.to_string(),
            egress: egress.to_string(),
            hold_when_absent: plan.capture_ipv6,
            refuse: plan.refuse_ipv6,
            included: plan.included6.clone(),
            excluded: plan.excluded6.clone(),
            mode: Ipv6Mode::Off,
            tracker: Default::default(),
            gateway: None,
            captured: Vec::new(),
            excluded_added: Vec::new(),
            scoped: None,
            held: Vec::new(),
            barrier: Vec::new(),
            link_address: false,
            address: None,
        }
    }

    /// Takes in a reading of the physical network and moves to the mode it calls for. Returns
    /// the new mode when it changed (or the IPv6 router moved under a captured network).
    fn follow(&mut self, physical: &crate::policy::PhysicalNetwork, usable: bool, now: std::time::Instant, run: &mut Run) -> Result<Option<Ipv6Mode>> {
        let on_egress = physical.interface == self.egress;
        let reach = self.tracker.observe(on_egress && usable, now);
        let target = Ipv6Mode::for_reach(self.mode, reach, self.hold_when_absent, self.refuse);
        let gateway = if on_egress { physical.router6.clone() } else { None };
        if target == self.mode
            && self.barrier.is_empty()
            && !(target == Ipv6Mode::Off && self.link_address)
            && (target != Ipv6Mode::Captured || gateway.is_none() || gateway == self.gateway)
        {
            return Ok(None);
        }
        if target != self.mode {
            info!(
                "IPv6 {} -> {}: the network on {} {}",
                self.mode.name(),
                target.name(),
                self.egress,
                if target == Ipv6Mode::Captured {
                    "has IPv6"
                } else if self.refuse && reach != crate::ipv6net::Reach::Absent {
                    "has IPv6, but the profile turns it off"
                } else {
                    "has no usable IPv6 (no router, or no address beyond link-local)"
                }
            );
        } else {
            info!("IPv6 router on {} is now {}", self.egress, gateway.as_deref().unwrap_or("-"));
        }
        self.enter(target, gateway, run)?;
        Ok(Some(target))
    }

    /// Change only under a complete barrier. If any operation fails, keep the barrier and
    /// the unfinished ownership records: the next maintenance round retries safely.
    fn enter(&mut self, mode: Ipv6Mode, gateway: Option<String>, run: &mut Run) -> Result<()> {
        let result = (|| -> Result<()> {
            let unfinished_off = mode == Ipv6Mode::Off
                && (!self.captured.is_empty() || !self.held.is_empty() || !self.excluded_added.is_empty() || self.scoped.is_some() || self.address.is_some());
            let same = !unfinished_off && mode == self.mode && (mode != Ipv6Mode::Captured || gateway == self.gateway);
            if !same {
                if mode != Ipv6Mode::Off {
                    if !self.link_address {
                        run("ifconfig", &[&self.tun, "inet6", TUN_LINK6, "prefixlen", "64"])?;
                        self.link_address = true;
                    }
                    for net in IPV6_BARRIER {
                        if !self.barrier.iter().any(|n| n == net) {
                            run("route", &["-n", "add", "-inet6", "-net", net, "-interface", &self.tun, "-blackhole"])?;
                            self.barrier.push(net.to_string());
                        }
                    }
                }
                self.mode = Ipv6Mode::Off;
                self.clear_mode(run)?;
                match mode {
                    Ipv6Mode::Captured => {
                        let gateway = gateway.as_ref().ok_or_else(|| anyhow!("IPv6 is usable but has no router"))?;
                        run("ifconfig", &[&self.tun, "inet6", TUN_ADDR6, "prefixlen", "64"])?;
                        self.address = Some(TUN_ADDR6);
                        if scoped_default6(&self.egress, gateway, &mut *run)? == ScopedRouteChange::Added {
                            self.scoped = Some(self.egress.clone());
                        }
                        for net in HELD_IPV6.iter().map(|n| n.to_string()).chain(self.included.clone()) {
                            run("route", &["-n", "add", "-inet6", "-net", &net, "-interface", &self.tun])?;
                            self.captured.push(net);
                        }
                        for net in self.excluded.clone() {
                            run("route", &["-n", "add", "-inet6", "-net", &net, gateway])?;
                            self.excluded_added.push(net);
                        }
                    }
                    Ipv6Mode::Held => {
                        for net in HELD_IPV6 {
                            run("route", &["-n", "add", "-inet6", "-net", net, "-interface", &self.tun, "-blackhole"])?;
                            self.held.push(net.to_string());
                        }
                    }
                    Ipv6Mode::Off => {}
                }
                self.mode = mode;
                self.gateway = if mode == Ipv6Mode::Captured { gateway } else { None };
            }
            while let Some(net) = self.barrier.last() {
                run("route", &["-n", "delete", "-inet6", "-net", net, "-interface", &self.tun])?;
                self.barrier.pop();
            }
            if mode == Ipv6Mode::Off && self.link_address {
                run("ifconfig", &[&self.tun, "inet6", TUN_LINK6, "delete"])?;
                self.link_address = false;
            }
            Ok(())
        })();
        match result {
            Ok(()) => {
                crate::capability::set(
                    "ipv6",
                    mode.name(),
                    match mode {
                        Ipv6Mode::Captured => format!("{} via {}", self.egress, self.gateway.as_deref().unwrap_or("-")),
                        Ipv6Mode::Held if self.refuse => "the profile turns IPv6 off; held back so apps use IPv4".to_string(),
                        Ipv6Mode::Held => format!("{} has no usable IPv6; held back so apps use IPv4", self.egress),
                        Ipv6Mode::Off => format!("{} has no usable IPv6", self.egress),
                    },
                );
                Ok(())
            }
            Err(error) => {
                crate::capability::set("ipv6", "error", format!("IPv6 replacement failed; existing protection retained: {error:#}"));
                Err(error.context(format!("IPv6 {}", mode.name())))
            }
        }
    }

    /// Unlike shutdown, a replacement must retain every failed deletion for the next retry.
    fn clear_mode(&mut self, run: &mut Run) -> Result<()> {
        for routes in [&mut self.captured, &mut self.held] {
            while let Some(net) = routes.last() {
                run("route", &["-n", "delete", "-inet6", "-net", net, "-interface", &self.tun])?;
                routes.pop();
            }
        }
        while let Some(net) = self.excluded_added.last() {
            run("route", &["-n", "delete", "-inet6", "-net", net])?;
            self.excluded_added.pop();
        }
        if let Some(iface) = &self.scoped {
            run("route", &["-n", "delete", "-inet6", "-ifscope", iface, "-net", "default"])?;
            self.scoped = None;
        }
        if let Some(address) = self.address {
            run("ifconfig", &[&self.tun, "inet6", address, "delete"])?;
            self.address = None;
        }
        Ok(())
    }

    /// The `route` arguments that remove every route the current mode added.
    fn route_deletes(&mut self) -> Vec<Vec<String>> {
        let mut commands = Vec::new();
        let own = |net: String, tun: &str| vec!["-n".into(), "delete".into(), "-inet6".into(), "-net".into(), net, "-interface".into(), tun.to_string()];
        for net in self.captured.drain(..).chain(self.held.drain(..)).chain(self.barrier.drain(..)) {
            commands.push(own(net, &self.tun));
        }
        for net in self.excluded_added.drain(..) {
            commands.push(vec!["-n".into(), "delete".into(), "-inet6".into(), "-net".into(), net]);
        }
        if let Some(iface) = self.scoped.take() {
            commands.push(vec!["-n".into(), "delete".into(), "-inet6".into(), "-ifscope".into(), iface, "-net".into(), "default".into()]);
        }
        commands
    }
}

/// Puts enhanced mode's IPv6 in the mode the network calls for now (the first reading counts at
/// once), then keeps it there (`reconcile_ipv6`).
fn start_ipv6(tun: &str, egress: &str, plan: &RoutePlan) -> Result<()> {
    let mut state = Ipv6Routes::new(tun, egress, plan);
    let physical = crate::policy::physical_network();
    let usable = crate::ipv6net::usable(&physical);
    let mut run = |program: &str, args: &[&str]| -> Result<String> {
        check_startup()?;
        sh(program, args)
    };
    let outcome = state.follow(&physical, usable, std::time::Instant::now(), &mut run);
    if outcome.is_ok() && state.mode == Ipv6Mode::Off {
        crate::capability::set("ipv6", "off", format!("{egress} has no usable IPv6"));
    }
    // Keep what was done even on a failure: `SystemGuard`'s drop undoes it.
    *IPV6.lock() = Some(state);
    outcome.map(|_| ())
}

/// Moves enhanced mode's IPv6 to what the physical network calls for now. Called after every
/// network change and every few seconds (`health`), so a network that gains or loses IPv6 is
/// followed within seconds, in place. Nothing outside enhanced mode.
pub fn reconcile_ipv6() -> Option<Ipv6Mode> {
    if IPV6.lock().is_none() {
        return None;
    }
    let physical = crate::policy::physical_network();
    let usable = crate::ipv6net::usable(&physical);
    let mut guard = IPV6.lock();
    let state = guard.as_mut()?;
    match state.follow(&physical, usable, std::time::Instant::now(), &mut sh) {
        Ok(changed) => changed,
        Err(error) => {
            warn!("could not follow the network's IPv6: {error:#}");
            None
        }
    }
}

/// A reloaded profile's IPv6 settings (`block-ipv6-bypass`, `ipv6 = false`). Stored only: the
/// next `reconcile_ipv6` (every two seconds) moves IPv6 to what they now call for, so a change
/// takes effect while enhanced mode runs, never by a restart.
pub fn set_ipv6_policy(hold_when_absent: bool, refuse: bool) {
    if let Some(state) = IPV6.lock().as_mut() {
        if (state.hold_when_absent, state.refuse) != (hold_when_absent, refuse) {
            info!("IPv6 settings changed: hold back when not carried {hold_when_absent}, profile turns IPv6 off {refuse}");
            state.hold_when_absent = hold_when_absent;
            state.refuse = refuse;
        }
    }
}

/// The IPv6 routes enhanced mode has routed into its tunnel now (for `reclaim_routes`).
fn owned_ipv6(state: Option<&Ipv6Routes>) -> Vec<(String, bool)> {
    state
        .map(|s| s.captured.iter().cloned().map(|net| (net, false)).chain(s.held.iter().chain(&s.barrier).cloned().map(|net| (net, true))).collect())
        .unwrap_or_default()
}

/// What a network change means for a running enhanced mode.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NetworkVerdict {
    /// Same interface and gateway (or no network yet): nothing to do.
    Unchanged,
    /// Same interface, new gateway (another Wi-Fi, a DHCP change): the scoped route is fixed in place.
    Repaired,
    /// Another interface carries the traffic now: the core must start again on it.
    Restart,
}

/// The decision, apart from the system: `pinned` at startup, `current` now, and whether the
/// scoped default route is still there.
pub fn network_verdict(pinned: (&str, Option<std::net::IpAddr>), current: (&str, Option<std::net::IpAddr>), scoped_present: bool) -> NetworkVerdict {
    let (current_iface, current_router) = current;
    if current_iface.is_empty() {
        return NetworkVerdict::Unchanged;
    }
    if current_iface != pinned.0 {
        return NetworkVerdict::Restart;
    }
    let moved = matches!((pinned.1, current_router), (Some(a), Some(b)) if a != b);
    if moved || !scoped_present {
        NetworkVerdict::Repaired
    } else {
        NetworkVerdict::Unchanged
    }
}

/// Checks the network enhanced mode pinned against the current one, and re-points the scoped
/// default route at the new gateway when only the gateway moved. None outside enhanced mode.
/// The fake-IP range (network, mask) while Sluice's own DNS upstream follows the network's
/// DHCP-provided servers. Set only when, at startup, the system's servers were exactly those
/// (no `dns-server`, no manual DNS, no VPN-pushed DNS): a manual choice is never replaced.
static FOLLOWED_DNS: parking_lot::Mutex<Option<(u32, u32)>> = parking_lot::Mutex::new(None);

/// The DNS servers `ipconfig getpacket` shows for the interface's DHCP lease, in order.
pub(crate) fn parse_dhcp_dns(packet: &str) -> Vec<IpAddr> {
    packet
        .lines()
        .find_map(|line| {
            let (key, value) = line.split_once(':')?;
            (key.trim_start().starts_with("domain_name_server"))
                .then(|| value.trim().trim_start_matches('{').trim_end_matches('}').split(',').filter_map(|ip| ip.trim().parse().ok()).collect())
        })
        .unwrap_or_default()
}

/// The interface's DHCP DNS servers (port 53). Readable while Sluice has replaced the
/// system's DNS with its own fake DNS, which hides them from the dynamic store.
pub fn dhcp_dns(iface: &str) -> Vec<SocketAddr> {
    sh("ipconfig", &["getpacket", iface])
        .map(|t| parse_dhcp_dns(&t))
        .unwrap_or_default()
        .into_iter()
        .filter(|ip| !ip.is_loopback())
        .map(|ip| SocketAddr::new(ip, 53))
        .collect()
}

/// Whether the upstream chosen at startup is the network's own DHCP DNS (same servers, any order).
pub(crate) fn same_servers(a: &[SocketAddr], b: &[SocketAddr]) -> bool {
    !a.is_empty() && a.len() == b.len() && a.iter().all(|s| b.contains(s))
}

/// Called once enhanced mode picked its upstream from the system (no `dns-server`): from then
/// on a same-interface network change (another Wi-Fi, a new DHCP lease) re-reads it.
pub fn follow_dhcp_dns(iface: &str, upstream: &[SocketAddr], net: std::net::Ipv4Addr, prefix: u8) {
    let follows = same_servers(upstream, &dhcp_dns(iface));
    let mask = if prefix == 0 { 0 } else { u32::MAX << (32 - prefix as u32) };
    *FOLLOWED_DNS.lock() = follows.then_some((u32::from(net) & mask, mask));
    if follows {
        info!("upstream DNS follows the DHCP servers of {iface}");
    }
    crate::capability::set(
        "dns-upstream",
        if follows { "follows-dhcp" } else { "fixed" },
        format!("{iface}: {}", upstream.iter().map(|a| a.ip().to_string()).collect::<Vec<_>>().join(", ")),
    );
}

/// The servers to use after a same-interface change: the dynamic store's (when it is not our
/// fake DNS), else the new DHCP lease's. None keeps the current ones.
pub(crate) fn followed_dns(store: &[IpAddr], dhcp: &[SocketAddr], fake: (u32, u32)) -> Option<Vec<SocketAddr>> {
    let ours = |ip: &IpAddr| matches!(ip, IpAddr::V4(v4) if u32::from(*v4) & fake.1 == fake.0);
    let mut servers: Vec<SocketAddr> = Vec::new();
    for ip in store.iter().filter(|ip| !ours(ip) && !ip.is_loopback()) {
        let addr = SocketAddr::new(*ip, 53);
        if !servers.contains(&addr) {
            servers.push(addr);
        }
    }
    if servers.is_empty() {
        servers = dhcp.to_vec();
    }
    (!servers.is_empty()).then_some(servers)
}

fn refresh_followed_dns(iface: &str, store: &[IpAddr]) {
    let Some(fake) = *FOLLOWED_DNS.lock() else { return };
    let Some(servers) = followed_dns(store, &dhcp_dns(iface), fake) else { return };
    if servers != crate::util::egress_dns() {
        info!("network changed on {iface}: upstream DNS now {servers:?}");
        crate::capability::set(
            "dns-upstream",
            "follows-dhcp",
            format!("{iface}: {}", servers.iter().map(|a| a.ip().to_string()).collect::<Vec<_>>().join(", ")),
        );
        crate::util::set_egress_dns(servers);
        crate::dns::flush_cache();
    }
}

pub fn refresh_pinned() -> Option<NetworkVerdict> {
    // The wake path, the app's request and the core's own network watch can all ask at once;
    // one at a time, so a delete and an add of the same route never interleave.
    static ONE_AT_A_TIME: parking_lot::Mutex<()> = parking_lot::Mutex::new(());
    let _turn = ONE_AT_A_TIME.lock();
    let (iface, router) = PINNED.lock().clone()?;
    let physical = crate::policy::physical_network();
    let present = sh("netstat", &["-rn", "-f", "inet"]).map(|t| has_scoped_default(&t, &iface)).unwrap_or(true);
    let ipv4_verdict = network_verdict((&iface, router), (&physical.interface, physical.router), present);
    let verdict = ipv4_verdict;
    // Same interface: the new network's DNS (K04-05). Another interface restarts enhanced mode,
    // which picks its upstream afresh.
    if physical.interface == iface && ipv4_verdict != NetworkVerdict::Restart {
        refresh_followed_dns(&iface, &physical.dns);
    }
    if ipv4_verdict == NetworkVerdict::Repaired {
        if present {
            let _ = sh("route", &["-n", "delete", "-ifscope", &iface, "-net", "default"]);
        }
        match ensure_scoped_default(&iface) {
            Ok(_) => {
                info!("network changed on {iface}: scoped default route now via {}", physical.router.map_or("the interface".to_string(), |r| r.to_string()));
                *PINNED.lock() = Some((iface, physical.router));
            }
            Err(e) => {
                warn!("could not re-point the scoped default route: {e:#}");
                return Some(NetworkVerdict::Restart);
            }
        }
    }
    // IPv6 follows the network on the same interface, both ways, without a restart.
    reconcile_ipv6();
    Some(verdict)
}

/// The tunnel routes enhanced mode installed, while it runs.
struct OwnedRoutes {
    tun: String,
    v4: Vec<String>,
    reclaim_cancelled: Arc<AtomicBool>,
}
static ROUTE_RECLAIM: parking_lot::Mutex<()> = parking_lot::Mutex::new(());
static OWNED_ROUTES: parking_lot::Mutex<Option<OwnedRoutes>> = parking_lot::Mutex::new(None);

/// One of enhanced mode's tunnel routes found pointing at another interface.
#[derive(Debug, Clone, PartialEq)]
pub struct RouteTakeover {
    pub net: String,
    /// Where it pointed: another program's tunnel, usually.
    pub interface: String,
    /// Whether it points at Sluice's tunnel again. Not when the other program's route is more
    /// specific than Sluice's (it wins whatever Sluice's own route says).
    pub restored: bool,
}

/// The utun of the running enhanced mode, if any.
pub fn own_tunnel() -> Option<String> {
    OWNED_ROUTES.lock().as_ref().map(|o| o.tun.clone())
}

/// An address inside `net` away from its edges, to ask the routing table which interface the
/// range uses now: the middle of the range plus one.
fn route_probe(net: &str) -> Option<IpAddr> {
    let net: IpNet = net.parse().ok()?;
    let bits = if net.addr().is_ipv4() { 32 } else { 128 };
    let host_bits = bits - u32::from(net.prefix_len());
    let offset: u128 = if host_bits >= 2 { (1u128 << (host_bits - 1)) + 1 } else { 0 };
    Some(match net.network() {
        IpAddr::V4(a) => IpAddr::V4(std::net::Ipv4Addr::from(u32::from(a).wrapping_add(offset as u32))),
        IpAddr::V6(a) => IpAddr::V6(std::net::Ipv6Addr::from(u128::from(a).wrapping_add(offset))),
    })
}

fn parse_route_interface(out: &str) -> Option<String> {
    out.lines().find_map(|l| l.trim().strip_prefix("interface:").map(|s| s.trim().to_string()))
}

/// Puts enhanced mode's tunnel routes back where another program moved them (another VPN
/// adding the same /1 routes over Sluice's), and lists what it found. Nothing outside
/// enhanced mode. The kill switch keeps traffic in meanwhile; this keeps Sluice working.
#[derive(Clone, Debug, PartialEq, Eq)]
struct RouteObservation {
    interface: String,
    blackhole: bool,
    reject: bool,
}
impl RouteObservation {
    fn matches(&self, tun: &str, blackhole: bool) -> bool {
        self.interface == tun && self.blackhole == blackhole && !self.reject
    }
}
fn observe_route(output: &str) -> Option<RouteObservation> {
    let interface = parse_route_interface(output)?;
    let flags = output.lines().find_map(|line| line.trim().strip_prefix("flags:"))?;
    let has = |wanted: &str| flags.split(|c: char| !c.is_ascii_alphabetic()).any(|flag| flag == wanted);
    Some(RouteObservation { interface, blackhole: has("BLACKHOLE"), reject: has("REJECT") })
}

/// The route owner supplies expectations; this routine only compares, repairs and
/// confirms. A failed query is unknown, never successful evidence.
fn audit_routes(tun: &str, nets: &[(String, bool)], cancelled: &AtomicBool, commands: &mut Run) -> (Vec<RouteTakeover>, usize, usize, usize) {
    // Stop may arrive while one external command is running. Every subsequent
    // query and mutation is refused, so cleanup waits at most that one command,
    // not a whole N-routes round. The existing tool runner bounds it to two seconds.
    let mut guarded = |program: &str, args: &[&str]| -> Result<String> {
        if cancelled.load(Ordering::Acquire) {
            bail!("route audit cancelled");
        }
        commands(program, args)
    };
    let run: &mut Run<'_> = &mut guarded;
    let mut found = Vec::new();
    let (mut failed, mut unknown, mut repaired) = (0, 0, 0);
    for (net, blackhole) in nets {
        if cancelled.load(Ordering::Acquire) {
            break;
        }
        let Some(probe) = route_probe(net) else {
            unknown += 1;
            continue;
        };
        let family = if probe.is_ipv6() { "-inet6" } else { "-inet" };
        let read = |run: &mut Run| run("route", &["-n", "get", family, &probe.to_string()]).ok().and_then(|out| observe_route(&out));
        let Some(before) = read(run) else {
            // An absent route may have no fallback to query. Reassert only the
            // exact already-owned route, without deleting unknown system state.
            let mut add = vec!["-n", "add", family, "-net", net.as_str(), "-interface", tun];
            if *blackhole {
                add.push("-blackhole");
            }
            let _ = run("route", &add);
            match read(run) {
                Some(after) if after.matches(tun, *blackhole) => repaired += 1,
                Some(_) => failed += 1,
                None => unknown += 1,
            }
            continue;
        };
        if before.matches(tun, *blackhole) {
            continue;
        }
        // Add first: `route change` can otherwise match the fallback default
        // when the exact route vanished, and mutate a route we never owned.
        let mut args = vec!["-n", "add", family, "-net", net.as_str(), "-interface", tun];
        if *blackhole {
            args.push("-blackhole");
        }
        if run("route", &args).is_err() {
            args[1] = "change";
            let _ = run("route", &args);
        }
        let restored = match read(run) {
            Some(after) => after.matches(tun, *blackhole),
            None => {
                unknown += 1;
                false
            }
        };
        if restored {
            repaired += 1;
        } else {
            failed += 1;
        }
        if before.interface != tun {
            found.push(RouteTakeover { net: net.clone(), interface: before.interface, restored });
        }
    }
    (found, failed, unknown, repaired)
}

pub fn reclaim_routes() -> Vec<RouteTakeover> {
    let _turn = ROUTE_RECLAIM.lock();
    // Keep the expected IPv6 mode fixed through confirmation. A concurrent
    // Held/Captured switch must not be repaired back to an obsolete snapshot.
    let ipv6 = IPV6.lock();
    let Some((tun, nets, cancelled)) = OWNED_ROUTES
        .lock()
        .as_ref()
        .map(|o| (o.tun.clone(), o.v4.iter().cloned().map(|n| (n, false)).chain(owned_ipv6(ipv6.as_ref())).collect::<Vec<_>>(), o.reclaim_cancelled.clone()))
    else {
        crate::capability::record_check("tunnel-routes", 0, 0, 0, 0);
        return Vec::new();
    };
    let (found, failed, unknown, repaired) = audit_routes(&tun, &nets, &cancelled, &mut sh);
    if cancelled.load(Ordering::Acquire) {
        return Vec::new();
    }
    crate::capability::record_check("tunnel-routes", nets.len(), failed, unknown, repaired);
    found
}

/// Fake-range addresses held by interfaces other than enhanced mode's own tunnel: another
/// app's TUN often uses 198.18.0.1 too, so a socket bound there is not proof it is Sluice's.
pub fn tunnel_addresses_held_elsewhere(range: Option<IpNet>) -> std::collections::HashSet<IpAddr> {
    let own = own_tunnel();
    let default: IpNet = "198.18.0.0/15".parse().unwrap();
    let mut out = std::collections::HashSet::new();
    unsafe {
        let mut list: *mut libc::ifaddrs = std::ptr::null_mut();
        if libc::getifaddrs(&mut list) != 0 {
            return out;
        }
        let mut cursor = list;
        while !cursor.is_null() {
            let entry = &*cursor;
            cursor = entry.ifa_next;
            if entry.ifa_addr.is_null() || i32::from((*entry.ifa_addr).sa_family) != libc::AF_INET {
                continue;
            }
            let name = std::ffi::CStr::from_ptr(entry.ifa_name).to_string_lossy();
            if own.as_deref() == Some(&*name) {
                continue;
            }
            let sin = &*(entry.ifa_addr as *const libc::sockaddr_in);
            let ip = IpAddr::V4(std::net::Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr)));
            if range.is_some_and(|r| r.contains(&ip)) || default.contains(&ip) {
                out.insert(ip);
            }
        }
        libc::freeifaddrs(list);
    }
    out
}

/// Expected values belong to the guards that installed them, not to the audit.
struct OwnedDns {
    tun: String,
    server: String,
}

/// The system's DNS through Sluice lives on the tunnel's own service, never on a physical
/// one: an interface-bound lookup, which is how
/// macOS checks for a captive portal, keeps using the network's own resolver.
pub const TUNNEL_DNS_KEY: &str = "State:/Network/Service/dev.sluice.Sluice.tunnel/DNS";

/// The fields of [`TUNNEL_DNS_KEY`]: these servers for every name (`""` matches all domains).
#[cfg_attr(not(target_os = "macos"), allow(dead_code))] // published only through macOS's configd
fn tunnel_dns_fields(interface: &str, servers: &[IpAddr]) -> Vec<(&'static str, crate::sysconfig::Field)> {
    use crate::sysconfig::Field;
    vec![
        ("ServerAddresses", Field::List(servers.iter().map(ToString::to_string).collect())),
        ("InterfaceName", Field::Text(interface.to_string())),
        ("SupplementalMatchDomains", Field::List(vec![String::new()])),
    ]
}

/// This process's configd session for the key: its values are temporary, so configd drops
/// them when the session (this process) ends, a crash included.
#[cfg(target_os = "macos")]
static TUNNEL_DNS: parking_lot::Mutex<Option<crate::sysconfig::Publisher>> = parking_lot::Mutex::new(None);

/// Publishes (Some) or removes (None) the tunnel's DNS key here; needs root. Reached only
/// through `privileged::tunnel_dns`, which sends it to netops when the core is not root.
#[cfg(target_os = "macos")]
pub fn tunnel_dns_local(dns: Option<(&str, &[IpAddr])>) -> Result<()> {
    let mut session = TUNNEL_DNS.lock();
    match dns {
        Some((interface, servers)) => {
            if session.is_none() {
                *session = crate::sysconfig::Publisher::open();
            }
            let publisher = session.as_ref().ok_or_else(|| anyhow!("configd is not reachable"))?;
            anyhow::ensure!(publisher.publish(TUNNEL_DNS_KEY, &tunnel_dns_fields(interface, servers)), "configd refused the tunnel's DNS (not root?)");
            Ok(())
        }
        None => {
            let gone = session.as_ref().is_none_or(|p| p.remove(TUNNEL_DNS_KEY));
            *session = None;
            anyhow::ensure!(gone, "the tunnel's DNS is still published");
            Ok(())
        }
    }
}

#[cfg(not(target_os = "macos"))]
pub fn tunnel_dns_local(_dns: Option<(&str, &[IpAddr])>) -> Result<()> {
    Ok(())
}

/// The servers and interface of the published key, as read back from configd.
#[cfg(target_os = "macos")]
fn read_tunnel_dns() -> Result<(Vec<String>, Option<String>)> {
    use crate::sysconfig::Source;
    let store = crate::sysconfig::Store::open().ok_or_else(|| anyhow!("configd is not reachable"))?;
    let dict = store.get(TUNNEL_DNS_KEY);
    Ok((crate::sysconfig::list(dict.as_ref(), "ServerAddresses"), crate::sysconfig::text(dict.as_ref(), "InterfaceName")))
}
/// configd exists only on macOS; the audit counts this as an unreadable moment.
#[cfg(not(target_os = "macos"))]
fn read_tunnel_dns() -> Result<(Vec<String>, Option<String>)> {
    anyhow::bail!("configd is macOS only")
}
static OWNED_DNS: parking_lot::Mutex<Option<OwnedDns>> = parking_lot::Mutex::new(None);
static FORWARDING_AUDIT: parking_lot::Mutex<bool> = parking_lot::Mutex::new(false);

fn audit_value<T: PartialEq>(expected: &T, mut read: impl FnMut() -> Result<T>, mut write: impl FnMut() -> Result<()>) -> (usize, usize, usize) {
    match read() {
        Err(_) => (0, 1, 0),
        Ok(actual) if actual == *expected => (0, 0, 0),
        Ok(_) => {
            let _ = write();
            match read() {
                Ok(actual) if actual == *expected => (0, 0, 1),
                Ok(_) => (1, 0, 0),
                Err(_) => (1, 1, 0),
            }
        }
    }
}

/// Slow maintenance: these are the exact services/keys this runtime took over.
/// Neither an unreadable moment nor a stopped session can generate a mutation.
pub fn reconcile_owned_settings() {
    let _turn = ROUTE_RECLAIM.lock();
    let Some(cancelled) = OWNED_ROUTES.lock().as_ref().map(|o| o.reclaim_cancelled.clone()) else {
        return;
    };
    let dns = OWNED_DNS.lock();
    if let Some(dns) = dns.as_ref() {
        // Only the tunnel's own key; physical services are never read back or written.
        let expected = (vec![dns.server.clone()], Some(dns.tun.clone()));
        let server: IpAddr = dns.server.parse().unwrap_or(IpAddr::V4(std::net::Ipv4Addr::UNSPECIFIED));
        let check = audit_value(
            &expected,
            || {
                if cancelled.load(Ordering::Acquire) {
                    bail!("session stopped");
                }
                read_tunnel_dns()
            },
            || {
                if cancelled.load(Ordering::Acquire) {
                    bail!("session stopped");
                }
                crate::privileged::tunnel_dns(&dns.tun, &[server])
            },
        );
        if cancelled.load(Ordering::Acquire) {
            return;
        }
        crate::capability::record_check("system-dns", 1, check.0, check.1, check.2);
    }
    if cancelled.load(Ordering::Acquire) {
        return;
    }
    let forwarding = FORWARDING_AUDIT.lock();
    if *forwarding {
        let (mut failed, mut unknown, mut repaired) = (0, 0, 0);
        for key in ["net.inet.ip.forwarding", "net.inet6.ip6.forwarding"] {
            let check = audit_value(
                &"1".to_string(),
                || {
                    if cancelled.load(Ordering::Acquire) {
                        bail!("session stopped");
                    }
                    Ok(sh("/usr/sbin/sysctl", &["-n", key])?.trim().to_string())
                },
                || {
                    if cancelled.load(Ordering::Acquire) {
                        bail!("session stopped");
                    }
                    set_forwarding(key, "1")
                },
            );
            failed += check.0;
            unknown += check.1;
            repaired += check.2;
        }
        if !cancelled.load(Ordering::Acquire) {
            crate::capability::record_check("gateway-forwarding", 2, failed, unknown, repaired);
        }
    }
}

/// Gateway mode: IP forwarding on (IPv4 and IPv6) while enhanced mode runs, so devices
/// that use this Mac as their router reach the tunnel. Dropping it puts back what was there.
pub struct ForwardingGuard {
    previous: Vec<(&'static str, String)>,
}

impl ForwardingGuard {
    pub fn enable() -> Result<Self> {
        let previous = enable_forwarding(|key| Ok(sh("/usr/sbin/sysctl", &["-n", key])?.trim().to_string()), &set_forwarding)?;
        log::info!("gateway mode: IP forwarding on");
        crate::capability::set("gateway", "forwarding", "IP forwarding on");
        *FORWARDING_AUDIT.lock() = true;
        Ok(ForwardingGuard { previous })
    }
}

impl Drop for ForwardingGuard {
    fn drop(&mut self) {
        let mut active = FORWARDING_AUDIT.lock();
        *active = false;
        restore_forwarding(&self.previous, &set_forwarding);
        crate::capability::record_check("gateway-forwarding", 0, 0, 0, 0);
        crate::capability::set("gateway", "off", "");
    }
}

fn set_forwarding(key: &str, value: &str) -> Result<()> {
    sh("/usr/sbin/sysctl", &["-w", &format!("{key}={value}")]).map(|_| ())
}

fn restore_forwarding(previous: &[(&str, String)], set: &impl Fn(&str, &str) -> Result<()>) {
    for (key, old) in previous.iter().rev() {
        if old != "1" {
            if let Err(e) = set(key, old) {
                log::warn!("gateway mode: could not restore {key}: {e:#}");
            }
        }
    }
}

fn enable_forwarding(mut read: impl FnMut(&str) -> Result<String>, set: &impl Fn(&str, &str) -> Result<()>) -> Result<Vec<(&'static str, String)>> {
    let mut previous = Vec::new();
    for key in ["net.inet.ip.forwarding", "net.inet6.ip6.forwarding"] {
        let result = (|| {
            let old = read(key)?;
            previous.push((key, old.clone()));
            if old != "1" {
                set(key, "1").with_context(|| format!("turn on {key}"))?;
            }
            Ok(())
        })();
        if let Err(error) = result {
            restore_forwarding(&previous, set);
            return Err(error);
        }
    }
    Ok(previous)
}

impl SystemGuard {
    pub fn apply(tun: &str, fake_cidr: &str, dns_ip: &str, egress: &str, plan: &RoutePlan) -> Result<Self> {
        let mut guard = SystemGuard {
            routes: Vec::new(),
            tun: tun.to_string(),
            reclaim_cancelled: Arc::new(AtomicBool::new(false)),
            dns_backup: Vec::new(),
            dns_journal: None,
            tunnel_dns: false,
            _dns_lock: journal::lock()?,
            scoped_default: None,
            excluded_routes4: Vec::new(),
            forwarding: None,
        };
        // The startup recovery may have run before another core finished. Recheck
        // under our lifetime lock, and never overwrite a failed recovery journal.
        restore_stale_backup_locked();
        if !matches!(journal::read(), Ok(None)) {
            bail!("DNS recovery is incomplete; backup kept");
        }
        check_startup()?;
        let physical = crate::policy::physical_network();
        *PINNED.lock() = Some((egress.to_string(), (physical.interface == egress).then_some(physical.router).flatten()));
        if ensure_scoped_default(egress)? {
            guard.scoped_default = Some(egress.to_string());
        }
        // Two /1 routes beat the default route without replacing it.
        for net in ["0.0.0.0/1", "128.0.0.0/1", fake_cidr].into_iter().chain(plan.included4.iter().map(String::as_str)) {
            check_startup()?;
            sh("route", &["-n", "add", "-net", net, "-interface", tun])?;
            guard.routes.push(net.to_string());
        }
        if !plan.excluded4.is_empty() {
            let gateway = default_gateway().ok_or_else(|| anyhow!("tun-excluded-routes needs an IPv4 default gateway"))?;
            for net in &plan.excluded4 {
                check_startup()?;
                sh("route", &["-n", "add", "-net", net, &gateway])?;
                guard.excluded_routes4.push(net.clone());
            }
        }
        check_startup()?;
        start_ipv6(tun, egress, plan)?;
        check_startup()?;
        // The system's DNS goes through the tunnel's own service; physical services keep
        // theirs, so an interface-bound lookup (a captive portal check) still works.
        let server: IpAddr = dns_ip.parse().context("tunnel DNS address")?;
        crate::privileged::tunnel_dns(tun, &[server]).context("publish the tunnel's DNS")?;
        guard.tunnel_dns = true;
        check_startup()?;
        info!("system routes -> {tun}, DNS -> {dns_ip} through {tun}'s own service");
        *OWNED_DNS.lock() = Some(OwnedDns { tun: tun.to_string(), server: dns_ip.to_string() });
        *OWNED_ROUTES.lock() = Some(OwnedRoutes { tun: tun.to_string(), v4: guard.routes.clone(), reclaim_cancelled: guard.reclaim_cancelled.clone() });
        Ok(guard)
    }
}

impl Drop for SystemGuard {
    fn drop(&mut self) {
        // Cancel before waiting for the audit mutex: otherwise a slow audit's
        // remaining commands could consume the entire shutdown deadline.
        self.reclaim_cancelled.store(true, Ordering::Release);
        let _reclaim = ROUTE_RECLAIM.lock();
        *PINNED.lock() = None;
        *OWNED_ROUTES.lock() = None;
        *OWNED_DNS.lock() = None;
        crate::capability::record_check("system-dns", 0, 0, 0, 0);
        crate::capability::record_check("tunnel-routes", 0, 0, 0, 0);
        self.forwarding = None;
        // DNS must stop pointing at the fake-IP listener before route cleanup,
        // which may exhaust the shutdown deadline on slow network services.
        if let Some(generation) = &self.dns_journal {
            restore_dns(&self.dns_backup, generation);
        }
        if self.tunnel_dns {
            if let Err(e) = crate::privileged::tunnel_dns(&self.tun, &[]) {
                warn!("remove the tunnel's DNS: {e:#}");
            }
        }
        let mut commands: Vec<Vec<String>> = Vec::new();
        for net in &self.routes {
            commands.push(vec!["-n".into(), "delete".into(), "-net".into(), net.clone(), "-interface".into(), self.tun.clone()]);
        }
        for net in &self.excluded_routes4 {
            commands.push(vec!["-n".into(), "delete".into(), "-net".into(), net.clone()]);
        }
        if let Some(iface) = &self.scoped_default {
            commands.push(vec!["-n".into(), "delete".into(), "-ifscope".into(), iface.clone(), "-net".into(), "default".into()]);
        }
        for iface in BOUND_SCOPED.lock().drain(..) {
            commands.push(vec!["-n".into(), "delete".into(), "-ifscope".into(), iface, "-net".into(), "default".into()]);
        }
        if let Some(mut ipv6) = IPV6.lock().take() {
            commands.extend(ipv6.route_deletes());
        }
        crate::capability::set("ipv6", "off", "");
        delete_routes(&commands);
        info!("system routes and DNS restored");
    }
}

#[cfg(test)]
mod tests;
