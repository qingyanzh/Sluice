//! ShadowTLS v3 client (https://github.com/ihciah/shadow-tls, protocol v3).
//!
//! The client runs a real TLS 1.3 handshake with a public "handshake server" through the
//! ShadowTLS server. The session ID carries an HMAC of the ClientHello so the server knows
//! the client; the server proves the password back by tagging (HMAC) and masking (XOR)
//! every encrypted handshake record it relays. After the handshake the inner protocol's
//! bytes travel as TLS application-data records, each prefixed with a chained HMAC:
//! `HMAC(password, server_random + "C")` upstream and `... + "S"` downstream. They are
//! not encrypted again; the inner protocol (usually Shadowsocks) does that.

use anyhow::{anyhow, bail, Result};
use hmac::{Hmac, Mac};
use rand::RngCore;
use sha1::Sha1;
use sha2::{Digest, Sha256};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::proxy::reality::{read_record, tls13_handshake, Auth};
use crate::util::BoxStream;

type HmacSha1 = Hmac<Sha1>;

/// Payload per upstream record; real TLS records carry at most 16 KiB.
const MAX_PAYLOAD: usize = 16 * 1024 - 64;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ShadowTlsOpts {
    pub password: String,
    /// The handshake server's name, sent as SNI.
    pub sni: String,
}

impl ShadowTlsOpts {
    pub fn new(password: &str, sni: &str, version: Option<&str>) -> Result<Self> {
        match version.map(str::trim) {
            None | Some("3") => {}
            Some(v) => bail!("shadow-tls-version {v} is not supported; only version 3 is"),
        }
        if password.is_empty() {
            bail!("shadow-tls-password is empty");
        }
        if sni.trim().is_empty() {
            bail!("shadow-tls-sni is empty");
        }
        Ok(ShadowTlsOpts { password: password.into(), sni: sni.trim().into() })
    }
}

fn mac(password: &[u8], init: &[&[u8]]) -> HmacSha1 {
    let mut h = HmacSha1::new_from_slice(password).expect("HMAC takes any key length");
    for part in init {
        h.update(part);
    }
    h
}

/// The first four bytes of the running HMAC's digest; the state keeps running.
fn tag(h: &HmacSha1) -> [u8; 4] {
    h.clone().finalize().into_bytes()[..4].try_into().unwrap()
}

/// Handshake-time state shared with the TLS 1.3 client.
pub(crate) struct HandshakeAuth {
    password: Vec<u8>,
    server_random: Option<[u8; 32]>,
    /// `HMAC(password, server_random)`, chained over every relayed handshake record.
    hmac_sr: Option<HmacSha1>,
    xor: [u8; 32],
}

impl HandshakeAuth {
    fn new(password: &str) -> Self {
        HandshakeAuth { password: password.as_bytes().to_vec(), server_random: None, hmac_sr: None, xor: [0; 32] }
    }

    /// Session ID = 28 random bytes + the first 4 bytes of HMAC(password, hello), where the
    /// hello is the handshake message (no record header) with those 4 bytes still zero.
    pub(crate) fn sign_hello(&self, hello: &mut [u8], session_id_at: usize) {
        rand::thread_rng().fill_bytes(&mut hello[session_id_at..session_id_at + 28]);
        hello[session_id_at + 28..session_id_at + 32].fill(0);
        let mut h = mac(&self.password, &[]);
        h.update(hello);
        hello[session_id_at + 28..session_id_at + 32].copy_from_slice(&tag(&h));
    }

    pub(crate) fn server_random(&mut self, random: [u8; 32]) {
        self.server_random = Some(random);
        self.hmac_sr = Some(mac(&self.password, &[&random]));
        self.xor = Sha256::new().chain_update(&self.password).chain_update(random).finalize().into();
    }

    /// Checks the server's tag on an encrypted handshake record and unmasks it.
    pub(crate) fn unwrap_handshake_record(&mut self, body: &[u8]) -> Result<Vec<u8>> {
        let h = self.hmac_sr.as_mut().ok_or_else(|| anyhow!("ShadowTLS: encrypted record before ServerHello"))?;
        if body.len() < 4 {
            bail!("ShadowTLS: short handshake record");
        }
        let mut next = h.clone();
        next.update(&body[4..]);
        if tag(&next) != body[..4] {
            bail!("ShadowTLS server did not prove the password (wrong shadow-tls-password, not a v3 server, or the connection was intercepted)");
        }
        *h = next;
        let mut plain = body[4..].to_vec();
        xor(&mut plain, &self.xor);
        Ok(plain)
    }
}

fn xor(data: &mut [u8], key: &[u8; 32]) {
    for (i, b) in data.iter_mut().enumerate() {
        *b ^= key[i % 32];
    }
}

