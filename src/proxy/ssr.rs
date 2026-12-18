//! ShadowsocksR client (TCP and UDP).
//!
//! Layers, from the application down: protocol (origin, auth_aes128_md5/sha1,
//! auth_chain_a/b) → Shadowsocks stream cipher (the IV leads each direction) → obfs (plain,
//! http_simple, http_post, tls1.2_ticket_auth) → TCP. The first plaintext is the SOCKS
//! address of the target. Wire formats follow the original shadowsocksr and mihomo.
//!
//! SSR's stream ciphers have no integrity protection; it is supported for old subscriptions,
//! not recommended for new servers. UDP uses the protocol authentication framing
//! over the stream cipher, without the TCP obfuscation layer.

use std::collections::HashMap;
use std::sync::Arc;
use parking_lot::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use aes::cipher::{BlockEncrypt, KeyInit, KeyIvInit, StreamCipher};
use anyhow::{anyhow, bail, Context, Result};
use base64::Engine;
use hmac::{Hmac, Mac};
use log::debug;
use md5::{Digest, Md5};
use rand::{Rng, RngCore};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};

use crate::util::{BoxStream, Target};

// ---------------------------------------------------------------- configuration

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Config {
    pub server: String,
    pub port: u16,
    pub method: String,
    pub password: String,
    pub protocol: String,
    pub protocol_param: String,
    pub obfs: String,
    pub obfs_param: String,
}

pub const METHODS: &[&str] = &[
    "none", "aes-128-cfb", "aes-192-cfb", "aes-256-cfb", "aes-128-ctr", "aes-192-ctr", "aes-256-ctr",
    "chacha20", "chacha20-ietf", "rc4-md5",
];
pub const PROTOCOLS: &[&str] = &["origin", "auth_aes128_md5", "auth_aes128_sha1", "auth_chain_a", "auth_chain_b"];
pub const OBFS: &[&str] = &["plain", "http_simple", "http_post", "tls1.2_ticket_auth"];

impl Config {
    #[allow(clippy::too_many_arguments)] // the fields of an SSR link, in link order
    /// Checks and normalises names: lower case, `_compatible` suffixes dropped (they only
    /// change server behaviour), `dummy` read as `none`. `table` is a real (if weak) cipher,
    /// not plaintext: it is refused, never sent as `none`.
    pub fn new(server: String, port: u16, method: &str, password: &str, protocol: &str, protocol_param: &str, obfs: &str, obfs_param: &str) -> Result<Self> {
        let norm = |s: &str| s.trim().to_ascii_lowercase().trim_end_matches("_compatible").to_string();
        let method = match norm(method).as_str() { "dummy" | "" => "none".to_string(), m => m.to_string() };
        let protocol = match norm(protocol).as_str() { "" => "origin".to_string(), p => p.to_string() };
        let obfs = match norm(obfs).as_str() { "" => "plain".to_string(), o => o.to_string() };
        if !METHODS.contains(&method.as_str()) { bail!("SSR cipher {method:?} not supported (supported: {})", METHODS.join(", ")); }
        if !PROTOCOLS.contains(&protocol.as_str()) { bail!("SSR protocol {protocol:?} not supported (supported: {})", PROTOCOLS.join(", ")); }
        if !OBFS.contains(&obfs.as_str()) { bail!("SSR obfs {obfs:?} not supported (supported: {})", OBFS.join(", ")); }
        if password.is_empty() { bail!("SSR needs a password"); }
        // Several obfs hosts are comma-separated in links; `|` keeps them in one proxy-line value.
        let obfs_param = obfs_param.trim().replace(',', "|");
        Ok(Config { server, port, method, password: password.into(), protocol, protocol_param: protocol_param.trim().into(), obfs, obfs_param })
    }

    /// `ssr, server, port, encrypt-method=..., password=..., protocol=..., obfs=...`.
    pub fn parse(server: String, port: u16, params: &mut HashMap<String, String>) -> Result<Self> {
        let mut take = |k: &str| params.remove(k).unwrap_or_default();
        let method = take("encrypt-method");
        let password = take("password");
        let (protocol, protocol_param, obfs, obfs_param) = (take("protocol"), take("protocol-param"), take("obfs"), take("obfs-param"));
        Config::new(server, port, &method, &password, &protocol, &protocol_param, &obfs, &obfs_param)
    }

    pub fn to_line(&self, parts: &mut Vec<String>) {
        parts.extend(["ssr".into(), self.server.clone(), self.port.to_string()]);
        parts.push(format!("encrypt-method={}", self.method));
        parts.push(format!("password={}", self.password));
        parts.push(format!("protocol={}", self.protocol));
        if !self.protocol_param.is_empty() { parts.push(format!("protocol-param={}", self.protocol_param)); }
        parts.push(format!("obfs={}", self.obfs));
        if !self.obfs_param.is_empty() { parts.push(format!("obfs-param={}", self.obfs_param)); }
    }
}

/// `ssr://base64(server:port:protocol:method:obfs:base64(password)/?obfsparam=..&protoparam=..&remarks=..)`.
pub fn parse_link(link: &str) -> Result<(Option<String>, Config)> {
    let body = link.strip_prefix("ssr://").ok_or_else(|| anyhow!("not an ssr:// link"))?;
    let text = String::from_utf8(b64(body.trim()).context("ssr:// link is not base64")?).context("ssr:// link is not UTF-8")?;
    let (main, query) = text.split_once("/?").or_else(|| text.split_once('?')).unwrap_or((&text, ""));
    let main = main.trim_end_matches('/');
    let fields: Vec<&str> = main.rsplitn(6, ':').collect();
    if fields.len() != 6 { bail!("ssr:// link needs server:port:protocol:method:obfs:password"); }
    let (password, obfs, method, protocol, port, server) = (fields[0], fields[1], fields[2], fields[3], fields[4], fields[5]);
    let password = String::from_utf8(b64(password)?).context("ssr:// password is not UTF-8")?;
    let port: u16 = port.parse().with_context(|| format!("bad ssr:// port {port:?}"))?;
    let mut q = HashMap::new();
    for kv in query.split('&').filter(|kv| !kv.is_empty()) {
        let (k, v) = kv.split_once('=').unwrap_or((kv, ""));
        q.insert(k, String::from_utf8(b64(v).unwrap_or_default()).unwrap_or_default());
    }
    let get = |k: &str| q.get(k).cloned().unwrap_or_default();
    let server = server.trim_start_matches('[').trim_end_matches(']').to_string();
    let config = Config::new(server, port, method, &password, protocol, &get("protoparam"), obfs, &get("obfsparam"))?;
    Ok((q.get("remarks").cloned().filter(|r| !r.is_empty()), config))
}

/// The options of an `ssr://` link that `parse_link` does not read (`group` only names the
/// provider), for reporting.
pub fn unread_link_options(link: &str) -> Vec<String> {
    let Some(text) = link.strip_prefix("ssr://").and_then(|body| b64(body.trim()).ok()).and_then(|b| String::from_utf8(b).ok()) else { return Vec::new() };
    let query = text.split_once("/?").or_else(|| text.split_once('?')).map_or("", |(_, q)| q);
    let mut keys: Vec<String> = query.split('&').filter_map(|kv| kv.split_once('='))
        .filter(|(k, v)| !v.is_empty() && !matches!(*k, "protoparam" | "obfsparam" | "remarks" | "group"))
        .map(|(k, _)| k.to_string()).collect();
    keys.sort();
    keys
}

/// SSR links use URL-safe or standard base64, usually without padding.
fn b64(s: &str) -> Result<Vec<u8>> {
    let s = s.trim().replace('-', "+").replace('_', "/");
    let s = s.trim_end_matches('=');
    Ok(base64::engine::general_purpose::STANDARD_NO_PAD.decode(s)?)
}

// ---------------------------------------------------------------- stream cipher

pub(crate) type Xform = Box<dyn FnMut(&mut [u8]) + Send>;

pub(crate) fn key_len(method: &str) -> usize {
    match method {
        "aes-128-cfb" | "aes-128-ctr" | "rc4-md5" | "none" => 16,
        "aes-192-cfb" | "aes-192-ctr" => 24,
        _ => 32,
    }
}

pub(crate) fn iv_len(method: &str) -> usize {
    match method {
        "none" => 0,
        "chacha20" => 8,
        "chacha20-ietf" => 12,
        _ => 16,
    }
}

fn md5(parts: &[&[u8]]) -> [u8; 16] {
    let mut h = Md5::new();
    for p in parts { h.update(p); }
    h.finalize().into()
}

fn rc4(key: &[u8; 16]) -> Xform {
    let mut c = rc4::Rc4::<rc4::consts::U16>::new(key.into());
    Box::new(move |d| c.apply_keystream(d))
}

/// One direction of the stream cipher, keyed with that direction's IV.
pub(crate) fn stream_cipher(method: &str, key: &[u8], iv: &[u8], encrypt: bool) -> Xform {
    macro_rules! cfb {
        ($aes:ty) => {
            if encrypt {
                let mut c = cfb_mode::BufEncryptor::<$aes>::new_from_slices(key, iv).expect("key and IV sizes");
                Box::new(move |d: &mut [u8]| c.encrypt(d))
            } else {
                let mut c = cfb_mode::BufDecryptor::<$aes>::new_from_slices(key, iv).expect("key and IV sizes");
                Box::new(move |d: &mut [u8]| c.decrypt(d))
            }
        };
    }
    macro_rules! keystream {
        ($c:ty) => {{
            let mut c = <$c>::new_from_slices(key, iv).expect("key and IV sizes");
            Box::new(move |d: &mut [u8]| c.apply_keystream(d))
        }};
    }
    match method {
        "aes-128-cfb" => cfb!(aes::Aes128),
        "aes-192-cfb" => cfb!(aes::Aes192),
        "aes-256-cfb" => cfb!(aes::Aes256),
        "aes-128-ctr" => keystream!(ctr::Ctr128BE<aes::Aes128>),
        "aes-192-ctr" => keystream!(ctr::Ctr128BE<aes::Aes192>),
        "aes-256-ctr" => keystream!(ctr::Ctr128BE<aes::Aes256>),
        "chacha20" => keystream!(chacha20::ChaCha20Legacy),
        "chacha20-ietf" => keystream!(chacha20::ChaCha20),
        "rc4-md5" => rc4(&md5(&[key, iv])),
        _ => Box::new(|_: &mut [u8]| {}),
    }
}

