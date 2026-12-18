//! DNS: fake-IP answers for TUN mode, and a resolver that bypasses the system one.
//!
//! The resolver speaks plain UDP, DNS over HTTPS (h2), DNS over TLS and DNS over QUIC,
//! queries every upstream at once and keeps the fastest answer, caches answers for as
//! long as their TTL allows, and honours the `[Host]` section (static addresses and
//! per-domain upstreams).

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::Arc;
use parking_lot::{Mutex, RwLock};
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Context, Result};
use bytes::Bytes;
use log::debug;
use rand::Rng;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::config::Config;
use crate::reload::RouterHandle;
use crate::util::{udp_socket, udp_socket_std, BoxStream, Target};

pub(crate) mod https;
pub(crate) mod privacy;
#[cfg(test)]
mod privacy_tests;

const TYPE_A: u16 = 1;
const TYPE_AAAA: u16 = 28;
const TYPE_OPT: u16 = 41;
const FAKE_TTL: u32 = 1;
const STATIC_TTL: u32 = 60;
/// How long an answer without records (NXDOMAIN, NODATA) is cached.
const NEGATIVE_TTL: u32 = 30;
const MAX_TTL: u32 = 86400;
const UPSTREAM_TIMEOUT: Duration = Duration::from_secs(3);
const MAX_CACHE: usize = 4096;

/// Answers DNS for enhanced mode: names get addresses from the fake-IP pool
/// ([`crate::fakeip::Pool`], which also remembers what each one stands for).
pub struct FakeDns {
    pool: Arc<crate::fakeip::Pool>,
    upstream: Vec<SocketAddr>,
}

impl FakeDns {
    /// With a pool of its own, kept in memory (tests, probes).
    pub fn new(net: Ipv4Addr, prefix: u8, upstream: Vec<SocketAddr>) -> Self {
        FakeDns::with_pool(Arc::new(crate::fakeip::Pool::new(net, prefix)), upstream)
    }

    /// Answering from `pool`, the one installed for the running enhanced mode.
    pub fn with_pool(pool: Arc<crate::fakeip::Pool>, upstream: Vec<SocketAddr>) -> Self {
        FakeDns { pool, upstream }
    }

    pub fn pool(&self) -> &Arc<crate::fakeip::Pool> { &self.pool }

    pub fn addr(&self, offset: u32) -> Ipv4Addr { self.pool.addr(offset) }

    pub fn contains(&self, ip: Ipv4Addr) -> bool { self.pool.contains(ip) }

    pub fn lookup(&self, ip: Ipv4Addr) -> Option<String> { self.pool.lookup(ip) }

    /// The fake address for `name` (see [`crate::fakeip::Pool::alloc`]).
    pub fn alloc(&self, name: &str) -> Ipv4Addr { self.pool.alloc(name) }

    /// Whether a UDP packet to `dst` is a DNS query Sluice should answer (`hijack-dns`).
    pub fn hijacks(&self, dst: SocketAddr) -> bool {
        let r = resolver();
        if r.hijack.is_empty() {
            return dst.port() == 53;
        }
        dst.ip() == IpAddr::V4(self.addr(2))
            || r.hijack.iter().any(|(ip, port)| *port == dst.port() && ip.is_none_or(|ip| ip == dst.ip()))
    }

    /// Answers a query received on the TUN. `[Host]` entries come first: static ones are
    /// answered as written, per-domain servers are asked for the real answer. Otherwise A
    /// gets a fake address, AAAA gets nothing (so apps fall back to IPv4), and everything
    /// else goes to the real upstream.
    pub async fn handle(&self, query: &[u8]) -> Option<Vec<u8>> {
        let router = current_router();
        self.handle_routed(query, router.as_deref()).await
    }

    pub(crate) async fn handle_routed(&self, query: &[u8], router: Option<&crate::router::Router>) -> Option<Vec<u8>> {
        if let Some(router) = router {
            return privacy::using(router.dns(), privacy::Cause::new("entry", "fake_dns"), self.handle_routed_inner(query, Some(router))).await;
        }
        self.handle_routed_inner(query, None).await
    }

    async fn handle_routed_inner(&self, query: &[u8], router: Option<&crate::router::Router>) -> Option<Vec<u8>> {
        if let (Some(router), Some(q)) = (router, parse_question(query)) {
            let guard = router.guard();
            if q.qtype == 65 && guard.config.ech && guard.config.local_dns && guard.domain_guard(&q.name).is_some() {
                return Some(match https::answer(router, query, &q).await {
                    Ok(answer) => answer,
                    Err(error) => { debug!("guarded HTTPS {}: {error:#}", q.name); build_response(query, &q, &[], FAKE_TTL) }
                });
            }
        }
        self.handle_guarded(query, router.map(crate::router::Router::guard)).await
    }

    pub(crate) async fn handle_guarded(&self, query: &[u8], guard: Option<&crate::guard::Guard>) -> Option<Vec<u8>> {
        let q = parse_question(query)?;
        // An egress-guarded name is never asked upstream, whatever the type or `[Host]`
        // says: A gets a fake address, everything else (AAAA, HTTPS/SVCB with ECH keys)
        // gets nothing, so the name stays visible to the guard and no resolver learns it.
        if guard.is_some_and(|guard| guard.config.local_dns && guard.domain_guard(&q.name).is_some()) {
            return Some(match q.qtype {
                TYPE_A => { privacy::fake_answer(); build_response(query, &q, &[IpAddr::V4(self.alloc(&q.name))], FAKE_TTL) },
                _ => build_response(query, &q, &[], FAKE_TTL),
            });
        }
        let r = resolver();
        if r.hosts.lookup(&q.name).is_some() { return r.query(query).await.ok(); }
        if let Some(pattern) = r.always_real_pattern(&q.name) {
            return privacy::because(privacy::Cause::new("always_real_ip", pattern), r.query(query)).await.ok();
        }
        match q.qtype {
            TYPE_A => {
                let ip = self.alloc(&q.name);
                privacy::fake_answer();
                Some(build_response(query, &q, &[IpAddr::V4(ip)], FAKE_TTL))
            }
            TYPE_AAAA => Some(build_response(query, &q, &[], FAKE_TTL)),
            _ => match r.query(query).await {
                Ok(resp) => Some(resp),
                // The live egress servers: they follow a same-interface network change.
                Err(_) => {
                    let live = crate::util::egress_dns();
                    privacy::because(privacy::Cause::new("config", "fake-dns-fallback"), exchange(query, if live.is_empty() { &self.upstream } else { &live })).await.ok()
                }
            },
        }
    }
}

// ---------------------------------------------------------------- wire format

struct Question {
    id: u16,
    name: String,
    qtype: u16,
    end: usize,
}

fn be16(p: &[u8], at: usize) -> Option<u16> {
    Some(u16::from_be_bytes([*p.get(at)?, *p.get(at + 1)?]))
}

fn be32(p: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_be_bytes(p.get(at..at + 4)?.try_into().ok()?))
}

fn parse_question(p: &[u8]) -> Option<Question> {
    if p.len() < 12 || p[2] & 0x80 != 0 || be16(p, 4)? != 1 {
        return None;
    }
    let mut pos = 12;
    let mut labels = Vec::new();
    loop {
        let len = *p.get(pos)? as usize;
        pos += 1;
        if len == 0 {
            break;
        }
        if len & 0xC0 != 0 {
            return None;
        }
        labels.push(String::from_utf8_lossy(p.get(pos..pos + len)?).to_ascii_lowercase());
        pos += len;
    }
    let qtype = be16(p, pos)?;
    be16(p, pos + 2)?;
    Some(Question { id: be16(p, 0)?, name: labels.join("."), qtype, end: pos + 4 })
}

/// An answer to `query` with the addresses of the asked-for family among `ips`.
fn build_response(query: &[u8], q: &Question, ips: &[IpAddr], ttl: u32) -> Vec<u8> {
    let answers: Vec<&IpAddr> = ips
        .iter()
        .filter(|ip| matches!((q.qtype, ip), (TYPE_A, IpAddr::V4(_)) | (TYPE_AAAA, IpAddr::V6(_))))
        .collect();
    let rd = query[2] & 0x01;
    let mut out = Vec::with_capacity(q.end + 28 * answers.len());
    out.extend_from_slice(&q.id.to_be_bytes());
    out.extend_from_slice(&[0x80 | rd, 0x80]);
    out.extend_from_slice(&[0, 1]);
    out.extend_from_slice(&(answers.len() as u16).to_be_bytes());
    out.extend_from_slice(&[0, 0, 0, 0]);
    out.extend_from_slice(&query[12..q.end]);
    for ip in answers {
        out.extend_from_slice(&[0xC0, 0x0C]);
        out.extend_from_slice(&q.qtype.to_be_bytes());
        out.extend_from_slice(&[0, 1]);
        out.extend_from_slice(&ttl.to_be_bytes());
        match ip {
            IpAddr::V4(v4) => {
                out.extend_from_slice(&[0, 4]);
                out.extend_from_slice(&v4.octets());
            }
            IpAddr::V6(v6) => {
                out.extend_from_slice(&[0, 16]);
                out.extend_from_slice(&v6.octets());
            }
        }
    }
    out
}

/// A recursive query for `name`/`qtype` with a random id.
fn build_query(name: &str, qtype: u16) -> Result<(u16, Vec<u8>)> {
    let id: u16 = rand::thread_rng().gen();
    let mut q = Vec::with_capacity(32 + name.len());
    q.extend_from_slice(&id.to_be_bytes());
    q.extend_from_slice(&[0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]);
    for label in name.trim_end_matches('.').split('.') {
        if label.is_empty() || label.len() > 63 {
            bail!("invalid domain {name:?}");
        }
        q.push(label.len() as u8);
        q.extend_from_slice(label.as_bytes());
    }
    q.extend_from_slice(&[0]);
    q.extend_from_slice(&qtype.to_be_bytes());
    q.extend_from_slice(&[0, 1]);
    Ok((id, q))
}

fn skip_name(p: &[u8], mut pos: usize) -> Option<usize> {
    loop {
        let b = *p.get(pos)?;
        if b == 0 {
            return Some(pos + 1);
        }
        if b & 0xC0 == 0xC0 {
            return Some(pos + 2);
        }
        pos += 1 + b as usize;
    }
}

/// One resource record: where its TTL sits in the message, plus its type and data.
struct Record<'a> {
    rtype: u16,
    ttl_at: usize,
    data: &'a [u8],
}

/// The answer, authority and additional records of a response.
fn records(p: &[u8]) -> Option<(u16, Vec<Record<'_>>)> {
    let (qd, an, ns, ar) = (be16(p, 4)?, be16(p, 6)?, be16(p, 8)?, be16(p, 10)?);
    let mut pos = 12;
    for _ in 0..qd {
        pos = skip_name(p, pos)? + 4;
    }
    let mut out = Vec::new();
    for _ in 0..an as usize + ns as usize + ar as usize {
        pos = skip_name(p, pos)?;
        let (rtype, rdlen) = (be16(p, pos)?, be16(p, pos + 8)? as usize);
        out.push(Record { rtype, ttl_at: pos + 4, data: p.get(pos + 10..pos + 10 + rdlen)? });
        pos += 10 + rdlen;
    }
    Some((an, out))
}

fn answer_ips(p: &[u8]) -> Vec<IpAddr> {
    let Some((an, recs)) = records(p) else { return Vec::new() };
    recs.iter()
        .take(an as usize)
        .filter_map(|r| match (r.rtype, r.data.len()) {
            (TYPE_A, 4) => Some(IpAddr::from(<[u8; 4]>::try_from(r.data).ok()?)),
            (TYPE_AAAA, 16) => Some(IpAddr::from(<[u8; 16]>::try_from(r.data).ok()?)),
            _ => None,
        })
        .collect()
}

fn parse_a_records(p: &[u8], id: u16) -> Option<Vec<IpAddr>> {
    // A truncated datagram (fewer than three bytes) is not a response; it must not index past the end.
    if be16(p, 0)? != id || *p.get(2)? & 0x80 == 0 {
        return None;
    }
    Some(answer_ips(p).into_iter().filter(IpAddr::is_ipv4).collect())
}

/// How long a response may be cached: its smallest record TTL, or [`NEGATIVE_TTL`]
/// when it has no answers. `None` for errors other than NXDOMAIN and for TTL 0.
fn cache_ttl(p: &[u8]) -> Option<u32> {
    let rcode = *p.get(3)? & 0x0F;
    if rcode != 0 && rcode != 3 {
        return None;
    }
    let (an, recs) = records(p)?;
    let ttls = recs.iter().filter(|r| r.rtype != TYPE_OPT).map(|r| be32(p, r.ttl_at).unwrap_or(0));
    let ttl = if an == 0 { ttls.min().unwrap_or(NEGATIVE_TTL).min(NEGATIVE_TTL) } else { ttls.min()? };
    (ttl > 0).then_some(ttl.min(MAX_TTL))
}

/// Lowers every TTL in a cached response by the seconds it has spent in the cache.
fn age_ttls(p: &mut [u8], elapsed: u32) {
    let Some((_, recs)) = records(p) else { return };
    let spots: Vec<usize> = recs.iter().filter(|r| r.rtype != TYPE_OPT).map(|r| r.ttl_at).collect();
    for at in spots {
        let ttl = be32(p, at).unwrap_or(0).saturating_sub(elapsed).max(1);
        p[at..at + 4].copy_from_slice(&ttl.to_be_bytes());
    }
}

fn type_name(t: u16) -> String {
    match t {
        1 => "A".into(),
        2 => "NS".into(),
        5 => "CNAME".into(),
        6 => "SOA".into(),
        12 => "PTR".into(),
        15 => "MX".into(),
        16 => "TXT".into(),
        28 => "AAAA".into(),
        33 => "SRV".into(),
        65 => "HTTPS".into(),
        t => format!("TYPE{t}"),
    }
}