/// Connects through a ShadowTLS v3 server; the returned stream carries the inner protocol.
pub async fn connect(mut stream: BoxStream, opts: &ShadowTlsOpts) -> Result<BoxStream> {
    let mut auth = HandshakeAuth::new(&opts.password);
    tls13_handshake(&mut stream, &opts.sni, Auth::ShadowTls(&mut auth)).await?;
    let random = auth.server_random.ok_or_else(|| anyhow!("ShadowTLS: no ServerHello"))?;
    let password = auth.password.clone();
    Ok(relay(stream, mac(&password, &[&random, b"C"]), mac(&password, &[&random, b"S"]), auth.hmac_sr))
}

/// Upstream: one record per write, tagged with the chained client HMAC. Downstream: drop
/// leftover handshake-server records (tagged with the handshake HMAC) and verify the rest.
fn relay(stream: BoxStream, mut up: HmacSha1, mut down: HmacSha1, mut leftover: Option<HmacSha1>) -> BoxStream {
    let (mut rd, mut wr) = tokio::io::split(stream);
    let (app, inner) = tokio::io::duplex(64 * 1024);
    let (mut ird, mut iwr) = tokio::io::split(inner);
    let mut tasks = tokio::task::JoinSet::new();
    tasks.spawn(async move {
        let mut buf = vec![0u8; MAX_PAYLOAD];
        loop {
            let n = match ird.read(&mut buf).await {
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            if wr.write_all(&seal(&mut up, &buf[..n])).await.is_err() {
                return;
            }
        }
        let _ = wr.shutdown().await;
    });
    tasks.spawn(async move {
        loop {
            let Ok((header, body)) = read_record(&mut rd).await else { break };
            match header[0] {
                0x14 => continue,
                0x17 if body.len() >= 4 => {}
                _ => break,
            }
            if let Some(h) = leftover.as_mut() {
                let mut next = h.clone();
                next.update(&body[4..]);
                if tag(&next) == body[..4] {
                    *h = next;
                    continue;
                }
                leftover = None;
            }
            match open(&mut down, &body) {
                Some(data) => {
                    if iwr.write_all(data).await.is_err() {
                        break;
                    }
                }
                None => {
                    log::debug!("ShadowTLS: record failed verification; closing");
                    break;
                }
            }
        }
        let _ = iwr.shutdown().await;
    });
    crate::util::keep_stream(Box::new(app), tasks)
}

/// `17 03 03 len | tag | data`; the tag is fed back into the chain.
fn seal(h: &mut HmacSha1, data: &[u8]) -> Vec<u8> {
    h.update(data);
    let t = tag(h);
    h.update(&t);
    let mut out = Vec::with_capacity(9 + data.len());
    out.extend_from_slice(&[0x17, 0x03, 0x03]);
    out.extend_from_slice(&((data.len() + 4) as u16).to_be_bytes());
    out.extend_from_slice(&t);
    out.extend_from_slice(data);
    out
}

fn open<'a>(h: &mut HmacSha1, body: &'a [u8]) -> Option<&'a [u8]> {
    h.update(&body[4..]);
    let t = tag(h);
    if t != body[..4] {
        return None;
    }
    h.update(&t);
    Some(&body[4..])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn dropping_relay_releases_a_silent_peer() {
        let (raw, _peer) = tokio::io::duplex(1);
        let (owner, released) = tokio::sync::oneshot::channel::<()>();
        let raw = crate::util::keep_stream(Box::new(raw), owner);
        let mut app = relay(raw, mac(b"pw", &[b"C"]), mac(b"pw", &[b"S"]), None);
        app.write_all(b"request").await.unwrap();
        tokio::task::yield_now().await;
        drop(app);
        tokio::time::timeout(std::time::Duration::from_secs(1), released).await.unwrap().unwrap_err();
    }

    #[test]
    fn options() {
        assert!(ShadowTlsOpts::new("pw", "www.apple.com", Some("3")).is_ok());
        assert!(ShadowTlsOpts::new("pw", "www.apple.com", None).is_ok());
        assert!(format!("{:#}", ShadowTlsOpts::new("pw", "www.apple.com", Some("2")).unwrap_err()).contains("only version 3"));
        assert!(ShadowTlsOpts::new("", "www.apple.com", None).is_err());
        assert!(ShadowTlsOpts::new("pw", " ", None).is_err());
    }

    #[test]
    fn session_id_is_an_hmac_of_the_zeroed_hello() {
        let a = HandshakeAuth::new("secret");
        let mut hello = vec![7u8; 120];
        a.sign_hello(&mut hello, 39);
        let mut zeroed = hello.clone();
        zeroed[67..71].fill(0);
        let mut h = mac(b"secret", &[]);
        h.update(&zeroed);
        assert_eq!(hello[67..71], tag(&h));
        // Everything outside the 28 random bytes and the tag is untouched.
        assert!(hello[..39].iter().chain(&hello[71..]).all(|b| *b == 7));
    }

    #[test]
    fn handshake_records_are_tagged_chained_and_masked() {
        let random = [9u8; 32];
        let mut client = HandshakeAuth::new("secret");
        client.server_random(random);
        // What a ShadowTLS server does to two relayed records.
        let key: [u8; 32] = Sha256::new().chain_update(b"secret").chain_update(random).finalize().into();
        let mut server = mac(b"secret", &[&random]);
        let mut wrap = |plain: &[u8]| {
            let mut masked = plain.to_vec();
            xor(&mut masked, &key);
            server.update(&masked);
            [tag(&server).to_vec(), masked].concat()
        };
        let (r1, r2) = (wrap(&[1u8; 50]), wrap(b"second record"));
        assert_eq!(client.unwrap_handshake_record(&r1).unwrap(), vec![1u8; 50]);
        assert_eq!(client.unwrap_handshake_record(&r2).unwrap(), b"second record");
        // Out of order, replayed or forged records fail.
        assert!(client.unwrap_handshake_record(&r1).is_err());
        let mut wrong = HandshakeAuth::new("other");
        wrong.server_random(random);
        assert!(wrong.unwrap_handshake_record(&wrap(b"x")).is_err());
    }

    #[test]
    fn data_frames_chain_the_tag() {
        let random = [3u8; 32];
        let (mut tx, mut rx) = (mac(b"pw", &[&random, b"C"]), mac(b"pw", &[&random, b"C"]));
        for msg in [&b"first"[..], b"second", &[0u8; 5000]] {
            let frame = seal(&mut tx, msg);
            assert_eq!(&frame[..3], &[0x17, 0x03, 0x03]);
            assert_eq!(u16::from_be_bytes([frame[3], frame[4]]) as usize, msg.len() + 4);
            assert_eq!(open(&mut rx, &frame[5..]), Some(msg));
        }
        // A frame tagged for the other direction doesn't verify.
        let mut s = mac(b"pw", &[&random, b"S"]);
        assert_eq!(open(&mut rx, &seal(&mut s, b"x")[5..]), None);
    }
}

