//! UDP plumbing shared by inbounds and outbounds.
//!
//! A UDP association is a [`UdpPipe`]: a pair of channels of addressed packets. The
//! inbound holds one end and the outbound task the other; dropping either end closes it.

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::Arc;

use anyhow::{bail, Result};
use log::debug;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};
use tokio::net::UdpSocket;
use tokio::sync::mpsc;

use crate::util::{resolve, udp_socket, BoxStream, Host, Target};

pub const MAX_PACKET: usize = 65535;
// A single framed datagram must not retain a stalled stream indefinitely.
const STREAM_WRITE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);

/// One datagram: `addr` is the destination going out and the source coming back.
#[derive(Debug)]
pub struct Packet {
    pub addr: Target,
    pub data: Vec<u8>,
}

/// A UDP association through one outbound. Every outbound except per-target ones (see
/// [`crate::router::Router::open_udp`]) honours each packet's address and reports where
/// replies came from, so one pipe talks to any number of remotes (full-cone).
pub struct UdpPipe {
    pub tx: mpsc::Sender<Packet>,
    pub rx: mpsc::Receiver<Packet>,
}

/// Returns (inbound end, outbound end).
pub fn pipe_pair() -> (UdpPipe, UdpPipe) {
    let (a_tx, b_rx) = mpsc::channel(256);
    let (b_tx, a_rx) = mpsc::channel(256);
    (UdpPipe { tx: a_tx, rx: a_rx }, UdpPipe { tx: b_tx, rx: b_rx })
}

#[cfg(test)]
pub(crate) async fn assert_owner_close_cancels_blocked_udp_send<F, Fut>(open: F)
where
    F: Fn(UdpPipe) -> Fut,
    Fut: std::future::Future<Output = UdpPipe>,
{
    use std::time::Duration;
    for keep_sender in [false, true] {
        let (network, mut remote) = pipe_pair();
        let capacity = network.tx.max_capacity();
        for _ in 0..capacity {
            network.tx.send(Packet { addr: Target::new("127.0.0.1", 9), data: vec![0] }).await.unwrap();
        }
        let app = open(network).await;
        app.tx.send(Packet { addr: Target::new("127.0.0.1", 443), data: b"queued payload".to_vec() }).await.unwrap();
        // These tests use a current-thread runtime. Observing the input consumed
        // after yielding means the synchronous codec reached the blocked send.
        tokio::time::timeout(Duration::from_secs(1), async {
            while app.tx.capacity() != app.tx.max_capacity() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("worker must consume the business packet before closure");
        assert!(!app.tx.is_closed());
        let UdpPipe { tx, rx } = app;
        let held_sender = keep_sender.then_some(tx);
        drop(rx);
        tokio::time::timeout(Duration::from_millis(100), remote.tx.closed()).await.expect("owner closure must cancel a send without releasing queue capacity");
        assert!(remote.rx.is_closed(), "worker must release its upstream sender");
        let mut received = 0;
        while let Some(packet) = remote.rx.recv().await {
            assert_eq!(packet.data, [0], "a queued business packet escaped after owner closure");
            received += 1;
        }
        assert_eq!(received, capacity);
        drop(held_sender);
    }
}

/// Bounded, expiring fragment storage for protocols that repeat the address in every fragment.
/// Only feed packets belonging to a live association.
pub(crate) struct DatagramFragments<K> {
    partial: HashMap<K, FragmentPacket>,
}
struct FragmentPacket {
    started: std::time::Instant,
    addr: Target,
    slots: Vec<Option<Vec<u8>>>,
    size: usize,
}
impl<K> Default for DatagramFragments<K> {
    fn default() -> Self {
        Self { partial: HashMap::new() }
    }
}
impl<K: std::hash::Hash + Eq + Clone> DatagramFragments<K> {
    pub(crate) fn feed(&mut self, key: K, index: u8, count: u8, addr: Target, data: &[u8], now: std::time::Instant) -> Option<Packet> {
        self.partial.retain(|_, p| now.saturating_duration_since(p.started) < std::time::Duration::from_secs(10));
        if count == 0 || index >= count || data.len() > MAX_PACKET {
            self.partial.remove(&key);
            return None;
        }
        if count == 1 {
            self.partial.remove(&key);
            return Some(Packet { addr, data: data.to_vec() });
        }
        if !self.partial.contains_key(&key) && self.partial.len() >= 128 {
            return None;
        }
        let packet =
            self.partial.entry(key.clone()).or_insert_with(|| FragmentPacket { started: now, addr: addr.clone(), slots: vec![None; count as usize], size: 0 });
        // Never combine fragments that disagree on count or destination.
        if packet.slots.len() != count as usize || packet.addr.host != addr.host || packet.addr.port != addr.port {
            return None;
        }
        let slot = &mut packet.slots[index as usize];
        if slot.is_some() {
            return None;
        }
        if packet.size + data.len() > MAX_PACKET {
            return None;
        }
        packet.size += data.len();
        *slot = Some(data.to_vec());
        if packet.slots.iter().any(Option::is_none) {
            return None;
        }
        let data = packet.slots.iter_mut().flat_map(|p| p.take().unwrap()).collect();
        self.partial.remove(&key);
        Some(Packet { addr, data })
    }
}

impl From<SocketAddr> for Target {
    fn from(a: SocketAddr) -> Self {
        Target { host: Host::Ip(a.ip().to_canonical()), port: a.port() }
    }
}

/// Parses a SOCKS5-style address (ATYP addr port); returns it and the bytes consumed.
pub fn parse_socks_addr(b: &[u8]) -> Option<(Target, usize)> {
    let (host, end) = match *b.first()? {
        1 => (IpAddr::V4(Ipv4Addr::from(<[u8; 4]>::try_from(b.get(1..5)?).ok()?)).to_string(), 5),
        4 => (IpAddr::V6(Ipv6Addr::from(<[u8; 16]>::try_from(b.get(1..17)?).ok()?)).to_string(), 17),
        3 => {
            let len = *b.get(1)? as usize;
            (String::from_utf8(b.get(2..2 + len)?.to_vec()).ok()?, 2 + len)
        }
        _ => return None,
    };
    let port = u16::from_be_bytes([*b.get(end)?, *b.get(end + 1)?]);
    Some((Target::new(&host, port), end + 2))
}

/// Async counterpart of [`parse_socks_addr`] for stream protocols.
pub async fn read_socks_addr<R: AsyncRead + Unpin>(r: &mut R) -> std::io::Result<Target> {
    let atyp = r.read_u8().await?;
    read_addr(r, atyp).await
}

async fn read_addr<R: AsyncRead + Unpin>(r: &mut R, atyp: u8) -> std::io::Result<Target> {
    let mut buf = vec![atyp];
    let rest = match atyp {
        1 => 4 + 2,
        4 => 16 + 2,
        3 => {
            let len = r.read_u8().await?;
            buf.push(len);
            len as usize + 2
        }
        _ => return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "bad address type")),
    };
    let start = buf.len();
    buf.resize(start + rest, 0);
    r.read_exact(&mut buf[start..]).await?;
    parse_socks_addr(&buf).map(|(t, _)| t).ok_or_else(|| std::io::Error::new(std::io::ErrorKind::InvalidData, "bad address"))
}

