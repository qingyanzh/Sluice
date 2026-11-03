//! Snell 1-4 framing; v5 servers use their v4 compatibility mode.
use crate::{
    transport::Transport,
    udp::{pipe_pair, Packet, UdpPipe},
    util::{BoxStream, Host, Target},
};
use aes_gcm::{
    aead::{Aead, KeyInit},
    Aes128Gcm,
};
use anyhow::{anyhow, bail, Result};
use chacha20poly1305::ChaCha20Poly1305;
use rand::RngCore;
use std::{collections::HashMap, time::Duration};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

#[derive(Clone, Debug)]
pub struct Config {
    pub server: String,
    pub port: u16,
    psk: String,
    version: u8,
    obfs: Option<(bool, String)>,
}
impl Config {
    pub fn parse(server: String, port: u16, params: &mut HashMap<String, String>) -> Result<Self> {
        let psk = params
            .remove("psk")
            .ok_or_else(|| anyhow!("Snell needs psk"))?;
        if psk.is_empty() {
            bail!("Snell psk cannot be empty");
        }
        let version = params
            .remove("version")
            .map_or(Ok(3), |v| v.parse::<u8>())?;
        if !(1..=5).contains(&version) {
            bail!("Snell version must be 1 through 5");
        }
        let obfs = match params.remove("obfs").as_deref() {
            None | Some("none") => None,
            Some(mode @ ("http" | "tls")) => Some((
                mode == "tls",
                params
                    .remove("obfs-host")
                    .unwrap_or_else(|| "www.bing.com".into()),
            )),
            Some(_) => bail!("Snell obfs must be http or tls"),
        };
        Ok(Self {
            server,
            port,
            psk,
            version,
            obfs,
        })
    }
    pub fn parts(&self) -> Vec<String> {
        let mut parts = vec![
            "snell".into(),
            self.server.clone(),
            self.port.to_string(),
            format!("psk={}", self.psk),
            format!("version={}", self.version),
        ];
        if let Some((tls, host)) = &self.obfs {
            parts.push(format!("obfs={}", if *tls { "tls" } else { "http" }));
            parts.push(format!("obfs-host={host}"));
        }
        parts
    }
}
pub struct Snell {
    config: Config,
    transport: Transport,
}
impl Snell {
    pub fn new(config: Config) -> Result<Self> {
        let transport =
            Transport::new(config.server.clone(), config.port, false, None, false, None)?;
        Ok(Self { config, transport })
    }
    async fn session(
        &self,
        header: &[u8],
    ) -> Result<(
        Framing<tokio::io::ReadHalf<BoxStream>>,
        Framing<tokio::io::WriteHalf<BoxStream>>,
    )> {
        let mut wire = self.transport.connect().await?;
        if let Some((tls, host)) = &self.config.obfs {
            wire = crate::obfs::simple_obfs(wire, *tls, host, "/", self.config.port);
        }
        let (read, write) = tokio::io::split(wire);
        let mut read = Framing::new(read, &self.config);
        let mut write = Framing::new(write, &self.config);
        write.write_frame(header).await?;
        if header.get(1) != Some(&6) || self.config.version >= 4 {
            let mut reply =
                tokio::time::timeout(Duration::from_secs(10), read.read_frame()).await??;
            if reply.first() != Some(&0) {
                bail!("Snell server rejected tunnel");
            }
            reply.remove(0);
            read.pending = reply;
        }
        Ok((read, write))
    }
    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        let host = target.host_str();
        if host.len() > 255 {
            bail!("Snell destination name exceeds 255 bytes");
        }
        let mut header = vec![
            1,
            if self.config.version == 2 { 5 } else { 1 },
            0,
            host.len() as u8,
        ];
        header.extend_from_slice(host.as_bytes());
        header.extend_from_slice(&target.port.to_be_bytes());
        let (mut read, mut write) = self.session(&header).await?;
        let (app, inner) = tokio::io::duplex(65536);
        let (mut input, mut output) = tokio::io::split(inner);
        tokio::spawn(async move {
            let upload = async {
                let mut bytes = [0; 0x3fff];
                loop {
                    let count = input.read(&mut bytes).await?;
                    if count == 0 {
                        write.io.shutdown().await?;
                        break;
                    }
                    write.write_frame(&bytes[..count]).await?;
                }
                Ok::<_, anyhow::Error>(())
            };
            let download = async {
                output.write_all(&read.pending).await?;
                read.pending.clear();
                loop {
                    let bytes = read.read_frame().await?;
                    if bytes.is_empty() {
                        break;
                    }
                    output.write_all(&bytes).await?;
                }
                output.shutdown().await?;
                Ok::<_, anyhow::Error>(())
            };
            let _ = tokio::try_join!(upload, download);
        });
        Ok(Box::new(app))
    }
    pub async fn open_udp(&self) -> Result<UdpPipe> {
        if self.config.version < 3 {
            bail!("Snell UDP requires version 3 or later");
        }
        let (mut read, mut write) = self.session(&[1, 6, 0]).await?;
        let (app, mut side) = pipe_pair();
        let mut needs_reply = self.config.version == 3;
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
                    let mut data = if read.pending.is_empty() {
                        read.read_frame().await?
                    } else {
                        std::mem::take(&mut read.pending)
                    };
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
                    let (addr, offset) = crate::udp::parse_socks_addr(&data)
                        .ok_or_else(|| anyhow!("invalid Snell UDP address"))?;
                    if side
                        .tx
                        .send(Packet {
                            addr,
                            data: data[offset..].to_vec(),
                        })
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
                Ok::<_, anyhow::Error>(())
            };
            tokio::select! { _ = side.tx.closed() => {}, _ = upload => {}, _ = download => {} }
        });
        Ok(app)
    }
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
    pending: Vec<u8>,
}
impl<T> Framing<T> {
    fn new(io: T, config: &Config) -> Self {
        Self {
            io,
            psk: config.psk.clone(),
            version: config.version,
            cipher: None,
            nonce: [0; 12],
            pending: Vec::new(),
        }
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
    async fn write_frame(&mut self, payload: &[u8]) -> Result<()> {
        if payload.is_empty() || payload.len() > 0x3fff {
            bail!("invalid Snell payload length");
        }
        let first = self.cipher.is_none();
        if first {
            let salt = rand::random::<[u8; 16]>();
            self.init(&salt)?;
            self.io.write_all(&salt).await?;
        }
        let padding = if first && self.version >= 4 {
            256 + rand::random::<u8>() as usize
        } else {
            0
        };
        let length = (payload.len() as u16).to_be_bytes();
        let header = if self.version >= 4 {
            vec![
                4,
                0,
                0,
                (padding >> 8) as u8,
                padding as u8,
                length[0],
                length[1],
            ]
        } else {
            length.to_vec()
        };
        let mut frame = self.crypt(&header, true)?;
        let mut encrypted = self.crypt(payload, true)?;
        let mut pad = vec![0; padding];
        rand::thread_rng().fill_bytes(&mut pad);
        for index in (0..padding.min(encrypted.len())).step_by(2) {
            std::mem::swap(&mut pad[index], &mut encrypted[index]);
        }
        frame.extend_from_slice(&pad);
        frame.extend_from_slice(&encrypted);
        self.io.write_all(&frame).await?;
        self.io.flush().await?;
        Ok(())
    }
}
impl<T: AsyncRead + Unpin> Framing<T> {
    async fn read_frame(&mut self) -> Result<Vec<u8>> {
        if self.cipher.is_none() {
            let mut salt = [0; 16];
            self.io.read_exact(&mut salt).await?;
            self.init(&salt)?;
        }
        let mut header = vec![0; if self.version >= 4 { 23 } else { 18 }];
        self.io.read_exact(&mut header).await?;
        let header = self.crypt(&header, false)?;
        let (padding, length) = if self.version >= 4 {
            if header[0] != 4 {
                bail!("invalid Snell frame version");
            }
            (
                u16::from_be_bytes([header[3], header[4]]) as usize,
                u16::from_be_bytes([header[5], header[6]]) as usize,
            )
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
        self.io.read_exact(&mut frame).await?;
        let (pad, encrypted) = frame.split_at_mut(padding);
        for index in (0..padding.min(encrypted.len())).step_by(2) {
            std::mem::swap(&mut pad[index], &mut encrypted[index]);
        }
        self.crypt(encrypted, false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn versions_authenticate_frames_preserve_packets_and_detect_tampering() {
        for version in 1..=5 {
            let config = Config {
                server: "localhost".into(),
                port: 1,
                psk: "secret".into(),
                version,
                obfs: None,
            };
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
}