// ---------------------------------------------------------------- upstreams

/// One DNS server, as written in `dns-server`, `encrypted-dns-server` or `[Host]`.
#[derive(Debug, Clone, PartialEq)]
pub enum Server {
    Udp(SocketAddr),
    /// DNS over HTTPS (h2): `https://host[:port]/path`.
    Https { host: String, port: u16, path: String },
    /// DNS over TLS: `tls://host[:port]`.
    Tls { host: String, port: u16 },
    /// DNS over QUIC: `quic://host[:port]`.
    Quic { host: String, port: u16 },
    /// DNS over HTTPS on HTTP/3: `h3://host[:port]/path`.
    Https3 { host: String, port: u16, path: String },
    /// The system's own servers (`system`, `syslib`).
    System,
}

fn host_port(s: &str, default: u16) -> Result<(String, u16)> {
    if let Some(rest) = s.strip_prefix('[') {
        let (h, tail) = rest.split_once(']').ok_or_else(|| anyhow!("bad address {s:?}"))?;
        let port = match tail.strip_prefix(':') {
            Some(p) => p.parse().with_context(|| format!("bad port in {s:?}"))?,
            None => default,
        };
        return Ok((h.to_string(), port));
    }
    match s.rsplit_once(':') {
        Some((h, p)) if !h.contains(':') => Ok((h.to_string(), p.parse().with_context(|| format!("bad port in {s:?}"))?)),
        _ => Ok((s.to_string(), default)),
    }
}

impl Server {
    pub fn parse(s: &str) -> Result<Self> {
        let s = s.trim();
        if matches!(s, "system" | "syslib") {
            return Ok(Server::System);
        }
        let encrypted = |rest: &str, default: u16| -> Result<(String, u16)> {
            let (h, p) = host_port(rest.trim_end_matches('/'), default)?;
            if h.is_empty() {
                bail!("missing host in {s:?}");
            }
            Ok((h, p))
        };
        if let Some(rest) = s.strip_prefix("https://") {
            let (auth, path) = rest.find('/').map_or((rest, "/dns-query"), |i| (&rest[..i], &rest[i..]));
            let (host, port) = encrypted(auth, 443)?;
            return Ok(Server::Https { host, port, path: path.to_string() });
        }
        if let Some(rest) = s.strip_prefix("h3://") {
            let (auth, path) = rest.find('/').map_or((rest, "/dns-query"), |i| (&rest[..i], &rest[i..]));
            let (host, port) = encrypted(auth, 443)?;
            return Ok(Server::Https3 { host, port, path: path.to_string() });
        }
        if let Some(rest) = s.strip_prefix("tls://") {
            let (host, port) = encrypted(rest, 853)?;
            return Ok(Server::Tls { host, port });
        }
        if let Some(rest) = s.strip_prefix("quic://") {
            let (host, port) = encrypted(rest, 853)?;
            return Ok(Server::Quic { host, port });
        }
        if s.contains("://") {
            bail!("unsupported DNS server {s:?} (use https://, h3://, tls://, quic:// or an IP address)");
        }
        let (h, port) = host_port(s, 53)?;
        let ip: IpAddr = h.parse().with_context(|| format!("DNS server {s:?} must be an IP address"))?;
        Ok(Server::Udp(SocketAddr::new(ip, port)))
    }

    pub fn is_encrypted(&self) -> bool {
        matches!(self, Server::Https { .. } | Server::Https3 { .. } | Server::Tls { .. } | Server::Quic { .. })
    }
}

impl std::fmt::Display for Server {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Server::Udp(a) => write!(f, "{a}"),
            Server::Https { host, port, path } => write!(f, "https://{}{path}", Target::new(host, *port)),
            Server::Tls { host, port } => write!(f, "tls://{}", Target::new(host, *port)),
            Server::Quic { host, port } => write!(f, "quic://{}", Target::new(host, *port)),
            Server::Https3 { host, port, path } => write!(f, "h3://{}{path}", Target::new(host, *port)),
            Server::System => write!(f, "system"),
        }
    }
}

/// A server plus the connections it keeps open: DoH reuses one h2 connection, DoT keeps a
/// few idle TLS connections (RFC 7766 §6.2.1), one query at a time on each.
#[cfg(test)]
type TestExchange = Arc<dyn Fn(&[u8]) -> Result<Vec<u8>> + Send + Sync>;

type H2Session = (h2::client::SendRequest<Bytes>, privacy::Route, Arc<Mutex<privacy::H2Witness>>);

struct Upstream {
    server: Server,
    h2: tokio::sync::Mutex<Option<H2Session>>,
    dot: parking_lot::Mutex<Vec<(BoxStream, Instant, privacy::Route)>>,
    #[cfg(test)]
    test_exchange: Option<TestExchange>,
}

/// An idle DoT connection older than this is dropped rather than tried: servers close
/// theirs after 10–30 s, and a reused one that died costs a round of `DOT_REUSE_TIMEOUT`.
const DOT_IDLE: Duration = Duration::from_secs(15);
/// A reused connection that does not answer in this long is presumed dead (the server
/// closed it, or the Mac slept); the query moves on to another or a new connection.
const DOT_REUSE_TIMEOUT: Duration = Duration::from_millis(1500);
const DOT_POOL: usize = 4;

