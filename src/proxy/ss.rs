//! Shadowsocks client: AEAD (SIP004: aes-128-gcm, aes-256-gcm, chacha20-ietf-poly1305),
//! Shadowsocks 2022 (`crate::proxy::ss2022`) and the legacy stream ciphers (aes-*-cfb/ctr,
//! chacha20, chacha20-ietf, rc4-md5), optionally behind simple-obfs, v2ray-plugin or
//! ShadowTLS (UDP stays plain, as with the real plugins).

use aes_gcm::aead::{generic_array::GenericArray, Aead, KeyInit};
use aes_gcm::{Aes128Gcm, Aes256Gcm};
use anyhow::{anyhow, bail, Result};
use chacha20poly1305::ChaCha20Poly1305;
use hkdf::Hkdf;
use log::debug;
use md5::{Digest, Md5};
use rand::RngCore;
use sha1::Sha1;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

use crate::proxy::obfs::SsPlugin;
use crate::transport::{Layer, Transport, WsOpts};
use crate::udp::{parse_socks_addr, pipe_pair, Packet, UdpPipe};
use crate::util::{BoxStream, Target};

const TAG: usize = 16;
const MAX_CHUNK: usize = 0x3FFF;

#[derive(Clone, Copy, Debug)]
pub enum Method {
    Aes128Gcm,
    Aes256Gcm,
    Chacha20Poly1305,
}

impl Method {
    pub fn parse(s: &str) -> Result<Self> {
        Ok(match s.to_ascii_lowercase().as_str() {
            "aes-128-gcm" => Method::Aes128Gcm,
            "aes-256-gcm" => Method::Aes256Gcm,
            "chacha20-ietf-poly1305" | "chacha20-poly1305" => Method::Chacha20Poly1305,
            _ => bail!("unsupported encrypt-method {s:?} (supported: aes-128-gcm, aes-256-gcm, chacha20-ietf-poly1305)"),
        })
    }

    fn key_len(self) -> usize {
        match self {
            Method::Aes128Gcm => 16,
            _ => 32,
        }
    }
}

/// OpenSSL EVP_BytesToKey with MD5, as used by Shadowsocks to derive the master key.
pub fn evp_bytes_to_key(password: &[u8], len: usize) -> Vec<u8> {
    let mut key = Vec::with_capacity(len + 16);
    let mut prev: Vec<u8> = Vec::new();
    while key.len() < len {
        let mut h = Md5::new();
        h.update(&prev);
        h.update(password);
        prev = h.finalize().to_vec();
        key.extend_from_slice(&prev);
    }
    key.truncate(len);
    key
}

// Built once per connection and never moved on a hot path; boxing would only add an indirection.
#[allow(clippy::large_enum_variant)]
enum Cipher {
    A128(Aes128Gcm),
    A256(Aes256Gcm),
    Chacha(ChaCha20Poly1305),
}

/// One direction of an AEAD session: a per-salt subkey plus an incrementing nonce.
struct AeadState {
    cipher: Cipher,
    nonce: [u8; 12],
}

impl AeadState {
    fn new(method: Method, key: &[u8], salt: &[u8]) -> Self {
        let mut sub = vec![0u8; method.key_len()];
        Hkdf::<Sha1>::new(Some(salt), key).expand(b"ss-subkey", &mut sub).expect("valid hkdf length");
        let cipher = match method {
            Method::Aes128Gcm => Cipher::A128(Aes128Gcm::new_from_slice(&sub).expect("key length")),
            Method::Aes256Gcm => Cipher::A256(Aes256Gcm::new_from_slice(&sub).expect("key length")),
            Method::Chacha20Poly1305 => Cipher::Chacha(ChaCha20Poly1305::new_from_slice(&sub).expect("key length")),
        };
        AeadState { cipher, nonce: [0; 12] }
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
        let n = GenericArray::from_slice(&self.nonce);
        let out = match &self.cipher {
            Cipher::A128(c) => c.encrypt(n, data),
            Cipher::A256(c) => c.encrypt(n, data),
            Cipher::Chacha(c) => c.encrypt(n, data),
        }
        .expect("aead encrypt");
        self.bump();
        out
    }

