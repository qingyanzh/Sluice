//! Local HTTP and SOCKS5 proxy listeners.

use std::sync::Arc;
use parking_lot::Mutex;
use std::time::Duration;

use anyhow::{bail, Result};
use log::{debug, info, warn};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use std::collections::HashMap;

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
static HANDSHAKES: std::sync::LazyLock<Arc<Semaphore>> =
    std::sync::LazyLock::new(|| Arc::new(Semaphore::new(MAX_HANDSHAKES)));

#[derive(Clone, Copy)]
pub enum Protocol { Http, Socks5 }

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
        tokio::time::timeout_at(self.deadline, negotiation).await
            .map_err(|_| anyhow::anyhow!("proxy handshake timed out"))?
    }
}

/// Resource exhaustion and other accept failures must not bring down the core.
/// Retry with a bounded delay; a successful accept resets the backoff.
async fn accept_with_backoff<T, F, Fut>(name: &str, mut accept: F) -> T
where F: FnMut() -> Fut, Fut: std::future::Future<Output = std::io::Result<T>> {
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
        match ip { std::net::IpAddr::V6(v6) => v6.to_ipv4_mapped().map_or(v6.is_loopback(), |v4| v4.is_loopback()), v4 => v4.is_loopback() }
    }

    pub fn admits(&self, ip: std::net::IpAddr) -> bool {
        Self::local(ip) || self.allowed.iter().any(|c| c.contains(ip))
    }

    /// The credentials a client at `ip` must give, if any.
    pub fn credentials_for(&self, ip: std::net::IpAddr) -> Option<&(String, String)> {
        if Self::local(ip) { None } else { self.auth.as_ref() }
    }
}

