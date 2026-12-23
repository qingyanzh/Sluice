//! Hysteria2 client (TCP): QUIC + an HTTP/3 `POST /auth`, then one bidirectional QUIC
//! stream per proxied connection. One QUIC connection per server is shared and rebuilt
//! when it dies.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use bytes::Bytes;
use log::{debug, info};
use quinn::crypto::rustls::QuicClientConfig;
use rand::{Rng, RngCore};
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio::sync::Mutex;

use crate::proxy::trojan::quic_tls_config;
use crate::udp::{pipe_pair, Packet, UdpPipe};
use crate::util::{resolve_proxy, udp_socket_std, BoxStream, Target};

const TCP_REQUEST: u64 = 0x401;
const AUTH_OK: u16 = 233;

/// Hysteria 2's choice after auth: Brutal at `min(up, server rx)` (or `up` when the server
/// names no limit) if we have an upload rate and the server did not ask for `auto`.
fn brutal_rate(up_bps: u64, server_rx: Option<&str>) -> Option<u64> {
    if up_bps == 0 {
        return None;
    }
    match server_rx.map(str::trim) {
        Some("auto") => None,
        Some(rx) => match rx.parse::<u64>() {
            Ok(rx) if rx > 0 => Some(up_bps.min(rx)),
            _ => Some(up_bps),
        },
        None => Some(up_bps),
    }
}

pub fn put_varint(out: &mut Vec<u8>, v: u64) {
    match v {
        0..=0x3f => out.push(v as u8),
        0x40..=0x3fff => out.extend_from_slice(&(v as u16 | 0x4000).to_be_bytes()),
        0x4000..=0x3fff_ffff => out.extend_from_slice(&(v as u32 | 0x8000_0000).to_be_bytes()),
        _ => out.extend_from_slice(&(v | 0xc000_0000_0000_0000).to_be_bytes()),
    }
}

pub async fn read_varint<R: AsyncRead + Unpin>(r: &mut R) -> std::io::Result<u64> {
    let first = r.read_u8().await?;
    let len = 1usize << (first >> 6);
    let mut v = (first & 0x3f) as u64;
    for _ in 1..len {
        v = (v << 8) | r.read_u8().await? as u64;
    }
    Ok(v)
}

fn padding_string() -> String {
    const CHARS: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    let mut rng = rand::thread_rng();
    let n = rng.gen_range(64..512);
    (0..n).map(|_| CHARS[rng.gen_range(0..CHARS.len())] as char).collect()
}

fn tcp_request(target: &Target) -> Vec<u8> {
    let addr = target.to_string();
    let mut rng = rand::thread_rng();
    let mut pad = vec![0u8; rng.gen_range(64..512)];
    rng.fill_bytes(&mut pad);
    let mut req = Vec::with_capacity(16 + addr.len() + pad.len());
    put_varint(&mut req, TCP_REQUEST);
    put_varint(&mut req, addr.len() as u64);
    req.extend_from_slice(addr.as_bytes());
    put_varint(&mut req, pad.len() as u64);
    req.extend(pad);
    req
}

async fn tcp_response<R: AsyncRead + Unpin>(recv: &mut R, target: &Target) -> Result<()> {
    let status = recv.read_u8().await?;
    let msg_len = read_varint(recv).await?;
    // Keep a bounded error preview, but consume the whole message before its padding.
    let mut msg = vec![0u8; msg_len.min(4096) as usize];
    recv.read_exact(&mut msg).await?;
    let remaining = msg_len - msg.len() as u64;
    if tokio::io::copy(&mut (&mut *recv).take(remaining), &mut tokio::io::sink()).await? != remaining {
        bail!("hysteria2: truncated response message");
    }
    let pad_len = read_varint(recv).await?;
    if tokio::io::copy(&mut (&mut *recv).take(pad_len), &mut tokio::io::sink()).await? != pad_len {
        bail!("hysteria2: truncated response padding");
    }
    if status != 0 {
        return Err(crate::connection_failure::Failure::new(crate::connection_failure::Code::Failed, crate::connection_failure::Stage::Target)
            .error(format!("hysteria2 server refused {target}: {}", String::from_utf8_lossy(&msg))));
    }
    Ok(())
}

