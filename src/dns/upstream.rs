//! Asking one server: plain UDP, DNS over TLS, HTTPS (h2, h3) and QUIC, with the rules that decide the way there.

use super::*;

/// One DNS server, as written in `dns-server`, `encrypted-dns-server` or `[Host]`.
#[derive(Debug, Clone, PartialEq)]
pub enum Server {
    Udp(SocketAddr),
    /// DNS over HTTPS (h2): `https://host[:port]/path`.
    Https {
        host: String,
        port: u16,
        path: String,
    },
    /// DNS over TLS: `tls://host[:port]`.
    Tls {
        host: String,
        port: u16,
    },
    /// DNS over QUIC: `quic://host[:port]`.
    Quic {
        host: String,
        port: u16,
    },
    /// DNS over HTTPS on HTTP/3: `h3://host[:port]/path`.
    Https3 {
        host: String,
        port: u16,
        path: String,
    },
    /// The system's own servers (`system`, `syslib`).
    System,
}

pub(super) fn host_port(s: &str, default: u16) -> Result<(String, u16)> {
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
pub(super) type TestExchange = Arc<dyn Fn(&[u8]) -> Result<Vec<u8>> + Send + Sync>;

pub(super) type H2Session = (h2::client::SendRequest<Bytes>, privacy::Route, Arc<Mutex<privacy::H2Witness>>);

pub(super) struct Upstream {
    pub(super) server: Server,
    pub(super) h2: tokio::sync::Mutex<Option<H2Session>>,
    pub(super) dot: parking_lot::Mutex<Vec<(BoxStream, Instant, privacy::Route)>>,
    #[cfg(test)]
    pub(super) test_exchange: Option<TestExchange>,
}

/// An idle DoT connection older than this is dropped rather than tried: servers close
/// theirs after 10–30 s, and a reused one that died costs a round of `DOT_REUSE_TIMEOUT`.
pub(super) const DOT_IDLE: Duration = Duration::from_secs(15);

/// A reused connection that does not answer in this long is presumed dead (the server
/// closed it, or the Mac slept); the query moves on to another or a new connection.
pub(super) const DOT_REUSE_TIMEOUT: Duration = Duration::from_millis(1500);

pub(super) const DOT_POOL: usize = 4;

impl Upstream {
    pub(super) fn new(server: Server) -> Arc<Self> {
        Arc::new(Upstream {
            server,
            h2: tokio::sync::Mutex::new(None),
            dot: parking_lot::Mutex::new(Vec::new()),
            #[cfg(test)]
            test_exchange: None,
        })
    }

    pub(super) fn idle_dot(&self) -> Option<(BoxStream, privacy::Route)> {
        let mut pool = self.dot.lock();
        pool.retain(|(_, since, _)| since.elapsed() < DOT_IDLE);
        pool.pop().map(|(stream, _, route)| (stream, route))
    }

    pub(super) fn keep_dot(&self, stream: BoxStream, route: privacy::Route) {
        let mut pool = self.dot.lock();
        if pool.len() >= DOT_POOL {
            pool.remove(0);
        }
        pool.push((stream, Instant::now(), route));
    }
}

/// Sends a raw query to each upstream in turn (over the physical interface) until one answers.
pub(super) async fn exchange(query: &[u8], upstream: &[SocketAddr]) -> Result<Vec<u8>> {
    for server in upstream {
        if let Ok(Ok(resp)) = tokio::time::timeout(UPSTREAM_TIMEOUT, udp_exchange(query, server)).await {
            return Ok(resp);
        }
    }
    bail!("no upstream DNS server answered")
}

pub(super) async fn udp_exchange(query: &[u8], server: &SocketAddr) -> std::io::Result<Vec<u8>> {
    // Upstream queries carry ID zero (cache keys, DoH). Over plain UDP an unpredictable ID
    // and the question are what keep a spoofed answer from the server's address out.
    let mut wire = query.to_vec();
    let id: [u8; 2] = rand::random();
    if wire.len() >= 2 {
        wire[..2].copy_from_slice(&id);
    }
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

/// Answers an A query from the system resolver (for `system` when nothing else is known).
pub(super) async fn getaddrinfo_exchange(query: &[u8]) -> Result<Vec<u8>> {
    let q = parse_question(query).ok_or_else(|| anyhow!("bad query"))?;
    privacy::system_call();
    let ips: Vec<IpAddr> = tokio::net::lookup_host((q.name.as_str(), 0)).await?.map(|a| a.ip()).collect();
    Ok(build_response(query, &q, &ips, STATIC_TTL))
}

/// Encrypted DNS servers the rules refused, and when: asked again only after `RULE_REFUSAL`,
/// so a refused server neither floods the request list nor delays every lookup.
pub(super) static REFUSED: parking_lot::Mutex<Vec<(String, std::time::Instant, bool)>> = parking_lot::Mutex::new(Vec::new());

pub(super) const RULE_REFUSAL: std::time::Duration = std::time::Duration::from_secs(30);

/// Whether the rules refused `server` within the last `RULE_REFUSAL`.
pub(super) fn refused_recently(server: &str, now: std::time::Instant) -> bool {
    let mut refused = REFUSED.lock();
    refused.retain(|(_, at, _)| now.saturating_duration_since(*at) < std::time::Duration::from_secs(600));
    refused.iter().any(|(s, at, _)| s == server && now.saturating_duration_since(*at) < RULE_REFUSAL)
}

/// Notes a refusal; warns once per ten minutes per server, with what to change.
pub(super) fn note_refused(server: &str, now: std::time::Instant) {
    let mut refused = REFUSED.lock();
    let warned = refused.iter().any(|(s, _, warned)| s == server && *warned);
    refused.retain(|(s, _, _)| s != server);
    refused.push((server.to_string(), now, true));
    crate::problem::set(
        &format!("dns-refused:{server}"),
        Some(crate::problem::Problem::new(crate::problem::Code::DnsServerRefused).about("dns_server", server)),
    );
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
pub(super) fn follows_rules(dns_rule_outbound: bool, follow_outbound: bool, proxy_endpoint: bool) -> bool {
    !dns_rule_outbound && follow_outbound && !proxy_endpoint
}

/// Opens a TCP stream to an encrypted server: straight out of the physical interface,
/// or through the proxy rules when `encrypted-dns-follow-outbound-mode` is on.
pub(super) async fn open_stream(host: &str, port: u16, follow: bool) -> Result<BoxStream> {
    let outbound = DNS_OUTBOUND.try_with(Clone::clone).unwrap_or_default();
    BOOTSTRAP
        .scope((), async {
            if let Some(outbound) = outbound.filter(|name| name != "DIRECT") {
                let router = current_router().ok_or_else(|| anyhow!("DNS outbound {outbound:?} is not ready"))?;
                let target = Target::new(host, port);
                let node = router.resolve(&outbound)?;
                let stream = router.connect(&node, &target).await?.ok_or_else(|| anyhow!("DNS outbound {outbound:?} rejected the server"))?;
                privacy::routed(&target, router.is_proxy(&node), &outbound, &node);
                return Ok(stream);
            }
            if follow {
                let handle = ROUTER.read().as_ref().and_then(std::sync::Weak::upgrade);
                if let Some(handle) = handle {
                    let server = format!("{host}:{port}");
                    let now = std::time::Instant::now();
                    if refused_recently(&server, now) {
                        bail!("encrypted DNS {server} is rejected by the rules");
                    }
                    let router = handle.current();
                    return match router.dispatch_with(&Target::new(host, port), &crate::rule::ConnInfo::default()).await? {
                        Some(stream) => Ok(stream),
                        None => {
                            note_refused(&server, now);
                            Err(anyhow!("encrypted DNS {server} is rejected by the rules"))
                        }
                    };
                }
            }
            Ok(Box::new(crate::util::connect_tcp(host, port).await?) as BoxStream)
        })
        .await
}

pub(super) async fn tls_stream(host: &str, port: u16, follow: bool, alpn: &[&[u8]]) -> Result<(BoxStream, privacy::Route)> {
    let (connector, sni) = crate::proxy::trojan::tls_client_alpn(host, None, false, alpn)?;
    let (tcp, route) = privacy::probe(&Target::new(host, port), open_stream(host, port, follow)).await;
    Ok((Box::new(connector.connect(sni, tcp?).await.with_context(|| format!("TLS with {host}:{port}"))?), route))
}

/// RFC 8484: POST the message (with id 0) as application/dns-message over h2.
pub(super) async fn doh_exchange(up: &Upstream, host: &str, port: u16, path: &str, msg: &[u8], follow: bool) -> Result<Vec<u8>> {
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
        if out.len() + chunk.len() > MAX_MESSAGE {
            bail!("DoH {host}: answer larger than a DNS message");
        }
        out.extend_from_slice(&chunk);
    }
    Ok(out)
}

pub(super) async fn doh_connect(host: &str, port: u16, follow: bool) -> Result<H2Session> {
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
pub(super) async fn dot_exchange(up: &Upstream, host: &str, port: u16, msg: &[u8], follow: bool) -> Result<Vec<u8>> {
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

pub(super) async fn framed_exchange(s: &mut BoxStream, msg: &[u8], route: &privacy::Route) -> Result<Vec<u8>> {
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
pub(super) async fn doq_route_allows(host: &str, port: u16) -> Result<()> {
    let Some(handle) = ROUTER.read().as_ref().and_then(std::sync::Weak::upgrade) else { return Ok(()) };
    let server = format!("{host}:{port}");
    let now = std::time::Instant::now();
    if refused_recently(&server, now) {
        bail!("encrypted DNS {server} is rejected by the rules");
    }
    let router = handle.current();
    let decision = BOOTSTRAP.scope((), router.decide(&Target::new(host, port))).await?;
    match decision.outbound.as_str() {
        "DIRECT" => Ok(()),
        "REJECT" => {
            note_refused(&server, now);
            bail!("encrypted DNS {server} is rejected by the rules")
        }
        other => bail!("DoQ server {server} is routed to {other:?}; DoQ cannot go through a proxy, use DoH or DoT"),
    }
}

pub(super) async fn doq_exchange(host: &str, port: u16, msg: &[u8]) -> Result<Vec<u8>> {
    let addr = BOOTSTRAP.scope((), crate::util::resolve(host, port)).await?.into_iter().next().ok_or_else(|| anyhow!("{host}: no address"))?;
    let tls = crate::proxy::trojan::quic_tls_config(false, b"doq")?;
    let config = quinn::ClientConfig::new(Arc::new(quinn::crypto::rustls::QuicClientConfig::try_from(tls)?));
    let endpoint = quinn::Endpoint::new(quinn::EndpointConfig::default(), None, udp_socket_std(&addr)?, Arc::new(quinn::TokioRuntime))?;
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

/// RFC 8484 over HTTP/3: like DoH, from this Mac over QUIC (so, like DoQ, it cannot go
/// through a proxy). One connection per query, as for DoQ.
pub(super) async fn doh3_exchange(host: &str, port: u16, path: &str, msg: &[u8]) -> Result<Vec<u8>> {
    use bytes::Buf;
    const MAX_MESSAGE: usize = 65535;
    let addr = BOOTSTRAP.scope((), crate::util::resolve(host, port)).await?.into_iter().next().ok_or_else(|| anyhow!("{host}: no address"))?;
    #[cfg(test)]
    let insecure = DOH3_TEST_INSECURE.try_with(|_| ()).is_ok();
    #[cfg(not(test))]
    let insecure = false;
    let tls = crate::proxy::trojan::quic_tls_config(insecure, b"h3")?;
    let config = quinn::ClientConfig::new(Arc::new(quinn::crypto::rustls::QuicClientConfig::try_from(tls)?));
    let endpoint = quinn::Endpoint::new(quinn::EndpointConfig::default(), None, udp_socket_std(&addr)?, Arc::new(quinn::TokioRuntime))?;
    let conn = endpoint.connect_with(config, addr, host)?.await.context("QUIC handshake")?;
    crate::util::note_udp_reply(&conn.remote_address());
    let (mut driver, mut sender) = h3::client::new(h3_quinn::Connection::new(conn.clone())).await?;
    let driver = tokio::spawn(async move {
        let _ = driver.wait_idle().await;
    });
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
        if response.status() != http::StatusCode::OK {
            bail!("DoH3 {host}: HTTP {}", response.status());
        }
        let mut out = Vec::new();
        while let Some(mut chunk) = stream.recv_data().await? {
            if out.len() + chunk.remaining() > MAX_MESSAGE {
                bail!("DoH3 {host}: answer larger than a DNS message");
            }
            while chunk.has_remaining() {
                let part = chunk.chunk();
                out.extend_from_slice(part);
                let n = part.len();
                chunk.advance(n);
            }
        }
        Ok(out)
    }
    .await;
    conn.close(0u32.into(), b"");
    driver.abort();
    result
}

// ---------------------------------------------------------------- [Host]
