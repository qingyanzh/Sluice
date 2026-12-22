//! Finds which process owns a local socket, for connection records and `PROCESS-NAME` rules.
//!
//! On macOS every process's socket descriptors are walked with libproc
//! (`proc_listallpids` / `proc_pidinfo(PROC_PIDLISTFDS)` / `proc_pidfdinfo`). One walk
//! snapshots all sockets, and lookups share that snapshot for a short while, so a burst of
//! new connections can share one walk (misses and wildcard matches rescan).
//! Other users' processes are only visible as root: a core that runs as a user reads them
//! through netops (`Query`).

use parking_lot::Mutex;
use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr};
use std::time::{Duration, Instant};

struct SocketOwner {
    local_ip: IpAddr,
    remote_port: u16,
    pid: i32,
}

/// (udp, local port) -> socket owners, including wildcard-bound UDP sockets.
type Sockets = HashMap<(bool, u16), Vec<SocketOwner>>;

/// An IPv4 address however a socket holds it: plain, mapped (`::ffff:a.b.c.d`), or the
/// old IPv4-compatible form (`::a.b.c.d`) some apps' IPv6 sockets use (WPS does).
pub(crate) fn canonical(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v6) => {
            if let Some(v4) = v6.to_ipv4_mapped() {
                return IpAddr::V4(v4);
            }
            let o = v6.octets();
            let v4 = std::net::Ipv4Addr::new(o[12], o[13], o[14], o[15]);
            // `::` and `::1` are IPv6's own; anything else with 96 zero bits is IPv4.
            if o[..12].iter().all(|b| *b == 0) && !v6.is_unspecified() && !v6.is_loopback() {
                IpAddr::V4(v4)
            } else {
                IpAddr::V6(v6)
            }
        }
        ip => ip,
    }
}

/// The process behind a socket: what `PROCESS-NAME` rules match (`name`), plus its pid
/// and full executable path for display (the app finds the icon and bundle from it).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Owner {
    pub pid: i32,
    pub name: String,
    pub path: Option<String>,
}

struct Snapshot {
    taken: Instant,
    sockets: Sockets,
    names: HashMap<i32, Option<Owner>>,
}

static SNAPSHOT: Mutex<Option<Snapshot>> = Mutex::new(None);

fn find(sockets: &Sockets, udp: bool, local: SocketAddr, rport: u16) -> Option<&SocketOwner> {
    let v = sockets.get(&(udp, local.port()))?;
    let ip = canonical(local.ip());
    let own_pid = std::process::id() as i32;
    // Rank by local address, then connected peer. For equally specific sockets
    // (e.g. a descriptor shared across processes), prefer our own process.
    v.iter()
        .filter(|s| (s.local_ip == ip || (udp && s.local_ip.is_unspecified())) && (s.remote_port == rport || (udp && s.remote_port == 0)))
        .max_by_key(|s| (s.local_ip == ip, s.remote_port == rport, s.pid == own_pid))
}

/// Name of the process owning the TCP (or UDP) socket bound to `local` and
/// connected to remote port `rport`. Blocking; call off the async runtime.
pub fn lookup(udp: bool, local: SocketAddr, rport: u16) -> Option<String> {
    lookup_owner(udp, local, rport).map(|owner| owner.name)
}

/// Like [`lookup`], with the owner's pid and executable path.
pub fn lookup_owner(udp: bool, local: SocketAddr, rport: u16) -> Option<Owner> {
    lookup_owner_asked(udp, local, rport, Instant::now())
}

/// `lookup_owner` for a socket that existed by `asked`: a scan taken after that already saw
/// it (or saw it gone), so a burst of new connections (one app opening twenty at once) waits
/// for one scan, not one each, and none of them is still queued when its socket closes.
pub fn lookup_owner_asked(udp: bool, local: SocketAddr, rport: u16, asked: Instant) -> Option<Owner> {
    // The programs that opened such connections lately first, by their own sockets only (a
    // fraction of a millisecond): an app that keeps reconnecting is found before its
    // short-lived socket closes, without walking every process.
    // Only an exact socket (this local address and peer port) settles it here: a wildcard
    // UDP match is ranked against the other processes' sockets by the full scan below, where
    // a more specific socket of another program wins.
    let exact = canonical(local.ip());
    for pid in likely_pids() {
        if find(&sys::scan_pid(pid), udp, local, rport).is_some_and(|s| s.local_ip == exact && s.remote_port == rport) {
            return owner_of(pid, None);
        }
    }
    let mut guard = SNAPSHOT.lock();
    // Only a scan taken after the socket existed can tell: an older one may hold another
    // program's socket that had the same port a moment ago (ports are reused at once).
    let mut pid = guard.as_ref().filter(|s| s.taken >= asked).and_then(|s| find(&s.sockets, udp, local, rport)).map(|s| s.pid);
    if pid.is_none() && !guard.as_ref().is_some_and(|s| s.taken >= asked) {
        // A scan stands for the moment it began, not the moment it ended: a socket opened
        // while it ran may have been passed already, so it must not count as seen for that
        // socket. (Stamping the end left connections that arrived mid-scan unidentified.)
        let began = Instant::now();
        let sockets = sys::scan();
        pid = find(&sockets, udp, local, rport).map(|s| s.pid);
        *guard = Some(Snapshot { taken: began, sockets, names: HashMap::new() });
    }
    let pid = pid?;
    owner_of(pid, guard.as_mut())
}

