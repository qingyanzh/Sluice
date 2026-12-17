//! The few things the core does that need root, behind one boundary (see "内核降权" in
//! `docs/design-notes.md`).
//!
//! Every system change the core makes is one of: a network tool that changes the system
//! (`route add|delete|change`, `ifconfig <utun> inet6 …`, `networksetup -setdnsservers`,
//! `sysctl -w net.inet{,6}.ip{,6}.forwarding`), creating the utun device, or binding a
//! privileged UDP port (gateway mode's DNS on 53). `sysnet::sh` sends the changing commands
//! here; reads stay where they are. Two things only root may read also come from here: the
//! DNS journal in /var/tmp (which must belong to root) and other processes' sockets.
//!
//! As root (today's helper core, the CLI under sudo) [`exec`] and friends run the operation
//! directly. With [`connect`] (a core started with `--privileged-fd`), they go to
//! `sluice netops`, a small root process that [`serve`]s them: each request is checked
//! against [`check`] — routes only to its own utun or scoped to an interface, DNS servers
//! only as addresses, forwarding only those two keys — and the utun and the bound socket
//! come back as file descriptors (`SCM_RIGHTS`). Anything else is refused.
use std::io::{Read, Write};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::net::UnixStream;
use std::sync::OnceLock;
use parking_lot::Mutex;

use anyhow::{anyhow, bail, ensure, Context, Result};
use serde::{Deserialize, Serialize};

/// One privileged operation.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Op {
    /// A network tool that changes the system; the reply carries its output.
    Exec { program: String, args: Vec<String> },
    /// Create the utun device `address -> peer`; the reply carries its fd and name.
    OpenUtun { address: Ipv4Addr, peer: Ipv4Addr, mtu: u16 },
    /// Bind a UDP socket on a privileged port; the reply carries its fd.
    BindUdp { addr: SocketAddr },
    /// The DNS journal, which must belong to root (`sysnet::DnsJournal`).
    Journal(JournalOp),
    /// Other processes' sockets, pids and paths, which only root sees (`process::Query`).
    Processes(crate::process::Query),
    /// A raw ICMP (or ICMPv6) socket for DIRECT queries other than Echo; the reply carries its
    /// fd. The core already holds the utun, so this gives it nothing it could not send anyway.
    RawIcmp { v6: bool },
    /// The system's default resolver through the core's own utun (docs/design-notes.md
    /// “认证网络与系统 DNS”): a temporary configd key of netops' session, gone when netops is.
    /// No servers removes it. Physical services' DNS is never changed.
    TunnelDns { interface: String, servers: Vec<IpAddr> },
    /// While the network wants a web login (`netstate` decides): what the kill switch lets
    /// leave besides the core, in the sub-anchor it mounts (`CAPTIVE_ANCHOR`). `None` clears it.
    /// netops writes only its own template from checked addresses (`captive_rules`).
    CaptivePass(Option<CaptivePass>),
}

/// The kill switch's sub-anchor for a web login (SluiceHelper `KillSwitch.rules` mounts it
/// as `anchor "captive"` before its final block).
pub const CAPTIVE_ANCHOR: &str = "com.apple/250.SluiceGuard/captive";

/// What a web login needs to leave this Mac while the kill switch holds everything else
/// (docs/design-notes.md “认证网络与断网保护”): the system's own check (`captiveagent`, its own
/// account) and the login page the network showed. Nothing a person's apps send to anywhere
/// else, so a guarded service never leaves from the real address.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CaptivePass {
    /// The physical interface the network is on (`en0`).
    pub interface: String,
    /// The login page's addresses: those that answered the web-login check with a login page
    /// and those its redirect named, resolved through the network's own DNS. Ports 80 and 443.
    pub portal: Vec<IpAddr>,
    /// The network's own DNS servers, for `mDNSResponder`'s lookups scoped to the interface
    /// (the login window and `captiveagent` resolve through them). Port 53.
    pub dns: Vec<IpAddr>,
}

/// The pf rules for `pass`, or why it is refused: an interface name, at most eight login page
/// and four DNS addresses, each a single unicast address. `captiveagent` and `mdns` are the
/// two system accounts' ids (`_captiveagent`, `_mdnsresponder`); a missing one adds no rule.
pub fn captive_rules(pass: &CaptivePass, captiveagent: Option<u32>, mdns: Option<u32>) -> Result<String> {
    let name = &pass.interface;
    ensure!(!name.is_empty() && name.len() <= 15 && name.bytes().all(|b| b.is_ascii_alphanumeric()) && !name.starts_with("utun") && !name.starts_with("lo"),
            "not a physical interface: {name:?}");
    ensure!(!pass.portal.is_empty() && pass.portal.len() <= 8, "one to eight login page addresses");
    ensure!(pass.dns.len() <= 4, "at most four DNS servers");
    for ip in pass.portal.iter().chain(&pass.dns) {
        let single = match ip {
            IpAddr::V4(v4) => !(v4.is_unspecified() || v4.is_loopback() || v4.is_multicast() || v4.is_broadcast()
                || (v4.octets()[0] == 198 && v4.octets()[1] & 0xfe == 18)),
            IpAddr::V6(v6) => !(v6.is_unspecified() || v6.is_loopback() || v6.is_multicast()),
        };
        ensure!(single, "not a single host address: {ip}");
    }
    let list = |ips: &[IpAddr]| ips.iter().map(|ip| ip.to_string()).collect::<Vec<_>>().join(", ");
    let mut rules = String::from("# Sluice: a web login while the kill switch is on (netops, from the core's verdict).\n");
    if let Some(uid) = captiveagent {
        rules += &format!("pass out quick on {name} proto tcp to any port {{ 80, 443 }} user {uid} flags any no state\n");
    }
    rules += &format!("pass out quick on {name} proto tcp to {{ {} }} port {{ 80, 443 }} flags any no state\n", list(&pass.portal));
    if let (Some(uid), false) = (mdns, pass.dns.is_empty()) {
        rules += &format!("pass out quick on {name} proto {{ tcp, udp }} to {{ {} }} port 53 user {uid} flags any no state\n", list(&pass.dns));
    }
    Ok(rules)
}

/// A system account's id, if this Mac has it.
fn account_id(name: &str) -> Option<u32> {
    let name = std::ffi::CString::new(name).ok()?;
    // SAFETY: getpwnam takes a NUL-terminated name; its result is read at once.
    let entry = unsafe { libc::getpwnam(name.as_ptr()) };
    (!entry.is_null()).then(|| unsafe { (*entry).pw_uid })
}

/// Loads (`Some`) or clears (`None`) the web-login sub-anchor on this Mac (root).
pub fn captive_pf_local(rules: Option<&str>) -> Result<()> {
    use std::process::{Command, Stdio};
    let mut command = Command::new("/sbin/pfctl");
    command.args(["-a", CAPTIVE_ANCHOR]).stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::piped());
    match rules { Some(_) => { command.args(["-f", "-"]); } None => { command.args(["-F", "rules"]); } }
    let mut child = command.spawn().context("run pfctl")?;
    if let (Some(text), Some(mut stdin)) = (rules, child.stdin.take()) { stdin.write_all(text.as_bytes())?; }
    let output = child.wait_with_output()?;
    ensure!(output.status.success(), "pfctl: {}", String::from_utf8_lossy(&output.stderr).trim());
    Ok(())
}

/// What a core that runs as a user asks of the DNS journal netops keeps for it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum JournalOp {
    /// Take the journal lock; netops keeps it until it exits.
    Lock,
    /// The journal's text, as JSON (`null` when there is none).
    Read,
    /// Write a new journal; there must be none.
    Write { text: String },
    /// Remove the journal if it is still `generation`.
    Clear { generation: String },
}

#[derive(Debug, Serialize, Deserialize)]
struct Request { id: u64, op: Op }

#[derive(Debug, Serialize, Deserialize)]
struct Reply { id: u64, result: std::result::Result<String, String>, fd: bool }

/// A plain socket for one of the core's own connections (`egress_socket`), on its own
/// channel so a route command or a process scan never holds up a connection.
#[derive(Debug, Serialize, Deserialize)]
struct SocketRequest { id: u64, v6: bool, udp: bool }

// ------------------------------------------------------------------ classification

/// Whether `program args` changes the system (and so needs root), as opposed to reading it.
pub fn is_change(program: &str, args: &[&str]) -> bool {
    match program.rsplit('/').next().unwrap_or(program) {
        "route" => args.iter().any(|a| matches!(*a, "add" | "delete" | "change")),
        "ifconfig" => args.len() > 1,
        "networksetup" => args.first().is_some_and(|a| a.starts_with("-set")),
        "sysctl" => args.contains(&"-w"),
        _ => false,
    }
}

fn interface_name(name: &str) -> bool {
    let letters = name.trim_end_matches(|c: char| c.is_ascii_digit());
    (2..=8).contains(&letters.len()) && letters.chars().all(|c| c.is_ascii_lowercase()) && name.len() > letters.len() && name.len() <= 15
}

fn address(text: &str) -> bool {
    text.split('%').next().unwrap_or(text).parse::<IpAddr>().is_ok()
}

fn network(text: &str) -> bool {
    match text.split_once('/') {
        Some((ip, prefix)) => address(ip) && prefix.parse::<u8>().is_ok_and(|p| p <= 128),
        None => address(text),
    }
}

