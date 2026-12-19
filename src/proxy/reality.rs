//! REALITY client: a minimal TLS 1.3 client (X25519MLKEM768 / X25519, AES-128/256-GCM,
//! ChaCha20-Poly1305) with a Chrome-like ClientHello whose session ID carries REALITY's
//! authentication. Instead of a CA chain, the server proves itself with an ed25519
//! certificate whose signature is HMAC-SHA512(auth key, public key).
//!
//! Flow (mirrors Xray's client): one ephemeral X25519 key is used both for REALITY's
//! auth key (with the server's REALITY public key) and for the TLS key exchange.

use std::time::{SystemTime, UNIX_EPOCH};

use aes_gcm::aead::generic_array::GenericArray;
use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes128Gcm, Aes256Gcm};
use anyhow::{anyhow, bail, Context, Result};
use base64::Engine;
use chacha20poly1305::ChaCha20Poly1305;
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use log::debug;
use ml_kem::{Decapsulate, Kem, KeyExport, MlKem768};
use rand::RngCore;
use sha2::{Digest, Sha256, Sha384, Sha512};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};
use x25519_dalek::{PublicKey, StaticSecret};

use crate::util::BoxStream;

const MAX_RECORD: usize = 16384;
/// Version bytes Xray puts in the session ID (servers may enforce min/max client versions).
const CLIENT_VERSION: [u8; 3] = [1, 8, 24];

/// Parsed REALITY parameters.
#[derive(Debug, Clone)]
pub struct RealityOpts {
    pub public_key: [u8; 32],
    pub short_id: [u8; 8],
    pub server_name: String,
}

impl RealityOpts {
    /// `pbk`: the server's X25519 public key, base64url without padding (as Xray prints it);
    /// `sid`: short ID, up to 16 hex digits.
    pub fn parse(pbk: &str, sid: &str, server_name: &str) -> Result<Self> {
        use base64::engine::general_purpose::{STANDARD_NO_PAD, URL_SAFE_NO_PAD};
        let trimmed = pbk.trim().trim_end_matches('=');
        let key = URL_SAFE_NO_PAD.decode(trimmed).or_else(|_| STANDARD_NO_PAD.decode(trimmed)).map_err(|_| anyhow!("bad REALITY public key"))?;
        let public_key: [u8; 32] = key.try_into().map_err(|_| anyhow!("REALITY public key must be 32 bytes"))?;
        if sid.len() > 16 || !sid.len().is_multiple_of(2) {
            bail!("REALITY short id must be 0-16 hex digits, even length");
        }
        let mut short_id = [0u8; 8];
        let bytes = hex::decode(sid).map_err(|_| anyhow!("bad REALITY short id"))?;
        short_id[..bytes.len()].copy_from_slice(&bytes);
        if server_name.is_empty() {
            bail!("REALITY needs sni (the server name it impersonates)");
        }
        Ok(RealityOpts { public_key, short_id, server_name: server_name.to_string() })
    }
}

// ---------------------------------------------------------------- key schedule

/// The two hashes TLS 1.3 suites use.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Hash {
    Sha256,
    Sha384,
}

impl Hash {
    fn len(self) -> usize {
        match self {
            Hash::Sha256 => 32,
            Hash::Sha384 => 48,
        }
    }
    fn digest(self, data: &[u8]) -> Vec<u8> {
        match self {
            Hash::Sha256 => Sha256::digest(data).to_vec(),
            Hash::Sha384 => Sha384::digest(data).to_vec(),
        }
    }
    fn extract(self, salt: &[u8], ikm: &[u8]) -> Vec<u8> {
        match self {
            Hash::Sha256 => Hkdf::<Sha256>::extract(Some(salt), ikm).0.to_vec(),
            Hash::Sha384 => Hkdf::<Sha384>::extract(Some(salt), ikm).0.to_vec(),
        }
    }
    fn expand(self, prk: &[u8], info: &[u8], out: &mut [u8]) {
        match self {
            Hash::Sha256 => Hkdf::<Sha256>::from_prk(prk).expect("prk length").expand(info, out),
            Hash::Sha384 => Hkdf::<Sha384>::from_prk(prk).expect("prk length").expand(info, out),
        }
        .expect("expand length")
    }
    fn hmac(self, key: &[u8], data: &[u8]) -> Vec<u8> {
        match self {
            Hash::Sha256 => {
                let mut m = <Hmac<Sha256> as Mac>::new_from_slice(key).expect("hmac key");
                m.update(data);
                m.finalize().into_bytes().to_vec()
            }
            Hash::Sha384 => {
                let mut m = <Hmac<Sha384> as Mac>::new_from_slice(key).expect("hmac key");
                m.update(data);
                m.finalize().into_bytes().to_vec()
            }
        }
    }
}

fn expand_label(hash: Hash, secret: &[u8], label: &str, context: &[u8], len: usize) -> Vec<u8> {
    let full = format!("tls13 {label}");
    let mut info = Vec::with_capacity(4 + full.len() + context.len());
    info.extend_from_slice(&(len as u16).to_be_bytes());
    info.push(full.len() as u8);
    info.extend_from_slice(full.as_bytes());
    info.push(context.len() as u8);
    info.extend_from_slice(context);
    let mut out = vec![0u8; len];
    hash.expand(secret, &info, &mut out);
    out
}