pub async fn serve(name: &'static str, addr: String, handle: Arc<RouterHandle>, protocol: Protocol) -> Result<()> {
    let listener = crate::util::listen_tcp(&addr, std::time::Duration::ZERO)
        .await
        .map_err(|e| crate::util::listen_error(name, &addr, e))?;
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
        if let Ok(local) = sock.local_addr() { crate::process::prefetch_owner(false, peer, local.port()); }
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
async fn open_after_name<S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static>(mut sock: S, router: &Arc<Router>, raw: &Target, mut ctx: ConnInfo, accepted: &[u8], early: Vec<u8>) -> Result<()> {
    // Who it is, before telling it to go on: a client that only checks it can connect (WPS's
    // pings) closes the moment it hears back, and its socket goes with it.
    ctx.process().await;
    sock.write_all(accepted).await?;
    let mut sock = Prefixed::new(early, sock);
    let (tls, http, _) = router.sniff_ports(raw.port);
    let stale = router.needs_name(raw);
    let (read, name) = crate::mitm::sniff_tcp_name(&mut sock, stale || tls || raw.port == 443 || router.mitm().is_some(), stale || http || raw.port == 80).await;
    let target = match router.destination(raw, name.as_deref()) {
        Ok(target) => target,
        Err(error) => { debug!("{raw}: {error:#}"); return Ok(()); }
    };
    ctx.stun = crate::guard::is_stun_request_prefix(&read);
    ctx.sniffed_domain = name;
    if ctx.url.is_some() { ctx.url = Some(format!("https://{}/", target.host_str())); }
    if let Some(kind) = intercept_for(router, &target) {
        let mut base = ctx;
        base.proto = if matches!(kind, Intercept::Tls) { Proto::Https } else { Proto::Http };
        return match kind {
            Intercept::Tls => crate::mitm::serve_tls(Prefixed::new(read, sock), router.clone(), target, base).await,
            Intercept::PlainHttp => crate::mitm::serve_plain(sock, read, router.clone(), target, base).await,
        };
    }
    if let Ok(Some(mut up)) = open(router, &target, &ctx).await {
        if !read.is_empty() { up.write_all(&read).await?; }
        relay(sock, up).await;
    }
    Ok(())
}

/// Where a proxy request goes before any name is read: a fake address by its name, anything
/// else as asked. None: a fake address the table lost, which only the name sent next can route.
fn known_destination(router: &Router, raw: &Target) -> Option<Target> {
    if router.needs_name(raw) { None } else { router.destination(raw, None).ok() }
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
    if !router.lan().admits(peer.ip()) { bail!("{peer} is not in lan-allowed-ips"); }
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
            sock.write_all(b"HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"Sluice\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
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
            base.process().await;   // before the reply, as in `open_after_name`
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
    let host_header = lines.clone().find_map(|line| {
        let (key, value) = line.split_once(':')?;
        key.trim().eq_ignore_ascii_case("host").then(|| Target::parse_authority(value.trim(), 80).ok()).flatten()
    }).and_then(|t| match t.host { crate::util::Host::Domain(name) => Some(name), crate::util::Host::Ip(_) => None });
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
    let authority = if !rewritten { authority.rsplit('@').next().unwrap_or(authority).to_string() }
        else if target.port == 80 { target.host_str() } else { format!("{}:{}", target.host_str(), target.port) };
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
        Self { outbound: outbound.into(), guard, target: (alias || guard.is_some()).then(||target.into()) }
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
    fn marker(&self) -> SocksUdpMarker { SocksUdpMarker { live: self.live.0.clone(), activity: self.activity.clone() } }
    fn active(&self) -> bool { !self.live.is_closed() && self.activity.lock().elapsed() < UDP_FLOW_IDLE }
}
struct SocksUdpAssociation {
    tx: mpsc::Sender<Packet>,
    reply: tokio::task::AbortHandle,
    activity: Arc<Mutex<tokio::time::Instant>>,
}
impl Drop for SocksUdpAssociation {
    fn drop(&mut self) { self.reply.abort(); }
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
    assocs.retain(|key, assoc| !assoc.tx.is_closed()
        && (used.contains(key) || (!explicitly_closed.contains(key) && assoc.activity.lock().elapsed() < UDP_FLOW_IDLE)));
    let mut markers = live_flows.lock();
    if markers.len() > 2 * MAX_UDP_FLOWS { markers.retain(|_, flow| !flow.live.is_closed()); }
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
        let sniff_quic = |target: &Target| router.needs_name(target) || (matches!(target.host, crate::util::Host::Ip(_))
            && ((target.port == 443 && !router.guard().is_empty()) || router.sniff_ports(target.port).2));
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
            if rejected.get(&key).is_some_and(|at| at.elapsed() < REJECTED_UDP_RETRY) { continue; }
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
                if held.len() >= MAX_UDP_FLOWS { held.clear(); }
                let entry = held.entry(key.clone()).or_insert_with(|| (Vec::new(), tokio::time::Instant::now()));
                entry.0.append(&mut payloads);
                let hello = crate::mitm::quic_sni::inspect(&entry.0);
                if hello.is_none() && entry.0.len() < 8 && entry.0.iter().map(Vec::len).sum::<usize>() < 65536
                    && entry.1.elapsed() < std::time::Duration::from_millis(300) { continue; }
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
                            if rejected.len() >= MAX_UDP_FLOWS { rejected.clear(); }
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
                        if rejected.len() >= MAX_UDP_FLOWS { rejected.clear(); }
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
            if payloads.is_empty() { continue; }
            let payload_len: usize = payloads.iter().map(Vec::len).sum();
            // Sent somewhere other than the address the client gave (a fake address's name, a
            // guarded name): its replies may come from any address, so this destination has an
            // association of its own and every reply is reported as from the address it used.
            let alias = (resolved.to_string() != target.to_string()).then(|| target.clone());
            let assoc_key = UdpAssociationKey::new(&outbound,&key,alias.is_some(),decision.guard);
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
                if router.stun_datagram_would_leak(&outbound, &data)
                    && ConnInfo::new(Proto::Udp, Some(client), in_port, bound.port()).is_local_client() {
                    sent = false;
                    break;
                }
                if tx.send(Packet { addr: resolved.clone(), data }).await.is_err() { sent = false; break; }
                *activity.lock() = tokio::time::Instant::now();
            }
            if !sent { continue; }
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
                            if let Some(flow) = &marker { *flow.activity.lock() = now; }
                            debug!("SOCKS5 UDP delivered {sent} bytes from {from} to {client}");
                        },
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
            if sock.read_u8().await? != 1 { bail!("bad SOCKS5 authentication version"); }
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
    if req[0] != 5 || req[2] != 0 { bail!("bad SOCKS5 request version or reserved byte"); }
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
        base.process().await;   // before the reply, as in `open_after_name`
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
mod tests {
    use std::net::SocketAddr;

    #[test]
    fn socks_udp_transport_limit_rejects_only_new_keys_without_evicting_live_entries() {
        let mut assocs = HashMap::new();
        for index in 0..MAX_UDP_FLOWS {
            assocs.insert(UdpAssociationKey::new("P", &format!("service-{index}:443"), true, Some(index % 2)), ());
        }
        let existing = assocs.keys().next().unwrap().clone();
        let new = UdpAssociationKey::new("P", "new-service:443", true, Some(0));
        assert!(udp_association_has_capacity(&assocs, &existing));
        assert!(!udp_association_has_capacity(&assocs, &new));
        assert_eq!(assocs.len(), MAX_UDP_FLOWS);
        assocs.remove(&existing);
        assert!(udp_association_has_capacity(&assocs, &new));
    }

    #[tokio::test]
    async fn socks_udp_retirement_keeps_distinct_guard_and_alias_references() {
        let mut replies = tokio::task::JoinSet::new();
        let mut flows = HashMap::new();
        let mut assocs = HashMap::new();
        let mut routes = HashMap::new();
        let markers = Mutex::new(HashMap::new());
        let mut peers = Vec::new();
        let keys = [UdpAssociationKey::new("P", "same:443", false, Some(0)),
                    UdpAssociationKey::new("P", "same:443", false, Some(1)),
                    UdpAssociationKey::new("P", "same:443", true, None)];
        for (index, key) in keys.iter().enumerate() {
            let target = format!("guard-reference-{index}:443");
            let live = crate::live::UdpLive::new(crate::live::ConnMeta { target: target.clone(), ..Default::default() });
            if index == 0 { live.0.close(); }
            let last_sent = tokio::time::Instant::now() - if index == 2 { UDP_FLOW_IDLE } else { Duration::ZERO };
            let flow = SocksUdpFlow::new(live, key.clone());
            *flow.activity.lock() = last_sent;
            markers.lock().insert(target.clone(), flow.marker());
            flows.insert(target.clone(), flow);
            routes.insert(target, None);
            let (app, peer) = crate::udp::pipe_pair();
            let UdpPipe { tx, rx } = app;
            let reply = replies.spawn(async move { std::future::pending::<()>().await; drop(rx); });
            assocs.insert(key.clone(), SocksUdpAssociation { tx, reply, activity: Arc::new(Mutex::new(last_sent)) });
            peers.push(peer);
        }
        retire_socks_udp_associations(&mut flows, &mut assocs, &mut routes, &markers);
        assert_eq!(flows.len(), 1);
        assert_eq!(assocs.len(), 1);
        assert!(assocs.contains_key(&keys[1]), "the other guard is an independent owner");
        assert!(markers.lock().contains_key("guard-reference-0:443"), "guard-closed marker stays");
        assert!(!markers.lock().contains_key("guard-reference-2:443"), "idle marker retires");
        for index in [0, 2] {
            tokio::time::timeout(Duration::from_millis(100), peers[index].tx.closed()).await.unwrap();
            assert!(peers[index].rx.is_closed());
        }
        assert!(!peers[1].tx.is_closed());
        peers[1].rx.close();
        retire_socks_udp_associations(&mut flows, &mut assocs, &mut routes, &markers);
        assert!(assocs.is_empty(), "a closed transport entry is reclaimed even with a flow reference");
        tokio::time::timeout(Duration::from_millis(100), peers[1].tx.closed()).await.unwrap();
    }

    #[tokio::test]
    async fn explicit_close_retires_only_the_final_active_shared_reference() {
        let key = UdpAssociationKey::new("P", "ignored", false, None);
        let mut flows = HashMap::new();
        let mut routes = HashMap::new();
        let markers = Mutex::new(HashMap::new());
        for index in 0..2 {
            let name = format!("shared-close-{index}:443");
            let live = crate::live::UdpLive::new(crate::live::ConnMeta { target: name.clone(), ..Default::default() });
            let flow = SocksUdpFlow::new(live, key.clone());
            markers.lock().insert(name.clone(), flow.marker());
            flows.insert(name, flow);
        }
        let (app, peer) = crate::udp::pipe_pair();
        let UdpPipe { tx, rx } = app;
        let mut replies = tokio::task::JoinSet::new();
        let reply = replies.spawn(async move { std::future::pending::<()>().await; drop(rx); });
        let mut assocs = HashMap::from([(key.clone(), SocksUdpAssociation {
            tx, reply, activity: Arc::new(Mutex::new(tokio::time::Instant::now())),
        })]);
        flows["shared-close-0:443"].live.0.close();
        retire_socks_udp_associations(&mut flows, &mut assocs, &mut routes, &markers);
        assert!(assocs.contains_key(&key));
        assert!(!peer.tx.is_closed(), "the other active target still owns the shared transport");
        flows["shared-close-1:443"].live.0.close();
        retire_socks_udp_associations(&mut flows, &mut assocs, &mut routes, &markers);
        assert!(assocs.is_empty(), "recent activity cannot override explicit last-owner closure");
        tokio::time::timeout(Duration::from_millis(100), peer.tx.closed()).await.unwrap();
    }

    #[tokio::test]
    async fn socks_udp_failed_first_send_leaves_no_owner_and_closed_transport_can_reopen() {
        let client = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let target = Target::new("192.0.2.113", client.local_addr().unwrap().port());
        let (app, peer) = crate::udp::pipe_pair();
        drop(peer.rx);
        let failed = peer.tx;
        let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT").unwrap()).unwrap());
        *router.test_datagrams.lock() = Some(std::collections::VecDeque::from([("DIRECT".into(), app)]));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mut control = TcpStream::connect(listener.local_addr().unwrap()).await.unwrap();
        let serving = router.clone();
        let task = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            socks5_udp_associate(socket, serving).await.unwrap();
        });
        let mut head = [0; 3];
        control.read_exact(&mut head).await.unwrap();
        let bound = crate::udp::read_socks_addr(&mut control).await.unwrap();
        let mut packet = vec![0, 0, 0];
        target.write_socks_addr(&mut packet).unwrap();
        packet.extend_from_slice(b"ping");
        client.send_to(&packet, bound.to_string()).await.unwrap();
        tokio::time::timeout(Duration::from_millis(100), failed.closed()).await
            .expect("a failed first send must drop its local reply receiver");
        assert!(!crate::live::active().iter().any(|flow| flow.meta.target == target.to_string()));
        let (app, mut first) = crate::udp::pipe_pair();
        router.test_datagrams.lock().as_mut().unwrap().push_back(("DIRECT".into(), app));
        client.send_to(&packet, bound.to_string()).await.unwrap();
        assert_eq!(tokio::time::timeout(Duration::from_secs(1), first.rx.recv()).await.unwrap().unwrap().data, b"ping");
        first.rx.close();
        let (app, mut next) = crate::udp::pipe_pair();
        router.test_datagrams.lock().as_mut().unwrap().push_back(("DIRECT".into(), app));
        client.send_to(&packet, bound.to_string()).await.unwrap();
        assert_eq!(tokio::time::timeout(Duration::from_secs(1), next.rx.recv()).await.unwrap().unwrap().data, b"ping");
        tokio::time::timeout(Duration::from_millis(100), first.tx.closed()).await
            .expect("replacing a closed transport must retire its previous reply task");
        assert!(!next.tx.is_closed());
        drop(control);
        tokio::time::timeout(Duration::from_secs(1), task).await.unwrap().unwrap();
        tokio::time::timeout(Duration::from_millis(100), next.tx.closed()).await.unwrap();
    }

    async fn assert_socks_idle_associations_retire(alias: bool, close_active: bool) {
        let pool = Arc::new(crate::fakeip::Pool::new("198.18.0.0".parse().unwrap(), 15));
        let _installed = alias.then(|| crate::fakeip::install(pool.clone()));
        let client = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let port = client.local_addr().unwrap().port();
        let destinations: Vec<_> = if alias {
            ["one", "two"].map(|name| Target::from(SocketAddr::new(pool.alloc(&format!("socks-idle-{port}-{name}.test")).into(), port))).into()
        } else {
            ["192.0.2.111", "192.0.2.112"].map(|ip| Target::new(ip, port)).into()
        };
        let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT").unwrap()).unwrap());
        let mut peers = Vec::new();
        let mut pipes = std::collections::VecDeque::new();
        for _ in 0..if alias { 2 } else { 1 } {
            let (app, peer) = crate::udp::pipe_pair();
            pipes.push_back(("DIRECT".into(), app));
            peers.push(peer);
        }
        *router.test_datagrams.lock() = Some(pipes);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mut control = TcpStream::connect(listener.local_addr().unwrap()).await.unwrap();
        let serving = router.clone();
        let task = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            socks5_udp_associate(socket, serving).await.unwrap();
        });
        let mut head = [0; 3];
        control.read_exact(&mut head).await.unwrap();
        let bound = crate::udp::read_socks_addr(&mut control).await.unwrap();
        let packets: Vec<_> = destinations.iter().map(|target| {
            let mut bytes = vec![0, 0, 0];
            target.write_socks_addr(&mut bytes).unwrap();
            bytes.extend_from_slice(b"ping");
            bytes
        }).collect();
        for (index, bytes) in packets.iter().enumerate() {
            client.send_to(bytes, bound.to_string()).await.unwrap();
            let packet = tokio::time::timeout(Duration::from_secs(1), peers[if alias { index } else { 0 }].rx.recv()).await.unwrap().unwrap();
            assert_eq!(packet.data, b"ping");
        }
        async fn advance_clock(seconds: u64) {
            tokio::time::pause();
            tokio::time::advance(Duration::from_secs(seconds)).await;
            for _ in 0..4 { tokio::task::yield_now().await; }
            tokio::time::resume();
        }
        advance_clock(30).await;
        client.send_to(&packets[1], bound.to_string()).await.unwrap();
        let active = if alias { 1 } else { 0 };
        assert_eq!(tokio::time::timeout(Duration::from_secs(1), peers[active].rx.recv()).await.unwrap().unwrap().data, b"ping");
        // At t=61 only the first target has been idle for more than 60 seconds.
        advance_clock(31).await;
        let first_name = if alias { format!("socks-idle-{port}-one.test:{port}") } else { destinations[0].to_string() };
        tokio::time::timeout(Duration::from_secs(1), async {
            while crate::live::active().iter().any(|flow| flow.meta.target == first_name) {
                tokio::task::yield_now().await;
            }
        }).await.expect("the first destination must actually expire");
        if alias {
            tokio::time::timeout(Duration::from_millis(100), peers[0].tx.closed()).await
                .expect("the idle alias association must release its reply receiver");
            assert!(peers[0].rx.is_closed());
        }
        assert!(!peers[active].tx.is_closed(), "another live target keeps the shared association");
        peers[active].tx.send(Packet { addr: destinations[1].clone(), data: b"reply".to_vec() }).await.unwrap();
        let mut buf = [0; 128];
        let (n, _) = tokio::time::timeout(Duration::from_secs(1), client.recv_from(&mut buf)).await.unwrap().unwrap();
        let (source, offset) = parse_socks_addr(&buf[3..n]).unwrap();
        assert_eq!(source.to_string(), destinations[1].to_string());
        assert_eq!(&buf[3 + offset..n], b"reply");
        if close_active {
            let active_name = if alias { format!("socks-idle-{port}-two.test:{port}") } else { destinations[1].to_string() };
            let live = crate::live::active().into_iter().find(|flow| flow.meta.target == active_name).unwrap();
            let (app, mut reopened) = crate::udp::pipe_pair();
            router.test_datagrams.lock().as_mut().unwrap().push_back(("DIRECT".into(), app));
            // Keep the next cleanup tick in the future while exercising the
            // packet-entry closed-flow path, rather than the periodic path.
            tokio::time::pause();
            let frozen = tokio::time::Instant::now();
            live.close();
            client.send_to(&packets[1], bound.to_string()).await.unwrap();
            let deadline = std::time::Instant::now() + Duration::from_secs(1);
            let packet = loop {
                if let Ok(packet) = reopened.rx.try_recv() { break packet; }
                assert!(std::time::Instant::now() < deadline, "closed flow must open a fresh transport");
                // A runnable test prevents automatic paused-clock advancement.
                tokio::task::yield_now().await;
            };
            assert_eq!(tokio::time::Instant::now(), frozen);
            tokio::time::resume();
            assert_eq!(packet.data, b"ping");
            tokio::time::timeout(Duration::from_millis(100), peers[active].tx.closed()).await
                .expect("explicit closure must retire the previous transport despite recent downstream activity");
            assert!(!reopened.tx.is_closed());
            drop(control);
            tokio::time::timeout(Duration::from_secs(1), task).await.unwrap().unwrap();
            tokio::time::timeout(Duration::from_millis(100), reopened.tx.closed()).await.unwrap();
            return;
        }
        advance_clock(31).await;
        assert!(!peers[active].tx.is_closed(), "recent downstream traffic must survive an upstream-only flow timeout");
        peers[active].tx.send(Packet { addr: destinations[1].clone(), data: b"downstream only".to_vec() }).await.unwrap();
        let (n, _) = tokio::time::timeout(Duration::from_secs(1), client.recv_from(&mut buf)).await.unwrap().unwrap();
        let (source, offset) = parse_socks_addr(&buf[3..n]).unwrap();
        assert_eq!(source.to_string(), destinations[1].to_string());
        assert_eq!(&buf[3 + offset..n], b"downstream only");
        // A flow that still receives must stay listed: the guard audit and the
        // API can close only listed flows, and closing it must stop its replies.
        let active_name = if alias { format!("socks-idle-{port}-two.test:{port}") } else { destinations[1].to_string() };
        let listed = crate::live::active().into_iter().find(|flow| flow.meta.target == active_name)
            .expect("a downstream-only flow must stay listed while its replies are delivered");
        advance_clock(30).await;
        peers[active].tx.send(Packet { addr: destinations[1].clone(), data: b"still flowing".to_vec() }).await.unwrap();
        let (n, _) = tokio::time::timeout(Duration::from_secs(1), client.recv_from(&mut buf)).await.unwrap().unwrap();
        assert_eq!(&buf[3 + parse_socks_addr(&buf[3..n]).unwrap().1..n], b"still flowing");
        advance_clock(31).await;
        assert!(crate::live::active().iter().any(|flow| flow.id == listed.id),
            "downstream delivered 31 seconds ago keeps the flow listed");
        listed.close();
        peers[active].tx.send(Packet { addr: destinations[1].clone(), data: b"after close".to_vec() }).await.unwrap();
        assert!(tokio::time::timeout(Duration::from_millis(200), client.recv_from(&mut buf)).await.is_err(),
            "a closed flow must not deliver further replies");
        advance_clock(61).await;
        tokio::time::timeout(Duration::from_millis(100), peers[active].tx.closed()).await
            .expect("the final idle reference must retire the association while TCP stays open");
        assert!(peers[active].rx.is_closed());
        let (app, mut reopened) = crate::udp::pipe_pair();
        router.test_datagrams.lock().as_mut().unwrap().push_back(("DIRECT".into(), app));
        client.send_to(&packets[0], bound.to_string()).await.unwrap();
        assert_eq!(tokio::time::timeout(Duration::from_secs(1), reopened.rx.recv()).await.unwrap().unwrap().data, b"ping");
        drop(control);
        tokio::time::timeout(Duration::from_secs(1), task).await.unwrap().unwrap();
        tokio::time::timeout(Duration::from_millis(100), reopened.tx.closed()).await.unwrap();
    }

    #[tokio::test]
    async fn idle_socks_alias_associations_retire_separately_and_can_reopen() {
        assert_socks_idle_associations_retire(true, false).await;
    }

    #[tokio::test]
    async fn shared_socks_association_survives_until_its_final_target_is_idle() {
        assert_socks_idle_associations_retire(false, false).await;
    }

    #[tokio::test]
    async fn explicitly_closed_socks_flow_retires_recently_active_transport_before_next_packet() {
        for alias in [false, true] {
            assert_socks_idle_associations_retire(alias, true).await;
        }
    }

    #[test]
    fn udp_associations_keep_guard_ownership_while_plain_flows_share() {
        let first=super::UdpAssociationKey::new("P","service:443",false,Some(0));
        let second=super::UdpAssociationKey::new("P","service:443",false,Some(1));
        let mut associations=std::collections::HashMap::new();
        associations.insert(first.clone(),"guard zero");
        associations.insert(second.clone(),"guard one");
        assert_eq!(associations.len(),2);
        assert_eq!(associations[&first],"guard zero");
        assert_eq!(associations[&second],"guard one");
        assert_ne!(first,super::UdpAssociationKey::new("P","service:443",true,None));
        assert_eq!(super::UdpAssociationKey::new("P","a:443",false,None),super::UdpAssociationKey::new("P","b:53",false,None));
        assert_ne!(super::UdpAssociationKey::new("P","a:443",true,None),super::UdpAssociationKey::new("P","b:443",true,None));
    }
    #[tokio::test]
    async fn socks5_rejects_invalid_request_version_and_reserved_byte() {
        for (version, reserved) in [(4, 0), (5, 1)] {
            let (mut client, mut server) = tokio::io::duplex(128);
            client.write_all(&[5, 1, 0, version, 1, reserved, 1, 127, 0, 0, 1, 0, 80]).await.unwrap();
            assert!(socks5_request(&mut server, None).await.unwrap_err().to_string().contains("request version"));
        }
    }

    #[tokio::test]
    async fn a_pipelined_connect_hello_is_inspected_before_opening_any_outbound() {
        let cfg = crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n[Egress Guard]\nchatgpt = domains=chatgpt.com, expect-ip=203.0.113.0/28\n").unwrap();
        let router = Arc::new(Router::new(&cfg).unwrap());
        router.set_network_environment(Default::default());
        let (_peer, outbound) = tokio::io::duplex(1024);
        *router.test_streams.lock() = Some([(String::from("DIRECT"), Box::new(outbound) as BoxStream)].into());
        let (_client, server) = tokio::io::duplex(65536);
        tokio::time::timeout(Duration::from_secs(1), open_after_name(
            server, &router, &Target::new("192.0.2.1", 443), ConnInfo::default(),
            b"HTTP/1.1 200 Connection Established\r\n\r\n", tls_hello("chatgpt.com"),
        )).await.unwrap().unwrap();
        let status = router.guard().status_json(&|_| Vec::new());
        assert!(status.contains("sends it directly"), "the pipelined name must be guarded: {status}");
    }
    #[tokio::test]
    async fn lan_clients_are_limited_to_private_addresses_and_may_have_to_authenticate() {
        let cfg = crate::config::Config::parse("[General]\nallow-lan = true\nhttp-listen = 127.0.0.1:6252\nsocks5-listen = 6253\nlan-auth = me:secret\n[Rule]\nFINAL,DIRECT\n").unwrap();
        assert_eq!(cfg.general.http_listen.as_deref(), Some("0.0.0.0:6252"));
        assert_eq!(cfg.general.socks5_listen.as_deref(), Some("0.0.0.0:6253"));
        let lan = LanPolicy::new(&cfg.general).unwrap();
        for (ip, admitted, auth) in [("127.0.0.1", true, false), ("::1", true, false), ("192.168.1.20", true, true), ("10.1.2.3", true, true),
                                      ("fe80::1", true, true), ("203.0.113.9", false, true), ("8.8.8.8", false, true)] {
            let ip: std::net::IpAddr = ip.parse().unwrap();
            assert_eq!(lan.admits(ip), admitted, "{ip}");
            if admitted { assert_eq!(lan.credentials_for(ip).is_some(), auth, "{ip}"); }
        }
        let narrow = crate::config::Config::parse("[General]\nlan-allowed-ips = 192.168.8.0/24\n[Rule]\nFINAL,DIRECT\n").unwrap();
        let narrow = LanPolicy::new(&narrow.general).unwrap();
        assert!(narrow.admits("192.168.8.7".parse().unwrap()) && !narrow.admits("192.168.9.7".parse().unwrap()));
        assert!(crate::config::Config::parse("[General]\ngateway-mode = true\n[Rule]\nFINAL,DIRECT\n").unwrap().general.gateway_mode, "kept, and inactive until enhanced mode runs");
        assert!(crate::config::Config::parse("[General]\nlan-auth = nopassword\n[Rule]\nFINAL,DIRECT\n").is_err());

        let head = format!("CONNECT a.example:443 HTTP/1.1\r\nHost: a.example\r\nProxy-Authorization: Basic {}\r\n\r\n", base64::Engine::encode(&base64::engine::general_purpose::STANDARD, "me:secret"));
        assert!(http_authorized(&head, "me", "secret"));
        assert!(!http_authorized(&head, "me", "other"));
        assert!(!http_authorized("CONNECT a.example:443 HTTP/1.1\r\n\r\n", "me", "secret"));

        // SOCKS5 username/password (RFC 1929), right and wrong.
        let credentials = ("me".to_string(), "secret".to_string());
        for (password, accepted) in [("secret", true), ("wrong", false)] {
            let (mut client, mut server) = tokio::io::duplex(1024);
            let credentials = credentials.clone();
            let task = tokio::spawn(async move { socks5_request(&mut server, Some(&credentials)).await });
            client.write_all(&[5, 2, 0, 2]).await.unwrap();
            let mut choice = [0u8; 2];
            client.read_exact(&mut choice).await.unwrap();
            assert_eq!(choice, [5, 2], "the server picks username/password");
            let mut auth = vec![1, 2];
            auth.extend_from_slice(b"me");
            auth.push(password.len() as u8);
            auth.extend_from_slice(password.as_bytes());
            client.write_all(&auth).await.unwrap();
            let mut status = [0u8; 2];
            client.read_exact(&mut status).await.unwrap();
            assert_eq!(status, if accepted { [1, 0] } else { [1, 1] });
            if accepted {
                client.write_all(&[5, 1, 0, 3, 9]).await.unwrap();
                client.write_all(b"a.example").await.unwrap();
                client.write_all(&443u16.to_be_bytes()).await.unwrap();
            }
            let result = task.await.unwrap();
            assert_eq!(result.is_ok(), accepted);
        }
        // A client that offers only "no authentication" is turned away when credentials are set.
        let (mut client, mut server) = tokio::io::duplex(1024);
        let task = tokio::spawn(async move { socks5_request(&mut server, Some(&credentials)).await });
        client.write_all(&[5, 1, 0]).await.unwrap();
        let mut choice = [0u8; 2];
        client.read_exact(&mut choice).await.unwrap();
        assert_eq!(choice, [5, 0xff]);
        assert!(task.await.unwrap().is_err());
    }

    use super::*;

    fn short_handshake(slots: &Arc<Semaphore>) -> Handshake {
        let mut handshake = Handshake::admit(slots).unwrap();
        handshake.deadline = tokio::time::Instant::now() + Duration::from_millis(60);
        handshake
    }

    #[tokio::test]
    async fn handshake_admission_is_bounded_and_released_before_relay() {
        let slots = Arc::new(Semaphore::new(2));
        let first = Handshake::admit(&slots).unwrap();
        let second = Handshake::admit(&slots).unwrap();
        assert!(Handshake::admit(&slots).is_err());
        let (mut client, mut server) = tokio::io::duplex(1024);
        client.write_all(b"CONNECT example.com:443 HTTP/1.1\r\n\r\n").await.unwrap();
        let (head, _) = first.run(http_head(&mut server)).await.unwrap().unwrap();
        assert!(head.starts_with(b"CONNECT"));
        let next = Handshake::admit(&slots).expect("negotiated connection no longer consumes a slot");
        // The negotiated socket remains usable, independently of admission.
        client.write_all(b"relay").await.unwrap();
        let mut data = [0; 5];
        server.read_exact(&mut data).await.unwrap();
        assert_eq!(&data, b"relay");
        drop((second, next));
        assert_eq!(slots.available_permits(), 2);
    }

    #[tokio::test]
    async fn http_idle_and_trickling_headers_hit_the_absolute_deadline() {
        let slots = Arc::new(Semaphore::new(1));
        for trickle in [false, true] {
            let (mut client, mut server) = tokio::io::duplex(1024);
            let writer = tokio::spawn(async move {
                loop {
                    if trickle && client.write_all(b"a").await.is_err() { return; }
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
            });
            let result = short_handshake(&slots).run(http_head(&mut server)).await;
            assert!(result.unwrap_err().to_string().contains("timed out"));
            assert_eq!(slots.available_permits(), 1);
            writer.abort();
        }
    }

    #[tokio::test]
    async fn socks_deadline_covers_greeting_methods_request_address_and_port() {
        let slots = Arc::new(Semaphore::new(1));
        for partial in [
            &b""[..], &b"\x05"[..], &b"\x05\x02\x00"[..],
            &b"\x05\x01\x00"[..], &b"\x05\x01\x00\x05\x01"[..],
            &b"\x05\x01\x00\x05\x01\x00\x03\x04ab"[..],
            &b"\x05\x01\x00\x05\x01\x00\x01\x7f\x00\x00\x01\x00"[..],
        ] {
            let (mut client, mut server) = tokio::io::duplex(1024);
            client.write_all(partial).await.unwrap();
            let result = short_handshake(&slots).run(socks5_request(&mut server, None)).await;
            assert!(result.unwrap_err().to_string().contains("timed out"), "{partial:?}");
            assert_eq!(slots.available_permits(), 1);
        }
        let (mut client, mut server) = tokio::io::duplex(1024);
        client.write_all(b"\x05\x01\x00\x05\x01\x00\x03\x04test\x01\xbb").await.unwrap();
        let (command, target) = short_handshake(&slots).run(socks5_request(&mut server, None)).await.unwrap();
        assert_eq!(command, 1);
        assert_eq!(target.to_string(), "test:443");
        assert_eq!(slots.available_permits(), 1);
    }

    #[tokio::test]
    async fn accept_errors_are_retried_instead_of_stopping_the_listener() {
        let mut attempts = 0;
        let result = accept_with_backoff("test", || {
            attempts += 1;
            std::future::ready(if attempts < 3 {
                Err(std::io::Error::from_raw_os_error(libc::EMFILE))
            } else { Ok(42) })
        }).await;
        assert_eq!(result, 42);
        assert_eq!(attempts, 3);
    }

    fn tls_hello(name: &str) -> Vec<u8> {
        let tls = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions().unwrap().with_root_certificates(rustls::RootCertStore::empty()).with_no_client_auth();
        let mut client = rustls::ClientConnection::new(Arc::new(tls), name.to_string().try_into().unwrap()).unwrap();
        let mut records = Vec::new();
        client.write_tls(&mut records).unwrap();
        records
    }

    /// A client that only checks it can get through (WPS's pings): it closes the moment it
    /// hears "200", before sending anything. It is named all the same.
    #[tokio::test]
    async fn a_client_that_closes_on_the_first_reply_is_still_named() {
        let cfg = crate::config::Config::parse("[Rule]\nFINAL,REJECT\n[Egress Guard]\nchatgpt = domains=chatgpt.com, expect-ip=203.0.113.0/28\n").unwrap();
        let router = Arc::new(Router::new(&cfg).unwrap());
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (sock, _) = listener.accept().await.unwrap();
            http_conn(sock, router).await
        });
        let mut client = TcpStream::connect(addr).await.unwrap();
        let local = client.local_addr().unwrap();
        client.write_all(b"CONNECT closes-at-once.example:443 HTTP/1.1\r\nHost: closes-at-once.example:443\r\n\r\n").await.unwrap();
        let mut reply = [0u8; 64];
        let n = client.read(&mut reply).await.unwrap();
        assert!(String::from_utf8_lossy(&reply[..n]).starts_with("HTTP/1.1 200"));
        drop(client);
        let _ = tokio::time::timeout(Duration::from_secs(5), server).await;
        let me = std::env::current_exe().unwrap().file_name().unwrap().to_string_lossy().into_owned();
        let record = crate::conns::recent().into_iter().rev().find(|c| c.src.as_deref() == Some(&local.to_string()));
        assert_eq!(record.and_then(|c| c.process), Some(me), "identified before it was told to go on");
    }

    #[tokio::test]
    async fn a_proxy_request_for_a_bare_address_is_guarded_by_the_name_it_sends() {
        // The rules send everything directly; the guard refuses that for chatgpt.com. The
        // client asks for an address only, then names chatgpt.com in its TLS hello.
        let cfg = crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n[Egress Guard]\nchatgpt = domains=chatgpt.com, expect-ip=203.0.113.0/28\n").unwrap();
        let router = Arc::new(Router::new(&cfg).unwrap());
        for socks in [false, true] {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();
            let r = router.clone();
            let server = tokio::spawn(async move {
                let (sock, _) = listener.accept().await.unwrap();
                if socks { socks5_conn(sock, r).await } else { http_conn(sock, r).await }
            });
            let mut client = TcpStream::connect(addr).await.unwrap();
            let mut reply = vec![0u8; 64];
            if socks {
                client.write_all(&[5, 1, 0]).await.unwrap();
                client.read_exact(&mut reply[..2]).await.unwrap();
                client.write_all(&[5, 1, 0, 1, 203, 0, 113, 9, 1, 187]).await.unwrap();
                client.read_exact(&mut reply[..10]).await.unwrap();
                assert_eq!(reply[1], 0, "told to go on");
            } else {
                client.write_all(b"CONNECT 203.0.113.9:443 HTTP/1.1\r\nHost: 203.0.113.9:443\r\n\r\n").await.unwrap();
                let n = client.read(&mut reply).await.unwrap();
                assert!(String::from_utf8_lossy(&reply[..n]).starts_with("HTTP/1.1 200"));
            }
            client.write_all(&tls_hello("chatgpt.com")).await.unwrap();
            let closed = tokio::time::timeout(Duration::from_secs(2), client.read(&mut reply)).await;
            assert!(matches!(closed, Ok(Ok(0)) | Ok(Err(_))), "refused at once, not sent directly to the address");
            server.await.unwrap().unwrap();
        }
        // Like the tunnel: an address whose hello names a guarded service goes to that name.
        assert!(crate::conns::recent().iter().any(|c| c.target == "chatgpt.com:443" && c.rule == "GUARD,chatgpt"),
                "the guard judged it by the name");
    }

    /// A router whose rules send `name` DIRECT and everything else to REJECT: a connection
    /// that is not routed by `name` fails. Its DIRECT connections go to `peer`.
    fn fake_ip_router(name: &str, guard: &str) -> (Arc<Router>, tokio::io::DuplexStream) {
        let cfg = crate::config::Config::parse(&format!("[Rule]\nDOMAIN,{name},DIRECT\nFINAL,REJECT\n{guard}")).unwrap();
        let router = Arc::new(Router::new(&cfg).unwrap());
        router.set_network_environment(Default::default());
        let (peer, outbound) = tokio::io::duplex(65536);
        *router.test_streams.lock() = Some([(String::from("DIRECT"), Box::new(outbound) as BoxStream)].into());
        (router, peer)
    }

    async fn serve_one(router: Arc<Router>, socks: bool) -> (TcpStream, tokio::task::JoinHandle<Result<()>>) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (sock, _) = listener.accept().await.unwrap();
            if socks { socks5_conn(sock, router).await } else { http_conn(sock, router).await }
        });
        (TcpStream::connect(addr).await.unwrap(), server)
    }

    /// Asks the proxy to CONNECT to `addr` (HTTP or SOCKS5) and returns whether it said yes.
    async fn connect_to(client: &mut TcpStream, socks: bool, addr: SocketAddr) -> bool {
        let mut reply = vec![0u8; 64];
        if socks {
            client.write_all(&[5, 1, 0]).await.unwrap();
            client.read_exact(&mut reply[..2]).await.unwrap();
            let mut request = vec![5, 1, 0];
            Target::from(addr).write_socks_addr(&mut request).unwrap();
            client.write_all(&request).await.unwrap();
            client.read_exact(&mut reply[..10]).await.is_ok() && reply[1] == 0
        } else {
            client.write_all(format!("CONNECT {addr} HTTP/1.1\r\nHost: {addr}\r\n\r\n").as_bytes()).await.unwrap();
            let n = client.read(&mut reply).await.unwrap_or(0);
            String::from_utf8_lossy(&reply[..n]).starts_with("HTTP/1.1 200")
        }
    }

    /// 2026-11-26: the Gemini app resolved its names through the system DNS (Sluice's, in
    /// enhanced mode), then asked the system proxy to CONNECT to the fake address it got. The
    /// proxy sent that address to the node, which never answered. Now the proxy listeners go
    /// by the name the address stands for, exactly as the tunnel does.
    #[tokio::test]
    async fn a_proxy_client_that_resolved_a_fake_address_reaches_the_name_it_meant() {
        let pool = Arc::new(crate::fakeip::Pool::new("198.18.0.0".parse().unwrap(), 15));
        let _installed = crate::fakeip::install(pool.clone());
        for (socks, name) in [(false, "fake-connect.example"), (true, "fake-socks.example")] {
            let fake = SocketAddr::new(pool.alloc(name).into(), 443);
            let (router, mut peer) = fake_ip_router(name, "");
            let (mut client, server) = serve_one(router, socks).await;
            assert!(connect_to(&mut client, socks, fake).await, "{name}: told to go on");
            client.write_all(b"hello").await.unwrap();
            let mut got = [0u8; 5];
            tokio::time::timeout(Duration::from_secs(2), peer.read_exact(&mut got)).await.unwrap().unwrap();
            assert_eq!(&got, b"hello", "{name}: carried to the destination");
            drop(client);
            drop(peer);
            let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
            let record = crate::conns::recent().into_iter().rev().find(|c| c.target.starts_with(name)).expect("recorded");
            assert_eq!((record.target.as_str(), record.rule.as_str()), (format!("{name}:443").as_str(), format!("DOMAIN,{name}").as_str()));
        }
        // A plain request whose URI holds the fake address: sent to the name, with that name as
        // its Host (not the address, which a virtual host would not know).
        let name = "fake-plain.example";
        let fake = pool.alloc(name);
        let (router, mut peer) = fake_ip_router(name, "");
        let (mut client, server) = serve_one(router, false).await;
        client.write_all(format!("GET http://{fake}/page HTTP/1.1\r\nHost: {fake}\r\n\r\n").as_bytes()).await.unwrap();
        let mut head = vec![0u8; 256];
        let n = tokio::time::timeout(Duration::from_secs(2), peer.read(&mut head)).await.unwrap().unwrap();
        let head = String::from_utf8_lossy(&head[..n]).to_string();
        assert!(head.starts_with("GET /page HTTP/1.1\r\nHost: fake-plain.example\r\n"), "{head}");
        drop((client, peer));
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    }

    /// A fake address the table no longer has (an answer cached before a restart): the name
    /// the client then sends routes it; with no name it is refused, never sent anywhere.
    #[tokio::test]
    async fn a_lost_fake_address_goes_by_the_name_it_sends_or_nowhere() {
        let pool = Arc::new(crate::fakeip::Pool::new("198.18.0.0".parse().unwrap(), 15));
        let _installed = crate::fakeip::install(pool.clone());
        let name = "lost-fake.example";
        for socks in [false, true] {
            let (router, mut peer) = fake_ip_router(name, "");
            let (mut client, server) = serve_one(router, socks).await;
            assert!(connect_to(&mut client, socks, "198.18.0.250:443".parse().unwrap()).await);
            let hello = tls_hello(name);
            client.write_all(&hello).await.unwrap();
            let mut got = vec![0u8; hello.len()];
            tokio::time::timeout(Duration::from_secs(2), peer.read_exact(&mut got)).await.unwrap().unwrap();
            assert_eq!(got, hello, "the hello itself reaches {name}");
            drop((client, peer));
            let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        }
        let (router, _peer) = fake_ip_router(name, "");
        let (mut client, server) = serve_one(router.clone(), false).await;
        assert!(connect_to(&mut client, false, "198.18.0.251:443".parse().unwrap()).await);
        client.write_all(b"\x16\x03\x01\x00\x02\x01\x00").await.unwrap();   // a hello with no name in it
        let mut buf = [0u8; 8];
        let closed = tokio::time::timeout(Duration::from_secs(5), client.read(&mut buf)).await;
        assert!(matches!(closed, Ok(Ok(0)) | Ok(Err(_))), "closed: the app asks DNS again");
        server.await.unwrap().unwrap();
        assert!(router.test_streams.lock().as_ref().is_some_and(|q| q.len() == 1), "nothing was opened");
        assert!(pool.stats().stale_refused.load(std::sync::atomic::Ordering::Relaxed) >= 1);
        assert_eq!(pool.stats().dial_refused.load(std::sync::atomic::Ordering::Relaxed), 0, "refused at the gate, not at the last check");
    }

    /// The egress guard sees the name behind a fake address on the proxy listeners as on the
    /// tunnel: the rules send everything DIRECT, the guard refuses that for its domain.
    #[tokio::test]
    async fn a_fake_address_of_a_guarded_name_is_guarded_on_the_proxy_listeners() {
        let pool = Arc::new(crate::fakeip::Pool::new("198.18.0.0".parse().unwrap(), 15));
        let _installed = crate::fakeip::install(pool.clone());
        let name = "fake-guarded.chatgpt.com";
        let fake = SocketAddr::new(pool.alloc(name).into(), 443);
        let cfg = crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n[Egress Guard]\nchatgpt = domains=chatgpt.com, expect-ip=203.0.113.0/28\n").unwrap();
        let router = Arc::new(Router::new(&cfg).unwrap());
        for socks in [false, true] {
            let (mut client, server) = serve_one(router.clone(), socks).await;
            assert!(connect_to(&mut client, socks, fake).await);
            client.write_all(&tls_hello(name)).await.unwrap();
            let mut buf = [0u8; 8];
            let closed = tokio::time::timeout(Duration::from_secs(5), client.read(&mut buf)).await;
            assert!(matches!(closed, Ok(Ok(0)) | Ok(Err(_))), "refused, not sent directly");
            server.await.unwrap().unwrap();
        }
        assert!(crate::conns::recent().iter().any(|c| c.target == format!("{name}:443") && c.rule == "GUARD,chatgpt"),
                "judged by the guard under its name");
    }

    /// SOCKS5 UDP to a fake address: sent to the name it stands for, and every reply comes
    /// back as from the fake address the client used (a QUIC client drops anything else).
    #[tokio::test]
    async fn socks_udp_to_a_fake_address_is_sent_to_its_name_and_answered_from_that_address() {
        let pool = Arc::new(crate::fakeip::Pool::new("198.18.0.0".parse().unwrap(), 15));
        let _installed = crate::fakeip::install(pool.clone());
        let echo = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let fake = SocketAddr::new(pool.alloc("localhost").into(), echo.local_addr().unwrap().port());
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nDOMAIN,localhost,DIRECT\nFINAL,REJECT").unwrap()).unwrap());
        let mut control = TcpStream::connect(listener.local_addr().unwrap()).await.unwrap();
        let task = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            socks5_udp_associate(socket, router).await.unwrap();
        });
        let mut head = [0u8; 3];
        control.read_exact(&mut head).await.unwrap();
        let bound = crate::udp::read_socks_addr(&mut control).await.unwrap();
        let client = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let mut packet = vec![0, 0, 0];
        Target::from(fake).write_socks_addr(&mut packet).unwrap();
        packet.extend_from_slice(b"ping");
        client.send_to(&packet, bound.to_string()).await.unwrap();
        let mut buf = [0u8; 128];
        let (n, from) = tokio::time::timeout(Duration::from_secs(2), echo.recv_from(&mut buf)).await.unwrap().unwrap();
        assert_eq!(&buf[..n], b"ping", "reached the name's real address");
        echo.send_to(b"pong", from).await.unwrap();
        let (n, _) = tokio::time::timeout(Duration::from_secs(2), client.recv_from(&mut buf)).await.unwrap().unwrap();
        let (source, offset) = parse_socks_addr(&buf[3..n]).unwrap();
        assert_eq!(source.to_string(), fake.to_string(), "answered as from the fake address it asked for");
        assert_eq!(&buf[3 + offset..n], b"pong");
        let live = crate::live::active().into_iter().find(|c| c.meta.target == format!("localhost:{}", fake.port())).expect("listed by its name");
        assert_eq!(live.down.load(std::sync::atomic::Ordering::Relaxed), 4);
        drop(control);
        tokio::time::timeout(Duration::from_secs(2), task).await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn closing_socks_control_cancels_a_blocked_udp_worker_and_its_reply_task() {
        let (network, mut remote) = crate::udp::pipe_pair();
        let capacity = network.tx.max_capacity();
        for _ in 0..capacity {
            network.tx.send(Packet { addr: Target::new("127.0.0.1", 9), data: vec![0] }).await.unwrap();
        }
        let ss = crate::proxy::ss2022::Ss2022::new(crate::proxy::ss2022::Kind::Aes256, "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=").unwrap();
        let app = ss.open_udp(network, Target::new("127.0.0.1", 12345));
        let observed = app.tx.clone();
        let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT").unwrap()).unwrap());
        *router.test_datagrams.lock() = Some(std::collections::VecDeque::from([("DIRECT".into(), app)]));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mut control = TcpStream::connect(listener.local_addr().unwrap()).await.unwrap();
        let task = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            socks5_udp_associate(socket, router).await.unwrap();
        });
        let mut head = [0; 3];
        control.read_exact(&mut head).await.unwrap();
        assert_eq!(head, [5, 0, 0]);
        let bound = crate::udp::read_socks_addr(&mut control).await.unwrap();
        let client = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let destination = Target::from(client.local_addr().unwrap());
        let mut packet = vec![0, 0, 0];
        destination.write_socks_addr(&mut packet).unwrap();
        packet.extend_from_slice(b"queued payload");
        client.send_to(&packet, bound.to_string()).await.unwrap();
        tokio::time::timeout(Duration::from_secs(1), async {
            // The live flow is installed only after sending to the protocol pipe;
            // restored input capacity then proves its worker consumed the packet.
            while !crate::live::active().iter().any(|flow| flow.meta.target == destination.to_string())
                || observed.capacity() != observed.max_capacity() {
                tokio::task::yield_now().await;
            }
        }).await.expect("SOCKS packet must reach the blocked protocol worker");
        drop(observed);
        drop(control);
        tokio::time::timeout(Duration::from_secs(1), task).await.unwrap().unwrap();
        tokio::time::timeout(Duration::from_millis(100), remote.tx.closed()).await
            .expect("closing control must retire the reply task and release the blocked worker");
        assert!(remote.rx.is_closed());
        let mut received = 0;
        while let Some(packet) = remote.rx.recv().await {
            assert_eq!(packet.data, [0], "old SOCKS payload must not escape after closure");
            received += 1;
        }
        assert_eq!(received, capacity);
    }

    #[tokio::test]
    async fn socks_udp_flow_is_listed_and_removed_with_control_connection() {
        let echo = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let destination = echo.local_addr().unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT").unwrap()).unwrap());
        let mut control = TcpStream::connect(listener.local_addr().unwrap()).await.unwrap();
        let task = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            socks5_udp_associate(socket, router).await.unwrap();
        });
        let mut head = [0u8; 3];
        control.read_exact(&mut head).await.unwrap();
        assert_eq!(head, [5, 0, 0]);
        let bound = crate::udp::read_socks_addr(&mut control).await.unwrap();
        let client = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let mut packet = vec![0, 0, 0];
        Target::from(destination).write_socks_addr(&mut packet).unwrap();
        packet.extend_from_slice(b"ping");
        client.send_to(&packet, bound.to_string()).await.unwrap();
        let mut buf = [0u8; 128];
        let (n, from) = tokio::time::timeout(Duration::from_secs(2), echo.recv_from(&mut buf)).await.unwrap().unwrap();
        assert_eq!(&buf[..n], b"ping");
        echo.send_to(b"pong", from).await.unwrap();
        let (n, _) = tokio::time::timeout(Duration::from_secs(2), client.recv_from(&mut buf)).await.unwrap().unwrap();
        assert_eq!(&buf[n - 4..n], b"pong");
        let unrelated = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        unrelated.send_to(&packet, bound.to_string()).await.unwrap();
        assert!(tokio::time::timeout(Duration::from_millis(200), echo.recv_from(&mut buf)).await.is_err());
        let live = crate::live::active().into_iter().find(|c| c.meta.target == destination.to_string()).unwrap();
        assert_eq!(live.meta.network, "UDP");
        assert_eq!(live.up.load(std::sync::atomic::Ordering::Relaxed), 4);
        assert_eq!(live.down.load(std::sync::atomic::Ordering::Relaxed), 4);
        drop(control);
        tokio::time::timeout(Duration::from_secs(2), task).await.unwrap().unwrap();
        assert!(!crate::live::active().iter().any(|c| c.id == live.id));
    }
}
