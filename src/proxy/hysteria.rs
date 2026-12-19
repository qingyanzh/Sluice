//! Hysteria v1 client (protocol version 3, apernet/hysteria v1.x `core/cs`).
//!
//! One QUIC connection per server (ALPN `hysteria` unless configured), rebuilt when it
//! dies. Its first stream is the control stream: the client sends the version byte and
//! `clientHello{send_bps u64, recv_bps u64, auth_len u16, auth}`, the server answers
//! `serverHello{ok u8, send_bps u64, recv_bps u64, msg_len u16, msg}`, and the stream
//! stays open for the life of the connection. Every proxied TCP connection is a new
//! stream that starts with `clientRequest{udp u8, host_len u16, host, port u16}` and is
//! answered with `serverResponse{ok u8, udp_session u32, msg_len u16, msg}`. A UDP
//! session is a request with `udp = 1` whose stream is held open while the session
//! lives; its packets are QUIC datagrams `udpMessage{session u32, host_len u16, host,
//! port u16, msg_id u16, frag_id u8, frag_count u8, data_len u16, data}`. All integers
//! are big-endian. Both ends send with Brutal (`crate::proxy::brutal`): the server at the
//! client's `recv_bps`, this client at `send_bps` until the server's hello names its own
//! receive rate, then at that.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU16, Ordering};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use bytes::Bytes;
use log::{debug, info};
use quinn::crypto::rustls::QuicClientConfig;
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio::sync::Mutex;

use crate::proxy::salamander::{Salamander, Scheme};
use crate::proxy::trojan::quic_tls_config;
use crate::udp::{pipe_pair, Packet, UdpPipe};
use crate::util::{resolve_proxy, udp_socket_std, BoxStream, Host, Target};

const PROTOCOL_VERSION: u8 = 3;
pub const DEFAULT_ALPN: &str = "hysteria";
/// Bytes per second in one Mbps, as Hysteria's `up_mbps` / `down_mbps` count it.
pub const MBPS: u64 = 125_000;

pub(crate) fn rate_bps(mbps: u64) -> Result<u64> {
    mbps.checked_mul(MBPS).ok_or_else(|| anyhow!("hysteria bandwidth exceeds the supported range"))
}
const TIMEOUT: Duration = Duration::from_secs(10);

fn put_str(out: &mut Vec<u8>, s: &[u8]) {
    out.extend_from_slice(&(s.len().min(u16::MAX as usize) as u16).to_be_bytes());
    out.extend_from_slice(&s[..s.len().min(u16::MAX as usize)]);
}

fn client_hello(send_bps: u64, recv_bps: u64, auth: &[u8]) -> Vec<u8> {
    let mut out = vec![PROTOCOL_VERSION];
    out.extend_from_slice(&send_bps.to_be_bytes());
    out.extend_from_slice(&recv_bps.to_be_bytes());
    put_str(&mut out, auth);
    out
}

/// `host` as the server resolves it: a name, or an address without brackets.
fn host_text(target: &Target) -> String {
    match &target.host {
        Host::Domain(d) => d.clone(),
        Host::Ip(ip) => ip.to_string(),
    }
}

fn client_request(udp: bool, target: Option<&Target>) -> Vec<u8> {
    let mut out = vec![udp as u8];
    match target {
        Some(t) => {
            put_str(&mut out, host_text(t).as_bytes());
            out.extend_from_slice(&t.port.to_be_bytes());
        }
        None => {
            put_str(&mut out, b"");
            out.extend_from_slice(&0u16.to_be_bytes());
        }
    }
    out
}

async fn read_message<R: AsyncRead + Unpin>(r: &mut R) -> Result<String> {
    let len = r.read_u16().await? as usize;
    let mut msg = vec![0u8; len];
    r.read_exact(&mut msg).await?;
    Ok(String::from_utf8_lossy(&msg).into_owned())
}

/// Upstream's transport defaults: a 20 s idle timeout with keep-alives every 8 s, receive
/// windows sized for fast links (15 MB per connection, 6 MB per stream), and Brutal.
fn transport(brutal: Arc<crate::proxy::brutal::BrutalConfig>) -> Result<quinn::TransportConfig> {
    let mut transport = quinn::TransportConfig::default();
    transport.keep_alive_interval(Some(Duration::from_secs(8)));
    transport.max_idle_timeout(Some(Duration::from_secs(20).try_into()?));
    transport.receive_window(quinn::VarInt::from_u32(15_728_640));
    transport.stream_receive_window(quinn::VarInt::from_u32(6_291_456));
    // Hysteria v1's old quic-go fragments only when the peer's advertised limit rejects
    // a message. Keep room in a minimum-sized QUIC packet without shrinking the queue
    // that must hold all fragments until the receive task can consume them.
    transport.datagram_receive_frame_size(Some(quinn::VarInt::from_u32(1100)));
    transport.congestion_controller_factory(brutal);
    Ok(transport)
}

/// `(ok, server's receive rate, message)` of a `serverHello`.
async fn read_server_hello<R: AsyncRead + Unpin>(r: &mut R) -> Result<(bool, u64, String)> {
    let ok = r.read_u8().await? != 0;
    let _send = r.read_u64().await?;
    let recv = r.read_u64().await?;
    Ok((ok, recv, read_message(r).await?))
}

