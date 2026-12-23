use parking_lot::RwLock;
use std::net::{IpAddr, SocketAddr};
use std::num::NonZeroU32;
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use socket2::SockRef;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::{TcpListener, TcpSocket, TcpStream, UdpSocket};

pub trait AsyncStream: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> AsyncStream for T {}

/// A bidirectional byte stream to the destination, whatever outbound produced it.
pub type BoxStream = Box<dyn AsyncStream>;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

/// Keep the OS error as a source while giving the app a stable kind and address.
pub fn listen_error(name: &str, addr: &str, error: std::io::Error) -> anyhow::Error {
    let kind = error.kind();
    let message = format!("bind {name} on {addr}: {kind:?}");
    if kind != std::io::ErrorKind::AddrInUse {
        return anyhow::Error::new(error).context(message);
    }
    let mut cause = crate::problem::Cause::new(crate::problem::Code::ListenInUse, message);
    if let Some(port) = addr.rsplit_once(':').and_then(|(_, port)| port.parse().ok()) {
        cause = cause.port(port);
    }
    anyhow::Error::new(cause.wrapping(error))
}

/// Set reuse before binding. Do not use SO_REUSEPORT: a live previous core must
/// keep the bind exclusive.
pub async fn listen_tcp(addr: &str, retry_for: Duration) -> std::io::Result<TcpListener> {
    let addrs: Vec<_> = tokio::net::lookup_host(addr).await?.collect();
    let deadline = tokio::time::Instant::now() + retry_for;
    loop {
        let mut last = std::io::Error::new(std::io::ErrorKind::InvalidInput, "no listen addresses");
        for addr in &addrs {
            let socket = if addr.is_ipv4() { TcpSocket::new_v4()? } else { TcpSocket::new_v6()? };
            socket.set_reuseaddr(true)?;
            #[cfg(target_os = "macos")]
            allow_listener_uid_handoff(&socket)?;
            match socket.bind(*addr).and_then(|()| socket.listen(1024)) {
                Ok(listener) => return Ok(listener),
                Err(error) => last = error,
            }
        }
        if last.kind() != std::io::ErrorKind::AddrInUse || tokio::time::Instant::now() >= deadline {
            return Err(last);
        }
        tokio::time::sleep_until(deadline.min(tokio::time::Instant::now() + Duration::from_millis(100))).await;
    }
}

/// Darwin's in_pcbbind checks the old socket's UID even with SO_REUSEADDR, so
/// root-owned API connections in TIME_WAIT prevent the next user core binding.
/// This public option is inherited by accepted sockets. It permits the UID
/// handoff without SO_REUSEPORT (which would also share a live listener).
/// See apple-oss-distributions/xnu: bsd/netinet/in_pcb.c and bsd/kern/uipc_socket2.c.
#[cfg(target_os = "macos")]
fn allow_listener_uid_handoff(socket: &TcpSocket) -> std::io::Result<()> {
    use std::os::fd::AsRawFd;
    let enabled: libc::c_int = 1;
    // SAFETY: the live socket and correctly sized integer remain valid for the call.
    let result = unsafe {
        libc::setsockopt(
            socket.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_REUSESHAREUID,
            std::ptr::from_ref(&enabled).cast(),
            std::mem::size_of_val(&enabled) as libc::socklen_t,
        )
    };
    if result == 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum Host {
    Domain(String),
    Ip(IpAddr),
}

#[derive(Clone, Debug)]
pub struct Target {
    pub host: Host,
    pub port: u16,
}

impl Target {
    pub fn new(host: &str, port: u16) -> Self {
        let h = host.trim_start_matches('[').trim_end_matches(']');
        let host = match h.parse::<IpAddr>() {
            Ok(ip) => Host::Ip(ip.to_canonical()),
            Err(_) => Host::Domain(h.trim_end_matches('.').to_ascii_lowercase()),
        };
        Target { host, port }
    }

    /// Parses `host`, `host:port`, `[v6]` or `[v6]:port`.
    pub fn parse_authority(s: &str, default_port: u16) -> Result<Self> {
        let (host, port) = if let Some(rest) = s.strip_prefix('[') {
            let end = rest.find(']').ok_or_else(|| anyhow!("bad authority {s:?}"))?;
            let port = match rest[end + 1..].strip_prefix(':') {
                Some(p) => p.parse().with_context(|| format!("bad port in {s:?}"))?,
                None => default_port,
            };
            (&rest[..end], port)
        } else {
            match s.rsplit_once(':') {
                Some((h, p)) if !h.contains(':') => (h, p.parse().with_context(|| format!("bad port in {s:?}"))?),
                _ => (s, default_port),
            }
        };
        if host.is_empty() {
            bail!("empty host in {s:?}");
        }
        Ok(Self::new(host, port))
    }

    pub fn host_str(&self) -> String {
        match &self.host {
            Host::Domain(d) => d.clone(),
            Host::Ip(ip) => ip.to_string(),
        }
    }

    /// SOCKS5-style address (ATYP + addr + port), shared by Shadowsocks and Trojan.
    pub fn write_socks_addr(&self, out: &mut Vec<u8>) -> Result<()> {
        match &self.host {
            Host::Ip(IpAddr::V4(v4)) => {
                out.push(1);
                out.extend_from_slice(&v4.octets());
            }
            Host::Ip(IpAddr::V6(v6)) => {
                out.push(4);
                out.extend_from_slice(&v6.octets());
            }
            Host::Domain(d) => {
                if d.len() > 255 {
                    bail!("domain too long");
                }
                out.push(3);
                out.push(d.len() as u8);
                out.extend_from_slice(d.as_bytes());
            }
        }
        out.extend_from_slice(&self.port.to_be_bytes());
        Ok(())
    }
}

impl std::fmt::Display for Target {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match &self.host {
            Host::Ip(IpAddr::V6(v6)) => write!(f, "[{v6}]:{}", self.port),
            _ => write!(f, "{}:{}", self.host_str(), self.port),
        }
    }
}