/// Xray's address encoding (VLESS, VMess, Mux.Cool): `port(2) type addr`, 1=IPv4, 2=domain, 3=IPv6.
pub fn write_port_addr(t: &Target, out: &mut Vec<u8>) -> Result<()> {
    out.extend_from_slice(&t.port.to_be_bytes());
    match &t.host {
        Host::Ip(IpAddr::V4(v4)) => {
            out.push(1);
            out.extend_from_slice(&v4.octets());
        }
        Host::Domain(d) => {
            if d.len() > 255 {
                bail!("domain too long");
            }
            out.push(2);
            out.push(d.len() as u8);
            out.extend_from_slice(d.as_bytes());
        }
        Host::Ip(IpAddr::V6(v6)) => {
            out.push(3);
            out.extend_from_slice(&v6.octets());
        }
    }
    Ok(())
}

/// Parses [`write_port_addr`]'s encoding; returns it and the bytes consumed.
pub fn parse_port_addr(b: &[u8]) -> Option<(Target, usize)> {
    let port = u16::from_be_bytes([*b.first()?, *b.get(1)?]);
    let (host, end) = match *b.get(2)? {
        1 => (Host::Ip(IpAddr::V4(Ipv4Addr::from(<[u8; 4]>::try_from(b.get(3..7)?).ok()?))), 7),
        3 => (Host::Ip(IpAddr::V6(Ipv6Addr::from(<[u8; 16]>::try_from(b.get(3..19)?).ok()?)).to_canonical()), 19),
        2 => {
            let len = *b.get(3)? as usize;
            (Host::Domain(String::from_utf8(b.get(4..4 + len)?.to_vec()).ok()?), 4 + len)
        }
        _ => return None,
    };
    Some((Target { host, port }, end))
}

/// DIRECT: unconnected sockets on the egress interface (one per address family, opened on
/// first use). Replies are accepted from any source and reported as such (full-cone).
fn preferred_udp_addr(addrs: &[SocketAddr]) -> Option<SocketAddr> {
    addrs.iter().copied().find(SocketAddr::is_ipv4).or_else(|| addrs.first().copied())
}

/// A send that cannot reach its destination from here at all (no route, no source address,
/// a refusal reported back), as opposed to a datagram merely lost on the way.
fn unreachable(error: &std::io::Error) -> bool {
    matches!(
        error.kind(),
        std::io::ErrorKind::NetworkUnreachable
            | std::io::ErrorKind::HostUnreachable
            | std::io::ErrorKind::AddrNotAvailable
            | std::io::ErrorKind::ConnectionRefused
            | std::io::ErrorKind::NetworkDown
    )
}

pub fn direct() -> UdpPipe {
    direct_bound(crate::util::binding())
}