/// Parses a QUIC varint from the front of `b`; returns it and its length.
fn get_varint(b: &[u8]) -> Option<(u64, usize)> {
    let first = *b.first()?;
    let len = 1usize << (first >> 6);
    let mut v = (first & 0x3f) as u64;
    for i in 1..len {
        v = (v << 8) | *b.get(i)? as u64;
    }
    Some((v, len))
}

/// UDP datagram: `session(u32) packet(u16) frag_id(u8) frag_count(u8) addr_len(varint) addr payload`.
struct Datagram<'a> {
    session: u32,
    packet: u16,
    frag_id: u8,
    frag_count: u8,
    addr: &'a [u8],
    payload: &'a [u8],
}

fn parse_datagram(b: &[u8]) -> Option<Datagram<'_>> {
    let session = u32::from_be_bytes(b.get(..4)?.try_into().ok()?);
    let packet = u16::from_be_bytes(b.get(4..6)?.try_into().ok()?);
    let (frag_id, frag_count) = (*b.get(6)?, *b.get(7)?);
    let (alen, n) = get_varint(b.get(8..)?)?;
    let start = 8 + n + alen as usize;
    Some(Datagram { session, packet, frag_id, frag_count, addr: b.get(8 + n..start)?, payload: b.get(start..)? })
}

/// Splits one UDP packet into datagrams no larger than `max`.
fn build_datagrams(session: u32, packet: u16, target: &str, payload: &[u8], max: usize) -> Vec<Bytes> {
    let mut head = Vec::with_capacity(16 + target.len());
    head.extend_from_slice(&session.to_be_bytes());
    head.extend_from_slice(&packet.to_be_bytes());
    head.extend_from_slice(&[0, 1]);
    put_varint(&mut head, target.len() as u64);
    head.extend_from_slice(target.as_bytes());
    if payload.is_empty() {
        return if head.len() <= max { vec![Bytes::from(head)] } else { Vec::new() };
    }
    let Some(room) = max.checked_sub(head.len()).filter(|room| *room > 0) else { return Vec::new() };
    if payload.len() > crate::udp::MAX_PACKET || payload.len().div_ceil(room) > 255 {
        return Vec::new();
    }
    let chunks: Vec<&[u8]> = payload.chunks(room).collect();
    let count = chunks.len() as u8;
    chunks
        .iter()
        .enumerate()
        .map(|(i, c)| {
            let mut d = head.clone();
            d[6] = i as u8;
            d[7] = count;
            d.extend_from_slice(c);
            Bytes::from(d)
        })
        .collect()
}

/// Routes incoming datagrams of one connection to their UDP sessions.
#[derive(Default)]
struct UdpDemux {
    sessions: parking_lot::Mutex<HashMap<u32, tokio::sync::mpsc::Sender<Packet>>>,
    next: AtomicU32,
}

async fn demux_loop(conn: quinn::Connection, demux: Arc<UdpDemux>) {
    let mut partial = crate::udp::DatagramFragments::default();
    while let Ok(raw) = conn.read_datagram().await {
        let Some(d) = parse_datagram(&raw) else { continue };
        let tx = demux.sessions.lock().get(&d.session).cloned();
        let Some(tx) = tx.filter(|tx| !tx.is_closed()) else { continue };
        let Some(addr) = std::str::from_utf8(d.addr).ok().and_then(|a| Target::parse_authority(a, 0).ok()) else { continue };
        if let Some(packet) = partial.feed((d.session, d.packet), d.frag_id, d.frag_count, addr, d.payload, std::time::Instant::now()) {
            let _ = tx.try_send(packet);
        }
    }
}

type H3Driver = h3::client::Connection<h3_quinn::Connection, Bytes>;
type H3Sender = h3::client::SendRequest<h3_quinn::OpenStreams, Bytes>;

/// An authenticated connection. The h3 handles are never used again but must stay
/// alive: dropping the last `SendRequest` closes the QUIC connection.
struct Live {
    conn: quinn::Connection,
    udp: Arc<UdpDemux>,
    _endpoint: quinn::Endpoint,
    _h3: (H3Driver, H3Sender),
}

