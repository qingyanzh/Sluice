//! The few things the core does that need root, behind one boundary (see "内核降权" in
//! `docs/development.md`).
//!
//! Every system change the core makes is one of: a network tool that changes the system
//! (`route add|delete|change`, `ifconfig <utun> inet6 …`, `networksetup -setdnsservers`,
//! `sysctl -w net.inet{,6}.ip{,6}.forwarding`), creating the utun device, or binding a
//! privileged UDP port (gateway mode's DNS on 53). `sysnet::sh` sends the changing commands
//! here; reads stay where they are.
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
}

#[derive(Debug, Serialize, Deserialize)]
struct Request { id: u64, op: Op }

#[derive(Debug, Serialize, Deserialize)]
struct Reply { id: u64, result: std::result::Result<String, String>, fd: bool }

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
            if let Some(&family) = rest.first().filter(|a| matches!(**a, "-inet" | "-inet6")) { let _ = family; rest = &rest[1..]; }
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
        let n = libc::sendmsg(stream.as_raw_fd(), &msg, 0);
        if n < 0 { return Err(std::io::Error::last_os_error()); }
        Ok(n as usize)
    }
}

/// Reads one frame and the descriptor that came with it, if any.
fn receive<T: for<'de> Deserialize<'de>>(stream: &UnixStream) -> Result<(T, Option<OwnedFd>)> {
    let mut length = [0u8; 4];
    let (mut got, fd) = recv_with_fd(stream, &mut length)?;
    ensure!(got > 0, "privileged channel closed");
    while got < 4 { let n = (&*stream).read(&mut length[got..])?; ensure!(n > 0, "privileged channel closed"); got += n; }
    let length = u32::from_be_bytes(length) as usize;
    ensure!(length <= 1024 * 1024, "privileged message too large");
    let mut body = vec![0u8; length];
    (&*stream).read_exact(&mut body)?;
    Ok((serde_json::from_slice(&body)?, fd))
}

fn recv_with_fd(stream: &UnixStream, buf: &mut [u8]) -> std::io::Result<(usize, Option<OwnedFd>)> {
    unsafe {
        let mut iov = libc::iovec { iov_base: buf.as_mut_ptr() as *mut _, iov_len: buf.len() };
        let space = libc::CMSG_SPACE(std::mem::size_of::<RawFd>() as u32) as usize;
        let mut control = vec![0u64; space.div_ceil(8)];
        let mut msg: libc::msghdr = std::mem::zeroed();
        msg.msg_iov = &mut iov;
        msg.msg_iovlen = 1;
        msg.msg_control = control.as_mut_ptr() as *mut _;
        msg.msg_controllen = space as _;
        let n = libc::recvmsg(stream.as_raw_fd(), &mut msg, 0);
        if n < 0 { return Err(std::io::Error::last_os_error()); }
        let mut fd = None;
        let cmsg = libc::CMSG_FIRSTHDR(&msg);
        // Only a whole descriptor is taken (a short message would read the zeroed buffer as
        // descriptor 0), and it is closed on exec at once: the core runs system commands, which
        // must not inherit a tunnel or a socket.
        if !cmsg.is_null() && (*cmsg).cmsg_level == libc::SOL_SOCKET && (*cmsg).cmsg_type == libc::SCM_RIGHTS
            && (*cmsg).cmsg_len as usize >= libc::CMSG_LEN(std::mem::size_of::<RawFd>() as u32) as usize {
            let raw = std::ptr::read_unaligned(libc::CMSG_DATA(cmsg) as *const RawFd);
            let owned = OwnedFd::from_raw_fd(raw);
            if libc::fcntl(raw, libc::F_SETFD, libc::FD_CLOEXEC) != 0 { return Err(std::io::Error::last_os_error()); }
            fd = Some(owned);
        }
        Ok((n as usize, fd))
    }
}

// ------------------------------------------------------------------ netops (root side)

pub type ExecFn = Box<dyn Fn(&str, &[String]) -> Result<String> + Send>;
pub type OpenUtunFn = Box<dyn Fn(Ipv4Addr, Ipv4Addr, u16) -> Result<(OwnedFd, String)> + Send>;
pub type BindUdpFn = Box<dyn Fn(SocketAddr) -> Result<OwnedFd> + Send>;

/// How netops carries out a checked operation: the real system, or a test's stand-in.
pub struct Host {
    pub exec: ExecFn,
    pub open_utun: OpenUtunFn,
    pub bind_udp: BindUdpFn,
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
        }
    }
}