/// How outbound sockets leave the machine. Set once in TUN mode so our own traffic
/// skips the TUN (bound to the physical interface) and skips the fake-IP system DNS.
pub struct Egress {
    pub if_index: Option<NonZeroU32>,
    pub dns: Vec<SocketAddr>,
}

static EGRESS: RwLock<Option<Egress>> = RwLock::new(None);

pub fn set_egress(e: Egress) {
    *EGRESS.write() = Some(e);
}

/// The network changed on the same interface: its DNS servers replace the old ones.
pub fn set_egress_dns(dns: Vec<SocketAddr>) {
    if let Some(e) = EGRESS.write().as_mut() {
        e.dns = dns;
    }
}

/// A DIRECT policy pinned to one interface (`interface=`): sockets opened while it is in
/// scope bind there instead of the physical egress, and with `dns-follow-interface` names
/// resolve through that interface's own DNS servers.
#[derive(Clone, Debug)]
pub struct Binding {
    pub if_index: NonZeroU32,
    pub dns: Option<Vec<SocketAddr>>,
}

tokio::task_local! {
    static BINDING: Binding;
}

pub fn binding() -> Option<Binding> {
    BINDING.try_with(Clone::clone).ok()
}

/// Runs `f` with `binding` in scope (spawned tasks must be wrapped again).
pub async fn with_binding<F: std::future::Future>(binding: Option<Binding>, f: F) -> F::Output {
    match binding {
        Some(b) => BINDING.scope(b, f).await,
        None => f.await,
    }
}

/// Runs the synchronous `f` with `binding` in scope (sockets made later, outside the task
/// that holds the binding, such as a port-hopping socket factory).
pub fn in_binding<R>(binding: Option<Binding>, f: impl FnOnce() -> R) -> R {
    match binding {
        Some(b) => BINDING.sync_scope(b, f),
        None => f(),
    }
}

/// Pins a socket to the physical interface, or to the interface of the DIRECT policy in
/// scope. Loopback is left alone: it isn't reachable through that interface, and the TUN
/// routes never capture it anyway.
pub(crate) fn bind_egress(sock: SockRef<'_>, dest: &SocketAddr) -> std::io::Result<()> {
    if dest.ip().is_loopback() {
        return Ok(());
    }
    let index = egress_for_socket();
    if ipv6_unroutable(dest) {
        // A router advertising a default route without a prefix leaves only a link-local
        // address: the SYN would leave from it and never be answered, so an app (WeChat
        // retrying its IPv6 servers) waited the full connect timeout every time.
        return Err(std::io::Error::new(std::io::ErrorKind::NetworkUnreachable, "the egress interface has no routable IPv6 address"));
    }
    match index {
        Some(idx) if dest.is_ipv6() => sock.bind_device_by_index_v6(Some(idx)),
        Some(idx) => sock.bind_device_by_index_v4(Some(idx)),
        None => Ok(()),
    }
    .map_err(|e| note_bad_descriptor("bind to the egress interface", dest, e))
}

/// Says which step of opening one of Sluice's own sockets met a descriptor that is not open,
/// and returns the error unchanged (its kind and errno still classify the failure). Nothing
/// of Sluice's own closes these sockets before they are used, so EBADF here means some code
/// closed a number it did not own; the step tells where to look.
fn note_bad_descriptor(step: &str, dest: &SocketAddr, e: std::io::Error) -> std::io::Error {
    if e.raw_os_error() == Some(libc::EBADF) {
        log::warn!("egress socket for {dest}: {step}: {e}");
    }
    e
}

fn egress_for_socket() -> Option<NonZeroU32> {
    binding().map(|b| b.if_index).or_else(|| EGRESS.read().as_ref().and_then(|e| e.if_index))
}