// ---------------------------------------------------------------- shared helpers

fn hmac_md5(key: &[u8], data: &[&[u8]]) -> [u8; 16] {
    let mut h = <Hmac::<Md5> as Mac>::new_from_slice(key).expect("any key length");
    for d in data { h.update(d); }
    h.finalize().into_bytes().into()
}

fn hmac_sha1(key: &[u8], data: &[&[u8]]) -> [u8; 20] {
    let mut h = <Hmac::<sha1::Sha1> as Mac>::new_from_slice(key).expect("any key length");
    for d in data { h.update(d); }
    h.finalize().into_bytes().into()
}

fn rand_below(n: usize) -> usize {
    if n == 0 { 0 } else { rand::thread_rng().gen_range(0..n) }
}

fn random_bytes(n: usize) -> Vec<u8> {
    let mut v = vec![0u8; n];
    rand::thread_rng().fill_bytes(&mut v);
    v
}

fn unix_time() -> u32 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs() as u32)
}

fn b64_std(data: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(data)
}

/// AES-128-CBC with a zero IV over exactly one block, keyed with MD5(`key_text`).
fn aes_block(key_text: &str, block: [u8; 16]) -> [u8; 16] {
    let cipher = aes::Aes128::new((&md5(&[key_text.as_bytes()])).into());
    let mut b = block.into();
    cipher.encrypt_block(&mut b);
    b.into()
}

/// The client and connection IDs a server uses to spot replays; shared by every
/// connection to one node, as the reference clients do.
#[derive(Default)]
struct AuthIds { client_id: [u8; 4], connection_id: u32 }

impl AuthIds {
    fn next(&mut self) -> ([u8; 4], u32) {
        if self.connection_id == 0 || self.connection_id > 0xff00_0000 {
            rand::thread_rng().fill_bytes(&mut self.client_id);
            self.connection_id = rand::thread_rng().gen::<u32>() & 0x00ff_ffff;
        }
        self.connection_id += 1;
        (self.client_id, self.connection_id)
    }
}

/// Bytes of the first write that go into the auth header: the SOCKS address and a
/// little random extra.
fn head_size(data: &[u8]) -> usize {
    let size = match data.first().map(|b| b & 7) {
        Some(1) => 7,
        Some(4) => 19,
        Some(3) => 4 + *data.get(1).unwrap_or(&0) as usize,
        _ => 30,
    };
    data.len().min(size + rand_below(32))
}

/// `(protocol param, cipher key)` → `(user ID, user key)`. A `uid:key` param authenticates
/// as that user; otherwise a random ID with the cipher key.
fn user(param: &str, key: &[u8], hash: impl Fn(&[u8]) -> Vec<u8>) -> ([u8; 4], Vec<u8>) {
    if let Some((uid, ukey)) = param.split_once(':') {
        if let Ok(uid) = uid.trim().parse::<u32>() {
            return (uid.to_le_bytes(), hash(ukey.as_bytes()));
        }
    }
    let mut id = [0u8; 4];
    rand::thread_rng().fill_bytes(&mut id);
    (id, key.to_vec())
}

// ---------------------------------------------------------------- protocols

trait Protocol: Send {
    fn encode(&mut self, data: &[u8], out: &mut Vec<u8>);
    /// Consumes complete frames from `buf` into `out`.
    fn decode(&mut self, buf: &mut Vec<u8>, out: &mut Vec<u8>) -> Result<()>;
}

struct Origin;

impl Protocol for Origin {
    fn encode(&mut self, data: &[u8], out: &mut Vec<u8>) { out.extend_from_slice(data); }
    fn decode(&mut self, buf: &mut Vec<u8>, out: &mut Vec<u8>) -> Result<()> {
        out.append(buf);
        Ok(())
    }
}

/// auth_aes128_md5 / auth_aes128_sha1.
struct AuthAes128 {
    sha1: bool,
    salt: &'static str,
    key: Vec<u8>,
    iv: Vec<u8>,
    user_id: [u8; 4],
    user_key: Vec<u8>,
    client_id: [u8; 4],
    connection_id: u32,
    overhead: usize,
    sent_header: bool,
    pack_id: u32,
    recv_id: u32,
}

const TCP_MSS: usize = 1460;

impl AuthAes128 {
    fn new(sha1: bool, key: &[u8], iv: &[u8], param: &str, ids: ([u8; 4], u32), obfs_overhead: usize) -> Self {
        let (user_id, user_key) = user(param, key, |k| if sha1 { hmac_free_sha1(k) } else { md5(&[k]).to_vec() });
        AuthAes128 {
            sha1, salt: if sha1 { "auth_aes128_sha1" } else { "auth_aes128_md5" },
            key: key.to_vec(), iv: iv.to_vec(), user_id, user_key,
            client_id: ids.0, connection_id: ids.1, overhead: obfs_overhead + 9,
            sent_header: false, pack_id: 1, recv_id: 1,
        }
    }

    fn mac(&self, key: &[u8], data: &[&[u8]]) -> Vec<u8> {
        if self.sha1 { hmac_sha1(key, data).to_vec() } else { hmac_md5(key, data).to_vec() }
    }

    fn rand_len(&self, len: usize, full: usize) -> usize {
        if full >= 32 * 1024 - self.overhead { return 0; }
        let rev = TCP_MSS as isize - len as isize - self.overhead as isize;
        if rev == 0 { return 0; }
        if rev < 0 {
            return if rev > -(TCP_MSS as isize) { rand_below((rev + TCP_MSS as isize) as usize) } else { rand_below(32) };
        }
        rand_below(rev as usize)
    }

    fn pack_auth(&mut self, data: &[u8], out: &mut Vec<u8>) {
        let r = if data.len() > 400 { rand_below(512) } else { rand_below(1024) };
        let total = 35 + r + data.len();
        let mac_key = [self.iv.as_slice(), &self.key].concat();
        let start = out.len();
        let check = rand::thread_rng().gen::<u8>();
        out.push(check);
        out.extend_from_slice(&self.mac(&mac_key, &[&[check]])[..6]);
        out.extend_from_slice(&self.user_id);
        let mut plain = [0u8; 16];
        plain[..4].copy_from_slice(&unix_time().to_le_bytes());
        plain[4..8].copy_from_slice(&self.client_id);
        plain[8..12].copy_from_slice(&self.connection_id.to_le_bytes());
        plain[12..14].copy_from_slice(&(total as u16).to_le_bytes());
        plain[14..16].copy_from_slice(&(r as u16).to_le_bytes());
        out.extend_from_slice(&aes_block(&format!("{}{}", b64_std(&self.user_key), self.salt), plain));
        let tag = self.mac(&mac_key, &[&out[start + 7..start + 27]]);
        out.extend_from_slice(&tag[..4]);
        out.extend(random_bytes(r));
        out.extend_from_slice(data);
        let tag = self.mac(&self.user_key, &[&out[start..]]);
        out.extend_from_slice(&tag[..4]);
    }

    fn pack_data(&mut self, data: &[u8], full: usize, out: &mut Vec<u8>) {
        let r = self.rand_len(data.len(), full);
        let mut total = 2 + 2 + 3 + r + data.len() + 4;
        if r < 128 { total -= 2; }
        let mac_key = [self.user_key.as_slice(), &self.pack_id.to_le_bytes()].concat();
        self.pack_id = self.pack_id.wrapping_add(1);
        let start = out.len();
        out.extend_from_slice(&(total as u16).to_le_bytes());
        let tag = self.mac(&mac_key, &[&out[start..start + 2]]);
        out.extend_from_slice(&tag[..2]);
        if r < 128 {
            out.push(r as u8 + 1);
        } else {
            out.push(0xff);
            out.extend_from_slice(&((r + 3) as u16).to_le_bytes());
        }
        out.extend(random_bytes(r));
        out.extend_from_slice(data);
        let tag = self.mac(&mac_key, &[&out[start..]]);
        out.extend_from_slice(&tag[..4]);
    }
}

/// SHA1 of a user key (auth_aes128_sha1 hashes `uid:key` keys with plain SHA1).
fn hmac_free_sha1(data: &[u8]) -> Vec<u8> {
    use sha1::Digest as _;
    sha1::Sha1::digest(data).to_vec()
}

impl Protocol for AuthAes128 {
    fn encode(&mut self, mut data: &[u8], out: &mut Vec<u8>) {
        let full = data.len();
        if !self.sent_header {
            let n = head_size(data);
            self.pack_auth(&data[..n], out);
            data = &data[n..];
            self.sent_header = true;
        }
        for chunk in data.chunks(8100) { self.pack_data(chunk, full, out); }
    }

    fn decode(&mut self, buf: &mut Vec<u8>, out: &mut Vec<u8>) -> Result<()> {
        while buf.len() >= 4 {
            let mac_key = [self.user_key.as_slice(), &self.recv_id.to_le_bytes()].concat();
            if self.mac(&mac_key, &[&buf[..2]])[..2] != buf[2..4] { bail!("SSR {}: server frame MAC mismatch (wrong password or protocol?)", self.salt); }
            let len = u16::from_le_bytes([buf[0], buf[1]]) as usize;
            if !(7..8192).contains(&len) { bail!("SSR {}: bad server frame length {len}", self.salt); }
            if len > buf.len() { break; }
            if self.mac(&mac_key, &[&buf[..len - 4]])[..4] != buf[len - 4..len] { bail!("SSR {}: server frame MAC mismatch", self.salt); }
            self.recv_id = self.recv_id.wrapping_add(1);
            let pos = if buf[4] < 255 { buf[4] as usize + 4 } else { u16::from_le_bytes([buf[5], buf[6]]) as usize + 4 };
            if pos > len - 4 { bail!("SSR {}: bad server padding", self.salt); }
            out.extend_from_slice(&buf[pos..len - 4]);
            buf.drain(..len);
        }
        Ok(())
    }
}