impl Upstream {
    fn new(server: Server) -> Arc<Self> {
        Arc::new(Upstream { server, h2: tokio::sync::Mutex::new(None), dot: parking_lot::Mutex::new(Vec::new()), #[cfg(test)] test_exchange: None })
    }

    fn idle_dot(&self) -> Option<(BoxStream, privacy::Route)> {
        let mut pool = self.dot.lock();
        pool.retain(|(_, since, _)| since.elapsed() < DOT_IDLE);
        pool.pop().map(|(stream, _, route)| (stream, route))
    }

    fn keep_dot(&self, stream: BoxStream, route: privacy::Route) {
        let mut pool = self.dot.lock();
        if pool.len() >= DOT_POOL { pool.remove(0); }
        pool.push((stream, Instant::now(), route));
    }
}

tokio::task_local! {
    /// Set while connecting to an encrypted server: names resolved then (the server's
    /// own, or a proxy's) use plain upstreams only, so DoH can't wait on itself.
    static BOOTSTRAP: ();
    static BOOTSTRAP_SERVER: ();
    static BOOTSTRAP_SYSTEM: ();
    static PROXY_ENDPOINT: ();
    static DNS_OUTBOUND: Option<String>;
    static BUILD_RESOLVER: Arc<Resolver>;
}

pub(crate) async fn bootstrap_with<T>(resolver: Arc<Resolver>, future: impl std::future::Future<Output = T>) -> T {
    BUILD_RESOLVER.scope(resolver, BOOTSTRAP.scope((), future)).await
}

pub(crate) async fn for_proxy_endpoint<T, F>(resolve: impl Fn() -> F) -> Result<T>
where F: std::future::Future<Output = Result<T>> {
    privacy::because(privacy::Cause::new("purpose", "proxy_endpoint"), for_proxy_endpoint_inner(resolve)).await
}

async fn for_proxy_endpoint_inner<T, F>(resolve: impl Fn() -> F) -> Result<T>
where F: std::future::Future<Output = Result<T>> {
    let resolver = resolver();
    let scoped = !resolver.bootstrap.is_empty()
        || resolver.follow_outbound
        || resolver.rules.iter().any(|rule| rule.outbound.as_deref().is_some_and(|policy| policy != "DIRECT"));
    if !scoped { return resolve().await; }
    let lookup = BOOTSTRAP.scope((), PROXY_ENDPOINT.scope((), resolve()));
    if !resolver.bootstrap_system_fallback || resolver.bootstrap.is_empty() || BOOTSTRAP_SERVER.try_with(|_| ()).is_ok() {
        return lookup.await;
    }
    match tokio::time::timeout(Duration::from_millis(1500), lookup).await {
        Ok(Ok(addresses)) => Ok(addresses),
        _ => BOOTSTRAP.scope((), PROXY_ENDPOINT.scope((), BOOTSTRAP_SYSTEM.scope((), resolve()))).await
            .context("configured proxy bootstrap DNS and system fallback failed"),
    }
}

fn bootstrapping() -> bool {
    BOOTSTRAP.try_with(|_| ()).is_ok()
}

/// A and AAAA records for `name` from `servers` only (a DIRECT policy's own interface DNS).
pub async fn lookup_via(name: &str, servers: &[SocketAddr]) -> Result<Vec<IpAddr>> {
    lookup_for(name, servers, privacy::Cause::new("config", "dns-follow-interface")).await
}

/// `netstate`'s web-login check: the physical network's own DNS servers, never Sluice's.
pub(crate) async fn lookup_physical(name: &str, servers: &[SocketAddr]) -> Result<Vec<IpAddr>> {
    lookup_for(name, servers, privacy::Cause::new("purpose", "network_check")).await
}

async fn lookup_for(name: &str, servers: &[SocketAddr], cause: privacy::Cause) -> Result<Vec<IpAddr>> {
    let mut ips = Vec::new();
    let types: &[u16] = if resolver().ipv6_enabled() { &[TYPE_A, TYPE_AAAA] } else { &[TYPE_A] };
    for &qtype in types {
        let (id, query) = build_query(name, qtype)?;
        if let Ok(reply) = privacy::because(cause.clone(), exchange(&query, servers)).await {
            if be16(&reply, 0) == Some(id) { ips.extend(answer_ips(&reply)); }
        }
    }
    if ips.is_empty() { bail!("{name}: no answer from the interface DNS {servers:?}"); }
    Ok(ips)
}

/// Sends a raw query to each upstream in turn (over the physical interface) until one answers.
async fn exchange(query: &[u8], upstream: &[SocketAddr]) -> Result<Vec<u8>> {
    for server in upstream {
        if let Ok(Ok(resp)) = tokio::time::timeout(UPSTREAM_TIMEOUT, udp_exchange(query, server)).await {
            return Ok(resp);
        }
    }
    bail!("no upstream DNS server answered")
}

async fn udp_exchange(query: &[u8], server: &SocketAddr) -> std::io::Result<Vec<u8>> {
    // Upstream queries carry ID zero (cache keys, DoH). Over plain UDP an unpredictable ID
    // and the question are what keep a spoofed answer from the server's address out.
    let mut wire = query.to_vec();
    let id: [u8; 2] = rand::random();
    if wire.len() >= 2 { wire[..2].copy_from_slice(&id); }
    let sock = udp_socket(server)?;
    sock.send_to(&wire, server).await?;
    privacy::sent(&privacy::Route::local(server.to_string()));
    let mut buf = vec![0u8; 4096];
    loop {
        let (n, from) = sock.recv_from(&mut buf).await?;
        // Shorter than a DNS header is noise (and would compare stale buffer bytes as the ID).
        if n >= 12 && from == *server && buf[..2] == id && same_question(&wire, &buf[..n]) {
            crate::util::note_udp_reply(server);
            buf.truncate(n);
            buf[..2].copy_from_slice(&query[..2]);
            return Ok(buf);
        }
    }
}

/// Whether `response` answers the question of `query`: one question, the same name
/// (ignoring ASCII case), type and class.
fn same_question(query: &[u8], response: &[u8]) -> bool {
    let Some(end) = question_end(query) else { return false };
    response.len() >= end && query.get(4..6) == response.get(4..6)
        && query[12..end].eq_ignore_ascii_case(&response[12..end])
}

/// `response` cut to its header and question with TC set (RFC 1035 4.2.1): what to send
/// when the full answer does not fit in one UDP datagram, so the client retries over TCP.
pub fn truncated(response: &[u8]) -> Vec<u8> {
    let end = question_end(response).unwrap_or(response.len().min(12));
    let mut out = response[..end].to_vec();
    if out.len() >= 12 {
        out[2] |= 0x02;
        out[6..12].fill(0);
    }
    out
}

/// End offset of the single question that follows the header.
fn question_end(message: &[u8]) -> Option<usize> {
    if message.len() < 12 || message[4..6] != [0, 1] { return None; }
    let mut at = 12;
    loop {
        let len = *message.get(at)? as usize;
        if len == 0 { at += 1; break; }
        if len & 0xc0 != 0 { return None; }
        at += 1 + len;
    }
    let end = at + 4;
    (end <= message.len()).then_some(end)
}

/// Answers an A query from the system resolver (for `system` when nothing else is known).
async fn getaddrinfo_exchange(query: &[u8]) -> Result<Vec<u8>> {
    let q = parse_question(query).ok_or_else(|| anyhow!("bad query"))?;
    privacy::system_call();
    let ips: Vec<IpAddr> = tokio::net::lookup_host((q.name.as_str(), 0)).await?.map(|a| a.ip()).collect();
    Ok(build_response(query, &q, &ips, STATIC_TTL))
}

/// Encrypted DNS servers the rules refused, and when: asked again only after `RULE_REFUSAL`,
/// so a refused server neither floods the request list nor delays every lookup.
static REFUSED: parking_lot::Mutex<Vec<(String, std::time::Instant, bool)>> = parking_lot::Mutex::new(Vec::new());
const RULE_REFUSAL: std::time::Duration = std::time::Duration::from_secs(30);

/// Whether the rules refused `server` within the last `RULE_REFUSAL`.
fn refused_recently(server: &str, now: std::time::Instant) -> bool {
    let mut refused = REFUSED.lock();
    refused.retain(|(_, at, _)| now.saturating_duration_since(*at) < std::time::Duration::from_secs(600));
    refused.iter().any(|(s, at, _)| s == server && now.saturating_duration_since(*at) < RULE_REFUSAL)
}

/// Notes a refusal; warns once per ten minutes per server, with what to change.
fn note_refused(server: &str, now: std::time::Instant) {
    let mut refused = REFUSED.lock();
    let warned = refused.iter().any(|(s, _, warned)| s == server && *warned);
    refused.retain(|(s, _, _)| s != server);
    refused.push((server.to_string(), now, true));
    crate::problem::set(&format!("dns-refused:{server}"), Some(crate::problem::Problem::new(crate::problem::Code::DnsServerRefused).about("dns_server", server)));
    if !warned {
        log::warn!("encrypted DNS server {server} is rejected by your rules (encrypted-dns-follow-outbound-mode is on): names it serves cannot be resolved; send it to a proxy with a rule such as IP-CIDR,{}/32,<policy>, or turn the option off",
                   server.rsplit_once(':').map_or(server, |(h, _)| h).trim_matches(['[', ']']));
    }
}

/// Whether an encrypted server's connection follows the routing rules
/// (`encrypted-dns-follow-outbound-mode`). Never while resolving a proxy's own server name:
/// the rules may send the DNS connection through that very proxy (a "境内" group set to the
/// proxy), which cannot connect before its name resolves. Once its cached address expired with
/// no session open, every proxied connection failed for minutes (and strict guards blocked).
fn follows_rules(dns_rule_outbound: bool, follow_outbound: bool, proxy_endpoint: bool) -> bool {
    !dns_rule_outbound && follow_outbound && !proxy_endpoint
}

/// Opens a TCP stream to an encrypted server: straight out of the physical interface,
/// or through the proxy rules when `encrypted-dns-follow-outbound-mode` is on.
async fn open_stream(host: &str, port: u16, follow: bool) -> Result<BoxStream> {
    let outbound = DNS_OUTBOUND.try_with(Clone::clone).unwrap_or_default();
    BOOTSTRAP
        .scope((), async {
            if let Some(outbound) = outbound.filter(|name| name != "DIRECT") {
                let router = current_router().ok_or_else(|| anyhow!("DNS outbound {outbound:?} is not ready"))?;
                let target = Target::new(host, port);
                let node = router.resolve(&outbound)?;
                let stream = router.connect(&node, &target).await?
                    .ok_or_else(|| anyhow!("DNS outbound {outbound:?} rejected the server"))?;
                privacy::routed(&target, router.is_proxy(&node), &outbound, &node);
                return Ok(stream);
            }
            if follow {
                let handle = ROUTER.read().as_ref().and_then(std::sync::Weak::upgrade);
                if let Some(handle) = handle {
                    let server = format!("{host}:{port}");
                    let now = std::time::Instant::now();
                    if refused_recently(&server, now) { bail!("encrypted DNS {server} is rejected by the rules"); }
                    let router = handle.current();
                    return match router.dispatch_with(&Target::new(host, port), &crate::rule::ConnInfo::default()).await? {
                        Some(stream) => Ok(stream),
                        None => { note_refused(&server, now); Err(anyhow!("encrypted DNS {server} is rejected by the rules")) }
                    };
                }
            }
            Ok(Box::new(crate::util::connect_tcp(host, port).await?) as BoxStream)
        })
        .await
}

async fn tls_stream(host: &str, port: u16, follow: bool, alpn: &[&[u8]]) -> Result<(BoxStream, privacy::Route)> {
    let (connector, sni) = crate::proxy::trojan::tls_client_alpn(host, None, false, alpn)?;
    let (tcp, route) = privacy::probe(&Target::new(host, port), open_stream(host, port, follow)).await;
    Ok((Box::new(connector.connect(sni, tcp?).await.with_context(|| format!("TLS with {host}:{port}"))?), route))
}

/// RFC 8484: POST the message (with id 0) as application/dns-message over h2.
async fn doh_exchange(up: &Upstream, host: &str, port: u16, path: &str, msg: &[u8], follow: bool) -> Result<Vec<u8>> {
    let mut slot = up.h2.lock().await;
    let (mut send, route, witness) = match slot.take() {
        Some((s, route, witness)) => match s.ready().await {
            Ok(s) => (s, route, witness),
            Err(_) => doh_connect(host, port, follow).await?,
        },
        None => doh_connect(host, port, follow).await?,
    };
    *slot = Some((send.clone(), route.clone(), witness.clone()));
    drop(slot);
    let authority = Target::new(host, port).to_string();
    let req = http::Request::builder()
        .method("POST")
        .uri(format!("https://{authority}{path}"))
        .header("content-type", "application/dns-message")
        .header("accept", "application/dns-message")
        .header("content-length", msg.len())
        .body(())?;
    let (resp, mut body) = send.send_request(req, false)?;
    let stream_id = body.stream_id().as_u32();
    witness.lock().register(stream_id, route, msg.len());
    if let Err(error) = body.send_data(Bytes::copy_from_slice(msg), true) {
        witness.lock().cancel(stream_id);
        return Err(error.into());
    }
    let resp = resp.await?;
    if resp.status() != http::StatusCode::OK {
        bail!("DoH {host}: HTTP {}", resp.status());
    }
    // A DNS message is at most 65535 bytes; a server streaming more is refused before it
    // can grow this buffer (and the cache) without bound.
    const MAX_MESSAGE: usize = 65535;
    if resp.headers().get(http::header::CONTENT_LENGTH).and_then(|v| v.to_str().ok()?.parse::<u64>().ok()).is_some_and(|n| n > MAX_MESSAGE as u64) {
        bail!("DoH {host}: answer larger than a DNS message");
    }
    let mut stream = resp.into_body();
    let mut out = Vec::new();
    while let Some(chunk) = stream.data().await {
        let chunk = chunk?;
        stream.flow_control().release_capacity(chunk.len())?;
        if out.len() + chunk.len() > MAX_MESSAGE { bail!("DoH {host}: answer larger than a DNS message"); }
        out.extend_from_slice(&chunk);
    }
    Ok(out)
}

async fn doh_connect(host: &str, port: u16, follow: bool) -> Result<H2Session> {
    let (tls, route) = tls_stream(host, port, follow, &[b"h2"]).await?;
    let witness = Arc::new(Mutex::new(privacy::H2Witness::new()));
    let io = privacy::H2Writer { io: tls, witness: witness.clone() };
    let (send, conn) = h2::client::handshake(io).await?;
    tokio::spawn(async move {
        if let Err(e) = conn.await {
            debug!("DoH connection closed: {e}");
        }
    });
    Ok((send.ready().await?, route, witness))
}

/// RFC 7858: two-byte length prefix on a TLS stream.
/// A TLS handshake per query made every lookup a round trip slower and, with
/// `encrypted-dns-follow-outbound-mode`, filled the request list with Sluice's own
/// connections. Idle connections are reused; one that fails is dropped, never retried.
async fn dot_exchange(up: &Upstream, host: &str, port: u16, msg: &[u8], follow: bool) -> Result<Vec<u8>> {
    while let Some((mut stream, route)) = up.idle_dot() {
        if let Ok(Ok(reply)) = tokio::time::timeout(DOT_REUSE_TIMEOUT, framed_exchange(&mut stream, msg, &route)).await {
            up.keep_dot(stream, route);
            return Ok(reply);
        }
    }
    let (mut stream, route) = tls_stream(host, port, follow, &[]).await?;
    let reply = framed_exchange(&mut stream, msg, &route).await?;
    up.keep_dot(stream, route);
    Ok(reply)
}

async fn framed_exchange(s: &mut BoxStream, msg: &[u8], route: &privacy::Route) -> Result<Vec<u8>> {
    let mut framed = (msg.len() as u16).to_be_bytes().to_vec();
    framed.extend_from_slice(msg);
    s.write_all(&framed).await?;
    privacy::sent(route);
    s.flush().await?;
    let len = s.read_u16().await? as usize;
    let mut out = vec![0u8; len];
    s.read_exact(&mut out).await?;
    Ok(out)
}

/// RFC 9250: one bidirectional stream per query, length-prefixed, id 0.
/// `encrypted-dns-follow-outbound-mode` for DoQ. Its QUIC connection is made from this Mac,
/// so it may only go where the rules send the server DIRECT; a server the rules reject or send
/// through a proxy is refused rather than silently reached directly.
async fn doq_route_allows(host: &str, port: u16) -> Result<()> {
    let Some(handle) = ROUTER.read().as_ref().and_then(std::sync::Weak::upgrade) else { return Ok(()) };
    let server = format!("{host}:{port}");
    let now = std::time::Instant::now();
    if refused_recently(&server, now) { bail!("encrypted DNS {server} is rejected by the rules"); }
    let router = handle.current();
    let decision = BOOTSTRAP.scope((), router.decide(&Target::new(host, port))).await?;
    match decision.outbound.as_str() {
        "DIRECT" => Ok(()),
        "REJECT" => { note_refused(&server, now); bail!("encrypted DNS {server} is rejected by the rules") }
        other => bail!("DoQ server {server} is routed to {other:?}; DoQ cannot go through a proxy, use DoH or DoT"),
    }
}

async fn doq_exchange(host: &str, port: u16, msg: &[u8]) -> Result<Vec<u8>> {
    let addr = BOOTSTRAP
        .scope((), crate::util::resolve(host, port))
        .await?
        .into_iter()
        .next()
        .ok_or_else(|| anyhow!("{host}: no address"))?;
    let tls = crate::proxy::trojan::quic_tls_config(false, b"doq")?;
    let config = quinn::ClientConfig::new(Arc::new(quinn::crypto::rustls::QuicClientConfig::try_from(tls)?));
    let endpoint =
        quinn::Endpoint::new(quinn::EndpointConfig::default(), None, udp_socket_std(&addr)?, Arc::new(quinn::TokioRuntime))?;
    let conn = endpoint.connect_with(config, addr, host)?.await.context("QUIC handshake")?;
    crate::util::note_udp_reply(&conn.remote_address());
    let (mut tx, mut rx) = conn.open_bi().await?;
    let mut framed = (msg.len() as u16).to_be_bytes().to_vec();
    framed.extend_from_slice(msg);
    tx.write_all(&framed).await?;
    privacy::sent(&privacy::Route::local(format!("quic://{host}:{port}")));
    tx.finish()?;
    let resp = rx.read_to_end(65537).await?;
    conn.close(0u32.into(), b"");
    if resp.len() < 2 {
        bail!("DoQ {host}: short answer");
    }
    Ok(resp[2..].to_vec())
}

#[cfg(test)]
tokio::task_local! {
    /// Accept a loopback test server's self-signed certificate.
    static DOH3_TEST_INSECURE: ();
}

/// RFC 8484 over HTTP/3: like DoH, from this Mac over QUIC (so, like DoQ, it cannot go
/// through a proxy). One connection per query, as for DoQ.
async fn doh3_exchange(host: &str, port: u16, path: &str, msg: &[u8]) -> Result<Vec<u8>> {
    use bytes::Buf;
    const MAX_MESSAGE: usize = 65535;
    let addr = BOOTSTRAP
        .scope((), crate::util::resolve(host, port))
        .await?
        .into_iter()
        .next()
        .ok_or_else(|| anyhow!("{host}: no address"))?;
    #[cfg(test)]
    let insecure = DOH3_TEST_INSECURE.try_with(|_| ()).is_ok();
    #[cfg(not(test))]
    let insecure = false;
    let tls = crate::proxy::trojan::quic_tls_config(insecure, b"h3")?;
    let config = quinn::ClientConfig::new(Arc::new(quinn::crypto::rustls::QuicClientConfig::try_from(tls)?));
    let endpoint =
        quinn::Endpoint::new(quinn::EndpointConfig::default(), None, udp_socket_std(&addr)?, Arc::new(quinn::TokioRuntime))?;
    let conn = endpoint.connect_with(config, addr, host)?.await.context("QUIC handshake")?;
    crate::util::note_udp_reply(&conn.remote_address());
    let (mut driver, mut sender) = h3::client::new(h3_quinn::Connection::new(conn.clone())).await?;
    let driver = tokio::spawn(async move { let _ = driver.wait_idle().await; });
    let result = async {
        let request = http::Request::builder()
            .method("POST")
            .uri(format!("https://{}{path}", Target::new(host, port)))
            .header("content-type", "application/dns-message")
            .header("accept", "application/dns-message")
            .body(())?;
        let mut stream = sender.send_request(request).await?;
        stream.send_data(Bytes::copy_from_slice(msg)).await?;
        privacy::sent(&privacy::Route::local(format!("h3://{host}:{port}{path}")));
        stream.finish().await?;
        let response = stream.recv_response().await?;
        if response.status() != http::StatusCode::OK { bail!("DoH3 {host}: HTTP {}", response.status()); }
        let mut out = Vec::new();
        while let Some(mut chunk) = stream.recv_data().await? {
            if out.len() + chunk.remaining() > MAX_MESSAGE { bail!("DoH3 {host}: answer larger than a DNS message"); }
            while chunk.has_remaining() {
                let part = chunk.chunk();
                out.extend_from_slice(part);
                let n = part.len();
                chunk.advance(n);
            }
        }
        Ok(out)
    }.await;
    conn.close(0u32.into(), b"");
    driver.abort();
    result
}

// ---------------------------------------------------------------- [Host]

#[derive(Debug, Clone, PartialEq)]
pub enum HostValue {
    Script(String),
    /// Answered locally with these addresses.
    Static(Vec<IpAddr>),
    /// Asked of these servers instead of the default ones.
    Server(Vec<Server>),
}

/// The `[Host]` section: exact names win over wildcard patterns, which apply in order.
#[derive(Debug, Default)]
pub struct Hosts {
    exact: HashMap<String, HostValue>,
    patterns: Vec<(String, HostValue)>,
}

/// Glob match with `*` (any run of characters) and `?` (one character).
fn glob(pat: &[u8], s: &[u8]) -> bool {
    // Only the latest star needs retrying: extending an earlier star cannot help
    // after a later star has already matched. No recursion or exponential branches.
    let (mut p, mut i) = (0, 0);
    let mut star = None;
    let mut retry = 0;
    while i < s.len() {
        if pat.get(p) == Some(&b'*') {
            // Adjacent stars have the same meaning as a single star.
            while pat.get(p) == Some(&b'*') { p += 1; }
            star = Some(p);
            retry = i;
        } else if pat.get(p).is_some_and(|c| *c == b'?' || *c == s[i]) {
            p += 1;
            i += 1;
        } else if let Some(next) = star {
            retry += 1;
            i = retry;
            p = next;
        } else {
            return false;
        }
    }
    while pat.get(p) == Some(&b'*') { p += 1; }
    p == pat.len()
}

impl Hosts {
    pub fn parse(entries: &[(String, String)]) -> Result<Self> {
        let mut hosts = Hosts::default();
        for (name, value) in entries {
            let name = name.trim().trim_end_matches('.').to_ascii_lowercase();
            let value = value.trim();
            let v = if let Some(script) = value.strip_prefix("script:") {
                anyhow::ensure!(!script.is_empty(), "DNS script name is empty"); HostValue::Script(script.into())
            } else if let Some(servers) = value.strip_prefix("server:") {
                HostValue::Server(servers.split(',').map(Server::parse).collect::<Result<_>>()?)
            } else {
                let ips = value
                    .split(',')
                    .map(|ip| ip.trim().parse::<IpAddr>())
                    .collect::<Result<Vec<_>, _>>()
                    .map_err(|_| anyhow!("[Host] {name}: expected IP addresses or server:<dns>, got {value:?}"))?;
                HostValue::Static(ips)
            };
            if name.contains(['*', '?']) {
                hosts.patterns.push((name, v));
            } else {
                // The first definition wins, as for patterns: modules are put in front of the
                // profile's own lines so that the module listed first takes precedence.
                hosts.exact.entry(name).or_insert(v);
            }
        }
        Ok(hosts)
    }

    pub fn lookup(&self, name: &str) -> Option<&HostValue> {
        let name = name.trim_end_matches('.');
        self.exact.get(name).or_else(|| self.patterns.iter().find(|(p, _)| glob(p.as_bytes(), name.as_bytes())).map(|(_, v)| v))
    }

    pub fn is_empty(&self) -> bool {
        self.exact.is_empty() && self.patterns.is_empty()
    }
}

// ---------------------------------------------------------------- cache

struct CacheEntry {
    resp: Vec<u8>,
    stored: Instant,
    ttl: u32,
}

#[derive(Default)]
pub struct Cache {
    map: HashMap<(String, u16), CacheEntry>,
    /// Advanced by every flush. A query records it before asking upstream and stores its
    /// answer only if it is unchanged, so a request made for the previous profile or network
    /// cannot put an old answer back after the flush.
    generation: u64,
}

/// One cached answer, as listed by the API.
pub struct CachedAnswer {
    pub name: String,
    pub qtype: String,
    pub ttl_left: u32,
    pub ips: Vec<IpAddr>,
}

impl Cache {
    /// A copy of the cached response with `id` and aged TTLs, if it hasn't expired.
    fn get(&mut self, name: &str, qtype: u16, id: u16, now: Instant) -> Option<Vec<u8>> {
        let key = (name.to_string(), qtype);
        let e = self.map.get(&key)?;
        let elapsed = now.saturating_duration_since(e.stored).as_secs() as u32;
        if elapsed >= e.ttl {
            self.map.remove(&key);
            return None;
        }
        let mut resp = e.resp.clone();
        resp[..2].copy_from_slice(&id.to_be_bytes());
        age_ttls(&mut resp, elapsed);
        Some(resp)
    }

    fn put(&mut self, name: &str, qtype: u16, resp: &[u8], now: Instant) {
        let Some(ttl) = cache_ttl(resp) else { return };
        if self.map.len() >= MAX_CACHE {
            self.map.retain(|_, e| now.saturating_duration_since(e.stored).as_secs() < e.ttl as u64);
            if self.map.len() >= MAX_CACHE {
                self.map.clear();
            }
        }
        self.map.insert((name.to_string(), qtype), CacheEntry { resp: resp.to_vec(), stored: now, ttl });
    }

    pub fn flush(&mut self) -> usize {
        let n = self.map.len();
        self.map.clear();
        self.generation = self.generation.wrapping_add(1);
        n
    }

    pub fn list(&self, now: Instant) -> Vec<CachedAnswer> {
        let mut out: Vec<CachedAnswer> = self
            .map
            .iter()
            .filter_map(|((name, qtype), e)| {
                let elapsed = now.saturating_duration_since(e.stored).as_secs() as u32;
                (elapsed < e.ttl).then(|| CachedAnswer {
                    name: name.clone(),
                    qtype: type_name(*qtype),
                    ttl_left: e.ttl - elapsed,
                    ips: answer_ips(&e.resp),
                })
            })
            .collect();
        out.sort_by(|a, b| (&a.name, &a.qtype).cmp(&(&b.name, &b.qtype)));
        out
    }
}

static CACHE: Mutex<Option<Cache>> = Mutex::new(None);

fn with_cache<T>(f: impl FnOnce(&mut Cache) -> T) -> T {
    f(CACHE.lock().get_or_insert_with(Cache::default))
}

pub fn flush_cache() -> usize {
    with_cache(Cache::flush)
}

pub fn cached_answers() -> Vec<CachedAnswer> {
    with_cache(|c| c.list(Instant::now()))
}

// ---------------------------------------------------------------- resolver

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RuleConfig {
    #[serde(rename = "match")]
    pub matcher: String,
    pub servers: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub outbound: Option<String>,
}

/// Clash's response-based primary/fallback selection, separate from DNS policy rules.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FallbackConfig {
    pub servers: Vec<String>,
    #[serde(default = "fallback_geoip_default")]
    pub geoip: bool,
    #[serde(default = "fallback_country_default")]
    pub geoip_code: String,
    #[serde(default)]
    pub ipcidr: Vec<String>,
    #[serde(default)]
    pub domains: Vec<String>,
    #[serde(default)]
    pub geosite: Vec<String>,
}

fn fallback_geoip_default() -> bool { true }
fn fallback_country_default() -> String { "CN".into() }

/// Validate imported fields before remote databases have been materialized locally.
pub fn validate_fallback_config(config: &FallbackConfig) -> Result<()> {
    if config.servers.is_empty() { bail!("DNS fallback requires at least one server"); }
    for server in &config.servers { Server::parse(server)?; }
    if config.geoip_code.len() != 2 || !config.geoip_code.bytes().all(|b| b.is_ascii_alphabetic()) {
        bail!("DNS fallback geoip_code requires a two-letter country code");
    }
    for cidr in &config.ipcidr { crate::rule::Cidr::parse(cidr)?; }
    for domain in &config.domains { clash_domain_rule(domain)?; }
    for tag in &config.geosite { crate::geosite::normalize_tag(tag)?; }
    Ok(())
}

struct Fallback {
    servers: Vec<Arc<Upstream>>,
    country: String,
    geoip: Option<maxminddb::Reader<Vec<u8>>>,
    blocked: Vec<crate::rule::Cidr>,
    domains: Vec<crate::rule::Matcher>,
}

/// DomainTrie patterns: `*` spans one label; `.` spans subdomains; `+.` includes the apex.
pub(crate) fn clash_domain_rule(pattern: &str) -> Result<String> {
    if pattern.is_empty() || pattern.ends_with('.') || pattern.contains([',', '\r', '\n'])
        || pattern.chars().any(char::is_whitespace) {
        bail!("invalid Clash DNS domain pattern {pattern:?}");
    }
    let pattern = pattern.to_ascii_lowercase();
    let (prefix, rest) = if let Some(rest) = pattern.strip_prefix("+.") {
        ("(?:[^.]+\\.)*", rest)
    } else if let Some(rest) = pattern.strip_prefix('.') {
        ("(?:[^.]+\\.)+", rest)
    } else { ("", pattern.as_str()) };
    let mut labels = Vec::new();
    for label in rest.split('.') {
        if label.is_empty() || label.contains('+') || (label.contains('*') && label != "*") {
            bail!("invalid Clash DNS wildcard {pattern:?}");
        }
        labels.push(if label == "*" { "[^.]+".into() } else { regex::escape(label) });
    }
    if prefix.is_empty() && !rest.contains('*') { return Ok(format!("DOMAIN,{rest}")); }
    Ok(format!("DOMAIN-REGEX,^{prefix}{}$", labels.join("\\.")))
}

impl Fallback {
    fn new(config: &FallbackConfig, cfg: &Config) -> Result<Self> {
        validate_fallback_config(config)?;
        let country = config.geoip_code.to_ascii_uppercase();
        if country.len() != 2 || !country.bytes().all(|b| b.is_ascii_alphabetic()) {
            bail!("DNS fallback geoip_code requires a two-letter country code");
        }
        let geoip = if config.geoip {
            let path = cfg.general.geoip_db.as_deref().unwrap_or("builtin:cn");
            if path == "builtin:cn" {
                if country != "CN" { bail!("DNS fallback geoip_code {country} requires a full geoip-db"); }
                Some(maxminddb::Reader::from_source(include_bytes!("../resources/geoip-cn.mmdb").to_vec())?)
            } else {
                Some(maxminddb::Reader::open_readfile(path).with_context(|| format!("DNS fallback geoip-db {path}"))?)
            }
        } else { None };
        let mut rules = config.domains.iter().map(|domain| {
            crate::rule::Rule::parse(&format!("{},DIRECT", clash_domain_rule(domain)?))
        }).collect::<Result<Vec<_>>>()?;
        for tag in &config.geosite {
            rules.push(crate::rule::Rule::parse(&format!("GEOSITE,{},DIRECT", crate::geosite::normalize_tag(tag)?))?);
        }
        let domains = crate::geosite::configure_rules(&rules, cfg.general.geosite_db.as_deref())
            .into_iter().map(|rule| rule.matcher).collect();
        Ok(Self {
            servers: config.servers.iter().map(|server| Server::parse(server).map(Upstream::new)).collect::<Result<_>>()?,
            blocked: config.ipcidr.iter().map(|cidr| crate::rule::Cidr::parse(cidr)).collect::<Result<_>>()?,
            country, geoip, domains,
        })
    }

