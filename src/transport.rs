//! Stream transports under VMess/VLESS/Trojan: TCP, optionally TLS/REALITY, optionally
//! WebSocket, HTTPUpgrade, gRPC or XHTTP.

use std::sync::Arc;

use anyhow::{bail, Result};
use base64::Engine;
use log::debug;
use rand::RngCore;
use rustls::pki_types::ServerName;
use sha1::{Digest, Sha1};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};
use tokio::sync::Mutex;
use tokio_rustls::TlsConnector;

use rustls::ClientConfig;
use crate::util::BoxStream;

const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const MAX_FRAME: usize = 16 * 1024;
const MAX_HANDSHAKE: usize = 16 * 1024;
// gun peers normally send small stream chunks. Bound each received protobuf
// message to 1 MiB; pending may also hold one 16 KiB ingestion chunk.
const MAX_GRPC_MESSAGE: usize = 1024 * 1024;
const MAX_GRPC_PENDING: usize = 5 + MAX_GRPC_MESSAGE + MAX_FRAME;

/// Own every worker, including the H2 driver, through setup and the returned
/// stream's lifetime. Aborting cancels even a blocked remote read/write or
/// flow-control wait, and drops its transport handles on the next task poll.
#[derive(Default)]
struct StreamTasks(Vec<tokio::task::JoinHandle<()>>);

impl StreamTasks {
    fn spawn(&mut self, worker: impl std::future::Future<Output = ()> + Send + 'static) {
        self.0.push(tokio::spawn(worker));
    }
}

impl Drop for StreamTasks {
    fn drop(&mut self) {
        for worker in &self.0 {
            worker.abort();
        }
    }
}

/// TLS options carried across imports without changing a protocol's own fields.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TlsOptions {
    pub alpn: Option<Vec<String>>,
    pub client_fingerprint: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct WsOpts {
    pub path: String,
    /// `Host` header; defaults to the SNI or server name.
    pub host: Option<String>,
    pub headers: Vec<(String, String)>,
}

impl WsOpts {
    /// Builds options from INI-style `ws-path` and `ws-headers=Host:a.com|User-Agent:x`.
    pub fn from_params(path: Option<String>, headers: Option<String>) -> Self {
        let mut opts = WsOpts { path: path.unwrap_or_else(|| "/".to_string()), ..Default::default() };
        for h in headers.iter().flat_map(|h| h.split('|')) {
            let Some((k, v)) = h.split_once(':') else { continue };
            let (k, v) = (k.trim(), v.trim().trim_matches('"'));
            if k.eq_ignore_ascii_case("host") {
                opts.host = Some(v.to_string());
            } else {
                opts.headers.push((k.to_string(), v.to_string()));
            }
        }
        opts
    }
}

/// What runs on top of TCP/TLS before the proxy protocol.
#[derive(Debug, Clone)]
pub enum Layer {
    Ws(WsOpts),
    /// Xray `httpupgrade`: a WebSocket-style HTTP/1.1 upgrade, then the raw stream (no framing).
    HttpUpgrade(WsOpts),
    /// V2Ray/Xray TCP `http` header camouflage: one HTTP/1.1 request head before the
    /// client's bytes and one response head before the server's, then the raw stream.
    HttpHeader(WsOpts),
    /// Xray/V2Ray "gun": the stream rides one gRPC call `/<service>/Tun` over HTTP/2.
    Grpc { service: String },
    /// Xray XHTTP (SplitHTTP): the stream split over plain HTTP/2 requests.
    Xhttp(XhttpOpts),
    /// V2Ray/mihomo `h2`: the stream is the body of one HTTP/2 `PUT` request and its response.
    H2(H2Opts),
}

/// `h2-opts`: the request's path and the hosts its `:authority` is picked from.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct H2Opts {
    pub path: String,
    /// Picked at random for each connection, as V2Ray does; empty: the server name.
    pub hosts: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum XhttpMode {
    /// Xray's client default: stream-one over REALITY, packet-up otherwise.
    #[default]
    Auto,
    PacketUp,
    StreamUp,
    StreamOne,
}

impl XhttpMode {
    pub fn parse(s: &str) -> Result<Self> {
        Ok(match s {
            "" | "auto" => XhttpMode::Auto,
            "packet-up" => XhttpMode::PacketUp,
            "stream-up" => XhttpMode::StreamUp,
            "stream-one" => XhttpMode::StreamOne,
            other => bail!("unknown xhttp mode {other:?}"),
        })
    }

