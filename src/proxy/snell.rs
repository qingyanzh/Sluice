//! Snell framed TCP/UDP, reusable transports and v5 QUIC proxy envelopes.
use crate::{
    transport::Transport,
    udp::{pipe_pair, Packet, UdpPipe},
    util::{BoxStream, Host, Target},
};
use aes_gcm::{
    aead::{Aead, KeyInit},
    Aes128Gcm,
};
use anyhow::{anyhow, bail, Context, Result};
use chacha20poly1305::ChaCha20Poly1305;
use log::debug;
use parking_lot::Mutex;
use rand::RngCore;
use std::sync::atomic::{AtomicU64, Ordering};
use std::{
    collections::HashMap,
    sync::Arc,
    time::{Duration, Instant},
};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

static NEXT_TRACE: AtomicU64 = AtomicU64::new(1);

#[derive(Clone, Debug)]
pub struct Config {
    pub server: String,
    pub port: u16,
    psk: String,
    version: u8,
    obfs: Option<(bool, String)>,
    reuse: bool,
    udp_port: Option<u16>,
    shadow_tls: Option<crate::proxy::shadowtls::ShadowTlsOpts>,
}
impl Config {
    pub fn supports_udp(&self) -> bool {
        self.version >= 3
    }

    pub fn parse(server: String, port: u16, params: &mut HashMap<String, String>) -> Result<Self> {
        let psk = params.remove("psk").ok_or_else(|| anyhow!("Snell needs psk"))?;
        if psk.is_empty() {
            bail!("Snell psk cannot be empty");
        }
        let version = params.remove("version").map_or(Ok(3), |v| v.parse::<u8>())?;
        if !(1..=5).contains(&version) {
            bail!("Snell version must be 1 through 5");
        }
        let reuse = match params.remove("reuse").as_deref() {
            None => version == 2,
            Some("true" | "1") => true,
            Some("false" | "0") if version != 2 => false,
            Some("false" | "0") => bail!("Snell version 2 always uses reusable connections"),
            _ => bail!("Snell reuse must be true or false"),
        };
        if reuse && matches!(version, 1 | 3) {
            bail!("Snell reuse requires version 2, 4 or 5");
        }
        let udp_port = params.remove("udp-port").map(|value| value.parse::<u16>()).transpose()?;
        if udp_port == Some(0) {
            bail!("Snell udp-port must not be zero");
        }
        let obfs = match params.remove("obfs").as_deref() {
            None | Some("none") => None,
            Some(mode @ ("http" | "tls")) => Some((mode == "tls", params.remove("obfs-host").unwrap_or_else(|| "www.bing.com".into()))),
            Some(_) => bail!("Snell obfs must be http or tls"),
        };
        let shadow_tls = params
            .remove("shadow-tls-password")
            .map(|password| {
                let sni = params.remove("shadow-tls-sni").ok_or_else(|| anyhow!("shadow-tls-password needs shadow-tls-sni"))?;
                crate::proxy::shadowtls::ShadowTlsOpts::new(&password, &sni, params.remove("shadow-tls-version").as_deref())
            })
            .transpose()?;
        if shadow_tls.is_some() && obfs.is_some() {
            bail!("shadow-tls cannot be combined with obfs");
        }
        Ok(Self { server, port, psk, version, obfs, reuse, udp_port, shadow_tls })
    }
    pub fn parts(&self) -> Vec<String> {
        let mut parts = vec![
            "snell".into(),
            self.server.clone(),
            self.port.to_string(),
            format!("psk={}", self.psk),
            format!("version={}", self.version),
            format!("reuse={}", self.reuse),
        ];
        if let Some(port) = self.udp_port {
            parts.push(format!("udp-port={port}"));
        }
        if let Some((tls, host)) = &self.obfs {
            parts.push(format!("obfs={}", if *tls { "tls" } else { "http" }));
            parts.push(format!("obfs-host={host}"));
        }
        if let Some(outer) = &self.shadow_tls {
            parts.extend([format!("shadow-tls-password={}", outer.password), format!("shadow-tls-sni={}", outer.sni), "shadow-tls-version=3".into()]);
        }
        parts
    }
}
pub struct Snell {
    config: Config,
    transport: Transport,
    pool: Arc<Mutex<Vec<IdleSession>>>,
}
type ReadFrames = Framing<tokio::io::ReadHalf<BoxStream>>;
type WriteFrames = Framing<tokio::io::WriteHalf<BoxStream>>;
struct IdleSession {
    read: ReadFrames,
    write: WriteFrames,
    since: Instant,
    uses: u8,
}
impl Snell {
    pub fn new(config: Config) -> Result<Self> {
        let transport = Transport::new(config.server.clone(), config.port, false, None, false, None)?;
        Ok(Self { config, transport, pool: Arc::new(Mutex::new(Vec::new())) })
    }
    async fn session(&self, header: &[u8]) -> Result<(Framing<tokio::io::ReadHalf<BoxStream>>, Framing<tokio::io::WriteHalf<BoxStream>>)> {
        let mut wire = self.transport.connect().await?;
        if let Some(outer) = &self.config.shadow_tls {
            wire = crate::proxy::shadowtls::connect(wire, outer).await?;
        }
        if let Some((tls, host)) = &self.config.obfs {
            wire = crate::proxy::obfs::simple_obfs(wire, *tls, host, "/", self.config.port);
        }
        let (read, write) = tokio::io::split(wire);
        let read = Framing::new(read, &self.config);
        let mut write = Framing::new(write, &self.config);
        write.write_frame(header).await?;
        // The response may be coalesced with the destination's first data.
        // Waiting here deadlocks protocols such as HTTP/TLS that write first.
        Ok((read, write))
    }
    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        let host = target.host_str();
        if host.len() > 255 {
            bail!("Snell destination name exceeds 255 bytes");
        }
        // Never reuse a direct transport inside a relay chain: doing so would
        // bypass the supplied prefix. That prefix owns this connection.
        let reusable = self.config.reuse && !crate::transport::supplied();
        let mut header = vec![1, if reusable || self.config.version == 2 { 5 } else { 1 }, 0, host.len() as u8];
        header.extend_from_slice(host.as_bytes());
        header.extend_from_slice(&target.port.to_be_bytes());
        let idle = if reusable {
            let mut pool = self.pool.lock();
            pool.retain(|session| session.since.elapsed() < Duration::from_secs(15));
            pool.pop()
        } else {
            None
        };
        let (mut read, mut write, uses) = match idle {
            Some(mut idle) => match idle.write.write_frame(&header).await {
                Ok(()) => (idle.read, idle.write, idle.uses + 1),
                Err(_) => {
                    let (read, write) = self.session(&header).await?;
                    (read, write, 1)
                }
            },
            None => {
                let (read, write) = self.session(&header).await?;
                (read, write, 1)
            }
        };
        let pool = self.pool.clone();
        let (app, inner) = tokio::io::duplex(65536);
        let (mut input, mut output) = tokio::io::split(inner);
        let mut tasks = tokio::task::JoinSet::new();
        let trace = NEXT_TRACE.fetch_add(1, Ordering::Relaxed);
        let version = self.config.version;
        let obfs = self.config.obfs.as_ref().map_or("none", |(tls, _)| if *tls { "tls" } else { "http" });
        tasks.spawn(async move {
            debug!("Snell TCP {trace}: v{version}, obfs={obfs}, opened");
            let upload = async {
                let mut bytes = [0; 0x3fff];
                loop {
                    let count = input.read(&mut bytes).await?;
                    if count == 0 {
                        if reusable {
                            write.write_frame(&[]).await?;
                        } else {
                            write.io.shutdown().await?;
                        }
                        break;
                    }
                    write.write_stream(&bytes[..count]).await?;
                }
                Ok::<_, anyhow::Error>(())
            };
            let download = async {
                let mut first = true;
                loop {
                    let mut bytes = read.read_frame().await?;
                    if bytes.is_empty() {
                        break;
                    }
                    if first {
                        if bytes[0] != 0 {
                            if bytes[0] == 2 {
                                bail!("Snell server rejected tunnel (command 2, error code {:?})", bytes.get(1));
                            }
                            bail!("Snell server rejected tunnel (command {})", bytes[0]);
                        }
                        bytes.remove(0);
                        first = false;
                    }
                    output.write_all(&bytes).await?;
                }
                output.shutdown().await?;
                Ok::<_, anyhow::Error>(())
            };
            let result = tokio::try_join!(async { upload.await.context("Snell TCP upload") }, async { download.await.context("Snell TCP download") },);
            if let Err(error) = &result {
                debug!("Snell TCP {trace}: {error:#}");
            }
            if result.is_ok() && reusable && uses < 2 {
                // Both zero chunks were observed; no bytes from this request may
                // leak into the next one. Bound age, pool size and server reuse.
                let mut pool = pool.lock();
                if pool.len() < 10 {
                    pool.push(IdleSession { read, write, since: Instant::now(), uses });
                }
            }
            debug!("Snell TCP {trace}: worker ended");
        });
        Ok(crate::util::keep_stream(Box::new(app), tasks))
    }
    pub async fn open_udp(&self) -> Result<UdpPipe> {
        if self.config.version == 5 && !crate::transport::supplied() {
            return self.open_udp_v5().await;
        }
        self.open_udp_tcp().await
    }

    async fn open_udp_tcp(&self) -> Result<UdpPipe> {
        if self.config.version < 3 {
            bail!("Snell UDP requires version 3 or later");
        }
        let (mut read, mut write) = self.session(&[1, 6, 0]).await?;
        let (app, mut side) = pipe_pair();
        let mut needs_reply = true;
        tokio::spawn(async move {
            let upload = async {
                while let Some(packet) = side.rx.recv().await {
                    let mut data = vec![1];
                    match &packet.addr.host {
                        Host::Ip(std::net::IpAddr::V4(ip)) => {
                            data.extend_from_slice(&[0, 4]);
                            data.extend_from_slice(&ip.octets());
                        }
                        Host::Ip(std::net::IpAddr::V6(ip)) => {
                            data.extend_from_slice(&[0, 6]);
                            data.extend_from_slice(&ip.octets());
                        }
                        Host::Domain(name) => {
                            if name.len() > 255 {
                                continue;
                            }
                            data.push(name.len() as u8);
                            data.extend_from_slice(name.as_bytes());
                        }
                    }
                    data.extend_from_slice(&packet.addr.port.to_be_bytes());
                    data.extend_from_slice(&packet.data);
                    if data.len() <= 0x3fff {
                        write.write_frame(&data).await?;
                    }
                }
                Ok::<_, anyhow::Error>(())
            };
            let download = async {
                loop {
                    let mut data = read.read_frame().await?;
                    if needs_reply {
                        if data.first() != Some(&0) {
                            bail!("Snell server rejected UDP tunnel");
                        }
                        data.remove(0);
                        needs_reply = false;
                        if data.is_empty() {
                            continue;
                        }
                    }
                    match data.first() {
                        Some(4) => data[0] = 1,
                        Some(6) => data[0] = 4,
                        _ => bail!("invalid Snell UDP reply"),
                    }
                    let (addr, offset) = crate::udp::parse_socks_addr(&data).ok_or_else(|| anyhow!("invalid Snell UDP address"))?;
                    if side.tx.send(Packet { addr, data: data[offset..].to_vec() }).await.is_err() {
                        break;
                    }
                }
                Ok::<_, anyhow::Error>(())
            };
            tokio::select! { _ = side.tx.closed() => {}, _ = upload => {}, _ = download => {} }
        });
        Ok(app)
    }

    async fn open_udp_v5(&self) -> Result<UdpPipe> {
        let server = crate::util::resolve_proxy(&self.config.server, self.config.udp_port.unwrap_or(self.config.port))
            .await?
            .into_iter()
            .next()
            .ok_or_else(|| anyhow!("no Snell UDP server address"))?;
        let fallback = Snell::new(self.config.clone())?;
        let config = self.config.clone();
        let (app, mut side) = pipe_pair();
        tokio::spawn(crate::util::with_binding(crate::util::binding(), async move {
            let mut normal: Option<tokio::sync::mpsc::Sender<Packet>> = None;
            let mut quic = HashMap::<String, tokio::sync::mpsc::Sender<Packet>>::new();
            while let Some(packet) = side.rx.recv().await {
                let key = packet.addr.to_string();
                quic.retain(|_, tx| !tx.is_closed());
                let initial = packet.data.len() >= 7 && packet.data[0] & 0xc0 == 0xc0 && packet.data[1..5] != [0, 0, 0, 0];
                if !quic.contains_key(&key) && initial && quic.len() < 64 {
                    let Ok(mut socket) = crate::util::udp_socket(&server) else { continue };
                    if socket.connect(server).await.is_err() {
                        continue;
                    }
                    let (tx, mut rx) = tokio::sync::mpsc::channel::<Packet>(32);
                    quic.insert(key.clone(), tx);
                    let back = side.tx.clone();
                    let target = packet.addr.clone();
                    let config = config.clone();
                    let binding = crate::util::binding();
                    tokio::spawn(async move {
                        let mut first = true;
                        let mut replied = false;
                        let mut sent = Instant::now();
                        let mut buffer = vec![0; 65535];
                        loop {
                            tokio::select! {
                                _ = back.closed() => break,
                                _ = tokio::time::sleep(Duration::from_secs(120)) => break,
                                packet = rx.recv() => {
                                    let Some(packet) = packet else { break };
                                    if !first && !replied && sent.elapsed() >= Duration::from_millis(100)
                                        && packet.data.first().is_some_and(|byte| byte & 0xc0 == 0xc0) {
                                        // If the envelope was lost, raw Initial retries
                                        // cannot create the server's mapping. A fresh
                                        // source flow may safely authenticate it again.
                                        let Ok(retry) = crate::util::udp_socket(&server) else { break };
                                        if retry.connect(server).await.is_err() { break; }
                                        socket = retry;
                                        first = true;
                                    }
                                    let payload = if first {
                                        match quic_envelope(&config, &target, &packet.data).await {
                                            Ok(payload) => payload,
                                            Err(_) => break,
                                        }
                                    } else { packet.data };
                                    if socket.send(&payload).await.is_err() { break; }
                                    first = false;
                                    sent = Instant::now();
                                },
                                received = socket.recv(&mut buffer) => {
                                    let Ok(count) = received else { break };
                                    if !replied { crate::util::in_binding(binding.clone(), || crate::util::note_udp_reply(&server)); }
                                    replied = true;
                                    if back.send(Packet { addr: target.clone(), data: buffer[..count].to_vec() }).await.is_err() { break; }
                                },
                            }
                        }
                    });
                }
                if let Some(tx) = quic.get(&key) {
                    let _ = tx.try_send(packet);
                    continue;
                }
                if normal.as_ref().is_none_or(|tx| tx.is_closed()) {
                    let Ok(pipe) = fallback.open_udp_tcp().await else { continue };
                    normal = Some(pipe.tx);
                    let mut rx = pipe.rx;
                    let back = side.tx.clone();
                    tokio::spawn(async move {
                        loop {
                            tokio::select! {
                                _ = back.closed() => break,
                                packet = rx.recv() => match packet {
                                    Some(packet) => if back.send(packet).await.is_err() { break; },
                                    None => break,
                                }
                            }
                        }
                    });
                }
                if let Some(tx) = &normal {
                    let _ = tx.send(packet).await;
                }
            }
        }));
        Ok(app)
    }
}