/// DIRECT UDP whose sockets and lookups use `binding` (see `util::Binding`).
pub fn direct_bound(binding: Option<crate::util::Binding>) -> UdpPipe {
    direct_with_lookup(binding, false)
}

pub(crate) fn direct_proxy() -> UdpPipe {
    direct_with_lookup(crate::util::binding(), true)
}

fn direct_with_lookup(binding: Option<crate::util::Binding>, proxy_endpoint: bool) -> UdpPipe {
    let (app, mut side) = pipe_pair();
    tokio::spawn(crate::dns::privacy::inherit(crate::util::with_binding(binding, async move {
        let mut socks: [Option<Arc<UdpSocket>>; 2] = [None, None];
        let mut resolved: HashMap<String, SocketAddr> = HashMap::new();
        let (back_tx, mut back_rx) = mpsc::channel::<Packet>(256);
        let (mut sent, mut received) = (0u32, 0u32);
        loop {
            tokio::select! {
                p = side.rx.recv() => {
                    let Some(p) = p else { break };
                    let key = p.addr.to_string();
                    let addr = match resolved.get(&key) {
                        Some(a) => *a,
                        None => match async {
                            let host = p.addr.host_str();
                            let addresses = if proxy_endpoint {
                                crate::util::resolve_proxy(&host, p.addr.port).await?
                            } else { resolve(&host, p.addr.port).await? };
                            Ok::<_, anyhow::Error>(preferred_udp_addr(&addresses))
                        }.await {
                            Ok(Some(a)) => {
                                if resolved.len() > 1024 { resolved.clear(); }
                                *resolved.entry(key).or_insert(a)
                            }
                            r => { debug!("UDP direct {}: resolve: {:?}", p.addr, r.err()); continue }
                        },
                    };
                    let slot = &mut socks[addr.is_ipv6() as usize];
                    if slot.is_none() {
                        let sock = match udp_socket(&addr) {
                            Ok(s) => Arc::new(s),
                            // Nothing came back yet and this host cannot be reached at all: end the
                            // association, so the side that opened it can tell its client so.
                            Err(e) if received == 0 && unreachable(&e) => { debug!("UDP direct {addr}: {e}; closing"); break }
                            Err(e) => { debug!("UDP direct {addr}: socket: {e}"); continue }
                        };
                        let (sock2, back) = (sock.clone(), back_tx.clone());
                        let binding = crate::util::binding();
                        tokio::spawn(async move {
                            let mut buf = vec![0u8; MAX_PACKET];
                            let mut replied = false;
                            loop {
                                tokio::select! {
                                    _ = back.closed() => break,
                                    r = sock2.recv_from(&mut buf) => match r {
                                        Ok((n, from)) => {
                                            if !replied {
                                                replied = true;
                                                crate::util::in_binding(binding.clone(), || crate::util::note_udp_reply(&from));
                                            }
                                            if back.send(Packet { addr: from.into(), data: buf[..n].to_vec() }).await.is_err() { break }
                                        }
                                        Err(e) => { debug!("UDP direct: recv: {e}"); break }
                                    },
                                }
                            }
                        });
                        *slot = Some(sock);
                    }
                    if let Err(e) = slot.as_ref().unwrap().send_to(&p.data, addr).await {
                        debug!("UDP direct {} via {addr}: send: {e}", p.addr);
                        if received == 0 && unreachable(&e) { break }
                    }
                    sent += 1;
                }
                Some(p) = back_rx.recv() => {
                    if received == 0 { debug!("UDP direct: first reply from {}", p.addr); }
                    received += 1;
                    if side.tx.send(p).await.is_err() { break }
                }
            }
        }
        debug!("UDP direct association closed: {sent} sent, {received} received");
    })));
    app
}

/// How addressed packets are framed inside a TCP-like stream.
pub enum Framing {
    /// Trojan: `ATYP addr port len(u16) CRLF payload`.
    Trojan,
    /// sing-box UoT non-connect mode: address + length(u16) + payload, with address
    /// tags 0=IPv4, 1=IPv6, 2=domain (unlike the request's SOCKS tags).
    Uot,
    /// Xray XUDP: Mux.Cool frames on session 0 (see [`xudp_frame`]); `Target` stands in
    /// for replies whose frame names no source.
    Xudp(Target),
    /// sing-mux packet-addr streams: `ATYP addr port len(u16) payload` both ways.
    SingMux,
}

/// sing-box common/uot packet format, shared by both directions in non-connect mode.
pub fn uot_frame(addr: &Target, data: &[u8]) -> Result<Vec<u8>> {
    if data.len() > u16::MAX as usize {
        bail!("UoT packet too large");
    }
    let mut out = Vec::with_capacity(data.len() + 32);
    addr.write_socks_addr(&mut out)?;
    out[0] = match out[0] {
        1 => 0, // IPv4
        4 => 1, // IPv6
        3 => 2, // domain
        _ => unreachable!(),
    };
    out.extend_from_slice(&(data.len() as u16).to_be_bytes());
    out.extend_from_slice(data);
    Ok(out)
}