    pub fn as_str(self) -> &'static str {
        match self {
            XhttpMode::Auto => "auto",
            XhttpMode::PacketUp => "packet-up",
            XhttpMode::StreamUp => "stream-up",
            XhttpMode::StreamOne => "stream-one",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct XhttpOpts {
    pub path: String,
    /// `:authority`; defaults to the SNI or server name.
    pub host: Option<String>,
    pub mode: XhttpMode,
    /// `x_padding` length range; the server rejects requests outside its own range.
    pub padding: (u32, u32),
}

impl Default for XhttpOpts {
    fn default() -> Self {
        XhttpOpts { path: "/".into(), host: None, mode: XhttpMode::Auto, padding: (100, 1000) }
    }
}

impl XhttpOpts {
    /// Xray's `xPaddingBytes`: `"100-1000"` or a single length.
    /// The padding goes into a request URI (or header), so it is capped at `MAX_PADDING`:
    /// a subscription asking for gigabytes must not make every connection allocate them.
    pub fn parse_padding(s: &str) -> Result<(u32, u32)> {
        const MAX_PADDING: u32 = 16 * 1024;
        let (a, b) = s.split_once('-').unwrap_or((s, s));
        let range: (u32, u32) = (a.trim().parse()?, b.trim().parse()?);
        if range.0 > range.1 {
            bail!("bad xhttp padding range {s:?}");
        }
        if range.1 > MAX_PADDING {
            bail!("xhttp padding {s:?} exceeds {MAX_PADDING} bytes");
        }
        Ok(range)
    }
}

pub struct Transport {
    server: String,
    port: u16,
    tls: Option<(Arc<ClientConfig>, ServerName<'static>)>,
    tls_verifier: Option<Arc<dyn rustls::client::danger::ServerCertVerifier>>,
    custom_identity: bool,
    requires_http2: bool,
    /// Replaces `tls` when set.
    reality: Option<crate::proxy::reality::RealityOpts>,
    layer: Option<Layer>,
    /// Name for the WebSocket `Host` header / gRPC authority when none is configured.
    default_host: String,
    #[cfg(test)]
    test_wire: Option<tokio::sync::mpsc::UnboundedSender<BoxStream>>,
}

impl Transport {
    pub fn new(
        server: String,
        port: u16,
        tls: bool,
        sni: Option<String>,
        skip_cert_verify: bool,
        layer: Option<Layer>,
    ) -> Result<Self> {
        Self::with_reality(server, port, tls, sni, skip_cert_verify, layer, None)
    }

    pub fn with_reality(
        server: String,
        port: u16,
        tls: bool,
        sni: Option<String>,
        skip_cert_verify: bool,
        layer: Option<Layer>,
        reality: Option<crate::proxy::reality::RealityOpts>,
    ) -> Result<Self> {
        let default_host = sni.clone().filter(|name| !name.is_empty()).unwrap_or_else(|| server.clone());
        let tls = tls && reality.is_none();
        // gRPC needs HTTP/2, which TLS servers only speak when the client offers ALPN h2.
        let requires_http2 = matches!(layer, Some(Layer::Grpc { .. } | Layer::Xhttp(_) | Layer::H2(_)));
        let alpn: &[&[u8]] = if requires_http2 { &[b"h2"] } else { &[] };
        let tls_verifier = tls.then(|| certificate_verifier(skip_cert_verify, false)).transpose()?;
        let tls = tls_verifier.as_ref().map(|verifier| {
            stream_tls_config(&server, sni, alpn, None, verifier.clone())
        }).transpose()?;
        Ok(Transport { server, port, tls, tls_verifier, custom_identity: false, requires_http2,
                       reality, layer, default_host, #[cfg(test)] test_wire: None })
    }

    pub fn http2(server: String, port: u16, tls: bool, sni: Option<String>, skip: bool) -> Result<Self> {
        let mut transport = Self::new(server, port, tls, sni, skip, None)?;
        transport.requires_http2 = true;
        if let Some((config, _)) = &mut transport.tls { Arc::make_mut(config).alpn_protocols = vec![b"h2".to_vec()]; }
        Ok(transport)
    }

    pub fn http2_identity(server: String, port: u16, sni: Option<String>, skip: bool, identity: &crate::proxy::h3_tunnel::ClientIdentity) -> Result<Self> {
        let mut transport = Self::http2(server, port, true, sni, skip)?;
        if let Some((config, _)) = &mut transport.tls { identity.apply(Arc::make_mut(config))?; }
        transport.custom_identity = true;
        Ok(transport)
    }

    /// AnyTLS always runs directly over TLS; ALPN is optional.
    pub fn anytls(server: String, port: u16, sni: Option<String>, skip: bool, alpn: &[String], tfo: bool, fingerprint: Option<&str>) -> Result<Self> {
        let protocols: Vec<&[u8]> = alpn.iter().map(|p| p.as_bytes()).collect();
        if protocols.iter().any(|p| p.is_empty() || p.len() > 255) {
            bail!("invalid AnyTLS ALPN protocol length");
        }
        if tfo {
            static NOTICE: std::sync::Once = std::sync::Once::new();
            NOTICE.call_once(|| log::info!("AnyTLS tfo is accepted for compatibility; outbound TCP uses a normal connect"));
        }
        let default_host = sni.clone().filter(|name| !name.is_empty()).unwrap_or_else(|| server.clone());
        let tls_verifier = certificate_verifier(skip, true)?;
        let tls = Some(stream_tls_config(&server, sni, &protocols, fingerprint, tls_verifier.clone())?);
        Ok(Transport { server, port, tls, tls_verifier: Some(tls_verifier), custom_identity: false, requires_http2: false,
                       reality: None, layer: None, default_host, #[cfg(test)] test_wire: None })
    }

    /// Apply imported TLS settings while preserving certificate verification and client identity.
    pub fn with_tls_options(mut self, options: &TlsOptions) -> Result<Self> {
        let fingerprint = options.client_fingerprint.as_deref();
        // Validate even when the ordinary TLS config is replaced by REALITY.
        let _ = tls_crypto_provider(fingerprint)?;
        if let Some(alpn) = &options.alpn {
            if alpn.iter().any(|value| value.is_empty() || value.len() > 255) {
                bail!("invalid TLS ALPN protocol length");
            }
            if self.tls.is_some() && self.requires_http2 && !alpn.iter().any(|value| value == "h2") {
                bail!("the selected stream transport requires ALPN h2");
            }
        }
        if self.reality.is_some() {
            if options.alpn.as_ref().is_some_and(|alpn| alpn != &["h2", "http/1.1"]) {
                bail!("REALITY currently offers ALPN h2,http/1.1");
            }
            return Ok(self);
        }
        let Some((config, _)) = &mut self.tls else {
            if options.alpn.as_ref().is_some_and(|alpn| !alpn.is_empty())
                || fingerprint.is_some_and(|value| !matches!(value, "" | "none")) {
                bail!("TLS settings require TLS to be enabled");
            }
            return Ok(self);
        };
        if fingerprint.is_some() {
            if self.custom_identity { bail!("changing the TLS profile after a custom certificate identity is unsupported"); }
            let provider = tls_crypto_provider(fingerprint)?;
            let verifier = self.tls_verifier.as_ref().expect("TLS transport has a verifier").clone();
            let mut updated = ClientConfig::builder_with_provider(provider).with_safe_default_protocol_versions()?
                .dangerous().with_custom_certificate_verifier(verifier)
                .with_client_cert_resolver(config.client_auth_cert_resolver.clone());
            updated.alpn_protocols = config.alpn_protocols.clone();
            *config = Arc::new(updated);
        }
        if let Some(alpn) = &options.alpn {
            Arc::make_mut(config).alpn_protocols = alpn.iter().map(|value| value.as_bytes().to_vec()).collect();
        }
        Ok(self)
    }

    /// TLS/protocol tests can run in sandboxes which forbid loopback socket binds.
    #[cfg(test)]
    pub fn with_test_wire(mut self, wire: tokio::sync::mpsc::UnboundedSender<BoxStream>) -> Self {
        self.test_wire = Some(wire);
        self
    }

    pub async fn connect(&self) -> Result<BoxStream> {
        #[cfg(test)]
        let tcp: BoxStream = if let Some(wire) = &self.test_wire {
            let (local, remote) = tokio::io::duplex(256 * 1024);
            wire.send(Box::new(remote)).map_err(|_| anyhow::anyhow!("test listener closed"))?;
            Box::new(local)
        } else { dial_stream(&self.server, self.port).await? };
        #[cfg(not(test))]
        let tcp: BoxStream = dial_stream(&self.server, self.port).await?;
        let stream: BoxStream = match (&self.reality, &self.tls) {
            (Some(r), _) => crate::proxy::reality::connect(tcp, r).await.map_err(|e| crate::connection_failure::Failure::new(crate::connection_failure::Code::Tls, crate::connection_failure::Stage::Node).wrap(e))?,
            (None, Some((config, sni))) => {
                let stream = TlsConnector::from(config.clone()).connect(sni.clone(), tcp).await.map_err(|e| crate::connection_failure::Failure::new(crate::connection_failure::Code::Tls, crate::connection_failure::Stage::Node).wrap(e))?;
                if self.requires_http2 && stream.get_ref().1.alpn_protocol() != Some(b"h2") {
                    bail!("proxy server did not negotiate HTTP/2");
                }
                Box::new(stream)
            },
            (None, None) => tcp,
        };
        match &self.layer {
            Some(Layer::Ws(ws)) => websocket(stream, ws, ws.host.as_deref().unwrap_or(&self.default_host)).await,
            Some(Layer::HttpUpgrade(o)) => http_upgrade(stream, o, o.host.as_deref().unwrap_or(&self.default_host)).await,
            Some(Layer::HttpHeader(o)) => http_header(stream, o, o.host.as_deref().unwrap_or(&self.default_host)).await,
            Some(Layer::Grpc { service }) => grpc(stream, service, &self.default_host, self.tls.is_some()).await,
            Some(Layer::H2(h2)) => {
                let host = if h2.hosts.is_empty() { self.default_host.as_str() } else { &h2.hosts[rand::random::<usize>() % h2.hosts.len()] };
                http2_stream(stream, &h2.path, host, self.tls.is_some()).await
            }
            Some(Layer::Xhttp(x)) => {
                let secure = self.tls.is_some() || self.reality.is_some();
                xhttp(stream, x, x.host.as_deref().unwrap_or(&self.default_host), secure, self.reality.is_some()).await
            }
            None => Ok(stream),
        }
    }
}

/// AnyTLS's explicit insecure mode also accepts unverified handshake signatures.
/// Keep this local: other protocols retain their existing verifier semantics.
#[derive(Debug)]
struct AnyTlsNoVerify;

impl rustls::client::danger::ServerCertVerifier for AnyTlsNoVerify {
    fn verify_server_cert(
        &self,
        _: &rustls::pki_types::CertificateDer<'_>,
        _: &[rustls::pki_types::CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: rustls::pki_types::UnixTime,
    ) -> Result<rustls::client::danger::ServerCertVerified, rustls::Error> {
        Ok(rustls::client::danger::ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &rustls::pki_types::CertificateDer<'_>,
        _: &rustls::DigitallySignedStruct,
    ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        Ok(rustls::client::danger::HandshakeSignatureValid::assertion())
    }

    fn verify_tls13_signature(
        &self,
        _: &[u8],
        _: &rustls::pki_types::CertificateDer<'_>,
        _: &rustls::DigitallySignedStruct,
    ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        Ok(rustls::client::danger::HandshakeSignatureValid::assertion())
    }

    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
        let mut schemes = rustls::crypto::ring::default_provider()
            .signature_verification_algorithms.supported_schemes();
        // Legacy TLS 1.2 servers may only sign ServerKeyExchange with SHA-1.
        schemes.extend([rustls::SignatureScheme::RSA_PKCS1_SHA1, rustls::SignatureScheme::ECDSA_SHA1_Legacy]);
        schemes
    }
}

fn tls_crypto_provider(fingerprint: Option<&str>) -> Result<Arc<rustls::crypto::CryptoProvider>> {
    if fingerprint.is_some_and(|fp| !matches!(fp, "" | "none" | "chrome")) {
        bail!("client-fingerprint supports only none or the Chrome-like profile");
    }
    let mut provider = rustls::crypto::ring::default_provider();
    if fingerprint.is_some_and(|fp| !fp.is_empty() && fp != "none") {
        // Approximate Chrome's supported cipher/group order, retaining TLS 1.2.
        // This is NOT uTLS: rustls controls extensions, GREASE and key shares. The
        // REALITY ClientHello advertises features (e.g. compressed certificates)
        // its special-purpose handshake cannot safely reuse for ordinary TLS.
        // Only the explicitly named Chrome-like profile is accepted.
        use rustls::crypto::ring::{cipher_suite::*, kx_group};
        provider.cipher_suites = vec![
            TLS13_AES_128_GCM_SHA256, TLS13_AES_256_GCM_SHA384,
            TLS13_CHACHA20_POLY1305_SHA256,
            TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256, TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,
            TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384, TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,
            TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256, TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256,
        ];
        provider.kx_groups = vec![kx_group::X25519, kx_group::SECP256R1, kx_group::SECP384R1];
    }
    Ok(Arc::new(provider))
}

fn certificate_verifier(skip: bool, relaxed_signatures: bool) -> Result<Arc<dyn rustls::client::danger::ServerCertVerifier>> {
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    if skip && relaxed_signatures {
        Ok(Arc::new(AnyTlsNoVerify))
    } else if skip {
        Ok(Arc::new(crate::proxy::trojan::NoVerify(provider)))
    } else {
        let roots = Arc::new(rustls::RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() });
        Ok(rustls::client::WebPkiServerVerifier::builder_with_provider(roots, provider).build()?)
    }
}

fn stream_tls_config(
    server: &str,
    sni: Option<String>,
    alpn: &[&[u8]],
    fingerprint: Option<&str>,
    verifier: Arc<dyn rustls::client::danger::ServerCertVerifier>,
) -> Result<(Arc<ClientConfig>, ServerName<'static>)> {
    let mut config = ClientConfig::builder_with_provider(tls_crypto_provider(fingerprint)?)
        .with_safe_default_protocol_versions()?
        .dangerous().with_custom_certificate_verifier(verifier).with_no_client_auth();
    config.alpn_protocols = alpn.iter().map(|p| p.to_vec()).collect();
    let name = sni.filter(|s| !s.is_empty()).unwrap_or_else(|| server.to_string());
    // ServerName::IpAddress suppresses the SNI extension, including explicit IP SNI.
    let name = name.strip_prefix('[').and_then(|s| s.strip_suffix(']')).unwrap_or(&name);
    let name = ServerName::try_from(name.to_string()).map_err(|_| anyhow::anyhow!("invalid TLS sni {name:?}"))?;
    Ok((Arc::new(config), name))
}

#[cfg(test)]
fn anytls_tls_config(server: &str, sni: Option<String>, skip: bool, alpn: &[&[u8]], fingerprint: Option<&str>)
    -> Result<(Arc<ClientConfig>, ServerName<'static>)> {
    stream_tls_config(server, sni, alpn, fingerprint, certificate_verifier(skip, true)?)
}

impl Transport {
    /// For XTLS-Vision: the TLS or REALITY handshake done by hand, returning the raw TCP
    /// stream together with the session's record layer.
    pub async fn connect_records(&self) -> Result<(BoxStream, Box<dyn crate::proxy::vision::RecordLayer>)> {
        if self.layer.is_some() {
            bail!("{} needs plain TCP under TLS/REALITY (no ws/grpc)", crate::proxy::vision::FLOW);
        }
        let mut raw: BoxStream = dial_stream(&self.server, self.port).await?;
        let tls: Box<dyn crate::proxy::vision::RecordLayer> = match (&self.reality, &self.tls) {
            (Some(r), _) => Box::new(crate::proxy::reality::handshake(&mut raw, r).await?),
            (None, Some((config, sni))) => {
                Box::new(crate::proxy::vision::rustls_handshake(&mut raw, config.clone(), sni.clone()).await?)
            }
            (None, None) => bail!("{} needs TLS or REALITY", crate::proxy::vision::FLOW),
        };
        Ok((raw, tls))
    }
}

/// gRPC message carrying `data` the way gun does: a protobuf `bytes data = 1` field,
/// behind the 5-byte gRPC length prefix.
pub fn gun_frame(data: &[u8]) -> Vec<u8> {
    let mut proto = vec![0x0A];
    let mut n = data.len();
    while n >= 0x80 {
        proto.push((n as u8) | 0x80);
        n >>= 7;
    }
    proto.push(n as u8);
    proto.extend_from_slice(data);
    let mut out = Vec::with_capacity(5 + proto.len());
    out.push(0);
    out.extend_from_slice(&(proto.len() as u32).to_be_bytes());
    out.extend(proto);
    out
}

/// Pulls complete gun messages out of `buf`, returning their payloads. Received
/// protobuf messages (including the bytes-field header) may be at most 1 MiB.
pub fn take_gun_messages(buf: &mut Vec<u8>) -> std::io::Result<Vec<Vec<u8>>> {
    let bad = |m: &str| std::io::Error::new(std::io::ErrorKind::InvalidData, format!("grpc: {m}"));
    let mut out = Vec::new();
    loop {
        if buf.len() < 5 {
            return Ok(out);
        }
        let len = u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]) as usize;
        if len > MAX_GRPC_MESSAGE {
            return Err(bad("message exceeds 1 MiB receive limit"));
        }
        if buf.len() < 5 + len {
            return Ok(out);
        }
        let msg: Vec<u8> = buf.drain(..5 + len).skip(5).collect();
        if msg.is_empty() {
            continue;
        }
        if msg[0] != 0x0A {
            return Err(bad("unexpected protobuf field"));
        }
        let (mut size, mut shift, mut i) = (0usize, 0, 1);
        loop {
            let b = *msg.get(i).ok_or_else(|| bad("truncated length"))?;
            if shift >= usize::BITS || (b & 0x7f) as usize > (usize::MAX >> shift) {
                return Err(bad("protobuf length overflow"));
            }
            size |= ((b & 0x7f) as usize) << shift;
            i += 1;
            if b & 0x80 == 0 {
                break;
            }
            shift += 7;
        }
        let end = i.checked_add(size).ok_or_else(|| bad("protobuf length overflow"))?;
        out.push(msg.get(i..end).ok_or_else(|| bad("truncated message"))?.to_vec());
    }
}

fn append_gun_chunk(pending: &mut Vec<u8>, chunk: &[u8]) -> std::io::Result<Vec<Vec<u8>>> {
    if pending.len().checked_add(chunk.len()).is_none_or(|len| len > MAX_GRPC_PENDING) {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "grpc: pending buffer exceeds receive limit"));
    }
    pending.extend_from_slice(chunk);
    take_gun_messages(pending)
}

/// Opens the gun call and bridges it to a plain byte stream.
async fn grpc(stream: BoxStream, service: &str, authority: &str, tls: bool) -> Result<BoxStream> {
    static NEXT_TRACE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    let trace = NEXT_TRACE.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    debug!("grpc stream {trace}: opening {authority}");
    let (client, conn) = h2::client::handshake(stream).await?;
    let mut tasks = StreamTasks::default();
    tasks.spawn(async move {
        if let Err(e) = conn.await {
            debug!("grpc stream {trace}: connection closed: {e}");
        }
    });
    let scheme = if tls { "https" } else { "http" };
    let req = http::Request::builder()
        .method("POST")
        .uri(format!("{scheme}://{authority}/{}/Tun", service.trim_matches('/')))
        .header("content-type", "application/grpc")
        .header("te", "trailers")
        .header("user-agent", "grpc-go/1.62.1")
        .body(())?;
    let (response, mut send) = client.ready().await?.send_request(req, false)?;

    let (app, inner) = tokio::io::duplex(64 * 1024);
    let (mut ird, mut iwr) = tokio::io::split(inner);
    tasks.spawn(async move {
        let mut buf = vec![0u8; MAX_FRAME];
        loop {
            let n = match ird.read(&mut buf).await {
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            let mut frame = bytes::Bytes::from(gun_frame(&buf[..n]));
            // Respect HTTP/2 flow control instead of buffering without bound.
            while !frame.is_empty() {
                send.reserve_capacity(frame.len());
                match std::future::poll_fn(|cx| send.poll_capacity(cx)).await {
                    Some(Ok(cap)) if cap > 0 => {
                        let chunk = frame.split_to(cap.min(frame.len()));
                        if send.send_data(chunk, false).is_err() {
                            return;
                        }
                    }
                    Some(Ok(_)) => continue,
                    _ => return,
                }
            }
        }
        let _ = send.send_data(bytes::Bytes::new(), true);
    });
    tasks.spawn(async move {
        let result: Result<()> = async {
            let resp = response.await?;
            debug!("grpc stream {trace}: response {}", resp.status());
            if resp.status() != 200 {
                bail!("grpc call refused: HTTP {} (check grpc-service-name)", resp.status());
            }
            let mut body = resp.into_body();
            let mut pending = Vec::new();
            let mut received = 0usize;
            let mut messages = 0usize;
            while let Some(chunk) = body.data().await {
                let chunk = chunk?;
                received = received.saturating_add(chunk.len());
                let _ = body.flow_control().release_capacity(chunk.len());
                for part in chunk.chunks(MAX_FRAME) {
                    for msg in append_gun_chunk(&mut pending, part)? {
                        messages = messages.saturating_add(1);
                        debug!("grpc stream {trace}: message {messages}, {} bytes ({received} body bytes)", msg.len());
                        iwr.write_all(&msg).await?;
                    }
                }
                debug!("grpc stream {trace}: {} pending bytes after {} byte body chunk", pending.len(), chunk.len());
            }
            debug!("grpc stream {trace}: body ended after {messages} messages, {received} bytes, {} pending", pending.len());
            Ok(())
        }
        .await;
        if let Err(e) = result {
            debug!("grpc stream {trace}: ended: {e:#}");
        }
        let _ = iwr.shutdown().await;
    });
    Ok(crate::util::keep_stream(Box::new(app), tasks))
}

/// V2Ray's HTTP/2 transport: one `PUT <path>` whose request body carries the client's bytes
/// and whose response body the server's, with no framing of their own.
async fn http2_stream(stream: BoxStream, path: &str, authority: &str, tls: bool) -> Result<BoxStream> {
    let (client, conn) = h2::client::handshake(stream).await?;
    let mut tasks = StreamTasks::default();
    tasks.spawn(async move {
        if let Err(e) = conn.await { debug!("h2 connection closed: {e}"); }
    });
    let scheme = if tls { "https" } else { "http" };
    let path = if path.starts_with('/') { path.to_string() } else { format!("/{path}") };
    let request = http::Request::builder().method("PUT").uri(format!("{scheme}://{authority}{path}")).body(())?;
    let (response, mut send) = client.ready().await?.send_request(request, false)?;
    let (app, inner) = tokio::io::duplex(64 * 1024);
    let (mut ird, mut iwr) = tokio::io::split(inner);
    tasks.spawn(async move {
        let mut buf = vec![0u8; MAX_FRAME];
        loop {
            let n = match ird.read(&mut buf).await { Ok(0) | Err(_) => break, Ok(n) => n };
            if !send_h2(&mut send, bytes::Bytes::copy_from_slice(&buf[..n]), false).await { return; }
        }
        let _ = send.send_data(bytes::Bytes::new(), true);
    });
    tasks.spawn(async move {
        let result: Result<()> = async {
            let response = response.await?;
            if response.status() != 200 { bail!("h2 transport refused: HTTP {} (check h2-opts path and host)", response.status()); }
            let mut body = response.into_body();
            while let Some(chunk) = body.data().await {
                let chunk = chunk?;
                let _ = body.flow_control().release_capacity(chunk.len());
                iwr.write_all(&chunk).await?;
            }
            Ok(())
        }.await;
        if let Err(e) = result { debug!("h2 stream ended: {e:#}"); }
        let _ = iwr.shutdown().await;
    });
    Ok(crate::util::keep_stream(Box::new(app), tasks))
}

/// Sends `data` on an HTTP/2 stream, waiting for flow-control credit; false once the stream is gone.
async fn send_h2(send: &mut h2::SendStream<bytes::Bytes>, mut data: bytes::Bytes, end: bool) -> bool {
    while !data.is_empty() {
        send.reserve_capacity(data.len());
        match std::future::poll_fn(|cx| send.poll_capacity(cx)).await {
            Some(Ok(cap)) if cap > 0 => {
                let chunk = data.split_to(cap.min(data.len()));
                if send.send_data(chunk, false).is_err() {
                    return false;
                }
            }
            Some(Ok(_)) => continue,
            _ => return false,
        }
    }
    !end || send.send_data(bytes::Bytes::new(), true).is_ok()
}

/// Reads a response body to the end, returning flow-control credit as it goes.
async fn drain_h2(response: h2::client::ResponseFuture) -> Result<http::StatusCode> {
    let resp = response.await?;
    let status = resp.status();
    let mut body = resp.into_body();
    while let Some(chunk) = body.data().await {
        let _ = body.flow_control().release_capacity(chunk?.len());
    }
    Ok(status)
}

fn random_uuid() -> String {
    let mut b = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h = hex::encode(b);
    format!("{}-{}-{}-{}-{}", &h[..8], &h[8..12], &h[12..16], &h[16..20], &h[20..])
}

/// Path with a leading and trailing `/` (Xray appends session and seq as path segments),
/// plus any query the user configured.
fn xhttp_base(path: &str) -> (String, String) {
    let (path, query) = path.split_once('?').unwrap_or((path, ""));
    let mut p = if path.starts_with('/') { path.to_string() } else { format!("/{path}") };
    if !p.ends_with('/') {
        p.push('/');
    }
    (p, query.to_string())
}

/// Opens an XHTTP session on one HTTP/2 connection and bridges it to a byte stream.
/// Downlink is one long response (the stream-one POST or a GET on `<path><session>`);
/// uplink is the stream-one/stream-up request body or numbered packet-up POSTs.
async fn xhttp(stream: BoxStream, opts: &XhttpOpts, authority: &str, secure: bool, reality: bool) -> Result<BoxStream> {
    let mode = match opts.mode {
        XhttpMode::Auto if reality => XhttpMode::StreamOne,
        XhttpMode::Auto => XhttpMode::PacketUp,
        m => m,
    };
    let (client, conn) = h2::client::handshake(stream).await?;
    let mut tasks = StreamTasks::default();
    tasks.spawn(async move {
        if let Err(e) = conn.await {
            debug!("xhttp connection closed: {e}");
        }
    });
    let scheme = if secure { "https" } else { "http" };
    let (base, query) = xhttp_base(&opts.path);
    let authority = authority.to_string();
    let padding = opts.padding;
    let request = move |method: &str, path: &str, len: Option<usize>| {
        let n = rand::Rng::gen_range(&mut rand::thread_rng(), padding.0..=padding.1) as usize;
        let sep = if query.is_empty() { "" } else { "&" };
        let mut req = http::Request::builder()
            .method(method)
            .uri(format!("{scheme}://{authority}{path}?{query}{sep}x_padding={}", "X".repeat(n)))
            .header("user-agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36");
        if let Some(len) = len {
            req = req.header("content-length", len);
        }
        req.body(())
    };
    let session = format!("{base}{}", random_uuid());

    let (app, inner) = tokio::io::duplex(64 * 1024);
    let (mut ird, mut iwr) = tokio::io::split(inner);
    let mut first = client.clone().ready().await?;
    let (down, up) = if mode == XhttpMode::StreamOne {
        let (resp, send) = first.send_request(request("POST", &base, None)?, false)?;
        (resp, Some(send))
    } else {
        let (resp, _) = first.send_request(request("GET", &session, None)?, true)?;
        let up = if mode == XhttpMode::StreamUp {
            let (resp, send) = client.clone().ready().await?.send_request(request("POST", &session, None)?, false)?;
            tasks.spawn(async move {
                match drain_h2(resp).await {
                    Ok(s) if s != 200 => debug!("xhttp stream-up refused: HTTP {s}"),
                    _ => {}
                }
            });
            Some(send)
        } else {
            None
        };
        (resp, up)
    };

    tasks.spawn(async move {
        let mut buf = vec![0u8; MAX_FRAME * 4];
        let mut send = up;
        let mut seq = 0u64;
        loop {
            let n = match ird.read(&mut buf).await {
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            let data = bytes::Bytes::copy_from_slice(&buf[..n]);
            if let Some(send) = send.as_mut() {
                if !send_h2(send, data, false).await {
                    return;
                }
                continue;
            }
            // packet-up: one POST per chunk, in order; the server reassembles by seq.
            let result: Result<()> = async {
                let req = request("POST", &format!("{session}/{seq}"), Some(n))?;
                let (resp, mut body) = client.clone().ready().await?.send_request(req, false)?;
                if !send_h2(&mut body, data, true).await {
                    bail!("upload stream reset");
                }
                let status = drain_h2(resp).await?;
                if status != 200 {
                    bail!("HTTP {status}");
                }
                Ok(())
            }
            .await;
            if let Err(e) = result {
                debug!("xhttp packet-up POST {seq} failed: {e:#}");
                return;
            }
            seq += 1;
        }
        if let Some(mut send) = send {
            let _ = send.send_data(bytes::Bytes::new(), true);
        }
    });
    tasks.spawn(async move {
        let result: Result<()> = async {
            let resp = down.await?;
            if resp.status() != 200 {
                bail!("xhttp refused: HTTP {} (check xhttp path, host and mode)", resp.status());
            }
            let mut body = resp.into_body();
            while let Some(chunk) = body.data().await {
                let chunk = chunk?;
                let _ = body.flow_control().release_capacity(chunk.len());
                iwr.write_all(&chunk).await?;
            }
            Ok(())
        }
        .await;
        if let Err(e) = result {
            debug!("xhttp downlink ended: {e:#}");
        }
        let _ = iwr.shutdown().await;
    });
    Ok(crate::util::keep_stream(Box::new(app), tasks))
}

fn accept_key(key: &str) -> String {
    let digest = Sha1::digest(format!("{key}{WS_GUID}").as_bytes());
    base64::engine::general_purpose::STANDARD.encode(digest)
}

/// A masked client frame (FIN set) with the given opcode.
pub fn encode_frame(opcode: u8, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(payload.len() + 14);
    out.push(0x80 | opcode);
    match payload.len() {
        n @ 0..=125 => out.push(0x80 | n as u8),
        n @ 126..=0xffff => {
            out.push(0x80 | 126);
            out.extend_from_slice(&(n as u16).to_be_bytes());
        }
        n => {
            out.push(0x80 | 127);
            out.extend_from_slice(&(n as u64).to_be_bytes());
        }
    }
    let mut mask = [0u8; 4];
    rand::thread_rng().fill_bytes(&mut mask);
    out.extend_from_slice(&mask);
    out.extend(payload.iter().enumerate().map(|(i, b)| b ^ mask[i % 4]));
    out
}

/// Reads one frame; returns (opcode, payload), unmasking if the peer masked it.
pub async fn read_frame<R: AsyncRead + Unpin>(r: &mut R) -> std::io::Result<(u8, Vec<u8>)> {
    let b0 = r.read_u8().await?;
    let b1 = r.read_u8().await?;
    let len = match b1 & 0x7f {
        126 => r.read_u16().await? as u64,
        127 => r.read_u64().await?,
        n => n as u64,
    };
    if len > 16 << 20 {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "websocket frame too large"));
    }
    let mask = if b1 & 0x80 != 0 {
        let mut m = [0u8; 4];
        r.read_exact(&mut m).await?;
        Some(m)
    } else {
        None
    };
    let mut payload = vec![0u8; len as usize];
    r.read_exact(&mut payload).await?;
    if let Some(m) = mask {
        payload.iter_mut().enumerate().for_each(|(i, b)| *b ^= m[i % 4]);
    }
    Ok((b0 & 0x0f, payload))
}

/// Sends an upgrade request (`extra` holds additional header lines) and reads the response
/// head; returns the head and any bytes read past it.
async fn upgrade(stream: &mut BoxStream, ws: &WsOpts, host: &str, extra: &str) -> Result<(String, Vec<u8>)> {
    let mut req = format!("GET {} HTTP/1.1\r\nHost: {host}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n{extra}", ws.path);
    for (k, v) in &ws.headers {
        req.push_str(&format!("{k}: {v}\r\n"));
    }
    req.push_str("\r\n");
    stream.write_all(req.as_bytes()).await?;
    stream.flush().await?;

    let mut buf = Vec::with_capacity(1024);
    let head_end = loop {
        let mut tmp = [0u8; 1024];
        let n = stream.read(&mut tmp).await?;
        if n == 0 {
            bail!("upgrade: server closed during handshake");
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(p) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break p + 4;
        }
        if buf.len() > MAX_HANDSHAKE {
            bail!("upgrade: handshake response too large");
        }
    };
    let head = String::from_utf8_lossy(&buf[..head_end]).into_owned();
    let status = head.lines().next().unwrap_or_default();
    if status.split_whitespace().nth(1) != Some("101") {
        bail!("upgrade refused: {status} (check the path and Host)");
    }
    Ok((head, buf[head_end..].to_vec()))
}

async fn http_upgrade(mut stream: BoxStream, o: &WsOpts, host: &str) -> Result<BoxStream> {
    let (_, leftover) = upgrade(&mut stream, o, host, "").await?;
    if leftover.is_empty() {
        return Ok(stream);
    }
    // Bytes that arrived with the response head go first.
    let (rd, mut wr) = tokio::io::split(stream);
    let (app, inner) = tokio::io::duplex(64 * 1024);
    let (mut ird, mut iwr) = tokio::io::split(inner);
    let mut tasks = StreamTasks::default();
    tasks.spawn(async move {
        let _ = tokio::io::copy(&mut ird, &mut wr).await;
        let _ = wr.shutdown().await;
    });
    tasks.spawn(async move {
        let _ = tokio::io::copy(&mut std::io::Cursor::new(leftover).chain(rd), &mut iwr).await;
        let _ = iwr.shutdown().await;
    });
    Ok(crate::util::keep_stream(Box::new(app), tasks))
}

/// The request head V2Ray's `http` header sends (its defaults for anything not set).
fn http_header_request(o: &WsOpts, host: &str) -> String {
    let path = if o.path.starts_with('/') { o.path.clone() } else { format!("/{}", o.path) };
    let mut head = format!("GET {path} HTTP/1.1\r\nHost: {host}\r\n");
    let has = |name: &str| o.headers.iter().any(|(k, _)| k.eq_ignore_ascii_case(name));
    for (k, v) in &o.headers {
        head.push_str(&format!("{k}: {v}\r\n"));
    }
    if !has("User-Agent") {
        head.push_str("User-Agent: Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36\r\n");
    }
    for (k, v) in [("Accept-Encoding", "gzip, deflate"), ("Connection", "keep-alive"), ("Pragma", "no-cache")] {
        if !has(k) { head.push_str(&format!("{k}: {v}\r\n")); }
    }
    head.push_str("\r\n");
    head
}

/// Sends the request head now and drops the server's response head from the first bytes read.
async fn http_header(mut stream: BoxStream, o: &WsOpts, host: &str) -> Result<BoxStream> {
    stream.write_all(http_header_request(o, host).as_bytes()).await?;
    Ok(Box::new(HeadStripped { inner: stream, head: Some(Vec::new()), pending: Vec::new() }))
}

/// Reads past one HTTP response head (up to `\r\n\r\n`) before passing bytes through.
struct HeadStripped {
    inner: BoxStream,
    /// The head read so far; `None` once it has ended.
    head: Option<Vec<u8>>,
    /// Bytes that arrived after the head, not yet handed out.
    pending: Vec<u8>,
}

impl AsyncRead for HeadStripped {
    fn poll_read(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>, buf: &mut tokio::io::ReadBuf<'_>) -> std::task::Poll<std::io::Result<()>> {
        use std::task::Poll;
        let this = &mut *self;
        loop {
            if !this.pending.is_empty() {
                let n = this.pending.len().min(buf.remaining());
                buf.put_slice(&this.pending[..n]);
                this.pending.drain(..n);
                return Poll::Ready(Ok(()));
            }
            let Some(head) = this.head.as_mut() else {
                return std::pin::Pin::new(&mut this.inner).poll_read(cx, buf);
            };
            let mut chunk = [0u8; 4096];
            let mut read = tokio::io::ReadBuf::new(&mut chunk);
            match std::pin::Pin::new(&mut this.inner).poll_read(cx, &mut read) {
                Poll::Pending => return Poll::Pending,
                Poll::Ready(Err(e)) => return Poll::Ready(Err(e)),
                Poll::Ready(Ok(())) if read.filled().is_empty() => {
                    return Poll::Ready(Err(std::io::Error::new(std::io::ErrorKind::UnexpectedEof, "http header: connection closed before the response head")));
                }
                Poll::Ready(Ok(())) => {
                    head.extend_from_slice(read.filled());
                    if let Some(end) = head.windows(4).position(|w| w == b"\r\n\r\n") {
                        if !head.starts_with(b"HTTP/1.") {
                            return Poll::Ready(Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "http header: the server did not answer with HTTP")));
                        }
                        this.pending = head.split_off(end + 4);
                        this.head = None;
                    } else if head.len() > 16 * 1024 {
                        return Poll::Ready(Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "http header: response head too long")));
                    }
                }
            }
        }
    }
}