/// An IPv6 destination the interface Sluice's sockets are pinned to cannot reach, because it
/// has no address beyond link-local. Unpinned sockets are left to the system.
pub(crate) fn ipv6_unroutable(dest: &SocketAddr) -> bool {
    let SocketAddr::V6(v6) = dest else { return false };
    crate::ipv6net::needs_routable_source(v6.ip()) && egress_for_socket().is_some_and(|idx| !crate::ipv6net::interface_has_address(idx))
}

pub async fn resolve(host: &str, port: u16) -> Result<Vec<SocketAddr>> {
    let result = resolve_inner(host, port).await;
    if host.parse::<IpAddr>().is_ok() {
        return result;
    }
    result
        .and_then(|addresses| {
            anyhow::ensure!(!addresses.is_empty(), "{host}: no addresses");
            Ok(addresses)
        })
        .map_err(|e| crate::connection_failure::Failure::new(crate::connection_failure::Code::Dns, crate::connection_failure::Stage::Target).wrap(e))
}

/// A name's addresses with its IPv4 ones always among them, when it has any. Connecting takes
/// whichever family answers first and gives the other a moment; a rule on IPv4 ranges that
/// depended on that moment sent the same name different ways. Empty when nothing resolved.
pub(crate) async fn resolve_both(host: &str, port: u16) -> Vec<IpAddr> {
    let mut found: Vec<IpAddr> = resolve(host, port).await.unwrap_or_default().into_iter().map(|address| address.ip()).collect();
    if !found.is_empty() && !found.iter().any(IpAddr::is_ipv4) && (crate::dns::active() || !egress_dns().is_empty()) {
        found.extend(crate::dns::resolver().lookup_v4(host).await.unwrap_or_default());
    }
    found
}

async fn resolve_inner(host: &str, port: u16) -> Result<Vec<SocketAddr>> {
    if let Some(ip) = crate::script::pinned(host, port) {
        return Ok(vec![SocketAddr::new(ip, port)]);
    }
    if let Ok(ip) = host.parse::<IpAddr>() {
        if ip.is_ipv6() && !crate::dns::resolver().ipv6_enabled() {
            bail!("IPv6 is disabled in the current profile");
        }
        return Ok(vec![SocketAddr::new(ip, port)]);
    }
    if let Some(Binding { dns: Some(servers), .. }) = binding() {
        let ips = crate::dns::lookup_via(host, &servers).await?;
        return Ok(ips.into_iter().map(|ip| SocketAddr::new(ip, port)).collect());
    }
    if crate::dns::active() || !egress_dns().is_empty() {
        let ips = crate::dns::resolver().lookup_ips(host).await?;
        return Ok(ips.into_iter().map(|ip| SocketAddr::new(ip, port)).collect());
    }
    crate::dns::privacy::system_call();
    Ok(tokio::net::lookup_host((host, port)).await?.collect())
}

pub(crate) async fn resolve_proxy(host: &str, port: u16) -> Result<Vec<SocketAddr>> {
    crate::dns::for_proxy_endpoint(|| resolve(host, port)).await.map_err(|error| {
        use crate::connection_failure::{Code, Failure, Stage};
        let failure = Failure::of(&error, Stage::Node, Code::Connect);
        Failure::new(failure.code, Stage::Node).wrap(error)
    })
}

/// The physical interface enhanced mode binds Sluice's own sockets to, if it runs.
pub fn egress_index() -> Option<NonZeroU32> {
    EGRESS.read().as_ref().and_then(|e| e.if_index)
}

/// The real (pre-TUN) DNS servers, when enhanced mode has set them.
pub fn egress_dns() -> Vec<SocketAddr> {
    EGRESS.read().as_ref().map(|e| e.dns.clone()).unwrap_or_default()
}

pub async fn connect_tcp(host: &str, port: u16) -> Result<TcpStream> {
    use crate::connection_failure::{tag, Code, Failure, Stage};
    let addrs = resolve(host, port).await.with_context(|| format!("resolve {host}"))?;
    if addrs.is_empty() {
        return Err(Failure::new(Code::Dns, Stage::Target).error(format!("{host}: no addresses")));
    }
    connect_tcp_addresses(host, port, addrs, false).await.map_err(|e| tag(e, Stage::Target, Code::Connect))
}

pub(crate) async fn connect_proxy_tcp(host: &str, port: u16) -> Result<TcpStream> {
    let addrs = resolve_proxy(host, port).await.with_context(|| format!("resolve proxy endpoint {host}"))?;
    use crate::connection_failure::{tag, Code, Failure, Stage};
    if addrs.is_empty() {
        return Err(Failure::new(Code::Dns, Stage::Node).error(format!("{host}: no addresses")));
    }
    connect_tcp_addresses(host, port, addrs, true).await.map_err(|e| tag(e, Stage::Node, Code::Connect))
}

/// A socket ready to connect to `dest`. One to this core's own proxy port is given its local
/// address before it connects, so the listener can already recognise it as it accepts.
fn first_hop_socket(dest: &SocketAddr) -> std::io::Result<TcpSocket> {
    let socket = egress_tcp(dest)?;
    bind_egress(SockRef::from(&socket), dest)?;
    if crate::self_dial::is_own(dest) {
        socket.bind(SocketAddr::new(dest.ip(), 0))?;
        crate::self_dial::dialing(socket.local_addr()?);
    }
    Ok(socket)
}

