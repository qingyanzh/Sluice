//! Shadowsocks 2022 (SIP022): 2022-blake3-aes-128-gcm, 2022-blake3-aes-256-gcm and
//! 2022-blake3-chacha20-poly1305, TCP and UDP.
//!
//! The password is the base64 pre-shared key itself (no EVP_BytesToKey). Session subkeys
//! are `BLAKE3-derive-key("shadowsocks 2022 session subkey", PSK ‖ salt)`. Requests and
//! responses carry a fixed header with a timestamp, and responses echo the request salt,
//! so replays are rejected by the server. Multi-user servers take `iPSK:uPSK` (AES only):
//! an extensible identity header names the user under each identity key.

use std::time::{SystemTime, UNIX_EPOCH};

use aes::cipher::{BlockDecrypt, BlockEncrypt};
use aes_gcm::aead::{generic_array::GenericArray, Aead, KeyInit};
use aes_gcm::{Aes128Gcm, Aes256Gcm};
use anyhow::{anyhow, bail, Context, Result};
use base64::Engine;
use chacha20poly1305::{ChaCha20Poly1305, XChaCha20Poly1305};
use log::debug;
use rand::{Rng, RngCore};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

use crate::udp::{parse_socks_addr, pipe_pair, Packet, UdpPipe};
use crate::util::Target;

const TAG: usize = 16;
const MAX_CHUNK: usize = 0xFFFF;
/// Servers reject headers whose timestamp is further off than this.
const MAX_SKEW: u64 = 30;
const SESSION_CONTEXT: &str = "shadowsocks 2022 session subkey";
const IDENTITY_CONTEXT: &str = "shadowsocks 2022 identity subkey";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Aes128,
    Aes256,
    Chacha20,
}

impl Kind {
    pub fn parse(method: &str) -> Option<Self> {
        match method.to_ascii_lowercase().as_str() {
            "2022-blake3-aes-128-gcm" => Some(Kind::Aes128),
            "2022-blake3-aes-256-gcm" => Some(Kind::Aes256),
            "2022-blake3-chacha20-poly1305" => Some(Kind::Chacha20),
            _ => None,
        }
    }

    fn key_len(self) -> usize {
        if self == Kind::Aes128 {
            16
        } else {
            32
        }
    }
}

#[derive(Clone, Debug)]
pub struct Ss2022 {
    kind: Kind,
    /// Identity PSKs, then the user PSK last.
    psks: Vec<Vec<u8>>,
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

fn derive(context: &str, psk: &[u8], salt: &[u8], len: usize) -> Vec<u8> {
    let mut h = blake3::Hasher::new_derive_key(context);
    h.update(psk);
    h.update(salt);
    let mut out = vec![0u8; len];
    h.finalize_xof().fill(&mut out);
    out
}

/// AES-ECB on one block with a 16- or 32-byte key.
fn aes_block(key: &[u8], block: &mut [u8; 16], encrypt: bool) {
    let b = GenericArray::from_mut_slice(block);
    if key.len() == 16 {
        let c = aes::Aes128::new_from_slice(key).expect("key length");
        if encrypt {
            c.encrypt_block(b)
        } else {
            c.decrypt_block(b)
        }
    } else {
        let c = aes::Aes256::new_from_slice(key).expect("key length");
        if encrypt {
            c.encrypt_block(b)
        } else {
            c.decrypt_block(b)
        }
    }
}

// Built once per connection; boxing would only add an indirection.
#[allow(clippy::large_enum_variant)]
enum Cipher {
    A128(Aes128Gcm),
    A256(Aes256Gcm),
    Chacha(ChaCha20Poly1305),
}

impl Cipher {
    fn new(kind: Kind, key: &[u8]) -> Self {
        match kind {
            Kind::Aes128 => Cipher::A128(Aes128Gcm::new_from_slice(key).expect("key length")),
            Kind::Aes256 => Cipher::A256(Aes256Gcm::new_from_slice(key).expect("key length")),
            Kind::Chacha20 => Cipher::Chacha(ChaCha20Poly1305::new_from_slice(key).expect("key length")),
        }
    }

    fn seal(&self, nonce: &[u8], data: &[u8]) -> Vec<u8> {
        let n = GenericArray::from_slice(nonce);
        match self {
            Cipher::A128(c) => c.encrypt(n, data),
            Cipher::A256(c) => c.encrypt(n, data),
            Cipher::Chacha(c) => c.encrypt(n, data),
        }
        .expect("aead encrypt")
    }

