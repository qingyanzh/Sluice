//! macOS system network changes for TUN mode: routes and DNS, undone on drop.

use std::net::{IpAddr, SocketAddr};
use std::num::NonZeroU32;
use std::process::Command;

use anyhow::{anyhow, bail, Context, Result};
use ipnet::IpNet;
use log::{info, warn};

static STOPPING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

pub fn request_shutdown() {
    STOPPING.store(true, std::sync::atomic::Ordering::Relaxed);
}

fn check_startup() -> Result<()> {
    if STOPPING.load(std::sync::atomic::Ordering::Relaxed) { bail!("shutdown during TUN setup"); }
    Ok(())
}

/// Survives a crash so the next start can put the user's DNS settings back.
const DNS_BACKUP: &str = "/var/tmp/sluice-dns-backup";

const DNS_JOURNAL_LIMIT: u64 = 1024 * 1024;

fn validate_dns_file(file: &std::fs::File) -> Result<()> {
    use std::os::unix::fs::MetadataExt;
    let metadata = file.metadata()?;
    anyhow::ensure!(metadata.is_file() && metadata.uid() == unsafe { libc::geteuid() }
        && metadata.mode() & 0o022 == 0 && metadata.nlink() == 1, "unsafe DNS journal ownership, permissions or file type");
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
    let mut file = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC).open(&temporary)?;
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
    let file = std::fs::OpenOptions::new().read(true).write(true).create(true).truncate(false)
        .mode(0o600).custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK).open(path)?;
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
pub struct DnsJournal { path: String }

impl DnsJournal {
    pub fn system() -> Self { DnsJournal { path: DNS_BACKUP.to_string() } }
    pub fn at(path: impl Into<String>) -> Self { DnsJournal { path: path.into() } }
    pub(crate) fn lock(&self) -> Result<std::fs::File> { dns_journal_lock(&format!("{}.lock", self.path)) }
    pub(crate) fn read(&self) -> Result<Option<String>> { read_dns_journal(&self.path) }
    pub(crate) fn write(&self, text: &str) -> Result<()> { write_dns_journal(&self.path, text) }
    /// Removes the journal if it is still `generation`; whether it is gone.
    pub(crate) fn clear(&self, generation: &str) -> bool {
        if !owns_dns_journal(&self.path, generation) { return false; }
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
        if privileged::remote() { privileged::journal(JournalOp::Lock)?; return Ok(None); }
        DnsJournal::system().lock().map(Some)
    }

    pub(super) fn read() -> Result<Option<String>> {
        if privileged::remote() { return Ok(serde_json::from_str(&privileged::journal(JournalOp::Read)?)?); }
        DnsJournal::system().read()
    }

    pub(super) fn write(text: &str) -> Result<()> {
        if privileged::remote() { return privileged::journal(JournalOp::Write { text: text.to_string() }).map(|_| ()); }
        DnsJournal::system().write(text)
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
        std::thread::spawn(move || { let mut data = Vec::new(); pipe.read_to_end(&mut data)?; Ok(data) })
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
    out.lines()
        .filter(|l| l.contains("(Connected)"))
        .map(|l| l.split('"').nth(1).unwrap_or(l.trim()).to_string())
        .collect()
}

/// The interface Sluice's own connections leave by: the physical one under any VPN
/// (see `policy::physical_network`), else whatever holds the default route.
pub fn default_interface() -> Result<String> {
    let physical = crate::policy::physical_network().interface;
    if !physical.is_empty() { return Ok(physical); }
    let out = sh("route", &["-n", "get", "default"])?;
    out.lines()
        .find_map(|l| l.trim().strip_prefix("interface:").map(|s| s.trim().to_string()))
        .ok_or_else(|| anyhow::Error::new(crate::problem::Cause::new(crate::problem::Code::NetworkNotReady, "no default route; are you online?")))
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
        if !exclude(ip) && !ip.is_loopback() && !servers.contains(&addr) { servers.push(addr); }
    }
    if !servers.is_empty() { return servers; }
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

fn network_services() -> Result<Vec<String>> {
    Ok(sh("networksetup", &["-listallnetworkservices"])?
        .lines()
        .skip(1)
        .filter(|l| !l.starts_with('*') && !l.trim().is_empty())
        .map(String::from)
        .collect())
}

/// The service's manual DNS servers; empty means automatic ("There aren't any DNS Servers
/// set"). A failed or timed-out read is an error, never "automatic": restoring that backup
/// would erase the user's manual servers.
fn get_dns(service: &str) -> Result<Vec<String>> {
    let out = sh("networksetup", &["-getdnsservers", service]).with_context(|| format!("read DNS servers of {service:?}"))?;
    Ok(out.lines().filter(|l| l.parse::<IpAddr>().is_ok()).map(String::from).collect())
}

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
    if !journal::owns(generation) { return; }
    // Restore services together before the shutdown watchdog can terminate us.
    // Each command is bounded to 2 s; one retry stays within the 8 s exit budget.
    if restore_dns_services(backup, &set_dns, std::time::Duration::from_millis(300)) {
        journal::clear(generation);
    }
}

