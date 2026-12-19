//! mieru over TCP (enfein/mieru `docs/protocol.md` and `pkg/protocol`), one session per
//! underlying connection.
//!
//! Key: `PBKDF2-HMAC-SHA256(SHA256(password ‖ 0x00 ‖ username), SHA256(u64 BE unix
//! seconds of now rounded to 2 minutes), 64 iterations, 32 bytes)`; the server also accepts
//! the neighbouring slots. Each direction is XChaCha20-Poly1305 with a 24-byte nonce sent in
//! clear before its first segment and incremented (big-endian) before every later seal or
//! open; the client's first nonce ends with `SHA256(username ‖ nonce[..16])[..4]` so the
//! server can find the user. A segment is 32 bytes of metadata sealed alone (48 bytes),
//! then for data segments prefix padding, the sealed payload and suffix padding; session
//! segments carry only suffix padding. TCP has no acknowledgements or windows.
//!
//! The client opens a session (`openSessionRequest`) whose payload is the SOCKS5-style
//! request `05 cmd 00 address`, and reads `05 reply 00 bind-address` before the first data.
//! UDP rides the session after `UDP ASSOCIATE` as `00 len(u16) socks-udp-datagram ff`.
use std::collections::HashMap;
use std::num::NonZeroU32;
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, bail, Result};
use chacha20poly1305::aead::{Aead, KeyInit};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use log::debug;
use rand::{Rng, RngCore};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

use crate::udp::{pipe_pair, Packet, UdpPipe};
use crate::util::{BoxStream, Target};

const OPEN_SESSION_REQUEST: u8 = 2;
const OPEN_SESSION_RESPONSE: u8 = 3;
const CLOSE_SESSION_REQUEST: u8 = 4;
const CLOSE_SESSION_RESPONSE: u8 = 5;
const DATA_CLIENT_TO_SERVER: u8 = 6;
const DATA_SERVER_TO_CLIENT: u8 = 7;
const ACK_SERVER_TO_CLIENT: u8 = 9;
const DATA_SERVER_TO_CLIENT_LOW_ENTROPY: u8 = 11;
const METADATA: usize = 32;
const TAG: usize = 16;
const NONCE: usize = 24;
const MAX_SESSION_PAYLOAD: usize = 1024;
/// Data per segment; well under the limits of the reference implementation.
const MAX_DATA_PAYLOAD: usize = 8192;

#[derive(Clone, Debug)]
pub struct Mieru {
    pub server: String,
    pub port: u16,
    /// `port-range`: a random port in it for each connection.
    ports: Option<(u16, u16)>,
    username: String,
    password: String,
}

impl Mieru {
    pub fn parse(server: String, port: u16, options: &mut HashMap<String, String>) -> Result<Self> {
        let username = options.remove("username").filter(|u| !u.is_empty()).ok_or_else(|| anyhow!("mieru needs username"))?;
        let password = options.remove("password").filter(|p| !p.is_empty()).ok_or_else(|| anyhow!("mieru needs password"))?;
        match options.remove("transport").as_deref().map(str::to_ascii_uppercase).as_deref() {
            None | Some("TCP") => {}
            Some("UDP") => bail!("mieru over UDP is not supported (TCP is)"),
            Some(other) => bail!("mieru transport {other:?} must be TCP"),
        }
        let ports = match options.remove("port-range") {
            Some(range) => {
                let (a, b) = range.split_once('-').ok_or_else(|| anyhow!("mieru port-range must be begin-end"))?;
                let (a, b): (u16, u16) = (a.trim().parse()?, b.trim().parse()?);
                if a == 0 || a > b {
                    bail!("mieru port-range {range:?} is out of order");
                }
                Some((a, b))
            }
            None => None,
        };
        if server.is_empty() || (port == 0 && ports.is_none()) {
            bail!("mieru needs a server and a port");
        }
        Ok(Mieru { server, port: if port == 0 { ports.map_or(0, |p| p.0) } else { port }, ports, username, password })
    }

    pub fn parts(&self) -> Vec<String> {
        let mut parts =
            vec!["mieru".into(), self.server.clone(), self.port.to_string(), format!("username={}", self.username), format!("password={}", self.password)];
        if let Some((a, b)) = self.ports {
            parts.push(format!("port-range={a}-{b}"));
        }
        parts
    }