/// The xorshift128+ generator auth_chain uses to pick padding lengths.
#[derive(Default)]
struct XorShift { s: [u64; 2] }

impl XorShift {
    fn next(&mut self) -> u64 {
        let (mut x, y) = (self.s[0], self.s[1]);
        self.s[0] = y;
        x ^= x << 23;
        x ^= y ^ (x >> 17) ^ (y >> 26);
        self.s[1] = x;
        x.wrapping_add(y)
    }

    fn init_with_length(&mut self, hash: &[u8; 16], len: usize) {
        let mut seed = *hash;
        seed[..2].copy_from_slice(&(len as u16).to_le_bytes());
        self.s = [u64::from_le_bytes(seed[..8].try_into().unwrap()), u64::from_le_bytes(seed[8..].try_into().unwrap())];
        for _ in 0..4 { self.next(); }
    }
}

impl XorShift {
    fn init_from(&mut self, bin: &[u8]) {
        self.s = [u64::from_le_bytes(bin[..8].try_into().unwrap()), u64::from_le_bytes(bin[8..16].try_into().unwrap())];
    }
}

/// auth_chain_b's padding targets: two sorted lists of record sizes, fixed by the cipher key.
#[derive(Clone)]
struct SizeLists { first: Vec<usize>, second: Vec<usize> }

impl SizeLists {
    fn new(key: &[u8]) -> Self {
        let mut rng = XorShift::default();
        rng.init_from(key);
        fn list(rng: &mut XorShift, n: u64) -> Vec<usize> {
            let mut v: Vec<usize> = (0..n).map(|_| (rng.next() % 2340 % 2040 % 1440) as usize).collect();
            v.sort_unstable();
            v
        }
        let n = rng.next() % 8 + 4;
        let first = list(&mut rng, n);
        let n = rng.next() % 16 + 8;
        let second = list(&mut rng, n);
        SizeLists { first, second }
    }

    fn rand_len(&self, len: usize, hash: &[u8; 16], rng: &mut XorShift, overhead: usize) -> usize {
        if len >= 1440 { return 0; }
        rng.init_with_length(hash, len);
        for list in [&self.first, &self.second] {
            let pos = list.partition_point(|&x| x < len + overhead);
            let fin = pos + (rng.next() % list.len() as u64) as usize;
            if fin < list.len() { return list[fin] - len - overhead; }
            if std::ptr::eq(list, &self.second) && fin < pos + list.len() - 1 { return 0; }
        }
        let m = if len > 1300 { 31 } else if len > 900 { 127 } else if len > 400 { 521 } else { 1021 };
        (rng.next() % m) as usize
    }
}

fn chain_rand_len(len: usize, hash: &[u8; 16], rng: &mut XorShift) -> usize {
    if len > 1440 { return 0; }
    rng.init_with_length(hash, len);
    let m = if len > 1300 { 31 } else if len > 900 { 127 } else if len > 400 { 521 } else { 1021 };
    (rng.next() % m) as usize
}

fn chain_start_pos(r: usize, rng: &mut XorShift) -> usize {
    if r == 0 { 0 } else { ((rng.next() % 8_589_934_609) % r as u64) as usize }
}

struct AuthChainA {
    /// auth_chain_b: its size lists; `None` for auth_chain_a.
    sizes: Option<SizeLists>,
    key: Vec<u8>,
    iv: Vec<u8>,
    user_id: [u8; 4],
    user_key: Vec<u8>,
    client_id: [u8; 4],
    connection_id: u32,
    overhead: usize,
    sent_header: bool,
    pack_id: u32,
    recv_id: u32,
    last_client_hash: [u8; 16],
    last_server_hash: [u8; 16],
    rng_client: XorShift,
    rng_server: XorShift,
    enc: Option<Xform>,
    dec: Option<Xform>,
}

impl AuthChainA {
    fn new(key: &[u8], iv: &[u8], param: &str, ids: ([u8; 4], u32), obfs_overhead: usize) -> Self {
        let (user_id, user_key) = user(param, key, |k| k.to_vec());
        AuthChainA {
            sizes: None,
            key: key.to_vec(), iv: iv.to_vec(), user_id, user_key, client_id: ids.0, connection_id: ids.1,
            overhead: obfs_overhead + 4, sent_header: false, pack_id: 1, recv_id: 1,
            last_client_hash: [0; 16], last_server_hash: [0; 16],
            rng_client: XorShift::default(), rng_server: XorShift::default(), enc: None, dec: None,
        }
    }

    fn pack_auth(&mut self, data: &[u8], out: &mut Vec<u8>) {
        let random = random_bytes(4);
        self.last_client_hash = hmac_md5(&[self.iv.as_slice(), &self.key].concat(), &[&random]);
        let rc4_key = md5(&[format!("{}{}", b64_std(&self.user_key), b64_std(&self.last_client_hash)).as_bytes()]);
        self.enc = Some(rc4(&rc4_key));
        self.dec = Some(rc4(&rc4_key));
        out.extend_from_slice(&random);
        out.extend_from_slice(&self.last_client_hash[..8]);
        let start = out.len();
        let uid = u32::from_le_bytes(self.user_id) ^ u32::from_le_bytes(self.last_client_hash[8..12].try_into().unwrap());
        out.extend_from_slice(&uid.to_le_bytes());
        let mut plain = [0u8; 16];
        plain[..4].copy_from_slice(&unix_time().to_le_bytes());
        plain[4..8].copy_from_slice(&self.client_id);
        plain[8..12].copy_from_slice(&self.connection_id.to_le_bytes());
        plain[12..14].copy_from_slice(&(self.overhead as u16).to_le_bytes());
        let salt = if self.sizes.is_some() { "auth_chain_b" } else { "auth_chain_a" };
        out.extend_from_slice(&aes_block(&format!("{}{salt}", b64_std(&self.user_key)), plain));
        self.last_server_hash = hmac_md5(&self.user_key, &[&out[start..]]);
        out.extend_from_slice(&self.last_server_hash[..4]);
        self.pack_data(data, out);
    }

    fn pack_data(&mut self, data: &[u8], out: &mut Vec<u8>) {
        let mut data = data.to_vec();
        (self.enc.as_mut().expect("auth header first"))(&mut data);
        let mac_key = [self.user_key.as_slice(), &self.pack_id.to_le_bytes()].concat();
        self.pack_id = self.pack_id.wrapping_add(1);
        let start = out.len();
        let len = data.len() as u16 ^ u16::from_le_bytes([self.last_client_hash[14], self.last_client_hash[15]]);
        out.extend_from_slice(&len.to_le_bytes());
        let r = self.rand_len(data.len(), true);
        if data.is_empty() {
            out.extend(random_bytes(r));
        } else if r > 0 {
            let s = chain_start_pos(r, &mut self.rng_client);
            out.extend(random_bytes(s));
            out.extend_from_slice(&data);
            out.extend(random_bytes(r - s));
        } else {
            out.extend_from_slice(&data);
        }
        self.last_client_hash = hmac_md5(&mac_key, &[&out[start..]]);
        out.extend_from_slice(&self.last_client_hash[..2]);
    }
}

impl AuthChainA {
    fn chain_b(key: &[u8], iv: &[u8], param: &str, ids: ([u8; 4], u32), obfs_overhead: usize) -> Self {
        AuthChainA { sizes: Some(SizeLists::new(key)), ..AuthChainA::new(key, iv, param, ids, obfs_overhead) }
    }

    /// Padding for a `len`-byte frame, from the client's or the server's hash chain.
    fn rand_len(&mut self, len: usize, client: bool) -> usize {
        let (hash, rng) = if client { (self.last_client_hash, &mut self.rng_client) } else { (self.last_server_hash, &mut self.rng_server) };
        match &self.sizes {
            Some(sizes) => sizes.rand_len(len, &hash, rng, self.overhead),
            None => chain_rand_len(len, &hash, rng),
        }
    }
}

impl Protocol for AuthChainA {
    fn encode(&mut self, mut data: &[u8], out: &mut Vec<u8>) {
        if !self.sent_header {
            let n = head_size(data);
            self.pack_auth(&data[..n], out);
            data = &data[n..];
            self.sent_header = true;
        }
        for chunk in data.chunks(2800) { self.pack_data(chunk, out); }
    }

    fn decode(&mut self, buf: &mut Vec<u8>, out: &mut Vec<u8>) -> Result<()> {
        while buf.len() > 4 {
            let len = (u16::from_le_bytes([buf[0], buf[1]]) ^ u16::from_le_bytes([self.last_server_hash[14], self.last_server_hash[15]])) as usize;
            let r = self.rand_len(len, false);
            let total = len + r;
            if total >= 4096 { bail!("SSR auth_chain_a: bad server frame (wrong password or protocol?)"); }
            if total + 4 > buf.len() { break; }
            let mac_key = [self.user_key.as_slice(), &self.recv_id.to_le_bytes()].concat();
            let hash = hmac_md5(&mac_key, &[&buf[..total + 2]]);
            if hash[..2] != buf[total + 2..total + 4] { bail!("SSR auth_chain_a: server frame MAC mismatch"); }
            let pos = if len > 0 && r > 0 { 2 + chain_start_pos(r, &mut self.rng_server) } else { 2 };
            let mut data = buf[pos..pos + len].to_vec();
            (self.dec.as_mut().ok_or_else(|| anyhow!("SSR auth_chain_a: server spoke first"))?)(&mut data);
            self.last_server_hash = hash;
            // The server's first frame starts with its TCP MSS.
            out.extend_from_slice(if self.recv_id == 1 { data.get(2..).unwrap_or_default() } else { &data });
            self.recv_id = self.recv_id.wrapping_add(1);
            buf.drain(..total + 4);
        }
        Ok(())
    }
}