/// Whether netops may run `program args`. `own_utun` is the utun it created, if any: routes
/// and addresses on a utun are only allowed on that one.
pub fn check(program: &str, args: &[String], own_utun: Option<&str>) -> Result<()> {
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let utun_ok = |name: &str| -> Result<()> {
        ensure!(!name.starts_with("utun") || own_utun == Some(name), "{name} is not the tunnel this core opened");
        Ok(())
    };
    match program {
        "route" => {
            let mut rest = args.as_slice();
            ensure!(rest.first() == Some(&"-n"), "route must not resolve names (-n)");
            rest = &rest[1..];
            let verb = *rest.first().ok_or_else(|| anyhow!("route needs a verb"))?;
            ensure!(matches!(verb, "add" | "delete" | "change"), "route {verb} is not allowed");
            rest = &rest[1..];
            let family = rest.first().copied().filter(|a| matches!(*a, "-inet" | "-inet6"));
            if family.is_some() { rest = &rest[1..]; }
            let mut scope = None;
            if rest.first() == Some(&"-ifscope") {
                let name = *rest.get(1).ok_or_else(|| anyhow!("-ifscope needs an interface"))?;
                ensure!(interface_name(name), "bad interface {name:?}");
                utun_ok(name)?;
                scope = Some(name);
                rest = &rest[2..];
            }
            ensure!(rest.first() == Some(&"-net"), "route must name a network (-net)");
            let dest = *rest.get(1).ok_or_else(|| anyhow!("-net needs a destination"))?;
            ensure!(dest == "default" || network(dest), "bad destination {dest:?}");
            // The unscoped default route is the Mac's own; the core only adds scoped ones.
            ensure!(dest != "default" || scope.is_some(), "the unscoped default route is not changed");
            rest = &rest[2..];
            match rest {
                [] => ensure!(verb == "delete", "route {verb} needs a gateway or interface"),
                ["-interface", name] => { ensure!(interface_name(name), "bad interface {name:?}"); utun_ok(name)?; }
                // IPv6 holds and replacement barriers: only these fixed networks, explicitly
                // IPv6, on the tunnel this core opened, as a blackhole.
                ["-interface", name, "-blackhole"] => {
                    ensure!(name.starts_with("utun"), "a blackhole route is only for the tunnel");
                    utun_ok(name)?;
                    ensure!(family == Some("-inet6") && matches!(verb,"add"|"change") && scope.is_none() && (crate::sysnet::HELD_IPV6.contains(&dest) || crate::sysnet::IPV6_BARRIER.contains(&dest)),
                            "a blackhole route is only for holding IPv6 back");
                }
                [gateway] => ensure!(address(gateway), "bad gateway {gateway:?}"),
                _ => bail!("unexpected route arguments {rest:?}"),
            }
            Ok(())
        }
        "ifconfig" => match args.as_slice() {
            [name, "inet6", addr, "prefixlen", prefix] => {
                ensure!(name.starts_with("utun") && own_utun == Some(*name), "{name} is not the tunnel this core opened");
                ensure!(address(addr) && prefix.parse::<u8>().is_ok_and(|p| p <= 128), "bad address {addr}/{prefix}");
                Ok(())
            }
            // IPv6 following the network (`sysnet::Ipv6Mode`) swaps the tunnel's address.
            [name, "inet6", addr, "delete"] => {
                ensure!(name.starts_with("utun") && own_utun == Some(*name), "{name} is not the tunnel this core opened");
                ensure!(address(addr), "bad address {addr}");
                Ok(())
            }
            _ => bail!("ifconfig {args:?} is not allowed"),
        },
        "networksetup" => match args.as_slice() {
            ["-setdnsservers", service, servers @ ..] if !servers.is_empty() => {
                ensure!(!service.is_empty() && !service.chars().any(char::is_control), "bad service name");
                ensure!(servers == ["Empty"] || servers.iter().all(|s| address(s)), "DNS servers must be addresses or Empty");
                Ok(())
            }
            _ => bail!("networksetup {args:?} is not allowed"),
        },
        "/usr/sbin/sysctl" | "sysctl" => match args.as_slice() {
            ["-w", setting] => {
                let (key, value) = setting.split_once('=').ok_or_else(|| anyhow!("bad sysctl setting"))?;
                ensure!(matches!(key, "net.inet.ip.forwarding" | "net.inet6.ip6.forwarding") && matches!(value, "0" | "1"),
                    "sysctl {setting} is not allowed");
                Ok(())
            }
            _ => bail!("sysctl {args:?} is not allowed"),
        },
        other => bail!("{other} is not a privileged operation"),
    }
}

// ------------------------------------------------------------------ framing with descriptors

/// Writes one frame (u32 length + JSON), with `fd` attached to its first byte.
fn send(stream: &UnixStream, message: &impl Serialize, fd: Option<RawFd>) -> Result<()> {
    let body = serde_json::to_vec(message)?;
    let mut frame = (body.len() as u32).to_be_bytes().to_vec();
    frame.extend_from_slice(&body);
    let mut sent = 0;
    if let Some(fd) = fd {
        sent = send_with_fd(stream, &frame, fd)?;
    }
    (&*stream).write_all(&frame[sent..])?;
    Ok(())
}

fn send_with_fd(stream: &UnixStream, data: &[u8], fd: RawFd) -> std::io::Result<usize> {
    unsafe {
        let mut iov = libc::iovec { iov_base: data.as_ptr() as *mut _, iov_len: data.len() };
        let space = libc::CMSG_SPACE(std::mem::size_of::<RawFd>() as u32) as usize;
        let mut control = vec![0u64; space.div_ceil(8)];
        let mut msg: libc::msghdr = std::mem::zeroed();
        msg.msg_iov = &mut iov;
        msg.msg_iovlen = 1;
        msg.msg_control = control.as_mut_ptr() as *mut _;
        msg.msg_controllen = space as _;
        let cmsg = libc::CMSG_FIRSTHDR(&msg);
        (*cmsg).cmsg_level = libc::SOL_SOCKET;
        (*cmsg).cmsg_type = libc::SCM_RIGHTS;
        (*cmsg).cmsg_len = libc::CMSG_LEN(std::mem::size_of::<RawFd>() as u32) as _;
        std::ptr::write_unaligned(libc::CMSG_DATA(cmsg) as *mut RawFd, fd);
        loop {
            let n = libc::sendmsg(stream.as_raw_fd(), &msg, 0);
            if n >= 0 { return Ok(n as usize); }
            let e = std::io::Error::last_os_error();
            if e.kind() != std::io::ErrorKind::Interrupted { return Err(e); }
        }
    }
}

/// Reads one frame and the descriptor that came with it, if any.
fn receive<T: for<'de> Deserialize<'de>>(stream: &UnixStream) -> Result<(T, Option<OwnedFd>)> {
    receive_frame(stream).map_err(|e| e.error)
}

/// Why a frame could not be read. `lost`: part of it was consumed, or the channel ended, so
/// the stream no longer starts at a frame; otherwise the frame that failed was either left
/// whole (nothing read) or consumed whole, and the next one is intact.
struct FrameError { lost: bool, error: anyhow::Error }

fn receive_frame<T: for<'de> Deserialize<'de>>(stream: &UnixStream) -> std::result::Result<(T, Option<OwnedFd>), FrameError> {
    let clean = |error: anyhow::Error| FrameError { lost: false, error };
    let lost = |error: anyhow::Error| FrameError { lost: true, error };
    let mut length = [0u8; 4];
    let (mut got, fd) = recv_with_fd(stream, &mut length).map_err(|e| clean(e.into()))?;
    if got == 0 { return Err(lost(anyhow!("privileged channel closed"))); }
    while got < 4 {
        let n = read_retrying(stream, &mut length[got..]).map_err(|e| lost(e.into()))?;
        if n == 0 { return Err(lost(anyhow!("privileged channel closed"))); }
        got += n;
    }
    let length = u32::from_be_bytes(length) as usize;
    if length > 1024 * 1024 { return Err(lost(anyhow!("privileged message too large"))); }
    let mut body = vec![0u8; length];
    (&*stream).read_exact(&mut body).map_err(|e| lost(e.into()))?;
    // The whole frame is read: whatever is wrong with it now leaves the next one intact.
    let fd = fd.map_err(|e| clean(anyhow!("descriptor that came with a reply: {e}")))?;
    let message = serde_json::from_slice(&body).map_err(|e| clean(e.into()))?;
    Ok((message, fd))
}

fn read_retrying(stream: &UnixStream, buf: &mut [u8]) -> std::io::Result<usize> {
    loop {
        match (&*stream).read(buf) {
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            other => return other,
        }
    }
}

/// One `recvmsg`: the bytes read, and the descriptor that came with them. An error of the
/// call itself means nothing was read; a descriptor that cannot be kept is reported in the
/// inner result, after the bytes were taken, so the caller can still finish the frame.
fn recv_with_fd(stream: &UnixStream, buf: &mut [u8]) -> std::io::Result<(usize, std::io::Result<Option<OwnedFd>>)> {
    unsafe {
        let mut iov = libc::iovec { iov_base: buf.as_mut_ptr() as *mut _, iov_len: buf.len() };
        let space = libc::CMSG_SPACE(std::mem::size_of::<RawFd>() as u32) as usize;
        let mut control = vec![0u64; space.div_ceil(8)];
        let mut msg: libc::msghdr = std::mem::zeroed();
        msg.msg_iov = &mut iov;
        msg.msg_iovlen = 1;
        msg.msg_control = control.as_mut_ptr() as *mut _;
        msg.msg_controllen = space as _;
        let n = loop {
            let n = libc::recvmsg(stream.as_raw_fd(), &mut msg, 0);
            if n >= 0 { break n; }
            let e = std::io::Error::last_os_error();
            if e.kind() != std::io::ErrorKind::Interrupted { return Err(e); }
        };
        let mut fd = Ok(None);
        let cmsg = libc::CMSG_FIRSTHDR(&msg);
        // Only a whole descriptor is taken (a short message would read the zeroed buffer as
        // descriptor 0), and it is closed on exec at once: the core runs system commands, which
        // must not inherit a tunnel or a socket. A number that is already not open is not
        // taken either, so dropping it cannot close whatever reuses that number.
        if !cmsg.is_null() && (*cmsg).cmsg_level == libc::SOL_SOCKET && (*cmsg).cmsg_type == libc::SCM_RIGHTS
            && (*cmsg).cmsg_len as usize >= libc::CMSG_LEN(std::mem::size_of::<RawFd>() as u32) as usize {
            let raw = std::ptr::read_unaligned(libc::CMSG_DATA(cmsg) as *const RawFd);
            fd = if libc::fcntl(raw, libc::F_SETFD, libc::FD_CLOEXEC) == 0 { Ok(Some(OwnedFd::from_raw_fd(raw))) } else { Err(std::io::Error::last_os_error()) };
        }
        Ok((n as usize, fd))
    }
}

