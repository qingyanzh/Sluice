//! Local HTTP and SOCKS5 proxy listeners.

use std::sync::{Arc, Mutex};

use anyhow::{bail, Result};
use log::{debug, info, warn};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use std::collections::HashMap;

use tokio::net::{TcpStream, UdpSocket};
use tokio::sync::mpsc;

use crate::mitm::{intercept_for, Intercept, Prefixed};
use crate::udp::{parse_socks_addr, Packet, UdpPipe, MAX_PACKET};

use crate::reload::RouterHandle;
use crate::router::Router;
use crate::rule::{ConnInfo, Proto};
use crate::util::{BoxStream, Target};

const MAX_HEAD: usize = 64 * 1024;
const MAX_UDP_FLOWS: usize = 4096;

pub async fn serve<F, Fut>(name: &'static str, addr: String, handle: Arc<RouterHandle>, handler: F) -> Result<()>
where
    F: Fn(TcpStream, Arc<Router>) -> Fut + Copy + Send + 'static,
    Fut: std::future::Future<Output = Result<()>> + Send + 'static,
{
    let listener = crate::util::listen_tcp(&addr, std::time::Duration::ZERO)
        .await
        .map_err(|e| crate::util::listen_error(name, &addr, e))?;
    info!("{name} proxy listening on {addr}");
    loop {
        let (sock, peer) = listener.accept().await?;
        let _ = sock.set_nodelay(true);
        // Who it is, while the client is surely still connected.
        if let Ok(local) = sock.local_addr() { crate::process::prefetch_owner(false, peer, local.port()); }
        let router = handle.current();
        tokio::spawn(async move {
            if let Err(e) = handler(sock, router).await {
                debug!("{name} {peer}: {e:#}");
            }
        });
    }
}

async fn relay(mut client: TcpStream, mut upstream: BoxStream) {
    if let Err(e) = tokio::io::copy_bidirectional(&mut client, &mut upstream).await {
        debug!("relay ended: {e}");
    }
}

/// What a TCP inbound knows about its client.
fn tcp_info(sock: &TcpStream, proto: Proto) -> ConnInfo {
    let in_port = sock.local_addr().ok().map(|a| a.port());
    ConnInfo::new(proto, sock.peer_addr().ok(), in_port, in_port.unwrap_or(0))
}

/// A proxy client asking for a web port while a guard is on: the name it sends next (TLS
/// server name, HTTP `Host`) is what it is really after, which a bare address does not say and
/// a domain may not match. Read first, as the tunnel does.
fn names_first(router: &Router, target: &Target) -> bool {
    !router.guard().is_empty() && matches!(target.port, 443 | 80)
}

/// Tells the client it may go on (`accepted`), reads the name it then sends, and only then
/// connects, so the guard judges the connection by that name. A refusal closes the socket.
async fn open_after_name(mut sock: TcpStream, router: &Router, target: &Target, mut ctx: ConnInfo, accepted: &[u8], early: Vec<u8>) -> Result<()> {
    // Who it is, before telling it to go on: a client that only checks it can connect (WPS's
    // pings) closes the moment it hears back, and its socket goes with it.
    ctx.process().await;
    sock.write_all(accepted).await?;
    let (read, name) = crate::mitm::sniff_tcp_name(&mut sock, target.port == 443, target.port == 80).await;
    ctx.sniffed_domain = name;
    if let Ok(Some(mut up)) = open(router, target, &ctx).await {
        if !early.is_empty() { up.write_all(&early).await?; }
        if !read.is_empty() { up.write_all(&read).await?; }
        relay(sock, up).await;
    }
    Ok(())
}

/// Connects via the router, logging failures; `Ok(None)` is a REJECT.
async fn open(router: &Router, target: &Target, ctx: &ConnInfo) -> Result<Option<BoxStream>> {
    let r = router.dispatch_with(target, ctx).await;
    if let Err(e) = &r {
        crate::util::warn_failed_connection(&target.to_string(), &format!("{e:#}"));
    }
    r
}

pub async fn http_conn(mut sock: TcpStream, router: Arc<Router>) -> Result<()> {
    let mut buf = Vec::with_capacity(4096);
    let head_end = loop {
        let mut tmp = [0u8; 4096];
        let n = sock.read(&mut tmp).await?;
        if n == 0 {
            return Ok(());
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(p) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break p + 4;
        }
        if buf.len() > MAX_HEAD {
            bail!("request head too large");
        }
    };
    let head = std::str::from_utf8(&buf[..head_end])?.to_string();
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
        let target = Target::parse_authority(uri, 443)?;
        if let Some(Intercept::Tls) = intercept_for(&router, &target) {
            let base = tcp_info(&sock, Proto::Https);
            base.process().await;   // before the reply, as in `open_after_name`
            sock.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n").await?;
            return crate::mitm::serve_tls(Prefixed::new(body, sock), router, target, base).await;
        }
        let ctx = tcp_info(&sock, Proto::Https).with_url(format!("https://{}/", target.host_str()));
        if names_first(&router, &target) {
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
    let target = Target::parse_authority(authority, 80)?;
    if !router.rewrites().is_empty() || router.http_capture() {
        let base = tcp_info(&sock, Proto::Http);
        return crate::mitm::serve_plain(sock, buf, router, target, base).await;
    }
    // One request per connection: a keep-alive client may switch hosts mid-connection.
    let mut out = format!("{method} {path} {version}\r\n");
    for line in lines.filter(|l| !l.is_empty()) {
        let name = line.split(':').next().unwrap_or_default().trim().to_ascii_lowercase();
        if !matches!(name.as_str(), "proxy-connection" | "proxy-authorization" | "connection" | "keep-alive") {
            out.push_str(line);
            out.push_str("\r\n");
        }
    }
    out.push_str("Connection: close\r\n\r\n");
    let ctx = tcp_info(&sock, Proto::Http).with_url(uri.to_string());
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
        // Destination -> outbound (None: rejected), and outbound -> its association.
        let mut routes: HashMap<String, Option<(String, crate::live::ConnMeta)>> = HashMap::new();
        let mut assocs: HashMap<String, mpsc::Sender<Packet>> = HashMap::new();
        let mut flows: HashMap<String, crate::live::UdpLive> = HashMap::new();
        let mut last_sent: HashMap<String, tokio::time::Instant> = HashMap::new();
        let mut udp_peer = None;
        let live_flows: Arc<Mutex<HashMap<String, Arc<crate::live::LiveConn>>>> = Arc::new(Mutex::new(HashMap::new()));
        let mut buf = vec![0u8; MAX_PACKET];
        let mut cleanup = tokio::time::interval(std::time::Duration::from_millis(250));
        loop {
            let (n, client) = tokio::select! {
                packet = relay.recv_from(&mut buf) => packet?,
                _ = cleanup.tick() => {
                    let closed: Vec<String> = flows.iter().filter(|(key, flow)| {
                        flow.is_closed() || last_sent.get(*key).is_some_and(|seen| seen.elapsed() >= std::time::Duration::from_secs(60))
                    }).map(|(key, _)| key.clone()).collect();
                    for key in closed {
                        routes.remove(&key);
                        flows.remove(&key);
                        last_sent.remove(&key);
                        live_flows.lock().unwrap().remove(&key);
                    }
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
            if flows.get(&key).is_some_and(|flow| flow.is_closed()) {
                flows.remove(&key);
                live_flows.lock().unwrap().remove(&key);
                last_sent.remove(&key);
                routes.remove(&key);
            }
            if !flows.contains_key(&key) && flows.len() >= MAX_UDP_FLOWS {
                warn!("SOCKS5 UDP association reached {MAX_UDP_FLOWS} active destinations; dropping {target}");
                continue;
            }
            let payload = pkt[3 + off..].to_vec();
            crate::stats::add_up(payload.len());
            let outbound = match routes.get(&key) {
                Some(o) => o.clone(),
                None => {
                    let proto = if target.port == 443 { Proto::Quic } else { Proto::Udp };
                    let ctx = ConnInfo::new(proto, Some(client), in_port, bound.port());
                    let o = match router.route_udp_decision_with(&target, &ctx).await {
                        Ok(o) => o.map(|d| (d.outbound.clone(), router.udp_meta(&target, &ctx, &d))),
                        Err(e) => {
                            warn!("UDP {target}: {e:#}");
                            continue;
                        }
                    };
                    if routes.len() > MAX_UDP_FLOWS {
                        routes.clear();
                    }
                    routes.insert(key.clone(), o.clone());
                    o
                }
            };
            let Some((outbound, meta)) = outbound else { continue };
            let packet = Packet { addr: target, data: payload };
            let payload_len = packet.data.len();
            if let Some(tx) = assocs.get(&outbound).filter(|tx| !tx.is_closed()) {
                if tx.send(packet).await.is_ok() {
                    let flow = flows.entry(key.clone()).or_insert_with(|| {
                        let flow = crate::live::UdpLive::new(meta.clone());
                        live_flows.lock().unwrap().insert(key.clone(), flow.0.clone());
                        flow
                    });
                    flow.add(payload_len, 0);
                    last_sent.insert(key, tokio::time::Instant::now());
                }
                continue;
            }
            let UdpPipe { tx, mut rx } = match router.open_udp(&outbound, &packet.addr).await {
                Ok(p) => p,
                Err(e) => {
                    warn!("UDP {} via {outbound}: {e:#}", packet.addr);
                    continue;
                }
            };
            if tx.send(packet).await.is_err() { continue; }
            let flow = flows.entry(key.clone()).or_insert_with(|| {
                let flow = crate::live::UdpLive::new(meta);
                live_flows.lock().unwrap().insert(key.clone(), flow.0.clone());
                flow
            });
            flow.add(payload_len, 0);
            last_sent.insert(key, tokio::time::Instant::now());
            assocs.insert(outbound, tx);
            let relay = relay.clone();
            let live_flows = live_flows.clone();
            tokio::spawn(async move {
                while let Some(p) = rx.recv().await {
                    if live_flows.lock().unwrap().get(&p.addr.to_string()).is_some_and(|flow| flow.is_closed()) {
                        continue;
                    }
                    crate::stats::add_down(p.data.len());
                    if let Some(flow) = live_flows.lock().unwrap().get(&p.addr.to_string()) {
                        flow.add(0, p.data.len());
                    }
                    let mut out = vec![0u8, 0, 0];
                    if p.addr.write_socks_addr(&mut out).is_err() {
                        continue;
                    }
                    out.extend_from_slice(&p.data);
                    let _ = relay.send_to(&out, client).await;
                }
            });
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

pub async fn socks5_conn(mut sock: TcpStream, router: Arc<Router>) -> Result<()> {
    let mut hdr = [0u8; 2];
    sock.read_exact(&mut hdr).await?;
    if hdr[0] != 5 {
        bail!("not SOCKS5");
    }
    let mut methods = vec![0u8; hdr[1] as usize];
    sock.read_exact(&mut methods).await?;
    if !methods.contains(&0) {
        sock.write_all(&[5, 0xff]).await?;
        bail!("client requires authentication");
    }
    sock.write_all(&[5, 0]).await?;

    let mut req = [0u8; 4];
    sock.read_exact(&mut req).await?;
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
    if req[1] == 3 {
        return socks5_udp_associate(sock, router).await;
    }
    if req[1] != 1 {
        sock.write_all(&[5, 7, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
        bail!("unsupported SOCKS command {} (only CONNECT and UDP ASSOCIATE)", req[1]);
    }
    let target = Target::new(&host, port);
    if let Some(kind) = intercept_for(&router, &target) {
        let base = tcp_info(&sock, if matches!(kind, Intercept::Tls) { Proto::Https } else { Proto::Http });
        base.process().await;   // before the reply, as in `open_after_name`
        sock.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
        return match kind {
            Intercept::Tls => crate::mitm::serve_tls(sock, router, target, base).await,
            Intercept::PlainHttp => crate::mitm::serve_plain(sock, Vec::new(), router, target, base).await,
        };
    }
    if names_first(&router, &target) {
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
    use super::*;
    use std::time::Duration;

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
        assert!(crate::conns::recent().iter().any(|c| c.target == "203.0.113.9:443" && c.rule == "GUARD,chatgpt"),
                "the guard judged it by the name");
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