#[cfg(test)]
mod config_tests {
    use crate::config::{parse_proxy, ProxyDef};
    use crate::proxy::obfs::SsPlugin;

    fn stls(def: &ProxyDef) -> &super::ShadowTlsOpts {
        match def {
            ProxyDef::Shadowsocks { plugin: Some(SsPlugin::ShadowTls(o)), .. } => o,
            other => panic!("not ShadowTLS: {other:?}"),
        }
    }

    #[test]
    fn surge_line_link_and_yaml_forms() {
        let (name, def) = parse_proxy(
            "HK = ss, hk.example, 443, encrypt-method=aes-128-gcm, password=pw, shadow-tls-password=stls, shadow-tls-sni=www.apple.com, shadow-tls-version=3",
        )
        .unwrap();
        assert_eq!((stls(&def).password.as_str(), stls(&def).sni.as_str()), ("stls", "www.apple.com"));
        // The line written back parses to the same node.
        let (_, again) = parse_proxy(&def.to_line(&name)).unwrap();
        assert_eq!(stls(&again), stls(&def));

        for (line, reason) in [
            ("A = ss, h, 443, encrypt-method=aes-128-gcm, password=pw, shadow-tls-password=x", "needs shadow-tls-sni"),
            ("A = ss, h, 443, encrypt-method=aes-128-gcm, password=pw, shadow-tls-password=x, shadow-tls-sni=a.com, shadow-tls-version=2", "only version 3"),
            ("A = ss, h, 443, encrypt-method=aes-128-gcm, password=pw, shadow-tls-password=x, shadow-tls-sni=a.com, obfs=tls", "cannot be combined"),
        ] {
            let err = format!("{:#}", parse_proxy(line).unwrap_err());
            assert!(err.contains(reason), "{line}: {err}");
        }

        let (nodes, errors) =
            crate::subscription::parse("ss://YWVzLTEyOC1nY206cHc@hk.example:443?plugin=shadow-tls%3Bhost%3Dwww.apple.com%3Bpassword%3Dstls%3Bversion%3D3#HK\n");
        assert!(errors.is_empty(), "{errors:?}");
        assert_eq!(stls(&nodes[0].1).sni, "www.apple.com");

        let (nodes, errors) = crate::yaml_nodes::parse("proxies:\n  - {name: HK, type: ss, server: hk.example, port: 443, cipher: aes-128-gcm, password: pw, plugin: shadow-tls, plugin-opts: {host: www.apple.com, password: stls, version: 3}}\n").unwrap();
        assert!(errors.is_empty(), "{errors:?}");
        assert_eq!(stls(&nodes[0].1).password, "stls");
    }
}