// ------------------------------------------------------------------ netops (root side)

pub type ExecFn = Box<dyn Fn(&str, &[String]) -> Result<String> + Send>;
pub type OpenUtunFn = Box<dyn Fn(Ipv4Addr, Ipv4Addr, u16) -> Result<(OwnedFd, String)> + Send>;
pub type BindUdpFn = Box<dyn Fn(SocketAddr) -> Result<OwnedFd> + Send>;
/// Publishes (Some) or removes (None) the tunnel's DNS key.
pub type TunnelDnsFn = Box<dyn Fn(Option<(&str, &[IpAddr])>) -> Result<()> + Send>;
/// Loads (Some rules) or clears (None) the kill switch's web-login sub-anchor.
pub type CaptivePfFn = Box<dyn Fn(Option<&str>) -> Result<()> + Send>;

/// How netops carries out a checked operation: the real system, or a test's stand-in.
pub struct Host {
    pub exec: ExecFn,
    pub open_utun: OpenUtunFn,
    pub bind_udp: BindUdpFn,
    pub journal: crate::sysnet::DnsJournal,
    pub tunnel_dns: TunnelDnsFn,
    pub captive_pf: CaptivePfFn,
}

impl Host {
    /// The real system, for `sluice netops`.
    pub fn system() -> Self {
        Host {
            exec: Box::new(|program, args| {
                let args: Vec<&str> = args.iter().map(String::as_str).collect();
                crate::sysnet::run_local(program, &args)
            }),
            open_utun: Box::new(open_utun_local),
            bind_udp: Box::new(|addr| {
                let socket = std::net::UdpSocket::bind(addr).with_context(|| format!("bind {addr}"))?;
                Ok(OwnedFd::from(socket))
            }),
            journal: crate::sysnet::DnsJournal::system(),
            tunnel_dns: Box::new(crate::sysnet::tunnel_dns_local),
            captive_pf: Box::new(captive_pf_local),
        }
    }
}

/// Written to stderr, which SluiceHelper keeps in the core log: netops has no logger.
fn report(message: std::fmt::Arguments) {
    let _ = writeln!(std::io::stderr(), "sluice netops: {message}");
}

/// A route netops added for its core, by what `route delete` needs to remove it.
#[derive(Clone, Debug, PartialEq, Eq)]
struct RouteKey { inet6: bool, scope: Option<String>, dest: String }

impl RouteKey {
    /// The verb and route of an already checked `route` command.
    fn parse(args: &[String]) -> Option<(&str, RouteKey)> {
        let mut rest = args.get(1..)?;
        let verb = rest.first()?.as_str();
        rest = &rest[1..];
        let mut inet6 = false;
        if let Some(family) = rest.first().filter(|a| matches!(a.as_str(), "-inet" | "-inet6")) {
            inet6 = family == "-inet6";
            rest = &rest[1..];
        }
        let mut scope = None;
        if rest.first().map(String::as_str) == Some("-ifscope") {
            scope = Some(rest.get(1)?.clone());
            rest = &rest[2..];
        }
        (rest.first().map(String::as_str) == Some("-net")).then_some(())?;
        Some((verb, RouteKey { inet6, scope, dest: rest.get(1)?.clone() }))
    }

    fn delete(&self) -> Vec<String> {
        let mut args = vec!["-n".to_string(), "delete".into()];
        if self.inet6 { args.push("-inet6".into()); }
        if let Some(scope) = &self.scope { args.extend(["-ifscope".to_string(), scope.clone()]); }
        args.extend(["-net".to_string(), self.dest.clone()]);
        args
    }
}

/// What netops changed for its core and the core has not put back yet. A core that ends
/// without cleaning up (a crash, the 8 s exit deadline) leaves this for netops to undo.
#[derive(Default)]
struct Ledger {
    routes: Vec<RouteKey>,
    /// The tunnel's DNS key is published.
    tunnel_dns: bool,
    /// Forwarding keys with the value each had before the core first changed it.
    forwarding: Vec<(String, String)>,
    /// The web-login pass is loaded: a core that is gone no longer vouches for the network.
    captive: bool,
}

impl Ledger {
    fn route_done(&mut self, args: &[String]) {
        let Some((verb, key)) = RouteKey::parse(args) else { return };
        match verb {
            "add" if !self.routes.contains(&key) => self.routes.push(key),
            "delete" => self.routes.retain(|k| *k != key),
            _ => {}
        }
    }

    /// Runs `sysctl -w key=value`, remembering the value the key had before the first change.
    fn set_forwarding(&mut self, host: &Host, args: &[String]) -> Result<String> {
        let (key, value) = args[1].split_once('=').ok_or_else(|| anyhow!("bad sysctl setting"))?;
        let previous = match self.forwarding.iter().find(|(k, _)| k == key) {
            Some((_, previous)) => previous.clone(),
            None => (host.exec)("/usr/sbin/sysctl", &["-n".into(), key.into()])?.trim().to_string(),
        };
        let output = (host.exec)("/usr/sbin/sysctl", args)?;
        self.forwarding.retain(|(k, _)| k != key);
        if value != previous { self.forwarding.push((key.to_string(), previous)); }
        Ok(output)
    }

    /// Puts back what the core left: DNS first (nothing resolves while it points at the
    /// stopped fake-IP listener), then forwarding, then routes, newest first.
    fn undo(&mut self, host: &Host, journal_held: bool) {
        if std::mem::take(&mut self.captive) {
            report(format_args!("the core ended with a web-login pass; clearing it"));
            if let Err(e) = (host.captive_pf)(None) { report(format_args!("clear the web-login pass: {e:#}")); }
        }
        if std::mem::take(&mut self.tunnel_dns) {
            report(format_args!("the core ended without removing its DNS; removing it"));
            if let Err(e) = (host.tunnel_dns)(None) { report(format_args!("remove the tunnel's DNS: {e:#}")); }
        }
        if journal_held {
            if let Ok(Some(text)) = host.journal.read() {
                report(format_args!("the core ended without restoring DNS; restoring it"));
                let mut all = true;
                for (service, servers) in crate::sysnet::parse_dns_journal(&text) {
                    let mut args = vec!["-setdnsservers".to_string(), service.clone()];
                    if servers.is_empty() { args.push("Empty".into()); } else { args.extend(servers); }
                    let result = (host.exec)("networksetup", &args).or_else(|_| {
                        std::thread::sleep(std::time::Duration::from_millis(300));
                        (host.exec)("networksetup", &args)
                    });
                    if let Err(e) = result { all = false; report(format_args!("restore DNS for {service}: {e:#}; journal kept")); }
                }
                if all { host.journal.clear(&text); }
            }
        }
        for (key, previous) in self.forwarding.drain(..).rev() {
            if let Err(e) = (host.exec)("/usr/sbin/sysctl", &["-w".into(), format!("{key}={previous}")]) {
                report(format_args!("restore {key}: {e:#}"));
            }
        }
        if !self.routes.is_empty() { report(format_args!("removing {} routes the core left", self.routes.len())); }
        for route in self.routes.drain(..).rev() {
            if let Err(e) = (host.exec)("route", &route.delete()) { report(format_args!("remove route {}: {e:#}", route.dest)); }
        }
    }
}

/// A journal netops writes for a core: one line per service, a name without control
/// characters and only addresses after it, as recovery will pass them to `networksetup`.
fn check_journal(text: &str) -> Result<()> {
    for line in text.lines() {
        let mut parts = line.split('\t');
        let service = parts.next().unwrap_or_default();
        ensure!(!service.is_empty() && !service.chars().any(char::is_control), "bad service name in the DNS journal");
        ensure!(parts.filter(|s| !s.is_empty()).all(address), "the DNS journal holds something other than addresses");
    }
    Ok(())
}