fn derive_secret(hash: Hash, secret: &[u8], label: &str, transcript_hash: &[u8]) -> Vec<u8> {
    expand_label(hash, secret, label, transcript_hash, hash.len())
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Suite {
    Aes128Gcm,
    Aes256Gcm,
    Chacha20,
}

impl Suite {
    fn from_id(id: u16) -> Result<Self> {
        match id {
            0x1301 => Ok(Suite::Aes128Gcm),
            0x1302 => Ok(Suite::Aes256Gcm),
            0x1303 => Ok(Suite::Chacha20),
            other => bail!("server chose unexpected cipher suite {other:#06x}"),
        }
    }
    fn key_len(self) -> usize {
        match self {
            Suite::Aes128Gcm => 16,
            Suite::Aes256Gcm | Suite::Chacha20 => 32,
        }
    }
    fn hash(self) -> Hash {
        match self {
            Suite::Aes256Gcm => Hash::Sha384,
            _ => Hash::Sha256,
        }
    }
}

// Built once per connection and never moved on a hot path; boxing would only add an indirection.
#[allow(clippy::large_enum_variant)]
enum Aead2 {
    Aes(Aes128Gcm),
    Aes256(Aes256Gcm),
    Chacha(ChaCha20Poly1305),
}

/// One direction of record protection: AEAD, static IV and sequence number.
struct RecordCipher {
    aead: Aead2,
    iv: [u8; 12],
    seq: u64,
    suite: Suite,
    secret: Vec<u8>,
}

impl RecordCipher {
    fn new(suite: Suite, traffic_secret: &[u8]) -> Self {
        let key = expand_label(suite.hash(), traffic_secret, "key", b"", suite.key_len());
        let iv: [u8; 12] = expand_label(suite.hash(), traffic_secret, "iv", b"", 12).try_into().unwrap();
        let aead = match suite {
            Suite::Aes128Gcm => Aead2::Aes(Aes128Gcm::new_from_slice(&key).unwrap()),
            Suite::Aes256Gcm => Aead2::Aes256(Aes256Gcm::new_from_slice(&key).unwrap()),
            Suite::Chacha20 => Aead2::Chacha(ChaCha20Poly1305::new_from_slice(&key).unwrap()),
        };
        RecordCipher { aead, iv, seq: 0, suite, secret: traffic_secret.to_vec() }
    }

    fn update(&mut self) {
        let secret = expand_label(self.suite.hash(), &self.secret, "traffic upd", b"", self.suite.hash().len());
        *self = Self::new(self.suite, &secret);
    }

    fn nonce(&mut self) -> [u8; 12] {
        let mut n = self.iv;
        for (i, b) in self.seq.to_be_bytes().iter().enumerate() {
            n[4 + i] ^= b;
        }
        self.seq += 1;
        n
    }

    /// Encrypts `data` of `content_type` into a complete TLS record.
    fn seal(&mut self, content_type: u8, data: &[u8]) -> Vec<u8> {
        let mut inner = Vec::with_capacity(data.len() + 1);
        inner.extend_from_slice(data);
        inner.push(content_type);
        let len = (inner.len() + 16) as u16;
        let header = [0x17, 0x03, 0x03, (len >> 8) as u8, len as u8];
        let n = self.nonce();
        let n = GenericArray::from_slice(&n);
        let payload = Payload { msg: &inner, aad: &header };
        let ct = match &self.aead {
            Aead2::Aes(c) => c.encrypt(n, payload),
            Aead2::Aes256(c) => c.encrypt(n, payload),
            Aead2::Chacha(c) => c.encrypt(n, payload),
        }
        .expect("aead encrypt");
        [header.as_slice(), &ct].concat()
    }

    /// Decrypts one record body; returns (inner content type, plaintext).
    fn open(&mut self, header: &[u8; 5], body: &[u8]) -> Result<(u8, Vec<u8>)> {
        let n = self.nonce();
        let n = GenericArray::from_slice(&n);
        let payload = Payload { msg: body, aad: header };
        let mut pt = match &self.aead {
            Aead2::Aes(c) => c.decrypt(n, payload),
            Aead2::Aes256(c) => c.decrypt(n, payload),
            Aead2::Chacha(c) => c.decrypt(n, payload),
        }
        .map_err(|_| anyhow!("TLS record decryption failed"))?;
        while pt.last() == Some(&0) {
            pt.pop();
        }
        let ty = pt.pop().ok_or_else(|| anyhow!("empty TLS record"))?;
        Ok((ty, pt))
    }
}

// ---------------------------------------------------------------- ClientHello

fn grease(rng: &mut impl RngCore) -> u16 {
    0x0a0a + 0x1010 * (rng.next_u32() % 16) as u16
}

fn ext(out: &mut Vec<u8>, kind: u16, data: &[u8]) {
    out.extend_from_slice(&kind.to_be_bytes());
    out.extend_from_slice(&(data.len() as u16).to_be_bytes());
    out.extend_from_slice(data);
}

fn u16_list(items: &[u16]) -> Vec<u8> {
    let mut v = ((items.len() * 2) as u16).to_be_bytes().to_vec();
    for i in items {
        v.extend_from_slice(&i.to_be_bytes());
    }
    v
}

/// Offset of the 32-byte session ID inside the ClientHello handshake message.
const SESSION_ID_AT: usize = 4 + 2 + 32 + 1;

const X25519: u16 = 0x001d;
/// Hybrid post-quantum group; REALITY servers insist on a share for it ahead of X25519.
const X25519_MLKEM768: u16 = 0x11ec;
const MLKEM_EK_LEN: usize = 1184;
const MLKEM_CT_LEN: usize = 1088;

/// A Chrome-shaped ClientHello handshake message (type + length + body) with an all-zero
/// session ID, offering TLS 1.3 with X25519MLKEM768 and X25519 key shares (`mlkem_ek` is
/// the ML-KEM-768 encapsulation key; the hybrid share reuses the X25519 key, like Chrome).
fn client_hello(random: &[u8; 32], key_share: &[u8; 32], mlkem_ek: &[u8], server_name: &str) -> Vec<u8> {
    debug_assert_eq!(mlkem_ek.len(), MLKEM_EK_LEN);
    let mut rng = rand::thread_rng();
    let (g1, g2, g3, g4) = (grease(&mut rng), grease(&mut rng), grease(&mut rng), grease(&mut rng));
    let mut body = vec![0x03, 0x03];
    body.extend_from_slice(random);
    body.push(32);
    body.extend_from_slice(&[0u8; 32]);
    body.extend(u16_list(&[g1, 0x1301, 0x1302, 0x1303, 0xc02b, 0xc02f, 0xc02c, 0xc030, 0xcca9, 0xcca8, 0xc013, 0xc014, 0x009c, 0x009d, 0x002f, 0x0035]));
    body.extend_from_slice(&[1, 0]);

    let mut exts = Vec::new();
    ext(&mut exts, g2, &[]);
    let name = server_name.as_bytes();
    let mut sni = ((name.len() + 3) as u16).to_be_bytes().to_vec();
    sni.push(0);
    sni.extend_from_slice(&(name.len() as u16).to_be_bytes());
    sni.extend_from_slice(name);
    ext(&mut exts, 0x0000, &sni);
    ext(&mut exts, 0x0017, &[]);
    ext(&mut exts, 0xff01, &[0]);
    ext(&mut exts, 0x000a, &u16_list(&[g3, X25519_MLKEM768, X25519, 0x0017, 0x0018]));
    ext(&mut exts, 0x000b, &[1, 0]);
    ext(&mut exts, 0x0023, &[]);
    ext(&mut exts, 0x0010, &[0x00, 0x0c, 2, b'h', b'2', 8, b'h', b't', b't', b'p', b'/', b'1', b'.', b'1']);
    ext(&mut exts, 0x0005, &[1, 0, 0, 0, 0]);
    ext(&mut exts, 0x000d, &u16_list(&[0x0403, 0x0804, 0x0401, 0x0503, 0x0805, 0x0501, 0x0806, 0x0601]));
    ext(&mut exts, 0x0012, &[]);
    // compress_certificate (brotli), as Chrome: keeps the target's certificate flight small
    // enough for the REALITY server to mirror (it gives up past 17 KB).
    ext(&mut exts, 0x001b, &[2, 0x00, 0x02]);
    let mut shares = Vec::new();
    shares.extend_from_slice(&g3.to_be_bytes());
    shares.extend_from_slice(&[0, 1, 0]);
    shares.extend_from_slice(&X25519_MLKEM768.to_be_bytes());
    shares.extend_from_slice(&((mlkem_ek.len() + 32) as u16).to_be_bytes());
    shares.extend_from_slice(mlkem_ek);
    shares.extend_from_slice(key_share);
    shares.extend_from_slice(&X25519.to_be_bytes());
    shares.extend_from_slice(&32u16.to_be_bytes());
    shares.extend_from_slice(key_share);
    let mut ks = (shares.len() as u16).to_be_bytes().to_vec();
    ks.extend(shares);
    ext(&mut exts, 0x0033, &ks);
    ext(&mut exts, 0x002d, &[1, 1]);
    let mut versions = vec![6];
    for v in [g4, 0x0304, 0x0303] {
        versions.extend_from_slice(&v.to_be_bytes());
    }
    ext(&mut exts, 0x002b, &versions);
    // Like BoringSSL, never repeat the first GREASE extension: Go's parser (REALITY servers)
    // rejects duplicate extensions and the server then relays us to the real site.
    let mut g5 = grease(&mut rng);
    if g5 == g2 {
        g5 ^= 0x1010;
    }
    ext(&mut exts, g5, &[0]);

    body.extend_from_slice(&(exts.len() as u16).to_be_bytes());
    body.extend(exts);
    let mut msg = vec![0x01];
    msg.extend_from_slice(&(body.len() as u32).to_be_bytes()[1..]);
    msg.extend(body);
    msg
}

/// Seals REALITY's 16-byte session ID plaintext into the hello's session ID field.
fn seal_session_id(hello: &mut [u8], random: &[u8; 32], auth_key: &[u8; 32], short_id: &[u8; 8], unix: u32) {
    let mut plain = [0u8; 16];
    plain[..3].copy_from_slice(&CLIENT_VERSION);
    plain[4..8].copy_from_slice(&unix.to_be_bytes());
    plain[8..].copy_from_slice(short_id);
    let aead = Aes256Gcm::new_from_slice(auth_key).expect("key length");
    // The AAD is the whole hello with the session ID still zero.
    let sealed = aead.encrypt(GenericArray::from_slice(&random[20..]), Payload { msg: &plain, aad: hello }).expect("aead encrypt");
    hello[SESSION_ID_AT..SESSION_ID_AT + 32].copy_from_slice(&sealed);
}

fn reality_auth_key(shared: &[u8; 32], random: &[u8; 32]) -> [u8; 32] {
    let mut key = [0u8; 32];
    Hkdf::<Sha256>::new(Some(&random[..20]), shared).expand(b"REALITY", &mut key).expect("hkdf length");
    key
}

// ---------------------------------------------------------------- parsing

fn be16(b: &[u8], at: usize) -> Result<u16> {
    Ok(u16::from_be_bytes([*b.get(at).ok_or_else(short)?, *b.get(at + 1).ok_or_else(short)?]))
}

fn short() -> anyhow::Error {
    anyhow!("truncated TLS message")
}

/// From a ServerHello body: (cipher suite, key share group, server share).
fn parse_server_hello(body: &[u8]) -> Result<(u16, u16, Vec<u8>)> {
    const HRR: [u8; 32] = [
        0xcf, 0x21, 0xad, 0x74, 0xe5, 0x9a, 0x61, 0x11, 0xbe, 0x1d, 0x8c, 0x02, 0x1e, 0x65, 0xb8, 0x91, 0xc2, 0xa2, 0x11, 0x16, 0x7a, 0xbb, 0x8c, 0x5e, 0x07,
        0x9e, 0x09, 0xe2, 0xc8, 0xa8, 0x33, 0x9c,
    ];
    if body.get(2..34) == Some(&HRR[..]) {
        bail!("server sent HelloRetryRequest (it doesn't accept X25519?)");
    }
    let sid_len = *body.get(34).ok_or_else(short)? as usize;
    let mut p = 35 + sid_len;
    let suite = be16(body, p)?;
    p += 3;
    let ext_end = p + 2 + be16(body, p)? as usize;
    p += 2;
    let (mut version, mut share) = (0u16, None);
    while p + 4 <= ext_end {
        let (kind, len) = (be16(body, p)?, be16(body, p + 2)? as usize);
        let data = body.get(p + 4..p + 4 + len).ok_or_else(short)?;
        match kind {
            0x002b => version = be16(data, 0)?,
            0x0033 => {
                let (group, len) = (be16(data, 0)?, be16(data, 2)? as usize);
                let want = match group {
                    X25519 => 32,
                    X25519_MLKEM768 => MLKEM_CT_LEN + 32,
                    other => bail!("server chose key share group {other:#06x}"),
                };
                if len != want {
                    bail!("bad key share length {len} for group {group:#06x}");
                }
                share = Some((group, data.get(4..4 + len).ok_or_else(short)?.to_vec()));
            }
            _ => {}
        }
        p += 4 + len;
    }
    if version != 0x0304 {
        bail!("server didn't negotiate TLS 1.3");
    }
    let (group, share) = share.ok_or_else(|| anyhow!("server sent no key share"))?;
    Ok((suite, group, share))
}

/// Reads one DER TLV at `at`; returns (tag, content range).
fn der(b: &[u8], at: usize) -> Result<(u8, usize, usize)> {
    let tag = *b.get(at).ok_or_else(short)?;
    let first = *b.get(at + 1).ok_or_else(short)? as usize;
    let (len, start) = if first < 0x80 {
        (first, at + 2)
    } else {
        // Long form: 1 to 4 length bytes (a certificate is far smaller), so neither the length
        // nor the end it gives can overflow on a peer's crafted input.
        let n = first & 0x7f;
        if !(1..=4).contains(&n) {
            bail!("unsupported DER length");
        }
        let mut len = 0usize;
        for i in 0..n {
            len = (len << 8) | *b.get(at + 2 + i).ok_or_else(short)? as usize;
        }
        (len, at + 2 + n)
    };
    let end = start.checked_add(len).filter(|end| *end <= b.len()).ok_or_else(short)?;
    Ok((tag, start, end))
}

/// From an X.509 certificate: (ed25519 public key, signature value).
fn cert_key_and_signature(cert: &[u8]) -> Result<([u8; 32], Vec<u8>)> {
    let (_, outer, _) = der(cert, 0)?;
    let (_, tbs_start, tbs_end) = der(cert, outer)?;
    let (_, _, alg_end) = der(cert, tbs_end)?;
    let (tag, sig_start, sig_end) = der(cert, alg_end)?;
    if tag != 0x03 || sig_end <= sig_start {
        bail!("certificate has no signature");
    }
    let signature = cert.get(sig_start + 1..sig_end).ok_or_else(short)?.to_vec();
    let tbs = cert.get(tbs_start..tbs_end).ok_or_else(short)?;
    const ED25519_OID: [u8; 5] = [0x06, 0x03, 0x2b, 0x65, 0x70];
    let oid = tbs.windows(5).position(|w| w == ED25519_OID).ok_or_else(|| anyhow!("certificate key isn't ed25519"))?;
    let bit = tbs[oid..].windows(3).position(|w| w == [0x03, 0x21, 0x00]).ok_or_else(|| anyhow!("no ed25519 key"))?;
    let at = oid + bit + 3;
    let key = <[u8; 32]>::try_from(tbs.get(at..at + 32).ok_or_else(short)?).unwrap();
    Ok((key, signature))
}

fn verify_reality_cert(cert: &[u8], auth_key: &[u8; 32]) -> Result<()> {
    // Without valid auth the server relays the real site, whose certificate isn't ed25519.
    let (key, signature) = cert_key_and_signature(cert)
        .map_err(|e| anyhow!("REALITY verification failed: {e} (got the real site's certificate? check public key, short id and sni)"))?;
    let mut m = <Hmac<Sha512> as Mac>::new_from_slice(auth_key).expect("hmac key");
    m.update(&key);
    if m.finalize().into_bytes().as_slice() != signature.as_slice() {
        bail!("REALITY verification failed: the server isn't a REALITY server for this key (check public key, short id and sni)");
    }
    Ok(())
}

// ---------------------------------------------------------------- handshake

pub(crate) async fn read_record<R: AsyncRead + Unpin>(r: &mut R) -> Result<([u8; 5], Vec<u8>)> {
    let mut header = [0u8; 5];
    r.read_exact(&mut header).await.context("reading TLS record")?;
    let len = u16::from_be_bytes([header[3], header[4]]) as usize;
    if len > MAX_RECORD + 256 {
        bail!("TLS record too large");
    }
    let mut body = vec![0u8; len];
    r.read_exact(&mut body).await?;
    Ok((header, body))
}

/// Splits complete handshake messages off the front of `buf`.
/// The largest handshake message accepted. Real ones (a certificate chain is the biggest)
/// stay far below this; the 24-bit length field would otherwise let a peer that has not
/// been authenticated yet make the client buffer 16 MiB per connection.
const MAX_HANDSHAKE: usize = 256 * 1024;

fn take_handshake(buf: &mut Vec<u8>) -> Result<Option<Vec<u8>>> {
    if buf.len() < 4 {
        return Ok(None);
    }
    let len = u32::from_be_bytes([0, buf[1], buf[2], buf[3]]) as usize;
    if len > MAX_HANDSHAKE {
        bail!("TLS handshake message too large ({len} bytes)");
    }
    Ok((buf.len() >= 4 + len).then(|| buf.drain(..4 + len).collect()))
}

fn alert_text(body: &[u8]) -> String {
    match body.get(1) {
        Some(40) => "handshake_failure".into(),
        Some(42) => "bad_certificate".into(),
        Some(70) => "protocol_version".into(),
        Some(d) => format!("alert {d}"),
        None => "alert".into(),
    }
}

/// Runs the REALITY handshake over `stream` and returns the protected byte stream.
pub async fn connect(mut stream: BoxStream, opts: &RealityOpts) -> Result<BoxStream> {
    let r = handshake(&mut stream, opts).await?;
    Ok(protected_stream(stream, r))
}

/// The application-data protection of an established REALITY session.
pub struct RealityRecords {
    rx: RecordCipher,
    tx: RecordCipher,
    handshake: Vec<u8>,
    pending: Vec<u8>,
}

impl RealityRecords {
    fn new(rx: RecordCipher, tx: RecordCipher) -> Self {
        Self { rx, tx, handshake: Vec::new(), pending: Vec::new() }
    }

    fn post_handshake(&mut self, data: &[u8]) -> Result<()> {
        if self.handshake.len() + data.len() > MAX_HANDSHAKE {
            bail!("TLS post-handshake message too large");
        }
        self.handshake.extend_from_slice(data);
        while let Some(message) = take_handshake(&mut self.handshake)? {
            match message[0] {
                4 => {} // NewSessionTicket: this client does not resume sessions.
                24 => {
                    if message.len() != 5 || message[4] > 1 || !self.handshake.is_empty() {
                        bail!("invalid TLS KeyUpdate");
                    }
                    self.rx.update();
                    if message[4] == 1 {
                        if self.pending.len() > 64 * 1024 {
                            bail!("too many pending TLS KeyUpdate responses");
                        }
                        // The response uses the old sending key; subsequent records
                        // use the new generation, after these queued bytes on the wire.
                        self.pending.extend(self.tx.seal(0x16, &[24, 0, 0, 1, 0]));
                        self.tx.update();
                    }
                }
                _ => bail!("unexpected TLS post-handshake message"),
            }
        }
        Ok(())
    }
}

impl crate::proxy::vision::RecordLayer for RealityRecords {
    fn seal(&mut self, data: &[u8]) -> std::io::Result<Vec<u8>> {
        let mut out = std::mem::take(&mut self.pending);
        for chunk in data.chunks(MAX_RECORD) {
            out.extend(self.tx.seal(0x17, chunk));
        }
        Ok(out)
    }

    fn open(&mut self, record: &[u8]) -> std::io::Result<Option<Vec<u8>>> {
        let header: [u8; 5] =
            record.get(..5).and_then(|h| h.try_into().ok()).ok_or_else(|| std::io::Error::new(std::io::ErrorKind::InvalidData, "short TLS record"))?;
        if header[0] == 0x14 {
            return Ok(Some(Vec::new()));
        }
        match self.rx.open(&header, &record[5..]) {
            Ok((0x17, data)) if self.handshake.is_empty() => Ok(Some(data)),
            Ok((0x17, _)) => Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "interleaved TLS handshake")),
            Ok((0x16, data)) => {
                self.post_handshake(&data).map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e.to_string()))?;
                Ok(Some(Vec::new()))
            }
            Ok(_) => Ok(None),
            Err(e) => Err(std::io::Error::new(std::io::ErrorKind::InvalidData, e.to_string())),
        }
    }

    fn close(&mut self) -> Vec<u8> {
        let mut out = std::mem::take(&mut self.pending);
        out.extend(self.tx.seal(0x15, &[1, 0]));
        out
    }
}