    fn open(&self, nonce: &[u8], data: &[u8]) -> Result<Vec<u8>> {
        let n = GenericArray::from_slice(nonce);
        match self {
            Cipher::A128(c) => c.decrypt(n, data),
            Cipher::A256(c) => c.decrypt(n, data),
            Cipher::Chacha(c) => c.decrypt(n, data),
        }
        .map_err(|_| anyhow!("shadowsocks 2022 decryption failed (wrong key or method?)"))
    }
}

/// One TCP direction: the session subkey and a little-endian counter nonce.
struct Session {
    cipher: Cipher,
    nonce: [u8; 12],
}

impl Session {
    fn new(kind: Kind, psk: &[u8], salt: &[u8]) -> Self {
        Session { cipher: Cipher::new(kind, &derive(SESSION_CONTEXT, psk, salt, kind.key_len())), nonce: [0; 12] }
    }

    fn bump(&mut self) {
        for b in self.nonce.iter_mut() {
            *b = b.wrapping_add(1);
            if *b != 0 {
                break;
            }
        }
    }

    fn seal(&mut self, data: &[u8]) -> Vec<u8> {
        let out = self.cipher.seal(&self.nonce, data);
        self.bump();
        out
    }

    fn open(&mut self, data: &[u8]) -> Result<Vec<u8>> {
        let out = self.cipher.open(&self.nonce, data)?;
        self.bump();
        Ok(out)
    }
}

fn check_time(ts: u64) -> Result<()> {
    if now().abs_diff(ts) > MAX_SKEW {
        bail!("shadowsocks 2022: server clock is off by more than {MAX_SKEW}s; check the system time");
    }
    Ok(())
}

impl Ss2022 {
    /// `password` is `[iPSK:...:]uPSK`, each base64 of exactly the key length.
    pub fn new(kind: Kind, password: &str) -> Result<Self> {
        let mut psks = Vec::new();
        for part in password.split(':') {
            let key = base64::engine::general_purpose::STANDARD
                .decode(part.trim())
                .context("shadowsocks 2022 password must be a base64 key (e.g. from `openssl rand -base64 32`)")?;
            if key.len() != kind.key_len() {
                bail!("shadowsocks 2022 key must be {} bytes, got {}", kind.key_len(), key.len());
            }
            psks.push(key);
        }
        if psks.len() > 1 && kind == Kind::Chacha20 {
            bail!("2022-blake3-chacha20-poly1305 has no multi-user identity headers; use a single key");
        }
        Ok(Ss2022 { kind, psks })
    }

    fn user_psk(&self) -> &[u8] {
        self.psks.last().expect("at least one key")
    }

    /// One identity header per identity PSK, each naming the next key.
    fn identity_headers(&self, salt: &[u8], out: &mut Vec<u8>) {
        for pair in self.psks.windows(2) {
            let key = derive(IDENTITY_CONTEXT, &pair[0], salt, self.kind.key_len());
            let mut block: [u8; 16] = blake3::hash(&pair[1]).as_bytes()[..16].try_into().unwrap();
            aes_block(&key, &mut block, true);
            out.extend_from_slice(&block);
        }
    }

    /// Writes the request (with `addr` and padding, as no payload is known yet), then
    /// encrypts everything read from `src`. Returns the request salt for the response check.
    pub async fn encrypt_loop<R, W>(&self, addr: Vec<u8>, salt: Vec<u8>, mut src: R, mut dst: W) -> Result<()>
    where
        R: AsyncRead + Unpin,
        W: AsyncWrite + Unpin,
    {
        let mut st = Session::new(self.kind, self.user_psk(), &salt);
        let mut out = salt.clone();
        self.identity_headers(&salt, &mut out);
        let mut var = addr;
        let padding = rand::thread_rng().gen_range(1..=900usize);
        var.extend_from_slice(&(padding as u16).to_be_bytes());
        var.extend(std::iter::repeat_with(|| rand::thread_rng().gen::<u8>()).take(padding));
        let mut fixed = vec![0u8];
        fixed.extend_from_slice(&now().to_be_bytes());
        fixed.extend_from_slice(&(var.len() as u16).to_be_bytes());
        out.extend(st.seal(&fixed));
        out.extend(st.seal(&var));
        dst.write_all(&out).await?;
        let mut buf = vec![0u8; 16 * 1024];
        loop {
            let n = src.read(&mut buf).await?;
            if n == 0 {
                break;
            }
            out.clear();
            for chunk in buf[..n].chunks(MAX_CHUNK) {
                out.extend(st.seal(&(chunk.len() as u16).to_be_bytes()));
                out.extend(st.seal(chunk));
            }
            dst.write_all(&out).await?;
        }
        dst.shutdown().await?;
        Ok(())
    }