// ---------------------------------------------------------------- UDP

/// Per-packet protocol framing for UDP. Obfs never applies to UDP.
enum UdpProtocol {
    Origin,
    /// `addr | payload | uid | HMAC(user key)[..4]`; replies end in HMAC(cipher key)[..4].
    Aes128 { sha1: bool, key: Vec<u8>, user_key: Vec<u8>, user_id: [u8; 4] },
    /// auth_chain_a and _b: RC4 per packet, random padding, a 1-byte MAC.
    Chain { key: Vec<u8>, user_key: Vec<u8>, user_id: [u8; 4] },
}

fn udp_rand_len(hash: &[u8; 16]) -> usize {
    let mut rng = XorShift::default();
    rng.init_from(hash);
    (rng.next() % 127) as usize
}

impl UdpProtocol {
    fn new(protocol: &str, param: &str, key: &[u8]) -> Self {
        match protocol {
            "auth_aes128_md5" | "auth_aes128_sha1" => {
                let sha1 = protocol.ends_with("sha1");
                let (user_id, user_key) = user(param, key, |k| if sha1 { hmac_free_sha1(k) } else { md5(&[k]).to_vec() });
                UdpProtocol::Aes128 { sha1, key: key.to_vec(), user_key, user_id }
            }
            "auth_chain_a" | "auth_chain_b" => {
                let (user_id, user_key) = user(param, key, |k| k.to_vec());
                UdpProtocol::Chain { key: key.to_vec(), user_key, user_id }
            }
            _ => UdpProtocol::Origin,
        }
    }

    fn encode(&self, data: &[u8]) -> Vec<u8> {
        match self {
            UdpProtocol::Origin => data.to_vec(),
            UdpProtocol::Aes128 { sha1, user_key, user_id, .. } => {
                let mut out = [data, user_id].concat();
                let tag = if *sha1 { hmac_sha1(user_key, &[&out]).to_vec() } else { hmac_md5(user_key, &[&out]).to_vec() };
                out.extend_from_slice(&tag[..4]);
                out
            }
            UdpProtocol::Chain { key, user_key, user_id } => {
                let auth = random_bytes(3);
                let hash = hmac_md5(key, &[&auth]);
                let mut out = data.to_vec();
                rc4(&md5(&[format!("{}{}", b64_std(user_key), b64_std(&hash)).as_bytes()]))(&mut out);
                out.extend(random_bytes(udp_rand_len(&hash)));
                out.extend_from_slice(&auth);
                let uid = u32::from_le_bytes(*user_id) ^ u32::from_le_bytes(hash[..4].try_into().unwrap());
                out.extend_from_slice(&uid.to_le_bytes());
                let tag = hmac_md5(user_key, &[&out])[0];
                out.push(tag);
                out
            }
        }
    }

    fn decode(&self, mut packet: Vec<u8>) -> Result<Vec<u8>> {
        match self {
            UdpProtocol::Origin => Ok(packet),
            UdpProtocol::Aes128 { sha1, key, .. } => {
                if packet.len() < 5 { bail!("short packet"); }
                let n = packet.len() - 4;
                let tag = if *sha1 { hmac_sha1(key, &[&packet[..n]]).to_vec() } else { hmac_md5(key, &[&packet[..n]]).to_vec() };
                if tag[..4] != packet[n..] { bail!("MAC mismatch (wrong password or protocol?)"); }
                packet.truncate(n);
                Ok(packet)
            }
            UdpProtocol::Chain { key, user_key, .. } => {
                let len = packet.len();
                if len < 9 { bail!("short packet"); }
                if hmac_md5(user_key, &[&packet[..len - 1]])[0] != packet[len - 1] { bail!("MAC mismatch (wrong password or protocol?)"); }
                let hash = hmac_md5(key, &[&packet[len - 8..len - 1]]);
                let r = udp_rand_len(&hash);
                let end = len.checked_sub(8 + r).ok_or_else(|| anyhow!("bad padding"))?;
                packet.truncate(end);
                rc4(&md5(&[format!("{}{}", b64_std(user_key), b64_std(&hash)).as_bytes()]))(&mut packet);
                Ok(packet)
            }
        }
    }
}

// ---------------------------------------------------------------- obfs

const USER_AGENTS: &[&str] = &[
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.1 Safari/605.1.15",
    "Mozilla/5.0 (X11; Linux x86_64; rv:121.0) Gecko/20100101 Firefox/121.0",
    "Mozilla/5.0 (iPhone; CPU iPhone OS 17_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.1 Mobile/15E148 Safari/604.1",
];

fn pick(list: &str) -> String {
    let items: Vec<&str> = list.split([',', '|']).map(str::trim).filter(|s| !s.is_empty()).collect();
    items.get(rand_below(items.len())).map(|s| s.to_string()).unwrap_or_default()
}

enum Obfs {
    Plain,
    Http { post: bool, host: String, port: u16, param: String, iv_len: usize, sent: bool, response_done: bool },
    /// After the handshake in `tls_handshake`: application data as TLS 1.2 records.
    Tls,
}

impl Obfs {
    fn overhead(name: &str) -> usize { if name == "tls1.2_ticket_auth" { 5 } else { 0 } }

    fn encode(&mut self, data: &[u8]) -> Vec<u8> {
        match self {
            Obfs::Plain => data.to_vec(),
            Obfs::Http { post, host, port, param, iv_len, sent, .. } => {
                if *sent { return data.to_vec(); }
                *sent = true;
                let head_len = *iv_len + 30;
                let n = if data.len().saturating_sub(head_len) > 64 { head_len + rand_below(65) } else { data.len() };
                let (head, rest) = data.split_at(n);
                let (hosts, body) = match param.split_once('#') {
                    Some((h, b)) => (h.to_string(), Some(b.replace("\\n", "\r\n").replace('\n', "\r\n").replace("\r\r\n", "\r\n"))),
                    None => (param.clone(), None),
                };
                let mut name = pick(&hosts);
                if name.is_empty() { name = host.clone(); }
                let mut req = format!("{} /", if *post { "POST" } else { "GET" });
                for b in head { req.push_str(&format!("%{b:02x}")); }
                req.push_str(" HTTP/1.1\r\nHost: ");
                req.push_str(&name);
                if *port != 80 { req.push_str(&format!(":{port}")); }
                req.push_str("\r\n");
                match body {
                    Some(b) => { req.push_str(&b); req.push_str("\r\n\r\n"); }
                    None => {
                        req.push_str(&format!("User-Agent: {}\r\n", USER_AGENTS[rand_below(USER_AGENTS.len())]));
                        req.push_str("Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8\r\nAccept-Language: en-US,en;q=0.8\r\nAccept-Encoding: gzip, deflate\r\n");
                        if *post {
                            let boundary: String = (0..32).map(|_| rand::thread_rng().sample(rand::distributions::Alphanumeric) as char).collect();
                            req.push_str(&format!("Content-Type: multipart/form-data; boundary={boundary}\r\n"));
                        }
                        req.push_str("DNT: 1\r\nConnection: keep-alive\r\n\r\n");
                    }
                }
                let mut out = req.into_bytes();
                out.extend_from_slice(rest);
                out
            }
            Obfs::Tls => {
                let mut out = Vec::with_capacity(data.len() + 16);
                let mut rest = data;
                while rest.len() > 2048 {
                    let n = (rand_below(4096) + 100).min(rest.len());
                    tls_record(&mut out, &rest[..n]);
                    rest = &rest[n..];
                }
                if !rest.is_empty() { tls_record(&mut out, rest); }
                out
            }
        }
    }

    /// Takes what it can from `buf` and returns the payload.
    fn decode(&mut self, buf: &mut Vec<u8>) -> Result<Vec<u8>> {
        match self {
            Obfs::Plain => Ok(std::mem::take(buf)),
            Obfs::Http { response_done, .. } => {
                if *response_done { return Ok(std::mem::take(buf)); }
                match buf.windows(4).position(|w| w == b"\r\n\r\n") {
                    Some(i) => { *response_done = true; let body = buf.split_off(i + 4); buf.clear(); Ok(body) }
                    None if buf.len() > 16 * 1024 => bail!("SSR http obfs: no end of the server's HTTP header"),
                    None => Ok(Vec::new()),
                }
            }
            Obfs::Tls => {
                let mut out = Vec::new();
                while buf.len() >= 5 {
                    if buf[..3] != [0x17, 0x03, 0x03] { bail!("SSR tls1.2_ticket_auth: unexpected record from server"); }
                    let n = u16::from_be_bytes([buf[3], buf[4]]) as usize;
                    if buf.len() < 5 + n { break; }
                    out.extend_from_slice(&buf[5..5 + n]);
                    buf.drain(..5 + n);
                }
                Ok(out)
            }
        }
    }
}

fn tls_record(out: &mut Vec<u8>, data: &[u8]) {
    out.extend_from_slice(&[0x17, 0x03, 0x03]);
    out.extend_from_slice(&(data.len() as u16).to_be_bytes());
    out.extend_from_slice(data);
}

/// SNI for tls1.2_ticket_auth: one of the comma-separated obfs-param hosts (none when the
/// param ends in a digit, as the reference does for bare IPs).
fn tls_host(param: &str, server: &str) -> String {
    let host = if param.is_empty() { server } else { param };
    if host.ends_with(|c: char| c.is_ascii_digit()) { return String::new(); }
    pick(host)
}