/// [`lookup_owner`] for many sockets, answered from one scan taken now.
pub fn lookup_owners(sockets: &[(bool, SocketAddr, u16)]) -> Vec<Option<Owner>> {
    if sockets.is_empty() {
        return Vec::new();
    }
    let mut guard = SNAPSHOT.lock();
    let began = Instant::now();
    let seen = sys::scan();
    let pids: Vec<Option<i32>> = sockets.iter().map(|(udp, local, rport)| find(&seen, *udp, *local, *rport).map(|s| s.pid)).collect();
    *guard = Some(Snapshot { taken: began, sockets: seen, names: HashMap::new() });
    pids.into_iter().map(|pid| owner_of(pid?, guard.as_mut())).collect()
}

// How many times this test's thread walked every process.
#[cfg(test)]
thread_local!(pub(crate) static SCANS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) });

/// Programs that recently owned a client connection, newest first.
static LIKELY: Mutex<Vec<i32>> = Mutex::new(Vec::new());
const LIKELY_KEEP: usize = 24;

fn likely_pids() -> Vec<i32> {
    LIKELY.lock().clone()
}

fn note_likely(pid: i32) {
    if pid == std::process::id() as i32 {
        return;
    }
    let mut likely = LIKELY.lock();
    likely.retain(|p| *p != pid);
    likely.insert(0, pid);
    likely.truncate(LIKELY_KEEP);
}

/// A pid's name and path (kept with the snapshot when there is one).
fn owner_of(pid: i32, snapshot: Option<&mut Snapshot>) -> Option<Owner> {
    let read = || {
        let path = sys::path(pid);
        let name = path.as_deref().and_then(|p| p.rsplit('/').next()).map(str::to_string).filter(|s| !s.is_empty()).or_else(|| sys::name(pid))?;
        Some(Owner { pid, name, path })
    };
    let owner = match snapshot {
        Some(snap) => snap.names.entry(pid).or_insert_with(read).clone(),
        None => read(),
    };
    if owner.is_some() {
        note_likely(pid);
    }
    owner
}

/// Owners found the moment a connection was accepted, by the client's address: a client that
/// sends one short request and closes (WPS's pings, a browser's spare pre-connection) is
/// gone by the time the request is read and routed, and its socket with it.
type EarlyKey = (bool, SocketAddr, u16);
static EARLY: Mutex<Vec<(EarlyKey, Instant, Option<Owner>)>> = Mutex::new(Vec::new());
const EARLY_LIMIT: usize = 4096;
static PREFETCH_SLOTS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(32);
const EARLY_KEEP: Duration = Duration::from_secs(30);

/// Looks up the owner of a just-accepted local connection now, in the background.
pub fn prefetch_owner(udp: bool, client: SocketAddr, listen_port: u16) {
    let ip = canonical(client.ip());
    if !ip.is_loopback() {
        return;
    }
    prefetch(udp, client, listen_port);
}

/// The same for a flow the tunnel just accepted (its source is the tunnel's own address):
/// looked up before its first bytes are read, which can take seconds.
pub fn prefetch_tunnel_owner(udp: bool, client: SocketAddr, remote_port: u16) {
    prefetch(udp, client, remote_port);
}

fn prefetch(udp: bool, client: SocketAddr, port: u16) {
    let asked = Instant::now();
    let key = (udp, client, port);
    begin_prefetch(key, asked);
    // Best effort: keep bursts out of Tokio's unbounded blocking queue.
    let Ok(permit) = PREFETCH_SLOTS.try_acquire() else { return };
    tokio::task::spawn_blocking(move || {
        let _permit = permit;
        if let Some(owner) = lookup_owner_asked(udp, client, port, asked) {
            remember_owner(key, owner, asked);
        }
    });
}

fn begin_prefetch(key: EarlyKey, asked: Instant) {
    let mut early = EARLY.lock();
    early.retain(|(old, at, _)| *old != key && asked.saturating_duration_since(*at) < EARLY_KEEP);
    if early.len() == EARLY_LIMIT {
        early.remove(0);
    }
    // A new socket invalidates the old result immediately, before its lookup runs.
    early.push((key, asked, None));
}

fn remember_owner(key: EarlyKey, owner: Owner, asked: Instant) {
    let mut early = EARLY.lock();
    // A slow lookup for an older socket must not replace its successor's result.
    if let Some((_, _, entry)) = early.iter_mut().find(|(old, at, _)| *old == key && *at == asked) {
        *entry = Some(owner);
    }
}

/// The owner found early for this transport/client/peer-port tuple, if any.
pub fn early_owner(udp: bool, client: SocketAddr, remote_port: u16) -> Option<Owner> {
    let now = Instant::now();
    EARLY
        .lock()
        .iter()
        .rev()
        .find(|(key, at, _)| *key == (udp, client, remote_port) && now.saturating_duration_since(*at) < EARLY_KEEP)
        .and_then(|(_, _, o)| o.clone())
}