/// Mux.Cool frame `meta_len(2) meta [len(2) data]`, meta = `session(2) status option`
/// plus, for XUDP, `network(2=UDP) port type addr` and on the New frame an 8-byte GlobalID
/// (zero: no session resumption across connections).
pub fn xudp_frame(first: bool, addr: &Target, data: &[u8]) -> Result<Vec<u8>> {
    if data.len() > u16::MAX as usize {
        bail!("XUDP packet too large");
    }
    let mut out = Vec::with_capacity(data.len() + 48);
    out.extend_from_slice(&[0, 0, 0, 0, if first { 1 } else { 2 }, 1, 2]);
    write_port_addr(addr, &mut out)?;
    if first {
        out.extend_from_slice(&[0; 8]);
    }
    let meta = (out.len() - 2) as u16;
    out[..2].copy_from_slice(&meta.to_be_bytes());
    out.extend_from_slice(&(data.len() as u16).to_be_bytes());
    out.extend_from_slice(data);
    Ok(out)
}

impl Framing {
    fn label(&self) -> String {
        match self {
            Self::Trojan => "Trojan".into(),
            Self::Uot => "UoT".into(),
            Self::Xudp(t) => format!("XUDP {t}"),
            Self::SingMux => "sing-mux".into(),
        }
    }

    fn encode(&self, first: bool, p: &Packet) -> Result<Vec<u8>> {
        if p.data.len() > u16::MAX as usize {
            bail!("UDP packet too large");
        }
        match self {
            Framing::Trojan => {
                let mut out = Vec::with_capacity(p.data.len() + 32);
                p.addr.write_socks_addr(&mut out)?;
                out.extend_from_slice(&(p.data.len() as u16).to_be_bytes());
                out.extend_from_slice(b"\r\n");
                out.extend_from_slice(&p.data);
                Ok(out)
            }
            Framing::Uot => uot_frame(&p.addr, &p.data),
            Framing::SingMux => {
                let mut out = Vec::with_capacity(p.data.len() + 32);
                p.addr.write_socks_addr(&mut out)?;
                out.extend_from_slice(&(p.data.len() as u16).to_be_bytes());
                out.extend_from_slice(&p.data);
                Ok(out)
            }
            Framing::Xudp(_) => xudp_frame(first, &p.addr, &p.data),
        }
    }

    /// Next packet; `None` when the far end closed the session cleanly.
    async fn decode<R: AsyncRead + Unpin>(&self, r: &mut R) -> std::io::Result<Option<Packet>> {
        match self {
            Framing::Trojan => {
                let addr = read_socks_addr(r).await?;
                let len = r.read_u16().await? as usize;
                let mut crlf = [0u8; 2];
                r.read_exact(&mut crlf).await?;
                if crlf != *b"\r\n" {
                    return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "trojan: bad packet delimiter"));
                }
                let mut data = vec![0u8; len];
                r.read_exact(&mut data).await?;
                Ok(Some(Packet { addr, data }))
            }
            Framing::SingMux => {
                let addr = match read_socks_addr(r).await {
                    Ok(addr) => addr,
                    Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(None),
                    Err(e) => return Err(e),
                };
                let mut data = vec![0; r.read_u16().await? as usize];
                r.read_exact(&mut data).await?;
                Ok(Some(Packet { addr, data }))
            }
            Framing::Uot => {
                let atyp = match r.read_u8().await? {
                    0 => 1,
                    1 => 4,
                    2 => 3,
                    _ => return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "bad UoT address type")),
                };
                let addr = read_addr(r, atyp).await?;
                let mut data = vec![0; r.read_u16().await? as usize];
                r.read_exact(&mut data).await?;
                Ok(Some(Packet { addr, data }))
            }
            Framing::Xudp(fallback) => loop {
                let len = r.read_u16().await? as usize;
                if !(4..=512).contains(&len) {
                    return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "xudp: invalid metadata length"));
                }
                let mut meta = vec![0u8; len];
                r.read_exact(&mut meta).await?;
                if meta.len() < 4 {
                    return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "xudp: short frame"));
                }
                let (status, option) = (meta[2], meta[3]);
                let data = if option & 1 != 0 {
                    let mut d = vec![0u8; r.read_u16().await? as usize];
                    r.read_exact(&mut d).await?;
                    Some(d)
                } else {
                    None
                };
                match status {
                    3 => return Ok(None),
                    1 | 2 | 4 => {}
                    _ => continue,
                }
                let Some(data) = data else { continue };
                // KeepAlive frames carry data only when they also name an address.
                let addr = match meta.get(4) {
                    Some(2) => {
                        Some(parse_port_addr(&meta[5..]).ok_or_else(|| std::io::Error::new(std::io::ErrorKind::InvalidData, "xudp: bad packet address"))?.0)
                    }
                    _ => None,
                };
                match (status, addr) {
                    (4, None) => continue,
                    (_, addr) => return Ok(Some(Packet { addr: addr.unwrap_or_else(|| fallback.clone()), data })),
                }
            },
        }
    }
}

