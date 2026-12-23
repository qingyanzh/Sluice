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
    pub check: crate::proxy::server_check::ServerCheck,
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
        let mut tls = quic_tls_config(s.skip_cert_verify, alpn.as_bytes())?;
        s.check.apply(&mut tls, s.skip_cert_verify)?;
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
mod tests;

#[cfg(test)]
mod parse_tests;

/// A peer that follows apernet/hysteria v1.3.5 `core/cs/server*.go` byte for byte and
/// parses the wire itself, so a mistake in the client's codecs fails here.
#[cfg(test)]
mod peer_tests;
