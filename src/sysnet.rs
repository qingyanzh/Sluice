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

mod dns_journal;
mod follow_dns;
mod forwarding;
mod ipv6;
mod routes;

pub use dns_journal::*;
pub use follow_dns::*;
pub use forwarding::*;
pub use ipv6::*;
pub use routes::*;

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
/// `iface` when it has none.
pub fn ensure_bound_scoped_default(iface: &str) -> Result<()> {
    bound_scoped_default(iface, &mut BOUND_SCOPED.lock(), &mut |program, args| sh(program, args))
}

/// Reads the table each time: a VPN that reconnects brings its interface back without the route.
fn bound_scoped_default(iface: &str, added: &mut Vec<String>, run: &mut Run) -> Result<()> {
    let table = run("netstat", &["-rn", "-f", "inet"])?;
    if !has_scoped_default(&table, iface) {
        run("route", &["-n", "add", "-ifscope", iface, "-net", "default", "-interface", iface])?;
        info!("added default route scoped to {iface} for a DIRECT policy bound to it");
        if !added.iter().any(|known| known == iface) {
            added.push(iface.to_string());
        }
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

type Run<'a> = dyn FnMut(&str, &[&str]) -> Result<String> + 'a;

/// `tun-excluded-routes` in place: they name the router, so another network leaves them pointing
/// at one that is not there, and losing the link removes them.
struct Excluded4 {
    nets: Vec<String>,
    /// The router they were last put through; `None` when that did not finish.
    gateway: Option<IpAddr>,
    cancelled: Arc<AtomicBool>,
}

static EXCLUDED4: parking_lot::Mutex<Option<Excluded4>> = parking_lot::Mutex::new(None);

impl Excluded4 {
    /// Puts the routes through `gateway` when they are not. `lost`: the interface's own route had
    /// gone, and these with it.
    fn follow(&mut self, gateway: IpAddr, lost: bool, run: &mut Run) {
        if self.gateway == Some(gateway) && !lost {
            return;
        }
        self.gateway = None;
        let via = gateway.to_string();
        let mut done = true;
        for net in &self.nets {
            if self.cancelled.load(Ordering::Acquire) {
                return;
            }
            // Already gone with the link, or still through the old router.
            let _ = run("route", &["-n", "delete", "-net", net]);
            if let Err(e) = run("route", &["-n", "add", "-net", net, &via]) {
                warn!("tun-excluded-routes: {net} through {via}: {e:#}");
                done = false;
            }
        }
        if done {
            info!("tun-excluded-routes now through {via}");
            self.gateway = Some(gateway);
        }
    }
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
    // Same interface: the new network's DNS. Another interface restarts enhanced mode,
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
    if let Some(gateway) = physical.router.filter(|router| router.is_ipv4() && physical.interface == PINNED.lock().as_ref().map_or("", |(iface, _)| iface)) {
        if let Some(excluded) = EXCLUDED4.lock().as_mut() {
            excluded.follow(gateway, !present, &mut |program, args| sh(program, args));
        }
    }
    // IPv6 follows the network on the same interface, both ways, without a restart.
    reconcile_ipv6();
    Some(verdict)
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
            // The physical network's router; the system's default may be another VPN's.
            let gateway = PINNED
                .lock()
                .as_ref()
                .and_then(|(_, router)| *router)
                .filter(IpAddr::is_ipv4)
                .or_else(|| default_gateway()?.parse().ok())
                .ok_or_else(|| anyhow!("tun-excluded-routes needs an IPv4 default gateway"))?;
            let via = gateway.to_string();
            for net in &plan.excluded4 {
                check_startup()?;
                sh("route", &["-n", "add", "-net", net, &via])?;
                guard.excluded_routes4.push(net.clone());
            }
            *EXCLUDED4.lock() = Some(Excluded4 { nets: plan.excluded4.clone(), gateway: Some(gateway), cancelled: guard.reclaim_cancelled.clone() });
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
        // Waits for the command a network change is running; its deletes come after that.
        *EXCLUDED4.lock() = None;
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