/// Carries a UDP association over an already-negotiated stream using `framing`. With
/// `first_frame_sent`, the opening frame went out with the protocol header already.
pub fn over_stream(stream: BoxStream, framing: Framing, rx: mpsc::Receiver<Packet>, tx: mpsc::Sender<Packet>, first_frame_sent: bool) {
    tokio::spawn(relay_stream(stream, framing, rx, tx, first_frame_sent, STREAM_WRITE_TIMEOUT));
}

async fn relay_stream(
    stream: BoxStream,
    framing: Framing,
    mut rx: mpsc::Receiver<Packet>,
    tx: mpsc::Sender<Packet>,
    first_frame_sent: bool,
    write_timeout: std::time::Duration,
) {
    let (mut rd, mut wr) = tokio::io::split(stream);
    let label = framing.label();
    let upload = async {
        let mut first = !first_frame_sent;
        let mut sent = u64::from(first_frame_sent);
        while let Some(p) = rx.recv().await {
            let frame = match framing.encode(first, &p) {
                Ok(frame) => frame,
                Err(e) => {
                    debug!("UDP {label}: encode packet to {} ({} bytes): {e:#}", p.addr, p.data.len());
                    continue;
                }
            };
            first = false;
            if let Err(e) = tokio::time::timeout(write_timeout, async {
                wr.write_all(&frame).await?;
                wr.flush().await
            })
            .await
            .unwrap_or_else(|_| Err(std::io::Error::new(std::io::ErrorKind::TimedOut, "UDP stream write timed out")))
            {
                debug!("UDP {label}: write packet to {} ({} bytes) after {sent} sent: {e}", p.addr, p.data.len());
                return;
            }
            if sent == 0 {
                debug!("UDP {label}: first packet sent to {} ({} bytes)", p.addr, p.data.len());
            }
            sent += 1;
        }
        debug!("UDP {label}: upstream closed, {sent} packets sent");
    };
    let download = async {
        let mut received = 0u64;
        loop {
            match framing.decode(&mut rd).await {
                Ok(Some(p)) => {
                    if received == 0 {
                        debug!("UDP {label}: first reply from {} ({} bytes)", p.addr, p.data.len());
                    }
                    received += 1;
                    if tx.send(p).await.is_err() {
                        break;
                    }
                }
                Ok(None) => break,
                Err(e) => {
                    debug!("UDP {label}: read reply after {received} received: {e}");
                    break;
                }
            }
        }
        debug!("UDP {label}: downstream closed, {received} packets received");
    };
    // Cancelling either future drops any blocked write, decode, or channel send.
    // Both stream halves are released together on every terminal event.
    tokio::select! {
        _ = tx.closed() => {},
        _ = upload => {},
        _ = download => {},
    }
}

/// XUDP over a stream that `connect` opens once the first packet is known: Xray only
/// accepts XUDP from a Vision user without a flow when the first Mux frame (session 0,
/// UDP) arrives together with the request header, so `connect` gets that frame to send.
pub fn xudp<F, Fut>(first_target: &Target, connect: F) -> UdpPipe
where
    F: FnOnce(Vec<u8>) -> Fut + Send + 'static,
    Fut: std::future::Future<Output = Result<BoxStream>> + Send,
{
    let (app, side) = pipe_pair();
    let fallback = first_target.clone();
    let closed = side.tx.clone();
    tokio::spawn(async move {
        let run = async move {
            let UdpPipe { tx, mut rx } = side;
            let Some(p) = rx.recv().await else { return };
            let frame = match xudp_frame(true, &p.addr, &p.data) {
                Ok(f) => f,
                Err(e) => return debug!("xudp: {e}"),
            };
            debug!("UDP XUDP {fallback}: opening stream, first packet to {} ({} payload bytes, {} framed bytes)", p.addr, p.data.len(), frame.len());
            match connect(frame).await {
                Ok(stream) => {
                    debug!("UDP XUDP {fallback}: stream open, first packet queued");
                    over_stream(stream, Framing::Xudp(fallback), rx, tx, true)
                }
                Err(e) => log::warn!("UDP {fallback}: {e:#}"),
            }
        };
        tokio::select! { _ = closed.closed() => {}, _ = run => {} }
    });
    app
}