impl tokio::io::AsyncWrite for HeadStripped {
    fn poll_write(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>, data: &[u8]) -> std::task::Poll<std::io::Result<usize>> {
        std::pin::Pin::new(&mut self.inner).poll_write(cx, data)
    }
    fn poll_flush(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

/// Performs the HTTP upgrade on `stream` and returns a byte stream carried in binary frames.
async fn websocket(mut stream: BoxStream, ws: &WsOpts, host: &str) -> Result<BoxStream> {
    let mut nonce = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut nonce);
    let key = base64::engine::general_purpose::STANDARD.encode(nonce);
    let extra = format!("Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n");
    let (head, leftover) = upgrade(&mut stream, ws, host, &extra).await?;
    let expected = accept_key(&key);
    let accepted = head.lines().any(|l| {
        l.split_once(':').is_some_and(|(k, v)| k.trim().eq_ignore_ascii_case("sec-websocket-accept") && v.trim() == expected)
    });
    if !accepted {
        bail!("websocket: bad Sec-WebSocket-Accept");
    }
    Ok(frame_stream(stream, leftover))
}

/// Bridges a WebSocket connection to a plain byte stream with two background tasks.
fn frame_stream(stream: BoxStream, leftover: Vec<u8>) -> BoxStream {
    let (rd, wr) = tokio::io::split(stream);
    let wr = Arc::new(Mutex::new(wr));
    let (app, inner) = tokio::io::duplex(64 * 1024);
    let (mut ird, mut iwr) = tokio::io::split(inner);
    let mut tasks = StreamTasks::default();

    let out = wr.clone();
    tasks.spawn(async move {
        let mut buf = vec![0u8; MAX_FRAME];
        loop {
            let n = match ird.read(&mut buf).await {
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            let mut w = out.lock().await;
            // AsyncWrite may accept a complete frame into a TLS/transport
            // buffer. Commit it before waiting for the next application write.
            if w.write_all(&encode_frame(2, &buf[..n])).await.is_err() || w.flush().await.is_err() {
                return;
            }
        }
        let mut w = out.lock().await;
        let _ = w.write_all(&encode_frame(8, &1000u16.to_be_bytes())).await;
        let _ = w.shutdown().await;
    });

    tasks.spawn(async move {
        let mut rd = std::io::Cursor::new(leftover).chain(rd);
        loop {
            match read_frame(&mut rd).await {
                Ok((0..=2, payload)) => {
                    if iwr.write_all(&payload).await.is_err() {
                        break;
                    }
                }
                Ok((9, payload)) => {
                    let mut w = wr.lock().await;
                    if w.write_all(&encode_frame(10, &payload)).await.is_err() || w.flush().await.is_err() {
                        break;
                    }
                }
                Ok((8, _)) | Err(_) => break,
                Ok(_) => {}
            }
        }
        let _ = iwr.shutdown().await;
        debug!("websocket closed");
    });
    crate::util::keep_stream(Box::new(app), tasks)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn http_header_camouflage_sends_one_request_head_and_drops_one_response_head() {
        let (client, mut server) = tokio::io::duplex(64 * 1024);
        let opts = WsOpts { path: "/video".into(), host: Some("cdn.example".into()), headers: vec![("Referer".into(), "https://cdn.example/".into())] };
        let mut stream = http_header(Box::new(client), &opts, "cdn.example").await.unwrap();
        stream.write_all(b"payload").await.unwrap();
        let mut got = Vec::new();
        while !got.ends_with(b"payload") {
            let mut chunk = [0u8; 4096];
            let n = server.read(&mut chunk).await.unwrap();
            assert!(n > 0);
            got.extend_from_slice(&chunk[..n]);
        }
        let text = String::from_utf8(got).unwrap();
        assert!(text.starts_with("GET /video HTTP/1.1\r\nHost: cdn.example\r\nReferer: https://cdn.example/\r\n"), "{text}");
        assert!(text.ends_with("\r\n\r\npayload"), "{text}");
        // The head may arrive split; the bytes after it, and later writes, pass unchanged.
        server.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r").await.unwrap();
        server.write_all(b"\n\r\nhello").await.unwrap();
        let mut answer = [0u8; 5];
        stream.read_exact(&mut answer).await.unwrap();
        assert_eq!(&answer, b"hello");
        server.write_all(b"HTTP/1.1 again").await.unwrap();
        let mut again = [0u8; 14];
        stream.read_exact(&mut again).await.unwrap();
        assert_eq!(&again, b"HTTP/1.1 again");
    }

    #[test]
    fn xhttp_padding_is_capped() {
        assert!(XhttpOpts::parse_padding("4294967295").is_err());
        assert_eq!(XhttpOpts::parse_padding("100-1000").unwrap(), (100, 1000));
    }

    #[test]
    fn anytls_client_hello_profile_sni_and_alpn() {
        for (server, sni, expected) in [
            ("proxy.example", None, Some("proxy.example")),
            ("proxy.example", Some(""), Some("proxy.example")),
            ("127.0.0.1", Some("tls.example"), Some("tls.example")),
            ("127.0.0.1", None, None),
            ("proxy.example", Some("::1"), None),
            ("[::1]", None, None),
        ] {
            for alpn in [vec![], vec![&b"h2"[..], &b"http/1.1"[..]]] {
                let (config, name) = anytls_tls_config(server, sni.map(str::to_string), true, &alpn, Some("chrome")).unwrap();
                let mut client = rustls::ClientConnection::new(config, name).unwrap();
                let mut wire = Vec::new();
                client.write_tls(&mut wire).unwrap();
                let mut acceptor = rustls::server::Acceptor::default();
                acceptor.read_tls(&mut &wire[..]).unwrap();
                let accepted = acceptor.accept().unwrap().unwrap();
                let hello = accepted.client_hello();
                assert_eq!(hello.server_name(), expected);
                assert_eq!(hello.alpn().map(|p| p.collect::<Vec<_>>()).unwrap_or_default(), alpn);
                assert_eq!(&hello.cipher_suites()[..3], &[
                    rustls::CipherSuite::TLS13_AES_128_GCM_SHA256,
                    rustls::CipherSuite::TLS13_AES_256_GCM_SHA384,
                    rustls::CipherSuite::TLS13_CHACHA20_POLY1305_SHA256,
                ]);
                assert_eq!(hello.named_groups().unwrap(), &[
                    rustls::NamedGroup::X25519, rustls::NamedGroup::secp256r1, rustls::NamedGroup::secp384r1,
                ]);
                assert!(hello.signature_schemes().contains(&rustls::SignatureScheme::RSA_PKCS1_SHA1));
                assert!(hello.signature_schemes().contains(&rustls::SignatureScheme::ECDSA_SHA1_Legacy));
            }
        }
        assert!(anytls_tls_config("proxy.example", Some("bad name".into()), true, &[], None).is_err());
        assert!(Transport::anytls("h".into(), 443, None, true, &["".into()], false, None).is_err());
    }

    #[test]
    fn imported_tls_options_offer_requested_alpn_without_replacing_the_verifier() {
        for skip in [false, true] {
            let transport = Transport::new("proxy.example".into(), 443, true, Some("tls.example".into()), skip, None).unwrap();
            let verifier = transport.tls_verifier.clone().unwrap();
            let options = TlsOptions { alpn: Some(vec!["http/1.1".into(), "h2".into()]), client_fingerprint: Some("chrome".into()) };
            let transport = transport.with_tls_options(&options).unwrap();
            assert!(Arc::ptr_eq(&verifier, transport.tls_verifier.as_ref().unwrap()));
            let (config, name) = transport.tls.unwrap();
            let mut client = rustls::ClientConnection::new(config, name).unwrap();
            let mut wire = Vec::new();
            client.write_tls(&mut wire).unwrap();
            let mut acceptor = rustls::server::Acceptor::default();
            acceptor.read_tls(&mut &wire[..]).unwrap();
            let accepted = acceptor.accept().unwrap().unwrap();
            let hello = accepted.client_hello();
            assert_eq!(hello.server_name(), Some("tls.example"));
            assert_eq!(hello.alpn().unwrap().collect::<Vec<_>>(), [b"http/1.1".as_slice(), b"h2".as_slice()]);
            assert_eq!(&hello.cipher_suites()[..3], &[
                rustls::CipherSuite::TLS13_AES_128_GCM_SHA256,
                rustls::CipherSuite::TLS13_AES_256_GCM_SHA384,
                rustls::CipherSuite::TLS13_CHACHA20_POLY1305_SHA256,
            ]);
        }
        let http2 = || Transport::http2("proxy.example".into(), 443, true, None, false).unwrap();
        assert!(http2().with_tls_options(&TlsOptions { alpn: Some(vec!["http/1.1".into()]), ..Default::default() }).is_err());
        assert!(http2().with_tls_options(&TlsOptions { alpn: Some(vec!["".into()]), ..Default::default() }).is_err());
        assert!(http2().with_tls_options(&TlsOptions { client_fingerprint: Some("firefox".into()), ..Default::default() }).is_err());
    }

    #[tokio::test]
    async fn ordinary_tls_skip_still_rejects_forged_handshake_signatures_with_a_profile() {
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            let cert = rcgen::generate_simple_self_signed(vec!["proxy.example".into()]).unwrap();
            let certified = rustls::sign::CertifiedKey::new(vec![cert.cert.der().clone()], Arc::new(InvalidSignatureKey(None)));
            let server = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
                .with_protocol_versions(&[&rustls::version::TLS13]).unwrap().with_no_client_auth()
                .with_cert_resolver(Arc::new(rustls::sign::SingleCertAndKey::from(certified)));
            let transport = Transport::new("proxy.example".into(), 443, true, None, true, None).unwrap()
                .with_tls_options(&TlsOptions { client_fingerprint: Some("chrome".into()), ..Default::default() }).unwrap();
            let (client, name) = transport.tls.unwrap();
            let (local, remote) = tokio::io::duplex(65536);
            let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(server));
            let (server, client) = tokio::join!(acceptor.accept(remote), TlsConnector::from(client).connect(name, local));
            assert!(server.is_err());
            assert!(client.is_err());
        }).await.unwrap();
    }

    // The server deliberately signs with invalid bytes, optionally using a legacy
    // SHA-1 scheme. This reaches both verifier callbacks through real TLS handshakes.
    #[derive(Debug)]
    struct InvalidSignatureKey(Option<rustls::SignatureScheme>);

    impl rustls::sign::SigningKey for InvalidSignatureKey {
        fn choose_scheme(&self, offered: &[rustls::SignatureScheme]) -> Option<Box<dyn rustls::sign::Signer>> {
            Some(Box::new(InvalidSignature(self.0.unwrap_or_else(|| *offered.iter().find(|s| matches!(s,
                rustls::SignatureScheme::ECDSA_NISTP256_SHA256)).unwrap()))))
        }
        fn algorithm(&self) -> rustls::SignatureAlgorithm {
            if self.0 == Some(rustls::SignatureScheme::RSA_PKCS1_SHA1) { rustls::SignatureAlgorithm::RSA }
            else { rustls::SignatureAlgorithm::ECDSA }
        }
    }

    #[derive(Debug)]
    struct InvalidSignature(rustls::SignatureScheme);

    impl rustls::sign::Signer for InvalidSignature {
        fn sign(&self, _: &[u8]) -> Result<Vec<u8>, rustls::Error> { Ok(vec![0; 64]) }
        fn scheme(&self) -> rustls::SignatureScheme { self.0 }
    }

    #[tokio::test]
    async fn anytls_skip_accepts_bad_handshake_signatures_and_tls12_fallback() {
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            for version in [&rustls::version::TLS12, &rustls::version::TLS13] {
                let schemes = if version == &rustls::version::TLS12 {
                    vec![None, Some(rustls::SignatureScheme::RSA_PKCS1_SHA1), Some(rustls::SignatureScheme::ECDSA_SHA1_Legacy)]
                } else { vec![None] };
                for scheme in schemes {
                    let cert = rcgen::generate_simple_self_signed(vec!["wrong-name.example".into()]).unwrap();
                    let certified = rustls::sign::CertifiedKey::new(vec![cert.cert.der().clone()], Arc::new(InvalidSignatureKey(scheme)));
                    let server = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
                        .with_protocol_versions(&[version]).unwrap().with_no_client_auth()
                        .with_cert_resolver(Arc::new(rustls::sign::SingleCertAndKey::from(certified)));
                    for skip in [true, false] {
                        let (client, name) = anytls_tls_config("127.0.0.1", None, skip, &[], Some("chrome")).unwrap();
                        let (local, remote) = tokio::io::duplex(65536);
                        let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(server.clone()));
                        let serve = async {
                            let mut tls = acceptor.accept(remote).await?;
                            assert_eq!(tls.get_ref().1.protocol_version(), Some(version.version));
                            assert!(tls.get_ref().1.server_name().is_none());
                            tls.write_all(b"ok").await?;
                            tls.flush().await
                        };
                        let connect = async {
                            let mut tls = TlsConnector::from(client).connect(name, local).await?;
                            let mut reply = [0; 2];
                            tls.read_exact(&mut reply).await?;
                            assert_eq!(&reply, b"ok");
                            Ok::<_, std::io::Error>(())
                        };
                        let (a, b) = tokio::join!(serve, connect);
                        if skip { a.unwrap(); b.unwrap(); }
                        else { assert!(a.is_err()); assert!(b.is_err()); }
                    }
                }
            }
        }).await.unwrap();
    }

    #[test]
    fn rfc6455_accept_key() {
        assert_eq!(accept_key("dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");
    }

    #[tokio::test]
    async fn frame_roundtrip() {
        for len in [0usize, 5, 125, 126, 300, 70_000] {
            let payload: Vec<u8> = (0..len).map(|i| i as u8).collect();
            let wire = encode_frame(2, &payload);
            let (op, got) = read_frame(&mut &wire[..]).await.unwrap();
            assert_eq!((op, got), (2, payload));
        }
    }

    #[test]
    fn gun_frames_roundtrip() {
        for len in [0usize, 1, 127, 128, 300, 70_000] {
            let data: Vec<u8> = (0..len).map(|i| i as u8).collect();
            let mut wire = [gun_frame(&data), gun_frame(b"next")].concat();
            let partial = wire.split_off(wire.len() - 3);
            let msgs = take_gun_messages(&mut wire).unwrap();
            assert_eq!(msgs, vec![data.clone()]);
            wire.extend(partial);
            assert_eq!(take_gun_messages(&mut wire).unwrap(), vec![b"next".to_vec()]);
            assert!(wire.is_empty());
        }
    }

    #[test]
    fn gun_rejects_oversized_headers_and_malformed_varints() {
        for len in [MAX_GRPC_MESSAGE as u32 + 1, u32::MAX] {
            let mut header = vec![0];
            header.extend_from_slice(&len.to_be_bytes());
            assert_eq!(take_gun_messages(&mut header).unwrap_err().kind(), std::io::ErrorKind::InvalidData);
            assert_eq!(header.len(), 5); // Reject before waiting for any payload.
        }
        for length in [vec![0x80; 16], vec![0xff; 16], [vec![0xff; 9], vec![1]].concat(), vec![0x80]] {
            let proto = [vec![0x0a], length].concat();
            let mut wire = vec![0];
            wire.extend_from_slice(&(proto.len() as u32).to_be_bytes());
            wire.extend(proto);
            assert_eq!(take_gun_messages(&mut wire).unwrap_err().kind(), std::io::ErrorKind::InvalidData);
        }
        let mut pending = vec![0; MAX_GRPC_PENDING];
        assert!(append_gun_chunk(&mut pending, &[0]).is_err());
        assert_eq!(pending.len(), MAX_GRPC_PENDING); // Check before extending.
    }

    #[test]
    fn gun_receive_limit_allows_fragmented_and_coalesced_messages() {
        let payload = vec![b'x'; MAX_GRPC_MESSAGE - 4]; // tag + three-byte varint
        let frame = gun_frame(&payload);
        assert_eq!(frame.len(), MAX_GRPC_MESSAGE + 5);
        let wire = [frame, gun_frame(b"next")].concat();
        for fragment in [1, MAX_FRAME - 1, MAX_FRAME] {
            let mut pending = Vec::new();
            let mut received = Vec::new();
            for chunk in wire.chunks(fragment) {
                received.extend(append_gun_chunk(&mut pending, chunk).unwrap());
                assert!(pending.len() <= MAX_GRPC_MESSAGE + 5);
            }
            assert_eq!(received, [payload.clone(), b"next".to_vec()]);
            assert!(pending.is_empty());
        }
    }

    #[tokio::test]
    async fn dropping_h2_adapters_closes_silent_transport() {
        use std::time::Duration;
        for headers in [false, true] {
            for mode in [None, Some(XhttpMode::PacketUp), Some(XhttpMode::StreamUp), Some(XhttpMode::StreamOne)] {
                tokio::time::timeout(Duration::from_secs(2), async {
                    let (local, remote) = tokio::io::duplex(4096);
                    let (dropped, drop_seen) = tokio::sync::oneshot::channel::<()>();
                    let local = crate::util::keep_stream(Box::new(local), dropped);
                    let (seen, mut requests) = tokio::sync::mpsc::unbounded_channel();
                    let server = tokio::spawn(async move {
                        // Never read uploads or grant stream credit. Retain both
                        // responses and requests so the peer stays open and silent.
                        let mut connection = h2::server::Builder::new().initial_window_size(0)
                            .handshake::<_, bytes::Bytes>(remote).await.unwrap();
                        let (mut reqs, mut replies, mut bodies) = (Vec::new(), Vec::new(), Vec::new());
                        while let Some(Ok((req, mut reply))) = connection.accept().await {
                            reqs.push(req);
                            if headers {
                                bodies.push(reply.send_response(http::Response::new(()), false).unwrap());
                            } else {
                                replies.push(reply);
                            }
                            let _ = seen.send(());
                        }
                    });
                    let mut app = if let Some(mode) = mode {
                        xhttp(local, &XhttpOpts { mode, padding: (0, 0), ..Default::default() }, "proxy.test", false, false).await.unwrap()
                    } else {
                        grpc(local, "gun", "proxy.test", false).await.unwrap()
                    };
                    let count = if mode == Some(XhttpMode::StreamUp) { 2 } else { 1 };
                    for _ in 0..count { requests.recv().await.unwrap(); }
                    // Exercise upload capacity waits (or packet-up's POST wait)
                    // while downlink waits for response headers or body DATA.
                    app.write_all(b"upload").await.unwrap();
                    tokio::task::yield_now().await;
                    drop(app);
                    assert!(drop_seen.await.is_err(), "adapter {mode:?}, headers={headers} retained transport");
                    server.abort();
                }).await.unwrap();
            }
        }
    }

    #[tokio::test]
    async fn failed_h2_adapter_setup_drops_connection_driver() {
        let (local, remote) = tokio::io::duplex(4096);
        let (dropped, drop_seen) = tokio::sync::oneshot::channel::<()>();
        let local = crate::util::keep_stream(Box::new(local), dropped);
        assert!(grpc(local, "gun", "bad host", false).await.is_err());
        tokio::time::timeout(std::time::Duration::from_secs(1), drop_seen).await.unwrap().unwrap_err();
        drop(remote);
    }

    #[tokio::test]
    async fn dropping_upgrade_with_buffered_bytes_releases_the_transport() {
        let (raw, mut peer) = tokio::io::duplex(4096);
        let (owner, released) = tokio::sync::oneshot::channel::<()>();
        let raw = crate::util::keep_stream(Box::new(raw), owner);
        let server = tokio::spawn(async move {
            let mut head = Vec::new();
            while !head.ends_with(b"\r\n\r\n") { head.push(peer.read_u8().await.unwrap()); }
            peer.write_all(b"HTTP/1.1 101 Switching Protocols\r\n\r\nleftover").await.unwrap();
            peer
        });
        let mut app = http_upgrade(raw, &WsOpts::default(), "host.example").await.unwrap();
        let _silent_peer = server.await.unwrap();
        let mut bytes = [0; 8];
        app.read_exact(&mut bytes).await.unwrap();
        assert_eq!(&bytes, b"leftover");
        drop(app);
        tokio::time::timeout(std::time::Duration::from_secs(1), released).await.unwrap().unwrap_err();
    }

    #[tokio::test]
    async fn websocket_commits_short_data_and_pong_over_a_buffered_wire() {
        for ping in [false, true] {
            let (local, mut peer) = tokio::io::duplex(4096);
            let buffered = tokio::io::BufStream::new(local);
            let mut app = frame_stream(Box::new(buffered), Vec::new());
            if ping {
                // A server Ping is unmasked; the client must flush its Pong even
                // when the application has nothing to write.
                peer.write_all(b"\x89\x03hey").await.unwrap();
            } else {
                app.write_all(b"hey").await.unwrap();
                app.flush().await.unwrap();
            }
            let (opcode, payload) = tokio::time::timeout(
                std::time::Duration::from_secs(1), read_frame(&mut peer)
            ).await.expect("a complete WebSocket frame must reach the peer without another application write").unwrap();
            assert_eq!(opcode, if ping { 10 } else { 2 });
            assert_eq!(payload, b"hey");
        }
    }

    #[tokio::test]
    async fn dropping_websocket_cancels_silent_reader_and_blocked_writer() {
        for blocked_write in [false, true] {
            let (local, _silent_remote) = tokio::io::duplex(1);
            let (dropped, drop_seen) = tokio::sync::oneshot::channel::<()>();
            let local = crate::util::keep_stream(Box::new(local), dropped);
            let mut app = frame_stream(local, Vec::new());
            if blocked_write {
                app.write_all(b"upload").await.unwrap();
            } else {
                // A write half-close must still allow a response until full drop.
                app.shutdown().await.unwrap();
            }
            tokio::task::yield_now().await;
            drop(app);
            tokio::time::timeout(std::time::Duration::from_secs(1), drop_seen).await.unwrap().unwrap_err();
        }
    }

    #[test]
    fn xhttp_helpers() {
        assert_eq!(xhttp_base("xh"), ("/xh/".to_string(), String::new()));
        assert_eq!(xhttp_base("/xh/?ed=1"), ("/xh/".to_string(), "ed=1".to_string()));
        assert_eq!(XhttpOpts::parse_padding("100-1000").unwrap(), (100, 1000));
        assert_eq!(XhttpOpts::parse_padding("64").unwrap(), (64, 64));
        assert!(XhttpOpts::parse_padding("9-1").is_err());
        assert_eq!(XhttpMode::parse("stream-up").unwrap().as_str(), "stream-up");
        let id = random_uuid();
        assert_eq!((id.len(), &id[14..15]), (36, "4"));
    }

    #[test]
    fn ini_headers() {
        let o = WsOpts::from_params(Some("/ray".into()), Some("Host:\"cdn.example.com\"|User-Agent:x".into()));
        assert_eq!(o.path, "/ray");
        assert_eq!(o.host.as_deref(), Some("cdn.example.com"));
        assert_eq!(o.headers, vec![("User-Agent".to_string(), "x".to_string())]);
    }
}