    fn open(&mut self, data: &[u8]) -> Result<Vec<u8>> {
        let n = GenericArray::from_slice(&self.nonce);
        let out = match &self.cipher {
            Cipher::A128(c) => c.decrypt(n, data),
            Cipher::A256(c) => c.decrypt(n, data),
            Cipher::Chacha(c) => c.decrypt(n, data),
        }
        .map_err(|_| anyhow!("shadowsocks decryption failed (wrong password or method?)"))?;
        self.bump();
        Ok(out)
    }

    fn seal_chunks(&mut self, data: &[u8], out: &mut Vec<u8>) {
        for chunk in data.chunks(MAX_CHUNK) {
            out.extend(self.seal(&(chunk.len() as u16).to_be_bytes()));
            out.extend(self.seal(chunk));
        }
    }
}

/// Encrypts `first` and then everything read from `src` into `dst`.
pub async fn encrypt_loop<R, W>(method: Method, key: &[u8], first: Vec<u8>, mut src: R, mut dst: W) -> Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let mut salt = vec![0u8; method.key_len()];
    rand::thread_rng().fill_bytes(&mut salt);
    let mut st = AeadState::new(method, key, &salt);
    let mut out = salt;
    st.seal_chunks(&first, &mut out);
    dst.write_all(&out).await?;
    let mut buf = vec![0u8; MAX_CHUNK];
    loop {
        let n = src.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        out.clear();
        st.seal_chunks(&buf[..n], &mut out);
        dst.write_all(&out).await?;
    }
    dst.shutdown().await?;
    Ok(())
}

/// Decrypts the stream from `src` and writes plaintext to `dst`.
pub async fn decrypt_loop<R, W>(method: Method, key: &[u8], mut src: R, mut dst: W) -> Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let eof = |e: &std::io::Error| e.kind() == std::io::ErrorKind::UnexpectedEof;
    let mut salt = vec![0u8; method.key_len()];
    match src.read_exact(&mut salt).await {
        Ok(_) => {}
        Err(e) if eof(&e) => return Ok(dst.shutdown().await?),
        Err(e) => return Err(e.into()),
    }
    let mut st = AeadState::new(method, key, &salt);
    let mut len_buf = [0u8; 2 + TAG];
    let mut buf = vec![0u8; MAX_CHUNK + TAG];
    loop {
        match src.read_exact(&mut len_buf).await {
            Ok(_) => {}
            Err(e) if eof(&e) => break,
            Err(e) => return Err(e.into()),
        }
        let l = st.open(&len_buf)?;
        let len = u16::from_be_bytes([l[0], l[1]]) as usize & MAX_CHUNK;
        src.read_exact(&mut buf[..len + TAG]).await?;
        dst.write_all(&st.open(&buf[..len + TAG])?).await?;
    }
    dst.shutdown().await?;
    Ok(())
}

/// One UDP packet: `salt | AEAD(subkey(salt), nonce 0, plain)`.
fn udp_seal(method: Method, key: &[u8], plain: &[u8]) -> Vec<u8> {
    let mut salt = vec![0u8; method.key_len()];
    rand::thread_rng().fill_bytes(&mut salt);
    let mut st = AeadState::new(method, key, &salt);
    let mut out = salt;
    out.extend(st.seal(plain));
    out
}

fn udp_open(method: Method, key: &[u8], packet: &[u8]) -> Result<Vec<u8>> {
    let kl = method.key_len();
    if packet.len() < kl + TAG {
        bail!("shadowsocks UDP packet too short");
    }
    AeadState::new(method, key, &packet[..kl]).open(&packet[kl..])
}

/// Which Shadowsocks construction a node uses.
enum Mode {
    Aead(Method, Vec<u8>),
    S2022(crate::proxy::ss2022::Ss2022),
    /// Legacy stream cipher: its name and EVP_BytesToKey key.
    Stream(String, Vec<u8>),
}

/// Stream ciphers (no integrity protection; for old servers only).
const STREAM_METHODS: &[&str] =
    &["aes-128-cfb", "aes-192-cfb", "aes-256-cfb", "aes-128-ctr", "aes-192-ctr", "aes-256-ctr", "chacha20", "chacha20-ietf", "rc4-md5"];