pub struct Hy2Server {
    server: String,
    port: u16,
    password: String,
    sni: String,
    obfs: Option<String>,
    /// Port hopping: (all server ports, hop interval); `None` uses `port` only.
    hop: Option<(Vec<u16>, Duration)>,
    client_config: quinn::ClientConfig,
    up_bps: u64,
    down_bps: u64,
    live: Mutex<Option<Live>>,
}

impl Hy2Server {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        server: String,
        port: u16,
        password: String,
        sni: Option<String>,
        skip_cert_verify: bool,
        obfs: Option<String>,
        ports: Option<String>,
        hop_interval: Option<u64>,
        check: &crate::proxy::server_check::ServerCheck,
    ) -> Result<Self> {
        let hop = match ports {
            Some(spec) => Some((crate::proxy::udphop::parse_ports(&spec)?, hop_interval.map_or(crate::proxy::udphop::DEFAULT_INTERVAL, Duration::from_secs))),
            None => None,
        };
        let mut tls = quic_tls_config(skip_cert_verify, b"h3")?;
        check.apply(&mut tls, skip_cert_verify)?;
        tls.enable_sni = !crate::transport::sni_off(sni.as_deref());
        let mut client_config = quinn::ClientConfig::new(Arc::new(QuicClientConfig::try_from(tls)?));
        let mut transport = quinn::TransportConfig::default();
        transport.keep_alive_interval(Some(Duration::from_secs(10)));
        transport.max_idle_timeout(Some(Duration::from_secs(30).try_into()?));
        client_config.transport_config(Arc::new(transport));
        let sni = sni.filter(|name| !crate::transport::sni_off(Some(name))).unwrap_or_else(|| server.clone());
        Ok(Hy2Server { server, port, password, sni, obfs, hop, client_config, up_bps: 0, down_bps: 0, live: Mutex::new(None) })
    }

    /// The node's `up` and `down` in bytes per second; 0 leaves each to the other side.
    pub fn with_bandwidth(mut self, up_bps: u64, down_bps: u64) -> Self {
        self.up_bps = up_bps;
        self.down_bps = down_bps;
        self
    }

    pub fn isolated(&self) -> Arc<Self> {
        Arc::new(Self {
            server: self.server.clone(),
            port: self.port,
            password: self.password.clone(),
            sni: self.sni.clone(),
            obfs: self.obfs.clone(),
            hop: self.hop.clone(),
            client_config: self.client_config.clone(),
            up_bps: self.up_bps,
            down_bps: self.down_bps,
            live: Mutex::new(None),
        })
    }

    pub fn hopping(&self) -> bool {
        self.hop.is_some()
    }

    async fn dial(&self) -> Result<Live> {
        let addr = *resolve_proxy(&self.server, self.port).await?.first().ok_or_else(|| anyhow!("{}: no address", self.server))?;
        let supplied = crate::quic_pipe::take()?;
        let endpoint = if let Some(pipe) = supplied {
            let mut socket: Arc<dyn quinn::AsyncUdpSocket> = match &self.hop {
                None => crate::quic_pipe::DatagramSocket::new(pipe, addr, Target::new(&self.server, self.port)),
                Some((ports, interval)) => {
                    // A relay association addresses each packet independently.
                    // Unlike a physical UDP socket, it keeps one receive queue
                    // while each destination-port change creates a new relay flow.
                    let socket = crate::quic_pipe::DatagramSocket::hopping(pipe, addr, Target::new(&self.server, self.port));
                    let make: crate::proxy::udphop::MakeSocket = Box::new(move || Ok(socket.clone()));
                    Arc::new(crate::proxy::udphop::UdpHop::new(make, addr, ports.clone(), *interval)?)
                }
            };
            if let Some(password) = &self.obfs {
                socket = Arc::new(crate::proxy::salamander::Salamander::new(socket, password));
            }
            quinn::Endpoint::new_with_abstract_socket(quinn::EndpointConfig::default(), None, socket, Arc::new(quinn::TokioRuntime))?
        } else if self.obfs.is_none() && self.hop.is_none() {
            quinn::Endpoint::new(quinn::EndpointConfig::default(), None, udp_socket_std(&addr)?, Arc::new(quinn::TokioRuntime))?
        } else {
            use quinn::Runtime;
            // Salamander sits above the hop socket, so obfuscation is independent of the port.
            let mut sock: Arc<dyn quinn::AsyncUdpSocket> = match &self.hop {
                None => quinn::TokioRuntime.wrap_udp_socket(udp_socket_std(&addr)?)?,
                Some((ports, interval)) => {
                    let binding = crate::util::binding();
                    let make = Box::new(move || quinn::TokioRuntime.wrap_udp_socket(crate::util::in_binding(binding.clone(), || udp_socket_std(&addr))?));
                    Arc::new(crate::proxy::udphop::UdpHop::new(make, addr, ports.clone(), *interval)?)
                }
            };
            if let Some(pw) = &self.obfs {
                sock = Arc::new(crate::proxy::salamander::Salamander::new(sock, pw));
            }
            quinn::Endpoint::new_with_abstract_socket(quinn::EndpointConfig::default(), None, sock, Arc::new(quinn::TokioRuntime))?
        };
        // BBR until the server answers; Brutal at the agreed rate if we have an upload rate.
        let congestion = Arc::new(crate::proxy::brutal::SwitchConfig::new(self.up_bps));
        let mut client_config = self.client_config.clone();
        let mut transport = quinn::TransportConfig::default();
        transport.keep_alive_interval(Some(Duration::from_secs(10)));
        transport.max_idle_timeout(Some(Duration::from_secs(30).try_into()?));
        transport.congestion_controller_factory(congestion.clone());
        client_config.transport_config(Arc::new(transport));
        let conn = tokio::time::timeout(Duration::from_secs(10), endpoint.connect_with(client_config, addr, &self.sni)?)
            .await
            .map_err(|elapsed| anyhow::Error::new(elapsed).context(format!("QUIC handshake with {addr} timed out")))?
            .context("QUIC handshake")?;

        let (mut driver, mut sender) = h3::client::new(h3_quinn::Connection::new(conn.clone())).await?;
        crate::util::note_udp_reply(&conn.remote_address());
        let req = http::Request::builder()
            .method("POST")
            .uri("https://hysteria/auth")
            .header("Hysteria-Auth", &self.password)
            .header("Hysteria-CC-RX", self.down_bps.to_string())
            .header("Hysteria-Padding", padding_string())
            .body(())?;
        let auth = async {
            let mut stream = sender.send_request(req).await?;
            stream.finish().await?;
            let response = stream.recv_response().await?;
            let rx = response.headers().get("Hysteria-CC-RX").and_then(|v| v.to_str().ok()).map(str::to_string);
            Ok::<_, anyhow::Error>((response.status().as_u16(), rx))
        };
        let status = tokio::select! {
            r = auth => r?,
            e = driver.wait_idle() => bail!("HTTP/3 connection closed during auth: {e}"),
        };
        let (status, server_rx) = status;
        if status != AUTH_OK {
            return Err(crate::connection_failure::Failure::new(crate::connection_failure::Code::Authentication, crate::connection_failure::Stage::Node)
                .error(format!("hysteria2 auth rejected (HTTP {status}): wrong password?")));
        }
        if let Some(rate) = brutal_rate(self.up_bps, server_rx.as_deref()) {
            congestion.brutal.rate.store(rate, std::sync::atomic::Ordering::Relaxed);
            congestion.use_brutal.store(true, std::sync::atomic::Ordering::Relaxed);
        }
        info!("hysteria2 connected to {}:{}", self.server, self.port);
        let udp = Arc::new(UdpDemux::default());
        tokio::spawn(demux_loop(conn.clone(), udp.clone()));
        Ok(Live { conn, udp, _endpoint: endpoint, _h3: (driver, sender) })
    }

    /// The shared connection, dialing a new one if there is none or it has closed.
    async fn current(&self) -> Result<(quinn::Connection, Arc<UdpDemux>)> {
        let mut live = self.live.lock().await;
        if let Some(l) = live.as_ref().filter(|l| l.conn.close_reason().is_none()) {
            return Ok((l.conn.clone(), l.udp.clone()));
        }
        if live.is_some() {
            debug!("hysteria2 connection to {} is gone; reconnecting", self.server);
        }
        let l = self.dial().await?;
        let pair = (l.conn.clone(), l.udp.clone());
        *live = Some(l);
        Ok(pair)
    }

    async fn open_bi(&self) -> Result<(quinn::SendStream, quinn::RecvStream)> {
        let (conn, _) = self.current().await?;
        match conn.open_bi().await {
            Ok(pair) => Ok(pair),
            Err(_) => {
                conn.close(0u32.into(), b"");
                Ok(self.current().await?.0.open_bi().await?)
            }
        }
    }

    /// UDP rides QUIC datagrams, demultiplexed by session id.
    /// Full-cone: every datagram names its destination, and replies their source.
    pub async fn open_udp(&self) -> Result<UdpPipe> {
        let (conn, demux) = self.current().await?;
        if conn.max_datagram_size().is_none() {
            bail!("hysteria2 server does not support UDP (QUIC datagrams disabled)");
        }
        let session = demux.next.fetch_add(1, Ordering::Relaxed).wrapping_add(1);
        let (in_tx, mut in_rx) = tokio::sync::mpsc::channel(256);
        demux.sessions.lock().insert(session, in_tx);
        let (app, mut side) = pipe_pair();
        tokio::spawn(async move {
            let mut packet: u16 = 0;
            loop {
                tokio::select! {
                    _ = conn.closed() => break,
                    _ = side.tx.closed() => break,
                    p = side.rx.recv() => match p {
                        Some(p) => {
                            let max = conn.max_datagram_size().unwrap_or(1200);
                            for d in build_datagrams(session, packet, &p.addr.to_string(), &p.data, max) {
                                let _ = conn.send_datagram(d);
                            }
                            packet = packet.wrapping_add(1);
                        }
                        None => break,
                    },
                    p = in_rx.recv() => match p {
                        Some(p) => if side.tx.send(p).await.is_err() { break },
                        None => break,
                    },
                }
            }
            demux.sessions.lock().remove(&session);
        });
        Ok(app)
    }

    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        let (mut send, mut recv) = self.open_bi().await?;
        send.write_all(&tcp_request(target)).await?;
        tcp_response(&mut recv, target).await?;
        Ok(Box::new(tokio::io::join(recv, send)))
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn outgoing_fragments_never_truncate_or_exceed_the_capacity() {
        let header = super::build_datagrams(1, 1, "example.com:53", b"", 1200)[0].len();
        assert_eq!(super::build_datagrams(1, 1, "example.com:53", b"", header).len(), 1);
        assert!(super::build_datagrams(1, 1, "example.com:53", b"x", header).is_empty());
        assert!(super::build_datagrams(1, 1, "example.com:53", &[0; 256], header + 1).is_empty());
        assert!(super::build_datagrams(1, 1, "example.com:53", &vec![0; crate::udp::MAX_PACKET + 1], 1200).is_empty());
    }

    #[tokio::test]
    async fn udp_sessions_close_with_the_connection_or_the_application_receiver() {
        let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let mut tls = rustls::ServerConfig::builder_with_provider(std::sync::Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![cert.cert.der().clone()], rustls::pki_types::PrivatePkcs8KeyDer::from(cert.key_pair.serialize_der()).into())
            .unwrap();
        tls.alpn_protocols = vec![b"h3".to_vec()];
        let config = quinn::ServerConfig::with_crypto(std::sync::Arc::new(quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap()));
        let (network, endpoint) = crate::quic_pipe::test_server(config).unwrap();
        let (peer_tx, peer_rx) = tokio::sync::oneshot::channel();
        let peer_task = tokio::spawn(async move {
            let conn = endpoint.accept().await.unwrap().await.unwrap();
            let mut http = h3::server::Connection::<_, bytes::Bytes>::new(h3_quinn::Connection::new(conn.clone())).await.unwrap();
            let request = http.accept().await.unwrap().unwrap();
            let (_, mut stream) = request.resolve_request().await.unwrap();
            while stream.recv_data().await.unwrap().is_some() {}
            stream.send_response(http::Response::builder().status(233).body(()).unwrap()).await.unwrap();
            stream.finish().await.unwrap();
            peer_tx.send(conn.clone()).unwrap();
            tokio::select! { _ = conn.closed() => {}, _ = http.accept() => {} }
        });
        let server =
            super::Hy2Server::new("127.0.0.1".into(), 4444, "secret".into(), Some("localhost".into()), true, None, None, None, &Default::default()).unwrap();
        let pipe = tokio::time::timeout(std::time::Duration::from_secs(2), crate::quic_pipe::through(network, server.open_udp())).await.unwrap().unwrap();
        let peer = peer_rx.await.unwrap();
        let (_, demux) = server.current().await.unwrap();
        let super::UdpPipe { tx, rx } = pipe;
        drop(rx);
        tokio::time::timeout(std::time::Duration::from_secs(2), async {
            while !demux.sessions.lock().is_empty() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("closing the receiver removes its UDP session even while the sender exists");
        drop(tx);
        let mut pipe = server.open_udp().await.unwrap();
        peer.close(0u32.into(), b"test complete");
        assert!(tokio::time::timeout(std::time::Duration::from_secs(2), pipe.rx.recv()).await.unwrap().is_none());
        assert!(demux.sessions.lock().is_empty());
        peer_task.await.unwrap();
    }

    #[tokio::test]
    async fn large_response_messages_are_consumed_without_losing_the_payload_boundary() {
        use tokio::io::AsyncReadExt;
        let target = super::Target::new("example.test", 443);
        let mut wire = vec![0];
        super::put_varint(&mut wire, 5000);
        wire.extend_from_slice(&vec![b'x'; 5000]);
        super::put_varint(&mut wire, 3);
        wire.extend_from_slice(b"padpayload");
        let mut reader = wire.as_slice();
        super::tcp_response(&mut reader, &target).await.unwrap();
        let mut payload = Vec::new();
        reader.read_to_end(&mut payload).await.unwrap();
        assert_eq!(payload, b"payload");
        wire[0] = 1;
        let error = super::tcp_response(&mut wire.as_slice(), &target).await.unwrap_err().to_string();
        assert!(error.contains("refused"));
        assert!(error.len() < 4200, "only a bounded error preview is retained");
        for truncated in [&wire[..100], &wire[..5004]] {
            assert!(super::tcp_response(&mut &truncated[..], &target).await.is_err());
        }
    }

    #[test]
    fn uploads_use_brutal_only_with_an_up_rate_and_no_auto_from_the_server() {
        assert_eq!(super::brutal_rate(0, Some("100")), None, "no up rate: BBR");
        assert_eq!(super::brutal_rate(1000, Some("auto")), None, "the server asked for BBR");
        assert_eq!(super::brutal_rate(1000, Some("400")), Some(400), "never faster than the server receives");
        assert_eq!(super::brutal_rate(1000, Some("0")), Some(1000));
        assert_eq!(super::brutal_rate(1000, None), Some(1000));
        let (_, def) = crate::config::parse_proxy("H = hysteria2, h.example, 443, password=p, up=50, down=200").unwrap();
        assert!(def.to_line("H").contains("up=50, down=200"), "{}", def.to_line("H"));
    }

    use super::*;

    #[tokio::test]
    async fn varints() {
        for v in [0u64, 37, 63, 64, 0x401, 16383, 16384, 1 << 29, (1 << 30) + 5, 1 << 40] {
            let mut b = Vec::new();
            put_varint(&mut b, v);
            assert_eq!(read_varint(&mut &b[..]).await.unwrap(), v);
        }
        let mut b = Vec::new();
        put_varint(&mut b, 0x401);
        assert_eq!(b, [0x44, 0x01]);
    }

    #[test]
    fn datagram_fragments() {
        let payload: Vec<u8> = (0..3000u32).map(|i| i as u8).collect();
        let ds = build_datagrams(7, 9, "1.1.1.1:53", &payload, 1200);
        assert!(ds.len() == 3 && ds.iter().all(|d| d.len() <= 1200));
        let mut joined = Vec::new();
        for (i, d) in ds.iter().enumerate() {
            let p = parse_datagram(d).unwrap();
            assert_eq!((p.session, p.packet, p.frag_id, p.frag_count), (7, 9, i as u8, 3));
            joined.extend_from_slice(p.payload);
        }
        assert_eq!(joined, payload);
    }

    #[test]
    fn request_layout() {
        let req = tcp_request(&Target::new("example.com", 443));
        assert_eq!(&req[..3], &[0x44, 0x01, 15]);
        assert_eq!(&req[3..18], b"example.com:443");
    }
}