    fn key(&self, now: SystemTime) -> [u8; 32] {
        derive_key(&self.username, &self.password, now)
    }

    async fn session(&self, request: Vec<u8>) -> Result<Session> {
        let port = match self.ports {
            Some((a, b)) => rand::thread_rng().gen_range(a..=b),
            None => self.port,
        };
        let transport = crate::transport::Transport::new(self.server.clone(), port, false, None, false, None)?;
        let wire = transport.connect().await?;
        Session::open(wire, self.key(SystemTime::now()), &self.username, request).await
    }

    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        let mut request = vec![5, 1, 0];
        target.write_socks_addr(&mut request)?;
        Ok(self.session(request).await?.into_stream())
    }

    pub async fn open_udp(&self) -> Result<UdpPipe> {
        let mut request = vec![5, 3, 0];
        Target::new("0.0.0.0", 0).write_socks_addr(&mut request)?;
        let mut stream = self.session(request).await?.into_stream();
        let (app, side) = pipe_pair();
        let crate::udp::UdpPipe { tx, mut rx } = side;
        // A read primes the SOCKS reply before the first datagram is framed.
        tokio::spawn(async move {
            let (mut rd, mut wr) = tokio::io::split(&mut stream);
            let upload = async {
                while let Some(p) = rx.recv().await {
                    let mut datagram = vec![0, 0, 0];
                    if p.addr.write_socks_addr(&mut datagram).is_err() {
                        continue;
                    }
                    datagram.extend_from_slice(&p.data);
                    if datagram.len() > u16::MAX as usize {
                        continue;
                    }
                    let mut frame = vec![0];
                    frame.extend_from_slice(&(datagram.len() as u16).to_be_bytes());
                    frame.extend_from_slice(&datagram);
                    frame.push(0xff);
                    if wr.write_all(&frame).await.is_err() {
                        break;
                    }
                }
            };
            let download = async {
                while let Ok(0) = rd.read_u8().await {
                    let Ok(len) = rd.read_u16().await else { break };
                    let mut datagram = vec![0u8; len as usize];
                    if rd.read_exact(&mut datagram).await.is_err() {
                        break;
                    }
                    if rd.read_u8().await.ok() != Some(0xff) {
                        break;
                    }
                    let Some((addr, used)) = datagram.get(3..).and_then(crate::udp::parse_socks_addr) else { continue };
                    if tx.send(Packet { addr, data: datagram[3 + used..].to_vec() }).await.is_err() {
                        break;
                    }
                }
            };
            tokio::select! { _ = upload => {}, _ = download => {} }
        });
        Ok(app)
    }
}

/// `SHA256(password ‖ 0 ‖ username)` stretched with the 2-minute time salt.
pub fn derive_key(username: &str, password: &str, now: SystemTime) -> [u8; 32] {
    let mut hashed = Sha256::new();
    hashed.update(password.as_bytes());
    hashed.update([0u8]);
    hashed.update(username.as_bytes());
    let hashed = hashed.finalize();
    let seconds = now.duration_since(UNIX_EPOCH).unwrap_or_default().as_secs();
    // Round to the nearest 2 minutes, ties up (Go's `time.Round`).
    let rounded = (seconds + 60) / 120 * 120;
    let salt = Sha256::digest(rounded.to_be_bytes());
    let mut key = [0u8; 32];
    ring::pbkdf2::derive(ring::pbkdf2::PBKDF2_HMAC_SHA256, NonZeroU32::new(64).unwrap(), &salt, &hashed, &mut key);
    key
}

struct Sealer {
    cipher: XChaCha20Poly1305,
    nonce: [u8; NONCE],
    started: bool,
}

impl Sealer {
    fn new(key: &[u8; 32], nonce: [u8; NONCE]) -> Self {
        Sealer { cipher: XChaCha20Poly1305::new(key.into()), nonce, started: false }
    }

    fn advance(&mut self) {
        if self.started {
            for byte in self.nonce.iter_mut().rev() {
                *byte = byte.wrapping_add(1);
                if *byte != 0 {
                    break;
                }
            }
        }
        self.started = true;
    }