    /// Checks the response header against `request_salt`, then decrypts the stream.
    pub async fn decrypt_loop<R, W>(&self, request_salt: &[u8], mut src: R, mut dst: W) -> Result<()>
    where
        R: AsyncRead + Unpin,
        W: AsyncWrite + Unpin,
    {
        let kl = self.kind.key_len();
        let mut salt = vec![0u8; kl];
        match src.read_exact(&mut salt).await {
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(dst.shutdown().await?),
            Err(e) => return Err(e.into()),
        }
        let mut st = Session::new(self.kind, self.user_psk(), &salt);
        let mut fixed = vec![0u8; 1 + 8 + kl + 2 + TAG];
        src.read_exact(&mut fixed).await?;
        let fixed = st.open(&fixed)?;
        if fixed[0] != 1 {
            bail!("shadowsocks 2022: not a response header");
        }
        check_time(u64::from_be_bytes(fixed[1..9].try_into().unwrap()))?;
        if fixed[9..9 + kl] != *request_salt {
            bail!("shadowsocks 2022: response is for another request");
        }
        let mut len = u16::from_be_bytes([fixed[9 + kl], fixed[10 + kl]]) as usize;
        let mut buf = vec![0u8; MAX_CHUNK + TAG];
        loop {
            src.read_exact(&mut buf[..len + TAG]).await?;
            dst.write_all(&st.open(&buf[..len + TAG])?).await?;
            let mut l = [0u8; 2 + TAG];
            match src.read_exact(&mut l).await {
                Ok(_) => {}
                Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => break,
                Err(e) => return Err(e.into()),
            }
            let l = st.open(&l)?;
            len = u16::from_be_bytes([l[0], l[1]]) as usize;
        }
        dst.shutdown().await?;
        Ok(())
    }

    pub fn new_salt(&self) -> Vec<u8> {
        let mut salt = vec![0u8; self.kind.key_len()];
        rand::thread_rng().fill_bytes(&mut salt);
        salt
    }

    /// Full-cone UDP over `network` to `server`: one client session, a packet counter, and
    /// replies checked against that session.
    pub fn open_udp(&self, mut network: UdpPipe, server: Target) -> UdpPipe {
        let this = self.clone();
        let (app, mut side) = pipe_pair();
        tokio::spawn(async move {
            let session: u64 = rand::thread_rng().gen();
            let mut packet_id: u64 = 0;
            let sender = Cipher::new(this.kind, &derive(SESSION_CONTEXT, this.user_psk(), &session.to_be_bytes(), this.kind.key_len()));
            let mut replay = Replay::default();
            let closed = side.tx.clone();
            let run = async move {
                loop {
                    tokio::select! {
                        p = side.rx.recv() => match p {
                            Some(p) => {
                                let mut addr = Vec::new();
                                if p.addr.write_socks_addr(&mut addr).is_err() { continue }
                                let data = this.seal_udp(&sender, session, packet_id, &addr, &p.data);
                                packet_id += 1;
                                if network.tx.send(Packet { addr: server.clone(), data }).await.is_err() { break; }
                            }
                            None => break,
                        },
                        r = network.rx.recv() => match r {
                            Some(packet) => match this.open_udp_reply(session, &packet.data, &mut replay) {
                                Ok((addr, data)) => if side.tx.send(Packet { addr, data }).await.is_err() { break },
                                Err(e) => debug!("ss2022 UDP: {e:#}"),
                            },
                            None => break,
                        },
                    }
                }
            };
            // The owner must cancel awaits inside either selected branch too.
            tokio::select! { biased; _ = closed.closed() => {}, _ = run => {} }
        });
        app
    }

    fn seal_udp(&self, sender: &Cipher, session: u64, packet_id: u64, addr: &[u8], payload: &[u8]) -> Vec<u8> {
        let mut body = vec![0u8];
        body.extend_from_slice(&now().to_be_bytes());
        body.extend_from_slice(&0u16.to_be_bytes());
        body.extend_from_slice(addr);
        body.extend_from_slice(payload);
        let mut header = [0u8; 16];
        header[..8].copy_from_slice(&session.to_be_bytes());
        header[8..].copy_from_slice(&packet_id.to_be_bytes());
        if self.kind == Kind::Chacha20 {
            let mut nonce = [0u8; 24];
            rand::thread_rng().fill_bytes(&mut nonce);
            let plain = [&header[..], &body].concat();
            let c = XChaCha20Poly1305::new_from_slice(self.user_psk()).expect("key length");
            return [nonce.to_vec(), c.encrypt(GenericArray::from_slice(&nonce), plain.as_slice()).expect("aead encrypt")].concat();
        }
        let sealed = sender.seal(&header[4..], &body);
        let mut out = Vec::with_capacity(16 + 16 * self.psks.len() + sealed.len());
        let mut encrypted = header;
        aes_block(&self.psks[0], &mut encrypted, true);
        out.extend_from_slice(&encrypted);
        // UDP identity headers: hash of the next key XOR the separate header, per identity key.
        for pair in self.psks.windows(2) {
            let mut block: [u8; 16] = blake3::hash(&pair[1]).as_bytes()[..16].try_into().unwrap();
            for (b, h) in block.iter_mut().zip(header) {
                *b ^= h;
            }
            aes_block(&pair[0], &mut block, true);
            out.extend_from_slice(&block);
        }
        out.extend(sealed);
        out
    }