/// Serves one core until it closes the channel. The utun it opened stays open here as well,
/// so it lasts until netops exits (and the routes on it with it).
pub fn serve(stream: UnixStream, host: Host) -> Result<()> {
    let mut own_utun: Option<(String, OwnedFd)> = None;
    let mut journal_lock: Option<std::fs::File> = None;
    let mut ledger = Ledger::default();
    loop {
        let request: Request = match receive(&stream) {
            Ok((request, _)) => request,
            Err(_) => break,
        };
        let mut fd: Option<OwnedFd> = None;
        let result = (|| -> Result<String> {
            match request.op {
                Op::Exec { program, args } => {
                    check(&program, &args, own_utun.as_ref().map(|(name, _)| name.as_str()))?;
                    if program.ends_with("sysctl") { return ledger.set_forwarding(&host, &args); }
                    let output = (host.exec)(&program, &args)?;
                    if program == "route" { ledger.route_done(&args); }
                    Ok(output)
                }
                Op::Processes(query) => crate::process::answer(query),
                Op::RawIcmp { v6 } => {
                    use socket2::{Domain, Protocol, Socket, Type};
                    let socket = if v6 { Socket::new(Domain::IPV6, Type::RAW, Some(Protocol::ICMPV6)) }
                        else { Socket::new(Domain::IPV4, Type::RAW, Some(Protocol::ICMPV4)) }.context("open a raw ICMP socket")?;
                    fd = Some(OwnedFd::from(socket));
                    Ok(String::new())
                }
                Op::Journal(op) => {
                    if op == JournalOp::Lock {
                        if journal_lock.is_none() { journal_lock = Some(host.journal.lock()?); }
                        return Ok(String::new());
                    }
                    ensure!(journal_lock.is_some(), "the DNS journal is not locked");
                    match op {
                        JournalOp::Lock => unreachable!(),
                        JournalOp::Read => Ok(serde_json::to_string(&host.journal.read()?)?),
                        JournalOp::Write { text } => { check_journal(&text)?; host.journal.write(&text).map(|_| String::new()) }
                        JournalOp::Clear { generation } => Ok(host.journal.clear(&generation).to_string()),
                    }
                }
                Op::OpenUtun { address, peer, mtu } => {
                    ensure!(own_utun.is_none(), "this core already has its tunnel");
                    let (device, name) = (host.open_utun)(address, peer, mtu)?;
                    fd = Some(device.try_clone()?);
                    own_utun = Some((name.clone(), device));
                    Ok(name)
                }
                Op::TunnelDns { interface, servers } => {
                    let own = own_utun.as_ref().map(|(name, _)| name.as_str());
                    ensure!(own == Some(interface.as_str()), "DNS only on this core's own tunnel");
                    ensure!(servers.len() <= 4, "at most four DNS servers");
                    if servers.is_empty() {
                        (host.tunnel_dns)(None)?;
                        ledger.tunnel_dns = false;
                    } else {
                        (host.tunnel_dns)(Some((&interface, &servers)))?;
                        ledger.tunnel_dns = true;
                    }
                    Ok(String::new())
                }
                Op::CaptivePass(pass) => {
                    match pass {
                        Some(pass) => {
                            let rules = captive_rules(&pass, account_id("_captiveagent"), account_id("_mdnsresponder"))?;
                            (host.captive_pf)(Some(&rules))?;
                            ledger.captive = true;
                        }
                        None => { (host.captive_pf)(None)?; ledger.captive = false; }
                    }
                    Ok(String::new())
                }
                Op::BindUdp { addr } => {
                    ensure!(addr.port() == 53, "only the DNS port is bound here");
                    fd = Some((host.bind_udp)(addr)?);
                    Ok(String::new())
                }
            }
        })();
        if let Err(e) = &result { report(format_args!("refused or failed: {e:#}")); }
        let reply = Reply { id: request.id, result: result.map_err(|e| format!("{e:#}")), fd: fd.is_some() };
        if send(&stream, &reply, fd.as_ref().map(AsRawFd::as_raw_fd)).is_err() { break; }
    }
    // The core is gone. Whatever it did not put back, netops does, before the utun closes.
    ledger.undo(&host, journal_lock.is_some());
    drop(own_utun);
    drop(journal_lock);
    Ok(())
}

/// netops's answer to `egress_socket`: an unbound, unconnected TCP or UDP socket, nothing
/// else (no address, no option), until the core closes the channel.
///
/// netops runs with the effective group [`CORE_GID`] (its user stays root, see `split`), and a
/// socket keeps its creating process's credentials, so the kill switch, which refuses every
/// account but passes that group, lets the core's connections through and no other root
/// process's. Root as the user keeps the exemption from Local Network privacy.
pub fn serve_sockets(stream: UnixStream) {
    use socket2::{Domain, Socket, Type};
    while let Ok((request, _)) = receive::<SocketRequest>(&stream) {
        let socket = Socket::new(if request.v6 { Domain::IPV6 } else { Domain::IPV4 }, if request.udp { Type::DGRAM } else { Type::STREAM }, None);
        let (result, fd) = match socket {
            Ok(socket) => (Ok(String::new()), Some(OwnedFd::from(socket))),
            Err(e) => { report(format_args!("could not create a socket: {e}")); (Err(e.to_string()), None) }
        };
        let reply = Reply { id: request.id, result, fd: fd.is_some() };
        if send(&stream, &reply, fd.as_ref().map(AsRawFd::as_raw_fd)).is_err() { break; }
    }
}

fn open_utun_local(address: Ipv4Addr, peer: Ipv4Addr, mtu: u16) -> Result<(OwnedFd, String)> {
    use std::os::fd::IntoRawFd;
    let mut c = tun::Configuration::default();
    c.address(address).destination(peer).netmask((255, 255, 255, 255)).mtu(mtu).up();
    let device = tun::create(&c).map_err(|e| anyhow!("create TUN device: {e}"))?;
    use tun::AbstractDevice;
    let name = device.tun_name()?;
    let fd = device.into_raw_fd();
    Ok((unsafe { OwnedFd::from_raw_fd(fd) }, name))
}

// ------------------------------------------------------------------ the core's side

/// The core's end of a channel to netops. Requests carry rising ids and netops answers each
/// in order, so the replies still unread are always those of the earliest requests.
struct Remote {
    stream: Mutex<UnixStream>,
    next: std::sync::atomic::AtomicU64,
    /// Set once the stream no longer starts at a frame; nothing after that can be trusted.
    lost: std::sync::atomic::AtomicBool,
    /// Whether losing the framing ends the core (true outside tests): its connections, DNS
    /// and route changes all go through these channels, and it cannot open them again.
    exit_when_lost: bool,
}

impl Remote {
    fn new(stream: UnixStream, exit_when_lost: bool) -> Self {
        Remote { stream: Mutex::new(stream), next: 0.into(), lost: false.into(), exit_when_lost }
    }

    fn lose(&self, error: anyhow::Error) -> anyhow::Error {
        self.lost.store(true, std::sync::atomic::Ordering::Relaxed);
        let error = error.context("the channel to netops lost its framing");
        if self.exit_when_lost {
            let _ = writeln!(std::io::stderr(), "error: {error:#}; the core stops");
            std::process::exit(1);
        }
        error
    }
}

static REMOTE: OnceLock<Remote> = OnceLock::new();
static SOCKETS: OnceLock<Remote> = OnceLock::new();

/// Sends privileged operations to netops over `fd` (a connected Unix socket) from now on.
pub fn connect(fd: RawFd) -> Result<()> {
    let stream = unsafe { UnixStream::from_raw_fd(fd) };
    REMOTE.set(Remote::new(stream, true)).map_err(|_| anyhow!("already connected to netops"))
}

/// Whether privileged operations go to netops (the core itself is not root).
pub fn remote() -> bool { REMOTE.get().is_some() }

fn call(op: Op) -> Result<(String, Option<OwnedFd>)> {
    let remote = REMOTE.get().ok_or_else(|| anyhow!("not connected to netops"))?;
    exchange(remote, |id| Request { id, op })
}

/// One request and its reply on `remote`'s channel.
///
/// A call whose read failed before its reply began leaves that reply in the channel. The next
/// call reads past it (closing any descriptor it carried) to its own, so one failed read stays
/// one failed call; once taking each reply as the next call's own made every later call fail
/// until the core was restarted (2026-12-05). A reply to a request not yet
/// made, or a frame read only in part, means the framing is gone: see `Remote::lose`.
fn exchange<R: Serialize>(remote: &Remote, request: impl FnOnce(u64) -> R) -> Result<(String, Option<OwnedFd>)> {
    let stream = remote.stream.lock();
    ensure!(!remote.lost.load(std::sync::atomic::Ordering::Relaxed), "the channel to netops lost its framing");
    let id = remote.next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    // Only whole writes leave a frame boundary behind, and `write_all` gives no count.
    send(&stream, &request(id), None).map_err(|e| remote.lose(e.context(format!("send request {id}"))))?;
    loop {
        let (reply, fd): (Reply, Option<OwnedFd>) = match receive_frame(&stream) {
            Ok(frame) => frame,
            Err(FrameError { lost: true, error }) => return Err(remote.lose(error.context(format!("read the reply to {id}")))),
            Err(FrameError { error, .. }) => return Err(error.context(format!("read the reply to {id} from netops"))),
        };
        if reply.id < id { continue; }
        if reply.id > id { return Err(remote.lose(anyhow!("netops answered request {} while {id} was waiting", reply.id))); }
        let output = reply.result.map_err(|e| anyhow!("netops: {e}"))?;
        ensure!(reply.fd == fd.is_some(), "netops reply and descriptor disagree");
        return Ok((output, fd));
    }
}

/// Runs a system-changing network tool: here when root, else through netops.
pub fn exec(program: &str, args: &[&str], local: impl FnOnce() -> Result<String>) -> Result<String> {
    if !remote() { return local(); }
    call(Op::Exec { program: program.to_string(), args: args.iter().map(|a| a.to_string()).collect() }).map(|(out, _)| out)
}

/// The utun device for enhanced mode: from netops when not root (fd and name), else `None`
/// so the caller creates it itself.
pub fn open_utun(address: Ipv4Addr, peer: Ipv4Addr, mtu: u16) -> Result<Option<(OwnedFd, String)>> {
    if !remote() { return Ok(None); }
    let (name, fd) = call(Op::OpenUtun { address, peer, mtu })?;
    Ok(Some((fd.ok_or_else(|| anyhow!("netops sent no tunnel"))?, name)))
}