/// The fake TLS 1.2 handshake. `client_id` is the 32-byte session ID; MACs are
/// HMAC-SHA1(key ‖ client_id) truncated to 10 bytes.
async fn tls_handshake(stream: &mut BoxStream, key: &[u8], client_id: &[u8; 32], sni: &str) -> Result<Vec<u8>> {
    let mac_key = [key, client_id].concat();
    let mac = |data: &[u8]| hmac_sha1(&mac_key, &[data])[..10].to_vec();
    let mut body = vec![0x03, 0x03];
    let mut random = unix_time().to_be_bytes().to_vec();
    random.extend(random_bytes(18));
    let tag = mac(&random);
    random.extend(tag);
    body.extend(random);
    body.push(32);
    body.extend_from_slice(client_id);
    body.extend(hex::decode("001cc02bc02fcca9cca8cc14cc13c00ac014c009c013009c0035002f000a0100").unwrap());
    let mut ext = hex::decode("ff01000100").unwrap();
    if !sni.is_empty() {
        let n = sni.len() as u16;
        ext.extend_from_slice(&[0, 0]);
        ext.extend_from_slice(&(n + 5).to_be_bytes());
        ext.extend_from_slice(&(n + 3).to_be_bytes());
        ext.push(0);
        ext.extend_from_slice(&n.to_be_bytes());
        ext.extend_from_slice(sni.as_bytes());
    }
    ext.extend(hex::decode("00170000").unwrap());
    let ticket = 16 * (rand_below(17) + 8);
    ext.extend_from_slice(&[0x00, 0x23]);
    ext.extend_from_slice(&(ticket as u16).to_be_bytes());
    ext.extend(random_bytes(ticket));
    ext.extend(hex::decode("000d0016001406010603050105030401040303010303020102030005000501000000000012000075500000000b00020100000a0006000400170018").unwrap());
    body.extend_from_slice(&(ext.len() as u16).to_be_bytes());
    body.extend(ext);
    let mut hello = vec![0x16, 0x03, 0x01];
    hello.extend_from_slice(&((body.len() + 4) as u16).to_be_bytes());
    hello.extend_from_slice(&[0x01, 0x00]);
    hello.extend_from_slice(&(body.len() as u16).to_be_bytes());
    hello.extend(body);
    stream.write_all(&hello).await?;
    stream.flush().await?;

    // ServerHello, ChangeCipherSpec, then a 32-byte "Finished".
    let mut flight = Vec::new();
    let mut seen_ccs = false;
    loop {
        let mut header = [0u8; 5];
        stream.read_exact(&mut header).await.context("SSR tls1.2_ticket_auth: server closed during the handshake")?;
        let n = u16::from_be_bytes([header[3], header[4]]) as usize;
        let mut rec = vec![0u8; n];
        stream.read_exact(&mut rec).await?;
        flight.extend_from_slice(&header);
        flight.extend_from_slice(&rec);
        match header[0] {
            0x14 => seen_ccs = true,
            0x16 if seen_ccs => break,
            0x16 => {}
            _ => bail!("SSR tls1.2_ticket_auth: unexpected record type {} from server", header[0]),
        }
        if flight.len() > 16 * 1024 { bail!("SSR tls1.2_ticket_auth: server handshake too long"); }
    }
    if flight.len() < 76 || flight[33..43] != mac(&flight[11..33])[..] || flight[flight.len() - 10..] != mac(&flight[..flight.len() - 10])[..] {
        bail!("SSR tls1.2_ticket_auth: server handshake doesn't verify (wrong password, cipher or obfs?)");
    }
    let mut fin = hex::decode("140303000101160303002000").unwrap();
    fin.pop();
    fin.extend(random_bytes(22));
    let tag = mac(&fin);
    fin.extend(tag);
    Ok(fin)
}

// ---------------------------------------------------------------- client

pub struct SsrServer {
    config: Config,
    key: Vec<u8>,
    ids: Arc<Mutex<AuthIds>>,
    tls_client_id: [u8; 32],
}

impl SsrServer {
    pub fn new(config: Config) -> Result<Self> {
        let key = crate::proxy::ss::evp_bytes_to_key(config.password.as_bytes(), key_len(&config.method));
        let mut tls_client_id = [0u8; 32];
        rand::thread_rng().fill_bytes(&mut tls_client_id);
        Ok(SsrServer { config, key, ids: Arc::new(Mutex::new(AuthIds::default())), tls_client_id })
    }

    /// Full-cone UDP: each packet is `IV | stream(protocol(SOCKS address | payload))`.
    pub async fn open_udp(&self) -> Result<crate::udp::UdpPipe> {
        use crate::udp::{parse_socks_addr, pipe_pair, Packet};
        let mut network = crate::quic_pipe::take()?.unwrap_or_else(crate::udp::direct_proxy);
        let c = &self.config;
        let server = Target::new(&c.server, c.port);
        let proto = UdpProtocol::new(&c.protocol, &c.protocol_param, &self.key);
        let (method, key) = (c.method.clone(), self.key.clone());
        let (app, mut side) = pipe_pair();
        tokio::spawn(async move {
            let iv_len = iv_len(&method);
            let closed = side.tx.clone();
            let run = async move {
                loop {
                    tokio::select! {
                        p = side.rx.recv() => match p {
                            Some(p) => {
                                let mut plain = Vec::with_capacity(p.data.len() + 64);
                                if p.addr.write_socks_addr(&mut plain).is_err() { continue }
                                plain.extend_from_slice(&p.data);
                                let mut body = proto.encode(&plain);
                                let iv = random_bytes(iv_len);
                                stream_cipher(&method, &key, &iv, true)(&mut body);
                                if network.tx.send(Packet { addr: server.clone(), data: [iv, body].concat() }).await.is_err() { break; }
                            }
                            None => break,
                        },
                        r = network.rx.recv() => match r {
                            Some(packet) if packet.data.len() > iv_len => {
                                let mut body = packet.data[iv_len..].to_vec();
                                stream_cipher(&method, &key, &packet.data[..iv_len], false)(&mut body);
                                match proto.decode(body) {
                                    Ok(plain) => {
                                        let Some((addr, off)) = parse_socks_addr(&plain) else { continue };
                                        if side.tx.send(Packet { addr, data: plain[off..].to_vec() }).await.is_err() { break }
                                    }
                                    Err(e) => debug!("SSR UDP: {e:#}"),
                                }
                            }
                            Some(_) => {}
                            None => break,
                        },
                    }
                }
            };
            // The owner must cancel awaits inside either selected branch too.
            tokio::select! { biased; _ = closed.closed() => {}, _ = run => {} }
        });
        Ok(app)
    }

    /// Returns a plaintext stream to `target`; two background tasks run the layers.
    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        let c = &self.config;
        let mut tcp = crate::transport::dial_stream(&c.server, c.port).await?;
        let iv_len = iv_len(&c.method);
        let iv = random_bytes(iv_len);
        let obfs_overhead = Obfs::overhead(&c.obfs);
        let ids = self.ids.lock().next();
        let mut protocol: Box<dyn Protocol> = match c.protocol.as_str() {
            "auth_aes128_md5" => Box::new(AuthAes128::new(false, &self.key, &iv, &c.protocol_param, ids, obfs_overhead)),
            "auth_aes128_sha1" => Box::new(AuthAes128::new(true, &self.key, &iv, &c.protocol_param, ids, obfs_overhead)),
            "auth_chain_a" => Box::new(AuthChainA::new(&self.key, &iv, &c.protocol_param, ids, obfs_overhead)),
            "auth_chain_b" => Box::new(AuthChainA::chain_b(&self.key, &iv, &c.protocol_param, ids, obfs_overhead)),
            _ => Box::new(Origin),
        };
        let mut obfs = match c.obfs.as_str() {
            "http_simple" | "http_post" => Obfs::Http {
                post: c.obfs == "http_post", host: c.server.clone(), port: c.port, param: c.obfs_param.clone(),
                iv_len, sent: false, response_done: false,
            },
            "tls1.2_ticket_auth" => {
                let finish = tls_handshake(&mut tcp, &self.key, &self.tls_client_id, &tls_host(&c.obfs_param, &c.server)).await?;
                tcp.write_all(&finish).await?;
                Obfs::Tls
            }
            _ => Obfs::Plain,
        };
        let mut encrypt = stream_cipher(&c.method, &self.key, &iv, true);

        // First write: IV, then the protocol's auth header around the SOCKS address.
        let mut addr = Vec::new();
        target.write_socks_addr(&mut addr)?;
        let mut first = Vec::new();
        protocol.encode(&addr, &mut first);
        encrypt(&mut first);
        let first = [iv.as_slice(), &first].concat();
        tcp.write_all(&obfs.encode(&first)).await?;
        tcp.flush().await?;
        debug!("SSR {}:{} {}/{}/{} connected", c.server, c.port, c.method, c.protocol, c.obfs);

        let protocol = Arc::new(Mutex::new(protocol));
        let obfs = Arc::new(Mutex::new(obfs));
        let (mut rd, mut wr) = tokio::io::split(tcp);
        let (app, inner) = tokio::io::duplex(64 * 1024);
        let (mut ird, mut iwr) = tokio::io::split(inner);
        let mut tasks = tokio::task::JoinSet::new();
        {
            let (protocol, obfs) = (protocol.clone(), obfs.clone());
            tasks.spawn(async move {
                let mut buf = vec![0u8; 16 * 1024];
                loop {
                    let n = match ird.read(&mut buf).await { Ok(0) | Err(_) => break, Ok(n) => n };
                    let mut out = Vec::with_capacity(n + 64);
                    protocol.lock().encode(&buf[..n], &mut out);
                    encrypt(&mut out);
                    let wire = obfs.lock().encode(&out);
                    if wr.write_all(&wire).await.is_err() { return; }
                }
                let _ = wr.shutdown().await;
            });
        }
        let (method, key) = (c.method.clone(), self.key.clone());
        tasks.spawn(async move {
            if let Err(e) = downstream(&mut rd, &mut iwr, &method, &key, iv_len, protocol, obfs).await {
                debug!("SSR downstream closed: {e:#}");
            }
            let _ = iwr.shutdown().await;
        });
        Ok(crate::util::keep_stream(Box::new(app), tasks))
    }
}