// A relay supplies the connection to the next proxy server. The scope is local
// to one handshake and consumes that stream exactly once, never a direct fallback.
tokio::task_local! {
    static RELAY_WIRE: parking_lot::Mutex<Option<BoxStream>>;
}

pub async fn dial_stream(server: &str, port: u16) -> Result<BoxStream> {
    match RELAY_WIRE.try_with(|wire| wire.lock().take()) {
        Ok(Some(stream)) => Ok(stream),
        Ok(None) => bail!("relay transport attempted a second direct connection"),
        Err(_) => Ok(Box::new(crate::util::connect_proxy_tcp(server, port).await?)),
    }
}

/// Consume a relay wire synchronously before spawning protocol workers.
pub(crate) fn take_relay_stream() -> Result<BoxStream> {
    RELAY_WIRE.try_with(|wire| wire.lock().take())
        .ok().flatten().ok_or_else(|| anyhow::anyhow!("relay transport has no supplied connection"))
}

pub fn supplied() -> bool { RELAY_WIRE.try_with(|_| ()).is_ok() }

pub async fn through<T, F: std::future::Future<Output = Result<T>>>(wire: BoxStream, handshake: F) -> Result<T> {
    RELAY_WIRE.scope(parking_lot::Mutex::new(Some(wire)), async {
        let result = handshake.await?;
        if RELAY_WIRE.with(|wire| wire.lock().is_some()) { bail!("relay handshake did not use the supplied connection"); }
        Ok(result)
    }).await
}