/// Whether this core can see every process's sockets. Running as a normal user (system
/// proxy mode), another user's process — a system service such as `apsd`, running as root —
/// is invisible to libproc, and macOS gives an app that is not Apple-signed (and anything it
/// starts, such as `netstat`) an empty socket list; only the root core of enhanced mode sees all.
pub fn sees_all_processes() -> bool {
    crate::privileged::remote() || unsafe { libc::geteuid() == 0 }
}

/// What a core that runs as a user asks netops about other processes. The answers carry
/// socket addresses, pids, names and paths only.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum Query {
    Scan,
    ScanPid {
        pid: i32,
    },
    /// Connected sockets of every process but `except` (the core that asks).
    Flows {
        except: i32,
    },
    UtunHolders,
    Path {
        pid: i32,
    },
    Name {
        pid: i32,
    },
}

/// Sockets as (udp, local port, local address, remote port, pid).
type WireSockets = Vec<(bool, u16, IpAddr, u16, i32)>;

fn to_wire(sockets: Sockets) -> WireSockets {
    sockets.into_iter().flat_map(|((udp, port), owners)| owners.into_iter().map(move |o| (udp, port, o.local_ip, o.remote_port, o.pid))).collect()
}

fn from_wire(wire: WireSockets) -> Sockets {
    let mut sockets = Sockets::new();
    for (udp, port, local_ip, remote_port, pid) in wire {
        sockets.entry((udp, port)).or_default().push(SocketOwner { local_ip, remote_port, pid });
    }
    sockets
}

/// netops's answer to `query`, read as root.
pub(crate) fn answer(query: Query) -> anyhow::Result<String> {
    Ok(match query {
        Query::Scan => serde_json::to_string(&to_wire(local::scan()))?,
        Query::ScanPid { pid } => serde_json::to_string(&to_wire(local::scan_pid(pid)))?,
        Query::Flows { except } => serde_json::to_string(&local::flows(except))?,
        Query::UtunHolders => serde_json::to_string(&local::utun_holders())?,
        Query::Path { pid } => serde_json::to_string(&local::path(pid))?,
        Query::Name { pid } => serde_json::to_string(&local::name(pid))?,
    })
}

/// Sockets and processes as this core sees them: read here when root, through netops for a
/// core that runs as a user (netops sees every process). If netops cannot answer, this
/// user's own processes are read here.
mod sys {
    use super::{from_wire, local, Flow, Query, Sockets};

    fn remote<T: serde::de::DeserializeOwned>(query: Query) -> Option<T> {
        if !crate::privileged::remote() {
            return None;
        }
        crate::privileged::processes(query).ok().and_then(|text| serde_json::from_str(&text).ok())
    }

    pub fn scan() -> Sockets {
        #[cfg(test)]
        super::SCANS.with(|n| n.set(n.get() + 1));
        remote(Query::Scan).map(from_wire).unwrap_or_else(local::scan)
    }
    pub fn scan_pid(pid: i32) -> Sockets {
        remote(Query::ScanPid { pid }).map(from_wire).unwrap_or_else(|| local::scan_pid(pid))
    }
    pub fn flows(except: i32) -> Vec<Flow> {
        remote(Query::Flows { except }).unwrap_or_else(|| local::flows(except))
    }
    pub fn utun_holders() -> Vec<(i32, u32)> {
        remote(Query::UtunHolders).unwrap_or_else(local::utun_holders)
    }
    pub fn path(pid: i32) -> Option<String> {
        remote(Query::Path { pid }).unwrap_or_else(|| local::path(pid))
    }
    pub fn name(pid: i32) -> Option<String> {
        remote(Query::Name { pid }).unwrap_or_else(|| local::name(pid))
    }
}

/// A connected socket of some process on this Mac: TCP with a peer, or UDP connected to one.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, serde::Serialize, serde::Deserialize)]
pub struct Flow {
    pub udp: bool,
    pub local: SocketAddr,
    pub remote: SocketAddr,
    pub pid: i32,
}

/// Every connected socket of every other process this core can see (all of them as root). Its
/// own are left out: the guard never judges them, and each costs a system call to read (7,000 of
/// them made a look take 11 ms instead of 1.6).
pub fn flows() -> Vec<Flow> {
    sys::flows(std::process::id() as i32)
}

/// A TCP state (`netinet/tcp_fsm.h`) that proves the peer answered: ESTABLISHED. Only such a
/// socket shows that traffic left this Mac and the far end saw its address. A socket still
/// connecting (SYN_SENT) may never have left: the kill switch drops its packets and it waits
/// there, and counting it reported a leak on every launch with the kill switch kept (the
/// sweep runs before enhanced mode is up). One that connects is counted once it is
/// established. A closing socket (CLOSE_WAIT, FIN_WAIT, LAST_ACK) still names its peer for a
/// while after Sluice ended the connection, and is not new traffic either.
pub fn tcp_reached_peer(state: i32) -> bool {
    state == 4
}

/// The executable path of a process, when it is visible.
pub fn path_of(pid: i32) -> Option<String> {
    sys::path(pid)
}

/// The process holding `utun<n>`, from its own utun control socket (root sees every
/// process): who took enhanced mode's routes, named instead of guessed.
pub fn utun_owner(interface: &str) -> Option<i32> {
    let unit = interface.strip_prefix("utun")?.parse::<u32>().ok()?.checked_add(1)?;
    sys::utun_holders().into_iter().find(|(_, u)| *u == unit).map(|(pid, _)| pid)
}