/// Retain a transport session until both directions of an association close.
pub fn keep_pipe<T: Send + 'static>(mut pipe: UdpPipe, owner: T) -> UdpPipe {
    let (app, mut side) = pipe_pair();
    tokio::spawn(async move {
        let _owner = owner;
        let upload = async {
            while let Some(packet) = side.rx.recv().await {
                if pipe.tx.send(packet).await.is_err() {
                    break;
                }
            }
        };
        let download = async {
            while let Some(packet) = pipe.rx.recv().await {
                if side.tx.send(packet).await.is_err() {
                    break;
                }
            }
        };
        tokio::select! { _ = side.tx.closed() => {}, _ = upload => {}, _ = download => {} }
    });
    app
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn dropping_xudp_cancels_a_pending_first_connection() {
        let (started, starting) = tokio::sync::oneshot::channel();
        let (dropped, dropping) = tokio::sync::oneshot::channel::<()>();
        let pipe = xudp(&Target::new("fixture.invalid", 53), move |_| async move {
            let _dropped = dropped;
            let _ = started.send(());
            std::future::pending::<Result<BoxStream>>().await
        });
        pipe.tx.send(Packet { addr: Target::new("fixture.invalid", 53), data: vec![1] }).await.unwrap();
        starting.await.unwrap();
        drop(pipe);
        tokio::time::timeout(std::time::Duration::from_millis(500), dropping)
            .await
            .expect("a silent first connection must be cancelled when the association closes")
            .unwrap_err();
    }

    #[test]
    fn direct_udp_prefers_ipv4_when_dns_returns_aaaa_first() {
        let v6 = "[2001:db8::1]:19302".parse().unwrap();
        let v4 = "127.0.0.1:19302".parse().unwrap();
        assert_eq!(preferred_udp_addr(&[v6, v4]), Some(v4));
        assert_eq!(preferred_udp_addr(&[v6]), Some(v6));
    }

    #[tokio::test]
    async fn socks_addr_and_framing() {
        for t in [Target::new("1.2.3.4", 53), Target::new("::1", 443), Target::new("a.example", 80)] {
            let mut b = Vec::new();
            t.write_socks_addr(&mut b).unwrap();
            let (parsed, n) = parse_socks_addr(&b).unwrap();
            assert_eq!((parsed.to_string(), n), (t.to_string(), b.len()));
            assert_eq!(read_socks_addr(&mut &b[..]).await.unwrap().to_string(), t.to_string());
        }
        let f = Framing::Trojan;
        let pkts = [Packet { addr: Target::new("8.8.8.8", 53), data: b"one".to_vec() }, Packet { addr: Target::new("a.example", 9), data: vec![] }];
        let wire = [f.encode(true, &pkts[0]).unwrap(), f.encode(false, &pkts[1]).unwrap()].concat();
        let mut r = &wire[..];
        for p in &pkts {
            let got = f.decode(&mut r).await.unwrap().unwrap();
            assert_eq!((got.addr.to_string(), got.data), (p.addr.to_string(), p.data.clone()));
        }
    }

    #[tokio::test]
    async fn uot_non_connect_wire_format() {
        // Literal fixtures follow sing/common/uot's AddrParser, not SOCKS ATYP.
        let fixtures = [
            (Target::new("1.2.3.4", 53), vec![0, 1, 2, 3, 4, 0, 53, 0, 1, b'q']),
            (Target::new("::1", 5353), vec![1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0x14, 0xe9, 0, 1, b'q']),
            (Target::new("udp.test", 443), b"\x02\x08udp.test\x01\xbb\x00\x01q".to_vec()),
        ];
        let mut wire = Vec::new();
        for (addr, expected) in &fixtures {
            let packet = Packet { addr: addr.clone(), data: b"q".to_vec() };
            assert_eq!(Framing::Uot.encode(true, &packet).unwrap(), *expected);
            assert_eq!(Framing::Uot.encode(false, &packet).unwrap(), *expected);
            wire.extend_from_slice(expected);
            for n in 0..expected.len() {
                assert!(Framing::Uot.decode(&mut &expected[..n]).await.is_err());
            }
        }
        let (mut tx, mut rx) = tokio::io::duplex(3);
        let sender = tokio::spawn(async move {
            for byte in wire {
                tx.write_u8(byte).await.unwrap();
            }
        });
        for (addr, _) in &fixtures {
            let packet = Framing::Uot.decode(&mut rx).await.unwrap().unwrap();
            assert_eq!(packet.addr.to_string(), addr.to_string());
            assert_eq!(packet.data, b"q");
        }
        sender.await.unwrap();
        assert!(uot_frame(&Target::new("a", 1), &vec![0; 65536]).is_err());
        assert!(uot_frame(&Target::new(&"a".repeat(256), 1), b"").is_err());
        assert_eq!(Framing::Uot.decode(&mut &b"\x03"[..]).await.unwrap_err().kind(), std::io::ErrorKind::InvalidData);
    }

    #[tokio::test]
    async fn domain_ipv6_and_large_datagram_framing() {
        for target in [Target::new("stun.l.google.com", 19302), Target::new("2001:db8::1", 3478)] {
            let mut encoded = Vec::new();
            write_port_addr(&target, &mut encoded).unwrap();
            let (decoded, used) = parse_port_addr(&encoded).unwrap();
            assert_eq!(decoded.to_string(), target.to_string());
            assert_eq!(used, encoded.len());
            for n in 0..encoded.len() {
                assert!(parse_port_addr(&encoded[..n]).is_none());
            }
            let frame = xudp_frame(true, &target, b"STUN").unwrap();
            let reply = Framing::Xudp(target.clone()).decode(&mut frame.as_slice()).await.unwrap().unwrap();
            assert_eq!(reply.addr.to_string(), target.to_string());
            assert_eq!(reply.data, b"STUN");
        }
        assert!(xudp_frame(true, &Target::new("a", 1), &vec![0; 65536]).is_err());
        let bad_addr = [0, 5, 0, 0, 2, 1, 2, 0, 0];
        assert!(Framing::Xudp(Target::new("a", 1)).decode(&mut &bad_addr[..]).await.is_err());
    }

    #[tokio::test]
    async fn buffered_udp_stream_flushes_each_packet() {
        let (app, mut wire) = tokio::io::duplex(4096);
        let (client, side) = pipe_pair();
        over_stream(Box::new(tokio::io::BufStream::new(app)), Framing::Trojan, side.rx, side.tx, false);
        client.tx.send(Packet { addr: Target::new("stun.example", 19302), data: b"query".to_vec() }).await.unwrap();
        let packet = tokio::time::timeout(std::time::Duration::from_secs(1), Framing::Trojan.decode(&mut wire)).await.unwrap().unwrap().unwrap();
        assert_eq!(packet.data, b"query");
    }

    fn query() -> Packet {
        Packet { addr: Target::new("stun.example", 19302), data: b"query".to_vec() }
    }

    #[tokio::test]
    async fn blocked_stream_upload_stops_on_association_drop_or_remote_eof() {
        for remote_eof in [false, true] {
            let (local, mut remote) = tokio::io::duplex(1);
            let (dropped, drop_seen) = tokio::sync::oneshot::channel::<()>();
            let local = crate::util::keep_stream(Box::new(local), dropped);
            let (mut client, side) = pipe_pair();
            over_stream(local, Framing::Trojan, side.rx, side.tx, false);
            client.tx.send(query()).await.unwrap();
            // The frame cannot fit: observe upload start, then stop reading.
            remote.read_u8().await.unwrap();
            if remote_eof {
                remote.shutdown().await.unwrap();
                assert!(tokio::time::timeout(std::time::Duration::from_secs(1), client.rx.recv()).await.unwrap().is_none());
                assert!(client.tx.is_closed());
            } else {
                drop(client);
            }
            tokio::time::timeout(std::time::Duration::from_secs(1), drop_seen).await.unwrap().unwrap_err();
        }
    }

    #[tokio::test]
    async fn stream_upload_deadline_closes_both_directions() {
        let (local, mut remote) = tokio::io::duplex(1);
        let (dropped, drop_seen) = tokio::sync::oneshot::channel::<()>();
        let local = crate::util::keep_stream(Box::new(local), dropped);
        let (mut client, side) = pipe_pair();
        let relay = tokio::spawn(relay_stream(local, Framing::Trojan, side.rx, side.tx, false, std::time::Duration::from_millis(20)));
        client.tx.send(query()).await.unwrap();
        remote.read_u8().await.unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(1), relay).await.unwrap().unwrap();
        drop_seen.await.unwrap_err();
        assert!(client.tx.is_closed());
        assert!(client.rx.recv().await.is_none());
    }

    // Writes succeed, but flush never completes: its deadline and cancellation
    // must be the same as for write_all, including with buffered transports.
    struct PendingFlush {
        wire: tokio::io::DuplexStream,
        started: Option<tokio::sync::oneshot::Sender<()>>,
    }

    impl AsyncRead for PendingFlush {
        fn poll_read(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
            buf: &mut tokio::io::ReadBuf<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.wire).poll_read(cx, buf)
        }
    }

    impl tokio::io::AsyncWrite for PendingFlush {
        fn poll_write(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>, buf: &[u8]) -> std::task::Poll<std::io::Result<usize>> {
            std::pin::Pin::new(&mut self.wire).poll_write(cx, buf)
        }
        fn poll_flush(mut self: std::pin::Pin<&mut Self>, _: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
            if let Some(started) = self.started.take() {
                let _ = started.send(());
            }
            std::task::Poll::Pending
        }
        fn poll_shutdown(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.wire).poll_shutdown(cx)
        }
    }

    #[tokio::test]
    async fn blocked_flush_stops_on_association_drop_and_deadline() {
        for deadline in [false, true] {
            let (local, _remote) = tokio::io::duplex(4096);
            let (started, flush_seen) = tokio::sync::oneshot::channel();
            let (dropped, drop_seen) = tokio::sync::oneshot::channel::<()>();
            let local = crate::util::keep_stream(Box::new(PendingFlush { wire: local, started: Some(started) }), dropped);
            let (client, side) = pipe_pair();
            let timeout = if deadline { std::time::Duration::from_millis(20) } else { STREAM_WRITE_TIMEOUT };
            let relay = tokio::spawn(relay_stream(local, Framing::Trojan, side.rx, side.tx, false, timeout));
            client.tx.send(query()).await.unwrap();
            tokio::time::timeout(std::time::Duration::from_secs(1), flush_seen).await.unwrap().unwrap();
            if !deadline {
                drop(client);
            }
            tokio::time::timeout(std::time::Duration::from_secs(1), relay).await.unwrap().unwrap();
            drop_seen.await.unwrap_err();
        }
    }

    #[tokio::test]
    async fn upload_channel_closure_stops_silent_stream_download() {
        let (local, _remote) = tokio::io::duplex(4096);
        let (dropped, drop_seen) = tokio::sync::oneshot::channel::<()>();
        let local = crate::util::keep_stream(Box::new(local), dropped);
        let (mut client, side) = pipe_pair();
        over_stream(local, Framing::Trojan, side.rx, side.tx, false);
        drop(client.tx);
        tokio::time::timeout(std::time::Duration::from_secs(1), drop_seen).await.unwrap().unwrap_err();
        assert!(client.rx.recv().await.is_none());
    }

    #[tokio::test]
    async fn xudp_frames() {
        let t = Target::new("1.2.3.4", 53);
        let new = xudp_frame(true, &t, b"q").unwrap();
        assert_eq!(new, [&[0, 20, 0, 0, 1, 1, 2, 0, 53, 1, 1, 2, 3, 4][..], &[0; 8], &[0, 1, b'q']].concat());
        let keep = xudp_frame(false, &Target::new("::1", 5353), b"").unwrap();
        assert_eq!(&keep[..10], &[0, 24, 0, 0, 2, 1, 2, 0x14, 0xe9, 3]);
        // Server replies: Keep with a source, Keep without one, a KeepAlive, then End.
        let fallback = Target::new("9.9.9.9", 1);
        let mut wire = xudp_frame(false, &Target::new("5.6.7.8", 123), b"a").unwrap();
        wire.extend_from_slice(&[0, 4, 0, 0, 2, 1, 0, 1, b'b']);
        wire.extend_from_slice(&[0, 4, 0, 0, 4, 0]);
        wire.extend_from_slice(&[0, 4, 0, 0, 3, 0]);
        let f = Framing::Xudp(fallback);
        let mut r = &wire[..];
        let p = f.decode(&mut r).await.unwrap().unwrap();
        assert_eq!((p.addr.to_string(), p.data), ("5.6.7.8:123".into(), b"a".to_vec()));
        let p = f.decode(&mut r).await.unwrap().unwrap();
        assert_eq!((p.addr.to_string(), p.data), ("9.9.9.9:1".into(), b"b".to_vec()));
        assert!(f.decode(&mut r).await.unwrap().is_none());
    }
}
#[test]
fn ipv4_mapped_reply_addresses_match_the_original_ipv4_target() {
    let mut data = vec![4];
    data.extend_from_slice(&Ipv6Addr::from([0, 0, 0, 0, 0, 0xffff, 0x7f00, 1]).octets());
    data.extend_from_slice(&443u16.to_be_bytes());
    let (target, used) = parse_socks_addr(&data).unwrap();
    assert_eq!(used, 19);
    assert_eq!(target.to_string(), "127.0.0.1:443");
    let mut encoded = Vec::new();
    target.write_socks_addr(&mut encoded).unwrap();
    assert_eq!(encoded, [1, 127, 0, 0, 1, 1, 187]);
}