/// `(ok, udp session, message)` of a `serverResponse`.
async fn read_server_response<R: AsyncRead + Unpin>(r: &mut R) -> Result<(bool, u32, String)> {
    let ok = r.read_u8().await? != 0;
    let session = r.read_u32().await?;
    Ok((ok, session, read_message(r).await?))
}

struct UdpMessage {
    session: u32,
    host: String,
    port: u16,
    msg_id: u16,
    frag_id: u8,
    frag_count: u8,
    data: Vec<u8>,
}

fn header_size(host: &str) -> usize {
    4 + 2 + host.len() + 2 + 2 + 1 + 1 + 2
}

fn encode_message(session: u32, host: &str, port: u16, msg_id: u16, frag_id: u8, frag_count: u8, data: &[u8]) -> Bytes {
    let mut out = Vec::with_capacity(header_size(host) + data.len());
    out.extend_from_slice(&session.to_be_bytes());
    put_str(&mut out, host.as_bytes());
    out.extend_from_slice(&port.to_be_bytes());
    out.extend_from_slice(&msg_id.to_be_bytes());
    out.extend_from_slice(&[frag_id, frag_count]);
    out.extend_from_slice(&(data.len() as u16).to_be_bytes());
    out.extend_from_slice(data);
    Bytes::from(out)
}

fn parse_message(b: &[u8]) -> Option<UdpMessage> {
    let session = u32::from_be_bytes(b.get(..4)?.try_into().ok()?);
    let host_len = u16::from_be_bytes(b.get(4..6)?.try_into().ok()?) as usize;
    let host = std::str::from_utf8(b.get(6..6 + host_len)?).ok()?.to_string();
    let mut at = 6 + host_len;
    let port = u16::from_be_bytes(b.get(at..at + 2)?.try_into().ok()?);
    let msg_id = u16::from_be_bytes(b.get(at + 2..at + 4)?.try_into().ok()?);
    let (frag_id, frag_count) = (*b.get(at + 4)?, *b.get(at + 5)?);
    let data_len = u16::from_be_bytes(b.get(at + 6..at + 8)?.try_into().ok()?) as usize;
    at += 8;
    Some(UdpMessage { session, host, port, msg_id, frag_id, frag_count, data: b.get(at..at + data_len)?.to_vec() })
}

/// One UDP packet as datagrams of at most `max` bytes. Unfragmented messages carry
/// `msg_id` 0 and `frag_count` 1; fragments share a non-zero `msg_id`.
fn build_messages(session: u32, target: &Target, payload: &[u8], max: usize, msg_id: u16) -> Vec<Bytes> {
    let host = host_text(target);
    let head = header_size(&host);
    if payload.len() > crate::udp::MAX_PACKET || head > max {
        return Vec::new();
    }
    if head + payload.len() <= max {
        return vec![encode_message(session, &host, target.port, 0, 0, 1, payload)];
    }
    let Some(room) = max.checked_sub(head).filter(|room| *room > 0) else { return Vec::new() };
    if payload.len() > crate::udp::MAX_PACKET || payload.len().div_ceil(room) > 255 {
        return Vec::new();
    }
    let chunks: Vec<&[u8]> = payload.chunks(room).collect();
    let count = chunks.len() as u8;
    let id = msg_id.max(1);
    chunks.iter().enumerate().map(|(i, c)| encode_message(session, &host, target.port, id, i as u8, count, c)).collect()
}

/// Routes incoming datagrams of one connection to their UDP sessions.
#[derive(Default)]
struct UdpDemux {
    sessions: parking_lot::Mutex<HashMap<u32, tokio::sync::mpsc::Sender<Packet>>>,
}

async fn demux_loop(conn: quinn::Connection, demux: Arc<UdpDemux>) {
    let mut partial = crate::udp::DatagramFragments::default();
    while let Ok(raw) = conn.read_datagram().await {
        let Some(m) = parse_message(&raw) else { continue };
        let tx = demux.sessions.lock().get(&m.session).cloned();
        let Some(tx) = tx.filter(|tx| !tx.is_closed()) else { continue };
        if let Some(packet) = partial.feed((m.session, m.msg_id), m.frag_id, m.frag_count, Target::new(&m.host, m.port), &m.data, std::time::Instant::now()) {
            let _ = tx.try_send(packet);
        }
    }
}

/// An authenticated connection. The control stream must stay open: the server ends
/// the connection when it closes.
struct Live {
    conn: quinn::Connection,
    udp: Arc<UdpDemux>,
    _control: (quinn::SendStream, quinn::RecvStream),
    _endpoint: quinn::Endpoint,
}

pub struct HysteriaServer {
    server: String,
    port: u16,
    auth: Vec<u8>,
    sni: String,
    obfs: Option<String>,
    up_bps: u64,
    down_bps: u64,
    /// Port hopping: (all server ports, hop interval); `None` uses `port` only.
    hop: Option<(Vec<u16>, Duration)>,
    client_config: quinn::ClientConfig,
    live: Mutex<Option<Live>>,
    msg_id: AtomicU16,
}