    fn seal(&mut self, plain: &[u8]) -> Vec<u8> {
        self.advance();
        self.cipher.encrypt(XNonce::from_slice(&self.nonce), plain).expect("XChaCha20-Poly1305 seal")
    }

    fn open(&mut self, sealed: &[u8]) -> Result<Vec<u8>> {
        self.advance();
        self.cipher
            .decrypt(XNonce::from_slice(&self.nonce), sealed)
            .map_err(|_| anyhow!("mieru: segment does not authenticate (wrong user, password or clock?)"))
    }
}

fn minutes() -> u32 {
    (SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs() / 60) as u32
}

fn padding(len: usize) -> Vec<u8> {
    let mut out = vec![0u8; len];
    rand::thread_rng().fill_bytes(&mut out);
    out
}

/// The client's side of one mieru session; `into_stream` hands it to the application.
struct Session {
    wire: BoxStream,
    send: Sealer,
    first_nonce: Option<[u8; NONCE]>,
    key: [u8; 32],
    id: u32,
    seq: u32,
}

impl Session {
    async fn open(wire: BoxStream, key: [u8; 32], username: &str, request: Vec<u8>) -> Result<Self> {
        if request.len() > MAX_SESSION_PAYLOAD {
            bail!("mieru request too long");
        }
        let mut nonce = [0u8; NONCE];
        rand::thread_rng().fill_bytes(&mut nonce);
        // The user hint lets the server find whose key this is.
        let mut hint = Sha256::new();
        hint.update(username.as_bytes());
        hint.update(&nonce[..16]);
        nonce[20..].copy_from_slice(&hint.finalize()[..4]);
        let mut session =
            Session { wire, send: Sealer::new(&key, nonce), first_nonce: Some(nonce), key, id: rand::thread_rng().gen_range(1..u32::MAX), seq: 0 };
        let segment = session.session_segment(OPEN_SESSION_REQUEST, &request);
        session.wire.write_all(&segment).await?;
        session.wire.flush().await?;
        Ok(session)
    }

    fn prefix(&mut self) -> Vec<u8> {
        self.first_nonce.take().map(|n| n.to_vec()).unwrap_or_default()
    }

    fn session_segment(&mut self, protocol: u8, payload: &[u8]) -> Vec<u8> {
        let suffix = rand::thread_rng().gen_range(0..=255usize);
        let mut meta = [0u8; METADATA];
        meta[0] = protocol;
        meta[2..6].copy_from_slice(&minutes().to_be_bytes());
        meta[6..10].copy_from_slice(&self.id.to_be_bytes());
        meta[10..14].copy_from_slice(&self.seq.to_be_bytes());
        meta[15..17].copy_from_slice(&(payload.len() as u16).to_be_bytes());
        meta[17] = suffix as u8;
        self.seq = self.seq.wrapping_add(1);
        let mut out = self.prefix();
        out.extend_from_slice(&self.send.seal(&meta));
        if !payload.is_empty() {
            out.extend_from_slice(&self.send.seal(payload));
        }
        out.extend_from_slice(&padding(suffix));
        out
    }

    fn data_segment(&mut self, payload: &[u8]) -> Vec<u8> {
        let (prefix, suffix) = (rand::thread_rng().gen_range(0..=255usize), rand::thread_rng().gen_range(0..=255usize));
        let mut meta = [0u8; METADATA];
        meta[0] = DATA_CLIENT_TO_SERVER;
        meta[2..6].copy_from_slice(&minutes().to_be_bytes());
        meta[6..10].copy_from_slice(&self.id.to_be_bytes());
        meta[10..14].copy_from_slice(&self.seq.to_be_bytes());
        meta[18..20].copy_from_slice(&4096u16.to_be_bytes());
        meta[21] = prefix as u8;
        meta[22..24].copy_from_slice(&(payload.len() as u16).to_be_bytes());
        meta[24] = suffix as u8;
        self.seq = self.seq.wrapping_add(1);
        let mut out = self.prefix();
        out.extend_from_slice(&self.send.seal(&meta));
        out.extend_from_slice(&padding(prefix));
        out.extend_from_slice(&self.send.seal(payload));
        out.extend_from_slice(&padding(suffix));
        out
    }