#[cfg(test)]
mod fragment_tests {
    use super::*;
    use std::time::{Duration, Instant};

    #[test]
    fn reordered_fragments_reject_duplicates_count_changes_and_wrong_addresses() {
        let mut fragments = DatagramFragments::default();
        let addr = Target::new("example.com", 53);
        let now = Instant::now();
        assert!(fragments.feed(1, 1, 2, addr.clone(), b"world", now).is_none());
        assert!(fragments.feed(1, 1, 2, addr.clone(), b"duplicate", now).is_none());
        assert!(fragments.feed(1, 0, 3, addr.clone(), b"wrong count", now).is_none());
        assert!(fragments.feed(1, 0, 2, Target::new("other.com", 53), b"wrong address", now).is_none());
        let packet = fragments.feed(1, 0, 2, addr, b"hello ", now).unwrap();
        assert_eq!(packet.data, b"hello world");
        assert!(fragments.partial.is_empty());
    }

    #[test]
    fn invalid_indices_oversized_packets_capacity_and_expiry_are_bounded() {
        let mut fragments = DatagramFragments::default();
        let addr = Target::new("example.com", 53);
        let now = Instant::now();
        assert!(fragments.feed(1, 0, 0, addr.clone(), b"x", now).is_none());
        assert!(fragments.feed(1, 1, 1, addr.clone(), b"x", now).is_none());
        assert!(fragments.feed(1, 0, 1, addr.clone(), &vec![0; MAX_PACKET + 1], now).is_none());
        assert!(fragments.partial.is_empty());
        for id in 0..128 {
            assert!(fragments.feed(id, 0, 2, addr.clone(), &vec![0; 40000], now).is_none());
        }
        assert!(fragments.feed(128, 0, 2, addr.clone(), b"x", now).is_none());
        assert_eq!(fragments.partial.len(), 128);
        assert!(fragments.feed(0, 1, 2, addr.clone(), &vec![0; 40000], now).is_none());
        assert_eq!(fragments.partial[&0].size, 40000);
        assert!(fragments.feed(128, 0, 2, addr, b"x", now + Duration::from_secs(10)).is_none());
        assert_eq!(fragments.partial.len(), 1);
    }
}