/// Snell v5's first QUIC packet authenticates the destination in a standalone
/// salted AEAD envelope. Once installed, that source flow carries raw QUIC.
async fn quic_envelope(config: &Config, target: &Target, packet: &[u8]) -> Result<Vec<u8>> {
    let host = target.host_str();
    if host.len() > 255 || packet.is_empty() {
        bail!("invalid Snell QUIC destination or packet");
    }
    let mut payload = vec![1, 1, 0, host.len() as u8];
    payload.extend_from_slice(host.as_bytes());
    payload.extend_from_slice(&target.port.to_be_bytes());
    payload.extend_from_slice(packet);
    let mut framing = Framing::new(Vec::new(), config);
    framing.write_frame_with_padding(&payload, Some(0)).await?;
    Ok(framing.io)
}

enum Cipher {
    Aes(Box<Aes128Gcm>),
    ChaCha(Box<ChaCha20Poly1305>),
}
struct Framing<T> {
    io: T,
    psk: String,
    version: u8,
    cipher: Option<Cipher>,
    nonce: [u8; 12],
    last_write: Option<Instant>,
    payload_limit: usize,
}
impl<T> Framing<T> {
    fn new(io: T, config: &Config) -> Self {
        Self { io, psk: config.psk.clone(), version: config.version, cipher: None, nonce: [0; 12], last_write: None, payload_limit: 1421 }
    }
    fn init(&mut self, salt: &[u8]) -> Result<()> {
        let mut key = [0; 32];
        let params = argon2::Params::new(8, 3, 1, Some(32)).map_err(|e| anyhow!("{e}"))?;
        argon2::Argon2::new(argon2::Algorithm::Argon2id, argon2::Version::V0x13, params)
            .hash_password_into(self.psk.as_bytes(), salt, &mut key)
            .map_err(|e| anyhow!("{e}"))?;
        self.cipher = Some(if self.version == 1 {
            Cipher::ChaCha(Box::new(ChaCha20Poly1305::new_from_slice(&key)?))
        } else {
            Cipher::Aes(Box::new(Aes128Gcm::new_from_slice(&key[..16])?))
        });
        Ok(())
    }
    fn crypt(&mut self, bytes: &[u8], encrypt: bool) -> Result<Vec<u8>> {
        let nonce = aes_gcm::Nonce::from_slice(&self.nonce);
        let result = match self.cipher.as_ref().unwrap() {
            Cipher::Aes(c) => {
                if encrypt {
                    c.encrypt(nonce, bytes)
                } else {
                    c.decrypt(nonce, bytes)
                }
            }
            Cipher::ChaCha(c) => {
                if encrypt {
                    c.encrypt(nonce, bytes)
                } else {
                    c.decrypt(nonce, bytes)
                }
            }
        }
        .map_err(|_| anyhow!("Snell frame authentication failed"))?;
        for byte in &mut self.nonce {
            *byte = byte.wrapping_add(1);
            if *byte != 0 {
                break;
            }
        }
        Ok(result)
    }
}
impl<T: AsyncWrite + Unpin> Framing<T> {
    async fn write_stream(&mut self, mut payload: &[u8]) -> Result<()> {
        while !payload.is_empty() {
            let limit = if self.version >= 5 {
                if self.last_write.is_some_and(|last| last.elapsed() > Duration::from_secs(30)) {
                    1421
                } else {
                    self.payload_limit
                }
            } else {
                0x3fff
            };
            let size = payload.len().min(limit);
            self.write_frame(&payload[..size]).await?;
            payload = &payload[size..];
        }
        Ok(())
    }