/// Serves one core until it closes the channel. The utun it opened stays open here as well,
/// so it lasts until netops exits (and the routes on it with it).
pub fn serve(stream: UnixStream, host: Host) -> Result<()> {
    let mut own_utun: Option<(String, OwnedFd)> = None;
    loop {
        let request: Request = match receive(&stream) {
            Ok((request, _)) => request,
            Err(_) => return Ok(()),
        };
        let mut fd: Option<OwnedFd> = None;
        let result = (|| -> Result<String> {
            match request.op {
                Op::Exec { program, args } => {
                    check(&program, &args, own_utun.as_ref().map(|(name, _)| name.as_str()))?;
                    (host.exec)(&program, &args)
                }
                Op::OpenUtun { address, peer, mtu } => {
                    ensure!(own_utun.is_none(), "this core already has its tunnel");
                    let (device, name) = (host.open_utun)(address, peer, mtu)?;
                    fd = Some(device.try_clone()?);
                    own_utun = Some((name.clone(), device));
                    Ok(name)
                }
                Op::BindUdp { addr } => {
                    ensure!(addr.port() == 53, "only the DNS port is bound here");
                    fd = Some((host.bind_udp)(addr)?);
                    Ok(String::new())
                }
            }
        })();
        if let Err(e) = &result { log::warn!("netops refused or failed: {e:#}"); }
        let reply = Reply { id: request.id, result: result.map_err(|e| format!("{e:#}")), fd: fd.is_some() };
        send(&stream, &reply, fd.as_ref().map(AsRawFd::as_raw_fd))?;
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

struct Remote { stream: Mutex<UnixStream>, next: std::sync::atomic::AtomicU64 }

static REMOTE: OnceLock<Remote> = OnceLock::new();

/// Sends privileged operations to netops over `fd` (a connected Unix socket) from now on.
pub fn connect(fd: RawFd) -> Result<()> {
    let stream = unsafe { UnixStream::from_raw_fd(fd) };
    REMOTE.set(Remote { stream: Mutex::new(stream), next: 0.into() }).map_err(|_| anyhow!("already connected to netops"))
}

/// Whether privileged operations go to netops (the core itself is not root).
pub fn remote() -> bool { REMOTE.get().is_some() }

fn call(op: Op) -> Result<(String, Option<OwnedFd>)> {
    let remote = REMOTE.get().ok_or_else(|| anyhow!("not connected to netops"))?;
    let stream = remote.stream.lock();
    let id = remote.next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    send(&stream, &Request { id, op }, None)?;
    let (reply, fd): (Reply, Option<OwnedFd>) = receive(&stream)?;
    ensure!(reply.id == id, "netops answered another request");
    let output = reply.result.map_err(|e| anyhow!("netops: {e}"))?;
    ensure!(reply.fd == fd.is_some(), "netops reply and descriptor disagree");
    Ok((output, fd))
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

/// A UDP socket on port 53 for gateway mode: from netops when not root, else `None`.
pub fn bind_dns(addr: SocketAddr) -> Result<Option<std::net::UdpSocket>> {
    if !remote() { return Ok(None); }
    let (_, fd) = call(Op::BindUdp { addr })?;
    Ok(Some(std::net::UdpSocket::from(fd.ok_or_else(|| anyhow!("netops sent no socket"))?)))
}

#[cfg(test)]
mod tests {
    use super::*;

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
        check("ifconfig", &s(&["utun5", "inet6", "fd00::1", "prefixlen", "64"]), own).unwrap();
        assert!(check("ifconfig", &s(&["en0", "inet6", "fd00::1", "prefixlen", "64"]), own).is_err());
        assert!(check("ifconfig", &s(&["utun5", "down"]), own).is_err());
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
        let (tunnel_end, test_end) = UnixStream::pair().unwrap();
        let tunnel = Mutex::new(Some(OwnedFd::from(tunnel_end)));
        let server = std::thread::spawn(move || serve(ops, Host {
            exec: Box::new(move |program, args| { log.lock().push(format!("{program} {}", args.join(" "))); Ok("done".into()) }),
            open_utun: Box::new(move |_, _, _| Ok((tunnel.lock().take().unwrap(), "utun7".into()))),
            bind_udp: Box::new(|addr| Ok(OwnedFd::from(std::net::UdpSocket::bind(SocketAddr::new(addr.ip(), 0))?))),
        }));
        let remote = Remote { stream: Mutex::new(core), next: 0.into() };
        let call = |op: Op| -> Result<(String, Option<OwnedFd>)> {
            let stream = remote.stream.lock();
            let id = remote.next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            send(&stream, &Request { id, op }, None)?;
            let (reply, fd): (Reply, Option<OwnedFd>) = receive(&stream)?;
            Ok((reply.result.map_err(|e| anyhow!(e))?, fd))
        };
        let route = |args: &[&str]| Op::Exec { program: "route".into(), args: s(args) };
        assert!(call(route(&["-n", "add", "-net", "0.0.0.0/1", "-interface", "utun7"])).is_err(), "before the tunnel exists");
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
}