    fn into_stream(mut self) -> BoxStream {
        let (app, bridge) = tokio::io::duplex(64 * 1024);
        let (mut app_rd, mut app_wr) = tokio::io::split(bridge);
        let wire = std::mem::replace(&mut self.wire, Box::new(tokio::io::empty()));
        let (mut wire_rd, mut wire_wr) = tokio::io::split(wire);
        let (key, id) = (self.key, self.id);
        let mut sender = self;
        let mut tasks = tokio::task::JoinSet::new();
        tasks.spawn(async move {
            let upload = async move {
                let mut buf = vec![0u8; MAX_DATA_PAYLOAD];
                loop {
                    let n = match app_rd.read(&mut buf).await {
                        Ok(0) | Err(_) => break,
                        Ok(n) => n,
                    };
                    let segment = sender.data_segment(&buf[..n]);
                    if wire_wr.write_all(&segment).await.is_err() {
                        return;
                    }
                }
                let segment = sender.session_segment(CLOSE_SESSION_REQUEST, &[]);
                let _ = wire_wr.write_all(&segment).await;
                let _ = wire_wr.flush().await;
            };
            let download = async move {
                if let Err(e) = download(&mut wire_rd, &mut app_wr, &key, id).await {
                    debug!("mieru session {id}: {e:#}");
                }
                let _ = app_wr.shutdown().await;
            };
            tokio::join!(upload, download);
        });
        crate::util::keep_stream(Box::new(app), tasks)
    }
}

/// Server segments into application bytes, after the SOCKS reply. `Ok(true)` when the
/// server closed the session.
async fn download<R: AsyncRead + Unpin, W: AsyncWrite + Unpin>(rd: &mut R, out: &mut W, key: &[u8; 32], id: u32) -> Result<bool> {
    let mut nonce = [0u8; NONCE];
    rd.read_exact(&mut nonce).await?;
    let mut open = Sealer::new(key, nonce);
    let mut reply: Option<Vec<u8>> = Some(Vec::new());
    loop {
        let mut sealed = [0u8; METADATA + TAG];
        match rd.read_exact(&mut sealed).await {
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(false),
            Err(e) => return Err(e.into()),
        }
        let meta = open.open(&sealed)?;
        let protocol = meta[0];
        let session = u32::from_be_bytes(meta[6..10].try_into().unwrap());
        let (prefix, len, suffix) = match protocol {
            OPEN_SESSION_RESPONSE | CLOSE_SESSION_REQUEST | CLOSE_SESSION_RESPONSE => {
                if meta[14] != 0 {
                    bail!("mieru: the server refused the session (status {})", meta[14]);
                }
                (0, u16::from_be_bytes([meta[15], meta[16]]) as usize, meta[17] as usize)
            }
            DATA_SERVER_TO_CLIENT | ACK_SERVER_TO_CLIENT | DATA_SERVER_TO_CLIENT_LOW_ENTROPY => {
                if protocol == DATA_SERVER_TO_CLIENT_LOW_ENTROPY || meta[1] != 0 {
                    bail!("mieru: low-entropy segments are not supported");
                }
                (meta[21] as usize, u16::from_be_bytes([meta[22], meta[23]]) as usize, meta[24] as usize)
            }
            other => bail!("mieru: unexpected segment type {other}"),
        };
        skip(rd, prefix).await?;
        let payload = if len > 0 {
            let mut sealed = vec![0u8; len + TAG];
            rd.read_exact(&mut sealed).await?;
            open.open(&sealed)?
        } else {
            Vec::new()
        };
        skip(rd, suffix).await?;
        if session != id {
            continue;
        }
        match protocol {
            CLOSE_SESSION_REQUEST | CLOSE_SESSION_RESPONSE => return Ok(true),
            DATA_SERVER_TO_CLIENT if !payload.is_empty() => {
                let data = match reply.as_mut() {
                    Some(head) => {
                        head.extend_from_slice(&payload);
                        let Some(used) = socks_reply_len(head) else { continue };
                        if head[1] != 0 {
                            bail!("mieru: the server could not reach the destination (SOCKS reply {})", head[1]);
                        }
                        let rest = head.split_off(used);
                        reply = None;
                        rest
                    }
                    None => payload,
                };
                if !data.is_empty() {
                    out.write_all(&data).await?;
                }
            }
            _ => {}
        }
    }
}