/// The kernel-control unit of a utun socket: `com.apple.net.utun_control`, unit = interface + 1.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))] // read only by macOS's proc_pidfdinfo walk
fn utun_unit(kind: i32, name: &[u8], unit: u32) -> Option<u32> {
    const SOCKINFO_KERN_CTL: i32 = 6;
    let name = name.split(|b| *b == 0).next().unwrap_or_default();
    (kind == SOCKINFO_KERN_CTL && name == b"com.apple.net.utun_control" && unit >= 1).then_some(unit)
}

#[cfg(target_os = "macos")]
mod local {
    use super::{canonical, SocketOwner, Sockets};
    use std::ffi::c_void;
    use std::mem::size_of;
    use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

    const PROC_PIDFDSOCKETINFO: i32 = 3;
    // Offsets into `struct socket_fdinfo` (sys/proc_info.h): `proc_fileinfo` is 24 bytes,
    // then `socket_info`, whose `soi_proto` union starts at 240.
    const PSI: usize = 24;
    const SOI_PROTOCOL: usize = PSI + 156;
    const SOI_FAMILY: usize = PSI + 160;
    const SOI_KIND: usize = PSI + 232;
    const INSI_FPORT: usize = PSI + 240;
    const INSI_LPORT: usize = PSI + 244;
    const INSI_VFLAG: usize = PSI + 264;
    const INSI_FADDR: usize = PSI + 272;
    const INSI_LADDR: usize = PSI + 288;
    /// `tcpsi_state`, right after `tcpsi_ini` (an 80-byte `in_sockinfo`).
    const TCPSI_STATE: usize = PSI + 320;
    /// sizeof(struct socket_fdinfo).
    // Verified against sizeof/offsetof in the macOS SDK's sys/proc_info.h.
    // TCP's tcpsi_ini is the first member of pri_tcp, so both kinds use these ports.
    const FDINFO_SIZE: usize = 792;
    const SOCKINFO_IN: i32 = 1;
    const SOCKINFO_TCP: i32 = 2;
    /// `pri_kern_ctl.kcsi_unit` and `kcsi_name[96]` (checked with offsetof against the SDK).
    const KCSI_UNIT: usize = PSI + 260;
    const KCSI_NAME: usize = PSI + 264;

    fn i32_at(b: &[u8], off: usize) -> i32 {
        i32::from_ne_bytes(b[off..off + 4].try_into().unwrap())
    }

    /// Ports are stored as ints holding a network-order u16.
    fn port_at(b: &[u8], off: usize) -> u16 {
        u16::from_be(i32_at(b, off) as u16)
    }

    fn pids() -> Vec<i32> {
        unsafe {
            let n = libc::proc_listallpids(std::ptr::null_mut(), 0);
            if n <= 0 {
                return Vec::new();
            }
            let mut v = vec![0i32; n as usize + 64];
            let n = libc::proc_listallpids(v.as_mut_ptr() as *mut c_void, (v.len() * size_of::<i32>()) as i32);
            v.truncate(n.max(0) as usize);
            v
        }
    }