    fn only_fallback(&self, name: &str) -> Result<bool> {
        for rule in &self.domains {
            match domain_rule_matches(rule, name) {
                Some(true) => return Ok(true),
                Some(false) => {},
                None => bail!("DNS fallback domain database is not loaded"),
            }
        }
        Ok(false)
    }

    fn accepts(&self, response: &[u8]) -> bool {
        if response.get(3).is_none_or(|flags| flags & 0x0f != 0) { return false; }
        let ips = answer_ips(response);
        !ips.is_empty() && ips.into_iter().all(|ip| {
            !self.blocked.iter().any(|cidr| cidr.contains(ip)) && self.geoip.as_ref().is_none_or(|reader| {
                reader.lookup(ip).ok().and_then(|found| found.decode::<maxminddb::geoip2::Country>().ok().flatten())
                    .and_then(|result| result.country.iso_code) == Some(self.country.as_str())
            })
        })
    }
}

/// Poll both groups concurrently, but a fast fallback never outraces a valid primary.
async fn select_fallback(
    filter: &Fallback,
    only_fallback: bool,
    primary: impl std::future::Future<Output = Result<Vec<u8>>>,
    fallback: impl std::future::Future<Output = Result<Vec<u8>>>,
) -> Result<Vec<u8>> {
    if only_fallback { return fallback.await; }
    tokio::pin!(primary, fallback);
    let (answer, backup) = tokio::select! {
        result = &mut primary => (result, None),
        result = &mut fallback => (primary.await, Some(result)),
    };
    if answer.as_ref().is_ok_and(|answer| filter.accepts(answer)) { return answer; }
    match backup { Some(answer) => answer, None => fallback.await }
}

struct DnsRule {
    matcher: crate::rule::Matcher,
    servers: Vec<Arc<Upstream>>,
    outbound: Option<String>,
}

fn is_dns_matcher(rule: &crate::rule::Matcher) -> bool {
    use crate::rule::Matcher;
    match rule {
        Matcher::Final | Matcher::Domain(_) | Matcher::DomainSuffix(_) | Matcher::DomainKeyword(_)
        | Matcher::DomainRegex(_) | Matcher::DomainWildcard { .. } | Matcher::GeoSite { .. } => true,
        Matcher::RuleSet { set, .. } => matches!(set.kind, crate::ruleset::SetKind::Domains | crate::ruleset::SetKind::SingBoxBinary | crate::ruleset::SetKind::MihomoBinary),
        Matcher::And(rules) | Matcher::Or(rules) => rules.iter().all(is_dns_matcher),
        Matcher::Not(rule) => is_dns_matcher(rule),
        _ => false,
    }
}

fn domain_rule_matches(rule: &crate::rule::Matcher, name: &str) -> Option<bool> {
    use crate::rule::Matcher;
    match rule {
        Matcher::Final => Some(true),
        Matcher::GeoSite { tag, set } => {
            let data = set.data.read();
            data.geosite_loaded.then(|| data.match_domain(name) != tag.starts_with('!'))
        }
        Matcher::RuleSet { set, .. } => {
            let data = set.data.read();
            data.loaded.then(|| data.match_domain(name))
        }
        Matcher::And(rules) => rules.iter().try_fold(true, |matched, rule| Some(matched && domain_rule_matches(rule, name)?)),
        Matcher::Or(rules) => rules.iter().try_fold(false, |matched, rule| Some(matched || domain_rule_matches(rule, name)?)),
        Matcher::Not(rule) => domain_rule_matches(rule, name).map(|matched| !matched),
        _ => Some(rule.match_domain(name)),
    }
}

fn script_allowed(proxy_endpoint: bool) -> bool { !bootstrapping() && !proxy_endpoint && !crate::script::internal() }

pub struct Resolver {
    privacy: Arc<Mutex<privacy::Evidence>>,
    scripts: RwLock<std::sync::Weak<crate::script::ScriptHost>>,
    ipv6: bool,
    dns_ipv6: bool,
    always_real_ip: Vec<String>,
    /// `dns-server`: plain servers, also used to look up encrypted servers' names.
    plain: Vec<Arc<Upstream>>,
    bootstrap: Vec<Arc<Upstream>>,
    bootstrap_system_fallback: bool,
    proxy_endpoint_cache: Mutex<Cache>,
    rules: Vec<DnsRule>,
    fallback: Option<Fallback>,
    /// `encrypted-dns-server`: used instead of `plain` when set.
    encrypted: Vec<Arc<Upstream>>,
    hosts: Hosts,
    /// `[Host]` servers, keyed by their text, so their connections are reused.
    per_domain: HashMap<String, Arc<Upstream>>,
    follow_outbound: bool,
    /// `hijack-dns`: (address or any, port).
    hijack: Vec<(Option<IpAddr>, u16)>,
    /// `[Network DNS]`, in order; the first entry matching the current network replaces
    /// `dns-server` / `encrypted-dns-server`.
    networks: Vec<NetworkDns>,
    /// Index into `networks` of the entry for the current network.
    network: RwLock<Option<usize>>,
}

struct NetworkDns {
    condition: String,
    plain: Vec<Arc<Upstream>>,
    encrypted: Vec<Arc<Upstream>>,
}

fn parse_hijack(s: &str) -> Result<(Option<IpAddr>, u16)> {
    let (h, port) = host_port(s.trim(), 53)?;
    if h == "*" {
        return Ok((None, port));
    }
    Ok((Some(h.parse().with_context(|| format!("bad hijack-dns entry {s:?}"))?), port))
}

impl Resolver {
    pub fn new(cfg: &Config) -> Result<Self> {
        let g = &cfg.general;
        let servers = |list: &[String]| -> Result<Vec<Arc<Upstream>>> {
            list.iter().map(|s| Server::parse(s).map(Upstream::new).with_context(|| format!("bad DNS server {s:?}"))).collect()
        };
        let plain = servers(&g.dns_server)?;
        let encrypted = servers(&g.encrypted_dns_server)?;
        if let Some(u) = encrypted.iter().find(|u| !u.server.is_encrypted()) {
            bail!("encrypted-dns-server {} is not https://, tls:// or quic://", u.server);
        }
        let mut networks = Vec::new();
        for (condition, list) in &cfg.network_dns {
            let list: Vec<String> = list.split(',').map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect();
            let (encrypted, plain): (Vec<_>, Vec<_>) = servers(&list).with_context(|| format!("[Network DNS] {condition}"))?
                .into_iter().partition(|u| u.server.is_encrypted());
            networks.push(NetworkDns { condition: condition.clone(), plain, encrypted });
        }
        let mut rules = Vec::new();
        for config in &cfg.dns_rules {
            if config.servers.is_empty() { bail!("DNS rule requires a server"); }
            let parsed = crate::rule::Rule::parse(&format!("{},DIRECT", config.matcher))?;
            let matcher = crate::geosite::configure_rules(&[parsed], g.geosite_db.as_deref()).remove(0).matcher;
            if !is_dns_matcher(&matcher) { bail!("[DNS Rule] requires a domain condition or FINAL"); }
            let servers = servers(&config.servers)?;
            if config.outbound.as_deref().is_some_and(|outbound| outbound != "DIRECT")
                && servers.iter().any(|up| !matches!(up.server, Server::Https { .. } | Server::Tls { .. })) {
                bail!("DNS rules with an explicit proxy require DoH or DoT");
            }
            rules.push(DnsRule { matcher, servers, outbound: config.outbound.clone() });
        }
        let bootstrap = servers(&g.dns_bootstrap)?;
        let hosts = Hosts::parse(&cfg.hosts)?;
        let mut per_domain = HashMap::new();
        for v in hosts.exact.values().chain(hosts.patterns.iter().map(|(_, v)| v)) {
            if let HostValue::Server(list) = v {
                for s in list {
                    per_domain.entry(s.to_string()).or_insert_with(|| Upstream::new(s.clone()));
                }
            }
        }
        Ok(Resolver {
            privacy: Default::default(),
            scripts: RwLock::new(std::sync::Weak::new()),
            ipv6: g.ipv6.unwrap_or(true),
            dns_ipv6: g.dns_ipv6.or(g.ipv6).unwrap_or(true),
            always_real_ip: g.always_real_ip.iter().map(|s| s.trim_end_matches('.').to_ascii_lowercase()).collect(),
            plain,
            bootstrap,
            bootstrap_system_fallback: g.dns_bootstrap_system_fallback,
            proxy_endpoint_cache: Mutex::new(Cache::default()),
            rules,
            fallback: cfg.dns_fallback.as_ref().map(|config| Fallback::new(config, cfg)).transpose()?,
            encrypted,
            hosts,
            per_domain,
            follow_outbound: g.encrypted_dns_follow_outbound_mode,
            hijack: g.hijack_dns.iter().map(|s| parse_hijack(s)).collect::<Result<_>>()?,
            networks,
            network: RwLock::new(None),
        })
    }