/// Publishes (servers) or removes (none) the system's DNS through `interface`: here when
/// root, else through netops. See `Op::TunnelDns`.
pub fn tunnel_dns(interface: &str, servers: &[IpAddr]) -> Result<()> {
    if !remote() {
        return crate::sysnet::tunnel_dns_local((!servers.is_empty()).then_some((interface, servers)));
    }
    call(Op::TunnelDns { interface: interface.to_string(), servers: servers.to_vec() }).map(|_| ())
}

/// Sets (`Some`) or clears (`None`) the kill switch's web-login pass: through netops, or
/// here when this core is root; a core that is neither (the CLI as a user, the Network
/// Extension) has no kill switch to open and does nothing.
pub fn captive_pass(pass: Option<CaptivePass>) -> Result<()> {
    if remote() { return call(Op::CaptivePass(pass)).map(|_| ()); }
    // SAFETY: geteuid has no preconditions.
    if unsafe { libc::geteuid() } != 0 { return Ok(()); }
    match pass {
        Some(pass) => captive_pf_local(Some(&captive_rules(&pass, account_id("_captiveagent"), account_id("_mdnsresponder"))?)),
        None => captive_pf_local(None),
    }
}

/// A DNS journal operation in netops; only for a core connected to it.
pub fn journal(op: JournalOp) -> Result<String> {
    call(Op::Journal(op)).map(|(out, _)| out)
}

/// Other processes as root sees them; only for a core connected to netops.
pub fn processes(query: crate::process::Query) -> Result<String> {
    call(Op::Processes(query)).map(|(out, _)| out)
}

/// A raw ICMP socket from netops when not root, else `None` (the caller opens it itself).
pub fn raw_icmp(v6: bool) -> Result<Option<OwnedFd>> {
    if !remote() { return Ok(None); }
    let (_, fd) = call(Op::RawIcmp { v6 })?;
    Ok(Some(fd.ok_or_else(|| anyhow!("netops sent no socket"))?))
}

/// A socket for one of the core's own connections: from netops when the core runs as a user,
/// else `None` (the caller creates it itself).
///
/// While a tunnel is up, macOS refuses connections to the local network (the router's DNS, a
/// NAS, a proxy server on the LAN) from sockets a user's process created: Local Network
/// privacy charges them to SluiceHelper, which cannot ask for that permission, and fails
/// them with EHOSTUNREACH. Sockets root created are exempt wherever they are used, as they
/// were before the core gave up root. Accepting from and answering LAN clients is not
/// affected, so listeners stay the core's. (Measured in the test VM on
/// 2026-11-28.) Every egress socket comes from here rather than only those for
/// "local" addresses: which addresses macOS counts as local is not something to guess.
pub fn egress_socket(v6: bool, udp: bool) -> Result<Option<OwnedFd>> {
    let Some(remote) = SOCKETS.get() else { return Ok(None) };
    let (_, fd) = exchange(remote, |id| SocketRequest { id, v6, udp })?;
    Ok(Some(fd.ok_or_else(|| anyhow!("netops sent no socket"))?))
}

/// A UDP socket on port 53 for gateway mode: from netops when not root, else `None`.
pub fn bind_dns(addr: SocketAddr) -> Result<Option<std::net::UdpSocket>> {
    if !remote() { return Ok(None); }
    let (_, fd) = call(Op::BindUdp { addr })?;
    Ok(Some(std::net::UdpSocket::from(fd.ok_or_else(|| anyhow!("netops sent no socket"))?)))
}

// ------------------------------------------------------------------ splitting a root core

/// The descriptors a core's user half gets from its netops: the channel, a pipe whose other
/// end only netops holds, so the core learns that netops is gone even when it is killed
/// outright, and the channel for its egress sockets.
const CHANNEL_FD: RawFd = 3;
const LIFE_FD: RawFd = 4;
/// The channel for the core's egress sockets (`egress_socket`).
const SOCKETS_FD: RawFd = 5;

/// The process SluiceHelper started: netops for a split core, else this one. `/v1/status`
/// reports it so the app's pid matches the one the helper gives it.
static LAUNCHER: OnceLock<u32> = OnceLock::new();

pub fn launcher_pid() -> u32 { LAUNCHER.get().copied().unwrap_or_else(std::process::id) }

/// The effective group of a core that runs as a user (`SluiceHelperInfo.coreGroup`). No group
/// record has it, so only root can give it to a process: SluiceHelper reads it from the core
/// netops started and lets that group's connections through the kill switch, which blocks
/// every other process of the same account.
pub const CORE_GID: libc::gid_t = 1_397_506_885;

/// The account a split core runs as: the owner of its profile.
struct Account { uid: libc::uid_t, gid: libc::gid_t, name: std::ffi::CString, home: std::ffi::OsString }

fn account(uid: libc::uid_t) -> Result<Account> {
    use std::os::unix::ffi::OsStrExt;
    unsafe {
        let pw = libc::getpwuid(uid);
        ensure!(!pw.is_null(), "no account for uid {uid}");
        let name = std::ffi::CStr::from_ptr((*pw).pw_name).to_owned();
        let home = std::ffi::OsStr::from_bytes(std::ffi::CStr::from_ptr((*pw).pw_dir).to_bytes()).to_owned();
        Ok(Account { uid, gid: (*pw).pw_gid, name, home })
    }
}

/// Called first in `main`, before any thread or runtime exists.
///
/// - `run --as-owner <profile>` as root, for a profile a user owns: this process becomes
///   netops and starts the core again as `run --netops-child <uid> <profile>`; it never returns.
///   For a root-owned profile (or not root) the core simply runs in this process.
/// - `run --netops-child <uid> <profile>`: gives up root for that account here, before
///   anything else runs; `run` then connects to netops (`connect_child`).
pub fn prepare(args: &[String]) {
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match args.as_slice() {
        ["run", "--as-owner", profile] if unsafe { libc::geteuid() } == 0 => {
            use std::os::unix::fs::MetadataExt;
            let owner = match std::fs::metadata(profile) {
                Ok(metadata) => metadata.uid(),
                Err(e) => { report(format_args!("read {profile}: {e}")); std::process::exit(1) }
            };
            if owner == 0 {
                // A root-owned profile: the core stays root in this process, in the core's
                // group like a split core, which the kill switch lets through.
                if unsafe { libc::setegid(CORE_GID) } != 0 { report(format_args!("setegid: {}", std::io::Error::last_os_error())); }
                return;
            }
            std::process::exit(match split(profile, owner) {
                Ok(code) => code,
                Err(e) => { report(format_args!("could not start the core as uid {owner}: {e:#}")); 1 }
            });
        }
        ["run", "--netops-child", uid, _] => {
            if let Err(e) = uid.parse::<libc::uid_t>().map_err(anyhow::Error::from).and_then(become_user) {
                let _ = writeln!(std::io::stderr(), "error: could not give up root: {e:#}");
                std::process::exit(1);
            }
        }
        _ => {}
    }
}