#[cfg(test)]
mod h2_tests {
    use super::*;

    /// A V2Ray HTTP/2 transport endpoint: one PUT whose body it echoes back, upper-cased.
    async fn v2ray_h2(wire: BoxStream, seen: tokio::sync::oneshot::Sender<(String, String, String)>) {
        let mut conn = h2::server::handshake(wire).await.unwrap();
        let (request, mut respond) = conn.accept().await.unwrap().unwrap();
        tokio::spawn(async move { while conn.accept().await.is_some() {} });
        let _ = seen.send((request.method().to_string(), request.uri().path().to_string(), request.uri().authority().unwrap().to_string()));
        let mut send = respond.send_response(http::Response::builder().status(200).body(()).unwrap(), false).unwrap();
        let mut body = request.into_body();
        while let Some(chunk) = body.data().await {
            let chunk = chunk.unwrap();
            let _ = body.flow_control().release_capacity(chunk.len());
            send.send_data(bytes::Bytes::from(chunk.to_ascii_uppercase()), false).unwrap();
        }
        send.send_data(bytes::Bytes::new(), true).unwrap();
    }

    #[tokio::test]
    async fn the_stream_rides_one_put_request_to_a_listed_host() {
        let (wires, mut incoming) = tokio::sync::mpsc::unbounded_channel();
        let layer = Layer::H2(H2Opts { path: "/tunnel".into(), hosts: vec!["a.example".into(), "b.example".into()] });
        let transport = Transport::new("server.example".into(), 443, false, None, false, Some(layer)).unwrap().with_test_wire(wires);
        let (seen_tx, seen) = tokio::sync::oneshot::channel();
        tokio::spawn(async move { v2ray_h2(incoming.recv().await.unwrap(), seen_tx).await });
        let mut stream = transport.connect().await.unwrap();
        stream.write_all(b"hello over h2").await.unwrap();
        let mut reply = [0u8; 13];
        stream.read_exact(&mut reply).await.unwrap();
        assert_eq!(&reply, b"HELLO OVER H2");
        let (method, path, authority) = seen.await.unwrap();
        assert_eq!((method.as_str(), path.as_str()), ("PUT", "/tunnel"));
        assert!(["a.example", "b.example"].contains(&authority.as_str()), "{authority}");
    }

