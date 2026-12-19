//! Local HTTP and SOCKS5 proxy listeners.

use parking_lot::Mutex;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{bail, Result};
use log::{debug, info, warn};
use std::collections::HashMap;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use tokio::net::{TcpStream, UdpSocket};
use tokio::sync::{mpsc, OwnedSemaphorePermit, Semaphore};

use crate::mitm::{intercept_for, Intercept, Prefixed};
use crate::udp::{parse_socks_addr, Packet, UdpPipe, MAX_PACKET};

use crate::reload::RouterHandle;
use crate::router::Router;
use crate::rule::{ConnInfo, Proto};
use crate::util::{BoxStream, Target};

const MAX_HEAD: usize = 64 * 1024;
const MAX_UDP_FLOWS: usize = 4096;
const UDP_FLOW_IDLE: Duration = Duration::from_secs(60);
/// How long a rejected SOCKS5 UDP destination is dropped before it is routed again.
const REJECTED_UDP_RETRY: std::time::Duration = std::time::Duration::from_secs(5);
const MAX_HANDSHAKES: usize = 256;
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(30);
static HANDSHAKES: std::sync::LazyLock<Arc<Semaphore>> = std::sync::LazyLock::new(|| Arc::new(Semaphore::new(MAX_HANDSHAKES)));

#[derive(Clone, Copy)]
pub enum Protocol {
    Http,
    Socks5,
}

/// Admission is shared by both listeners (and in-process listeners using the public
/// connection handlers). Drop the permit once negotiation ends, before any relay.
struct Handshake {
    _permit: OwnedSemaphorePermit,
    deadline: tokio::time::Instant,
}

impl Handshake {
    fn admit(slots: &Arc<Semaphore>) -> Result<Self> {
        Ok(Self {
            _permit: slots.clone().try_acquire_owned().map_err(|_| anyhow::anyhow!("too many proxy handshakes"))?,
            deadline: tokio::time::Instant::now() + HANDSHAKE_TIMEOUT,
        })
    }

    async fn run<T>(self, negotiation: impl std::future::Future<Output = Result<T>>) -> Result<T> {
        tokio::time::timeout_at(self.deadline, negotiation).await.map_err(|_| anyhow::anyhow!("proxy handshake timed out"))?
    }
}

/// Resource exhaustion and other accept failures must not bring down the core.
/// Retry with a bounded delay; a successful accept resets the backoff.
async fn accept_with_backoff<T, F, Fut>(name: &str, mut accept: F) -> T
where
    F: FnMut() -> Fut,
    Fut: std::future::Future<Output = std::io::Result<T>>,
{
    let mut delay = Duration::from_millis(10);
    loop {
        match accept().await {
            Ok(connection) => return connection,
            Err(error) => {
                warn!("{name} accept: {error}; retrying in {delay:?}");
                tokio::time::sleep(delay).await;
                delay = (delay * 2).min(Duration::from_secs(1));
            }
        }
    }
}

/// Which clients other than this Mac may use the listeners: private addresses by default
/// (`lan-allowed-ips` overrides), and with `lan-auth` only after authenticating.
#[derive(Debug, Clone)]
pub struct LanPolicy {
    allowed: Vec<crate::rule::Cidr>,
    pub auth: Option<(String, String)>,
}