    pub(crate) fn rule_sets(&self) -> Vec<Arc<crate::ruleset::RuleSet>> {
        let mut sets = Vec::new();
        for rule in &self.rules { rule.matcher.collect_rule_sets(&mut sets); }
        if let Some(fallback) = &self.fallback {
            for rule in &fallback.domains { rule.collect_rule_sets(&mut sets); }
        }
        sets
    }

    /// Whether `[Network DNS]` is configured, so the network needs watching.
    pub fn follows_network(&self) -> bool { !self.networks.is_empty() }

    /// Picks the `[Network DNS]` entry for `env`. Returns true when that changed.
    pub fn apply_network(&self, env: &crate::policy::NetworkEnvironment) -> bool {
        let next = self.networks.iter().position(|n| env.matches(&n.condition));
        let mut current = self.network.write();
        if *current == next { return false; }
        *current = next;
        self.proxy_endpoint_cache.lock().flush();
        true
    }

    /// The `[Network DNS]` condition in effect, if any.
    pub fn network_condition(&self) -> Option<String> {
        (*self.network.read()).map(|i| self.networks[i].condition.clone())
    }

    fn always_real_pattern(&self, name: &str) -> Option<&str> {
        let name = name.trim_end_matches('.').to_ascii_lowercase();
        self.always_real_ip.iter().find(|pat| glob(pat.as_bytes(), name.as_bytes())).map(String::as_str)
    }

    fn empty() -> Self {
        Resolver {
            privacy: Default::default(),
            scripts: RwLock::new(std::sync::Weak::new()),
            ipv6: true,
            dns_ipv6: true,
            always_real_ip: Vec::new(),
            plain: Vec::new(),
            bootstrap: Vec::new(),
            bootstrap_system_fallback: false,
            proxy_endpoint_cache: Mutex::new(Cache::default()),
            rules: Vec::new(),
            fallback: None,
            encrypted: Vec::new(),
            hosts: Hosts::default(),
            per_domain: HashMap::new(),
            follow_outbound: false,
            hijack: Vec::new(),
            networks: Vec::new(),
            network: RwLock::new(None),
        }
    }

    /// Whether anything is configured beyond the system resolver.
    fn is_configured(&self) -> bool {
        self.fallback.is_some() || !self.dns_ipv6 || !self.ipv6 || !self.rules.is_empty() || !self.bootstrap.is_empty() || !self.plain.is_empty() || !self.encrypted.is_empty() || !self.hosts.is_empty() || !self.networks.is_empty()
    }

    /// The servers for a query about `name`, and whether they came from `[Host]`.
    fn upstreams_for(&self, name: &str) -> Vec<Arc<Upstream>> {
        let boot = bootstrapping();
        if boot && BOOTSTRAP_SYSTEM.try_with(|_| ()).is_ok() {
            return vec![Upstream::new(Server::System)];
        }
        if boot && !self.bootstrap.is_empty() && BOOTSTRAP_SERVER.try_with(|_| ()).is_err() {
            return self.bootstrap.clone();
        }

        if let Some(HostValue::Server(list)) = (!boot).then(|| self.hosts.lookup(name)).flatten() {
            return list.iter().filter_map(|s| self.per_domain.get(&s.to_string()).cloned()).collect();
        }
        if let Some(network) = (*self.network.read()).map(|i| &self.networks[i]) {
            if !network.encrypted.is_empty() && !boot {
                return network.encrypted.clone();
            }
            if !network.plain.is_empty() {
                return network.plain.clone();
            }
        }
        if !self.encrypted.is_empty() && !boot {
            return self.encrypted.clone();
        }
        if !self.plain.is_empty() {
            return self.plain.clone();
        }
        vec![Upstream::new(Server::System)]
    }

    fn privacy_source(&self, name: &str) -> privacy::Cause {
        use privacy::Cause;
        if bootstrapping() {
            if BOOTSTRAP_SYSTEM.try_with(|_| ()).is_ok() { return Cause::new("config", "dns-bootstrap-system-fallback"); }
            if !self.bootstrap.is_empty() && BOOTSTRAP_SERVER.try_with(|_| ()).is_err() { return Cause::new("config", "dns-bootstrap-server"); }
            if let Some(index) = *self.network.read() {
                if !self.networks[index].plain.is_empty() { return Cause::new("network_dns", &self.networks[index].condition); }
            }
            return Cause::new("config", "dns-server");
        }
        if self.hosts.exact.contains_key(name) { return Cause::new("host", name); }
        if let Some((pattern,_)) = self.hosts.patterns.iter().find(|(p,_)| glob(p.as_bytes(),name.as_bytes())) {
            return Cause::new("host", pattern);
        }
        if let Some(condition) = self.network_condition() { return Cause::new("network_dns", condition); }
        Cause::new("config", if self.encrypted.is_empty() { "dns-server" } else { "encrypted-dns-server" })
    }

    /// Answers a raw DNS query: `[Host]` static entries, then the cache, then all
    /// upstreams at once (the first good answer wins).
    pub(crate) fn script_servers(&self) -> Vec<String> { self.plain.iter().chain(&self.encrypted).map(|s| s.server.to_string()).collect() }

    pub(crate) fn set_scripts(&self, host: &Arc<crate::script::ScriptHost>) { *self.scripts.write() = Arc::downgrade(host); }

    pub(crate) fn record_remote_dns(&self) { self.privacy.lock().remote_query(); }

    pub fn privacy_json(&self) -> serde_json::Value { self.privacy.lock().json() }

    pub async fn query(&self, query: &[u8]) -> Result<Vec<u8>> {
        privacy::with_evidence(self.privacy.clone(), self.query_inner(query)).await
    }

    async fn query_inner(&self, query: &[u8]) -> Result<Vec<u8>> {
        let q = parse_question(query).ok_or_else(|| anyhow!("malformed DNS query"))?;
        if q.qtype == TYPE_AAAA && !self.dns_ipv6 { return Ok(build_response(query, &q, &[], NEGATIVE_TTL)); }
        if let Some(HostValue::Static(ips)) = self.hosts.lookup(&q.name) {
            return Ok(build_response(query, &q, ips, STATIC_TTL));
        }
        let proxy_endpoint = PROXY_ENDPOINT.try_with(|_| ()).is_ok();
        let generation = with_cache(|c| c.generation);
        let store = |response: &[u8]| with_cache(|cache| if cache.generation == generation { cache.put(&q.name, q.qtype, response, Instant::now()); });
        let cached = if proxy_endpoint {
            self.proxy_endpoint_cache.lock().get(&q.name, q.qtype, q.id, Instant::now())
        } else if !bootstrapping() {
            with_cache(|c| c.get(&q.name, q.qtype, q.id, Instant::now()))
        } else { None };
        if let Some(resp) = cached {
            return Ok(resp);
        }
        let mut script_servers = None;
        if script_allowed(proxy_endpoint) {
            if let Some(HostValue::Script(name)) = self.hosts.lookup(&q.name) {
                let host = self.scripts.read().upgrade();
                if let Some(host) = host {
                    let output = host.run_named(name,"dns",serde_json::json!({"$domain":q.name})).await;
                    match crate::script::dns::answer(&output.value) {
                        Ok(crate::script::dns::Answer::Addresses(ips,ttl)) => {
                            let response = build_response(query,&q,&ips,ttl.unwrap_or(0));
                            if ttl.is_some_and(|ttl| ttl>0) { store(&response); }
                            return Ok(response);
                        }
                        Ok(crate::script::dns::Answer::Servers(servers)) => script_servers=Some(servers.into_iter().map(Upstream::new).collect()),
                        Ok(crate::script::dns::Answer::Fallback) => {},
                        Err(e) => log::warn!("DNS script {name}: {e}"),
                    }
                }
            }
        }
        if let Some(ups) = script_servers {
            let mut wire=query.to_vec();wire[..2].copy_from_slice(&[0,0]);
            let mut response=crate::script::INTERNAL.scope((),self.query_upstreams(&q,ups,wire.into(),None,false, self.privacy_source(&q.name))).await?;
            response[..2].copy_from_slice(&q.id.to_be_bytes());
            store(&response);
            return Ok(response);
        }
        let selected = (!bootstrapping() && !matches!(self.hosts.lookup(&q.name), Some(HostValue::Server(_))))
            .then(|| self.rules.iter().find(|rule| domain_rule_matches(&rule.matcher, &q.name) == Some(true))).flatten();
        let ups = selected.map(|rule| rule.servers.clone()).unwrap_or_else(|| self.upstreams_for(&q.name));
        let outbound = selected.and_then(|rule| rule.outbound.clone());
        let mut wire = query.to_vec();
        wire[..2].copy_from_slice(&[0, 0]);
        let wire: Arc<[u8]> = wire.into();
        let primary = self.query_upstreams(&q, ups, wire.clone(), outbound.clone(), proxy_endpoint, selected.map_or_else(|| self.privacy_source(&q.name), |r| privacy::Cause::new("dns_rule", r.matcher.to_string())));
        let filter = self.fallback_for(&q, selected);
        let mut response = if let Some(filter) = filter {
            select_fallback(filter, filter.only_fallback(&q.name)?, primary,
                self.query_upstreams(&q, filter.servers.clone(), wire, outbound, proxy_endpoint, privacy::Cause::new("config", "DNS Fallback"))).await?
        } else { primary.await? };
        response[..2].copy_from_slice(&q.id.to_be_bytes());
        if proxy_endpoint {
            if !answer_ips(&response).is_empty() {
                self.proxy_endpoint_cache.lock().put(&q.name, q.qtype, &response, Instant::now());
            }
        } else if !bootstrapping() {
            store(&response);
        }
        Ok(response)
    }