/// `node`: the destination is a node server (a first hop every proxied connection shares).
async fn connect_tcp_addresses(host: &str, port: u16, mut addrs: Vec<SocketAddr>, node: bool) -> Result<TcpStream> {
    // Unreachable IPv6 would only fail; with IPv4 there too, start IPv4 without the stagger.
    if addrs.iter().any(|a| a.is_ipv4() || !ipv6_unroutable(a)) {
        addrs.retain(|a| !ipv6_unroutable(a));
    }
    if addrs.iter().any(crate::self_dial::loops) {
        use crate::connection_failure::{Code, Failure, Stage};
        let stage = if node { Stage::Node } else { Stage::Target };
        return Err(Failure::new(Code::Denied, stage).error(format!("{host}:{port} is Sluice's own proxy port: the connection loops back")));
    }
    if addrs.iter().any(SocketAddr::is_ipv4) && addrs.iter().any(SocketAddr::is_ipv6) {
        let mut attempts = tokio::task::JoinSet::new();
        for (index, address) in addrs.iter().copied().take(16).enumerate() {
            attempts.spawn(with_binding(binding(), async move {
                tokio::time::sleep(Duration::from_millis(index as u64 * 200)).await;
                let socket = first_hop_socket(&address)?;
                tokio::time::timeout(CONNECT_TIMEOUT, socket.connect(address))
                    .await
                    .map_err(|_| std::io::Error::new(std::io::ErrorKind::TimedOut, "connection timed out"))?
            }));
        }
        let mut last_error = None;
        while let Some(result) = attempts.join_next().await {
            if let Ok(Ok(socket)) = result {
                if let Ok(peer) = socket.peer_addr() {
                    note_first_hop_reached(&peer);
                }
                socket.set_nodelay(true)?;
                return Ok(socket);
            }
            if let Ok(Err(error)) = result {
                last_error = Some(error);
            }
        }
        if let (Some(error), Some(addr)) = (&last_error, addrs.first()) {
            note_first_hop(host, addr, error, node);
        }
        return Err(last_error
            .map(anyhow::Error::new)
            .unwrap_or_else(|| anyhow!("no reachable IPv4/IPv6 address"))
            .context(format!("connect to {host}:{port}")));
    }
    let mut last = anyhow!("{host}: no addresses");
    for addr in addrs {
        let sock = first_hop_socket(&addr)?;
        match tokio::time::timeout(CONNECT_TIMEOUT, sock.connect(addr)).await {
            Ok(Ok(s)) => {
                note_first_hop_reached(&addr);
                s.set_nodelay(true)?;
                return Ok(s);
            }
            Ok(Err(e)) => {
                note_first_hop(host, &addr, &e, node);
                last = e.into()
            }
            Err(elapsed) => {
                note_first_hop(host, &addr, &std::io::Error::new(std::io::ErrorKind::TimedOut, "connection timed out"), node);
                last = elapsed.into()
            }
        }
    }
    Err(last.context(format!("connect to {host}:{port}")))
}

/// A first hop over the physical interface failed: `netstate` decides what it says about the
/// internet (rule 3 of its path). A DIRECT policy pinned to another interface is not the
/// physical network.
fn note_first_hop(host: &str, addr: &SocketAddr, error: &std::io::Error, node: bool) {
    if binding().is_none() {
        crate::netstate::note_first_hop_failure(host, addr, error, node);
    }
}

/// A first hop connected; like a failure, only over the physical interface.
fn note_first_hop_reached(addr: &SocketAddr) {
    if binding().is_none() {
        crate::netstate::note_success(addr);
    }
}

/// A UDP first hop got its first reply from `addr` (a QUIC handshake that completed, or a
/// datagram back from a direct target or node server): the same evidence as a TCP connection
/// (`netstate` rule 3). No reply is no evidence: UDP cannot tell loss from blocking.
pub(crate) fn note_udp_reply(addr: &SocketAddr) {
    note_first_hop_reached(addr);
}

/// One TCP connection over the physical interface to `addr`, for `netstate`'s own probes
/// only: no DNS, no rules, and nothing registered, since the probe reports its own result.
pub(crate) async fn connect_physical(addr: SocketAddr, timeout: Duration) -> std::io::Result<TcpStream> {
    let socket = egress_tcp(&addr)?;
    bind_egress(SockRef::from(&socket), &addr)?;
    tokio::time::timeout(timeout, socket.connect(addr)).await.map_err(|_| std::io::Error::new(std::io::ErrorKind::TimedOut, "connection timed out"))?
}