    /// A server reply: `(source, payload)`, after checking it answers `session` and is not a
    /// replay of one already delivered (per server session, as SIP022 requires).
    fn open_udp_reply(&self, session: u64, packet: &[u8], replay: &mut Replay) -> Result<(Target, Vec<u8>)> {
        let (header, body) = if self.kind == Kind::Chacha20 {
            if packet.len() < 24 + 16 + TAG {
                bail!("short packet");
            }
            let c = XChaCha20Poly1305::new_from_slice(self.user_psk()).expect("key length");
            let plain = c.decrypt(GenericArray::from_slice(&packet[..24]), &packet[24..]).map_err(|_| anyhow!("decryption failed"))?;
            (<[u8; 16]>::try_from(&plain[..16]).unwrap(), plain[16..].to_vec())
        } else {
            if packet.len() < 16 + TAG {
                bail!("short packet");
            }
            let mut header: [u8; 16] = packet[..16].try_into().unwrap();
            aes_block(self.user_psk(), &mut header, false);
            let key = derive(SESSION_CONTEXT, self.user_psk(), &header[..8], self.kind.key_len());
            (header, Cipher::new(self.kind, &key).open(&header[4..], &packet[16..])?)
        };
        let server_session = u64::from_be_bytes(header[..8].try_into().unwrap());
        let packet_id = u64::from_be_bytes(header[8..].try_into().unwrap());
        if body.len() < 1 + 8 + 8 + 2 || body[0] != 1 {
            bail!("not a server packet");
        }
        check_time(u64::from_be_bytes(body[1..9].try_into().unwrap()))?;
        if u64::from_be_bytes(body[9..17].try_into().unwrap()) != session {
            bail!("reply for another session");
        }
        let padding = u16::from_be_bytes([body[17], body[18]]) as usize;
        let rest = body.get(19 + padding..).ok_or_else(|| anyhow!("bad padding"))?;
        let (addr, offset) = parse_socks_addr(rest).ok_or_else(|| anyhow!("bad address"))?;
        // Only an authentic, well-formed packet moves the window.
        if !replay.accept(server_session, packet_id) {
            bail!("replayed server packet");
        }
        Ok((addr, rest[offset..].to_vec()))
    }
}

/// Sliding replay windows of server packet IDs, one per server session (a server may start a
/// new session; a few are kept, the least recently seen dropped first).
#[derive(Default)]
struct Replay {
    sessions: Vec<(u64, u64, u128)>,
}

impl Replay {
    const SESSIONS: usize = 4;