fn restore_dns_services(
    backup: &[(String, Vec<String>)],
    set: &(impl Fn(&str, &[String]) -> Result<()> + Sync),
    retry_delay: std::time::Duration,
) -> bool {
    std::thread::scope(|scope| {
        let workers: Vec<_> = backup.iter().map(|(service, servers)| scope.spawn(move || {
            let mut result = set(service, servers);
            if result.is_err() {
                std::thread::sleep(retry_delay);
                result = set(service, servers);
            }
            if let Err(error) = result {
                warn!("restore DNS for {service}: {error:#}; backup kept in {DNS_BACKUP}");
                crate::problem::set("restore", Some(crate::problem::Problem::new(crate::problem::Code::NetworkRestoreFailed).about("interface", service.as_str()).raw(format!("{error:#}"))));
                false
            } else { true }
        })).collect();
        let mut all_ok = true;
        for worker in workers {
            if !worker.join().unwrap_or(false) { all_ok = false; }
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
    dns_backup: Vec<(String, Vec<String>)>,
    dns_journal: Option<String>,
    /// `None` when netops holds it for this core.
    _dns_lock: Option<std::fs::File>,
    /// Interface we added an interface-scoped default route for, to remove on exit.
    scoped_default: Option<String>,
    /// IPv6 counterparts, set when the machine has IPv6 and we capture it too.
    routes6: Vec<String>,
    scoped_default6: Option<String>,
    excluded_routes4: Vec<String>,
    excluded_routes6: Vec<String>,
    /// IPv6 held back while the network has none (`hold_ipv6`): blackhole routes, removed on exit.
    held6: Vec<String>,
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
    /// Route IPv6 into the tunnel even when this network has no IPv6 yet
    /// (`[Egress Guard] block-ipv6-bypass`), so IPv6 that appears later is captured too.
    pub capture_ipv6: bool,
}

impl RoutePlan {
    pub fn new(fake_cidr: &str, included: &[String], excluded: &[String]) -> Result<Self> {
        let fake: IpNet = fake_cidr.parse().context("invalid fake-ip-range")?;
        if !fake.addr().is_ipv4() { bail!("fake-ip-range must be IPv4"); }
        if !(8..=24).contains(&fake.prefix_len()) { bail!("fake-ip-range prefix must be between /8 and /24"); }
        let mut plan = Self::default();
        let mut seen = std::collections::HashMap::new();
        for (kind, routes) in [("tun-included-routes", included), ("tun-excluded-routes", excluded)] {
            for value in routes {
                let net: IpNet = value.parse().with_context(|| format!("{kind}: invalid CIDR {value:?}"))?;
                if net.prefix_len() <= 1 { bail!("{kind}: {value} must be more specific than /1"); }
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

fn default_gateway6() -> Option<String> {
    let out = sh("route", &["-n", "get", "-inet6", "default"]).ok()?;
    gateway6_of(&out)
}

/// The IPv6 gateway in `route get -inet6 default` output. A blackhole or reject route answering
/// for "default" (IPv6 held back by Sluice, or by another program) is no gateway: without this,
/// a held-back network read as one with IPv6 via `::1`.
fn gateway6_of(out: &str) -> Option<String> {
    let flags = out.lines().find_map(|l| l.trim().strip_prefix("flags:")).unwrap_or("");
    if flags.contains("BLACKHOLE") || flags.contains("REJECT") { return None; }
    out.lines().find_map(|l| l.trim().strip_prefix("gateway:").map(|s| s.trim().to_string()))
}

#[derive(Debug, PartialEq, Eq)]
enum ScopedRouteChange { Unchanged, Added, Repaired }

/// Compare the real route table with the physical snapshot, rather than merely
/// checking presence. Updating an existing route does not transfer its ownership.
fn ensure_scoped_default6(iface: &str, gw: &str) -> Result<ScopedRouteChange> {
    scoped_default6(iface, gw, sh)
}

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
    if added.iter().any(|i| i == iface) { return Ok(()); }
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
/// IPv6 is routed into the tunnel.
static CAPTURES_IPV6: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
/// IPv6 is held back with blackhole routes because the network had none when enhanced mode
/// started; once it has, enhanced mode restarts to capture it.
static HOLDS_IPV6: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
/// The two halves of the IPv6 space, held back while the network has no IPv6.
pub const HELD_IPV6: [&str; 2] = ["::/1", "8000::/1"];
/// An IPv6 default route scoped to the egress interface added after startup (IPv6 arrived on a
/// network that had none), removed with the other routes.
static LATE_SCOPED6: parking_lot::Mutex<Option<String>> = parking_lot::Mutex::new(None);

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
    if current_iface.is_empty() { return NetworkVerdict::Unchanged; }
    if current_iface != pinned.0 { return NetworkVerdict::Restart; }
    let moved = matches!((pinned.1, current_router), (Some(a), Some(b)) if a != b);
    if moved || !scoped_present { NetworkVerdict::Repaired } else { NetworkVerdict::Unchanged }
}

/// Checks the network enhanced mode pinned against the current one, and re-points the scoped
/// default route at the new gateway when only the gateway moved. None outside enhanced mode.
/// The fake-IP range (network, mask) while Sluice's own DNS upstream follows the network's
/// DHCP-provided servers. Set only when, at startup, the system's servers were exactly those
/// (no `dns-server`, no manual DNS, no VPN-pushed DNS): a manual choice is never replaced.
static FOLLOWED_DNS: parking_lot::Mutex<Option<(u32, u32)>> = parking_lot::Mutex::new(None);

/// The DNS servers `ipconfig getpacket` shows for the interface's DHCP lease, in order.
pub(crate) fn parse_dhcp_dns(packet: &str) -> Vec<IpAddr> {
    packet.lines().find_map(|line| {
        let (key, value) = line.split_once(':')?;
        (key.trim_start().starts_with("domain_name_server")).then(|| {
            value.trim().trim_start_matches('{').trim_end_matches('}').split(',')
                .filter_map(|ip| ip.trim().parse().ok()).collect()
        })
    }).unwrap_or_default()
}

/// The interface's DHCP DNS servers (port 53). Readable while Sluice has replaced the
/// system's DNS with its own fake DNS, which hides them from the dynamic store.
pub fn dhcp_dns(iface: &str) -> Vec<SocketAddr> {
    sh("ipconfig", &["getpacket", iface]).map(|t| parse_dhcp_dns(&t)).unwrap_or_default()
        .into_iter().filter(|ip| !ip.is_loopback()).map(|ip| SocketAddr::new(ip, 53)).collect()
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
    if follows { info!("upstream DNS follows the DHCP servers of {iface}"); }
    crate::capability::set("dns-upstream", if follows { "follows-dhcp" } else { "fixed" },
        format!("{iface}: {}", upstream.iter().map(|a| a.ip().to_string()).collect::<Vec<_>>().join(", ")));
}

/// The servers to use after a same-interface change: the dynamic store's (when it is not our
/// fake DNS), else the new DHCP lease's. None keeps the current ones.
pub(crate) fn followed_dns(store: &[IpAddr], dhcp: &[SocketAddr], fake: (u32, u32)) -> Option<Vec<SocketAddr>> {
    let ours = |ip: &IpAddr| matches!(ip, IpAddr::V4(v4) if u32::from(*v4) & fake.1 == fake.0);
    let mut servers: Vec<SocketAddr> = Vec::new();
    for ip in store.iter().filter(|ip| !ours(ip) && !ip.is_loopback()) {
        let addr = SocketAddr::new(*ip, 53);
        if !servers.contains(&addr) { servers.push(addr); }
    }
    if servers.is_empty() { servers = dhcp.to_vec(); }
    (!servers.is_empty()).then_some(servers)
}

fn refresh_followed_dns(iface: &str, store: &[IpAddr]) {
    let Some(fake) = *FOLLOWED_DNS.lock() else { return };
    let Some(servers) = followed_dns(store, &dhcp_dns(iface), fake) else { return };
    if servers != crate::util::egress_dns() {
        info!("network changed on {iface}: upstream DNS now {servers:?}");
        crate::capability::set("dns-upstream", "follows-dhcp", format!("{iface}: {}", servers.iter().map(|a| a.ip().to_string()).collect::<Vec<_>>().join(", ")));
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
    let mut verdict = ipv4_verdict;
    // IPv6 was held back because the network had none: now that it has, enhanced mode starts
    // again and captures it into the tunnel.
    if HOLDS_IPV6.load(std::sync::atomic::Ordering::Acquire) && physical.router6.is_some() {
        info!("the network now has IPv6; restarting enhanced mode to capture it");
        return Some(NetworkVerdict::Restart);
    }
    // IPv6 was captured before this network had any: once it does, Sluice's own IPv6 (DIRECT to
    // an IPv6 address) needs the egress interface's scoped default, as at startup.
    if CAPTURES_IPV6.load(std::sync::atomic::Ordering::Acquire) && physical.interface == iface {
        if let Some(gw6) = physical.router6.as_ref() {
            match ensure_scoped_default6(&iface, gw6) {
                Ok(ScopedRouteChange::Added) => {
                    *LATE_SCOPED6.lock() = Some(iface.clone());
                    verdict = NetworkVerdict::Repaired;
                }
                Ok(ScopedRouteChange::Repaired) => verdict = NetworkVerdict::Repaired,
                Ok(ScopedRouteChange::Unchanged) => {},
                Err(error) => { warn!("could not repair the IPv6 scoped default route: {error:#}"); return Some(NetworkVerdict::Restart); }
            }
        }
    }
    // Same interface: the new network's DNS (K04-05). Another interface restarts enhanced mode,
    // which picks its upstream afresh.
    if physical.interface == iface && ipv4_verdict != NetworkVerdict::Restart { refresh_followed_dns(&iface, &physical.dns); }
    if ipv4_verdict == NetworkVerdict::Repaired {
        if present { let _ = sh("route", &["-n", "delete", "-ifscope", &iface, "-net", "default"]); }
        match ensure_scoped_default(&iface) {
            Ok(_) => {
                info!("network changed on {iface}: scoped default route now via {}", physical.router.map_or("the interface".to_string(), |r| r.to_string()));
                *PINNED.lock() = Some((iface, physical.router));
            }
            Err(e) => { warn!("could not re-point the scoped default route: {e:#}"); return Some(NetworkVerdict::Restart); }
        }
    }
    Some(verdict)
}

/// The tunnel routes enhanced mode installed, while it runs.
struct OwnedRoutes { tun: String, v4: Vec<String>, v6: Vec<String> }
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

fn route_interface(probe: IpAddr) -> Option<String> {
    let family = if probe.is_ipv4() { "-inet" } else { "-inet6" };
    let out = sh("route", &["-n", "get", family, &probe.to_string()]).ok()?;
    parse_route_interface(&out)
}

fn parse_route_interface(out: &str) -> Option<String> {
    out.lines().find_map(|l| l.trim().strip_prefix("interface:").map(|s| s.trim().to_string()))
}

/// Puts enhanced mode's tunnel routes back where another program moved them (another VPN
/// adding the same /1 routes over Sluice's), and lists what it found. Nothing outside
/// enhanced mode. The kill switch keeps traffic in meanwhile; this keeps Sluice working.
pub fn reclaim_routes() -> Vec<RouteTakeover> {
    static ONE_AT_A_TIME: parking_lot::Mutex<()> = parking_lot::Mutex::new(());
    let _turn = ONE_AT_A_TIME.lock();
    let Some((tun, nets)) = OWNED_ROUTES.lock().as_ref()
        .map(|o| (o.tun.clone(), o.v4.iter().map(|n| (n.clone(), false)).chain(o.v6.iter().map(|n| (n.clone(), true))).collect::<Vec<_>>())) else { return Vec::new() };
    let mut found = Vec::new();
    for (net, v6) in nets {
        let Some(probe) = route_probe(&net) else { continue };
        let Some(interface) = route_interface(probe) else { continue };
        if interface == tun { continue; }
        let family = if v6 { "-inet6" } else { "-inet" };
        if sh("route", &["-n", "change", family, "-net", &net, "-interface", &tun]).is_err() {
            let _ = sh("route", &["-n", "add", family, "-net", &net, "-interface", &tun]);
        }
        let restored = route_interface(probe).as_deref() == Some(tun.as_str());
        if restored { warn!("{interface} had taken enhanced mode's route {net}; pointed it back at {tun}"); }
        else { warn!("{interface} holds a route more specific than enhanced mode's {net}; traffic there does not reach {tun}"); }
        found.push(RouteTakeover { net, interface, restored });
    }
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
        if libc::getifaddrs(&mut list) != 0 { return out; }
        let mut cursor = list;
        while !cursor.is_null() {
            let entry = &*cursor;
            cursor = entry.ifa_next;
            if entry.ifa_addr.is_null() || i32::from((*entry.ifa_addr).sa_family) != libc::AF_INET { continue; }
            let name = std::ffi::CStr::from_ptr(entry.ifa_name).to_string_lossy();
            if own.as_deref() == Some(&*name) { continue; }
            let sin = &*(entry.ifa_addr as *const libc::sockaddr_in);
            let ip = IpAddr::V4(std::net::Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr)));
            if range.is_some_and(|r| r.contains(&ip)) || default.contains(&ip) { out.insert(ip); }
        }
        libc::freeifaddrs(list);
    }
    out
}

/// Gateway mode: IP forwarding on (IPv4 and IPv6) while enhanced mode runs, so devices
/// that use this Mac as their router reach the tunnel. Dropping it puts back what was there.
pub struct ForwardingGuard {
    previous: Vec<(&'static str, String)>,
}

impl ForwardingGuard {
    pub fn enable() -> Result<Self> {
        let previous = enable_forwarding(
            |key| Ok(sh("/usr/sbin/sysctl", &["-n", key])?.trim().to_string()),
            &set_forwarding,
        )?;
        log::info!("gateway mode: IP forwarding on");
        crate::capability::set("gateway", "forwarding", "IP forwarding on");
        Ok(ForwardingGuard { previous })
    }
}

impl Drop for ForwardingGuard {
    fn drop(&mut self) {
        restore_forwarding(&self.previous, &set_forwarding);
        crate::capability::set("gateway", "off", "");
    }
}

fn set_forwarding(key: &str, value: &str) -> Result<()> {
    sh("/usr/sbin/sysctl", &["-w", &format!("{key}={value}")]).map(|_| ())
}

fn restore_forwarding(previous: &[(&str, String)], set: &impl Fn(&str, &str) -> Result<()>) {
    for (key, old) in previous.iter().rev() {
        if old != "1" {
            if let Err(e) = set(key, old) { log::warn!("gateway mode: could not restore {key}: {e:#}"); }
        }
    }
}

fn enable_forwarding(mut read: impl FnMut(&str) -> Result<String>, set: &impl Fn(&str, &str) -> Result<()>) -> Result<Vec<(&'static str, String)>> {
    let mut previous = Vec::new();
    for key in ["net.inet.ip.forwarding", "net.inet6.ip6.forwarding"] {
        let result = (|| {
            let old = read(key)?;
            previous.push((key, old.clone()));
            if old != "1" { set(key, "1").with_context(|| format!("turn on {key}"))?; }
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
            dns_backup: Vec::new(),
            dns_journal: None,
            _dns_lock: journal::lock()?,
            scoped_default: None,
            routes6: Vec::new(),
            scoped_default6: None,
            excluded_routes4: Vec::new(),
            excluded_routes6: Vec::new(),
            held6: Vec::new(),
            forwarding: None,
        };
        // The startup recovery may have run before another core finished. Recheck
        // under our lifetime lock, and never overwrite a failed recovery journal.
        restore_stale_backup_locked();
        if !matches!(journal::read(), Ok(None)) { bail!("DNS recovery is incomplete; backup kept"); }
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
        // IPv6 only if the machine has it; otherwise there's nothing to leak.
        check_startup()?;
        match default_gateway6() {
            Some(gw6) => {
                sh("ifconfig", &[tun, "inet6", TUN_ADDR6, "prefixlen", "64"])?;
                let physical = crate::policy::physical_network();
                let egress_gw6 = if physical.interface == egress { physical.router6.unwrap_or_else(|| gw6.clone()) } else { gw6.clone() };
                if ensure_scoped_default6(egress, &egress_gw6)? == ScopedRouteChange::Added {
                    guard.scoped_default6 = Some(egress.to_string());
                }
                for net in ["::/1", "8000::/1"].into_iter().chain(plan.included6.iter().map(String::as_str)) {
                    check_startup()?;
                    sh("route", &["-n", "add", "-inet6", "-net", net, "-interface", tun])?;
                    guard.routes6.push(net.to_string());
                }
                for net in &plan.excluded6 {
                    check_startup()?;
                    sh("route", &["-n", "add", "-inet6", "-net", net, &gw6])?;
                    guard.excluded_routes6.push(net.clone());
                }
                CAPTURES_IPV6.store(true, std::sync::atomic::Ordering::Release);
                info!("IPv6 captured too (default via {gw6})");
            }
            None if !plan.included6.is_empty() || !plan.excluded6.is_empty() => {
                bail!("IPv6 TUN routes require an IPv6 default gateway");
            }
            None if plan.capture_ipv6 => {
                // No IPv6 here yet. It is held back with blackhole routes on the tunnel rather
                // than routed into it: routed in, the tunnel needed an IPv6 address of its own
                // (macOS then counts the Mac as having IPv6) and could only refuse each
                // connection (ECONNREFUSED), which apps read as "that server refused" and retry
                // the next IPv6 address (WeChat cycled through ~20 image servers that way). A
                // blackhole answers as a network without IPv6 does, "no route to host" at once,
                // so apps fall back to IPv4 straight away. It is more specific than any default
                // route, so IPv6 that arrives later (a router advertisement after wake) still
                // cannot leave around the tunnel until `refresh_pinned` restarts enhanced mode to
                // capture it. Bound to the tunnel, the routes go with it even when the core and
                // netops are killed. The tunnel gets only a link-local address, which needs no
                // network and makes no one think the Mac has IPv6. Measured in the test VM: no
                // IPv6, EHOSTUNREACH in 0 ms; into the tunnel, ECONNREFUSED; held, EHOSTUNREACH
                // in 0 ms for TCP and UDP, getaddrinfo still IPv4 only, routes gone after kill -9.
                sh("ifconfig", &[tun, "inet6", TUN_LINK6, "prefixlen", "64"])?;
                for net in HELD_IPV6 {
                    check_startup()?;
                    sh("route", &["-n", "add", "-inet6", "-net", net, "-interface", tun, "-blackhole"])?;
                    guard.held6.push(net.to_string());
                }
                HOLDS_IPV6.store(true, std::sync::atomic::Ordering::Release);
                info!("no IPv6 default route; IPv6 is held back until the network has it (block-ipv6-bypass)");
            }
            None => info!("no IPv6 default route; capturing IPv4 only"),
        }
        check_startup()?;
        let services = network_services()?;
        guard.dns_backup = services.iter().map(|s| Ok((s.clone(), get_dns(s)?))).collect::<Result<_>>()?;
        let text: String = guard.dns_backup.iter().map(|(s, d)| format!("{s}\t{}\n", d.join("\t"))).collect();
        journal::write(&text).context("write DNS backup")?;
        guard.dns_journal = Some(text);
        for s in &services {
            check_startup()?;
            set_dns(s, &[dns_ip.to_string()])?;
        }
        check_startup()?;
        info!("system routes -> {tun}, DNS -> {dns_ip} on {} network services", services.len());
        *OWNED_ROUTES.lock() = Some(OwnedRoutes { tun: tun.to_string(), v4: guard.routes.clone(), v6: guard.routes6.clone() });
        Ok(guard)
    }
}

impl Drop for SystemGuard {
    fn drop(&mut self) {
        *PINNED.lock() = None;
        *OWNED_ROUTES.lock() = None;
        self.forwarding = None;
        // DNS must stop pointing at the fake-IP listener before route cleanup,
        // which may exhaust the shutdown deadline on slow network services.
        if let Some(generation) = &self.dns_journal { restore_dns(&self.dns_backup, generation); }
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
        for net in &self.routes6 {
            commands.push(vec!["-n".into(), "delete".into(), "-inet6".into(), "-net".into(), net.clone(), "-interface".into(), self.tun.clone()]);
        }
        for net in &self.excluded_routes6 {
            commands.push(vec!["-n".into(), "delete".into(), "-inet6".into(), "-net".into(), net.clone()]);
        }
        if let Some(iface) = &self.scoped_default6 {
            commands.push(vec!["-n".into(), "delete".into(), "-inet6".into(), "-ifscope".into(), iface.clone(), "-net".into(), "default".into()]);
        }
        if let Some(iface) = LATE_SCOPED6.lock().take() {
            commands.push(vec!["-n".into(), "delete".into(), "-inet6".into(), "-ifscope".into(), iface, "-net".into(), "default".into()]);
        }
        for net in &self.held6 {
            commands.push(vec!["-n".into(), "delete".into(), "-inet6".into(), "-net".into(), net.clone(), "-interface".into(), self.tun.clone()]);
        }
        CAPTURES_IPV6.store(false, std::sync::atomic::Ordering::Release);
        HOLDS_IPV6.store(false, std::sync::atomic::Ordering::Release);
        delete_routes(&commands);
        info!("system routes and DNS restored");
    }
}

#[cfg(test)]
mod tests {
    use std::net::{IpAddr, SocketAddr};

    #[test]
    fn same_interface_change_follows_the_new_dhcp_dns_but_never_our_fake_dns() {
        let packet = "op = BOOTREPLY\nyiaddr = 10.0.0.9\ndomain_name_server (ip_mult): {172.28.103.10, 172.28.103.11}\nend (none):\n";
        let ips: Vec<IpAddr> = vec!["172.28.103.10".parse().unwrap(), "172.28.103.11".parse().unwrap()];
        assert_eq!(super::parse_dhcp_dns(packet), ips);
        assert!(super::parse_dhcp_dns("yiaddr = 10.0.0.9\n").is_empty());
        let addrs = |list: &[&str]| list.iter().map(|ip| SocketAddr::new(ip.parse().unwrap(), 53)).collect::<Vec<_>>();
        // Startup: follow only when the system's servers were exactly the lease's.
        assert!(super::same_servers(&addrs(&["172.28.103.11", "172.28.103.10"]), &addrs(&["172.28.103.10", "172.28.103.11"])));
        assert!(!super::same_servers(&addrs(&["1.1.1.1"]), &addrs(&["172.28.103.10"])), "a manual server is kept");
        assert!(!super::same_servers(&[], &[]));
        let fake = (u32::from(std::net::Ipv4Addr::new(198, 18, 0, 0)), u32::MAX << 17);
        // The store shows our fake DNS (Sluice owns system DNS): the new lease's servers.
        let store: Vec<IpAddr> = vec!["198.18.0.2".parse().unwrap()];
        assert_eq!(super::followed_dns(&store, &addrs(&["192.168.1.1"]), fake), Some(addrs(&["192.168.1.1"])));
        // The store shows real servers: those, without duplicates or our own.
        let store: Vec<IpAddr> = vec!["10.1.1.1".parse().unwrap(), "198.19.0.2".parse().unwrap(), "10.1.1.1".parse().unwrap()];
        assert_eq!(super::followed_dns(&store, &addrs(&["192.168.1.1"]), fake), Some(addrs(&["10.1.1.1"])));
        // Nothing readable yet (the lease is still coming): keep the current servers.
        assert_eq!(super::followed_dns(&["198.18.0.2".parse().unwrap()], &[], fake), None);
    }

    #[test]
    fn a_held_back_ipv6_default_is_no_gateway() {
        let held = "   route to: default\ndestination: ::\n       mask: 8000::\n  interface: utun4\n      flags: <UP,DONE,STATIC,BLACKHOLE,PRCLONING,GLOBAL>\n";
        assert_eq!(gateway6_of(held), None);
        let real = "   route to: default\ndestination: default\n    gateway: fe80::1%en0\n  interface: en0\n      flags: <UP,GATEWAY,DONE,STATIC,PRCLONING,GLOBAL>\n";
        assert_eq!(gateway6_of(real).as_deref(), Some("fe80::1%en0"));
    }

    #[test]
    fn ipv6_refresh_repairs_stale_gateways_without_claiming_existing_routes() {
        let table = "Destination Gateway Flags Netif\ndefault fe80::a%en0 UGcIg en0\ndefault fe80::b%en1 UGcIg en1\n";
        let mut calls = Vec::new();
        let result = scoped_default6("en0", "fe80::b%en0", |program, args| {
            calls.push((program.to_string(), args.iter().map(|s| s.to_string()).collect::<Vec<_>>()));
            Ok(if program == "netstat" { table.to_string() } else { String::new() })
        }).unwrap();
        assert_eq!(result, ScopedRouteChange::Repaired, "an existing route stays owned by its original creator");
        assert_eq!(calls[1].0, "route");
        assert_eq!(calls[1].1, ["-n", "change", "-inet6", "-ifscope", "en0", "-net", "default", "fe80::b%en0"]);
        assert_eq!(scoped_default6("en0", "fe80::a", |program, _| {
            assert_eq!(program, "netstat", "a correct gateway needs no mutation");
            Ok(table.into())
        }).unwrap(), ScopedRouteChange::Unchanged);
        let mut verbs = Vec::new();
        assert_eq!(scoped_default6("en2", "fe80::c", |program, args| {
            if program == "route" { verbs.push(args[1].to_string()); }
            Ok(table.into())
        }).unwrap(), ScopedRouteChange::Added, "only newly added routes require later deletion");
        assert_eq!(verbs, ["add"]);
        assert!(scoped_default6("en0", "fe80::b", |program, _| {
            if program == "route" { bail!("injected route failure"); }
            Ok(table.into())
        }).is_err());
    }


    #[test]
    fn a_partial_gateway_setup_restores_forwarding_without_touching_the_system() {
        for fail_read in [true, false] {
            let state = std::cell::RefCell::new(std::collections::HashMap::from([
                ("net.inet.ip.forwarding".to_string(), "0".to_string()),
                ("net.inet6.ip6.forwarding".to_string(), "0".to_string()),
            ]));
            let result = super::enable_forwarding(|key| {
                if fail_read && key.contains("inet6") { anyhow::bail!("read failed"); }
                Ok(state.borrow()[key].clone())
            }, &|key, value| {
                if !fail_read && key.contains("inet6") && value == "1" { anyhow::bail!("write failed"); }
                state.borrow_mut().insert(key.to_string(), value.to_string());
                Ok(())
            });
            assert!(result.is_err());
            assert!(state.borrow().values().all(|value| value == "0"));
        }
    }

    #[test]
    fn system_dns_output_preserves_ipv6_and_fake_ranges_are_safe_for_every_entry_point() {
        assert_eq!(super::nameserver_address("  nameserver[0] : 2001:4860:4860::8888"), Some("2001:4860:4860::8888".parse().unwrap()));
        assert_eq!(super::nameserver_address("nameserver[1] : 1.1.1.1"), Some("1.1.1.1".parse().unwrap()));
        for range in ["0.0.0.0/0", "198.18.0.0/31", "198.18.0.1/32"] {
            assert!(super::RoutePlan::new(range, &[], &[]).is_err());
        }
        assert!(super::RoutePlan::new("198.18.0.0/15", &[], &[]).is_ok());
    }

    #[test]
    fn dns_journal_lock_excludes_live_owner_and_checks_generation() {
        let dir = std::env::temp_dir().join(format!("sluice-dns-lock-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("backup");
        let lock_path = dir.join("backup.lock");
        let lock_path = lock_path.to_str().unwrap();
        let owner = dns_journal_lock(lock_path).unwrap();
        assert!(dns_journal_lock(lock_path).is_err(), "recovery must not enter while a core owns tunnel DNS");
        std::fs::write(&path, "old generation").unwrap();
        assert!(owns_dns_journal(path.to_str().unwrap(), "old generation"));
        std::fs::write(&path, "replacement generation").unwrap();
        assert!(!owns_dns_journal(path.to_str().unwrap(), "old generation"));
        drop(owner);
        assert!(std::path::Path::new(lock_path).exists(), "the lock inode is permanent");
        let next = dns_journal_lock(lock_path).unwrap();
        drop(next);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn dns_journal_rejects_links_writable_files_and_oversized_input_without_clobbering() {
        use std::os::unix::fs::{symlink, PermissionsExt};
        let dir = std::env::temp_dir().join(format!("sluice-dns-security-{:032x}", rand::random::<u128>()));
        std::fs::create_dir(&dir).unwrap();
        let backup = dir.join("backup");
        let target = dir.join("target");
        std::fs::write(&target, "keep me").unwrap();
        symlink(&target, &backup).unwrap();
        let path = backup.to_str().unwrap();
        assert!(read_dns_journal(path).is_err());
        assert!(dns_journal_lock(path).is_err());
        assert!(write_dns_journal(path, "new").is_err());
        assert_eq!(std::fs::read_to_string(&target).unwrap(), "keep me");
        std::fs::remove_file(&backup).unwrap();
        write_dns_journal(path, "Wi-Fi\t192.0.2.53\n").unwrap();
        assert_eq!(read_dns_journal(path).unwrap().unwrap(), "Wi-Fi\t192.0.2.53\n");
        assert!(write_dns_journal(path, "replacement").is_err());
        std::fs::set_permissions(&backup, std::fs::Permissions::from_mode(0o666)).unwrap();
        assert!(read_dns_journal(path).is_err());
        assert!(dns_journal_lock(path).is_err());
        std::fs::set_permissions(&backup, std::fs::Permissions::from_mode(0o600)).unwrap();
        std::fs::hard_link(&backup, dir.join("alias")).unwrap();
        assert!(read_dns_journal(path).is_err());
        std::fs::remove_file(dir.join("alias")).unwrap();
        std::fs::OpenOptions::new().write(true).open(&backup).unwrap().set_len(DNS_JOURNAL_LIMIT + 1).unwrap();
        assert!(read_dns_journal(path).is_err());
        std::fs::remove_file(&backup).unwrap();
        let fifo = std::ffi::CString::new(path).unwrap();
        assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o600) }, 0);
        assert!(read_dns_journal(path).is_err());
        assert!(dns_journal_lock(path).is_err());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_network_change_restarts_enhanced_mode_only_on_another_interface() {
        let ip = |s: &str| Some(s.parse::<std::net::IpAddr>().unwrap());
        let pinned = ("en0", ip("192.168.1.1"));
        assert_eq!(network_verdict(pinned, ("en0", ip("192.168.1.1")), true), NetworkVerdict::Unchanged);
        assert_eq!(network_verdict(pinned, ("en0", ip("10.0.0.1")), true), NetworkVerdict::Repaired, "another Wi-Fi on the same card");
        assert_eq!(network_verdict(pinned, ("en0", ip("192.168.1.1")), false), NetworkVerdict::Repaired, "the route was dropped");
        assert_eq!(network_verdict(pinned, ("en5", ip("192.168.1.1")), true), NetworkVerdict::Restart, "Ethernet took over");
        assert_eq!(network_verdict(pinned, ("", None), false), NetworkVerdict::Unchanged, "no network yet: wait for it");
        assert_eq!(network_verdict(("en0", None), ("en0", ip("10.0.0.1")), true), NetworkVerdict::Unchanged);
    }

    use super::*;

    #[test]
    fn tunnel_routes_are_probed_inside_and_read_back_from_route_get() {
        assert_eq!(route_probe("0.0.0.0/1"), Some("64.0.0.1".parse().unwrap()));
        assert_eq!(route_probe("128.0.0.0/1"), Some("192.0.0.1".parse().unwrap()));
        assert_eq!(route_probe("198.18.0.0/15"), Some("198.19.0.1".parse().unwrap()));
        assert_eq!(route_probe("::/1"), Some("4000::1".parse().unwrap()));
        assert_eq!(route_probe("8000::/1"), Some("c000::1".parse().unwrap()));
        assert_eq!(route_probe("203.0.113.7/32"), Some("203.0.113.7".parse().unwrap()));
        assert_eq!(route_probe("bad"), None);
        let out = "   route to: 64.0.0.1\ndestination: 0.0.0.0\n       mask: 128.0.0.0\n  interface: utun6\n      flags: <UP,DONE,STATIC>\n";
        assert_eq!(parse_route_interface(out).as_deref(), Some("utun6"));
        assert_eq!(parse_route_interface("route: writing to routing socket: not in table"), None);
        assert!(reclaim_routes().is_empty(), "nothing to take back outside enhanced mode");
    }

    #[test]
    fn route_plan_validates_and_normalizes_exceptions_without_changing_network() {
        let plan = RoutePlan::new("198.18.0.0/15",
            &["192.168.1.99/32".into(), "2001:db8:1::123/64".into()],
            &["203.0.113.19/32".into(), "2001:db8:2::9/64".into()]).unwrap();
        assert_eq!(plan.included4, ["192.168.1.99/32"]);
        assert_eq!(plan.included6, ["2001:db8:1::/64"]);
        assert_eq!(plan.excluded4, ["203.0.113.19/32"]);
        assert_eq!(plan.excluded6, ["2001:db8:2::/64"]);
        for (include, exclude, reason) in [
            (vec!["0.0.0.0/1".into()], vec![], "more specific than /1"),
            (vec![], vec!["198.18.5.0/24".into()], "overlaps fake-ip-range"),
            (vec!["bad".into()], vec![], "invalid CIDR"),
            (vec!["192.0.2.1/24".into(), "192.0.2.2/24".into()], vec![], "duplicate route"),
        ] {
            let error = RoutePlan::new("198.18.0.0/15", &include, &exclude).unwrap_err().to_string();
            assert!(error.contains(reason), "{error}");
        }
        let error = RoutePlan::new(
            "198.18.0.0/15",
            &["203.0.113.0/24".into()],
            &["203.0.113.99/24".into()],
        )
        .unwrap_err()
        .to_string();
        assert!(error.contains("both included and excluded"), "{error}");
    }

    #[test]
    fn dns_restore_attempts_every_service_and_keeps_failure_visible() {
        let backup = vec![("Wi-Fi".into(), vec!["192.0.2.53".into()]), ("Ethernet".into(), vec![])];
        let calls = parking_lot::Mutex::new(Vec::new());
        let ok = restore_dns_services(&backup, &|service, servers| {
            calls.lock().push((service.to_string(), servers.to_vec()));
            if service == "Wi-Fi" { bail!("fixture failure"); }
            Ok(())
        }, std::time::Duration::ZERO);
        assert!(!ok);
        let calls = calls.into_inner();
        assert_eq!(calls.iter().filter(|(service, _)| service == "Wi-Fi").count(), 2);
        assert!(calls.contains(&("Ethernet".into(), vec![])));
    }

    #[test]
    fn dns_restore_retries_transient_failure_without_repeating_successful_service() {
        let backup = vec![("Wi-Fi".into(), vec![])];
        let attempts = std::sync::atomic::AtomicUsize::new(0);
        assert!(restore_dns_services(&backup, &|_, _| {
            if attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst) == 0 { bail!("retry"); }
            Ok(())
        }, std::time::Duration::ZERO));
        assert_eq!(attempts.load(std::sync::atomic::Ordering::SeqCst), 2);
    }

    #[test]
    fn scoped_default_detection() {
        let primary = "default            10.152.0.1         UGScg                 en0\n0/1                link#26            UScg                utun6\n";
        let secondary = "default            link#26            UCSg                utun6\ndefault            10.152.0.1         UGScIg                en0\n";
        assert!(!has_scoped_default(primary, "en0"));
        assert!(has_scoped_default(secondary, "en0"));
        assert!(!has_scoped_default(secondary, "en1"));
    }
}