/// Settings of one Hysteria v1 node, as `ProxyDef::Hysteria` holds them.
pub struct Settings {
    pub server: String,
    pub port: u16,
    pub auth: String,
    pub sni: Option<String>,
    pub skip_cert_verify: bool,
    pub obfs: Option<String>,
    pub alpn: Option<String>,
    pub up_mbps: u64,
    pub down_mbps: u64,
    pub ports: Option<String>,
    pub hop_interval: Option<u64>,
}

impl HysteriaServer {
    pub fn new(s: Settings) -> Result<Self> {
        let hop = match s.ports {
            Some(spec) => Some((crate::proxy::udphop::parse_ports(&spec)?, s.hop_interval.map_or(crate::proxy::udphop::DEFAULT_INTERVAL, Duration::from_secs))),
            None => None,
        };
        let alpn = s.alpn.unwrap_or_else(|| DEFAULT_ALPN.to_string());
        let tls = quic_tls_config(s.skip_cert_verify, alpn.as_bytes())?;
        let client_config = quinn::ClientConfig::new(Arc::new(QuicClientConfig::try_from(tls)?));
        let sni = s.sni.unwrap_or_else(|| s.server.clone());
        Ok(HysteriaServer {
            server: s.server,
            port: s.port,
            auth: s.auth.into_bytes(),
            sni,
            obfs: s.obfs,
            up_bps: rate_bps(s.up_mbps)?,
            down_bps: rate_bps(s.down_mbps)?,
            hop,
            client_config,
            live: Mutex::new(None),
            msg_id: AtomicU16::new(rand::random()),
        })
    }

    pub fn isolated(&self) -> Arc<Self> {
        Arc::new(Self {
            server: self.server.clone(),
            port: self.port,
            auth: self.auth.clone(),
            sni: self.sni.clone(),
            obfs: self.obfs.clone(),
            up_bps: self.up_bps,
            down_bps: self.down_bps,
            hop: self.hop.clone(),
            client_config: self.client_config.clone(),
            live: Mutex::new(None),
            msg_id: AtomicU16::new(rand::random()),
        })
    }

    pub fn hopping(&self) -> bool {
        self.hop.is_some()
    }

    fn wrap(&self, socket: Arc<dyn quinn::AsyncUdpSocket>) -> Arc<dyn quinn::AsyncUdpSocket> {
        match &self.obfs {
            Some(password) => Arc::new(Salamander::with_scheme(socket, password, Scheme::XPlus)),
            None => socket,
        }
    }

    async fn dial(&self) -> Result<Live> {
        use quinn::Runtime;
        let addr = *resolve_proxy(&self.server, self.port).await?.first().ok_or_else(|| anyhow!("{}: no address", self.server))?;
        let socket: Arc<dyn quinn::AsyncUdpSocket> = if let Some(pipe) = crate::quic_pipe::take()? {
            match &self.hop {
                None => crate::quic_pipe::DatagramSocket::new(pipe, addr, Target::new(&self.server, self.port)),
                Some((ports, interval)) => {
                    let socket = crate::quic_pipe::DatagramSocket::hopping(pipe, addr, Target::new(&self.server, self.port));
                    let make: crate::proxy::udphop::MakeSocket = Box::new(move || Ok(socket.clone()));
                    Arc::new(crate::proxy::udphop::UdpHop::new(make, addr, ports.clone(), *interval)?)
                }
            }
        } else {
            match &self.hop {
                None => quinn::TokioRuntime.wrap_udp_socket(udp_socket_std(&addr)?)?,
                Some((ports, interval)) => {
                    let binding = crate::util::binding();
                    let make = Box::new(move || quinn::TokioRuntime.wrap_udp_socket(crate::util::in_binding(binding.clone(), || udp_socket_std(&addr))?));
                    Arc::new(crate::proxy::udphop::UdpHop::new(make, addr, ports.clone(), *interval)?)
                }
            }
        };
        let endpoint = quinn::Endpoint::new_with_abstract_socket(quinn::EndpointConfig::default(), None, self.wrap(socket), Arc::new(quinn::TokioRuntime))?;
        // Uploads use Brutal at our `up` rate until the server says how fast it receives.
        let brutal = Arc::new(crate::proxy::brutal::BrutalConfig::new(self.up_bps));
        let mut client_config = self.client_config.clone();
        client_config.transport_config(Arc::new(transport(brutal.clone())?));
        let conn = tokio::time::timeout(TIMEOUT, endpoint.connect_with(client_config, addr, &self.sni)?)
            .await
            .map_err(|elapsed| anyhow::Error::new(elapsed).context(format!("QUIC handshake with {addr} timed out")))?
            .context("QUIC handshake")?;
        let handshake = async {
            crate::util::note_udp_reply(&conn.remote_address());
            let (mut send, mut recv) = conn.open_bi().await?;
            send.write_all(&client_hello(self.up_bps, self.down_bps, &self.auth)).await?;
            let (ok, server_recv, message) = read_server_hello(&mut recv).await?;
            if server_recv > 0 {
                brutal.rate.store(server_recv, std::sync::atomic::Ordering::Relaxed);
            }
            Ok::<_, anyhow::Error>((ok, message, send, recv))
        };
        let answered = tokio::time::timeout(TIMEOUT, handshake)
            .await
            .map_err(|elapsed| anyhow::Error::new(elapsed).context(format!("hysteria handshake with {addr} timed out")))?;
        // The server sends its hello and closes with code 2 right away when auth fails,
        // so the close can arrive before the hello is read.
        let (ok, message, send, recv) = match answered {
            Ok(answer) => answer,
            Err(error) => match conn.close_reason() {
                Some(quinn::ConnectionError::ApplicationClosed(close)) if close.error_code == quinn::VarInt::from_u32(2) => {
                    return Err(crate::connection_failure::Failure::new(
                        crate::connection_failure::Code::Authentication,
                        crate::connection_failure::Stage::Node,
                    )
                    .error(format!("hysteria auth rejected: {}", String::from_utf8_lossy(&close.reason))))
                }
                _ => return Err(error),
            },
        };
        if !ok {
            conn.close(2u32.into(), b"auth error");
            return Err(crate::connection_failure::Failure::new(crate::connection_failure::Code::Authentication, crate::connection_failure::Stage::Node)
                .error(format!("hysteria auth rejected: {}", if message.is_empty() { "wrong auth?" } else { &message })));
        }
        info!("hysteria connected to {}:{}", self.server, self.port);
        let udp = Arc::new(UdpDemux::default());
        tokio::spawn(demux_loop(conn.clone(), udp.clone()));
        Ok(Live { conn, udp, _control: (send, recv), _endpoint: endpoint })
    }