/// Runs the REALITY handshake over `stream`, leaving it right after the client Finished.
pub async fn handshake(stream: &mut BoxStream, opts: &RealityOpts) -> Result<RealityRecords> {
    Ok(tls13_handshake(stream, &opts.server_name, Auth::Reality(opts)).await?.records)
}

/// How the server is authenticated, which also decides the session ID.
pub(crate) enum Auth<'a> {
    /// REALITY: the session ID carries sealed REALITY data and the certificate is REALITY's.
    Reality(&'a RealityOpts),
    /// ShadowTLS v3: the session ID carries an HMAC of the hello, and the server proves the
    /// password by tagging every encrypted handshake record (see `crate::proxy::shadowtls`). The
    /// handshake server's certificate is not checked: that proof replaces it.
    ShadowTls(&'a mut crate::proxy::shadowtls::HandshakeAuth),
}

pub(crate) struct Established {
    pub records: RealityRecords,
}

/// A TLS 1.3 handshake with a Chrome-shaped hello, ending right after the client Finished.
pub(crate) async fn tls13_handshake(stream: &mut BoxStream, server_name: &str, mut auth: Auth<'_>) -> Result<Established> {
    let secret = StaticSecret::random_from_rng(rand::thread_rng());
    let public = PublicKey::from(&secret);
    let mut random = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut random);

    let (mlkem_dk, mlkem_ek) = MlKem768::generate_keypair();
    let mut hello = client_hello(&random, public.as_bytes(), mlkem_ek.to_bytes().as_slice(), server_name);
    let mut auth_key = [0u8; 32];
    match &mut auth {
        Auth::Reality(opts) => {
            let auth_shared = secret.diffie_hellman(&PublicKey::from(opts.public_key));
            auth_key = reality_auth_key(auth_shared.as_bytes(), &random);
            let unix = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs() as u32);
            seal_session_id(&mut hello, &random, &auth_key, &opts.short_id, unix);
        }
        Auth::ShadowTls(st) => st.sign_hello(&mut hello, SESSION_ID_AT),
    }

    let mut record = vec![0x16, 0x03, 0x01];
    record.extend_from_slice(&(hello.len() as u16).to_be_bytes());
    record.extend_from_slice(&hello);
    stream.write_all(&record).await?;
    stream.flush().await?;

    // Raw transcript; hashed on demand once the suite (and so the hash) is known.
    let mut transcript = hello.clone();

    // ServerHello (plaintext; may be preceded by nothing else).
    let mut hs_buf = Vec::new();
    let server_hello = loop {
        let (header, body) = read_record(stream).await?;
        match header[0] {
            0x16 => {
                hs_buf.extend(body);
                if let Some(msg) = take_handshake(&mut hs_buf)? {
                    break msg;
                }
            }
            0x15 => bail!("server rejected the handshake ({})", alert_text(&body)),
            other => bail!("unexpected TLS record type {other} before ServerHello"),
        }
    };
    if server_hello[0] != 0x02 {
        bail!("expected ServerHello");
    }
    let (suite_id, group, server_share) = parse_server_hello(&server_hello[4..])?;
    if let Auth::ShadowTls(st) = &mut auth {
        st.server_random(server_hello.get(6..38).ok_or_else(short)?.try_into().unwrap());
    }
    let suite = Suite::from_id(suite_id)?;
    let hash = suite.hash();
    transcript.extend_from_slice(&server_hello);

    // X25519MLKEM768: the share is ML-KEM ciphertext then X25519; the secret is the
    // ML-KEM secret then the X25519 one.
    let x_share = <[u8; 32]>::try_from(&server_share[server_share.len() - 32..]).unwrap();
    let mut shared = Vec::with_capacity(64);
    if group == X25519_MLKEM768 {
        let ct = ml_kem::Ciphertext::<MlKem768>::try_from(&server_share[..MLKEM_CT_LEN]).map_err(|_| anyhow!("bad ML-KEM ciphertext"))?;
        let ss = mlkem_dk.decapsulate(&ct);
        shared.extend_from_slice(ss.as_slice());
    }
    shared.extend_from_slice(secret.diffie_hellman(&PublicKey::from(x_share)).as_bytes());
    let zeros = vec![0u8; hash.len()];
    let early = hash.extract(&zeros, &zeros);
    let empty_hash = hash.digest(b"");
    let hs_secret = hash.extract(&derive_secret(hash, &early, "derived", &empty_hash), &shared);
    let th = hash.digest(&transcript);
    let c_hs = derive_secret(hash, &hs_secret, "c hs traffic", &th);
    let s_hs = derive_secret(hash, &hs_secret, "s hs traffic", &th);
    let mut server_cipher = RecordCipher::new(suite, &s_hs);
    let mut client_cipher = RecordCipher::new(suite, &c_hs);

    // EncryptedExtensions, Certificate, CertificateVerify, Finished.
    let mut verified_cert = false;
    loop {
        let (mut header, mut body) = read_record(stream).await?;
        match header[0] {
            0x14 => continue,
            0x15 => bail!("server alert during handshake ({})", alert_text(&body)),
            0x17 => {}
            other => bail!("unexpected TLS record type {other} during handshake"),
        }
        if let Auth::ShadowTls(st) = &mut auth {
            body = st.unwrap_handshake_record(&body)?;
            header[3..5].copy_from_slice(&(body.len() as u16).to_be_bytes());
        }
        let (ty, plain) = server_cipher.open(&header, &body)?;
        if ty != 0x16 {
            bail!("unexpected content type {ty} during handshake");
        }
        hs_buf.extend(plain);
        let mut finished = false;
        while let Some(msg) = take_handshake(&mut hs_buf)? {
            match msg[0] {
                11 => {
                    let b = &msg[4..];
                    let ctx = *b.first().ok_or_else(short)? as usize;
                    let p = 1 + ctx + 3;
                    let l = b.get(p..p + 3).ok_or_else(short)?;
                    let len = u32::from_be_bytes([0, l[0], l[1], l[2]]) as usize;
                    let cert = b.get(p + 3..(p + 3).checked_add(len).ok_or_else(short)?).ok_or_else(short)?;
                    if let Auth::Reality(_) = auth {
                        verify_reality_cert(cert, &auth_key)?;
                    }
                    verified_cert = true;
                }
                // CompressedCertificate (RFC 8879), offered for a browser-like ClientHello. A
                // REALITY server for this key sends its own, plain certificate, so a compressed
                // one is the real site; ShadowTLS does not check the certificate itself.
                25 => match auth {
                    Auth::Reality(_) => bail!("server sent a compressed certificate: not a REALITY server for this key"),
                    _ => verified_cert = true,
                },
                20 => {
                    let key = expand_label(hash, &s_hs, "finished", b"", hash.len());
                    let expect = hash.hmac(&key, &hash.digest(&transcript));
                    if msg[4..] != expect[..] {
                        bail!("server Finished doesn't verify");
                    }
                    finished = true;
                }
                _ => {}
            }
            // Every message is bounded alone; so is their sum, or a peer could grow the
            // transcript without end by repeating messages before Finished.
            if transcript.len() + msg.len() > MAX_HANDSHAKE {
                bail!("TLS handshake too large");
            }
            transcript.extend_from_slice(&msg);
            if finished {
                break;
            }
        }
        if finished {
            break;
        }
    }
    if !verified_cert {
        bail!("server sent no certificate");
    }

    let th_server_fin = hash.digest(&transcript);
    let master = hash.extract(&derive_secret(hash, &hs_secret, "derived", &empty_hash), &zeros);
    let c_ap = derive_secret(hash, &master, "c ap traffic", &th_server_fin);
    let s_ap = derive_secret(hash, &master, "s ap traffic", &th_server_fin);

    let verify = hash.hmac(&expand_label(hash, &c_hs, "finished", b"", hash.len()), &th_server_fin);
    let mut fin = vec![20, 0, 0, verify.len() as u8];
    fin.extend(verify);
    let mut out = vec![0x14, 0x03, 0x03, 0x00, 0x01, 0x01];
    out.extend(client_cipher.seal(0x16, &fin));
    stream.write_all(&out).await?;
    stream.flush().await?;
    debug!("TLS 1.3 handshake with {server_name} done ({suite:?}, group {group:#06x})");

    if !hs_buf.is_empty() {
        debug!("TLS: {} stray handshake bytes after Finished", hs_buf.len());
    }
    Ok(Established { records: RealityRecords::new(RecordCipher::new(suite, &s_ap), RecordCipher::new(suite, &c_ap)) })
}