type Seal = Box<dyn Fn(&[u8]) -> Vec<u8> + Send>;
type Open = Box<dyn Fn(&[u8]) -> Result<Vec<u8>> + Send>;

/// Legacy stream: `IV | E(addr | data...)`, IV once per direction.
async fn stream_encrypt_loop<R: AsyncRead + Unpin, W: AsyncWrite + Unpin>(method: &str, key: &[u8], first: Vec<u8>, mut src: R, mut dst: W) -> Result<()> {
    let mut iv = vec![0u8; crate::proxy::ssr::iv_len(method)];
    rand::thread_rng().fill_bytes(&mut iv);
    let mut enc = crate::proxy::ssr::stream_cipher(method, key, &iv, true);
    let mut out = first;
    enc(&mut out);
    dst.write_all(&[iv, out].concat()).await?;
    let mut buf = vec![0u8; 16 * 1024];
    loop {
        let n = src.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        enc(&mut buf[..n]);
        dst.write_all(&buf[..n]).await?;
    }
    dst.shutdown().await?;
    Ok(())
}

async fn stream_decrypt_loop<R: AsyncRead + Unpin, W: AsyncWrite + Unpin>(method: &str, key: &[u8], mut src: R, mut dst: W) -> Result<()> {
    let mut iv = vec![0u8; crate::proxy::ssr::iv_len(method)];
    match src.read_exact(&mut iv).await {
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(dst.shutdown().await?),
        Err(e) => return Err(e.into()),
    }
    let mut dec = crate::proxy::ssr::stream_cipher(method, key, &iv, false);
    let mut buf = vec![0u8; 16 * 1024];
    loop {
        let n = src.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        dec(&mut buf[..n]);
        dst.write_all(&buf[..n]).await?;
    }
    dst.shutdown().await?;
    Ok(())
}

fn stream_udp_seal(method: &str, key: &[u8], plain: &[u8]) -> Vec<u8> {
    let mut iv = vec![0u8; crate::proxy::ssr::iv_len(method)];
    rand::thread_rng().fill_bytes(&mut iv);
    let mut data = plain.to_vec();
    crate::proxy::ssr::stream_cipher(method, key, &iv, true)(&mut data);
    [iv, data].concat()
}

fn stream_udp_open(method: &str, key: &[u8], packet: &[u8]) -> Result<Vec<u8>> {
    let n = crate::proxy::ssr::iv_len(method);
    if packet.len() <= n {
        bail!("shadowsocks UDP packet too short");
    }
    let mut data = packet[n..].to_vec();
    crate::proxy::ssr::stream_cipher(method, key, &packet[..n], false)(&mut data);
    Ok(data)
}

pub struct SsServer {
    server: String,
    port: u16,
    mode: Mode,
    plugin: Option<SsPlugin>,
    /// v2ray-plugin's WebSocket (+TLS) transport.
    ws: Option<Transport>,
}

impl SsServer {
    pub fn new(server: String, port: u16, method: &str, password: &str, plugin: Option<SsPlugin>) -> Result<Self> {
        let lower = method.to_ascii_lowercase();
        let mode = if let Some(kind) = crate::proxy::ss2022::Kind::parse(&lower) {
            Mode::S2022(crate::proxy::ss2022::Ss2022::new(kind, password)?)
        } else if STREAM_METHODS.contains(&lower.as_str()) {
            Mode::Stream(lower.clone(), evp_bytes_to_key(password.as_bytes(), crate::proxy::ssr::key_len(&lower)))
        } else {
            let method = Method::parse(method).map_err(|_| anyhow!(
                "unsupported encrypt-method {method:?} (supported: aes-128-gcm, aes-256-gcm, chacha20-ietf-poly1305, 2022-blake3-aes-128-gcm, 2022-blake3-aes-256-gcm, 2022-blake3-chacha20-poly1305, {})",
                STREAM_METHODS.join(", ")))?;
            Mode::Aead(method, evp_bytes_to_key(password.as_bytes(), method.key_len()))
        };
        let ws = match &plugin {
            Some(SsPlugin::V2ray { tls, host, path, skip_cert_verify, .. }) => {
                let layer = Layer::Ws(WsOpts { path: path.clone(), host: Some(host.clone()), headers: Vec::new() });
                Some(Transport::new(server.clone(), port, *tls, Some(host.clone()), *skip_cert_verify, Some(layer))?)
            }
            _ => None,
        };
        Ok(SsServer { server, port, mode, plugin, ws })
    }