    fn socket_fds(pid: i32) -> Vec<i32> {
        unsafe {
            let bytes = libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, std::ptr::null_mut(), 0);
            if bytes <= 0 {
                return Vec::new();
            }
            let mut v: Vec<libc::proc_fdinfo> = Vec::with_capacity(bytes as usize / size_of::<libc::proc_fdinfo>() + 16);
            let cap = (v.capacity() * size_of::<libc::proc_fdinfo>()) as i32;
            let got = libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, v.as_mut_ptr() as *mut c_void, cap);
            if got <= 0 {
                return Vec::new();
            }
            v.set_len(got as usize / size_of::<libc::proc_fdinfo>());
            v.iter().filter(|f| f.proc_fdtype == libc::PROX_FDTYPE_SOCKET as u32).map(|f| f.proc_fd).collect()
        }
    }

    pub fn scan() -> Sockets {
        let mut out = Sockets::new();
        for pid in pids() {
            scan_into(&mut out, pid);
        }
        out
    }

    /// One process's sockets only.
    pub fn scan_pid(pid: i32) -> Sockets {
        let mut out = Sockets::new();
        scan_into(&mut out, pid);
        out
    }

    fn scan_into(out: &mut Sockets, pid: i32) {
        let mut buf = [0u64; FDINFO_SIZE / 8];
        {
            for fd in socket_fds(pid) {
                let n = unsafe { libc::proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, buf.as_mut_ptr() as *mut c_void, FDINFO_SIZE as i32) };
                if n != FDINFO_SIZE as i32 {
                    continue;
                }
                let b = unsafe { std::slice::from_raw_parts(buf.as_ptr() as *const u8, FDINFO_SIZE) };
                if let Some((udp, port, owner)) = socket_owner(b, pid) {
                    out.entry((udp, port)).or_default().push(owner);
                }
            }
        }
    }

    /// (pid, utun control unit) of every utun socket of every visible process.
    pub fn utun_holders() -> Vec<(i32, u32)> {
        let mut out = Vec::new();
        let mut buf = [0u64; FDINFO_SIZE / 8];
        for pid in pids() {
            for fd in socket_fds(pid) {
                let n = unsafe { libc::proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, buf.as_mut_ptr() as *mut c_void, FDINFO_SIZE as i32) };
                if n != FDINFO_SIZE as i32 {
                    continue;
                }
                let b = unsafe { std::slice::from_raw_parts(buf.as_ptr() as *const u8, FDINFO_SIZE) };
                let unit = u32::from_ne_bytes(b[KCSI_UNIT..KCSI_UNIT + 4].try_into().unwrap());
                if let Some(unit) = super::utun_unit(i32_at(b, SOI_KIND), &b[KCSI_NAME..KCSI_NAME + 96], unit) {
                    out.push((pid, unit));
                }
            }
        }
        out
    }

    /// Every connected TCP and UDP socket, with both ends.
    pub fn flows(except: i32) -> Vec<super::Flow> {
        let mut out = Vec::new();
        let mut buf = [0u64; FDINFO_SIZE / 8];
        for pid in pids().into_iter().filter(|pid| *pid != except) {
            for fd in socket_fds(pid) {
                let n = unsafe { libc::proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, buf.as_mut_ptr() as *mut c_void, FDINFO_SIZE as i32) };
                if n != FDINFO_SIZE as i32 {
                    continue;
                }
                let b = unsafe { std::slice::from_raw_parts(buf.as_ptr() as *const u8, FDINFO_SIZE) };
                let Some((udp, lport, owner)) = socket_owner(b, pid) else { continue };
                // A TCP socket counts only once its peer answered (`tcp_reached_peer`).
                if !udp && !super::tcp_reached_peer(i32_at(b, TCPSI_STATE)) {
                    continue;
                }
                let rport = owner.remote_port;
                let remote = canonical(address_at(b, INSI_FADDR));
                if rport == 0 || remote.is_unspecified() {
                    continue;
                }
                out.push(super::Flow { udp, pid, local: std::net::SocketAddr::new(owner.local_ip, lport), remote: std::net::SocketAddr::new(remote, rport) });
            }
        }
        out
    }

    fn address_at(b: &[u8], off: usize) -> IpAddr {
        if b[INSI_VFLAG] & 1 != 0 {
            IpAddr::V4(Ipv4Addr::from(<[u8; 4]>::try_from(&b[off + 12..off + 16]).unwrap()))
        } else {
            canonical(IpAddr::V6(Ipv6Addr::from(<[u8; 16]>::try_from(&b[off..off + 16]).unwrap())))
        }
    }

    fn socket_owner(b: &[u8], pid: i32) -> Option<(bool, u16, SocketOwner)> {
        let family = i32_at(b, SOI_FAMILY);
        let kind = i32_at(b, SOI_KIND);
        if !(family == libc::AF_INET || family == libc::AF_INET6) || !(kind == SOCKINFO_IN || kind == SOCKINFO_TCP) {
            return None;
        }
        let udp = match (i32_at(b, SOI_PROTOCOL), kind) {
            (libc::IPPROTO_TCP, SOCKINFO_TCP) => false,
            (libc::IPPROTO_UDP, SOCKINFO_IN) => true,
            _ => return None,
        };
        // INI_IPV4 uses in4in6_addr: twelve padding bytes, then the IPv4 address.
        // AF_INET6 sockets can carry IPv4, so use insi_vflag rather than family.
        let local_ip = if b[INSI_VFLAG] & 1 != 0 {
            IpAddr::V4(Ipv4Addr::from(<[u8; 4]>::try_from(&b[INSI_LADDR + 12..INSI_LADDR + 16]).unwrap()))
        } else {
            canonical(IpAddr::V6(Ipv6Addr::from(<[u8; 16]>::try_from(&b[INSI_LADDR..INSI_LADDR + 16]).unwrap())))
        };
        Some((udp, port_at(b, INSI_LPORT), SocketOwner { local_ip, remote_port: port_at(b, INSI_FPORT), pid }))
    }

    /// Executable file name (not truncated like `proc_name`).
    /// The executable's full path, when the process is visible to us.
    pub fn path(pid: i32) -> Option<String> {
        let mut buf = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
        let n = unsafe { libc::proc_pidpath(pid, buf.as_mut_ptr() as *mut c_void, buf.len() as u32) };
        (n > 0).then(|| String::from_utf8_lossy(&buf[..n as usize]).trim_end_matches('\0').to_string()).filter(|p| !p.is_empty())
    }

    /// The short process name, for processes whose path cannot be read.
    pub fn name(pid: i32) -> Option<String> {
        let mut buf = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
        let n = unsafe { libc::proc_name(pid, buf.as_mut_ptr() as *mut c_void, buf.len() as u32) };
        (n > 0).then(|| String::from_utf8_lossy(&buf[..n as usize]).into_owned())
    }
    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn socket_layout_ports_and_kinds() {
            let mut b = [0u8; FDINFO_SIZE];
            let put = |b: &mut [u8], offset, value: i32| b[offset..offset + 4].copy_from_slice(&value.to_ne_bytes());
            put(&mut b, SOI_FAMILY, libc::AF_INET6);
            put(&mut b, SOI_PROTOCOL, libc::IPPROTO_TCP);
            put(&mut b, SOI_KIND, SOCKINFO_TCP);
            put(&mut b, INSI_LPORT, 6252u16.to_be() as i32);
            put(&mut b, INSI_FPORT, 443u16.to_be() as i32);
            b[INSI_VFLAG] = 1;
            b[INSI_LADDR + 12..INSI_LADDR + 16].copy_from_slice(&[127, 0, 0, 1]);
            let (udp, port, owner) = socket_owner(&b, 42).unwrap();
            assert!(!udp);
            assert_eq!(port, 6252);
            assert_eq!(owner.remote_port, 443);
            assert_eq!(owner.local_ip, "127.0.0.1".parse::<IpAddr>().unwrap());
            assert_eq!(owner.pid, 42);
            // The offset matches `offsetof(struct socket_fdinfo, psi.soi_proto.pri_tcp.tcpsi_state)`.
            assert_eq!(TCPSI_STATE, 344);
            assert!(crate::process::tcp_reached_peer(4));
            assert!(!crate::process::tcp_reached_peer(2), "SYN_SENT: the kill switch may be dropping it, nothing left");
            assert!(!crate::process::tcp_reached_peer(5), "CLOSE_WAIT carries nothing new");
            put(&mut b, SOI_KIND, SOCKINFO_IN);
            assert!(socket_owner(&b, 42).is_none());
            put(&mut b, SOI_PROTOCOL, libc::IPPROTO_UDP);
            put(&mut b, INSI_FPORT, 0);
            b[INSI_VFLAG] = 2;
            b[INSI_LADDR..INSI_LADDR + 16].copy_from_slice(&Ipv6Addr::LOCALHOST.octets());
            let (udp, port, owner) = socket_owner(&b, 42).unwrap();
            assert!(udp);
            assert_eq!(port, 6252);
            assert_eq!(owner.remote_port, 0);
            assert_eq!(owner.local_ip, IpAddr::V6(Ipv6Addr::LOCALHOST));
            put(&mut b, SOI_FAMILY, libc::AF_UNIX);
            assert!(socket_owner(&b, 42).is_none());
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod local {
    pub fn flows(_except: i32) -> Vec<super::Flow> {
        Vec::new()
    }

    pub fn utun_holders() -> Vec<(i32, u32)> {
        Vec::new()
    }

    pub fn scan() -> super::Sockets {
        Default::default()
    }

    pub fn scan_pid(_pid: i32) -> super::Sockets {
        Default::default()
    }

    pub fn name(_pid: i32) -> Option<String> {
        None
    }

    pub fn path(_pid: i32) -> Option<String> {
        None
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;

    /// The guard's sweep sees other programs' connections, not the core's own.
    #[test]
    fn the_sweep_leaves_out_the_core_that_asks() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let _client = std::net::TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let own = std::process::id() as i32;
        assert!(local::flows(-1).iter().any(|f| f.pid == own), "asked for everything");
        assert!(flows().iter().all(|f| f.pid != own));
    }

    /// What netops answers for a core that runs as a user reads back as the same sockets.
    #[test]
    fn netops_answers_read_back_as_the_same_view() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let own = std::process::id() as i32;
        let sockets: Sockets = from_wire(serde_json::from_str(&answer(Query::ScanPid { pid: own }).unwrap()).unwrap());
        assert!(sockets.get(&(false, port)).is_some_and(|v| v.iter().any(|s| s.pid == own)), "this process's listener");
        let path: Option<String> = serde_json::from_str(&answer(Query::Path { pid: own }).unwrap()).unwrap();
        assert_eq!(path, local::path(own));
        let wire: WireSockets = vec![(true, 53, "0.0.0.0".parse().unwrap(), 0, 7), (true, 53, "127.0.0.1".parse().unwrap(), 9, 8)];
        let back = from_wire(wire.clone());
        assert_eq!(back[&(true, 53)].len(), 2);
        let mut again = to_wire(back);
        again.sort_by_key(|w| w.4);
        assert_eq!(again, wire);
    }

    #[test]
    fn utun_sockets_are_recognised_by_control_name_and_unit() {
        let mut name = [0u8; 96];
        let n = b"com.apple.net.utun_control";
        name[..n.len()].copy_from_slice(n);
        assert_eq!(utun_unit(6, &name, 7), Some(7));
        assert_eq!(utun_unit(6, &name, 0), None);
        assert_eq!(utun_unit(1, &name, 7), None, "not a kernel-control socket");
        let mut other = [0u8; 96];
        let n = b"com.apple.network.statistics";
        other[..n.len()].copy_from_slice(n);
        assert_eq!(utun_unit(6, &other, 3), None);
        assert_eq!(utun_owner("en0"), None);
        assert_eq!(utun_owner("utunx"), None);
    }
    use std::net::{TcpListener, TcpStream, UdpSocket};

    static EARLY_TEST: Mutex<()> = Mutex::new(());

    fn me() -> String {
        std::env::current_exe().unwrap().file_name().unwrap().to_string_lossy().into_owned()
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn a_burst_of_new_sockets_shares_one_scan() {
        // Twenty sockets opened together, as an app's burst of connections.
        let sockets: Vec<std::net::UdpSocket> = (0..20)
            .map(|_| {
                let s = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
                s.connect("127.0.0.1:9").unwrap();
                s
            })
            .collect();
        let asked = Instant::now();
        let first = lookup_owner_asked(true, sockets[0].local_addr().unwrap(), 9, asked);
        assert_eq!(first.map(|o| o.pid), Some(std::process::id() as i32));
        // The rest are answered from a scan taken after they were asked about (other tests may
        // scan in between, so only the answers are checked).
        for s in &sockets[1..] {
            let owner = lookup_owner_asked(true, s.local_addr().unwrap(), 9, asked);
            assert_eq!(owner.map(|o| o.pid), Some(std::process::id() as i32), "each found");
        }
    }

    #[test]
    fn an_owner_found_early_outlives_its_socket() {
        let _test = EARLY_TEST.lock();
        let client: SocketAddr = "127.0.0.1:61001".parse().unwrap();
        let owner = Owner { pid: 7, name: "wpscloudsvr".into(), path: Some("/Applications/wpsoffice.app/x".into()) };
        assert!(early_owner(false, client, 443).is_none());
        let asked = Instant::now();
        begin_prefetch((false, client, 443), asked);
        remember_owner((false, client, 443), owner.clone(), asked);
        assert_eq!(early_owner(false, client, 443), Some(owner), "the request is routed after the client closed");
        assert!(early_owner(false, "127.0.0.1:61002".parse().unwrap(), 443).is_none());
    }

    #[test]
    fn early_owners_are_scoped_bounded_and_old_prefetches_cannot_win() {
        let _test = EARLY_TEST.lock();
        let client: SocketAddr = "127.0.0.1:61003".parse().unwrap();
        let owner = Owner { pid: 7, name: "old".into(), path: None };
        let key = (false, client, 443);
        let first = Instant::now();
        begin_prefetch(key, first);
        remember_owner(key, owner.clone(), first);
        assert!(early_owner(true, client, 443).is_none(), "TCP is not UDP");
        assert!(early_owner(false, client, 80).is_none(), "different peer port");
        let next = first + Duration::from_nanos(1);
        begin_prefetch(key, next);
        remember_owner(key, owner.clone(), first);
        assert!(early_owner(false, client, 443).is_none(), "old completion cannot reappear");
        remember_owner(key, owner.clone(), next);
        assert_eq!(early_owner(false, client, 443), Some(owner));
        for port in 1..=EARLY_LIMIT + 1 {
            begin_prefetch((true, client, port as u16), Instant::now());
        }
        assert!(EARLY.lock().len() <= EARLY_LIMIT);
    }

    #[test]
    fn ipv4_held_in_an_ipv6_socket_is_ipv4() {
        let ip = |s: &str| s.parse::<IpAddr>().unwrap();
        assert_eq!(canonical(ip("::ffff:198.18.0.22")), ip("198.18.0.22"));
        assert_eq!(canonical(ip("::c612:16")), ip("198.18.0.22"), "IPv4-compatible, as WPS's sockets hold it");
        assert_eq!(canonical(ip("::1")), ip("::1"));
        assert_eq!(canonical(ip("::")), ip("::"));
        assert_eq!(canonical(ip("2001:db8::1")), ip("2001:db8::1"));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn lists_connected_sockets_with_both_ends() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let client = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let _accepted = listener.accept().unwrap();
        let flow = Flow { udp: false, local: client.local_addr().unwrap(), remote: listener.local_addr().unwrap(), pid: std::process::id() as i32 };
        assert!(local::flows(-1).contains(&flow), "a connection is listed with both ends");
        assert!(!local::flows(-1).iter().any(|f| f.remote.port() == 0), "listening sockets have no peer");
    }

    #[test]
    fn finds_own_tcp_socket() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let server_port = listener.local_addr().unwrap().port();
        let client = TcpStream::connect(("127.0.0.1", server_port)).unwrap();
        let _accepted = listener.accept().unwrap();
        let local = client.local_addr().unwrap();
        assert_eq!(find(&sys::scan(), false, local, server_port).map(|s| s.pid), Some(std::process::id() as i32));
        assert_eq!(lookup(false, local, server_port), Some(me()));
        assert_eq!(lookup(false, local, server_port), Some(me()));
        let owner = lookup_owner(false, local, server_port).unwrap();
        assert_eq!(owner.pid, std::process::id() as i32);
        assert_eq!(owner.path.as_deref().map(std::path::Path::new), Some(std::env::current_exe().unwrap().as_path()), "the full executable path");
        let runtime = tokio::runtime::Runtime::new().unwrap();
        runtime.block_on(async {
            let cfg = crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
            let router = crate::router::Router::new(&cfg).unwrap();
            let target = crate::util::Target::parse_authority("process-test.example:443", 443).unwrap();
            for mode in [crate::router::Mode::Rule, crate::router::Mode::Direct, crate::router::Mode::Global] {
                router.set_mode(mode);
                let ctx = crate::rule::ConnInfo::new(crate::rule::Proto::Tcp, Some(local), Some(server_port), server_port);
                let decision = router.decide_logged(&target, &ctx).await.unwrap();
                assert_eq!(decision.process, Some(me()));
                assert!(crate::conns::recent().iter().any(|c| c.target == target.to_string()
                    && c.process == Some(me())
                    && c.client.pid == Some(std::process::id() as i32)
                    && c.client.path.is_some()
                    && !c.client.internal));
            }
        });
        // Wrong remote port: not this socket.
        assert!(find(&sys::scan(), false, local, server_port.wrapping_add(1)).is_none());
    }

    #[test]
    fn finds_own_ipv6_sockets() {
        let listener = TcpListener::bind("[::1]:0").unwrap();
        let server = listener.local_addr().unwrap();
        let client = TcpStream::connect(server).unwrap();
        let _accepted = listener.accept().unwrap();
        assert_eq!(lookup(false, client.local_addr().unwrap(), server.port()), Some(me()));
        let udp = UdpSocket::bind("[::]:0").unwrap();
        assert_eq!(lookup(true, udp.local_addr().unwrap(), 53), Some(me()));
    }

    #[test]
    fn finds_own_udp_socket() {
        let peer = UdpSocket::bind("127.0.0.1:0").unwrap();
        let s = UdpSocket::bind("127.0.0.1:0").unwrap();
        s.connect(peer.local_addr().unwrap()).unwrap();
        let local = s.local_addr().unwrap();
        let remote = peer.local_addr().unwrap().port();
        assert_eq!(find(&sys::scan(), true, local, remote).map(|s| s.pid), Some(std::process::id() as i32));
        assert_eq!(lookup(true, local, remote), Some(me()));
        assert_eq!(lookup(true, local, remote), Some(me()));
    }
}