    /// The shared connection, dialing a new one if there is none or it has closed.
    async fn current(&self) -> Result<(quinn::Connection, Arc<UdpDemux>)> {
        let mut live = self.live.lock().await;
        if let Some(l) = live.as_ref().filter(|l| l.conn.close_reason().is_none()) {
            return Ok((l.conn.clone(), l.udp.clone()));
        }
        if live.is_some() {
            debug!("hysteria connection to {} is gone; reconnecting", self.server);
        }
        let l = self.dial().await?;
        let pair = (l.conn.clone(), l.udp.clone());
        *live = Some(l);
        Ok(pair)
    }

    async fn open_bi(&self) -> Result<(quinn::Connection, Arc<UdpDemux>, quinn::SendStream, quinn::RecvStream)> {
        let (conn, udp) = self.current().await?;
        match conn.open_bi().await {
            Ok((send, recv)) => Ok((conn, udp, send, recv)),
            Err(_) => {
                conn.close(0u32.into(), b"");
                let (conn, udp) = self.current().await?;
                let (send, recv) = conn.open_bi().await?;
                Ok((conn, udp, send, recv))
            }
        }
    }

    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        let (_, _, mut send, mut recv) = self.open_bi().await?;
        send.write_all(&client_request(false, Some(target))).await?;
        let (ok, _, message) = tokio::time::timeout(TIMEOUT, read_server_response(&mut recv))
            .await
            .map_err(|elapsed| anyhow::Error::new(elapsed).context(format!("hysteria server did not answer for {target}")))??;
        if !ok {
            return Err(crate::connection_failure::Failure::new(crate::connection_failure::Code::Failed, crate::connection_failure::Stage::Target)
                .error(format!("hysteria server refused {target}: {message}")));
        }
        Ok(Box::new(tokio::io::join(recv, send)))
    }

    /// Full-cone UDP: every datagram names its destination, and replies their source.
    pub async fn open_udp(&self) -> Result<UdpPipe> {
        let (conn, demux, mut send, mut recv) = self.open_bi().await?;
        if conn.max_datagram_size().is_none() {
            bail!("hysteria server does not support UDP (QUIC datagrams disabled)");
        }
        send.write_all(&client_request(true, None)).await?;
        let (ok, session, message) = tokio::time::timeout(TIMEOUT, read_server_response(&mut recv))
            .await
            .map_err(|elapsed| anyhow::Error::new(elapsed).context("hysteria server did not answer the UDP request"))??;
        if !ok {
            bail!("hysteria server refused UDP: {message}");
        }
        let (in_tx, mut in_rx) = tokio::sync::mpsc::channel(256);
        demux.sessions.lock().insert(session, in_tx);
        let (app, mut side) = pipe_pair();
        let first_id = self.msg_id.fetch_add(1, Ordering::Relaxed);
        tokio::spawn(async move {
            let mut msg_id = first_id;
            let mut hold = [0u8; 64];
            loop {
                tokio::select! {
                    _ = side.tx.closed() => break,
                    _ = conn.closed() => break,
                    p = side.rx.recv() => match p {
                        Some(p) => {
                            let max = conn.max_datagram_size().unwrap_or(1200);
                            msg_id = msg_id.wrapping_add(1).max(1);
                            for d in build_messages(session, &p.addr, &p.data, max, msg_id) {
                                let _ = conn.send_datagram(d);
                            }
                        }
                        None => break,
                    },
                    p = in_rx.recv() => match p {
                        Some(p) => if side.tx.send(p).await.is_err() { break },
                        None => break,
                    },
                    // The session ends when the server closes its stream.
                    r = recv.read(&mut hold) => if !matches!(r, Ok(Some(_))) { break },
                }
            }
            demux.sessions.lock().remove(&session);
            let _ = send.finish();
        });
        Ok(app)
    }
}