    async fn connect_stream(&self) -> Result<BoxStream> {
        if let Some(ws) = &self.ws {
            let s = ws.connect().await?;
            return Ok(match self.plugin {
                Some(SsPlugin::V2ray { mux: true, .. }) => crate::proxy::obfs::mux_cool(s, self.port),
                _ => s,
            });
        }
        let tcp = crate::transport::dial_stream(&self.server, self.port).await?;
        Ok(match &self.plugin {
            Some(SsPlugin::Obfs { tls, host, uri }) => crate::proxy::obfs::simple_obfs(tcp, *tls, host, uri, self.port),
            Some(SsPlugin::ShadowTls(opts)) => crate::proxy::shadowtls::connect(tcp, opts).await?,
            _ => tcp,
        })
    }

    /// Full-cone: every packet carries its destination, and replies their source.
    pub async fn open_udp(&self) -> Result<UdpPipe> {
        let mut network = crate::quic_pipe::take()?.unwrap_or_else(crate::udp::direct_proxy);
        let server = Target::new(&self.server, self.port);
        let (seal, open): (Seal, Open) = match &self.mode {
            Mode::S2022(s) => return Ok(s.open_udp(network, server)),
            Mode::Aead(method, key) => {
                let (m, k1, k2) = (*method, key.clone(), key.clone());
                (Box::new(move |p| udp_seal(m, &k1, p)), Box::new(move |p| udp_open(m, &k2, p)))
            }
            Mode::Stream(name, key) => {
                let (n1, n2, k1, k2) = (name.clone(), name.clone(), key.clone(), key.clone());
                (Box::new(move |p| stream_udp_seal(&n1, &k1, p)), Box::new(move |p| stream_udp_open(&n2, &k2, p)))
            }
        };
        let (app, mut side) = pipe_pair();
        tokio::spawn(async move {
            let closed = side.tx.clone();
            let run = async move {
                loop {
                    tokio::select! {
                        p = side.rx.recv() => match p {
                            Some(p) => {
                                let mut plain = Vec::with_capacity(p.data.len() + 32);
                                if p.addr.write_socks_addr(&mut plain).is_err() { continue }
                                plain.extend_from_slice(&p.data);
                                if network.tx.send(Packet { addr: server.clone(), data: seal(&plain) }).await.is_err() { break; }
                            }
                            None => break,
                        },
                        r = network.rx.recv() => match r {
                            Some(packet) => match open(&packet.data) {
                                Ok(plain) => {
                                    let Some((addr, off)) = parse_socks_addr(&plain) else { continue };
                                    if side.tx.send(Packet { addr, data: plain[off..].to_vec() }).await.is_err() { break }
                                }
                                Err(e) => debug!("ss UDP: {e}"),
                            },
                            None => break
                        },
                    }
                }
            };
            // The owner must cancel awaits inside either selected branch too.
            tokio::select! { biased; _ = closed.closed() => {}, _ = run => {} }
        });
        Ok(app)
    }

    /// Returns a plaintext stream; two background tasks do the crypto.
    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        let (rd, wr) = tokio::io::split(self.connect_stream().await?);
        let (app, inner) = tokio::io::duplex(64 * 1024);
        let (ird, iwr) = tokio::io::split(inner);
        let mut header = Vec::new();
        target.write_socks_addr(&mut header)?;