#[cfg(test)]
mod address_tests {
    use super::*;

    #[test]
    fn udp_matches_are_ranked_by_address_then_peer_regardless_of_scan_order() {
        let local: SocketAddr = "127.0.0.1:12345".parse().unwrap();
        let own_pid = std::process::id() as i32;
        for reverse in [false, true] {
            let mut owners = vec![
                SocketOwner { local_ip: "::".parse().unwrap(), remote_port: 0, pid: own_pid },
                SocketOwner { local_ip: "0.0.0.0".parse().unwrap(), remote_port: 53, pid: -44 },
                SocketOwner { local_ip: local.ip(), remote_port: 0, pid: -43 },
                SocketOwner { local_ip: local.ip(), remote_port: 53, pid: -42 },
                SocketOwner { local_ip: "127.0.0.2".parse().unwrap(), remote_port: 53, pid: -41 },
                SocketOwner { local_ip: local.ip(), remote_port: 54, pid: -40 },
            ];
            if reverse {
                owners.reverse();
            }
            let mut sockets = Sockets::from([((true, local.port()), owners)]);
            for expected in [-42, -43, -44, own_pid] {
                assert_eq!(find(&sockets, true, local, 53).map(|s| s.pid), Some(expected));
                sockets.get_mut(&(true, local.port())).unwrap().retain(|s| s.pid != expected);
            }
            assert!(find(&sockets, true, local, 53).is_none());
        }
    }