const PRIVATE_RANGES: &[&str] = &["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "169.254.0.0/16", "fc00::/7", "fe80::/10"];

impl LanPolicy {
    pub fn new(g: &crate::config::General) -> Result<Self> {
        let ranges: Vec<&str> = if g.lan_allowed_ips.is_empty() { PRIVATE_RANGES.to_vec() } else { g.lan_allowed_ips.iter().map(String::as_str).collect() };
        Ok(LanPolicy { allowed: ranges.into_iter().map(crate::rule::Cidr::parse).collect::<Result<_>>()?, auth: g.lan_auth.clone() })
    }

    fn local(ip: std::net::IpAddr) -> bool {
        match ip {
            std::net::IpAddr::V6(v6) => v6.to_ipv4_mapped().map_or(v6.is_loopback(), |v4| v4.is_loopback()),
            v4 => v4.is_loopback(),
        }
    }

    pub fn admits(&self, ip: std::net::IpAddr) -> bool {
        Self::local(ip) || self.allowed.iter().any(|c| c.contains(ip))
    }

    /// The credentials a client at `ip` must give, if any.
    pub fn credentials_for(&self, ip: std::net::IpAddr) -> Option<&(String, String)> {
        if Self::local(ip) {
            None
        } else {
            self.auth.as_ref()
        }
    }
}

pub async fn serve(name: &'static str, addr: String, handle: Arc<RouterHandle>, protocol: Protocol) -> Result<()> {
    let listener = crate::util::listen_tcp(&addr, std::time::Duration::ZERO).await.map_err(|e| crate::util::listen_error(name, &addr, e))?;
    info!("{name} proxy listening on {addr}");
    loop {
        let (sock, peer) = accept_with_backoff(name, || listener.accept()).await;
        let Ok(handshake) = Handshake::admit(&HANDSHAKES) else {
            // Refuse excess clients before spawning tasks or resolving their owners.
            drop(sock);
            continue;
        };
        let _ = sock.set_nodelay(true);
        // Who it is, while the client is surely still connected.
        if let Ok(local) = sock.local_addr() {
            crate::process::prefetch_owner(false, peer, local.port());
        }
        let router = handle.current();
        if !router.lan().admits(peer.ip()) {
            debug!("{name}: refused {peer}, which is not in lan-allowed-ips");
            continue;
        }
        let credentials = router.lan().credentials_for(peer.ip()).cloned();
        tokio::spawn(async move {
            let result = match protocol {
                Protocol::Http => http_conn_admitted(sock, router, handshake, credentials).await,
                Protocol::Socks5 => socks5_conn_admitted(sock, router, handshake, credentials).await,
            };
            if let Err(e) = result {
                debug!("{name} {peer}: {e:#}");
            }
        });
    }
}

async fn relay(mut client: impl tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin, mut upstream: BoxStream) {
    if let Err(e) = tokio::io::copy_bidirectional(&mut client, &mut upstream).await {
        debug!("relay ended: {e}");
    }
}

/// What a TCP inbound knows about its client.
fn tcp_info(sock: &TcpStream, proto: Proto) -> ConnInfo {
    let in_port = sock.local_addr().ok().map(|a| a.port());
    ConnInfo::new(proto, sock.peer_addr().ok(), in_port, in_port.unwrap_or(0))
}

/// Whether to read the name a proxy client sends next (TLS server name, HTTP `Host`) before
/// connecting, by the same rules as the tunnel: a guard on a web port (the name inside may be
/// a guarded one, whatever was asked for), an address on a port configured for sniffing or
/// one MITM may decrypt, and a fake address the table lost (only its name can route it).
fn names_first(router: &Router, raw: &Target, target: &Target) -> bool {
    let guard = !router.guard().is_empty() && matches!(target.port, 443 | 80);
    let (tls, http, _) = router.sniff_ports(target.port);
    let intercept = router.mitm().is_some_and(|m| m.may_match_port(target.port));
    guard || router.needs_name(raw) || (matches!(target.host, crate::util::Host::Ip(_)) && (tls || http || intercept))
}

/// Tells the client it may go on (`accepted`), reads the name it then sends, and only then
/// resolves where it goes (`Router::destination`) and connects, so the rules, the guard and
/// MITM judge the connection by that name. A refusal closes the socket.
async fn open_after_name<S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static>(
    mut sock: S,
    router: &Arc<Router>,
    raw: &Target,
    mut ctx: ConnInfo,
    accepted: &[u8],
    early: Vec<u8>,
) -> Result<()> {
    // Who it is, before telling it to go on: a client that only checks it can connect (WPS's
    // pings) closes the moment it hears back, and its socket goes with it.
    ctx.process().await;
    sock.write_all(accepted).await?;
    let mut sock = Prefixed::new(early, sock);
    let (tls, http, _) = router.sniff_ports(raw.port);
    let stale = router.needs_name(raw);
    let (read, name) =
        crate::mitm::sniff_tcp_name(&mut sock, stale || tls || raw.port == 443 || router.mitm().is_some(), stale || http || raw.port == 80).await;
    let target = match router.destination(raw, name.as_deref()) {
        Ok(target) => target,
        Err(error) => {
            debug!("{raw}: {error:#}");
            return Ok(());
        }
    };
    ctx.stun = crate::guard::is_stun_request_prefix(&read);
    ctx.sniffed_domain = name;
    if ctx.url.is_some() {
        ctx.url = Some(format!("https://{}/", target.host_str()));
    }
    if let Some(kind) = intercept_for(router, &target) {
        let mut base = ctx;
        base.proto = if matches!(kind, Intercept::Tls) { Proto::Https } else { Proto::Http };
        return match kind {
            Intercept::Tls => crate::mitm::serve_tls(Prefixed::new(read, sock), router.clone(), target, base).await,
            Intercept::PlainHttp => crate::mitm::serve_plain(sock, read, router.clone(), target, base).await,
        };
    }
    if let Ok(Some(mut up)) = open(router, &target, &ctx).await {
        if !read.is_empty() {
            up.write_all(&read).await?;
        }
        relay(sock, up).await;
    }
    Ok(())
}

/// Where a proxy request goes before any name is read: a fake address by its name, anything
/// else as asked. None: a fake address the table lost, which only the name sent next can route.
fn known_destination(router: &Router, raw: &Target) -> Option<Target> {
    if router.needs_name(raw) {
        None
    } else {
        router.destination(raw, None).ok()
    }
}

/// Connects via the router, logging failures; `Ok(None)` is a REJECT.
async fn open(router: &Router, target: &Target, ctx: &ConnInfo) -> Result<Option<BoxStream>> {
    let r = router.dispatch_with(target, ctx).await;
    if let Err(e) = &r {
        crate::util::warn_failed_connection(&target.to_string(), &crate::connection_failure::chain_text(e));
    }
    r
}

async fn http_head<S: tokio::io::AsyncRead + Unpin>(sock: &mut S) -> Result<Option<(Vec<u8>, usize)>> {
    let mut buf = Vec::with_capacity(4096);
    let head_end = loop {
        let mut tmp = [0u8; 4096];
        let n = sock.read(&mut tmp).await?;
        if n == 0 {
            return Ok(None);
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(p) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break p + 4;
        }
        if buf.len() > MAX_HEAD {
            bail!("request head too large");
        }
    };
    Ok(Some((buf, head_end)))
}

/// The LAN policy for one accepted client: refused, or the credentials it must give.
fn lan_admission(sock: &TcpStream, router: &Router) -> Result<Option<(String, String)>> {
    let Ok(peer) = sock.peer_addr() else { return Ok(None) };
    if !router.lan().admits(peer.ip()) {
        bail!("{peer} is not in lan-allowed-ips");
    }
    Ok(router.lan().credentials_for(peer.ip()).cloned())
}

pub async fn http_conn(sock: TcpStream, router: Arc<Router>) -> Result<()> {
    let credentials = lan_admission(&sock, &router)?;
    http_conn_admitted(sock, router, Handshake::admit(&HANDSHAKES)?, credentials).await
}

async fn http_conn_admitted(mut sock: TcpStream, router: Arc<Router>, handshake: Handshake, credentials: Option<(String, String)>) -> Result<()> {
    let Some((buf, head_end)) = handshake.run(http_head(&mut sock)).await? else { return Ok(()) };
    let head = std::str::from_utf8(&buf[..head_end])?.to_string();
    if let Some((user, pass)) = &credentials {
        if !http_authorized(&head, user, pass) {
            sock.write_all(
                b"HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"Sluice\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            )
            .await?;
            bail!("proxy authentication required");
        }
    }
    let body = buf[head_end..].to_vec();
    let mut lines = head.split("\r\n");
    let mut req = lines.next().unwrap_or_default().split_whitespace();
    let (method, uri, version) = match (req.next(), req.next(), req.next()) {
        (Some(m), Some(u), Some(v)) => (m, u, v),
        _ => {
            sock.write_all(b"HTTP/1.1 400 Bad Request\r\n\r\n").await?;
            bail!("malformed request line");
        }
    };

    if method.eq_ignore_ascii_case("CONNECT") {
        let raw = Target::parse_authority(uri, 443)?;
        let Some(target) = known_destination(&router, &raw) else {
            let ctx = tcp_info(&sock, Proto::Https).with_url(format!("https://{}/", raw.host_str()));
            return open_after_name(sock, &router, &raw, ctx, b"HTTP/1.1 200 Connection Established\r\n\r\n", body).await;
        };
        if let Some(Intercept::Tls) = intercept_for(&router, &target) {
            let base = tcp_info(&sock, Proto::Https);
            base.process().await; // before the reply, as in `open_after_name`
            sock.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n").await?;
            return crate::mitm::serve_tls(Prefixed::new(body, sock), router, target, base).await;
        }
        let ctx = tcp_info(&sock, Proto::Https).with_url(format!("https://{}/", target.host_str()));
        if names_first(&router, &raw, &target) {
            return open_after_name(sock, &router, &target, ctx, b"HTTP/1.1 200 Connection Established\r\n\r\n", body).await;
        }
        match open(&router, &target, &ctx).await {
            Ok(Some(mut up)) => {
                sock.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n").await?;
                if !body.is_empty() {
                    up.write_all(&body).await?;
                }
                relay(sock, up).await;
            }
            Ok(None) => sock.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n").await?,
            Err(_) => sock.write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n").await?,
        }
        return Ok(());
    }

    let Some(rest) = uri.strip_prefix("http://") else {
        sock.write_all(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n").await?;
        bail!("non-proxy request {uri:?}");
    };
    let (authority, path) = match rest.find('/') {
        Some(i) => (&rest[..i], &rest[i..]),
        None => (rest, "/"),
    };
    let raw = Target::parse_authority(authority, 80)?;
    // The request names its host twice; for an address in the URI, the `Host` header is the
    // name it meant (a fake address the table lost has no other).
    let host_header = lines
        .clone()
        .find_map(|line| {
            let (key, value) = line.split_once(':')?;
            key.trim().eq_ignore_ascii_case("host").then(|| Target::parse_authority(value.trim(), 80).ok()).flatten()
        })
        .and_then(|t| match t.host {
            crate::util::Host::Domain(name) => Some(name),
            crate::util::Host::Ip(_) => None,
        });
    let target = match router.destination(&raw, host_header.as_deref()) {
        Ok(target) => target,
        Err(error) => {
            sock.write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
            bail!("{raw}: {error:#}");
        }
    };
    // Sent upstream: the authority the request went to, which is the name when the URI held an
    // address that stands for one.
    let rewritten = target.to_string() != raw.to_string();
    let authority = if !rewritten {
        authority.rsplit('@').next().unwrap_or(authority).to_string()
    } else if target.port == 80 {
        target.host_str()
    } else {
        format!("{}:{}", target.host_str(), target.port)
    };
    if !router.rewrites().is_empty() || router.scripts.has_http() || router.http_capture() {
        let base = tcp_info(&sock, Proto::Http);
        return crate::mitm::serve_plain(sock, buf, router, target, base).await;
    }
    // One request per connection: a keep-alive client may switch hosts mid-connection.
    // The request goes where the absolute URI says, so that is also the Host sent upstream
    // (RFC 9112 3.2.2): a different Host header would reach a virtual host that the rules
    // and the egress guard never saw.
    let mut out = format!("{method} {path} {version}\r\nHost: {authority}\r\n");
    for line in lines.filter(|l| !l.is_empty()) {
        let name = line.split(':').next().unwrap_or_default().trim().to_ascii_lowercase();
        if !matches!(name.as_str(), "host" | "proxy-connection" | "proxy-authorization" | "connection" | "keep-alive") {
            out.push_str(line);
            out.push_str("\r\n");
        }
    }
    out.push_str("Connection: close\r\n\r\n");
    let mut ctx = tcp_info(&sock, Proto::Http).with_url(if !rewritten { uri.to_string() } else { format!("http://{authority}{path}") });
    ctx.sniffed_domain = host_header;
    match open(&router, &target, &ctx).await {
        Ok(Some(mut up)) => {
            up.write_all(out.as_bytes()).await?;
            up.write_all(&body).await?;
            relay(sock, up).await;
        }
        Ok(None) => sock.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?,
        Err(_) => sock.write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?,
    }
    Ok(())
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct UdpAssociationKey {
    outbound: String,
    guard: Option<usize>,
    target: Option<String>,
}
impl UdpAssociationKey {
    fn new(outbound: &str, target: &str, alias: bool, guard: Option<usize>) -> Self {
        Self { outbound: outbound.into(), guard, target: (alias || guard.is_some()).then(|| target.into()) }
    }
}

type CachedUdpRoute = (String, crate::live::ConnMeta, Target, Arc<crate::router::Decision>);
/// What an association's reply task knows of one destination: its listed
/// connection, and when it last carried traffic in either direction.
#[derive(Clone)]
struct SocksUdpMarker {
    live: Arc<crate::live::LiveConn>,
    activity: Arc<Mutex<tokio::time::Instant>>,
}
type SocksUdpMarkers = Mutex<HashMap<String, SocksUdpMarker>>;
struct SocksUdpFlow {
    live: crate::live::UdpLive,
    association: UdpAssociationKey,
    /// Shared with the reply task, which records delivered replies: a flow that
    /// only receives stays listed, so the guard audit and the API can close it.
    activity: Arc<Mutex<tokio::time::Instant>>,
}
impl SocksUdpFlow {
    fn new(live: crate::live::UdpLive, association: UdpAssociationKey) -> Self {
        Self { live, association, activity: Arc::new(Mutex::new(tokio::time::Instant::now())) }
    }
    fn marker(&self) -> SocksUdpMarker {
        SocksUdpMarker { live: self.live.0.clone(), activity: self.activity.clone() }
    }
    fn active(&self) -> bool {
        !self.live.is_closed() && self.activity.lock().elapsed() < UDP_FLOW_IDLE
    }
}
struct SocksUdpAssociation {
    tx: mpsc::Sender<Packet>,
    reply: tokio::task::AbortHandle,
    activity: Arc<Mutex<tokio::time::Instant>>,
}
impl Drop for SocksUdpAssociation {
    fn drop(&mut self) {
        self.reply.abort();
    }
}

fn udp_association_has_capacity<T>(assocs: &HashMap<UdpAssociationKey, T>, key: &UdpAssociationKey) -> bool {
    assocs.contains_key(key) || assocs.len() < MAX_UDP_FLOWS
}

fn retire_socks_udp_associations(
    flows: &mut HashMap<String, SocksUdpFlow>,
    assocs: &mut HashMap<UdpAssociationKey, SocksUdpAssociation>,
    routes: &mut HashMap<String, Option<CachedUdpRoute>>,
    live_flows: &SocksUdpMarkers,
) {
    let mut explicitly_closed = std::collections::HashSet::new();
    let closed: Vec<_> = flows.iter().filter(|(_, flow)| !flow.active()).map(|(key, _)| key.clone()).collect();
    for key in closed {
        routes.remove(&key);
        // Guard-closed destinations keep their marker until routed afresh.
        if let Some(flow) = flows.remove(&key) {
            if flow.live.is_closed() {
                explicitly_closed.insert(flow.association);
            } else {
                live_flows.lock().remove(&key);
            }
        }
    }
    let used: std::collections::HashSet<_> = flows.values().map(|flow| &flow.association).collect();
    assocs.retain(|key, assoc| {
        !assoc.tx.is_closed() && (used.contains(key) || (!explicitly_closed.contains(key) && assoc.activity.lock().elapsed() < UDP_FLOW_IDLE))
    });
    let mut markers = live_flows.lock();
    if markers.len() > 2 * MAX_UDP_FLOWS {
        markers.retain(|_, flow| !flow.live.is_closed());
    }
}

/// UDP ASSOCIATE: relays `RSV(2) FRAG ATYP addr port data` datagrams until the TCP
/// control connection closes. Each destination is routed on its first packet; all that go
/// through one outbound share its association, and replies carry their real source, so
/// the association is full-cone.
async fn socks5_udp_associate(mut sock: TcpStream, router: Arc<Router>) -> Result<()> {
    let control_peer = sock.peer_addr()?;
    let relay = Arc::new(UdpSocket::bind((sock.local_addr()?.ip(), 0)).await?);
    let bound = relay.local_addr()?;
    let in_port = sock.local_addr().ok().map(|a| a.port());
    let mut reply = vec![5, 0, 0];
    Target::new(&bound.ip().to_string(), bound.port()).write_socks_addr(&mut reply)?;
    sock.write_all(&reply).await?;

    let relay_loop = async {
        // Destination as the client gave it -> where it goes (`Router::destination`) and through
        // which outbound, and association key -> its association.
        let mut routes: HashMap<String, Option<CachedUdpRoute>> = HashMap::new();
        let mut assocs: HashMap<UdpAssociationKey, SocksUdpAssociation> = HashMap::new();
        let mut replies = tokio::task::JoinSet::new();
        let mut flows: HashMap<String, SocksUdpFlow> = HashMap::new();
        // Rejected destinations, routed again after `REJECTED_UDP_RETRY`: a guard that
        // rejected the first packet while its exit was unverified may allow it later.
        let mut rejected: HashMap<String, tokio::time::Instant> = HashMap::new();
        // QUIC Initial packets held back until their ClientHello names the server (a large
        // ClientHello spans several Initials), so rules and the egress guard see that name
        // for a destination given only as an IP, as on the TUN.
        let mut held: HashMap<String, (Vec<Vec<u8>>, tokio::time::Instant)> = HashMap::new();
        let sniff_quic = |target: &Target| {
            router.needs_name(target)
                || (matches!(target.host, crate::util::Host::Ip(_))
                    && ((target.port == 443 && !router.guard().is_empty()) || router.sniff_ports(target.port).2))
        };
        let mut udp_peer = None;
        let live_flows: Arc<SocksUdpMarkers> = Arc::new(Mutex::new(HashMap::new()));
        let mut buf = vec![0u8; MAX_PACKET];
        let mut cleanup = tokio::time::interval(std::time::Duration::from_millis(250));
        loop {
            let (n, client) = tokio::select! {
                packet = relay.recv_from(&mut buf) => packet?,
                _ = cleanup.tick() => {
                    while replies.try_join_next().is_some() {}
                    retire_socks_udp_associations(&mut flows, &mut assocs, &mut routes, &live_flows);
                    rejected.retain(|_, at: &mut tokio::time::Instant| at.elapsed() < REJECTED_UDP_RETRY);
                    // A held Initial is sent with the next packet after 300 ms; one the client
                    // never follows up is dropped here.
                    held.retain(|_, (_, at)| at.elapsed() < std::time::Duration::from_secs(10));
                    continue;
                }
            };
            // A UDP association belongs to its TCP control client. Pin the first
            // valid UDP source port and ignore packets from other senders.
            if client.ip() != control_peer.ip() || udp_peer.is_some_and(|peer| peer != client) {
                continue;
            }
            let pkt = &buf[..n];
            // Fragmented datagrams (FRAG != 0) are not supported, as in most clients.
            if n < 4 || pkt[2] != 0 {
                continue;
            }
            let Some((target, off)) = parse_socks_addr(&pkt[3..]) else { continue };
            udp_peer.get_or_insert(client);
            let key = target.to_string();
            if flows.get(&key).is_some_and(|flow| flow.live.is_closed()) {
                // Routed again below; its closed marker stays until a new flow replaces it.
                if let Some(flow) = flows.remove(&key) {
                    if !flows.values().any(|other| other.association == flow.association && other.active()) {
                        assocs.remove(&flow.association);
                    }
                }
                routes.remove(&key);
            }
            if rejected.get(&key).is_some_and(|at| at.elapsed() < REJECTED_UDP_RETRY) {
                continue;
            }
            if !flows.contains_key(&key) && flows.len() >= MAX_UDP_FLOWS {
                retire_socks_udp_associations(&mut flows, &mut assocs, &mut routes, &live_flows);
                if flows.len() >= MAX_UDP_FLOWS {
                    warn!("SOCKS5 UDP association reached {MAX_UDP_FLOWS} active destinations; dropping {target}");
                    continue;
                }
            }
            let payload = pkt[3 + off..].to_vec();
            crate::stats::add_up(payload.len());
            let mut payloads = vec![payload];
            let mut sniffed = None;
            if !routes.contains_key(&key) && sniff_quic(&target) && (held.contains_key(&key) || crate::mitm::quic_sni::is_initial(&payloads[0])) {
                if held.len() >= MAX_UDP_FLOWS {
                    held.clear();
                }
                let entry = held.entry(key.clone()).or_insert_with(|| (Vec::new(), tokio::time::Instant::now()));
                entry.0.append(&mut payloads);
                let hello = crate::mitm::quic_sni::inspect(&entry.0);
                if hello.is_none()
                    && entry.0.len() < 8
                    && entry.0.iter().map(Vec::len).sum::<usize>() < 65536
                    && entry.1.elapsed() < std::time::Duration::from_millis(300)
                {
                    continue;
                }
                payloads = held.remove(&key).map(|(packets, _)| packets).unwrap_or_default();
                sniffed = hello.and_then(|hello| hello.server_name);
            }
            let outbound = match routes.get(&key) {
                Some(o) => o.clone(),
                None => {
                    let resolved = match router.destination(&target, sniffed.as_deref()) {
                        Ok(resolved) => resolved,
                        Err(e) => {
                            debug!("UDP {target}: {e:#}");
                            if rejected.len() >= MAX_UDP_FLOWS {
                                rejected.clear();
                            }
                            rejected.insert(key.clone(), tokio::time::Instant::now());
                            continue;
                        }
                    };
                    let proto = if target.port == 443 { Proto::Quic } else { Proto::Udp };
                    let mut ctx = ConnInfo::new(proto, Some(client), in_port, bound.port());
                    ctx.sniffed_domain = sniffed;
                    ctx.stun = payloads.first().is_some_and(|data| crate::guard::is_stun_request(data));
                    let o = match router.route_udp_decision_with(&resolved, &ctx).await {
                        Ok(o) => o.map(|d| (d.outbound.clone(), router.udp_meta(&resolved, &ctx, &d), resolved.clone(), Arc::new(d))),
                        Err(e) => {
                            warn!("UDP {target}: {e:#}");
                            continue;
                        }
                    };
                    if o.is_none() {
                        if rejected.len() >= MAX_UDP_FLOWS {
                            rejected.clear();
                        }
                        rejected.insert(key.clone(), tokio::time::Instant::now());
                        continue;
                    }
                    if routes.len() > MAX_UDP_FLOWS {
                        routes.clear();
                    }
                    routes.insert(key.clone(), o.clone());
                    o
                }
            };
            let Some((outbound, meta, resolved, decision)) = outbound else { continue };
            if payloads.is_empty() {
                continue;
            }
            let payload_len: usize = payloads.iter().map(Vec::len).sum();
            // Sent somewhere other than the address the client gave (a fake address's name, a
            // guarded name): its replies may come from any address, so this destination has an
            // association of its own and every reply is reported as from the address it used.
            let alias = (resolved.to_string() != target.to_string()).then(|| target.clone());
            let assoc_key = UdpAssociationKey::new(&outbound, &key, alias.is_some(), decision.guard);
            if !udp_association_has_capacity(&assocs, &assoc_key) {
                retire_socks_udp_associations(&mut flows, &mut assocs, &mut routes, &live_flows);
                if !udp_association_has_capacity(&assocs, &assoc_key) {
                    warn!("SOCKS5 UDP association reached {MAX_UDP_FLOWS} transports; dropping {target}");
                    continue;
                }
            }
            let (tx, receiver, activity) = match assocs.get(&assoc_key).filter(|assoc| !assoc.tx.is_closed()) {
                Some(assoc) => (assoc.tx.clone(), None, assoc.activity.clone()),
                None => match router.open_udp_decided(&decision, &resolved).await {
                    Ok(UdpPipe { tx, rx }) => (tx, Some(rx), Arc::new(Mutex::new(tokio::time::Instant::now()))),
                    Err(e) => {
                        warn!("UDP {target} via {outbound}: {e:#}");
                        continue;
                    }
                },
            };
            let mut sent = true;
            for data in payloads {
                if router.stun_datagram_would_leak(&outbound, &data) && ConnInfo::new(Proto::Udp, Some(client), in_port, bound.port()).is_local_client() {
                    sent = false;
                    break;
                }
                if tx.send(Packet { addr: resolved.clone(), data }).await.is_err() {
                    sent = false;
                    break;
                }
                *activity.lock() = tokio::time::Instant::now();
            }
            if !sent {
                continue;
            }
            let flow = flows.entry(key.clone()).or_insert_with(|| {
                let flow = SocksUdpFlow::new(crate::live::UdpLive::new(meta), assoc_key.clone());
                live_flows.lock().insert(key.clone(), flow.marker());
                flow
            });
            flow.live.add(payload_len, 0);
            flow.association = assoc_key.clone();
            *flow.activity.lock() = tokio::time::Instant::now();
            let Some(mut rx) = receiver else { continue };
            let relay = relay.clone();
            let live_flows = live_flows.clone();
            let reply_activity = activity.clone();
            while replies.try_join_next().is_some() {}
            // A reply receiver owns the pipe's receiving half. Retire it with
            // this control connection so blocked protocol sends can cancel too.
            let reply = replies.spawn(async move {
                while let Some(p) = rx.recv().await {
                    let from = alias.clone().unwrap_or(p.addr);
                    debug!("SOCKS5 UDP reply {} bytes from {from} to {client}", p.data.len());
                    let marker = live_flows.lock().get(&from.to_string()).cloned();
                    if marker.as_ref().is_some_and(|flow| flow.live.is_closed()) {
                        continue;
                    }
                    crate::stats::add_down(p.data.len());
                    if let Some(flow) = &marker {
                        flow.live.add(0, p.data.len());
                    }
                    let mut out = vec![0u8, 0, 0];
                    if from.write_socks_addr(&mut out).is_err() {
                        continue;
                    }
                    out.extend_from_slice(&p.data);
                    match relay.send_to(&out, client).await {
                        Ok(sent) if sent == out.len() => {
                            let now = tokio::time::Instant::now();
                            *reply_activity.lock() = now;
                            if let Some(flow) = &marker {
                                *flow.activity.lock() = now;
                            }
                            debug!("SOCKS5 UDP delivered {sent} bytes from {from} to {client}");
                        }
                        Ok(sent) => debug!("SOCKS5 UDP short reply from {from} to {client}: {sent} of {} bytes", out.len()),
                        Err(error) => debug!("SOCKS5 UDP reply from {from} to {client} failed: {error}"),
                    }
                }
            });
            assocs.insert(assoc_key, SocksUdpAssociation { tx, reply, activity });
        }
        #[allow(unreachable_code)]
        Ok::<(), anyhow::Error>(())
    };
    let mut probe = [0u8; 1];
    tokio::select! {
        r = relay_loop => r?,
        _ = sock.read(&mut probe) => {}
    }
    Ok(())
}

/// `Proxy-Authorization: Basic …` naming `user` and `pass`.
fn http_authorized(head: &str, user: &str, pass: &str) -> bool {
    use base64::Engine;
    let expected = base64::engine::general_purpose::STANDARD.encode(format!("{user}:{pass}"));
    head.split("\r\n").skip(1).filter_map(|l| l.split_once(':')).any(|(k, v)| {
        k.trim().eq_ignore_ascii_case("proxy-authorization")
            && v.trim().split_once(' ').is_some_and(|(scheme, value)| scheme.eq_ignore_ascii_case("basic") && value.trim() == expected)
    })
}

async fn socks5_request<S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin>(sock: &mut S, credentials: Option<&(String, String)>) -> Result<(u8, Target)> {
    let mut hdr = [0u8; 2];
    sock.read_exact(&mut hdr).await?;
    if hdr[0] != 5 {
        bail!("not SOCKS5");
    }
    let mut methods = vec![0u8; hdr[1] as usize];
    sock.read_exact(&mut methods).await?;
    match credentials {
        None if methods.contains(&0) => sock.write_all(&[5, 0]).await?,
        // RFC 1929 username/password.
        Some((user, pass)) if methods.contains(&2) => {
            sock.write_all(&[5, 2]).await?;
            if sock.read_u8().await? != 1 {
                bail!("bad SOCKS5 authentication version");
            }
            let mut name = vec![0u8; sock.read_u8().await? as usize];
            sock.read_exact(&mut name).await?;
            let mut secret = vec![0u8; sock.read_u8().await? as usize];
            sock.read_exact(&mut secret).await?;
            if name != user.as_bytes() || secret != pass.as_bytes() {
                sock.write_all(&[1, 1]).await?;
                bail!("wrong SOCKS5 username or password");
            }
            sock.write_all(&[1, 0]).await?;
        }
        _ => {
            sock.write_all(&[5, 0xff]).await?;
            bail!(if credentials.is_some() { "client offers no username/password authentication" } else { "client requires authentication" });
        }
    }

    let mut req = [0u8; 4];
    sock.read_exact(&mut req).await?;
    if req[0] != 5 || req[2] != 0 {
        bail!("bad SOCKS5 request version or reserved byte");
    }
    let host = match req[3] {
        1 => {
            let mut a = [0u8; 4];
            sock.read_exact(&mut a).await?;
            std::net::Ipv4Addr::from(a).to_string()
        }
        4 => {
            let mut a = [0u8; 16];
            sock.read_exact(&mut a).await?;
            std::net::Ipv6Addr::from(a).to_string()
        }
        3 => {
            let len = sock.read_u8().await? as usize;
            let mut d = vec![0u8; len];
            sock.read_exact(&mut d).await?;
            String::from_utf8(d)?
        }
        _ => {
            sock.write_all(&[5, 8, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
            bail!("bad address type");
        }
    };
    let port = sock.read_u16().await?;
    Ok((req[1], Target::new(&host, port)))
}

pub async fn socks5_conn(sock: TcpStream, router: Arc<Router>) -> Result<()> {
    let credentials = lan_admission(&sock, &router)?;
    socks5_conn_admitted(sock, router, Handshake::admit(&HANDSHAKES)?, credentials).await
}

async fn socks5_conn_admitted(mut sock: TcpStream, router: Arc<Router>, handshake: Handshake, credentials: Option<(String, String)>) -> Result<()> {
    let (command, raw) = handshake.run(socks5_request(&mut sock, credentials.as_ref())).await?;
    if command == 3 {
        return socks5_udp_associate(sock, router).await;
    }
    if command != 1 {
        sock.write_all(&[5, 7, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
        bail!("unsupported SOCKS command {command} (only CONNECT and UDP ASSOCIATE)");
    }
    let Some(target) = known_destination(&router, &raw) else {
        let ctx = tcp_info(&sock, Proto::Tcp);
        return open_after_name(sock, &router, &raw, ctx, &[5, 0, 0, 1, 0, 0, 0, 0, 0, 0], Vec::new()).await;
    };
    if let Some(kind) = intercept_for(&router, &target) {
        let base = tcp_info(&sock, if matches!(kind, Intercept::Tls) { Proto::Https } else { Proto::Http });
        base.process().await; // before the reply, as in `open_after_name`
        sock.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
        return match kind {
            Intercept::Tls => crate::mitm::serve_tls(sock, router, target, base).await,
            Intercept::PlainHttp => crate::mitm::serve_plain(sock, Vec::new(), router, target, base).await,
        };
    }
    if names_first(&router, &raw, &target) {
        let ctx = tcp_info(&sock, Proto::Tcp);
        return open_after_name(sock, &router, &target, ctx, &[5, 0, 0, 1, 0, 0, 0, 0, 0, 0], Vec::new()).await;
    }
    match open(&router, &target, &tcp_info(&sock, Proto::Tcp)).await {
        Ok(Some(up)) => {
            sock.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
            relay(sock, up).await;
        }
        Ok(None) => sock.write_all(&[5, 2, 0, 1, 0, 0, 0, 0, 0, 0]).await?,
        Err(_) => sock.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0]).await?,
    }
    Ok(())
}

#[cfg(test)]
mod tests;