/// A new socket for one of Sluice's own connections to `dest`: from netops when the core
/// runs as a user (`privileged::egress_socket` says why), else created here.
fn egress_socket(dest: &SocketAddr, udp: bool) -> std::io::Result<socket2::Socket> {
    use socket2::{Domain, Type};
    let from_netops = crate::privileged::egress_socket(dest.is_ipv6(), udp).map_err(|e| {
        if format!("{e:#}").contains("Bad file descriptor") {
            log::warn!("egress socket for {dest}: from netops: {e:#}");
        }
        std::io::Error::other(e)
    })?;
    match from_netops {
        Some(fd) => Ok(socket2::Socket::from(fd)),
        None => socket2::Socket::new(Domain::for_address(*dest), if udp { Type::DGRAM } else { Type::STREAM }, None),
    }
}

/// An unconnected TCP socket for `dest` (`egress_socket`).
fn egress_tcp(dest: &SocketAddr) -> std::io::Result<TcpSocket> {
    let socket = egress_socket(dest, false)?;
    socket.set_nonblocking(true).map_err(|e| note_bad_descriptor("make non-blocking", dest, e))?;
    // A peer that went away without a word (a NAT that forgot the connection, a server that was
    // cut off) is noticed after four minutes; without this such a connection stayed for ever.
    let keepalive = socket2::TcpKeepalive::new().with_time(Duration::from_secs(120)).with_interval(Duration::from_secs(30)).with_retries(4);
    let _ = socket.set_tcp_keepalive(&keepalive);
    Ok(TcpSocket::from_std_stream(std::net::TcpStream::from(std::os::fd::OwnedFd::from(socket))))
}

/// A non-blocking std UDP socket for talking to `dest`, on the egress interface (for QUIC endpoints).
pub fn udp_socket_std(dest: &SocketAddr) -> std::io::Result<std::net::UdpSocket> {
    let s = egress_socket(dest, true)?;
    let any: SocketAddr = if dest.is_ipv6() { "[::]:0".parse().unwrap() } else { "0.0.0.0:0".parse().unwrap() };
    s.bind(&any.into()).map_err(|e| note_bad_descriptor("bind", dest, e))?;
    bind_egress(SockRef::from(&s), dest)?;
    s.set_nonblocking(true).map_err(|e| note_bad_descriptor("make non-blocking", dest, e))?;
    Ok(s.into())
}

pub fn udp_socket(dest: &SocketAddr) -> std::io::Result<UdpSocket> {
    UdpSocket::from_std(udp_socket_std(dest)?)
}

/// How long a connection closed in one direction may stay silent in the other before it is
/// given up: a reply may still come, but a peer that never closes must not hold it for ever.
pub const HALF_CLOSED_IDLE: Duration = Duration::from_secs(120);

/// Returns once `count` has not changed for `idle`.
pub async fn quiet(count: &std::sync::atomic::AtomicU64, idle: Duration) {
    use std::sync::atomic::Ordering::Relaxed;
    loop {
        let before = count.load(Relaxed);
        tokio::time::sleep(idle).await;
        if count.load(Relaxed) == before {
            return;
        }
    }
}

/// Copies both ways between a client and its upstream until both are done, as
/// `copy_bidirectional` does, except that once one side has finished, `HALF_CLOSED_IDLE` of
/// silence ends the other as well. Without it a server that never closes kept the connection to
/// the node, and its entry among the active connections, until the core stopped.
pub async fn relay<A, B>(client: &mut A, upstream: &mut B) -> std::io::Result<()>
where
    A: AsyncRead + AsyncWrite + Unpin,
    B: AsyncRead + AsyncWrite + Unpin,
{
    use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
    use std::task::{Context, Poll};
    #[derive(Default)]
    struct Seen {
        bytes: AtomicU64,
        finished: tokio::sync::Notify,
    }
    /// Counts what is read and tells when there is no more.
    struct Watched<'a, T>(&'a mut T, &'a Seen);
    impl<T: AsyncRead + Unpin> AsyncRead for Watched<'_, T> {
        fn poll_read(mut self: std::pin::Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut tokio::io::ReadBuf<'_>) -> Poll<std::io::Result<()>> {
            let before = buf.filled().len();
            let result = std::pin::Pin::new(&mut *self.0).poll_read(cx, buf);
            if let Poll::Ready(Ok(())) = result {
                match buf.filled().len() - before {
                    0 => self.1.finished.notify_one(),
                    n => {
                        self.1.bytes.fetch_add(n as u64, Relaxed);
                    }
                }
            }
            result
        }
    }
    impl<T: AsyncWrite + Unpin> AsyncWrite for Watched<'_, T> {
        fn poll_write(mut self: std::pin::Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<std::io::Result<usize>> {
            std::pin::Pin::new(&mut *self.0).poll_write(cx, buf)
        }
        fn poll_flush(mut self: std::pin::Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut *self.0).poll_flush(cx)
        }
        fn poll_shutdown(mut self: std::pin::Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut *self.0).poll_shutdown(cx)
        }
    }
    let seen = Seen::default();
    let (mut a, mut b) = (Watched(client, &seen), Watched(upstream, &seen));
    tokio::select! {
        result = tokio::io::copy_bidirectional(&mut a, &mut b) => result.map(|_| ()),
        () = async {
            seen.finished.notified().await;
            quiet(&seen.bytes, HALF_CLOSED_IDLE).await;
        } => Err(std::io::Error::new(std::io::ErrorKind::TimedOut, "closed in one direction and silent in the other")),
    }
}