        let mut tasks = tokio::task::JoinSet::new();
        match &self.mode {
            Mode::Aead(method, key) => {
                let (method, k1, k2) = (*method, key.clone(), key.clone());
                tasks.spawn(async move {
                    if let Err(e) = encrypt_loop(method, &k1, header, ird, wr).await {
                        debug!("ss upstream closed: {e:#}");
                    }
                });
                tasks.spawn(async move {
                    if let Err(e) = decrypt_loop(method, &k2, rd, iwr).await {
                        debug!("ss downstream closed: {e:#}");
                    }
                });
            }
            Mode::S2022(s) => {
                let salt = s.new_salt();
                let (up, down, request) = (s.clone(), s.clone(), salt.clone());
                tasks.spawn(async move {
                    if let Err(e) = up.encrypt_loop(header, salt, ird, wr).await {
                        debug!("ss2022 upstream closed: {e:#}");
                    }
                });
                tasks.spawn(async move {
                    if let Err(e) = down.decrypt_loop(&request, rd, iwr).await {
                        debug!("ss2022 downstream closed: {e:#}");
                    }
                });
            }
            Mode::Stream(name, key) => {
                let (n1, n2, k1, k2) = (name.clone(), name.clone(), key.clone(), key.clone());
                tasks.spawn(async move {
                    if let Err(e) = stream_encrypt_loop(&n1, &k1, header, ird, wr).await {
                        debug!("ss stream upstream closed: {e:#}");
                    }
                });
                tasks.spawn(async move {
                    if let Err(e) = stream_decrypt_loop(&n2, &k2, rd, iwr).await {
                        debug!("ss stream downstream closed: {e:#}");
                    }
                });
            }
        }
        Ok(crate::util::keep_stream(Box::new(app), tasks))
    }
}

#[cfg(test)]
mod tests {
    #[tokio::test]
    async fn only_tcp_mux_relay_uses_udp_for_its_shadowsocks_prefix() {
        let config = crate::config::Config::parse("[Proxy]\nA=ss,127.0.0.1,8001,encrypt-method=aes-128-gcm,password=secret\nB=ss,127.0.0.1,8002,encrypt-method=aes-128-gcm,password=secret,smux=true,smux-only-tcp=true\n[Proxy Group]\nChain=relay,A,B\n[Rule]\nFINAL,Chain").unwrap();
        let router = crate::router::Router::new(&config).unwrap();
        let (network, mut peer) = pipe_pair();
        let target = Target::new("1.1.1.1", 53);
        let mut pipe = crate::quic_pipe::through(network, router.open_udp("Chain", &target)).await.unwrap();
        let echo = tokio::spawn(async move {
            let method = Method::Aes128Gcm;
            let key = evp_bytes_to_key(b"secret", method.key_len());
            let packet = peer.rx.recv().await.unwrap();
            assert_eq!(packet.addr.to_string(), "127.0.0.1:8001");
            let first = udp_open(method, &key, &packet.data).unwrap();
            let (exit, offset) = parse_socks_addr(&first).unwrap();
            assert_eq!(exit.to_string(), "127.0.0.1:8002");
            let inner = udp_open(method, &key, &first[offset..]).unwrap();
            let (destination, offset) = parse_socks_addr(&inner).unwrap();
            assert_eq!(destination.to_string(), "1.1.1.1:53");
            assert_eq!(&inner[offset..], b"query");
            // An echo is a valid response at both encrypted layers.
            peer.tx.send(packet).await.unwrap();
        });
        pipe.tx.send(Packet { addr: target, data: b"query".to_vec() }).await.unwrap();
        let reply = tokio::time::timeout(std::time::Duration::from_secs(1), pipe.rx.recv()).await.unwrap().unwrap();
        assert_eq!(reply.addr.to_string(), "1.1.1.1:53");
        assert_eq!(reply.data, b"query");
        echo.await.unwrap();
    }

    #[tokio::test]
    async fn dropping_the_app_stream_closes_a_silent_peer_in_every_cipher_mode() {
        use std::sync::{
            atomic::{AtomicBool, Ordering},
            Arc,
        };
        struct Closed(Arc<AtomicBool>);
        impl Drop for Closed {
            fn drop(&mut self) {
                self.0.store(true, Ordering::SeqCst);
            }
        }
        for (method, password) in [("aes-128-gcm", "secret"), ("aes-128-cfb", "secret"), ("2022-blake3-aes-128-gcm", "BwcHBwcHBwcHBwcHBwcHBw==")] {
            let node = SsServer::new("must-not-dial.invalid".into(), 443, method, password, None).unwrap();
            let (raw, mut peer) = tokio::io::duplex(65536);
            let closed = Arc::new(AtomicBool::new(false));
            let raw = crate::util::keep_stream(Box::new(raw), Closed(closed.clone()));
            let stream = crate::transport::through(raw, node.connect(&Target::new("example.test", 443))).await.unwrap();
            let mut request = [0; 1024];
            assert!(tokio::time::timeout(std::time::Duration::from_secs(1), peer.read(&mut request)).await.unwrap().unwrap() > 0);
            drop(stream);
            tokio::time::timeout(std::time::Duration::from_secs(1), async {
                while !closed.load(Ordering::SeqCst) {
                    tokio::task::yield_now().await;
                }
            })
            .await
            .expect("silent peer socket must be released when the app stream is dropped");
        }
    }
    use super::*;