/// Bytes in a complete `05 rep 00 address`, once it has all arrived.
fn socks_reply_len(head: &[u8]) -> Option<usize> {
    if head.len() < 4 {
        return None;
    }
    let addr = match head[3] {
        1 => 4,
        4 => 16,
        3 => 1 + *head.get(4)? as usize,
        _ => return Some(head.len().max(4)),
    };
    let total = 4 + addr + 2;
    (head.len() >= total).then_some(total)
}

async fn skip<R: AsyncRead + Unpin>(rd: &mut R, mut len: usize) -> Result<()> {
    let mut buf = [0u8; 256];
    while len > 0 {
        let n = len.min(buf.len());
        rd.read_exact(&mut buf[..n]).await?;
        len -= n;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn dropping_a_stream_cancels_workers_waiting_for_the_server_reply() {
        let (wire, _peer) = tokio::io::duplex(65536);
        let (closed, released) = tokio::sync::oneshot::channel::<()>();
        let wire = crate::util::keep_stream(Box::new(wire), closed);
        let mut request = vec![5, 1, 0];
        Target::new("example.test", 443).write_socks_addr(&mut request).unwrap();
        let session = Session::open(wire, [1; 32], "alice", request).await.unwrap();
        let stream = session.into_stream();
        tokio::task::yield_now().await;
        drop(stream);
        tokio::time::timeout(std::time::Duration::from_secs(1), released).await.expect("dropping a mieru stream must release a silent peer").unwrap_err();
    }

    /// A mieru server for tests, written from the protocol document.
    async fn serve(mut wire: tokio::io::DuplexStream, key: [u8; 32], username: &str) -> Vec<u8> {
        let mut nonce = [0u8; NONCE];
        wire.read_exact(&mut nonce).await.unwrap();
        let mut hint = Sha256::new();
        hint.update(username.as_bytes());
        hint.update(&nonce[..16]);
        assert_eq!(&nonce[20..], &hint.finalize()[..4], "the user hint");
        let mut open = Sealer::new(&key, nonce);
        let mut sealed = [0u8; METADATA + TAG];
        wire.read_exact(&mut sealed).await.unwrap();
        let meta = open.open(&sealed).unwrap();
        assert_eq!(meta[0], OPEN_SESSION_REQUEST);
        let id = u32::from_be_bytes(meta[6..10].try_into().unwrap());
        let len = u16::from_be_bytes([meta[15], meta[16]]) as usize;
        let mut sealed = vec![0u8; len + TAG];
        wire.read_exact(&mut sealed).await.unwrap();
        let request = open.open(&sealed).unwrap();
        skip(&mut wire, meta[17] as usize).await.unwrap();
        // The server's own direction.
        let mut server_nonce = [0u8; NONCE];
        rand::thread_rng().fill_bytes(&mut server_nonce);
        let mut seal = Sealer::new(&key, server_nonce);
        let mut out = server_nonce.to_vec();
        let mut meta = [0u8; METADATA];
        meta[0] = OPEN_SESSION_RESPONSE;
        meta[6..10].copy_from_slice(&id.to_be_bytes());
        out.extend_from_slice(&seal.seal(&meta));
        let data = |seal: &mut Sealer, payload: &[u8]| {
            let mut meta = [0u8; METADATA];
            meta[0] = DATA_SERVER_TO_CLIENT;
            meta[6..10].copy_from_slice(&id.to_be_bytes());
            meta[21] = 7;
            meta[22..24].copy_from_slice(&(payload.len() as u16).to_be_bytes());
            meta[24] = 3;
            let mut out = seal.seal(&meta);
            out.extend_from_slice(&[1; 7]);
            out.extend_from_slice(&seal.seal(payload));
            out.extend_from_slice(&[2; 3]);
            out
        };
        // The reply split over two segments, then data.
        out.extend_from_slice(&data(&mut seal, &[5, 0]));
        out.extend_from_slice(&data(&mut seal, &[0, 1, 192, 0, 2, 1, 0, 80, b'h', b'i']));
        wire.write_all(&out).await.unwrap();
        // Echo the client's data segments until it closes.
        let mut received = Vec::new();
        loop {
            let mut sealed = [0u8; METADATA + TAG];
            if wire.read_exact(&mut sealed).await.is_err() {
                break;
            }
            let meta = open.open(&sealed).unwrap();
            if meta[0] == CLOSE_SESSION_REQUEST {
                skip(&mut wire, meta[17] as usize).await.unwrap();
                let mut close = [0u8; METADATA];
                close[0] = CLOSE_SESSION_RESPONSE;
                close[6..10].copy_from_slice(&id.to_be_bytes());
                let sealed = seal.seal(&close);
                let _ = wire.write_all(&sealed).await;
                break;
            }
            assert_eq!(meta[0], DATA_CLIENT_TO_SERVER);
            skip(&mut wire, meta[21] as usize).await.unwrap();
            let len = u16::from_be_bytes([meta[22], meta[23]]) as usize;
            let mut sealed = vec![0u8; len + TAG];
            wire.read_exact(&mut sealed).await.unwrap();
            let payload = open.open(&sealed).unwrap();
            skip(&mut wire, meta[24] as usize).await.unwrap();
            received.extend_from_slice(&payload);
            let echo = data(&mut seal, &payload);
            wire.write_all(&echo).await.unwrap();
        }
        let _ = received;
        request
    }

    #[tokio::test]
    async fn a_session_carries_the_request_reply_and_data_both_ways() {
        let key = derive_key("alice", "secret", SystemTime::now());
        let (client, server) = tokio::io::duplex(1 << 20);
        let server = tokio::spawn(serve(server, key, "alice"));
        let mut request = vec![5, 1, 0];
        Target::new("example.com", 443).write_socks_addr(&mut request).unwrap();
        let session = Session::open(Box::new(client), key, "alice", request.clone()).await.unwrap();
        let mut stream = session.into_stream();
        let mut first = [0u8; 2];
        stream.read_exact(&mut first).await.unwrap();
        assert_eq!(&first, b"hi", "the SOCKS reply is consumed, the bytes after it are data");
        let big: Vec<u8> = (0..30_000u32).map(|i| (i % 253) as u8).collect();
        stream.write_all(&big).await.unwrap();
        let mut echoed = vec![0u8; big.len()];
        stream.read_exact(&mut echoed).await.unwrap();
        assert_eq!(echoed, big);
        stream.shutdown().await.unwrap();
        let mut rest = Vec::new();
        let _ = stream.read_to_end(&mut rest).await;
        assert_eq!(server.await.unwrap(), request, "the request rode the open-session segment");
    }

    #[test]
    fn keys_follow_the_two_minute_slot_and_lines_round_trip() {
        let at = |s: u64| UNIX_EPOCH + std::time::Duration::from_secs(s);
        assert_eq!(derive_key("u", "p", at(1_000_000_020)), derive_key("u", "p", at(1_000_000_079)), "same slot");
        assert_ne!(derive_key("u", "p", at(1_000_000_020)), derive_key("u", "p", at(1_000_000_200)));
        assert_ne!(derive_key("u", "p", at(1_000_000_020)), derive_key("v", "p", at(1_000_000_020)));
        // The same construction spelled out: rounding 1_000_000_020 gives 1_000_000_080.
        let mut hashed = Sha256::new();
        hashed.update(b"p\0u");
        let salt = Sha256::digest(1_000_000_080u64.to_be_bytes());
        let mut expected = [0u8; 32];
        ring::pbkdf2::derive(ring::pbkdf2::PBKDF2_HMAC_SHA256, NonZeroU32::new(64).unwrap(), &salt, &hashed.finalize(), &mut expected);
        assert_eq!(derive_key("u", "p", at(1_000_000_020)), expected);
        let (_, def) = crate::config::parse_proxy("M = mieru, m.example, 2999, username=u, password=p, port-range=2000-2010").unwrap();
        let line = def.to_line("M");
        assert!(line.contains("username=u") && line.contains("port-range=2000-2010"), "{line}");
        assert!(crate::config::parse_proxy("M = mieru, m.example, 2999, username=u, password=p, transport=UDP").is_err());
        assert!(crate::config::parse_proxy("M = mieru, m.example, 2999, password=p").is_err());
        let mut nonce = Sealer::new(&[0; 32], [0xff; NONCE]);
        nonce.advance();
        nonce.advance();
        assert_eq!(nonce.nonce, [0; NONCE], "the nonce counts as one big-endian number");
    }
}