/// A Hysteria rate in Mbps: a number (`up_mbps`), or text such as `50`, `50 Mbps`,
/// `100Mbps` or `1 Gbps` (`up`, `down`). Upstream's `K/M/G/T` are binary multiples of
/// bits (`b`) or bytes (`B`) per second.
pub fn parse_rate_mbps(value: &str) -> Result<u64> {
    let text = value.trim();
    if let Ok(n) = text.parse::<u64>() {
        return Ok(n);
    }
    let lower = text.replace(' ', "");
    let (digits, unit) = lower.split_at(lower.find(|c: char| !c.is_ascii_digit()).unwrap_or(lower.len()));
    let n: u64 = digits.parse().map_err(|_| anyhow!("bad hysteria rate {value:?}"))?;
    let (scale, unit) = match unit.chars().next() {
        Some('K' | 'k') => (1u64 << 10, &unit[1..]),
        Some('M' | 'm') => (1 << 20, &unit[1..]),
        Some('G' | 'g') => (1 << 30, &unit[1..]),
        Some('T' | 't') => (1 << 40, &unit[1..]),
        _ => (1, unit),
    };
    let bytes = match unit {
        "bps" => n.saturating_mul(scale) / 8,
        "Bps" => n.saturating_mul(scale),
        _ => bail!("bad hysteria rate {value:?}"),
    };
    Ok(bytes.div_ceil(MBPS).max(1))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn excessive_bandwidth_is_rejected_in_both_protocol_versions() {
        for kind in ["hysteria", "hysteria2"] {
            for rates in [format!("up={},down=10", u64::MAX), format!("up=10,down={}", u64::MAX)] {
                let auth = if kind == "hysteria" { "auth=p" } else { "password=p" };
                let (_, definition) = crate::config::parse_proxy(&format!("HY={kind},host.example,443,{auth},{rates}")).unwrap();
                assert!(crate::router::build_outbound("HY", &definition).err().unwrap().to_string().contains("bandwidth"));
            }
        }
        assert_eq!(rate_bps(100).unwrap(), 12_500_000);
    }

    #[test]
    fn hello_and_request_layouts_match_struc() {
        let hello = client_hello(10 * MBPS, 50 * MBPS, b"pw");
        assert_eq!(hello[0], 3);
        assert_eq!(&hello[1..9], &(1_250_000u64).to_be_bytes());
        assert_eq!(&hello[9..17], &(6_250_000u64).to_be_bytes());
        assert_eq!(&hello[17..], &[0, 2, b'p', b'w']);
        assert_eq!(client_request(false, Some(&Target::new("example.com", 443))), [&[0u8, 0, 11][..], b"example.com", &[1, 187]].concat());
        assert_eq!(client_request(false, Some(&Target::new("[2001:db8::1]", 53)))[3..14], *b"2001:db8::1");
        assert_eq!(client_request(true, None), [1, 0, 0, 0, 0]);
    }

    #[tokio::test]
    async fn server_answers_parse() {
        let mut hello = vec![1u8];
        hello.extend_from_slice(&1u64.to_be_bytes());
        hello.extend_from_slice(&2u64.to_be_bytes());
        hello.extend_from_slice(&[0, 2, b'o', b'k']);
        assert_eq!(read_server_hello(&mut &hello[..]).await.unwrap(), (true, 2, "ok".into()));
        let response = [0u8, 0, 0, 0, 7, 0, 3, b'b', b'a', b'd'];
        assert_eq!(read_server_response(&mut &response[..]).await.unwrap(), (false, 7, "bad".into()));
    }

    #[test]
    fn outgoing_fragments_never_truncate_or_exceed_the_capacity() {
        let target = Target::new("example.com", 53);
        let header = header_size("example.com");
        assert_eq!(build_messages(1, &target, b"", header, 1).len(), 1);
        assert!(build_messages(1, &target, b"x", header, 1).is_empty());
        assert!(build_messages(1, &target, &[0; 256], header + 1, 1).is_empty());
        assert!(build_messages(1, &target, &vec![0; crate::udp::MAX_PACKET + 1], 1200, 1).is_empty());
    }

    #[test]
    fn udp_messages_fragment_and_parse() {
        let target = Target::new("1.1.1.1", 53);
        let small = build_messages(9, &target, b"query", 1200, 5);
        assert_eq!(small.len(), 1);
        let m = parse_message(&small[0]).unwrap();
        assert_eq!((m.session, m.host.as_str(), m.port, m.msg_id, m.frag_id, m.frag_count, m.data.as_slice()), (9, "1.1.1.1", 53, 0, 0, 1, &b"query"[..]));
        let payload: Vec<u8> = (0..3000u32).map(|i| i as u8).collect();
        let parts = build_messages(9, &target, &payload, 1200, 0);
        assert!(parts.len() == 3 && parts.iter().all(|d| d.len() <= 1200));
        let mut joined = Vec::new();
        for (i, d) in parts.iter().enumerate() {
            let m = parse_message(d).unwrap();
            assert_eq!((m.msg_id, m.frag_id, m.frag_count), (1, i as u8, 3), "fragments need a non-zero id");
            joined.extend(m.data);
        }
        assert_eq!(joined, payload);
    }

    #[test]
    fn rates() {
        assert_eq!(parse_rate_mbps("50").unwrap(), 50);
        assert_eq!(parse_rate_mbps("100 Mbps").unwrap(), 105);
        assert_eq!(parse_rate_mbps("20Mbps").unwrap(), 21);
        assert_eq!(parse_rate_mbps("1 Gbps").unwrap(), 1074);
        assert_eq!(parse_rate_mbps("10 MBps").unwrap(), 84);
        assert!(parse_rate_mbps("fast").is_err());
        assert!(parse_rate_mbps("10 Mbit").is_err());
    }
}