    #[tokio::test]
    async fn hysteria2_relay_hops_ports_after_real_http3_auth_without_losing_udp_session() {
        use parking_lot::Mutex;
        use std::collections::{HashMap, HashSet};
        use std::net::SocketAddr;
        use std::sync::Arc;
        use std::time::Duration;
        use tokio::net::UdpSocket;
        let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let key = rustls::pki_types::PrivateKeyDer::Pkcs8(cert.key_pair.serialize_der().into());
        let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![cert.cert.der().clone()], key)
            .unwrap();
        tls.alpn_protocols = vec![b"h3".to_vec()];
        let config = quinn::ServerConfig::with_crypto(Arc::new(quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap()));
        let endpoint = quinn::Endpoint::server(config, "127.0.0.1:0".parse().unwrap()).unwrap();
        let server_address = endpoint.local_addr().unwrap();
        let (stop_tx, stop_rx) = tokio::sync::oneshot::channel();
        let peer = tokio::spawn(async move {
            let connection = endpoint.accept().await.unwrap().await.unwrap();
            let mut http3 = h3::server::Connection::<_, bytes::Bytes>::new(h3_quinn::Connection::new(connection.clone())).await.unwrap();
            let auth = async {
                let resolver = http3.accept().await.unwrap().unwrap();
                let (request, mut stream) = resolver.resolve_request().await.unwrap();
                assert_eq!(request.method(), "POST");
                assert_eq!(request.uri().path(), "/auth");
                assert_eq!(request.headers()["Hysteria-Auth"], "fixture-password");
                while stream.recv_data().await.unwrap().is_some() {}
                stream.send_response(http::Response::builder().status(233).header("Hysteria-UDP", "true").body(()).unwrap()).await.unwrap();
                stream.finish().await.unwrap();
                loop {
                    if http3.accept().await.unwrap().is_none() {
                        break;
                    }
                }
            };
            let packets = async {
                loop {
                    let packet = connection.read_datagram().await.unwrap();
                    assert!(packet.len() >= 9);
                    assert_eq!(&packet[6..8], &[0, 1]);
                    connection.send_datagram(packet).unwrap();
                }
            };
            tokio::select! { _ = auth => panic!("HTTP/3 closed before test completion"), _ = packets => {}, _ = stop_rx => {} }
        });
        // Each SS association acts like a NAT redirect to a single HY2 server.
        // Different addressed ports use distinct physical forwarding sockets,
        // exercising actual QUIC path migration rather than a metadata-only hop.
        let entry = Arc::new(UdpSocket::bind("127.0.0.1:0").await.unwrap());
        let entry_port = entry.local_addr().unwrap().port();
        let ports = [32001u16, 32002];
        let observed = Arc::new(Mutex::new(HashSet::new()));
        let observations = observed.clone();
        let relay = tokio::spawn(async move {
            let method = Method::Aes128Gcm;
            let key = evp_bytes_to_key(b"prefix-secret", method.key_len());
            let mut paths = HashMap::<(SocketAddr, u16), tokio::sync::mpsc::Sender<Vec<u8>>>::new();
            let mut bytes = vec![0; 65535];
            loop {
                let (count, client) = entry.recv_from(&mut bytes).await.unwrap();
                let plain = udp_open(method, &key, &bytes[..count]).unwrap();
                let (target, offset) = parse_socks_addr(&plain).unwrap();
                assert_eq!(target.host_str(), "127.0.0.1");
                assert!(ports.contains(&target.port));
                observations.lock().insert(target.port);
                let path = (client, target.port);
                if let std::collections::hash_map::Entry::Vacant(slot) = paths.entry(path) {
                    let forward = UdpSocket::bind("127.0.0.1:0").await.unwrap();
                    forward.connect(server_address).await.unwrap();
                    let (tx, mut rx) = tokio::sync::mpsc::channel::<Vec<u8>>(256);
                    slot.insert(tx);
                    let entry = entry.clone();
                    let key = key.clone();
                    tokio::spawn(async move {
                        let mut response = vec![0; 65535];
                        loop {
                            tokio::select! {
                                packet = rx.recv() => match packet { Some(packet) => { forward.send(&packet).await.unwrap(); }, None => break },
                                received = forward.recv(&mut response) => {
                                    let Ok(count) = received else { break };
                                    let mut plain = Vec::new();
                                    target.write_socks_addr(&mut plain).unwrap();
                                    plain.extend_from_slice(&response[..count]);
                                    if entry.send_to(&udp_seal(method, &key, &plain), client).await.is_err() { break; }
                                }
                            }
                        }
                    });
                }
                paths[&path].send(plain[offset..].to_vec()).await.unwrap();
            }
        });
        let config = crate::config::Config::parse(&format!("[Proxy]\nPrefix=ss,127.0.0.1,{entry_port},encrypt-method=aes-128-gcm,password=prefix-secret\nExit=hysteria2,127.0.0.1,32001,password=fixture-password,sni=localhost,skip-cert-verify=true,port-hopping=32001;32002,hop-interval=1\n[Proxy Group]\nChain=relay,Prefix,Exit\n[Rule]\nFINAL,Chain\n")).unwrap();
        let router = crate::router::Router::new(&config).unwrap();
        let target = Target::new("destination.invalid", 5353);
        let mut pipe = tokio::time::timeout(Duration::from_secs(3), router.open_udp("Chain", &target)).await.unwrap().unwrap();
        for payload in [b"before-hop".to_vec(), b"after-hop".to_vec()] {
            pipe.tx.send(Packet { addr: target.clone(), data: payload.clone() }).await.unwrap();
            let received = tokio::time::timeout(Duration::from_secs(3), pipe.rx.recv()).await.unwrap().unwrap();
            assert_eq!(received.addr.to_string(), target.to_string());
            assert_eq!(received.data, payload);
            tokio::time::sleep(Duration::from_millis(1100)).await;
        }
        assert_eq!(*observed.lock(), HashSet::from(ports));
        stop_tx.send(()).unwrap();
        peer.await.unwrap();
        relay.abort();
    }

    #[tokio::test]
    async fn udp_relay_encrypts_every_hop_and_preserves_reply_source() {
        let entry = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let exit = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let entry_port = entry.local_addr().unwrap().port();
        let exit_address = exit.local_addr().unwrap();
        let method = Method::Aes128Gcm;
        let key = evp_bytes_to_key(b"secret", method.key_len());
        let entry_key = key.clone();
        let first = tokio::spawn(async move {
            let mut bytes = vec![0; 65535];
            let (count, client) = entry.recv_from(&mut bytes).await.unwrap();
            let plain = udp_open(method, &entry_key, &bytes[..count]).unwrap();
            let (addr, offset) = parse_socks_addr(&plain).unwrap();
            assert_eq!(addr.to_string(), exit_address.to_string());
            entry.send_to(&plain[offset..], exit_address).await.unwrap();
            let (count, source) = entry.recv_from(&mut bytes).await.unwrap();
            assert_eq!(source, exit_address);
            let mut plain = Vec::new();
            Target::from(source).write_socks_addr(&mut plain).unwrap();
            plain.extend_from_slice(&bytes[..count]);
            entry.send_to(&udp_seal(method, &entry_key, &plain), client).await.unwrap();
        });
        let last = tokio::spawn(async move {
            let mut bytes = vec![0; 65535];
            let (count, client) = exit.recv_from(&mut bytes).await.unwrap();
            let plain = udp_open(method, &key, &bytes[..count]).unwrap();
            let (addr, offset) = parse_socks_addr(&plain).unwrap();
            assert_eq!(addr.to_string(), "[2001:db8::8]:5353");
            assert_eq!(&plain[offset..], b"ping");
            let mut response = Vec::new();
            Target::new("2001:db8::8", 5353).write_socks_addr(&mut response).unwrap();
            response.extend_from_slice(b"pong");
            exit.send_to(&udp_seal(method, &key, &response), client).await.unwrap();
        });
        let config=crate::config::Config::parse(&format!("[Proxy]\nA=ss,127.0.0.1,{entry_port},encrypt-method=aes-128-gcm,password=secret\nB=ss,127.0.0.1,{},encrypt-method=aes-128-gcm,password=secret\n[Proxy Group]\nChain=relay,A,B\n[Rule]\nFINAL,Chain",exit_address.port())).unwrap();
        let router = crate::router::Router::new(&config).unwrap();
        let target = Target::new("2001:db8::8", 5353);
        let mut pipe = router.open_udp("Chain", &target).await.unwrap();
        pipe.tx.send(Packet { addr: target, data: b"ping".to_vec() }).await.unwrap();
        let packet = tokio::time::timeout(std::time::Duration::from_secs(3), pipe.rx.recv()).await.unwrap().unwrap();
        assert_eq!(packet.addr.to_string(), "[2001:db8::8]:5353");
        assert_eq!(packet.data, b"pong");
        first.await.unwrap();
        last.await.unwrap();
    }

    #[tokio::test]
    async fn roundtrip_all_methods() {
        for m in ["aes-128-gcm", "aes-256-gcm", "chacha20-ietf-poly1305"] {
            let method = Method::parse(m).unwrap();
            let key = evp_bytes_to_key(b"secret", method.key_len());
            let payload: Vec<u8> = (0..100_000u32).map(|i| i as u8).collect();
            let (mut a, b) = tokio::io::duplex(1 << 20);
            let (c, mut d) = tokio::io::duplex(1 << 20);
            a.write_all(&payload).await.unwrap();
            drop(a);
            encrypt_loop(method, &key, b"hdr".to_vec(), b, c).await.unwrap();
            let (mut e, f) = tokio::io::duplex(1 << 20);
            let mut wire = Vec::new();
            d.read_to_end(&mut wire).await.unwrap();
            decrypt_loop(method, &key, &wire[..], f).await.unwrap();
            let mut plain = Vec::new();
            e.read_to_end(&mut plain).await.unwrap();
            assert_eq!(&plain[..3], b"hdr");
            assert_eq!(&plain[3..], &payload[..]);
        }
    }

    #[test]
    fn udp_packet_roundtrip() {
        let key = evp_bytes_to_key(b"k", 32);
        let pkt = udp_seal(Method::Chacha20Poly1305, &key, b"hello");
        assert_eq!(udp_open(Method::Chacha20Poly1305, &key, &pkt).unwrap(), b"hello");
        assert!(udp_open(Method::Chacha20Poly1305, &evp_bytes_to_key(b"x", 32), &pkt).is_err());
    }

    #[tokio::test]
    async fn owner_close_cancels_blocked_udp_send() {
        for method in ["aes-128-gcm", "aes-256-gcm", "chacha20-ietf-poly1305", "aes-256-cfb", "chacha20", "rc4-md5"] {
            let client = SsServer::new("127.0.0.1".into(), 12345, method, "pw", None).unwrap();
            crate::udp::assert_owner_close_cancels_blocked_udp_send(|network| async { crate::quic_pipe::through(network, client.open_udp()).await.unwrap() })
                .await;
        }
    }

    #[tokio::test]
    async fn wrong_key_fails() {
        let m = Method::Aes256Gcm;
        let (c, mut d) = tokio::io::duplex(1 << 16);
        encrypt_loop(m, &evp_bytes_to_key(b"a", 32), b"x".to_vec(), &b""[..], c).await.unwrap();
        let mut wire = Vec::new();
        d.read_to_end(&mut wire).await.unwrap();
        let (_e, f) = tokio::io::duplex(1 << 16);
        assert!(decrypt_loop(m, &evp_bytes_to_key(b"b", 32), &wire[..], f).await.is_err());
    }
}