    #[test]
    fn every_way_of_writing_it_reads_the_same() {
        let (_, line) = crate::config::parse_proxy("V = vmess, h.example, 443, username=11111111-1111-1111-1111-111111111111, tls=true, h2=true, h2-path=/p, h2-host=a.example|b.example").unwrap();
        let (_, again) = crate::config::parse_proxy(&line.to_line("V")).unwrap();
        assert_eq!(format!("{line:?}"), format!("{again:?}"));
        let yaml = "proxies:\n  - {name: V, type: vmess, server: h.example, port: 443, uuid: 11111111-1111-1111-1111-111111111111, alterId: 0, cipher: auto, tls: true, network: h2, h2-opts: {host: [a.example, b.example], path: /p}}\n";
        let (nodes, skipped) = crate::yaml_nodes::parse(yaml).unwrap();
        assert!(skipped.is_empty(), "{skipped:?}");
        assert!(format!("{:?}", nodes[0].1).contains("H2(H2Opts { path: \"/p\", hosts: [\"a.example\", \"b.example\"] })"), "{:?}", nodes[0].1);
        let link = "vless://11111111-1111-1111-1111-111111111111@h.example:443?security=tls&type=http&path=%2Fp&host=a.example%2Cb.example#V";
        let (_, def) = crate::subscription::parse_link(link).unwrap();
        assert!(format!("{def:?}").contains("H2(H2Opts { path: \"/p\", hosts: [\"a.example\", \"b.example\"] })"), "{def:?}");
    }
}