#[cfg(test)]
mod parse_tests {
    use crate::config::{parse_proxy, ProxyDef};

    fn line(def: &ProxyDef) -> String {
        def.to_line("HY")
    }

    fn expected() -> ProxyDef {
        ProxyDef::Hysteria {
            server: "hy.example".into(),
            port: 443,
            auth: "secret auth".into(),
            sni: Some("cdn.example".into()),
            skip_cert_verify: true,
            obfs: Some("mask".into()),
            alpn: Some("h3".into()),
            up_mbps: 20,
            down_mbps: 100,
            ports: None,
            hop_interval: None,
        }
    }

    #[test]
    fn every_syntax_reads_the_same_node_and_the_line_round_trips() {
        let yaml = "proxies:\n  - {name: HY, type: hysteria, server: hy.example, port: 443, auth-str: secret auth, obfs: mask, alpn: [h3], protocol: udp, up: 20, down: 100, sni: cdn.example, skip-cert-verify: true, recv-window-conn: 12582912, fast-open: true}\n";
        let (nodes, skipped) = crate::yaml_nodes::parse(yaml).unwrap();
        // Tuning options Sluice does not use are reported; the node is the same.
        assert_eq!(
            skipped.iter().map(|n| (n.kept, n.key.as_str())).collect::<Vec<_>>(),
            [(true, "node-ignored:recv-window-conn"), (true, "node-ignored:fast-open")]
        );
        assert_eq!(line(&nodes[0].1), line(&expected()));
        // `auth` is base64 in mihomo; up/down as rate text.
        let base64 = yaml
            .replace("auth-str: secret auth", "auth: c2VjcmV0IGF1dGg=")
            .replace("up: 20", "up: '20'")
            .replace("down: 100", "down: 100 Mbps")
            .replace("100 Mbps", "100");
        assert_eq!(line(&crate::yaml_nodes::parse(&base64).unwrap().0[0].1), line(&expected()));
        let link =
            "hysteria://hy.example:443?protocol=udp&auth=secret%20auth&peer=cdn.example&insecure=1&upmbps=20&downmbps=100&alpn=h3&obfs=xplus&obfsParam=mask#HY";
        let (nodes, skipped) = crate::subscription::parse(link);
        assert!(skipped.is_empty(), "{skipped:?}");
        assert_eq!((nodes[0].0.as_str(), line(&nodes[0].1)), ("HY", line(&expected())));
        let singbox = r#"{"outbounds":[{"type":"hysteria","tag":"HY","server":"hy.example","server_port":443,"auth_str":"secret auth","obfs":"mask","up_mbps":20,"down_mbps":100,"tls":{"enabled":true,"server_name":"cdn.example","insecure":true,"alpn":["h3"]}}]}"#;
        let (nodes, skipped, _) = crate::singbox_nodes::parse_with_metadata(singbox, false).unwrap();
        assert!(skipped.is_empty(), "{skipped:?}");
        assert_eq!(line(&nodes[0].1), line(&expected()));
        let text = line(&expected());
        let (name, def) = parse_proxy(&text).unwrap();
        assert_eq!((name.as_str(), line(&def)), ("HY", text.clone()), "{text}");
        assert!(matches!(def, ProxyDef::Hysteria { up_mbps: 20, down_mbps: 100, skip_cert_verify: true, .. }));
        crate::router::build_outbound("HY", &expected()).unwrap();
    }

    #[test]
    fn port_hopping_and_what_is_refused() {
        let (nodes, _) = crate::subscription::parse("hysteria://hy.example:20000-20010?auth=a&upmbps=10&downmbps=50#H");
        assert!(matches!(&nodes[0].1, ProxyDef::Hysteria { port: 20000, ports: Some(p), .. } if p == "20000-20010"));
        let (_, skipped) = crate::subscription::parse(
            "hysteria://hy.example:443?auth=a&upmbps=10&downmbps=50&protocol=wechat-video#W\nhysteria://hy.example:443?auth=a#NoRate",
        );
        assert_eq!(skipped.iter().map(|n| n.key.as_str()).collect::<Vec<_>>(), ["node-option:protocol", "node:invalid"]);
        let (_, skipped) = crate::yaml_nodes::parse(
            "proxies:\n  - {name: F, type: hysteria, server: hy.example, port: 443, auth-str: a, up: 1, down: 1, protocol: faketcp}\n",
        )
        .unwrap();
        assert_eq!(skipped[0].key, "node-option:protocol");
        assert!(parse_proxy("H = hysteria, h, 1, auth=a, up=1").is_err(), "down is required");
    }
}

/// A peer that follows apernet/hysteria v1.3.5 `core/cs/server*.go` byte for byte and
/// parses the wire itself, so a mistake in the client's codecs fails here.
#[cfg(test)]
mod peer_tests {
    use super::*;
    use tokio::io::AsyncWriteExt;