    async fn write_frame(&mut self, payload: &[u8]) -> Result<()> {
        self.write_frame_with_padding(payload, None).await
    }

    async fn write_frame_with_padding(&mut self, payload: &[u8], first_padding: Option<usize>) -> Result<()> {
        if payload.len() > 0x3fff {
            bail!("invalid Snell payload length");
        }
        let first = self.cipher.is_none();
        if first {
            let salt = rand::random::<[u8; 16]>();
            self.init(&salt)?;
            self.io.write_all(&salt).await?;
        }
        let padding = if first && self.version >= 4 && !payload.is_empty() { first_padding.unwrap_or_else(|| 256 + rand::random::<u8>() as usize) } else { 0 };
        let length = (payload.len() as u16).to_be_bytes();
        let header = if self.version >= 4 { vec![4, 0, 0, (padding >> 8) as u8, padding as u8, length[0], length[1]] } else { length.to_vec() };
        let mut frame = self.crypt(&header, true)?;
        let mut encrypted = if payload.is_empty() { Vec::new() } else { self.crypt(payload, true)? };
        let mut pad = vec![0; padding];
        rand::thread_rng().fill_bytes(&mut pad);
        for index in (0..padding.min(encrypted.len())).step_by(2) {
            std::mem::swap(&mut pad[index], &mut encrypted[index]);
        }
        frame.extend_from_slice(&pad);
        frame.extend_from_slice(&encrypted);
        self.io.write_all(&frame).await?;
        self.io.flush().await?;
        if !payload.is_empty() {
            let previous = if first {
                1460 - 55 - padding
            } else if self.last_write.is_some_and(|last| last.elapsed() > Duration::from_secs(30)) {
                1421
            } else {
                self.payload_limit
            };
            self.payload_limit = (previous + 1421).min(0x3fff);
            self.last_write = Some(Instant::now());
        }
        Ok(())
    }
}
impl<T: AsyncRead + Unpin> Framing<T> {
    async fn read_frame(&mut self) -> Result<Vec<u8>> {
        if self.cipher.is_none() {
            let mut salt = [0; 16];
            self.io.read_exact(&mut salt).await.context("Snell response salt")?;
            self.init(&salt).context("Snell response key initialization")?;
        }
        let mut header = vec![0; if self.version >= 4 { 23 } else { 18 }];
        self.io.read_exact(&mut header).await.context("Snell frame header")?;
        let header = self.crypt(&header, false).context("Snell frame header authentication")?;
        let (padding, length) = if self.version >= 4 {
            if header[0] != 4 {
                bail!("invalid Snell frame version");
            }
            (u16::from_be_bytes([header[3], header[4]]) as usize, u16::from_be_bytes([header[5], header[6]]) as usize)
        } else {
            (0, u16::from_be_bytes([header[0], header[1]]) as usize)
        };
        if length > 0x3fff || padding > 0x3fff || (length == 0 && padding != 0) {
            bail!("invalid Snell frame size");
        }
        if length == 0 {
            return Ok(Vec::new());
        }
        let mut frame = vec![0; padding + length + 16];
        self.io.read_exact(&mut frame).await.context("Snell frame body")?;
        let (pad, encrypted) = frame.split_at_mut(padding);
        for index in (0..padding.min(encrypted.len())).step_by(2) {
            std::mem::swap(&mut pad[index], &mut encrypted[index]);
        }
        self.crypt(encrypted, false).context("Snell frame body authentication")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn frame_errors_retain_the_read_and_authentication_stage() {
        let mut cfg = config(1, false);
        cfg.version = 3;
        let mut writer = Framing::new(Vec::new(), &cfg);
        writer.write_frame(b"payload").await.unwrap();
        let encoded = writer.io;
        for (length, stage) in [(15, "Snell response salt"), (33, "Snell frame header"), (encoded.len() - 1, "Snell frame body")] {
            let mut reader = Framing::new(&encoded[..length], &cfg);
            let error = reader.read_frame().await.unwrap_err();
            assert!(format!("{error:#}").contains(stage), "missing {stage}: {error:#}");
        }
        for (offset, stage) in [(16, "Snell frame header authentication"), (34, "Snell frame body authentication")] {
            let mut corrupt = encoded.clone();
            corrupt[offset] ^= 1;
            let mut reader = Framing::new(corrupt.as_slice(), &cfg);
            let error = reader.read_frame().await.unwrap_err();
            assert!(format!("{error:#}").contains(stage), "missing {stage}: {error:#}");
            assert!(format!("{error:#}").contains("Snell frame authentication failed"));
        }
    }

    #[tokio::test]
    async fn dropped_tcp_streams_release_silent_servers_in_all_versions() {
        for version in 1..=5 {
            let config = Config::parse(
                "must-not-dial.invalid".into(),
                443,
                &mut HashMap::from([("psk".into(), "secret".into()), ("version".into(), version.to_string())]),
            )
            .unwrap();
            let node = Snell::new(config).unwrap();
            let (raw, _peer) = tokio::io::duplex(65536);
            let (closed, released) = tokio::sync::oneshot::channel::<()>();
            let raw = crate::util::keep_stream(Box::new(raw), closed);
            let stream = crate::transport::through(raw, node.connect(&Target::new("example.test", 443))).await.unwrap();
            drop(stream);
            tokio::time::timeout(Duration::from_secs(1), released).await.expect("dropping a Snell stream releases both halves of a silent server").unwrap_err();
        }
    }
    #[tokio::test]
    async fn versions_authenticate_frames_preserve_packets_and_detect_tampering() {
        for version in 1..=5 {
            let config =
                Config { server: "localhost".into(), port: 1, psk: "secret".into(), version, obfs: None, reuse: false, udp_port: None, shadow_tls: None };
            let (writer, reader) = tokio::io::duplex(128);
            let mut writer = Framing::new(writer, &config);
            let mut reader = Framing::new(reader, &config);
            let task = tokio::spawn(async move {
                writer.write_frame(b"first").await.unwrap();
                writer.write_frame(&vec![7; 0x3fff]).await.unwrap();
            });
            assert_eq!(reader.read_frame().await.unwrap(), b"first");
            assert_eq!(reader.read_frame().await.unwrap(), vec![7; 0x3fff]);
            task.await.unwrap();
            let mut writer = Framing::new(Vec::new(), &config);
            writer.write_frame(b"authenticated").await.unwrap();
            let mut bytes = writer.io;
            bytes[16] ^= 1;
            let mut reader = Framing::new(bytes.as_slice(), &config);
            assert!(reader.read_frame().await.is_err());
        }
    }

    fn config(port: u16, reuse: bool) -> Config {
        Config { server: "127.0.0.1".into(), port, psk: "secret".into(), version: 5, obfs: None, reuse, udp_port: None, shadow_tls: None }
    }

    #[tokio::test]
    async fn reusable_tcp_waits_for_lazy_reply_and_never_leaks_previous_session_bytes() {
        let config = config(443, true);
        let (listener, mut incoming) = tokio::sync::mpsc::unbounded_channel();
        let peer_config = config.clone();
        let peer = tokio::spawn(async move {
            let wire: BoxStream = incoming.recv().await.unwrap();
            let (read, write) = tokio::io::split(wire);
            let mut read = Framing::new(read, &peer_config);
            let mut write = Framing::new(write, &peer_config);
            for host in ["one.example", "two.example"] {
                let request = read.read_frame().await.unwrap();
                assert_eq!(&request[..4], &[1, 5, 0, host.len() as u8]);
                assert_eq!(&request[4..4 + host.len()], host.as_bytes());
                // A real v5 peer can defer its response until application data.
                assert_eq!(read.read_frame().await.unwrap(), b"ping");
                write.write_frame(b"\0pong").await.unwrap();
                assert!(read.read_frame().await.unwrap().is_empty());
                write.write_frame(&[]).await.unwrap();
            }
            assert!(incoming.try_recv().is_err(), "both requests reused one connection");
        });
        let mut node = Snell::new(config).unwrap();
        node.transport = node.transport.with_test_wire(listener);
        for (index, host) in ["one.example", "two.example"].iter().enumerate() {
            let mut stream = tokio::time::timeout(Duration::from_secs(1), node.connect(&Target::new(host, 443))).await.unwrap().unwrap();
            stream.write_all(b"ping").await.unwrap();
            stream.shutdown().await.unwrap();
            let mut reply = Vec::new();
            tokio::time::timeout(Duration::from_secs(1), stream.read_to_end(&mut reply)).await.unwrap().unwrap();
            assert_eq!(reply, b"pong");
            drop(stream);
            if index == 0 {
                for _ in 0..100 {
                    if !node.pool.lock().is_empty() {
                        break;
                    }
                    tokio::task::yield_now().await;
                }
                assert_eq!(node.pool.lock().len(), 1);
            }
        }
        tokio::time::timeout(Duration::from_secs(1), peer).await.unwrap().unwrap();
        assert!(node.pool.lock().is_empty(), "A transport is discarded at the server's supported reuse bound");
    }

    #[tokio::test]
    async fn v5_dynamic_records_ramp_up_and_reset_after_idle_and_support_zero_chunks() {
        let config = config(1, false);
        let mut writer = Framing::new(Vec::new(), &config);
        writer.write_frame(b"request").await.unwrap();
        writer.write_stream(&vec![7; 30000]).await.unwrap();
        writer.last_write = Some(Instant::now() - Duration::from_secs(31));
        writer.write_stream(&vec![8; 2000]).await.unwrap();
        writer.write_frame(&[]).await.unwrap();
        let mut reader = Framing::new(writer.io.as_slice(), &config);
        assert_eq!(reader.read_frame().await.unwrap(), b"request");
        let mut total = 0;
        let mut previous = 0;
        while total < 30000 {
            let bytes = reader.read_frame().await.unwrap();
            if total + bytes.len() < 30000 {
                assert!(bytes.len() > previous);
            }
            previous = bytes.len();
            total += bytes.len();
            assert!(bytes.iter().all(|byte| *byte == 7));
        }
        assert_eq!(total, 30000);
        assert_eq!(reader.read_frame().await.unwrap(), vec![8; 1421]);
        assert_eq!(reader.read_frame().await.unwrap(), vec![8; 579]);
        assert!(reader.read_frame().await.unwrap().is_empty());
    }

    #[tokio::test]
    async fn v5_envelope_proxy_carries_a_real_quic_handshake_after_initial_envelope_loss() {
        let certificate = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let key = rustls::pki_types::PrivateKeyDer::Pkcs8(rustls::pki_types::PrivatePkcs8KeyDer::from(certificate.key_pair.serialize_der()));
        let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![certificate.cert.der().clone()], key)
            .unwrap();
        tls.alpn_protocols = vec![b"h3".to_vec()];
        let server_config = quinn::ServerConfig::with_crypto(Arc::new(quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap()));
        let endpoint = quinn::Endpoint::server(server_config, "127.0.0.1:0".parse().unwrap()).unwrap();
        let target = endpoint.local_addr().unwrap();
        let peer = tokio::spawn(async move {
            let connection = endpoint.accept().await.unwrap().await.unwrap();
            let (mut send, mut recv) = connection.accept_bi().await.unwrap();
            let mut payload = [0; 4];
            recv.read_exact(&mut payload).await.unwrap();
            assert_eq!(&payload, b"ping");
            send.write_all(b"pong").await.unwrap();
            send.finish().unwrap();
            connection.closed().await;
        });
        let front = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let mut config = config(1, false);
        config.udp_port = Some(front.local_addr().unwrap().port());
        let peer_config = config.clone();
        let relay = tokio::spawn(async move {
            let backend = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
            backend.connect(target).await.unwrap();
            let mut client = None;
            let mut dropped = false;
            let mut input = vec![0; 65535];
            let mut output = vec![0; 65535];
            loop {
                tokio::select! {
                    received = front.recv_from(&mut input) => {
                        let (size, from) = received.unwrap();
                        if !dropped { dropped = true; continue; }
                        if client.is_none() {
                            let mut frame = Framing::new(&input[..size], &peer_config);
                            let bytes = frame.read_frame().await.unwrap();
                            assert_eq!(&bytes[..4], &[1, 1, 0, 9]);
                            assert_eq!(&bytes[4..13], b"127.0.0.1");
                            assert_eq!(u16::from_be_bytes(bytes[13..15].try_into().unwrap()), target.port());
                            backend.send(&bytes[15..]).await.unwrap();
                            client = Some(from);
                        } else { backend.send(&input[..size]).await.unwrap(); }
                    },
                    received = backend.recv(&mut output) => {
                        let size = received.unwrap();
                        front.send_to(&output[..size], client.unwrap()).await.unwrap();
                    },
                }
            }
        });
        let node = Snell::new(config).unwrap();
        let socket = crate::quic_pipe::DatagramSocket::new(node.open_udp().await.unwrap(), target, target.into());
        let endpoint = quinn::Endpoint::new_with_abstract_socket(quinn::EndpointConfig::default(), None, socket, Arc::new(quinn::TokioRuntime)).unwrap();
        let tls = crate::proxy::trojan::quic_tls_config(true, b"h3").unwrap();
        let client = quinn::ClientConfig::new(Arc::new(quinn::crypto::rustls::QuicClientConfig::try_from(tls).unwrap()));
        let connection = tokio::time::timeout(Duration::from_secs(3), endpoint.connect_with(client, target, "localhost").unwrap()).await.unwrap().unwrap();
        let (mut send, mut recv) = connection.open_bi().await.unwrap();
        send.write_all(b"ping").await.unwrap();
        let mut response = [0; 4];
        tokio::time::timeout(Duration::from_secs(3), recv.read_exact(&mut response)).await.unwrap().unwrap();
        assert_eq!(&response, b"pong");
        connection.close(0u32.into(), b"complete");
        peer.await.unwrap();
        relay.abort();
    }
}