async fn downstream<R: AsyncRead + Unpin, W: tokio::io::AsyncWrite + Unpin>(
    rd: &mut R, out: &mut W, method: &str, key: &[u8], iv_len: usize,
    protocol: Arc<Mutex<Box<dyn Protocol>>>, obfs: Arc<Mutex<Obfs>>,
) -> Result<()> {
    let mut raw = Vec::new();
    let mut server_iv = Vec::new();
    let mut decrypt: Option<Xform> = None;
    let mut framed = Vec::new();
    let mut buf = vec![0u8; 16 * 1024];
    loop {
        let n = rd.read(&mut buf).await?;
        if n == 0 { return Ok(()); }
        raw.extend_from_slice(&buf[..n]);
        let mut payload = obfs.lock().decode(&mut raw)?;
        if decrypt.is_none() {
            let need = iv_len - server_iv.len();
            let take = need.min(payload.len());
            server_iv.extend(payload.drain(..take));
            if server_iv.len() < iv_len { continue; }
            decrypt = Some(stream_cipher(method, key, &server_iv, false));
        }
        (decrypt.as_mut().unwrap())(&mut payload);
        framed.extend(payload);
        let mut plain = Vec::new();
        protocol.lock().decode(&mut framed, &mut plain)?;
        if !plain.is_empty() { out.write_all(&plain).await?; }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn owner_close_cancels_blocked_udp_send() {
        for protocol in PROTOCOLS {
            let config = Config::new("127.0.0.1".into(), 12345, "aes-256-cfb", "pw", protocol, "7:userkey", "plain", "").unwrap();
            let client = SsrServer::new(config).unwrap();
            crate::udp::assert_owner_close_cancels_blocked_udp_send(|network| async {
                crate::quic_pipe::through(network, client.open_udp()).await.unwrap()
            }).await;
        }
    }

    #[tokio::test]
    async fn dropping_the_app_stream_releases_a_silent_peer_for_every_protocol() {
        for protocol in PROTOCOLS {
            let config = Config::new("must-not-dial.invalid".into(), 443, "aes-128-cfb", "secret", protocol, "", "plain", "").unwrap();
            let node = SsrServer::new(config).unwrap();
            let (raw, _peer) = tokio::io::duplex(65536);
            let (closed, released) = tokio::sync::oneshot::channel::<()>();
            let raw = crate::util::keep_stream(Box::new(raw), closed);
            let stream = crate::transport::through(raw, node.connect(&Target::new("example.test", 443))).await.unwrap();
            drop(stream);
            tokio::time::timeout(std::time::Duration::from_secs(1), released).await
                .expect("dropping an SSR stream must release both halves of a silent peer").unwrap_err();
        }
    }

    #[test]
    fn names_and_links() {
        let c = Config::new("h".into(), 1, "AES-256-CFB", "pw", "auth_aes128_md5", "", "http_simple_compatible", "a.com").unwrap();
        assert_eq!((c.method.as_str(), c.obfs.as_str()), ("aes-256-cfb", "http_simple"));
        assert!(Config::new("h".into(), 1, "aes-256-gcm", "pw", "origin", "", "plain", "").is_err());
        assert!(Config::new("h".into(), 1, "aes-256-cfb", "pw", "auth_chain_c", "", "plain", "").is_err());
        assert!(Config::new("h".into(), 1, "aes-256-cfb", "pw", "origin", "", "random_head", "").is_err());

        // server:port:protocol:method:obfs:base64(password)/?obfsparam=..&protoparam=..&remarks=..
        let enc = |s: &str| base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(s);
        let inner = format!("1.2.3.4:8388:auth_chain_a:chacha20-ietf:tls1.2_ticket_auth:{}/?obfsparam={}&protoparam={}&remarks={}", enc("p@ss"), enc("cloudflare.com"), enc("12:key"), enc("香港 01"));
        let (name, c) = parse_link(&format!("ssr://{}", enc(&inner))).unwrap();
        assert_eq!(name.as_deref(), Some("香港 01"));
        assert_eq!(c, Config::new("1.2.3.4".into(), 8388, "chacha20-ietf", "p@ss", "auth_chain_a", "12:key", "tls1.2_ticket_auth", "cloudflare.com").unwrap());
        let inner = format!("2001:db8::1:443:origin:aes-128-ctr:plain:{}", enc("x"));
        let (_, c) = parse_link(&format!("ssr://{}", enc(&inner))).unwrap();
        assert_eq!((c.server.as_str(), c.port), ("2001:db8::1", 443));
    }

    #[test]
    fn stream_ciphers_round_trip_in_pieces() {
        for m in METHODS {
            let key = crate::proxy::ss::evp_bytes_to_key(b"pw", key_len(m));
            let iv = random_bytes(iv_len(m));
            let msg: Vec<u8> = (0..5000u32).map(|i| i as u8).collect();
            let mut data = msg.clone();
            let (mut e, mut d) = (stream_cipher(m, &key, &iv, true), stream_cipher(m, &key, &iv, false));
            e(&mut data[..7]); e(&mut data[7..3001]); e(&mut data[3001..]);
            if *m != "none" { assert_ne!(data, msg, "{m}"); }
            d(&mut data[..2000]); d(&mut data[2000..]);
            assert_eq!(data, msg, "{m}");
        }
        // AES-128-CFB matches the NIST SP 800-38A F.3.13 vector.
        let key = hex::decode("2b7e151628aed2a6abf7158809cf4f3c").unwrap();
        let iv = hex::decode("000102030405060708090a0b0c0d0e0f").unwrap();
        let mut b = hex::decode("6bc1bee22e409f96e93d7e117393172a").unwrap();
        stream_cipher("aes-128-cfb", &key, &iv, true)(&mut b);
        assert_eq!(hex::encode(b), "3b3fd92eb72dad20333449f8e83cfb4a");
    }

    #[test]
    fn xorshift_matches_the_reference_sequence() {
        let mut r = XorShift { s: [1, 2] };
        // x=1,y=2: s0=2; x^=x<<23 → 0x800001; x^=y^(x>>17)^(y>>26) → 0x800001^2^0x40^0 = 0x800043
        assert_eq!(r.next(), 0x800043 + 2);
        assert_eq!(r.s, [2, 0x800043]);
    }

    /// The server side of auth_aes128 frames, written from the protocol description, to
    /// check the client's encoder and decoder against each other.
    #[test]
    fn auth_aes128_frames() {
        for sha1 in [false, true] {
            let key = crate::proxy::ss::evp_bytes_to_key(b"pw", 16);
            let iv = random_bytes(16);
            let mut client = AuthAes128::new(sha1, &key, &iv, "", ([1, 2, 3, 4], 7), 0);
            let mut out = Vec::new();
            let addr = [3u8, 11, b'e', b'x', b'a', b'm', b'p', b'l', b'e', b'.', b'c', b'o', b'm', 1, 187];
            client.encode(&[&addr[..], b"GET / HTTP/1.1\r\n\r\n"].concat(), &mut out);
            // Auth packet: header MAC, AES block and trailing MAC check out.
            let mac_key = [iv.as_slice(), &key].concat();
            assert_eq!(&out[1..7], &client.mac(&mac_key, &[&out[..1]])[..6]);
            let plain_key = md5(&[format!("{}{}", b64_std(&key), client.salt).as_bytes()]);
            let mut block = aes::cipher::generic_array::GenericArray::clone_from_slice(&out[11..27]);
            aes::cipher::BlockDecrypt::decrypt_block(&aes::Aes128::new((&plain_key).into()), &mut block);
            assert_eq!(&block[4..8], &[1, 2, 3, 4]);
            assert_eq!(u32::from_le_bytes(block[8..12].try_into().unwrap()), 7);
            let total = u16::from_le_bytes([block[12], block[13]]) as usize;
            assert_eq!(&out[total - 4..total], &client.mac(&key, &[&out[..total - 4]])[..4]);

            // A server reply in the data framing decodes; a corrupted one is refused.
            let mut server = AuthAes128::new(sha1, &key, &iv, "", ([0; 4], 0), 0);
            server.user_key = client.user_key.clone();
            let mut reply = Vec::new();
            server.pack_data(b"HTTP/1.1 200 OK\r\n\r\n", 20, &mut reply);
            server.pack_data(&[9u8; 3000], 3000, &mut reply);
            let mut plain = Vec::new();
            let mut partial = reply[..10].to_vec();
            client.decode(&mut partial, &mut plain).unwrap();
            assert!(plain.is_empty());
            partial.extend_from_slice(&reply[10..]);
            client.decode(&mut partial, &mut plain).unwrap();
            assert_eq!(plain, [&b"HTTP/1.1 200 OK\r\n\r\n"[..], &[9u8; 3000]].concat());
            let mut bad = reply.clone();
            bad[3] ^= 1;
            let mut fresh = AuthAes128::new(sha1, &key, &iv, "", ([0; 4], 0), 0);
            fresh.user_key = client.user_key.clone();
            assert!(fresh.decode(&mut bad, &mut Vec::new()).is_err());
        }
    }

    /// auth_chain_a: a server mirror built from the client's state decodes the client's
    /// frames, and the client decodes the mirror's (including the leading MSS).
    #[test]
    fn auth_chain_a_frames() {
        let key = crate::proxy::ss::evp_bytes_to_key(b"pw", 32);
        let iv = random_bytes(12);
        let mut client = AuthChainA::new(&key, &iv, "5:userkey", ([1, 2, 3, 4], 9), 0);
        assert_eq!(client.user_key, b"userkey");
        assert_eq!(client.user_id, 5u32.to_le_bytes());
        let mut out = Vec::new();
        client.encode(&[1, 1, 2, 3, 4, 0, 80], &mut out);
        client.encode(&[7u8; 4000], &mut out);
        // Header: random, client hash, uid, AES block, server hash.
        assert_eq!(&out[4..12], &hmac_md5(&[iv.as_slice(), &key].concat(), &[&out[..4]])[..8]);
        let lch = hmac_md5(&[iv.as_slice(), &key].concat(), &[&out[..4]]);
        let uid = u32::from_le_bytes(out[12..16].try_into().unwrap()) ^ u32::from_le_bytes(lch[8..12].try_into().unwrap());
        assert_eq!(uid, 5);

        // Mirror: decode the client's frames the way a server does.
        let rc4_key = md5(&[format!("{}{}", b64_std(b"userkey"), b64_std(&lch)).as_bytes()]);
        let mut dec = rc4(&rc4_key);
        let (mut last, mut rng, mut id, mut pos, mut got) = (lch, XorShift::default(), 1u32, 36usize, Vec::new());
        while pos < out.len() {
            let len = (u16::from_le_bytes([out[pos], out[pos + 1]]) ^ u16::from_le_bytes([last[14], last[15]])) as usize;
            let r = chain_rand_len(len, &last, &mut rng);
            let start = if len > 0 && r > 0 { 2 + chain_start_pos(r, &mut rng) } else { 2 };
            let hash = hmac_md5(&[&b"userkey"[..], &id.to_le_bytes()].concat(), &[&out[pos..pos + 2 + len + r]]);
            assert_eq!(&hash[..2], &out[pos + 2 + len + r..pos + 4 + len + r]);
            let mut data = out[pos + start..pos + start + len].to_vec();
            dec(&mut data);
            got.extend(data);
            last = hash; id += 1; pos += 4 + len + r;
        }
        assert_eq!(got, [&[1u8, 1, 2, 3, 4, 0, 80][..], &[7u8; 4000]].concat());

        // Server → client: the mirror encodes with the server hash chain.
        let mut enc = rc4(&rc4_key);
        let (mut last, mut rng) = (client.last_server_hash, XorShift::default());
        let mut reply = Vec::new();
        for (i, chunk) in [&[0x05u8, 0xb4, b'h', b'i'][..], b" there"].iter().enumerate() {
            let mut data = chunk.to_vec();
            enc(&mut data);
            let start = reply.len();
            reply.extend_from_slice(&((data.len() as u16) ^ u16::from_le_bytes([last[14], last[15]])).to_le_bytes());
            let r = chain_rand_len(data.len(), &last, &mut rng);
            let s = chain_start_pos(r, &mut rng);
            reply.extend(random_bytes(s)); reply.extend(&data); reply.extend(random_bytes(r - s));
            last = hmac_md5(&[&b"userkey"[..], &(i as u32 + 1).to_le_bytes()].concat(), &[&reply[start..]]);
            reply.extend_from_slice(&last[..2]);
        }
        let mut plain = Vec::new();
        client.decode(&mut reply, &mut plain).unwrap();
        assert_eq!(plain, b"hi there");
    }

    #[test]
    fn http_obfs_request_and_response() {
        let mut o = Obfs::Http { post: false, host: "1.2.3.4".into(), port: 8080, param: "a.com,b.com".into(), iv_len: 16, sent: false, response_done: false };
        let first: Vec<u8> = (0..200u8).collect();
        let wire = o.encode(&first);
        let text = String::from_utf8_lossy(&wire);
        assert!(text.starts_with("GET /%00%01%02"), "{text}");
        assert!(text.contains("\r\nHost: a.com:8080\r\n") || text.contains("\r\nHost: b.com:8080\r\n"));
        let head_end = wire.windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4;
        let encoded = text[5..text.find(" HTTP/1.1").unwrap()].len() / 3;
        assert!((46..=110).contains(&encoded), "{encoded}");
        assert_eq!(&wire[head_end..], &first[encoded..]);
        assert_eq!(o.encode(b"next"), b"next");
        let mut buf = b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n".to_vec();
        assert!(o.decode(&mut buf).unwrap().is_empty());
        buf.extend_from_slice(b"\r\nbody");
        assert_eq!(o.decode(&mut buf).unwrap(), b"body");
        buf.extend_from_slice(b"more");
        assert_eq!(o.decode(&mut buf).unwrap(), b"more");

        let mut o = Obfs::Http { post: true, host: "h".into(), port: 80, param: "x.com#User-Agent: test\\nX-A: 1".into(), iv_len: 0, sent: false, response_done: false };
        let text = String::from_utf8(o.encode(b"abc")).unwrap();
        assert_eq!(text, "POST /%61%62%63 HTTP/1.1\r\nHost: x.com\r\nUser-Agent: test\r\nX-A: 1\r\n\r\n");
    }

    #[test]
    fn tls_obfs_records() {
        let mut o = Obfs::Tls;
        let data = random_bytes(10_000);
        let mut wire = o.encode(&data);
        assert!(wire.len() > data.len());
        assert_eq!(o.decode(&mut wire).unwrap(), data);
        assert_eq!(tls_host("a.com,b.com", "1.2.3.4").len(), 5);
        assert_eq!(tls_host("", "1.2.3.4"), "");
    }

    /// End to end over an in-memory server that mirrors the TLS obfs and origin protocol.
    #[tokio::test]
    async fn tls_obfs_handshake_against_a_mirror() {
        let (raw, mut s) = tokio::io::duplex(65536);
        let config = Config::new("must-not-dial.invalid".into(), 443, "aes-256-cfb", "pw", "origin", "", "tls1.2_ticket_auth", "cdn.example").unwrap();
        let server = SsrServer::new(config).unwrap();
        let key = server.key.clone();
        let client_id = server.tls_client_id;
        let mirror = tokio::spawn(async move {
            let mac_key = [key.as_slice(), &client_id].concat();
            let mac = |d: &[u8]| hmac_sha1(&mac_key, &[d])[..10].to_vec();
            let mut header = [0u8; 5];
            s.read_exact(&mut header).await.unwrap();
            let mut hello = vec![0u8; u16::from_be_bytes([header[3], header[4]]) as usize];
            s.read_exact(&mut hello).await.unwrap();
            // Client random: time + 18 random + MAC; session ID is the client ID.
            assert_eq!(&hello[28..38], &mac(&hello[6..28])[..]);
            assert_eq!(&hello[39..71], &client_id);
            assert!(hello.windows(11).any(|w| w == b"cdn.example"));
            let mut sh = vec![0x03, 0x03];
            let mut random = random_bytes(22);
            let tag = mac(&random);
            random.extend(tag);
            sh.extend(random); sh.push(32); sh.extend_from_slice(&client_id); sh.extend(hex::decode("c02f000005ff01000100").unwrap());
            let mut flight = vec![0x16, 0x03, 0x03];
            flight.extend_from_slice(&((sh.len() + 4) as u16).to_be_bytes());
            flight.extend_from_slice(&[0x02, 0x00]); flight.extend_from_slice(&(sh.len() as u16).to_be_bytes()); flight.extend(sh);
            flight.extend(hex::decode("14030300010116030300200000").unwrap()[..11].to_vec());
            flight.extend(random_bytes(22));
            let tag = mac(&flight);
            flight.extend(tag);
            s.write_all(&flight).await.unwrap();
            // Client finish: CCS + 32-byte Finished with a MAC over everything before it.
            let mut fin = [0u8; 43];
            s.read_exact(&mut fin).await.unwrap();
            assert_eq!(&fin[33..], &mac(&fin[..33])[..]);
            // Then records: IV + AES-256-CFB(SOCKS address + data).
            let mut obfs = Obfs::Tls;
            let mut raw = Vec::new();
            let mut plain = Vec::new();
            let mut dec: Option<Xform> = None;
            let mut buf = [0u8; 4096];
            while plain.len() < 7 + 5 {
                let n = s.read(&mut buf).await.unwrap();
                raw.extend_from_slice(&buf[..n]);
                let mut p = obfs.decode(&mut raw).unwrap();
                if dec.is_none() { let iv: Vec<u8> = p.drain(..16).collect(); dec = Some(stream_cipher("aes-256-cfb", &key, &iv, false)); }
                dec.as_mut().unwrap()(&mut p);
                plain.extend(p);
            }
            assert_eq!(&plain[..7], &[1, 10, 0, 0, 1, 0, 80]);
            assert_eq!(&plain[7..], b"hello");
            let iv = random_bytes(16);
            let mut reply = b"world".to_vec();
            stream_cipher("aes-256-cfb", &key, &iv, true)(&mut reply);
            s.write_all(&obfs.encode(&[iv, reply].concat())).await.unwrap();
        });
        let mut stream = crate::transport::through(Box::new(raw), server.connect(&Target::new("10.0.0.1", 80))).await.unwrap();
        stream.write_all(b"hello").await.unwrap();
        let mut got = [0u8; 5];
        stream.read_exact(&mut got).await.unwrap();
        assert_eq!(&got, b"world");
        mirror.await.unwrap();
    }
}

#[cfg(test)]
mod config_tests {
    use crate::config::{parse_proxy, ProxyDef};

    #[test]
    fn line_yaml_and_subscription_forms() {
        let (name, def) = parse_proxy("HK = ssr, hk.example, 8388, encrypt-method=aes-256-cfb, password=pw, protocol=auth_aes128_md5, protocol-param=\"12:key\", obfs=http_simple, obfs-param=a.com|b.com").unwrap();
        let ProxyDef::Ssr(c) = &def else { panic!("{def:?}") };
        assert_eq!((c.protocol_param.as_str(), c.obfs_param.as_str()), ("12:key", "a.com|b.com"));
        let (_, again) = parse_proxy(&def.to_line(&name)).unwrap();
        assert_eq!(again.endpoint().port, 8388);
        let ProxyDef::Ssr(c2) = again else { panic!() };
        assert_eq!(&c2, c);
        assert!(parse_proxy("A = ssr, h, 1, encrypt-method=aes-256-cfb, password=pw, ws=true").is_err());
        assert!(format!("{:#}", parse_proxy("A = ssr, h, 1, encrypt-method=salsa20, password=pw").unwrap_err()).contains("not supported"));

        let (nodes, errors) = crate::yaml_nodes::parse("proxies:\n  - {name: R, type: ssr, server: r.example, port: 443, cipher: chacha20-ietf, password: pw, protocol: auth_chain_a, obfs: tls1.2_ticket_auth, obfs-param: cdn.example}\n").unwrap();
        assert!(errors.is_empty(), "{errors:?}");
        assert!(matches!(&nodes[0].1, ProxyDef::Ssr(c) if c.protocol == "auth_chain_a" && c.obfs_param == "cdn.example"));

        let enc = |s: &str| base64::Engine::encode(&base64::engine::general_purpose::URL_SAFE_NO_PAD, s);
        let link = format!("ssr://{}", enc(&format!("r.example:443:origin:aes-128-cfb:plain:{}/?remarks={}", enc("pw"), enc("日本"))));
        let (nodes, errors) = crate::subscription::parse(&format!("{link}\n"));
        assert!(errors.is_empty(), "{errors:?}");
        assert_eq!(nodes[0].0, "日本");
        assert!(matches!(&nodes[0].1, ProxyDef::Ssr(_)));
    }
}

#[cfg(test)]
mod chain_b_and_udp_tests {
    use super::*;

    #[test]
    fn chain_b_size_lists_and_padding() {
        let key = crate::proxy::ss::evp_bytes_to_key(b"pw", 32);
        let a = SizeLists::new(&key);
        let b = SizeLists::new(&key);
        assert_eq!((a.first.clone(), a.second.clone()), (b.first.clone(), b.second.clone()), "fixed by the key");
        assert!((4..=11).contains(&a.first.len()) && (8..=23).contains(&a.second.len()));
        assert!(a.first.windows(2).all(|w| w[0] <= w[1]) && a.first.iter().all(|&x| x < 1440));
        let mut rng = XorShift::default();
        for len in [0usize, 10, 300, 900, 1400, 1439, 1440, 5000] {
            let r = a.rand_len(len, &[3u8; 16], &mut rng, 4);
            if len >= 1440 { assert_eq!(r, 0); }
            // When a list entry was chosen, the padded frame lands exactly on it.
            if a.first.contains(&(len + r + 4)) || a.second.contains(&(len + r + 4)) || r < 1021 { continue; }
            panic!("padding {r} for {len}");
        }
    }

    /// A server mirror decodes auth_chain_b frames with the same size lists, and the client
    /// decodes the mirror's.
    #[test]
    fn chain_b_frames() {
        let key = crate::proxy::ss::evp_bytes_to_key(b"pw", 32);
        let iv = random_bytes(12);
        let mut client = AuthChainA::chain_b(&key, &iv, "", ([1, 2, 3, 4], 9), 0);
        let sizes = client.sizes.clone().unwrap();
        let mut out = Vec::new();
        client.encode(&[1, 1, 2, 3, 4, 0, 80], &mut out);
        client.encode(&[7u8; 3000], &mut out);
        let lch = hmac_md5(&[iv.as_slice(), &key].concat(), &[&out[..4]]);
        let mut dec = rc4(&md5(&[format!("{}{}", b64_std(&key), b64_std(&lch)).as_bytes()]));
        let (mut last, mut rng, mut id, mut pos, mut got) = (lch, XorShift::default(), 1u32, 36usize, Vec::new());
        while pos < out.len() {
            let len = (u16::from_le_bytes([out[pos], out[pos + 1]]) ^ u16::from_le_bytes([last[14], last[15]])) as usize;
            let r = sizes.rand_len(len, &last, &mut rng, 4);
            let start = if len > 0 && r > 0 { 2 + chain_start_pos(r, &mut rng) } else { 2 };
            let hash = hmac_md5(&[key.as_slice(), &id.to_le_bytes()].concat(), &[&out[pos..pos + 2 + len + r]]);
            assert_eq!(&hash[..2], &out[pos + 2 + len + r..pos + 4 + len + r]);
            let mut data = out[pos + start..pos + start + len].to_vec();
            dec(&mut data);
            got.extend(data);
            last = hash; id += 1; pos += 4 + len + r;
        }
        assert_eq!(got, [&[1u8, 1, 2, 3, 4, 0, 80][..], &[7u8; 3000]].concat());
        // The AES header block uses the auth_chain_b salt.
        let mut block = aes::cipher::generic_array::GenericArray::clone_from_slice(&out[16..32]);
        let plain_key = md5(&[format!("{}auth_chain_b", b64_std(&key)).as_bytes()]);
        aes::cipher::BlockDecrypt::decrypt_block(&aes::Aes128::new((&plain_key).into()), &mut block);
        assert_eq!(&block[4..8], &[1, 2, 3, 4]);
    }

    /// Server-side views of each protocol's UDP packets, from the protocol description.
    #[test]
    fn udp_packets_both_ways() {
        let key = crate::proxy::ss::evp_bytes_to_key(b"pw", 32);
        let data = b"\x01\x7f\x00\x00\x01\x00\x35hello".to_vec();
        for name in ["origin", "auth_aes128_md5", "auth_aes128_sha1", "auth_chain_a", "auth_chain_b"] {
            let p = UdpProtocol::new(name, "7:userkey", &key);
            let pkt = p.encode(&data);
            let reply = match &p {
                UdpProtocol::Origin => { assert_eq!(pkt, data); data.clone() }
                UdpProtocol::Aes128 { sha1, key, user_key, .. } => {
                    let n = pkt.len() - 4;
                    let mac = |k: &[u8], d: &[u8]| if *sha1 { hmac_sha1(k, &[d]).to_vec() } else { hmac_md5(k, &[d]).to_vec() };
                    assert_eq!(&pkt[n..], &mac(user_key, &pkt[..n])[..4]);
                    assert_eq!(&pkt[n - 4..n], &7u32.to_le_bytes());
                    assert_eq!(&pkt[..n - 4], &data[..]);
                    [data.clone(), mac(key, &data)[..4].to_vec()].concat()
                }
                UdpProtocol::Chain { key, user_key, .. } => {
                    assert_eq!(user_key, b"userkey");
                    let len = pkt.len();
                    assert_eq!(pkt[len - 1], hmac_md5(user_key, &[&pkt[..len - 1]])[0]);
                    let hash = hmac_md5(key, &[&pkt[len - 8..len - 5]]);
                    let uid = u32::from_le_bytes(pkt[len - 5..len - 1].try_into().unwrap()) ^ u32::from_le_bytes(hash[..4].try_into().unwrap());
                    assert_eq!(uid, 7);
                    let mut body = pkt[..len - 8 - udp_rand_len(&hash)].to_vec();
                    rc4(&md5(&[format!("{}{}", b64_std(user_key), b64_std(&hash)).as_bytes()]))(&mut body);
                    assert_eq!(body, data);
                    // The server's reply: RC4 data, padding, 7 random bytes, 1-byte MAC.
                    let auth = random_bytes(7);
                    let hash = hmac_md5(key, &[&auth]);
                    let mut out = data.clone();
                    rc4(&md5(&[format!("{}{}", b64_std(user_key), b64_std(&hash)).as_bytes()]))(&mut out);
                    out.extend(random_bytes(udp_rand_len(&hash)));
                    out.extend(auth);
                    let tag = hmac_md5(user_key, &[&out])[0];
                    out.push(tag);
                    out
                }
            };
            assert_eq!(p.decode(reply.clone()).unwrap(), data, "{name}");
            if !matches!(p, UdpProtocol::Origin) {
                let mut bad = reply;
                *bad.last_mut().unwrap() ^= 1;
                assert!(p.decode(bad).is_err(), "{name}");
            }
        }
    }

    /// End to end over an in-memory mirror: aes-256-cfb + auth_chain_b UDP through `open_udp`.
    #[tokio::test]
    async fn udp_round_trip_against_a_mirror() {
        let (network, mut sock) = crate::udp::pipe_pair();
        let config = Config::new("must-not-dial.invalid".into(), 443, "aes-256-cfb", "pw", "auth_chain_b", "", "tls1.2_ticket_auth", "").unwrap();
        let server = SsrServer::new(config).unwrap();
        let key = server.key.clone();
        let mirror = tokio::spawn(async move {
            let packet = sock.rx.recv().await.unwrap();
            let buf = packet.data;
            let mut body = buf[16..].to_vec();
            stream_cipher("aes-256-cfb", &key, &buf[..16], false)(&mut body);
            let len = body.len();
            let hash = hmac_md5(&key, &[&body[len - 8..len - 5]]);
            let mut data = body[..len - 8 - udp_rand_len(&hash)].to_vec();
            rc4(&md5(&[format!("{}{}", b64_std(&key), b64_std(&hash)).as_bytes()]))(&mut data);
            assert_eq!(&data[..7], &[1, 10, 0, 0, 9, 0, 53]);
            assert_eq!(&data[7..], b"query");
            let auth = random_bytes(7);
            let hash = hmac_md5(&key, &[&auth]);
            let mut out = [&data[..7], b"answer"].concat();
            rc4(&md5(&[format!("{}{}", b64_std(&key), b64_std(&hash)).as_bytes()]))(&mut out);
            out.extend(random_bytes(udp_rand_len(&hash)));
            out.extend(auth);
            let tag = hmac_md5(&key, &[&out])[0];
            out.push(tag);
            let iv = random_bytes(16);
            stream_cipher("aes-256-cfb", &key, &iv, true)(&mut out);
            sock.tx.send(crate::udp::Packet { addr: packet.addr, data: [iv, out].concat() }).await.unwrap();
        });
        let mut pipe = crate::quic_pipe::through(network, server.open_udp()).await.unwrap();
        pipe.tx.send(crate::udp::Packet { addr: Target::new("10.0.0.9", 53), data: b"query".to_vec() }).await.unwrap();
        let reply = tokio::time::timeout(std::time::Duration::from_secs(3), pipe.rx.recv()).await.unwrap().unwrap();
        assert_eq!((reply.addr.to_string(), reply.data), ("10.0.0.9:53".into(), b"answer".to_vec()));
        mirror.await.unwrap();
    }
}