    #[test]
    fn equally_specific_sockets_prefer_own_pid() {
        let local: SocketAddr = "127.0.0.1:12345".parse().unwrap();
        let own_pid = std::process::id() as i32;
        for udp in [false, true] {
            for pids in [[own_pid, -1], [-1, own_pid]] {
                let owners = pids.into_iter().map(|pid| SocketOwner { local_ip: local.ip(), remote_port: 53, pid }).collect();
                let sockets = Sockets::from([((udp, local.port()), owners)]);
                assert_eq!(find(&sockets, udp, local, 53).map(|s| s.pid), Some(own_pid));
            }
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn a_scan_older_than_the_socket_is_never_trusted() {
        // A program that had this port a moment ago, in a scan taken before our socket existed.
        let socket = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        socket.connect("127.0.0.1:9").unwrap();
        let local = socket.local_addr().unwrap();
        *SNAPSHOT.lock() = Some(Snapshot {
            taken: Instant::now() - Duration::from_millis(50),
            sockets: Sockets::from([((true, local.port()), vec![SocketOwner { local_ip: local.ip(), remote_port: 9, pid: -7 }])]),
            names: HashMap::new(),
        });
        let owner = lookup_owner_asked(true, local, 9, Instant::now());
        assert_eq!(owner.map(|o| o.pid), Some(std::process::id() as i32), "the stale entry is not believed; a new scan finds the real owner");
    }

    #[test]
    fn matches_addresses_mapped_ipv4_and_udp_wildcards() {
        let mut sockets = Sockets::new();
        sockets.insert(
            (false, 12345),
            vec![
                SocketOwner { local_ip: "127.0.0.2".parse().unwrap(), remote_port: 6252, pid: 1 },
                SocketOwner { local_ip: "127.0.0.1".parse().unwrap(), remote_port: 6252, pid: 2 },
            ],
        );
        assert_eq!(find(&sockets, false, "[::ffff:127.0.0.1]:12345".parse().unwrap(), 6252).map(|s| s.pid), Some(2));
        assert!(find(&sockets, false, "127.0.0.1:12345".parse().unwrap(), 6253).is_none());
        sockets.insert((true, 12345), vec![SocketOwner { local_ip: "::".parse().unwrap(), remote_port: 0, pid: 3 }]);
        assert_eq!(find(&sockets, true, "[::1]:12345".parse().unwrap(), 53).map(|s| s.pid), Some(3));
    }
}