    fn accept(&mut self, session: u64, id: u64) -> bool {
        let index = match self.sessions.iter().position(|(s, _, _)| *s == session) {
            Some(i) => i,
            None => {
                if self.sessions.len() >= Self::SESSIONS {
                    self.sessions.remove(0);
                }
                self.sessions.push((session, id, 1));
                return true;
            }
        };
        let (_, newest, seen) = &mut self.sessions[index];
        let accepted = if id > *newest {
            let shift = id - *newest;
            *seen = if shift >= 128 { 1 } else { (*seen << shift) | 1 };
            *newest = id;
            true
        } else {
            let back = *newest - id;
            if back >= 128 || *seen & (1 << back) != 0 {
                false
            } else {
                *seen |= 1 << back;
                true
            }
        };
        let entry = self.sessions.remove(index);
        self.sessions.push(entry);
        accepted
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn owner_close_cancels_blocked_udp_send() {
        for kind in [Kind::Aes128, Kind::Aes256, Kind::Chacha20] {
            let client = Ss2022::new(kind, &key(kind.key_len(), 7)).unwrap();
            crate::udp::assert_owner_close_cancels_blocked_udp_send(|network| async { client.open_udp(network, Target::new("127.0.0.1", 12345)) }).await;
        }
    }

    fn key(len: usize, fill: u8) -> String {
        base64::engine::general_purpose::STANDARD.encode(vec![fill; len])
    }

    #[test]
    fn replayed_server_packets_are_refused_per_session() {
        let mut r = Replay::default();
        assert!(r.accept(7, 0) && r.accept(7, 2) && r.accept(7, 1), "in order or slightly out of order");
        assert!(!r.accept(7, 2) && !r.accept(7, 0), "a copy is refused");
        assert!(r.accept(8, 2), "another server session has its own window");
        assert!(r.accept(7, 500) && !r.accept(7, 300), "too far behind the newest is refused");
    }

    #[test]
    fn keys() {
        assert!(Ss2022::new(Kind::Aes128, &key(16, 1)).is_ok());
        assert!(format!("{:#}", Ss2022::new(Kind::Aes256, &key(16, 1)).unwrap_err()).contains("32 bytes"));
        assert!(Ss2022::new(Kind::Aes256, "not base64!").is_err());
        assert_eq!(Ss2022::new(Kind::Aes256, &format!("{}:{}", key(32, 1), key(32, 2))).unwrap().psks.len(), 2);
        assert!(Ss2022::new(Kind::Chacha20, &format!("{}:{}", key(32, 1), key(32, 2))).is_err());
    }

    /// The subkey is BLAKE3 derive_key over PSK ‖ salt (checked against the reference
    /// `blake3` CLI: `printf <psk><salt> | b3sum --derive-key "shadowsocks 2022 session subkey"`).
    #[test]
    fn subkey_is_blake3_derive_key() {
        let k = derive(SESSION_CONTEXT, &[1u8; 16], &[2u8; 16], 32);
        assert_eq!(k, blake3::derive_key(SESSION_CONTEXT, &[[1u8; 16], [2u8; 16]].concat()).to_vec());
        assert_eq!(derive(SESSION_CONTEXT, &[1u8; 16], &[2u8; 16], 16), k[..16]);
    }
}

#[cfg(test)]
mod import_tests {
    use crate::config::{parse_proxy, ProxyDef};

    #[test]
    fn links_yaml_and_lines_keep_the_key() {
        let key = "jB9w+Kv0Q3dXtYb2Rp7aZw=="; // 16 bytes, with '+' and '='
        let link = format!("ss://2022-blake3-aes-128-gcm:{}@hk.example:443#HK", key.replace('+', "%2B").replace('=', "%3D"));
        let (nodes, errors) = crate::subscription::parse(&format!("{link}\n"));
        assert!(errors.is_empty(), "{errors:?}");
        let ProxyDef::Shadowsocks { method, password, .. } = &nodes[0].1 else { panic!() };
        assert_eq!((method.as_str(), password.as_str()), ("2022-blake3-aes-128-gcm", key));
        // SIP002 also allows base64 userinfo.
        let b64 = base64::Engine::encode(&base64::engine::general_purpose::URL_SAFE_NO_PAD, format!("2022-blake3-aes-128-gcm:{key}"));
        let (nodes, errors) = crate::subscription::parse(&format!("ss://{b64}@hk.example:443#HK\n"));
        assert!(errors.is_empty(), "{errors:?}");
        assert!(matches!(&nodes[0].1, ProxyDef::Shadowsocks { password, .. } if password == key));

        let (nodes, errors) = crate::yaml_nodes::parse(&format!(
            "proxies:\n  - {{name: HK, type: ss, server: hk.example, port: 443, cipher: 2022-blake3-aes-128-gcm, password: \"{key}\"}}\n"
        ))
        .unwrap();
        assert!(errors.is_empty(), "{errors:?}");
        assert!(matches!(&nodes[0].1, ProxyDef::Shadowsocks { password, .. } if password == key));

        let (name, def) = parse_proxy(&format!("HK = ss, hk.example, 443, encrypt-method=2022-blake3-aes-128-gcm, password={key}")).unwrap();
        let (_, again) = parse_proxy(&def.to_line(&name)).unwrap();
        assert!(matches!(&again, ProxyDef::Shadowsocks { password, .. } if password == key));
        // The router accepts it; a wrong-length key is refused with a clear message.
        assert!(crate::proxy::ss::SsServer::new("h".into(), 1, "2022-blake3-aes-128-gcm", key, None).is_ok());
        let err = crate::proxy::ss::SsServer::new("h".into(), 1, "2022-blake3-aes-256-gcm", key, None).err().unwrap();
        assert!(format!("{err:#}").contains("32 bytes"), "{err:#}");
        assert!(crate::proxy::ss::SsServer::new("h".into(), 1, "aes-256-cfb", "pw", None).is_ok());
    }
}