    fn fallback_for(&self, q: &Question, selected: Option<&DnsRule>) -> Option<&Fallback> {
        if bootstrapping() || !matches!(q.qtype, TYPE_A | TYPE_AAAA)
            || matches!(self.hosts.lookup(&q.name), Some(HostValue::Server(_)))
            || selected.is_some_and(|rule| !matches!(rule.matcher, crate::rule::Matcher::Final)) {
            return None;
        }
        self.fallback.as_ref()
    }

    async fn query_upstreams(&self, q: &Question, ups: Vec<Arc<Upstream>>, wire: Arc<[u8]>, outbound: Option<String>, proxy_endpoint: bool, source: privacy::Cause) -> Result<Vec<u8>> {
        let mut set = tokio::task::JoinSet::new();
        for up in ups {
            let (wire, follow) = (wire.clone(), follows_rules(outbound.is_some(), self.follow_outbound, proxy_endpoint));
            let outbound = outbound.clone();
            let boot = bootstrapping();
            let build_resolver = BUILD_RESOLVER.try_with(Clone::clone).ok();
            let source = source.clone();
            set.spawn(privacy::inherit(async move {
                let started = Instant::now();
                let run = privacy::because(source, DNS_OUTBOUND.scope(outbound, ask(up.clone(), wire, follow)));
                let res = if let Some(resolver) = build_resolver {
                    BUILD_RESOLVER.scope(resolver, async {
                        if boot { BOOTSTRAP.scope((), BOOTSTRAP_SERVER.scope((), run)).await } else { run.await }
                    }).await
                } else if boot { BOOTSTRAP.scope((), BOOTSTRAP_SERVER.scope((), run)).await } else { run.await };
                (up.server.to_string(), started.elapsed(), res)
            }));
        }
        let mut last = anyhow!("no DNS server configured");
        // SERVFAIL or REFUSED from a fast server must not cancel one that is about to answer;
        // it is returned only when no server gives a real answer.
        let mut failure: Option<Vec<u8>> = None;
        while let Some(joined) = set.join_next().await {
            let Ok((server, took, res)) = joined else { continue };
            match res {
                Ok(resp) if resp.len() >= 12 && resp[2] & 0x80 != 0 && same_question(&wire, &resp) => {
                    if matches!(resp[3] & 0x0f, 2 | 5) {
                        debug!("DNS {} {} via {server}: rcode {}", q.name, type_name(q.qtype), resp[3] & 0x0f);
                        failure.get_or_insert(resp);
                        continue;
                    }
                    debug!("DNS {} {} answered by {server} in {}ms", q.name, type_name(q.qtype), took.as_millis());
                    set.abort_all();
                    return Ok(resp);
                }
                Ok(_) => last = anyhow!("{server}: malformed answer"),
                Err(e) => {
                    debug!("DNS {} via {server}: {e:#}", q.name);
                    last = e.context(server);
                }
            }
        }
        failure.ok_or(last)
    }

    pub fn ipv6_enabled(&self) -> bool { self.ipv6 }

    pub fn lookup_ips<'a>(&'a self, name: &'a str) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Vec<IpAddr>>> + Send + 'a>> {
        Box::pin(async move {
            if !self.ipv6 || !self.dns_ipv6 { return self.lookup_v4(name).await; }
            let v4 = self.lookup_v4(name);
            let v6 = async {
                let (id, query) = build_query(name, TYPE_AAAA)?;
                let reply = self.query(&query).await?;
                let ips = if be16(&reply, 0) == Some(id) { answer_ips(&reply).into_iter().filter(IpAddr::is_ipv6).collect::<Vec<_>>() } else { Vec::new() };
                if ips.is_empty() { bail!("{name}: no AAAA records"); }
                Ok::<_, anyhow::Error>(ips)
            };
            tokio::pin!(v4); tokio::pin!(v6);
            tokio::select! {
                first = &mut v4 => match first {
                    Ok(mut ips) => { if let Ok(Ok(other)) = tokio::time::timeout(Duration::from_millis(50), &mut v6).await { ips.extend(other); } Ok(ips) },
                    Err(_) => v6.await,
                },
                first = &mut v6 => match first {
                    Ok(mut ips) => { if let Ok(Ok(other)) = tokio::time::timeout(Duration::from_millis(50), &mut v4).await { ips.extend(other); } Ok(ips) },
                    Err(_) => v4.await,
                },
            }
        })
    }

    /// IPv4 addresses for `name`. Boxed: resolving can recurse (an encrypted server's
    /// connection resolves names too), and the future must still be `Send`.
    pub fn lookup_v4<'a>(&'a self, name: &'a str) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Vec<IpAddr>>> + Send + 'a>> {
        Box::pin(async move {
            let (id, q) = build_query(name, TYPE_A)?;
            let resp = self.query(&q).await?;
            match parse_a_records(&resp, id) {
                Some(ips) if !ips.is_empty() => Ok(ips),
                _ => bail!("{name}: no A records"),
            }
        })
    }
}

/// Sends one id-0 query to one upstream, within [`UPSTREAM_TIMEOUT`].
async fn ask(up: Arc<Upstream>, wire: Arc<[u8]>, follow: bool) -> Result<Vec<u8>> {
    #[cfg(test)]
    if let Some(exchange) = &up.test_exchange { return exchange(&wire); }
    let run = async {
        match &up.server {
            Server::Udp(addr) => Ok(udp_exchange(&wire, addr).await?),
            Server::System => match crate::util::egress_dns() {
                dns if !dns.is_empty() => exchange(&wire, &dns).await,
                _ => getaddrinfo_exchange(&wire).await,
            },
            Server::Https { host, port, path } => doh_exchange(&up, host, *port, path, &wire, follow).await,
            Server::Tls { host, port } => dot_exchange(&up, host, *port, &wire, follow).await,
            Server::Quic { host, port } => {
                if follow { doq_route_allows(host, *port).await?; }
                doq_exchange(host, *port, &wire).await
            }
            Server::Https3 { host, port, path } => {
                if follow { doq_route_allows(host, *port).await?; }
                doh3_exchange(host, *port, path, &wire).await
            }
        }
    };
    // Encrypted servers may need a TLS handshake (and a proxy) first: give them longer.
    let limit = if up.server.is_encrypted() { UPSTREAM_TIMEOUT * 2 } else { UPSTREAM_TIMEOUT };
    tokio::time::timeout(limit, run).await.map_err(|_| anyhow!("timed out"))?
}

static RESOLVER: RwLock<Option<Arc<Resolver>>> = RwLock::new(None);
static ROUTER: RwLock<Option<std::sync::Weak<RouterHandle>>> = RwLock::new(None);

/// The last network seen, so a reloaded resolver starts on the right `[Network DNS]` entry.
static NETWORK: RwLock<Option<crate::policy::NetworkEnvironment>> = RwLock::new(None);

/// Makes `r` the active resolver; the cache is flushed since upstreams may have changed.
pub fn install(r: impl Into<Arc<Resolver>>) {
    let r = r.into();
    if let Some(env) = NETWORK.read().as_ref() { r.apply_network(env); }
    *RESOLVER.write() = Some(r);
    flush_cache();
}

/// Tells the resolver the current network. Answers from the previous network's servers
/// are flushed when that changes which servers are used.
pub fn set_network(env: &crate::policy::NetworkEnvironment) {
    *NETWORK.write() = Some(env.clone());
    let r = resolver();
    if r.apply_network(env) {
        let flushed = flush_cache();
        match r.network_condition() {
            Some(condition) => log::info!("DNS now uses [Network DNS] {condition}; {flushed} cached answers flushed"),
            None => log::info!("DNS back to the [General] servers; {flushed} cached answers flushed"),
        }
    }
}

/// Gives the resolver the router, for `encrypted-dns-follow-outbound-mode`.
pub fn set_router(handle: Arc<RouterHandle>) {
    *ROUTER.write() = Some(Arc::downgrade(&handle));
}

/// The router currently in use, if one was installed.
pub fn current_router() -> Option<Arc<crate::router::Router>> {
    ROUTER.read().as_ref().and_then(std::sync::Weak::upgrade).map(|handle| handle.current())
}

pub fn resolver() -> Arc<Resolver> {
    if let Ok(resolver) = BUILD_RESOLVER.try_with(Clone::clone) { return resolver; }
    RESOLVER.read().clone().unwrap_or_else(|| Arc::new(Resolver::empty()))
}

/// Whether name lookups should go through Sluice's resolver rather than the system's.
pub fn active() -> bool {
    resolver().is_configured()
}

/// Resolves `name` to IPv4 addresses via `upstream`, never via the (hijacked) system resolver.
pub async fn resolve_a(name: &str, upstream: &[SocketAddr]) -> Result<Vec<IpAddr>> {
    let (id, q) = build_query(name, TYPE_A)?;
    let resp = exchange(&q, upstream).await?;
    match parse_a_records(&resp, id) {
        Some(ips) if !ips.is_empty() => Ok(ips),
        _ => bail!("{name}: no A records"),
    }
}

#[cfg(test)]
mod tests {

    #[test]
    fn wildcard_matching_handles_pathological_patterns_without_recursion() {
        assert!(!glob(b"*a*a*a*a*a*a*a*ab", &[b'a'; 20]));
        let pattern = format!("{}b", "*a".repeat(120));
        let name = "a".repeat(253);
        assert!(!glob(pattern.as_bytes(), name.as_bytes()));
        assert!(glob(pattern.as_bytes(), format!("{name}b").as_bytes()));
        assert!(glob("*".repeat(100_000).as_bytes(), b"example.com"));
        assert!(!glob(format!("{}b", "*".repeat(100_000)).as_bytes(), b"example.com"));
    }

    #[test]
    fn iterative_wildcards_preserve_existing_match_semantics() {
        fn reference(p: &[u8], s: &[u8]) -> bool {
            match (p.first(), s.first()) {
                (None, None) => true,
                (Some(b'*'), _) => reference(&p[1..], s) || (!s.is_empty() && reference(p, &s[1..])),
                (Some(b'?'), Some(_)) => reference(&p[1..], &s[1..]),
                (Some(a), Some(b)) if a == b => reference(&p[1..], &s[1..]),
                _ => false,
            }
        }
        fn words(alphabet: &[u8], depth: usize) -> Vec<Vec<u8>> {
            let mut all = vec![Vec::new()];
            let mut level = vec![Vec::new()];
            for _ in 0..depth {
                level = level.iter().flat_map(|prefix| alphabet.iter().map(move |c| {
                    let mut next = prefix.clone(); next.push(*c); next
                })).collect();
                all.extend(level.clone());
            }
            all
        }
        for p in words(b"ab*?", 5) {
            for s in words(b"ab", 4) {
                assert_eq!(glob(&p, &s), reference(&p, &s), "pattern {p:?}, name {s:?}");
            }
        }
    }

    #[test]
    fn a_proxys_own_name_is_never_resolved_through_a_proxy() {
        assert!(super::follows_rules(false, true, false), "ordinary lookups follow the rules when asked to");
        assert!(!super::follows_rules(false, true, true), "a proxy's server name goes straight out, never through the rules");
        assert!(!super::follows_rules(true, true, false), "a DNS rule's own outbound decides instead");
        assert!(!super::follows_rules(false, false, false));
    }

    /// A pooled DoT connection answers the next query without a new handshake (the host
    /// here cannot be dialled), and one that no longer answers is dropped, not kept.
    #[tokio::test]
    async fn dot_reuses_an_idle_connection_and_drops_a_dead_one() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let up = super::Upstream::new(super::Server::Tls { host: "dot.invalid".into(), port: 853 });
        let (client, mut server) = tokio::io::duplex(4096);
        tokio::spawn(async move {
            // Echoes each length-prefixed query back as its answer.
            loop {
                let Ok(len) = server.read_u16().await else { return };
                let mut msg = vec![0; len as usize];
                if server.read_exact(&mut msg).await.is_err() { return; }
                let mut out = len.to_be_bytes().to_vec();
                out.extend(msg);
                if server.write_all(&out).await.is_err() { return; }
            }
        });
        up.keep_dot(Box::new(client), privacy::Route::local("fixture"));
        for query in [b"first".as_slice(), b"second"] {
            assert_eq!(super::dot_exchange(&up, "dot.invalid", 853, query, false).await.unwrap(), query);
        }
        assert_eq!(up.dot.lock().len(), 1, "the same connection went back to the pool");

        let (dead, _quiet) = tokio::io::duplex(64);
        *up.dot.lock() = vec![(Box::new(dead) as super::BoxStream, std::time::Instant::now(), privacy::Route::local("fixture"))];
        // After the dead one it dials anew, which cannot succeed here: only the pool matters.
        let attempt = tokio::time::timeout(std::time::Duration::from_secs(3), super::dot_exchange(&up, "dot.invalid", 853, b"q", false)).await;
        assert!(!matches!(attempt, Ok(Ok(_))));
        assert!(up.dot.lock().is_empty(), "a connection that did not answer is not kept");
    }

    #[test]
    fn a_dns_server_the_rules_refuse_is_not_asked_again_for_a_while() {
        let t0 = std::time::Instant::now();
        assert!(!refused_recently("refused.test:443", t0));
        note_refused("refused.test:443", t0);
        assert!(refused_recently("refused.test:443", t0 + std::time::Duration::from_secs(5)), "fails fast, without a new request");
        assert!(!refused_recently("other.test:443", t0));
        assert!(!refused_recently("refused.test:443", t0 + RULE_REFUSAL), "and tries again later");
    }