/// netops for a core that runs as `uid`: starts it, forwards stop signals to it, serves it,
/// and once it is gone puts back what it left. The exit status is the core's.
fn split(profile: &str, uid: libc::uid_t) -> Result<i32> {
    use std::os::unix::process::{CommandExt, ExitStatusExt};
    account(uid)?;
    let (ours, theirs) = UnixStream::pair()?;
    // Above the target numbers, so placing one never overwrites another.
    let raised = |fd: RawFd| -> Result<OwnedFd> {
        let new = unsafe { libc::fcntl(fd, libc::F_DUPFD_CLOEXEC, 10) };
        ensure!(new >= 0, "duplicate descriptor: {}", std::io::Error::last_os_error());
        Ok(unsafe { OwnedFd::from_raw_fd(new) })
    };
    let channel = raised(theirs.as_raw_fd())?;
    drop(theirs);
    let (sockets_ours, sockets_theirs) = UnixStream::pair()?;
    let sockets = raised(sockets_theirs.as_raw_fd())?;
    drop(sockets_theirs);
    let mut pipe = [0; 2];
    ensure!(unsafe { libc::pipe(pipe.as_mut_ptr()) } == 0, "pipe: {}", std::io::Error::last_os_error());
    let (pipe_read, life_write) = unsafe { (OwnedFd::from_raw_fd(pipe[0]), OwnedFd::from_raw_fd(pipe[1])) };
    unsafe { libc::fcntl(life_write.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC) };
    let life_read = raised(pipe_read.as_raw_fd())?;
    drop(pipe_read);
    // Blocked before the core exists, so no stop request is lost; the core sets up its own.
    let signals = unsafe {
        let mut set: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut set);
        for signal in [libc::SIGINT, libc::SIGTERM, libc::SIGHUP] { libc::sigaddset(&mut set, signal); }
        ensure!(libc::pthread_sigmask(libc::SIG_BLOCK, &set, std::ptr::null_mut()) == 0, "block signals");
        set
    };
    let (channel_fd, life_fd, sockets_fd) = (channel.as_raw_fd(), life_read.as_raw_fd(), sockets.as_raw_fd());
    let mut command = std::process::Command::new(std::env::current_exe()?);
    command.args(["run", "--netops-child", &uid.to_string(), profile]);
    unsafe {
        command.pre_exec(move || {
            // dup2 leaves the copies open across exec.
            if libc::dup2(channel_fd, CHANNEL_FD) < 0 || libc::dup2(life_fd, LIFE_FD) < 0 || libc::dup2(sockets_fd, SOCKETS_FD) < 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut core = command.spawn().context("start the core")?;
    // From here netops itself acts in the core's group (still as root): the egress sockets it
    // makes for the core carry the group the kill switch lets through (`serve_sockets`).
    // macOS records a socket's credentials from its process, not the creating thread.
    ensure!(unsafe { libc::setegid(CORE_GID) } == 0, "setegid: {}", std::io::Error::last_os_error());
    drop(channel);
    drop(life_read);
    drop(sockets);
    std::thread::spawn(move || serve_sockets(sockets_ours));
    let pid = core.id() as libc::pid_t;
    // A stop request for netops is one for the core: it restores the system through us.
    std::thread::spawn(move || loop {
        let mut signal = 0;
        if unsafe { libc::sigwait(&signals, &mut signal) } == 0 { unsafe { libc::kill(pid, signal) }; }
    });
    report(format_args!("core {pid} runs as uid {uid}"));
    serve(ours, Host::system())?;
    let status = core.wait()?;
    drop(life_write);
    Ok(status.code().unwrap_or_else(|| 128 + status.signal().unwrap_or(0)))
}

/// Gives up root for `uid`, with its groups and home, or fails without running anything.
/// The effective group is [`CORE_GID`]; the account's own groups stay as supplementary ones,
/// so its files are reached as before (and new files take their folder's group).
fn become_user(uid: libc::uid_t) -> Result<()> {
    ensure!(uid != 0, "a split core does not run as root");
    ensure!(unsafe { libc::geteuid() } == 0, "only root starts a split core");
    let account = account(uid)?;
    unsafe {
        ensure!(libc::getgrgid(CORE_GID).is_null(), "group {CORE_GID} exists; the kill switch could not tell the core apart");
        ensure!(libc::initgroups(account.name.as_ptr(), account.gid as libc::c_int) == 0, "initgroups: {}", std::io::Error::last_os_error());
        ensure!(libc::setgid(CORE_GID) == 0, "setgid: {}", std::io::Error::last_os_error());
        ensure!(libc::setuid(account.uid) == 0, "setuid: {}", std::io::Error::last_os_error());
        ensure!(libc::geteuid() == uid && libc::getegid() == CORE_GID && libc::setuid(0) != 0, "root was not given up");
    }
    std::env::set_var("HOME", &account.home);
    let name = account.name.to_string_lossy().into_owned();
    std::env::set_var("USER", &name);
    std::env::set_var("LOGNAME", &name);
    std::env::remove_var("SUDO_USER");
    Ok(())
}

/// The user half of a split core: connects to netops on its descriptors and ends when netops
/// does, since nothing it changed could be put back any more.
pub fn connect_child() -> Result<()> {
    for fd in [CHANNEL_FD, LIFE_FD, SOCKETS_FD] {
        ensure!(unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } == 0, "descriptor {fd} from netops is missing");
    }
    // No code may close or replace the channels (`crate::fdguard`); `SLUICE_GUARD_CHANNEL_FDS=0`
    // turns that off.
    if std::env::var("SLUICE_GUARD_CHANNEL_FDS").as_deref() != Ok("0") {
        report(format_args!("guarded {} of the descriptors to netops", crate::fdguard::guard(&[CHANNEL_FD, LIFE_FD, SOCKETS_FD])));
    }
    LAUNCHER.set(unsafe { libc::getppid() } as u32).map_err(|_| anyhow!("already connected to netops"))?;
    connect(CHANNEL_FD)?;
    let sockets = unsafe { UnixStream::from_raw_fd(SOCKETS_FD) };
    SOCKETS.set(Remote::new(sockets, true)).map_err(|_| anyhow!("already connected to netops"))?;
    let life = unsafe { std::fs::File::from_raw_fd(LIFE_FD) };
    std::thread::spawn(move || {
        let mut life = life;
        let mut byte = [0u8; 1];
        // Only end of file arrives: netops never writes.
        while matches!(life.read(&mut byte), Ok(n) if n > 0) {}
        let _ = writeln!(std::io::stderr(), "error: netops ended; the core stops");
        std::process::exit(1);
    });
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// netops writes only its template: the system's check by its account, the login page's
    /// addresses on 80/443, the network's DNS for mDNSResponder; anything wider is refused.
    #[test]
    fn the_web_login_pass_is_only_its_template() {
        let ip = |a: &str| a.parse::<IpAddr>().unwrap();
        let pass = CaptivePass { interface: "en0".into(), portal: vec![ip("203.0.113.9"), ip("2001:db8::9")], dns: vec![ip("192.168.1.1")] };
        let rules = captive_rules(&pass, Some(258), Some(65)).unwrap();
        assert_eq!(rules.lines().filter(|l| !l.starts_with('#')).collect::<Vec<_>>(), [
            "pass out quick on en0 proto tcp to any port { 80, 443 } user 258 flags any no state",
            "pass out quick on en0 proto tcp to { 203.0.113.9, 2001:db8::9 } port { 80, 443 } flags any no state",
            "pass out quick on en0 proto { tcp, udp } to { 192.168.1.1 } port 53 user 65 flags any no state",
        ]);
        let without = captive_rules(&pass, None, None).unwrap();
        assert!(!without.contains("user"), "a missing account adds no rule, never one for everyone: {without}");
        let refused = |change: &dyn Fn(&mut CaptivePass)| { let mut p = pass.clone(); change(&mut p); captive_rules(&p, Some(258), Some(65)).is_err() };
        assert!(refused(&|p| p.interface = "utun4".into()), "never Sluice's tunnel");
        assert!(refused(&|p| p.interface = "en0 all".into()), "an interface is one name");
        assert!(refused(&|p| p.interface = "lo0".into()));
        assert!(refused(&|p| p.portal.clear()), "a pass needs a login page");
        assert!(refused(&|p| p.portal = vec![ip("0.0.0.0")]), "not every address");
        assert!(refused(&|p| p.portal = vec![ip("::")]));
        assert!(refused(&|p| p.portal = vec![ip("224.0.0.1")]));
        assert!(refused(&|p| p.portal = vec![ip("198.18.0.5")]), "never Sluice's fake range");
        assert!(refused(&|p| p.portal = (1..=9).map(|n| ip(&format!("203.0.113.{n}"))).collect()), "at most eight");
        assert!(refused(&|p| p.dns = (1..=5).map(|n| ip(&format!("192.0.2.{n}"))).collect()), "at most four DNS servers");
    }

    /// A core that ends with the pass loaded leaves it to netops, which clears it.
    #[test]
    fn netops_clears_a_pass_its_core_left() {
        let (core, ops) = UnixStream::pair().unwrap();
        let calls = std::sync::Arc::new(Mutex::new(Vec::<Option<String>>::new()));
        let log = calls.clone();
        let server = std::thread::spawn(move || serve(ops, Host {
            exec: Box::new(|_, _| bail!("unused")),
            open_utun: Box::new(|_, _, _| bail!("unused")),
            bind_udp: Box::new(|_| bail!("unused")),
            journal: crate::sysnet::DnsJournal::at(std::env::temp_dir().join(format!("sluice-netops-unused-{:032x}", rand::random::<u128>())).to_string_lossy()),
            tunnel_dns: Box::new(|_| Ok(())),
            captive_pf: Box::new(move |rules| { log.lock().push(rules.map(str::to_string)); Ok(()) }),
        }));
        let remote = Remote::new(core, false);
        let call = |op: Op| -> Result<String> {
            let stream = remote.stream.lock();
            let id = remote.next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            send(&stream, &Request { id, op }, None)?;
            let (reply, _): (Reply, Option<OwnedFd>) = receive(&stream)?;
            reply.result.map_err(|e| anyhow!(e))
        };
        let pass = CaptivePass { interface: "en0".into(), portal: vec!["203.0.113.9".parse().unwrap()], dns: vec![] };
        assert!(call(Op::CaptivePass(Some(CaptivePass { interface: "utun3".into(), ..pass.clone() }))).is_err());
        call(Op::CaptivePass(Some(pass))).unwrap();
        drop(remote);
        server.join().unwrap().unwrap();
        let calls = calls.lock();
        assert_eq!(calls.len(), 2, "loaded once, cleared once: {calls:?}");
        assert!(calls[0].as_deref().is_some_and(|r| r.contains("203.0.113.9")));
        assert_eq!(calls[1], None, "the core is gone: its pass goes with it");
    }

    fn s(args: &[&str]) -> Vec<String> { args.iter().map(|a| a.to_string()).collect() }

    #[test]
    fn changing_commands_are_told_apart_from_reads() {
        assert!(is_change("route", &["-n", "add", "-net", "0.0.0.0/1", "-interface", "utun5"]));
        assert!(!is_change("route", &["-n", "get", "default"]));
        assert!(is_change("networksetup", &["-setdnsservers", "Wi-Fi", "198.18.0.2"]));
        assert!(!is_change("networksetup", &["-getdnsservers", "Wi-Fi"]));
        assert!(is_change("/usr/sbin/sysctl", &["-w", "net.inet.ip.forwarding=1"]));
        assert!(!is_change("/usr/sbin/sysctl", &["-n", "net.inet.ip.forwarding"]));
        assert!(is_change("ifconfig", &["utun5", "inet6", "fd00::1", "prefixlen", "64"]));
        assert!(!is_change("ifconfig", &[]));
        assert!(!is_change("netstat", &["-rn"]));
    }

    #[test]
    fn the_whitelist_allows_what_the_core_does_and_nothing_else() {
        let own = Some("utun5");
        for args in [
            &["-n", "add", "-net", "0.0.0.0/1", "-interface", "utun5"][..],
            &["-n", "add", "-inet6", "-net", "::/1", "-interface", "utun5"],
            &["-n", "change", "-inet", "-net", "128.0.0.0/1", "-interface", "utun5"],
            &["-n", "add", "-ifscope", "en0", "-net", "default", "192.168.1.1"],
            &["-n", "add", "-ifscope", "en0", "-net", "default", "-interface", "en0"],
            &["-n", "add", "-inet6", "-ifscope", "en0", "-net", "default", "fe80::1%en0"],
            &["-n", "delete", "-ifscope", "en0", "-net", "default"],
            &["-n", "add", "-net", "203.0.113.0/24", "192.168.1.1"],
            // The shutdown deletes (`SystemGuard`'s owned routes).
            &["-n", "delete", "-net", "0.0.0.0/1", "-interface", "utun5"],
            &["-n", "delete", "-net", "203.0.113.0/24"],
            &["-n", "delete", "-inet6", "-net", "::/1", "-interface", "utun5"],
            &["-n", "delete", "-inet6", "-ifscope", "en0", "-net", "default"],
            &["-n", "add", "-inet6", "-ifscope", "en0", "-net", "default", "fe80::1"],
        ] {
            check("route", &s(args), own).unwrap_or_else(|e| panic!("{args:?}: {e:#}"));
        }
        for (args, why) in [
            (&["-n", "add", "-net", "0.0.0.0/1", "-interface", "utun9"][..], "another tunnel"),
            (&["-n", "delete", "-net", "default"], "the Mac's own default route"),
            (&["-n", "add", "-net", "default", "10.0.0.1"], "an unscoped default"),
            (&["add", "-net", "1.0.0.0/8", "10.0.0.1"], "name resolution"),
            (&["-n", "flush"], "flush"),
            (&["-n", "add", "-net", "1.0.0.0/8", "gateway.example"], "a host name"),
            (&["-n", "add", "-net", "1.0.0.0/8", "10.0.0.1", "-blackhole"], "extra flags"),
            (&["-n", "add", "-ifscope", "en0;rm", "-net", "default", "10.0.0.1"], "a bad interface"),
        ] {
            assert!(check("route", &s(args), own).is_err(), "{why}: {args:?}");
        }
        assert!(check("route", &s(&["-n", "add", "-net", "0.0.0.0/1", "-interface", "utun5"]), None).is_err(), "no tunnel opened yet");
        // IPv6 held back on a network without it: exactly the two halves, on this core's own
        // tunnel, as a blackhole; and their removal.
        for half in crate::sysnet::HELD_IPV6.into_iter().chain(crate::sysnet::IPV6_BARRIER) {
            for action in ["add","change"] {
                check("route", &s(&["-n", action, "-inet6", "-net", half, "-interface", "utun5", "-blackhole"]), own).unwrap();
            }
            check("route", &s(&["-n", "delete", "-inet6", "-net", half, "-interface", "utun5"]), own).unwrap();
        }
        check("ifconfig", &s(&["utun5", "inet6", crate::sysnet::TUN_LINK6, "prefixlen", "64"]), own).unwrap();
        for (args, why) in [
            (&["-n", "add", "-inet6", "-net", "2000::/3", "-interface", "utun5", "-blackhole"][..], "another network"),
            (&["-n", "add", "-inet", "-net", "::/2", "-interface", "utun5", "-blackhole"], "wrong address family"),
            (&["-n", "add", "-inet6", "-net", "::/1", "-interface", "utun9", "-blackhole"], "another tunnel"),
            (&["-n", "add", "-inet6", "-net", "::/1", "-interface", "en0", "-blackhole"], "a physical interface"),
            (&["-n", "add", "-inet6", "-net", "::/1", "::1", "-blackhole"], "loopback, which outlives the tunnel"),
            (&["-n", "add", "-inet6", "-net", "::/1", "-interface", "utun5", "-reject"], "another flag"),
        ] {
            assert!(check("route", &s(args), own).is_err(), "{why}: {args:?}");
        }
        check("ifconfig", &s(&["utun5", "inet6", "fd00::1", "prefixlen", "64"]), own).unwrap();
        assert!(check("ifconfig", &s(&["en0", "inet6", "fd00::1", "prefixlen", "64"]), own).is_err());
        assert!(check("ifconfig", &s(&["utun5", "down"]), own).is_err());
        check("ifconfig", &s(&["utun5", "inet6", crate::sysnet::TUN_ADDR6, "delete"]), own).unwrap();
        assert!(check("ifconfig", &s(&["en0", "inet6", "fd00::1", "delete"]), own).is_err(), "only the core's own tunnel");
        assert!(check("ifconfig", &s(&["utun9", "inet6", "fd00::1", "delete"]), own).is_err(), "only the core's own tunnel");
        check("networksetup", &s(&["-setdnsservers", "Wi-Fi", "198.18.0.2", "fd00::2"]), own).unwrap();
        check("networksetup", &s(&["-setdnsservers", "USB 10/100 LAN", "Empty"]), own).unwrap();
        assert!(check("networksetup", &s(&["-setdnsservers", "Wi-Fi", "dns.example"]), own).is_err());
        assert!(check("networksetup", &s(&["-setwebproxy", "Wi-Fi", "1.2.3.4", "80"]), own).is_err());
        check("/usr/sbin/sysctl", &s(&["-w", "net.inet.ip.forwarding=1"]), own).unwrap();
        assert!(check("/usr/sbin/sysctl", &s(&["-w", "kern.securelevel=0"]), own).is_err());
        assert!(check("/bin/sh", &s(&["-c", "id"]), own).is_err());
    }

    /// A core and netops over a socket pair: commands are checked before they run, the
    /// tunnel and the DNS socket come back as working descriptors, refusals are errors.
    #[test]
    fn netops_checks_runs_and_hands_over_descriptors() {
        let (core, ops) = UnixStream::pair().unwrap();
        let ran = std::sync::Arc::new(Mutex::new(Vec::<String>::new()));
        let log = ran.clone();
        let dns_calls = std::sync::Arc::new(Mutex::new(Vec::<Option<String>>::new()));
        let dns_log = dns_calls.clone();
        let (tunnel_end, test_end) = UnixStream::pair().unwrap();
        let tunnel = Mutex::new(Some(OwnedFd::from(tunnel_end)));
        let server = std::thread::spawn(move || serve(ops, Host {
            exec: Box::new(move |program, args| { log.lock().push(format!("{program} {}", args.join(" "))); Ok("done".into()) }),
            open_utun: Box::new(move |_, _, _| Ok((tunnel.lock().take().unwrap(), "utun7".into()))),
            bind_udp: Box::new(|addr| Ok(OwnedFd::from(std::net::UdpSocket::bind(SocketAddr::new(addr.ip(), 0))?))),
            journal: crate::sysnet::DnsJournal::at(std::env::temp_dir().join(format!("sluice-netops-unused-{:032x}", rand::random::<u128>())).to_string_lossy()),
            tunnel_dns: Box::new(move |dns| { dns_log.lock().push(dns.map(|(i, s)| format!("{i} {s:?}"))); Ok(()) }),
            captive_pf: Box::new(|_| Ok(())),
        }));
        let remote = Remote::new(core, false);
        let call = |op: Op| -> Result<(String, Option<OwnedFd>)> {
            let stream = remote.stream.lock();
            let id = remote.next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            send(&stream, &Request { id, op }, None)?;
            let (reply, fd): (Reply, Option<OwnedFd>) = receive(&stream)?;
            Ok((reply.result.map_err(|e| anyhow!(e))?, fd))
        };
        let route = |args: &[&str]| Op::Exec { program: "route".into(), args: s(args) };
        let dns = |interface: &str, servers: &[&str]| Op::TunnelDns { interface: interface.into(), servers: servers.iter().map(|a| a.parse().unwrap()).collect() };
        assert!(call(route(&["-n", "add", "-net", "0.0.0.0/1", "-interface", "utun7"])).is_err(), "before the tunnel exists");
        assert!(call(dns("utun7", &["198.18.0.2"])).is_err(), "no DNS before the tunnel exists");
        let (name, fd) = call(Op::OpenUtun { address: Ipv4Addr::new(198, 18, 0, 1), peer: Ipv4Addr::new(198, 18, 0, 2), mtu: 1500 }).unwrap();
        assert_eq!(name, "utun7");
        let fd = fd.expect("the tunnel descriptor");
        let flags = unsafe { libc::fcntl(std::os::fd::AsRawFd::as_raw_fd(&fd), libc::F_GETFD) };
        assert_ne!(flags & libc::FD_CLOEXEC, 0, "a received descriptor is closed on exec");
        let mut received = UnixStream::from(fd);
        received.write_all(b"packet").unwrap();
        let mut buf = [0u8; 6];
        (&test_end).read_exact(&mut buf).unwrap();
        assert_eq!(&buf, b"packet", "the descriptor is the tunnel itself");
        assert!(call(Op::OpenUtun { address: Ipv4Addr::new(198, 18, 0, 1), peer: Ipv4Addr::new(198, 18, 0, 2), mtu: 1500 }).is_err(), "one tunnel per core");
        assert!(call(dns("en0", &["198.18.0.2"])).is_err(), "never on a physical interface");
        assert!(call(dns("utun7", &["10.0.0.1", "10.0.0.2", "10.0.0.3", "10.0.0.4", "10.0.0.5"])).is_err(), "at most four servers");
        call(dns("utun7", &["198.18.0.2"])).unwrap();
        call(dns("utun7", &[])).unwrap();
        assert_eq!(*dns_calls.lock(), [Some("utun7 [198.18.0.2]".to_string()), None], "refused DNS requests never ran");
        assert_eq!(call(route(&["-n", "add", "-net", "0.0.0.0/1", "-interface", "utun7"])).unwrap().0, "done");
        assert!(call(route(&["-n", "add", "-net", "default", "10.0.0.1"])).is_err());
        assert!(call(Op::Exec { program: "/bin/sh".into(), args: s(&["-c", "id"]) }).is_err());
        let (_, socket) = call(Op::BindUdp { addr: "127.0.0.1:53".parse().unwrap() }).unwrap();
        assert!(std::net::UdpSocket::from(socket.unwrap()).local_addr().is_ok());
        assert!(call(Op::BindUdp { addr: "127.0.0.1:22".parse().unwrap() }).is_err(), "only port 53");
        assert_eq!(*ran.lock(), ["route -n add -net 0.0.0.0/1 -interface utun7"], "refused commands never ran");
        drop(remote);
        server.join().unwrap().unwrap();
    }

    /// A core that ends without cleaning up: netops restores DNS from the journal it keeps,
    /// forwarding to its first value and the routes still added, and leaves alone what the
    /// core already put back.
    /// The egress-socket channel gives the kind asked for, unbound, closed on exec, and nothing
    /// else; the core binds and connects it itself.
    #[test]
    fn netops_hands_out_plain_unbound_sockets_of_the_kind_asked() {
        let (ours, theirs) = UnixStream::pair().unwrap();
        let server = std::thread::spawn(move || serve_sockets(theirs));
        let remote = Remote::new(ours, false);
        for (v6, udp) in [(false, false), (false, true), (true, false), (true, true)] {
            let (_, fd) = exchange(&remote, |id| SocketRequest { id, v6, udp }).unwrap();
            let fd = fd.expect("a socket");
            assert_ne!(unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_GETFD) } & libc::FD_CLOEXEC, 0);
            let socket = socket2::Socket::from(fd);
            assert_eq!(socket.r#type().unwrap(), if udp { socket2::Type::DGRAM } else { socket2::Type::STREAM });
            let local = socket.local_addr().unwrap().as_socket().unwrap();
            assert_eq!((local.is_ipv6(), local.port()), (v6, 0), "{v6} {udp}");
        }
        drop(remote);
        server.join().unwrap();
    }

    /// A call whose read failed before its reply began (2026-12-05: `recvmsg` gave EBADF) left
    /// that reply in the channel, and every later call took the reply before its own and
    /// failed, so the core had no sockets until it was restarted. Later calls read past it.
    #[test]
    fn a_reply_nobody_read_does_not_fail_the_calls_after_it() {
        let (ours, theirs) = UnixStream::pair().unwrap();
        let server = std::thread::spawn(move || serve_sockets(theirs));
        let remote = Remote::new(ours, false);
        for _ in 0..2 {
            let id = remote.next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            send(&remote.stream.lock(), &SocketRequest { id, v6: false, udp: true }, None).unwrap();
        }
        for udp in [false, true, false] {
            let (_, fd) = exchange(&remote, |id| SocketRequest { id, v6: false, udp }).unwrap();
            let socket = socket2::Socket::from(fd.expect("a socket"));
            assert_eq!(socket.r#type().unwrap(), if udp { socket2::Type::DGRAM } else { socket2::Type::STREAM }, "its own reply, not an earlier one");
        }
        drop(remote);
        server.join().unwrap();
    }

    /// A frame read in part, or a reply to a request not yet made, leaves no boundary to find:
    /// that call and every later one fail at once (and outside tests the core stops) rather
    /// than reading on into the middle of frames.
    #[test]
    fn a_channel_that_lost_its_framing_is_not_read_again() {
        for garbage in [&[0u8, 0][..], &serde_json::to_vec(&Reply { id: 7, result: Ok(String::new()), fd: false }).map(|body| { let mut f = (body.len() as u32).to_be_bytes().to_vec(); f.extend(body); f }).unwrap()] {
            let (ours, mut theirs) = UnixStream::pair().unwrap();
            theirs.write_all(garbage).unwrap();
            if garbage.len() == 2 { theirs.shutdown(std::net::Shutdown::Write).unwrap(); }
            let remote = Remote::new(ours, false);
            let first = exchange(&remote, |id| SocketRequest { id, v6: false, udp: false }).unwrap_err();
            assert!(format!("{first:#}").contains("lost its framing"), "{first:#}");
            let later = exchange(&remote, |id| SocketRequest { id, v6: false, udp: false }).unwrap_err();
            assert!(format!("{later:#}").contains("lost its framing"), "{later:#}");
            drop(theirs);
        }
    }

    #[test]
    fn netops_puts_back_what_a_vanished_core_left() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-netops-undo-{:032x}", rand::random::<u128>())));
        std::fs::create_dir(&*dir).unwrap();
        let journal = dir.join("backup").to_string_lossy().into_owned();
        let (core, ops) = UnixStream::pair().unwrap();
        let ran = std::sync::Arc::new(Mutex::new(Vec::<String>::new()));
        let log = ran.clone();
        let dns_calls = std::sync::Arc::new(Mutex::new(Vec::<Option<String>>::new()));
        let dns_log = dns_calls.clone();
        let (tunnel_end, _test_end) = UnixStream::pair().unwrap();
        let tunnel = Mutex::new(Some(OwnedFd::from(tunnel_end)));
        let at = journal.clone();
        let server = std::thread::spawn(move || serve(ops, Host {
            exec: Box::new(move |program, args| {
                log.lock().push(format!("{program} {}", args.join(" ")));
                Ok(if args.first().map(String::as_str) == Some("-n") && program.ends_with("sysctl") { "0\n".into() } else { String::new() })
            }),
            open_utun: Box::new(move |_, _, _| Ok((tunnel.lock().take().unwrap(), "utun7".into()))),
            bind_udp: Box::new(|_| bail!("unused")),
            journal: crate::sysnet::DnsJournal::at(at),
            tunnel_dns: Box::new(move |dns| { dns_log.lock().push(dns.map(|(i, s)| format!("{i} {s:?}"))); Ok(()) }),
            captive_pf: Box::new(|_| Ok(())),
        }));
        let remote = Remote::new(core, false);
        let call = |op: Op| -> Result<String> {
            let stream = remote.stream.lock();
            let id = remote.next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            send(&stream, &Request { id, op }, None)?;
            let (reply, _): (Reply, Option<OwnedFd>) = receive(&stream)?;
            reply.result.map_err(|e| anyhow!(e))
        };
        let exec = |program: &str, args: &[&str]| Op::Exec { program: program.into(), args: s(args) };
        assert!(call(Op::Journal(JournalOp::Read)).is_err(), "the journal is reached only under its lock");
        call(Op::Journal(JournalOp::Lock)).unwrap();
        call(Op::Journal(JournalOp::Lock)).unwrap();
        assert_eq!(call(Op::Journal(JournalOp::Read)).unwrap(), "null");
        assert!(call(Op::Journal(JournalOp::Write { text: "Wi-Fi\tdns.example\n".into() })).is_err(), "only addresses");
        assert!(call(Op::Journal(JournalOp::Write { text: "Wi\u{1}Fi\t192.0.2.53\n".into() })).is_err(), "no control characters");
        call(Op::Journal(JournalOp::Write { text: "Wi-Fi\t192.0.2.53\nUSB LAN\t\n".into() })).unwrap();
        assert_eq!(call(Op::Journal(JournalOp::Read)).unwrap(), serde_json::to_string(&Some("Wi-Fi\t192.0.2.53\nUSB LAN\t\n")).unwrap());
        assert_eq!(call(Op::Journal(JournalOp::Clear { generation: "another".into() })).unwrap(), "false");
        call(Op::OpenUtun { address: Ipv4Addr::new(198, 18, 0, 1), peer: Ipv4Addr::new(198, 18, 0, 2), mtu: 1500 }).unwrap();
        call(exec("route", &["-n", "add", "-net", "0.0.0.0/1", "-interface", "utun7"])).unwrap();
        call(exec("route", &["-n", "add", "-ifscope", "en0", "-net", "default", "192.168.1.1"])).unwrap();
        call(exec("route", &["-n", "add", "-inet6", "-net", "::/1", "-interface", "utun7"])).unwrap();
        call(exec("route", &["-n", "delete", "-inet6", "-net", "::/1", "-interface", "utun7"])).unwrap();
        call(exec("/usr/sbin/sysctl", &["-w", "net.inet.ip.forwarding=1"])).unwrap();
        call(exec("/usr/sbin/sysctl", &["-w", "net.inet6.ip6.forwarding=1"])).unwrap();
        call(exec("/usr/sbin/sysctl", &["-w", "net.inet6.ip6.forwarding=0"])).unwrap();
        call(Op::TunnelDns { interface: "utun7".into(), servers: vec!["198.18.0.2".parse().unwrap()] }).unwrap();
        ran.lock().clear();
        dns_calls.lock().clear();
        drop(remote);
        server.join().unwrap().unwrap();
        assert_eq!(*ran.lock(), [
            "networksetup -setdnsservers Wi-Fi 192.0.2.53",
            "networksetup -setdnsservers USB LAN Empty",
            "/usr/sbin/sysctl -w net.inet.ip.forwarding=0",
            "route -n delete -ifscope en0 -net default",
            "route -n delete -net 0.0.0.0/1",
        ]);
        assert!(!std::path::Path::new(&journal).exists(), "a restored journal is removed");
        assert_eq!(*dns_calls.lock(), [None], "the tunnel's DNS a vanished core left is removed");
    }

    #[test]
    fn routes_are_keyed_by_family_scope_and_destination() {
        let added = s(&["-n", "add", "-inet", "-ifscope", "en0", "-net", "default", "10.0.0.1"]);
        let (verb, key) = RouteKey::parse(&added).unwrap();
        assert_eq!(verb, "add");
        assert_eq!(key.delete(), s(&["-n", "delete", "-ifscope", "en0", "-net", "default"]));
        let (_, plain) = RouteKey::parse(&s(&["-n", "delete", "-ifscope", "en0", "-net", "default"])).unwrap();
        assert_eq!(key, plain, "-inet is the default family");
    }
}