/// Retain a transport/session while a derived byte stream remains open.
pub fn keep_stream<T: Send + Unpin + 'static>(wire: BoxStream, owner: T) -> BoxStream {
    struct Kept<T> {
        wire: BoxStream,
        _owner: T,
    }
    impl<T: Unpin> AsyncRead for Kept<T> {
        fn poll_read(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
            buf: &mut tokio::io::ReadBuf<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.wire).poll_read(cx, buf)
        }
    }
    impl<T: Unpin> AsyncWrite for Kept<T> {
        fn poll_write(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>, buf: &[u8]) -> std::task::Poll<std::io::Result<usize>> {
            std::pin::Pin::new(&mut self.wire).poll_write(cx, buf)
        }
        fn poll_flush(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.wire).poll_flush(cx)
        }
        fn poll_shutdown(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.wire).poll_shutdown(cx)
        }
    }
    Box::new(Kept { wire, _owner: owner })
}

/// A test's temporary file or directory, removed when dropped (also when the test panics),
/// together with sibling files that share its name as a prefix (`x.txt.meta` for `x.txt`).
#[cfg(test)]
pub struct TestPath(pub std::path::PathBuf);

/// A folder for this test process's files, owned by the user running the tests.
///
/// The resource cache writes only into folders owned by the cache's user, so a cache file
/// straight in the system temp folder fails wherever that folder is root's (Linux `/tmp`,
/// for any user but root), though it passes on macOS, whose temp folder is the user's.
#[cfg(test)]
pub fn test_temp_dir() -> std::path::PathBuf {
    static DIR: std::sync::OnceLock<std::path::PathBuf> = std::sync::OnceLock::new();
    DIR.get_or_init(|| {
        use std::os::unix::fs::DirBuilderExt;
        let dir = std::env::temp_dir().join(format!("sluice-tests-{}-{}", unsafe { libc::geteuid() }, std::process::id()));
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(&dir).expect("test temp folder");
        dir
    })
    .clone()
}

#[cfg(test)]
impl TestPath {
    pub fn new(path: std::path::PathBuf) -> Self {
        TestPath(path)
    }
}

#[cfg(test)]
impl std::ops::Deref for TestPath {
    type Target = std::path::PathBuf;
    fn deref(&self) -> &std::path::PathBuf {
        &self.0
    }
}

#[cfg(test)]
impl AsRef<std::path::Path> for TestPath {
    fn as_ref(&self) -> &std::path::Path {
        &self.0
    }
}