/// Bridges the TLS application-data records to a plain byte stream.
///
/// The two workers own the connection, so they must not outlive the stream returned:
/// when the reader ends (the server closed, or a bad record) the writer is stopped too; when
/// the writer ends (the returned stream was dropped or shut for writing) the reader keeps
/// delivering, but a server that then stays silent for `HALF_CLOSED_IDLE` no longer holds
/// the connection open.
fn protected_stream(stream: BoxStream, records: RealityRecords) -> BoxStream {
    use crate::proxy::vision::RecordLayer;
    let records = std::sync::Arc::new(parking_lot::Mutex::new(records));
    let received = records.clone();
    let pending = std::sync::Arc::new(tokio::sync::Notify::new());
    let wake_writer = pending.clone();
    const HALF_CLOSED_IDLE: std::time::Duration = std::time::Duration::from_secs(120);
    let (mut rd, mut wr) = tokio::io::split(stream);
    let (app, inner) = tokio::io::duplex(64 * 1024);
    let (mut ird, mut iwr) = tokio::io::split(inner);
    let activity = std::sync::Arc::new(std::sync::atomic::AtomicU64::new(0));
    let (writer_tx, writer_rx) = tokio::sync::oneshot::channel::<tokio::task::AbortHandle>();
    let seen = activity.clone();
    let mut tasks = tokio::task::JoinSet::new();
    let reader = tasks.spawn(async move {
        loop {
            let (header, body) = match read_record(&mut rd).await {
                Ok(r) => r,
                Err(_) => break,
            };
            seen.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            if header[0] == 0x14 {
                continue;
            }
            let record = [header.as_slice(), &body].concat();
            let result = received.lock().open(&record);
            wake_writer.notify_one();
            match result {
                Ok(Some(data)) => {
                    if iwr.write_all(&data).await.is_err() {
                        break;
                    }
                }
                Ok(None) | Err(_) => break,
            }
        }
        let _ = iwr.shutdown().await;
        if let Ok(writer) = {
            let mut writer_rx = writer_rx;
            writer_rx.try_recv()
        } {
            writer.abort();
        }
    });
    let reader_abort = reader;
    let writer = tasks.spawn(async move {
        let mut buf = vec![0u8; MAX_RECORD];
        loop {
            let n = tokio::select! {
                result = ird.read(&mut buf) => match result {
                    Ok(0) | Err(_) => break,
                    Ok(n) => n,
                },
                _ = pending.notified() => 0,
            };
            let out = records.lock().seal(&buf[..n]);
            let Ok(out) = out else {
                reader_abort.abort();
                return;
            };
            if wr.write_all(&out).await.is_err() {
                reader_abort.abort();
                return;
            }
        }
        let close = records.lock().close();
        let _ = wr.write_all(&close).await; // close_notify
        let _ = wr.shutdown().await;
        // Half-closed: the reader may still have a reply to deliver, but not forever.
        loop {
            let before = activity.load(std::sync::atomic::Ordering::Relaxed);
            tokio::time::sleep(HALF_CLOSED_IDLE).await;
            if reader_abort.is_finished() {
                return;
            }
            if activity.load(std::sync::atomic::Ordering::Relaxed) == before {
                reader_abort.abort();
                return;
            }
        }
    });
    let _ = writer_tx.send(writer);
    crate::util::keep_stream(Box::new(app), tasks)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_mlkem_share_uses_the_standard_encodings_and_decapsulates_a_server_ciphertext() {
        use ml_kem::{Encapsulate, TryKeyInit};
        let (dk, ek) = MlKem768::generate_keypair();
        let sent = ek.to_bytes();
        assert_eq!(sent.len(), MLKEM_EK_LEN);
        // The server rebuilds the key from the wire bytes and answers with a ciphertext.
        let server_ek = ml_kem::EncapsulationKey::<MlKem768>::new_from_slice(&sent).unwrap();
        let (ct, server_secret) = server_ek.encapsulate();
        assert_eq!(ct.len(), MLKEM_CT_LEN);
        let received = ml_kem::Ciphertext::<MlKem768>::try_from(ct.as_slice()).unwrap();
        assert_eq!(dk.decapsulate(&received), server_secret);
        assert!(ml_kem::Ciphertext::<MlKem768>::try_from(&ct[..MLKEM_CT_LEN - 1]).is_err());
    }

    #[test]
    fn key_updates_install_new_secrets_and_order_reciprocal_updates() {
        use crate::proxy::vision::RecordLayer;
        for suite in [Suite::Aes128Gcm, Suite::Aes256Gcm, Suite::Chacha20] {
            for requested in [0, 1] {
                let secret = vec![7; suite.hash().len()];
                let sending = vec![9; suite.hash().len()];
                let mut records = RealityRecords::new(RecordCipher::new(suite, &secret), RecordCipher::new(suite, &sending));
                let mut peer_tx = RecordCipher::new(suite, &secret);
                let mut peer_rx = RecordCipher::new(suite, &sending);
                // A handshake message may span record boundaries.
                assert!(records.open(&peer_tx.seal(0x16, &[24, 0])).unwrap().unwrap().is_empty());
                records.open(&peer_tx.seal(0x16, &[0, 1, requested])).unwrap();
                // Independently generated HKDF-Expand-Label("traffic upd") vectors.
                let (next_rx, next_tx) = if suite.hash().len() == 32 {
                    ("e4e9fd5395b1b2c12d57c49ca803ccab1944c4b7404cffb80eae7a8737708e4c", "5a61c6f8d21e95851a1edbc9290a7bb1661484bc1da5c8b402e4dea90c5c845e")
                } else {
                    (
                        "76eb5e0655ece81316ee028f0064bd573f0d57551094dd89316ce1d0f194da645649f31bf6f077cbf870aa584ca16022",
                        "ef9987c7b65bea0beb3e43cdb83349ed65a8cd9b9b24ef55150aeb7aeca790742d3e100910f9b8ee618f1fe561a4f7ee",
                    )
                };
                peer_tx = RecordCipher::new(suite, &hex::decode(next_rx).unwrap());
                assert_eq!(records.open(&peer_tx.seal(0x17, b"new receiving generation")).unwrap().unwrap(), b"new receiving generation");
                let out = records.seal(b"new sending generation").unwrap();
                let mut rest = out.as_slice();
                if requested == 1 {
                    let len = 5 + u16::from_be_bytes([rest[3], rest[4]]) as usize;
                    assert_eq!(peer_rx.open(rest[..5].try_into().unwrap(), &rest[5..len]).unwrap(), (0x16, vec![24, 0, 0, 1, 0]));
                    peer_rx = RecordCipher::new(suite, &hex::decode(next_tx).unwrap());
                    rest = &rest[len..];
                }
                assert_eq!(peer_rx.open(rest[..5].try_into().unwrap(), &rest[5..]).unwrap(), (0x17, b"new sending generation".to_vec()));
            }
        }
        for malformed in [&[24, 0, 0, 1, 2][..], &[24, 0, 0, 0][..], &[24, 0, 0, 2, 0, 0][..]] {
            let mut peer = RecordCipher::new(Suite::Aes128Gcm, &[7; 32]);
            let mut records = RealityRecords::new(RecordCipher::new(Suite::Aes128Gcm, &[7; 32]), RecordCipher::new(Suite::Aes128Gcm, &[9; 32]));
            assert!(records.open(&peer.seal(0x16, malformed)).is_err());
        }
    }

    #[tokio::test]
    async fn both_record_consumers_answer_key_updates_without_application_writes() {
        for vision in [false, true] {
            tokio::time::timeout(std::time::Duration::from_secs(2), async {
                let suite = Suite::Aes128Gcm;
                let records = RealityRecords::new(RecordCipher::new(suite, &[7; 32]), RecordCipher::new(suite, &[9; 32]));
                let (wire, mut peer) = tokio::io::duplex(4096);
                let mut app = if vision {
                    crate::proxy::vision::connect(Box::new(wire), Box::new(records), [1; 16], Vec::new())
                } else {
                    protected_stream(Box::new(wire), records)
                };
                if vision {
                    app.write_all(b"start").await.unwrap();
                }
                let server = tokio::spawn(async move {
                    let mut tx = RecordCipher::new(suite, &[7; 32]);
                    let mut rx = RecordCipher::new(suite, &[9; 32]);
                    if vision {
                        let (head, body) = read_record(&mut peer).await.unwrap();
                        assert_eq!(rx.open(&head, &body).unwrap().0, 0x17);
                    }
                    peer.write_all(&tx.seal(0x16, &[24, 0, 0, 1, 1])).await.unwrap();
                    tx.update();
                    // Require the response before sending any application data.
                    let (head, body) = read_record(&mut peer).await.unwrap();
                    assert_eq!(rx.open(&head, &body).unwrap(), (0x16, vec![24, 0, 0, 1, 0]));
                    rx.update();
                    let mut payload = Vec::new();
                    if vision {
                        payload.extend_from_slice(&[0, 0]); // VLESS response header.
                        payload.extend_from_slice(&[1; 16]);
                        payload.extend_from_slice(&[1, 0, 4, 0, 0]); // End, content=4, padding=0.
                    }
                    payload.extend_from_slice(b"pong");
                    peer.write_all(&tx.seal(0x17, &payload)).await.unwrap();
                    // Keep the transport alive until delivery is observed.
                    let _ = read_record(&mut peer).await;
                });
                let mut data = [0; 4];
                app.read_exact(&mut data).await.unwrap();
                assert_eq!(&data, b"pong");
                drop(app);
                server.abort();
            })
            .await
            .expect("KeyUpdate must be answered while the application is idle");
        }
    }

    #[test]
    fn crafted_der_lengths_are_errors_not_panics() {
        // A long-form length of eight 0xff bytes, then one that overflows the end.
        assert!(der(&[0x30, 0x88, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00], 0).is_err());
        assert!(der(&[0x30, 0x84, 0xff, 0xff, 0xff, 0xff, 0x00], 0).is_err());
        assert!(cert_key_and_signature(&[0x30, 0x0e, 0x30, 0x88, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00, 0x03, 0x01, 0x00]).is_err());
        assert_eq!(der(&[0x04, 0x81, 0x01, 0xaa], 0).unwrap(), (0x04, 3, 4));
    }

    #[test]
    fn oversized_handshake_messages_are_refused_before_buffering() {
        let mut ok = vec![0x02, 0, 0, 3, 1, 2, 3, 0xff];
        assert_eq!(take_handshake(&mut ok).unwrap(), Some(vec![0x02, 0, 0, 3, 1, 2, 3]));
        assert_eq!(ok, vec![0xff]);
        let mut partial = vec![0x0b, 0, 0x10, 0, 1, 2];
        assert_eq!(take_handshake(&mut partial).unwrap(), None, "an incomplete message of a sane size waits for more");
        let mut huge = vec![0x0b, 0xff, 0xff, 0xff, 0];
        assert!(take_handshake(&mut huge).unwrap_err().to_string().contains("too large"));
    }

    /// RFC 8448 "Simple 1-RTT Handshake": handshake secrets from the shared X25519 secret.
    #[test]
    fn key_schedule_matches_rfc8448() {
        let shared = hex::decode("8bd4054fb55b9d63fdfbacf9f04b9f0d35e6d63f537563efd46272900f89492d").unwrap();
        let h = Hash::Sha256;
        let early = h.extract(&[0u8; 32], &[0u8; 32]);
        assert_eq!(hex::encode(&early), "33ad0a1c607ec03b09e6cd9893680ce210adf300aa1f2660e1b22e10f170f92a");
        let empty = h.digest(b"");
        let derived = derive_secret(h, &early, "derived", &empty);
        assert_eq!(hex::encode(&derived), "6f2615a108c702c5678f54fc9dbab69716c076189c48250cebeac3576c3611ba");
        let hs = h.extract(&derived, &shared);
        assert_eq!(hex::encode(hs), "1dc826e93606aa6fdc0aadc12f741b01046aa6b99f691ed221a9f0ca043fbeac");
    }

    #[test]
    fn hello_shape_and_session_id_sealing() {
        let random = [7u8; 32];
        let share = [9u8; 32];
        let mut hello = client_hello(&random, &share, &[4u8; MLKEM_EK_LEN], "www.example.com");
        assert_eq!(hello[0], 1);
        assert_eq!(u32::from_be_bytes([0, hello[1], hello[2], hello[3]]) as usize, hello.len() - 4);
        assert!(hello[SESSION_ID_AT..SESSION_ID_AT + 32].iter().all(|b| *b == 0));
        assert!(hello.windows(15).any(|w| w == b"www.example.com"));
        // The hybrid share (1216 bytes) comes before the plain X25519 one.
        let hybrid = hello.windows(4).position(|w| w == [0x11, 0xec, 0x04, 0xc0]).unwrap();
        let plain = hello.windows(4).position(|w| w == [0x00, 0x1d, 0x00, 0x20]).unwrap();
        assert!(hybrid < plain);
        // Go's TLS parser (REALITY servers) rejects duplicate extensions, so the two GREASE
        // extensions must never collide.
        for _ in 0..500 {
            let h = client_hello(&random, &share, &[4u8; MLKEM_EK_LEN], "www.example.com");
            let mut p = SESSION_ID_AT + 32;
            p += 2 + be16(&h, p).unwrap() as usize; // cipher suites
            p += 1 + h[p] as usize; // compression methods
            let end = p + 2 + be16(&h, p).unwrap() as usize;
            p += 2;
            let mut seen = std::collections::HashSet::new();
            while p < end {
                assert!(seen.insert(be16(&h, p).unwrap()), "duplicate extension in ClientHello");
                p += 4 + be16(&h, p + 2).unwrap() as usize;
            }
            assert_eq!(p, end);
        }
        assert_eq!(&hello[hybrid + 4 + MLKEM_EK_LEN..hybrid + 4 + MLKEM_EK_LEN + 32], &share);
        let zeroed = hello.clone();
        let key = [3u8; 32];
        seal_session_id(&mut hello, &random, &key, &[0xab; 8], 1_700_000_000);
        // The server reverses this with the same key, nonce and the zeroed hello as AAD.
        let sid = &hello[SESSION_ID_AT..SESSION_ID_AT + 32];
        let plain = Aes256Gcm::new_from_slice(&key).unwrap().decrypt(GenericArray::from_slice(&random[20..]), Payload { msg: sid, aad: &zeroed }).unwrap();
        assert_eq!(&plain[..3], &CLIENT_VERSION);
        assert_eq!(&plain[4..8], &1_700_000_000u32.to_be_bytes());
        assert_eq!(&plain[8..], &[0xab; 8]);
    }

    #[test]
    fn record_roundtrip() {
        for suite in [Suite::Aes128Gcm, Suite::Aes256Gcm, Suite::Chacha20] {
            let secret = vec![5u8; suite.hash().len()];
            let (mut a, mut b) = (RecordCipher::new(suite, &secret), RecordCipher::new(suite, &secret));
            for msg in [&b"hello"[..], &[0u8; 0][..], &[1u8; 16000][..]] {
                let rec = a.seal(0x17, msg);
                let header: [u8; 5] = rec[..5].try_into().unwrap();
                assert_eq!(b.open(&header, &rec[5..]).unwrap(), (0x17, msg.to_vec()));
            }
        }
    }

    #[test]
    fn options() {
        let o = RealityOpts::parse("9I6Pn-IkB7bhN8WjQWdKJhwFS7VS9qGcApt5SmR43G4", "6ba85179e30d4fc2", "www.microsoft.com").unwrap();
        assert_eq!(o.short_id, [0x6b, 0xa8, 0x51, 0x79, 0xe3, 0x0d, 0x4f, 0xc2]);
        assert_eq!(RealityOpts::parse("9I6Pn-IkB7bhN8WjQWdKJhwFS7VS9qGcApt5SmR43G4", "ab", "x").unwrap().short_id[..2], [0xab, 0]);
        assert!(RealityOpts::parse("short", "", "x").is_err());
        assert!(RealityOpts::parse("9I6Pn-IkB7bhN8WjQWdKJhwFS7VS9qGcApt5SmR43G4", "abc", "x").is_err());
    }
}