    use super::*;

    #[test]
    fn truncated_responses_are_rejected_instead_of_indexing_past_the_end() {
        // Two bytes that happen to match the query ID used to reach `p[2]`.
        assert_eq!(parse_a_records(&[0x12, 0x34], 0x1234), None);
        assert_eq!(parse_a_records(&[], 0x1234), None);
        assert!(answer_ips(&[0x12, 0x34, 0x81]).is_empty());
        assert_eq!(cache_ttl(&[0x12, 0x34, 0x81, 0x80]), None);
    }

    #[test]
    fn always_real_patterns_normalize_names_and_keep_other_domains_fake() {
        let config=Config::parse("[General]\nalways-real-ip=*.LAN, Exact.Example.\n[Rule]\nFINAL,DIRECT").unwrap();
        let resolver=Resolver::new(&config).unwrap();
        assert!(resolver.always_real_pattern("Router.Lan.").is_some());assert!(resolver.always_real_pattern("exact.example").is_some());
        assert!(resolver.always_real_pattern("other.example").is_none());assert!(resolver.always_real_pattern("notlan").is_none());
    }

    fn query(name: &str, qtype: u16) -> Vec<u8> {
        let mut q = vec![0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0];
        for l in name.split('.') {
            q.push(l.len() as u8);
            q.extend_from_slice(l.as_bytes());
        }
        q.push(0);
        q.extend_from_slice(&qtype.to_be_bytes());
        q.extend_from_slice(&[0, 1]);
        q
    }

    #[tokio::test]
    async fn fake_answers() {
        let f = FakeDns::new(Ipv4Addr::new(198, 18, 0, 0), 15, vec![]);
        let resp = f.handle(&query("WWW.Google.com", TYPE_A)).await.unwrap();
        let ips = parse_a_records(&resp, 0x1234).unwrap();
        assert_eq!(ips, vec![IpAddr::V4(Ipv4Addr::new(198, 18, 0, 3))]);
        assert_eq!(f.lookup(Ipv4Addr::new(198, 18, 0, 3)).as_deref(), Some("www.google.com"));
        assert_eq!(f.alloc("www.google.com"), Ipv4Addr::new(198, 18, 0, 3));
        assert!(f.contains(Ipv4Addr::new(198, 19, 255, 1)));
        assert!(!f.contains(Ipv4Addr::new(198, 20, 0, 1)));
        let resp = f.handle(&query("a.com", TYPE_AAAA)).await.unwrap();
        assert_eq!(be16(&resp, 6), Some(0));
    }

    #[tokio::test]
    async fn guarded_names_are_answered_here_for_every_type_and_never_asked_upstream() {
        let mut config = crate::guard::GuardConfig::default();
        config.set("c = domains=chatgpt.com, policy=P, expect-ip=203.0.113.7").unwrap();
        let guard = crate::guard::Guard::new(config);
        // No upstream at all: anything forwarded would come back as None.
        let f = FakeDns::new(Ipv4Addr::new(198, 18, 0, 0), 15, vec![]);
        let a = f.handle_guarded(&query("api.chatgpt.com", TYPE_A), Some(&guard)).await.unwrap();
        assert_eq!(parse_a_records(&a, 0x1234).unwrap().len(), 1, "a fake address");
        for qtype in [TYPE_AAAA, 65, 64, 16] {
            let r = f.handle_guarded(&query("api.chatgpt.com", qtype), Some(&guard)).await.expect("answered here");
            assert_eq!(be16(&r, 6), Some(0), "type {qtype}: no records, so no ECH keys and no IPv6");
        }
    }

    #[test]
    fn pool_wraps_and_evicts() {
        let f = FakeDns::new(Ipv4Addr::new(10, 0, 0, 0), 29, vec![]);
        let first = f.alloc("a0");
        for i in 1..10 {
            f.alloc(&format!("a{i}"));
        }
        assert_eq!(f.lookup(first).as_deref(), Some("a8"));
        assert!(f.alloc("a0") != Ipv4Addr::new(10, 0, 0, 7));
    }

    #[test]
    fn servers() {
        for text in ["https://[2001:db8::1]:8443/dns-query", "tls://[2001:db8::1]:853", "quic://[2001:db8::1]:784"] {
            let server = Server::parse(text).unwrap();
            assert_eq!(Server::parse(&server.to_string()).unwrap(), server);
        }
        assert_eq!(Server::parse("8.8.8.8").unwrap(), Server::Udp("8.8.8.8:53".parse().unwrap()));
        assert_eq!(Server::parse("1.1.1.1:5353").unwrap(), Server::Udp("1.1.1.1:5353".parse().unwrap()));
        assert_eq!(Server::parse("[2001:db8::1]").unwrap(), Server::Udp("[2001:db8::1]:53".parse().unwrap()));
        assert_eq!(
            Server::parse("https://1.1.1.1/dns-query").unwrap(),
            Server::Https { host: "1.1.1.1".into(), port: 443, path: "/dns-query".into() }
        );
        assert_eq!(
            Server::parse("https://dns.example:8443").unwrap(),
            Server::Https { host: "dns.example".into(), port: 8443, path: "/dns-query".into() }
        );
        assert_eq!(Server::parse("tls://8.8.8.8").unwrap(), Server::Tls { host: "8.8.8.8".into(), port: 853 });
        assert_eq!(Server::parse("quic://dns.adguard.com:784").unwrap(), Server::Quic { host: "dns.adguard.com".into(), port: 784 });
        assert_eq!(Server::parse("h3://dns.google/dns-query").unwrap(), Server::Https3 { host: "dns.google".into(), port: 443, path: "/dns-query".into() });
        assert_eq!(Server::parse("h3://[2001:db8::1]:8443").unwrap(), Server::Https3 { host: "2001:db8::1".into(), port: 8443, path: "/dns-query".into() });
        assert_eq!(Server::parse("h3://dns.google/q").unwrap().to_string(), "h3://dns.google:443/q");
        assert!(Server::parse("h3://dns.google").unwrap().is_encrypted());
        assert_eq!(Server::parse("syslib").unwrap(), Server::System);
        assert!(Server::parse("dns.google").is_err());
    }

    /// A DoH3 query is POSTed as application/dns-message over HTTP/3 and the answer read back.
    #[tokio::test]
    async fn doh3_posts_the_query_and_reads_the_answer() {
        use bytes::Buf;
        let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions().unwrap().with_no_client_auth()
            .with_single_cert(vec![cert.cert.der().clone()], rustls::pki_types::PrivateKeyDer::Pkcs8(cert.key_pair.serialize_der().into())).unwrap();
        tls.alpn_protocols = vec![b"h3".to_vec()];
        let config = quinn::ServerConfig::with_crypto(Arc::new(quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap()));
        let endpoint = quinn::Endpoint::server(config, "127.0.0.1:0".parse().unwrap()).unwrap();
        let port = endpoint.local_addr().unwrap().port();
        let server = tokio::spawn(async move {
            let conn = endpoint.accept().await.unwrap().await.unwrap();
            let mut http = h3::server::Connection::<_, Bytes>::new(h3_quinn::Connection::new(conn)).await.unwrap();
            let resolver = http.accept().await.unwrap().unwrap();
            let (request, mut stream) = resolver.resolve_request().await.unwrap();
            assert_eq!((request.method().as_str(), request.uri().path()), ("POST", "/q"));
            assert_eq!(request.headers()["content-type"], "application/dns-message");
            let mut body = Vec::new();
            while let Some(mut chunk) = stream.recv_data().await.unwrap() { body.extend_from_slice(&chunk.copy_to_bytes(chunk.remaining())); }
            let mut answer = body.clone();
            answer.extend_from_slice(b"-answer");
            stream.send_response(http::Response::builder().status(200).body(()).unwrap()).await.unwrap();
            stream.send_data(Bytes::from(answer)).await.unwrap();
            stream.finish().await.unwrap();
            let _ = http.accept().await;
        });
        let reply = tokio::time::timeout(Duration::from_secs(5),
            DOH3_TEST_INSECURE.scope((), doh3_exchange("127.0.0.1", port, "/q", b"query"))).await.unwrap().unwrap();
        assert_eq!(reply, b"query-answer");
        server.abort();
    }

    #[test]
    fn host_matching() {
        let entries: Vec<(String, String)> = [
            ("example.com", "1.2.3.4"),
            ("*.lan", "server:192.168.1.1"),
            ("*.example.com", "5.6.7.8, ::1"),
            ("corp.internal", "server:syslib"),
            ("Printer.LAN", "10.0.0.9"),
        ]
        .iter()
        .map(|(a, b)| (a.to_string(), b.to_string()))
        .collect();
        let h = Hosts::parse(&entries).unwrap();
        let v4 = |s: &str| s.parse::<IpAddr>().unwrap();
        assert_eq!(h.lookup("example.com"), Some(&HostValue::Static(vec![v4("1.2.3.4")])));
        assert_eq!(h.lookup("www.example.com"), Some(&HostValue::Static(vec![v4("5.6.7.8"), v4("::1")])));
        assert_eq!(h.lookup("nas.lan"), Some(&HostValue::Server(vec![Server::Udp("192.168.1.1:53".parse().unwrap())])));
        // Exact names win over patterns, whatever the order.
        assert_eq!(h.lookup("printer.lan"), Some(&HostValue::Static(vec![v4("10.0.0.9")])));
        assert_eq!(h.lookup("corp.internal"), Some(&HostValue::Server(vec![Server::System])));
        assert_eq!(h.lookup("lan"), None);
        assert_eq!(h.lookup("example.org"), None);
        assert!(Hosts::parse(&[("a.com".into(), "b.com".into())]).is_err());
        let mut big = build_response(&query("big.example", TYPE_A), &parse_question(&query("big.example", TYPE_A)).unwrap(), &["192.0.2.1".parse().unwrap()], 60);
        big.extend(std::iter::repeat_n(0, 2000));
        let mut cache = Cache::default();
        let before = cache.generation;
        cache.flush();
        assert_ne!(cache.generation, before, "a flush starts a new generation that older queries cannot write into");
        let cut = truncated(&big);
        assert_eq!(cut[2] & 0x02, 0x02, "TC set");
        assert_eq!(&cut[6..12], &[0; 6], "no records");
        assert_eq!(question_end(&cut), Some(cut.len()), "header and question only");
        let first = Hosts::parse(&[("Dup.Example.".into(), "192.0.2.1".into()), ("dup.example".into(), "192.0.2.2".into())]).unwrap();
        assert!(matches!(first.lookup("dup.example"), Some(HostValue::Static(ips)) if ips == &["192.0.2.1".parse::<IpAddr>().unwrap()]), "the first definition wins");
    }

    #[test]
    fn static_answers_by_family() {
        let q4 = query("x.test", TYPE_A);
        let q = parse_question(&q4).unwrap();
        let ips = [v("10.1.2.3"), v("fe80::1")];
        let resp = build_response(&q4, &q, &ips, STATIC_TTL);
        assert_eq!(answer_ips(&resp), vec![v("10.1.2.3")]);
        let q6 = query("x.test", TYPE_AAAA);
        let resp = build_response(&q6, &parse_question(&q6).unwrap(), &ips, STATIC_TTL);
        assert_eq!(answer_ips(&resp), vec![v("fe80::1")]);
    }

    fn v(s: &str) -> IpAddr {
        s.parse().unwrap()
    }

    #[test]
    fn cache_respects_ttl() {
        let q = query("cache.test", TYPE_A);
        let parsed = parse_question(&q).unwrap();
        let resp = build_response(&q, &parsed, &[v("1.2.3.4")], 10);
        assert_eq!(cache_ttl(&resp), Some(10));
        let mut c = Cache::default();
        let t0 = Instant::now();
        c.put("cache.test", TYPE_A, &resp, t0);
        let hit = c.get("cache.test", TYPE_A, 0xBEEF, t0 + Duration::from_secs(4)).unwrap();
        assert_eq!(be16(&hit, 0), Some(0xBEEF));
        let (_, recs) = records(&hit).unwrap();
        assert_eq!(be32(&hit, recs[0].ttl_at), Some(6));
        assert_eq!(answer_ips(&hit), vec![v("1.2.3.4")]);
        assert_eq!(c.list(t0 + Duration::from_secs(4))[0].ttl_left, 6);
        assert!(c.get("cache.test", TYPE_A, 1, t0 + Duration::from_secs(10)).is_none());
        assert!(c.list(t0).is_empty());

        // TTL 0 is never cached; empty answers are cached briefly.
        c.put("zero.test", TYPE_A, &build_response(&q, &parsed, &[v("1.2.3.4")], 0), t0);
        assert!(c.get("zero.test", TYPE_A, 1, t0).is_none());
        let empty = build_response(&q, &parsed, &[], 0);
        assert_eq!(cache_ttl(&empty), Some(NEGATIVE_TTL));
        let mut servfail = empty.clone();
        servfail[3] = 0x82;
        assert_eq!(cache_ttl(&servfail), None);
        c.put("cache.test", TYPE_A, &resp, t0);
        assert_eq!(c.flush(), 1);
    }

    #[test]
    fn hijack_entries() {
        assert_eq!(parse_hijack("8.8.8.8:53").unwrap(), (Some(v("8.8.8.8")), 53));
        assert_eq!(parse_hijack("*:53").unwrap(), (None, 53));
        assert_eq!(parse_hijack("1.1.1.1").unwrap(), (Some(v("1.1.1.1")), 53));
        assert!(parse_hijack("dns.google:53").is_err());
    }