#[cfg(test)]
impl Drop for TestPath {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
        let _ = std::fs::remove_file(&self.0);
        let (Some(parent), Some(name)) = (self.0.parent(), self.0.file_name().and_then(|n| n.to_str())) else { return };
        if let Ok(entries) = std::fs::read_dir(parent) {
            for e in entries.flatten() {
                if e.file_name().to_str().is_some_and(|n| n.starts_with(&format!("{name}."))) {
                    let _ = std::fs::remove_dir_all(e.path());
                    let _ = std::fs::remove_file(e.path());
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Data still flows after one side finished; silence then ends the relay, though the server
    /// never closes.
    #[tokio::test(start_paused = true)]
    async fn a_half_closed_relay_delivers_the_reply_and_ends_on_silence() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let (mut app, mut client) = tokio::io::duplex(64);
        let (mut upstream, mut server) = tokio::io::duplex(64);
        let task = tokio::spawn(async move { relay(&mut client, &mut upstream).await });
        app.write_all(b"ask").await.unwrap();
        app.shutdown().await.unwrap();
        let mut asked = Vec::new();
        server.read_to_end(&mut asked).await.unwrap();
        assert_eq!(asked, b"ask");
        for _ in 0..4 {
            tokio::time::sleep(HALF_CLOSED_IDLE * 2 / 3).await;
            server.write_all(b"part").await.unwrap();
            let mut part = [0; 4];
            app.read_exact(&mut part).await.unwrap();
        }
        assert!(!task.is_finished(), "a reply that keeps coming keeps the relay");
        let ended = tokio::time::timeout(HALF_CLOSED_IDLE * 3, task).await.expect("silence ends it").unwrap();
        assert_eq!(ended.unwrap_err().kind(), std::io::ErrorKind::TimedOut);
        drop(server);
    }

    /// An open relay is not touched by silence, and one both sides close ends without error.
    #[tokio::test(start_paused = true)]
    async fn an_open_relay_may_stay_silent() {
        let (app, mut client) = tokio::io::duplex(64);
        let (mut upstream, server) = tokio::io::duplex(64);
        let task = tokio::spawn(async move { relay(&mut client, &mut upstream).await });
        tokio::time::sleep(HALF_CLOSED_IDLE * 100).await;
        assert!(!task.is_finished());
        drop((app, server));
        task.await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn listener_reuses_address_after_server_closes_connection() {
        use tokio::io::AsyncReadExt;
        let listener = listen_tcp("127.0.0.1:0", Duration::ZERO).await.unwrap();
        assert!(SockRef::from(&listener).reuse_address().unwrap());
        let addr = listener.local_addr().unwrap();
        let mut client = TcpStream::connect(addr).await.unwrap();
        let (server, _) = listener.accept().await.unwrap();
        #[cfg(target_os = "macos")]
        {
            use std::os::fd::AsRawFd;
            // Both the listening and accepted sockets must opt into UID handoff;
            // accepted sockets can outlive the core itself in TIME_WAIT.
            for fd in [listener.as_raw_fd(), server.as_raw_fd()] {
                let mut enabled: libc::c_int = 0;
                let mut len = std::mem::size_of_val(&enabled) as libc::socklen_t;
                let result = unsafe { libc::getsockopt(fd, libc::SOL_SOCKET, libc::SO_REUSESHAREUID, std::ptr::from_mut(&mut enabled).cast(), &mut len) };
                assert_eq!(result, 0);
                assert_ne!(enabled, 0, "UID handoff must survive accept");
            }
        }
        // Server initiates close and enters TIME_WAIT after the client closes.
        drop(server);
        assert_eq!(client.read(&mut [0]).await.unwrap(), 0);
        drop(client);
        drop(listener);
        // macOS may keep the just-closed accepted socket in TIME_WAIT briefly.
        // The production listener retries this handoff for two seconds too.
        let rebound = listen_tcp(&addr.to_string(), Duration::from_secs(2)).await.unwrap();
        assert_eq!(rebound.local_addr().unwrap(), addr);
    }

    /// Pinned to an interface with only loopback and link-local IPv6 (lo0), a global IPv6
    /// destination fails at once instead of after the connect timeout, and IPv4 is still tried.
    #[tokio::test]
    async fn ipv6_without_a_routable_source_fails_at_once() {
        let loopback = if cfg!(target_os = "linux") { "lo" } else { "lo0" };
        let index = crate::sysnet::if_index(loopback).unwrap();
        assert!(!crate::ipv6net::interface_has_address(index));
        let binding = Some(Binding { if_index: index, dns: None });
        let started = std::time::Instant::now();
        let err = with_binding(binding.clone(), connect_tcp_addresses("wechat", 443, vec!["[2409:8c20:6ed1:121:3e::1c]:443".parse().unwrap()], false))
            .await
            .unwrap_err();
        assert!(started.elapsed() < Duration::from_secs(1), "{:?}", started.elapsed());
        let io = err.chain().find_map(|e| e.downcast_ref::<std::io::Error>()).unwrap();
        assert_eq!(io.kind(), std::io::ErrorKind::NetworkUnreachable, "{err:#}");
        assert!(!ipv6_unroutable(&"[2409:8c20:6ed1:121:3e::1c]:443".parse().unwrap()), "unpinned sockets are left to the system");

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let v4 = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let _ = listener.accept().await;
        });
        let started = std::time::Instant::now();
        with_binding(binding, connect_tcp_addresses("dual", v4.port(), vec!["[2409:8c20:6ed1:121:3e::1c]:443".parse().unwrap(), v4], false)).await.unwrap();
        assert!(started.elapsed() < Duration::from_millis(150), "IPv4 starts without waiting behind IPv6: {:?}", started.elapsed());
    }

    #[tokio::test]
    async fn listener_retries_until_previous_listener_exits() {
        let old = listen_tcp("127.0.0.1:0", Duration::ZERO).await.unwrap();
        let addr = old.local_addr().unwrap().to_string();
        let retry = tokio::spawn(async move { listen_tcp(&addr, Duration::from_secs(2)).await });
        tokio::time::sleep(Duration::from_millis(150)).await;
        assert!(!retry.is_finished(), "must not share a live listener's port");
        drop(old);
        retry.await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn listener_retry_is_bounded_when_port_stays_occupied() {
        let old = listen_tcp("127.0.0.1:0", Duration::ZERO).await.unwrap();
        let addr = old.local_addr().unwrap().to_string();
        let error = tokio::time::timeout(Duration::from_secs(1), listen_tcp(&addr, Duration::from_millis(150))).await.unwrap().unwrap_err();
        assert_eq!(error.kind(), std::io::ErrorKind::AddrInUse);
    }

    #[test]
    fn listen_error_names_address_and_preserves_kind() {
        let error = listen_error("HTTP", "127.0.0.1:6252", std::io::Error::from(std::io::ErrorKind::AddrInUse));
        let message = format!("{error:#}");
        assert!(message.contains("bind HTTP on 127.0.0.1:6252: AddrInUse"), "{message}");
        let io = error.chain().find_map(|e| e.downcast_ref::<std::io::Error>()).unwrap();
        assert_eq!(io.kind(), std::io::ErrorKind::AddrInUse);
        let failure = crate::problem::Failure::of(&error);
        assert_eq!((failure.code, failure.port), (crate::problem::Code::ListenInUse, Some(6252)));
    }

    #[test]
    fn authority() {
        let t = Target::parse_authority("Example.COM:8443", 80).unwrap();
        assert_eq!(t.host, Host::Domain("example.com".into()));
        assert_eq!(t.port, 8443);
        let t = Target::parse_authority("[::1]:53", 80).unwrap();
        assert_eq!(t.to_string(), "[::1]:53");
        let t = Target::parse_authority("1.2.3.4", 80).unwrap();
        assert_eq!(t.to_string(), "1.2.3.4:80");
        assert!(Target::parse_authority(":80", 80).is_err());
    }
}

/// Logs a failed connection once per target and error a minute. Apps retry hosts that do not
/// resolve (no A or AAAA records) or do not answer every few seconds; logging each try filled
/// the log with hundreds of identical warnings. Repeats are counted and reported with the next
/// line logged for that target.
pub fn warn_failed_connection(target: &str, error: &str) {
    if let Some(line) = FAILED_CONNECTIONS.lock().note(target, error, std::time::Instant::now()) {
        log::warn!("{line}");
    }
}

static FAILED_CONNECTIONS: std::sync::LazyLock<parking_lot::Mutex<RepeatThrottle>> =
    std::sync::LazyLock::new(|| parking_lot::Mutex::new(RepeatThrottle::new(std::time::Duration::from_secs(60), 512)));

/// See `warn_failed_connection`: the line to log now, if any.
pub struct RepeatThrottle {
    window: std::time::Duration,
    capacity: usize,
    seen: std::collections::HashMap<(String, String), (std::time::Instant, u32)>,
}

impl RepeatThrottle {
    pub fn new(window: std::time::Duration, capacity: usize) -> Self {
        Self { window, capacity, seen: std::collections::HashMap::new() }
    }

    pub fn note(&mut self, target: &str, error: &str, now: std::time::Instant) -> Option<String> {
        let key = (target.to_string(), error.to_string());
        if let Some((since, repeats)) = self.seen.get_mut(&key) {
            if now.duration_since(*since) < self.window {
                *repeats += 1;
                return None;
            }
            let repeated = std::mem::take(repeats);
            *since = now;
            return Some(if repeated > 0 {
                format!("{target}: {error} (repeated {repeated} more times in the last minute)")
            } else {
                format!("{target}: {error}")
            });
        }
        if self.seen.len() >= self.capacity {
            let window = self.window;
            self.seen.retain(|_, (since, _)| now.duration_since(*since) < window);
            if self.seen.len() >= self.capacity {
                self.seen.clear();
            }
        }
        self.seen.insert(key, (now, 0));
        Some(format!("{target}: {error}"))
    }
}

#[cfg(test)]
mod repeat_throttle_tests {
    use super::RepeatThrottle;
    use std::time::{Duration, Instant};

    #[test]
    fn a_failing_host_is_logged_once_a_minute_with_its_repeat_count() {
        let mut throttle = RepeatThrottle::new(Duration::from_secs(60), 8);
        let t0 = Instant::now();
        assert_eq!(throttle.note("a:443", "no A records", t0).as_deref(), Some("a:443: no A records"));
        for s in 1..10 {
            assert!(throttle.note("a:443", "no A records", t0 + Duration::from_secs(s * 6)).is_none());
        }
        assert!(throttle.note("a:443", "timed out", t0 + Duration::from_secs(1)).is_some(), "a different error is logged");
        assert!(throttle.note("b:443", "no A records", t0 + Duration::from_secs(1)).is_some(), "a different host is logged");
        assert_eq!(
            throttle.note("a:443", "no A records", t0 + Duration::from_secs(61)).as_deref(),
            Some("a:443: no A records (repeated 9 more times in the last minute)")
        );
    }
}

/// A node-name filter. Clash and mihomo filters are .NET-style regexes, so look-around
/// is accepted too; plain patterns keep the faster `regex` engine.
#[derive(Debug, Clone)]
pub enum NameFilter {
    Plain(regex::Regex),
    Fancy(Box<fancy_regex::Regex>),
}

impl NameFilter {
    pub fn new(pattern: &str) -> anyhow::Result<Self> {
        match regex::Regex::new(pattern) {
            Ok(re) => Ok(Self::Plain(re)),
            Err(plain) => fancy_regex::Regex::new(pattern).map(|re| Self::Fancy(Box::new(re))).map_err(|_| anyhow::anyhow!("{plain}")),
        }
    }

    /// Names that take too long to check (backtracking limit) do not match.
    pub fn is_match(&self, name: &str) -> bool {
        match self {
            Self::Plain(re) => re.is_match(name),
            Self::Fancy(re) => re.is_match(name).unwrap_or(false),
        }
    }
}