    fn server_config() -> quinn::ServerConfig {
        let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let key = rustls::pki_types::PrivateKeyDer::Pkcs8(rustls::pki_types::PrivatePkcs8KeyDer::from(cert.key_pair.serialize_der()));
        let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![cert.cert.der().clone()], key)
            .unwrap();
        tls.alpn_protocols = vec![b"hysteria".to_vec()];
        quinn::ServerConfig::with_crypto(Arc::new(quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap()))
    }

    /// The client's end of an in-memory path to a server whose packets are xplus-obfuscated
    /// with `obfs` when set.
    fn server(obfs: Option<&str>) -> (UdpPipe, quinn::Endpoint) {
        let (client, server) = pipe_pair();
        let peer: std::net::SocketAddr = "127.0.0.1:4444".parse().unwrap();
        let mut socket: Arc<dyn quinn::AsyncUdpSocket> = crate::quic_pipe::DatagramSocket::new(server, peer, Target::from(peer));
        if let Some(password) = obfs {
            socket = Arc::new(Salamander::with_scheme(socket, password, Scheme::XPlus));
        }
        let endpoint =
            quinn::Endpoint::new_with_abstract_socket(quinn::EndpointConfig::default(), Some(server_config()), socket, Arc::new(quinn::TokioRuntime)).unwrap();
        (client, endpoint)
    }

    async fn read_str(r: &mut quinn::RecvStream) -> String {
        let len = r.read_u16().await.unwrap() as usize;
        let mut b = vec![0; len];
        r.read_exact(&mut b).await.unwrap();
        String::from_utf8(b).unwrap()
    }

    fn response(ok: bool, session: u32, msg: &str) -> Vec<u8> {
        [&[ok as u8][..], &session.to_be_bytes(), &(msg.len() as u16).to_be_bytes(), msg.as_bytes()].concat()
    }

    /// Accepts one client, checks its hello and answers `ok` for `auth`, then serves one
    /// TCP stream (echoes `ping` as `pong`) and one UDP session (echoes every packet back
    /// from its destination, fragmenting replies the way the server does).
    async fn serve(endpoint: quinn::Endpoint, auth: &'static str) {
        let conn = endpoint.accept().await.unwrap().await.unwrap();
        let alpn = conn.handshake_data().unwrap().downcast::<quinn::crypto::rustls::HandshakeData>().unwrap().protocol;
        assert_eq!(alpn.as_deref(), Some(b"hysteria".as_slice()));
        let (mut control, mut hello) = conn.accept_bi().await.unwrap();
        assert_eq!(hello.read_u8().await.unwrap(), 3, "protocol version");
        assert_eq!(hello.read_u64().await.unwrap(), 20 * 125_000, "client send rate");
        assert_eq!(hello.read_u64().await.unwrap(), 100 * 125_000, "client receive rate");
        let ok = read_str(&mut hello).await == auth;
        let message = if ok { "" } else { "wrong password" };
        let mut answer = vec![ok as u8];
        answer.extend_from_slice(&(100 * 125_000u64).to_be_bytes());
        answer.extend_from_slice(&(20 * 125_000u64).to_be_bytes());
        answer.extend_from_slice(&(message.len() as u16).to_be_bytes());
        answer.extend_from_slice(message.as_bytes());
        control.write_all(&answer).await.unwrap();
        if !ok {
            conn.close(2u32.into(), b"auth error");
            return;
        }
        loop {
            let Ok((mut send, mut recv)) = conn.accept_bi().await else { return };
            let udp = recv.read_u8().await.unwrap() != 0;
            let host = read_str(&mut recv).await;
            let port = recv.read_u16().await.unwrap();
            if !udp {
                assert_eq!((host.as_str(), port), ("example.com", 443));
                send.write_all(&response(true, 0, "")).await.unwrap();
                let mut ping = [0; 4];
                recv.read_exact(&mut ping).await.unwrap();
                assert_eq!(&ping, b"ping");
                send.write_all(b"pong").await.unwrap();
                send.finish().unwrap();
                continue;
            }
            assert_eq!((host.as_str(), port), ("", 0), "a UDP request names no destination");
            send.write_all(&response(true, 77, "")).await.unwrap();
            let conn = conn.clone();
            tokio::spawn(async move {
                let _hold = (send, recv);
                let mut partial: Vec<Option<Vec<u8>>> = Vec::new();
                while let Ok(raw) = conn.read_datagram().await {
                    let b = raw.as_ref();
                    assert_eq!(u32::from_be_bytes(b[..4].try_into().unwrap()), 77);
                    let hl = u16::from_be_bytes(b[4..6].try_into().unwrap()) as usize;
                    let host = std::str::from_utf8(&b[6..6 + hl]).unwrap().to_string();
                    let at = 6 + hl;
                    let port = u16::from_be_bytes(b[at..at + 2].try_into().unwrap());
                    let msg_id = u16::from_be_bytes(b[at + 2..at + 4].try_into().unwrap());
                    let (frag_id, frag_count) = (b[at + 4] as usize, b[at + 5] as usize);
                    let dl = u16::from_be_bytes(b[at + 6..at + 8].try_into().unwrap()) as usize;
                    let data = b[at + 8..at + 8 + dl].to_vec();
                    assert_eq!(at + 8 + dl, b.len(), "data_len covers the rest");
                    let whole = if frag_count == 1 {
                        data
                    } else {
                        assert_ne!(msg_id, 0, "fragments carry a message id");
                        if partial.len() != frag_count {
                            partial = vec![None; frag_count];
                        }
                        partial[frag_id] = Some(data);
                        if partial.iter().any(Option::is_none) {
                            continue;
                        }
                        std::mem::take(&mut partial).into_iter().flatten().flatten().collect()
                    };
                    let max = conn.max_datagram_size().unwrap();
                    let head = 4 + 2 + host.len() + 2 + 2 + 1 + 1 + 2;
                    let room = max - head;
                    let chunks: Vec<&[u8]> = whole.chunks(room).collect();
                    let id: u16 = if chunks.len() > 1 { 9 } else { 0 };
                    for (i, c) in chunks.iter().enumerate() {
                        let mut out = 77u32.to_be_bytes().to_vec();
                        out.extend_from_slice(&(host.len() as u16).to_be_bytes());
                        out.extend_from_slice(host.as_bytes());
                        out.extend_from_slice(&port.to_be_bytes());
                        out.extend_from_slice(&id.to_be_bytes());
                        out.extend_from_slice(&[i as u8, chunks.len() as u8]);
                        out.extend_from_slice(&(c.len() as u16).to_be_bytes());
                        out.extend_from_slice(c);
                        conn.send_datagram(Bytes::from(out)).unwrap();
                    }
                }
            });
        }
    }

    fn node(auth: &str, obfs: Option<&str>) -> HysteriaServer {
        let obfs = obfs.map_or(String::new(), |o| format!(", obfs={o}"));
        let (_, def) =
            crate::config::parse_proxy(&format!("H = hysteria, 127.0.0.1, 4444, auth={auth}, up=20, down=100, sni=localhost, skip-cert-verify=true{obfs}"))
                .unwrap();
        let crate::config::ProxyDef::Hysteria { server, port, auth, sni, skip_cert_verify, obfs, alpn, up_mbps, down_mbps, ports, hop_interval } = def else {
            panic!()
        };
        HysteriaServer::new(Settings { server, port, auth, sni, skip_cert_verify, obfs, alpn, up_mbps, down_mbps, ports, hop_interval }).unwrap()
    }

    #[tokio::test]
    async fn relays_tcp_and_fragmented_udp_with_and_without_xplus() {
        for obfs in [None, Some("mask-secret")] {
            let (path, endpoint) = server(obfs);
            let peer = tokio::spawn(serve(endpoint, "hy1-auth"));
            let client = node("hy1-auth", obfs);
            let exchange = crate::quic_pipe::through(path, async {
                let mut wire = client.connect(&Target::new("example.com", 443)).await.unwrap();
                wire.write_all(b"ping").await.unwrap();
                let mut pong = [0; 4];
                wire.read_exact(&mut pong).await.unwrap();
                assert_eq!(&pong, b"pong");
                let mut pipe = client.open_udp().await.unwrap();
                for payload in [b"query".to_vec(), (0..5000u32).map(|i| i as u8).collect()] {
                    pipe.tx.send(Packet { addr: Target::new("203.0.113.5", 5353), data: payload.clone() }).await.unwrap();
                    let reply = pipe.rx.recv().await.unwrap();
                    assert_eq!((reply.addr.to_string(), reply.data), ("203.0.113.5:5353".to_string(), payload));
                }
            });
            tokio::time::timeout(Duration::from_secs(5), exchange).await.expect("exchange timed out");
            peer.abort();
        }
    }

    #[tokio::test]
    async fn closing_the_application_receiver_removes_its_udp_session() {
        let (path, endpoint) = server(None);
        let peer = tokio::spawn(serve(endpoint, "hy1-auth"));
        let client = node("hy1-auth", None);
        let pipe = crate::quic_pipe::through(path, client.open_udp()).await.unwrap();
        let (_, demux) = client.current().await.unwrap();
        let UdpPipe { tx, rx } = pipe;
        drop(rx);
        tokio::time::timeout(Duration::from_secs(2), async {
            while !demux.sessions.lock().is_empty() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        drop(tx);
        peer.abort();
    }

    #[tokio::test]
    async fn wrong_auth_and_wrong_obfs_fail() {
        let (path, endpoint) = server(None);
        let peer = tokio::spawn(serve(endpoint, "hy1-auth"));
        let error = crate::quic_pipe::through(path, node("wrong", None).connect(&Target::new("example.com", 443))).await.err().unwrap();
        assert!(error.to_string().contains("hysteria auth rejected"), "{error:#}");
        peer.abort();
        let (path, endpoint) = server(Some("right"));
        let peer = tokio::spawn(serve(endpoint, "hy1-auth"));
        let result = tokio::time::timeout(
            Duration::from_secs(12),
            crate::quic_pipe::through(path, node("hy1-auth", Some("other")).connect(&Target::new("example.com", 443))),
        )
        .await;
        assert!(matches!(result, Ok(Err(_)) | Err(_)), "a mismatched xplus key never completes QUIC");
        peer.abort();
    }
}