    #[tokio::test]
    async fn ipv6_switch_controls_aaaa_without_disabling_ipv4() {
        let cfg = Config::parse("[General]\nipv6=false\n[Host]\nstatic.test=10.9.8.7,2001:db8::1\n[Rule]\nFINAL,DIRECT").unwrap();
        let r = Resolver::new(&cfg).unwrap();
        assert!(!r.ipv6_enabled());
        assert_eq!(r.lookup_ips("static.test").await.unwrap(), vec![v("10.9.8.7")]);
        let reply = r.query(&query("static.test", TYPE_AAAA)).await.unwrap();
        assert!(parse_a_records(&reply, 0x1234).unwrap().is_empty());
        let cfg = Config::parse("[General]\nipv6=true\n[Host]\nstatic.test=10.9.8.7,2001:db8::1\n[Rule]\nFINAL,DIRECT").unwrap();
        let r = Resolver::new(&cfg).unwrap();
        let ips = r.lookup_ips("static.test").await.unwrap();
        assert!(ips.contains(&v("10.9.8.7")) && ips.contains(&v("2001:db8::1")));
        assert!(Config::parse("[General]\nipv6=maybe").is_err());
    }

    #[tokio::test]
    async fn resolver_static_hosts_win() {
        let cfg = Config { hosts: vec![("static.test".into(), "10.9.8.7".into())], ..Config::default() };
        let r = Resolver::new(&cfg).unwrap();
        assert_eq!(r.lookup_v4("Static.Test").await.unwrap(), vec![v("10.9.8.7")]);
        assert!(r.is_configured());
    }

    #[test]
    fn network_dns_follows_the_current_network() {
        use crate::policy::NetworkEnvironment;
        let cfg = Config::parse("[General]\ndns-server = 223.5.5.5\n[Network DNS]\nSSID:Home-* = 192.168.1.1, https://1.1.1.1/dns-query\nTYPE:WIRED = 10.0.0.53\nIP-CIDR:10.20.0.0/16 = tls://8.8.8.8\n").unwrap();
        let r = Resolver::new(&cfg).unwrap();
        assert!(r.follows_network() && r.is_configured());
        let names = |r: &Resolver| r.upstreams_for("example.com").iter().map(|u| u.server.to_string()).collect::<Vec<_>>();
        let general = names(&r);

        // First match wins; encrypted servers are preferred, as in [General].
        let home = NetworkEnvironment { kind: "WIFI".into(), ssid: Some("Home-5G".into()), ..Default::default() };
        assert!(r.apply_network(&home));
        assert_eq!(r.network_condition().as_deref(), Some("SSID:Home-*"));
        assert_eq!(names(&r).len(), 1);
        assert!(names(&r)[0].contains("1.1.1.1"));
        // While an encrypted server's own name is looked up, its network's plain servers answer.
        let boot = BOOTSTRAP.sync_scope((), || names(&r));
        assert!(boot.len() == 1 && boot[0].contains("192.168.1.1"), "{boot:?}");
        assert!(!r.apply_network(&home), "same network, no change");

        let wired = NetworkEnvironment { kind: "WIRED".into(), addresses: vec!["10.20.1.2".parse().unwrap()], ..Default::default() };
        assert!(r.apply_network(&wired));
        assert_eq!(r.network_condition().as_deref(), Some("TYPE:WIRED"));
        assert!(names(&r)[0].contains("10.0.0.53"));

        // No match: back to [General].
        assert!(r.apply_network(&NetworkEnvironment { kind: "WIFI".into(), ssid: Some("Cafe".into()), ..Default::default() }));
        assert_eq!(r.network_condition(), None);
        assert_eq!(names(&r), general);
        // [Host] servers still win over the network's.
        let cfg = Config::parse("[Network DNS]\nTYPE:WIRED = 10.0.0.53\n[Host]\n*.lan = server:192.168.1.1\n").unwrap();
        let r = Resolver::new(&cfg).unwrap();
        r.apply_network(&wired);
        assert!(r.upstreams_for("nas.lan")[0].server.to_string().contains("192.168.1.1"));
    }

    #[test]
    fn dns_rule_negation_requires_external_set_data() {
        let config = Config::parse(concat!(
            "[DNS Rule]\n",
            r#"{"match":"NOT,((SRS-SET,fixture.srs))","servers":["1.1.1.1"]}"#,
        )).unwrap();
        let resolver = Resolver::new(&config).unwrap();
        let condition = &resolver.rules[0].matcher;
        assert_eq!(domain_rule_matches(condition, "example.test"), None);
        let sets = resolver.rule_sets();
        let mut data = sets[0].data.write();
        data.loaded = true;
        data.exact.insert("example.test".into());
        drop(data);
        assert_eq!(domain_rule_matches(condition, "example.test"), Some(false));
        assert_eq!(domain_rule_matches(condition, "outside.test"), Some(true));
    }

    fn fallback_test_config() -> Config {
        let mut config = Config::parse("[DNS Rule]\n{\"match\":\"DOMAIN,policy.fallback.test\",\"servers\":[\"1.1.1.1\"]}\n{\"match\":\"FINAL\",\"servers\":[\"1.1.1.1\"]}\n[Host]\nhost.fallback.test=server:1.1.1.1\n").unwrap();
        config.dns_fallback = Some(serde_json::from_value(serde_json::json!({
            "servers": ["8.8.8.8"], "geoip": false, "ipcidr": ["240.0.0.0/4"],
            "domains": ["+.forced.fallback.test"]
        })).unwrap());
        config
    }

    fn test_upstream(handler: impl Fn(&[u8]) -> Result<Vec<u8>> + Send + Sync + 'static) -> Arc<Upstream> {
        let mut upstream = Upstream::new(Server::parse("1.1.1.1").unwrap());
        Arc::get_mut(&mut upstream).unwrap().test_exchange = Some(Arc::new(handler));
        upstream
    }

    #[tokio::test]
    async fn fallback_query_filters_final_answers_and_preserves_policy_host_and_cache() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let primary_count = Arc::new(AtomicUsize::new(0));
        let backup_count = Arc::new(AtomicUsize::new(0));
        let primary = { let count = primary_count.clone(); test_upstream(move |wire| {
            count.fetch_add(1, Ordering::SeqCst);
            let question = parse_question(wire).unwrap();
            if question.name.starts_with("error.") { bail!("fixture upstream failure"); }
            let ips = if question.name.starts_with("empty.") { vec![] }
                else if question.name.starts_with("clean.") { vec![v("1.2.3.4")] }
                else { vec![v("240.0.0.7")] };
            Ok(build_response(wire, &question, &ips, 60))
        }) };
        let backup = { let count = backup_count.clone(); test_upstream(move |wire| {
            count.fetch_add(1, Ordering::SeqCst);
            let question = parse_question(wire).unwrap();
            Ok(build_response(wire, &question, &[v("8.8.4.4")], 60))
        }) };
        let mut resolver = Resolver::new(&fallback_test_config()).unwrap();
        for rule in &mut resolver.rules { rule.servers = vec![primary.clone()]; }
        for server in resolver.per_domain.values_mut() { *server = primary.clone(); }
        resolver.fallback.as_mut().unwrap().servers = vec![backup];
        // Use the endpoint-local cache to keep these tests independent of the installed resolver.
        PROXY_ENDPOINT.scope((), async {
            for (name, expected) in [
                ("clean.fallback.test", "1.2.3.4"), ("polluted.fallback.test", "8.8.4.4"),
                ("empty.fallback.test", "8.8.4.4"), ("error.fallback.test", "8.8.4.4"),
                ("policy.fallback.test", "240.0.0.7"), ("host.fallback.test", "240.0.0.7"),
            ] {
                let reply = resolver.query(&query(name, TYPE_A)).await.unwrap();
                assert_eq!(answer_ips(&reply), [v(expected)], "{name}");
                assert_eq!(be16(&reply, 0), Some(0x1234));
            }
            let before = primary_count.load(Ordering::SeqCst);
            let reply = resolver.query(&query("nested.forced.fallback.test", TYPE_A)).await.unwrap();
            assert_eq!(answer_ips(&reply), [v("8.8.4.4")]);
            assert_eq!(primary_count.load(Ordering::SeqCst), before, "forced fallback must not contact primary");
            let backups = backup_count.load(Ordering::SeqCst);
            resolver.query(&query("polluted.fallback.test", TYPE_A)).await.unwrap();
            assert_eq!(backup_count.load(Ordering::SeqCst), backups, "chosen backup response is cached");
        }).await;
    }

    #[tokio::test]
    async fn fallback_fast_backup_never_outpaces_a_clean_primary() {
        let filter = Fallback::new(fallback_test_config().dns_fallback.as_ref().unwrap(), &Config::default()).unwrap();
        let wire = query("timing.fallback.test", TYPE_A);
        let q = parse_question(&wire).unwrap();
        let primary = build_response(&wire, &q, &[v("1.2.3.4")], 60);
        let backup = build_response(&wire, &q, &[v("8.8.4.4")], 60);
        let response = select_fallback(&filter, false, async {
            tokio::task::yield_now().await;
            Ok(primary)
        }, async { Ok(backup) }).await.unwrap();
        assert_eq!(answer_ips(&response), [v("1.2.3.4")]);
    }

    #[test]
    fn fallback_geoip_domains_and_structure_are_checked_offline() {
        let mut config = fallback_test_config();
        let fallback = config.dns_fallback.as_mut().unwrap();
        fallback.geoip = true;
        let filter = Fallback::new(fallback, &Config::default()).unwrap();
        let wire = query("geo.fallback.test", TYPE_A);
        let q = parse_question(&wire).unwrap();
        assert!(filter.accepts(&build_response(&wire, &q, &[v("223.5.5.5")], 60)));
        assert!(!filter.accepts(&build_response(&wire, &q, &[v("8.8.8.8")], 60)));
        assert!(!filter.accepts(&build_response(&wire, &q, &[v("223.5.5.5"), v("8.8.8.8")], 60)));
        for (pattern, matches, misses) in [
            ("*.example.test", "a.example.test", "deep.a.example.test"),
            ("+.example.test", "example.test", "other.test"),
            (".example.test", "deep.a.example.test", "example.test"),
        ] {
            let rule = crate::rule::Rule::parse(&format!("{},DIRECT", clash_domain_rule(pattern).unwrap())).unwrap();
            assert!(rule.matcher.match_domain(matches));
            assert!(!rule.matcher.match_domain(misses));
        }
        for invalid in ["a*b.test", "a..test", "+", "a.test."] { assert!(clash_domain_rule(invalid).is_err()); }
        fallback.geosite = vec!["fixture".into()];
        let filter = Fallback::new(fallback, &Config::default()).unwrap();
        assert!(filter.only_fallback("unloaded.test").is_err());
        let mut sets = Vec::new();
        for rule in &filter.domains { rule.collect_rule_sets(&mut sets); }
        assert_eq!(sets.len(), 1);
        let mut data = sets[0].data.write();
        data.geosite_loaded = true;
        data.exact.insert("listed.test".into());
        drop(data);
        assert!(filter.only_fallback("listed.test").unwrap());
        assert!(!filter.only_fallback("unlisted.test").unwrap());
        fallback.geoip_code = "US".into();
        validate_fallback_config(fallback).unwrap(); // Import validation does not open the database.
        assert!(Fallback::new(fallback, &Config::default()).is_err());
        fallback.ipcidr = vec!["invalid".into()];
        assert!(validate_fallback_config(fallback).is_err());
    }

    #[test]
    fn network_dns_rejects_bad_lines() {
        for (text, reason) in [
            ("[Network DNS]\nHome = 1.1.1.1\n", "needs a condition"),
            ("[Network DNS]\nCARRIER:46000 = 1.1.1.1\n", "unsupported subnet condition"),
            ("[Network DNS]\nROUTER:home = 1.1.1.1\n", "ROUTER requires an IP address"),
            ("[Network DNS]\nTYPE:WIRED = , \n", "lists no DNS server"),
            ("[Network DNS]\nTYPE:WIRED\n", "expected `key = value`"),
        ] {
            let err = format!("{:#}", Config::parse(text).unwrap_err());
            assert!(err.contains(reason), "{text:?}: {err}");
        }
        let cfg = Config::parse("[Network DNS]\nTYPE:WIRED = not a server!\n").unwrap();
        assert!(Resolver::new(&cfg).is_err());
    }
}

#[cfg(test)]
mod script_tests {
    use super::*;
    #[tokio::test]
    async fn script_dns_addresses_cache_only_with_ttl_and_internal_queries_bypass() {
        assert!(script_allowed(false));
        assert!(!script_allowed(true));
        assert!(!crate::script::INTERNAL.scope((), async {script_allowed(false)}).await);
        assert!(!BOOTSTRAP.scope((), async {script_allowed(false)}).await);
        let mut cfg=Config::parse("[Host]\nscript-cache.example=script:test\nscript-no-cache.example=script:test\n[Script]\ntest=type=dns,script-path=dns.js,timeout=0.1\n[Rule]\nFINAL,DIRECT\n").unwrap();
        cfg.scripts[0].source=Some("$persistentStore.write(String(Number($persistentStore.read('n')||0)+1),'n');$done($domain==='script-cache.example'?{address:'203.0.113.89',ttl:30}:{address:'203.0.113.89'});".into());
        let router=Arc::new(crate::router::Router::new(&cfg).unwrap());router.scripts.bind(&router);let dns=router.dns();
        assert!(dns.scripts.read().upgrade().is_some());
        let output=router.scripts.run_named("test","dns",serde_json::json!({"$domain":"script-cache.example"})).await;
        assert_eq!(output.value,serde_json::json!({"address":"203.0.113.89","ttl":30}),"{:?}",output.run);
        assert!(matches!(dns.hosts.lookup("script-cache.example"),Some(HostValue::Script(_))));
        for name in ["script-cache.example","script-cache.example","script-no-cache.example","script-no-cache.example"] {
            let (_,query)=build_query(name,TYPE_A).unwrap();let response=dns.query(&query).await.unwrap();assert_eq!(answer_ips(&response),["203.0.113.89".parse::<IpAddr>().unwrap()]);
        }

    }
}
