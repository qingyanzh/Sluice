//! HTTPS decryption (`[MITM]`) and the HTTP engine that applies [`rewrite`](crate::rewrite)s.
//!
//! A flow to a matching `hostname` is answered with a leaf certificate signed on the fly by
//! the configured CA, then served as HTTP/1.1 or HTTP/2 (per ALPN). Every request is routed
//! on its own, with its full URL for URL-REGEX rules, and sent upstream over a TLS
//! connection of its own that verifies the real server (unless `skip-server-cert-verify`).
//!
//! ```text
//! [MITM]
//! hostname = *.example.com, example.com, -skip.example.com
//! ca-p12 = <base64 PKCS#12, or a path to one>
//! ca-passphrase = secret
//! # or PEM files; with neither, the CA from `sluice mitm gen-ca` is used
//! ca-cert = /path/ca.crt
//! ca-key = /path/ca.key
//! skip-server-cert-verify = false
//! h2 = true
//! ```

use parking_lot::Mutex;
use std::collections::HashMap;
#[cfg(test)]
use std::convert::Infallible;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context as TaskCx, Poll};

use anyhow::{anyhow, bail, Context, Result};
use base64::Engine;
use bytes::Bytes;
use http::header::{self, HeaderMap, HeaderValue};
use http::{Request, Response, StatusCode, Uri, Version};
use http_body_util::{combinators::BoxBody, BodyExt, Empty, Full};
use hyper::body::{Body as _, Incoming};
use hyper_util::rt::{TokioExecutor, TokioIo};
use log::debug;
use rcgen::{BasicConstraints, CertificateParams, DistinguishedName, DnType, ExtendedKeyUsagePurpose, IsCa, KeyPair, KeyUsagePurpose, SanType};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use rustls::ServerConfig;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::sync::oneshot;
use tokio::time::{Duration, Instant};

use crate::rewrite::{Rewrites, UrlOutcome};
use crate::router::Router;
use crate::rule::{ConnInfo, Proto};
use crate::util::{AsyncStream, BoxStream, Host, Target};

type Body = BoxBody<Bytes, hyper::Error>;

mod ca;
mod http3;
mod preview;
pub mod quic_sni;
pub(crate) mod scripts;
mod session;
pub use preview::{preview, Sample};

pub use ca::{default_dir, gen_ca, Ca};
use ca::{expand, key_exposure};
pub use http3::serve as serve_quic;
use session::{full, Session};

#[derive(Debug, Clone, Default)]
pub struct MitmConfig {
    pub hostnames: Vec<String>,
    pub ca_p12: Option<String>,
    pub ca_passphrase: Option<String>,
    pub ca_cert: Option<String>,
    pub ca_key: Option<String>,
    pub skip_server_cert_verify: bool,
    /// Offer HTTP/2 to decrypted clients.
    pub h2: bool,
    /// `enable = false` keeps the host list but decrypts nothing. Stored inverted so
    /// `Default` (and every config without the key) leaves MITM on.
    pub disabled: bool,
    /// `http-capture = true`: plain HTTP requests go through the HTTP engine, so their
    /// headers and bodies are recorded even without rewrites or decryption.
    pub http_capture: bool,
}

impl MitmConfig {
    pub fn set(&mut self, k: &str, v: &str) {
        let flag = || matches!(v, "true" | "1");
        match k {
            "hostname" => self.hostnames = v.split(',').map(str::trim).filter(|s| !s.is_empty()).map(String::from).collect(),
            "ca-p12" => self.ca_p12 = Some(v.to_string()),
            "ca-passphrase" => self.ca_passphrase = Some(v.to_string()),
            "ca-cert" => self.ca_cert = Some(v.to_string()),
            "ca-key" => self.ca_key = Some(v.to_string()),
            "skip-server-cert-verify" => self.skip_server_cert_verify = flag(),
            "h2" => self.h2 = flag(),
            "enable" => self.disabled = !flag(),
            "http-capture" => self.http_capture = flag(),
            _ => {}
        }
    }
}

impl MitmConfig {
    pub fn new() -> Self {
        MitmConfig { h2: true, ..Default::default() }
    }
}

/// One `hostname` entry: a glob (`*` wildcard) or a kind of host (`<ip-address>`), with an
/// optional `:port` (default 443; `:0` is every port).
#[derive(Debug, Clone)]
struct HostPat {
    glob: String,
    port: Option<u16>,
}

impl HostPat {
    fn parse(s: &str) -> Self {
        match s.rsplit_once(':') {
            Some((h, p)) if p.parse::<u16>().is_ok() => HostPat { glob: h.to_ascii_lowercase(), port: p.parse().ok() },
            _ => HostPat { glob: s.to_ascii_lowercase(), port: None },
        }
    }

    fn matches(&self, host: &str, port: u16) -> bool {
        // Without a port an entry covers 443; an exclusion covers any port.
        let form = || crate::rule::HostnameType::of(&crate::util::Target::new(host, port).host);
        use crate::rule::HostnameType::{Ipv4, Ipv6, Simple};
        self.port.is_none_or(|p| p == port || p == 0)
            && match self.glob.as_str() {
                "<ip-address>" => matches!(form(), Ipv4 | Ipv6),
                "<ipv4-address>" => form() == Ipv4,
                "<ipv6-address>" => form() == Ipv6,
                "<simple-hostname>" => form() == Simple,
                pattern => glob(pattern, host),
            }
    }
}

fn glob(pat: &str, s: &str) -> bool {
    let (p, s) = (pat.as_bytes(), s.as_bytes());
    let (mut pi, mut si, mut star, mut mark) = (0, 0, None, 0);
    while si < s.len() {
        if pi < p.len() && (p[pi] == s[si] || p[pi] == b'?') {
            pi += 1;
            si += 1;
        } else if pi < p.len() && p[pi] == b'*' {
            star = Some(pi);
            mark = si;
            pi += 1;
        } else if let Some(st) = star {
            pi = st + 1;
            mark += 1;
            si = mark;
        } else {
            return false;
        }
    }
    p[pi..].iter().all(|&c| c == b'*')
}

pub struct Mitm {
    include: Vec<HostPat>,
    exclude: Vec<HostPat>,
    ca: Ca,
    leaf_key: KeyPair,
    certs: Mutex<HashMap<String, Arc<ServerConfig>>>,
    pub skip_verify: bool,
    h2: bool,
}

impl Mitm {
    /// `None` when no hostnames are listed.
    pub fn new(cfg: &MitmConfig) -> Result<Option<Self>> {
        if cfg.hostnames.is_empty() || cfg.disabled {
            crate::capability::set("mitm", "off", "");
            return Ok(None);
        }
        let mitm = Ca::load(cfg).and_then(|ca| Self::with_ca(cfg, ca));
        match &mitm {
            Ok(_) => {
                let exposed = cfg
                    .ca_p12
                    .is_none()
                    .then(|| {
                        let key = cfg.ca_key.as_deref().map(expand).unwrap_or_else(|| default_dir().map(|d| d.join("ca.key")));
                        key.ok().and_then(|k| key_exposure(&k))
                    })
                    .flatten();
                match exposed {
                    Some(problem) => crate::capability::set("mitm", "error", format!("CA key exposed: {problem}")),
                    None => crate::capability::set("mitm", "ready", format!("{} host patterns", cfg.hostnames.len())),
                }
            }
            Err(e) => crate::capability::set("mitm", "error", format!("{e:#}")),
        }
        Ok(Some(mitm?))
    }

    pub fn with_ca(cfg: &MitmConfig, ca: Ca) -> Result<Self> {
        let (exclude, include): (Vec<_>, Vec<_>) = cfg.hostnames.iter().partition(|h| h.starts_with('-'));
        Ok(Mitm {
            include: include.iter().map(|h| HostPat::parse(h)).collect(),
            exclude: exclude.iter().map(|h| HostPat { port: None, ..HostPat::parse(&h[1..]) }).collect(),
            ca,
            leaf_key: KeyPair::generate_for(&rcgen::PKCS_ECDSA_P256_SHA256)?,
            certs: Mutex::new(HashMap::new()),
            skip_verify: cfg.skip_server_cert_verify,
            h2: cfg.h2,
        })
    }

    pub fn matches(&self, host: &str, port: u16) -> bool {
        let host = host.to_ascii_lowercase();
        let on = |p: &HostPat| p.matches(&host, port) && (p.port.is_some() || port == 443);
        !self.exclude.iter().any(|p| p.matches(&host, port)) && self.include.iter().any(on)
    }

    pub fn may_match_port(&self, port: u16) -> bool {
        self.include.iter().map(|p| p.port.unwrap_or(443)).any(|own| own == port || own == 0)
    }

    /// TLS server config presenting a leaf for `host`, cached per host.
    pub fn server_config(&self, host: &str) -> Result<Arc<ServerConfig>> {
        if let Some(c) = self.certs.lock().get(host) {
            return Ok(c.clone());
        }
        let leaf = self.ca.leaf(host, &self.leaf_key)?;
        let key = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(self.leaf_key.serialize_der()));
        let mut cfg = ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()?
            .with_no_client_auth()
            .with_single_cert(vec![leaf, self.ca.cert_der.clone()], key)?;
        cfg.alpn_protocols = if self.h2 { vec![b"h2".to_vec(), b"http/1.1".to_vec()] } else { vec![b"http/1.1".to_vec()] };
        let cfg = Arc::new(cfg);
        let mut certs = self.certs.lock();
        if certs.len() > 1024 {
            certs.clear();
        }
        certs.insert(host.to_string(), cfg.clone());
        Ok(cfg)
    }

    pub(crate) fn quic_server_config(&self, host: &str) -> Result<quinn::ServerConfig> {
        let mut tls = (*self.server_config(host)?).clone();
        tls.alpn_protocols = vec![b"h3".to_vec()];
        let crypto = quinn::crypto::rustls::QuicServerConfig::try_from(tls)?;
        let mut config = quinn::ServerConfig::with_crypto(Arc::new(crypto));
        let mut transport = quinn::TransportConfig::default();
        transport.max_idle_timeout(Some(std::time::Duration::from_secs(60).try_into()?));
        // A TUN flow cannot fragment arbitrary UDP replies. 1200-byte QUIC
        // datagrams fit both IP families at the supported 1280-byte minimum MTU.
        transport.mtu_discovery_config(None);
        config.transport = Arc::new(transport);
        Ok(config)
    }
}

/// Read only the bounded ClientHello needed for SNI. No TLS response is sent;
/// callers replay every consumed byte when the name is excluded or absent.
pub async fn sniff_tls<S: AsyncRead + Unpin>(stream: &mut S) -> (Vec<u8>, Option<String>) {
    sniff_tcp_name(stream, true, false).await
}

pub(crate) async fn sniff_tcp_name<S: AsyncRead + Unpin>(stream: &mut S, tls: bool, http: bool) -> (Vec<u8>, Option<String>) {
    use tokio::io::AsyncReadExt;
    let mut bytes = Vec::new();
    let sniff = async {
        let mut acceptor = rustls::server::Acceptor::default();
        let mut buffer = [0u8; 4096];
        while bytes.len() < 65536 {
            let available = buffer.len().min(65536 - bytes.len());
            let count = stream.read(&mut buffer[..available]).await.ok()?;
            if count == 0 {
                return None;
            }
            bytes.extend_from_slice(&buffer[..count]);
            if bytes[0] != 22 && bytes[0] & 0xC0 == 0 && bytes.len() < 20 {
                // A fragmented STUN header must be classified before opening its upstream.
                // Once there are 8 bytes the magic cookie decides whether to keep reading.
                if bytes.len() < 8 || bytes[4..8] == [0x21, 0x12, 0xA4, 0x42] {
                    continue;
                }
            }
            if bytes[0] != 22 {
                if !http || !bytes[0].is_ascii_uppercase() {
                    return None;
                }
                if let Some(end) = bytes.windows(4).position(|window| window == b"\r\n\r\n") {
                    let headers = std::str::from_utf8(&bytes[..end]).ok()?;
                    let mut lines = headers.split("\r\n");
                    if !lines.next()?.contains(" HTTP/1.") {
                        return None;
                    }
                    let host = lines.find_map(|line| {
                        let (key, value) = line.split_once(':')?;
                        key.eq_ignore_ascii_case("host").then(|| value.trim())
                    })?;
                    let target = Target::parse_authority(host, 80).ok()?;
                    return match target.host {
                        crate::util::Host::Domain(name) => Some(name),
                        _ => None,
                    };
                }
                if bytes.len() > 16 * 1024 {
                    return None;
                }
                continue;
            }
            if !tls {
                return None;
            }
            let mut input = std::io::Cursor::new(&buffer[..count]);
            acceptor.read_tls(&mut input).ok()?;
            match acceptor.accept() {
                Ok(Some(hello)) => return hello.client_hello().server_name().map(String::from),
                Ok(None) => {}
                Err(_) => return None,
            }
        }
        None
    };
    let name = tokio::time::timeout(std::time::Duration::from_secs(3), sniff).await.ok().flatten();
    (bytes, name)
}

/// How an inbound should treat a TCP flow to `target`, before plain relaying.
pub enum Intercept {
    Tls,
    PlainHttp,
}

pub fn intercept_for(router: &Router, target: &Target) -> Option<Intercept> {
    if crate::script::internal() {
        return None;
    }
    if router.mitm().is_some_and(|m| m.matches(&target.host_str(), target.port)) {
        return Some(Intercept::Tls);
    }
    (target.port == 80 && (!router.rewrites().is_empty() || router.scripts.has_http() || router.http_capture())).then_some(Intercept::PlainHttp)
}

/// Decrypts a client's TLS to `target` and serves its HTTP requests.
pub async fn serve_tls<S: AsyncStream + 'static>(stream: S, router: Arc<Router>, target: Target, base: ConnInfo) -> Result<()> {
    let mitm = router.mitm().cloned().ok_or_else(|| anyhow!("MITM is off"))?;
    let tls = tokio_rustls::TlsAcceptor::from(mitm.server_config(&target.host_str())?).accept(stream).await.context("MITM TLS handshake")?;
    let h2 = tls.get_ref().1.alpn_protocol() == Some(b"h2");
    let session = Arc::new(Session::new(router, base, "https", target));
    serve_http(TokioIo::new(tls), session, h2).await
}

/// Sends a request a person wrote in the panel.
pub async fn send(router: Arc<Router>, method: &str, url: &str, headers: &[(String, String)], body: Vec<u8>) -> Result<crate::conns::HttpExchange> {
    let uri: http::Uri = url.parse().context("address")?;
    let https = match uri.scheme_str() {
        Some("https") => true,
        Some("http") => false,
        _ => bail!("an address starts with http:// or https://"),
    };
    let host = uri.host().ok_or_else(|| anyhow!("the address names no host"))?.trim_start_matches('[').trim_end_matches(']');
    let target = Target::new(host, uri.port_u16().unwrap_or(if https { 443 } else { 80 }));
    let mut request = Request::builder().method(method).uri(uri).body(()).context("request")?;
    *request.headers_mut() = crate::breakpoint::header_map(headers)?;
    let request = session::with_body(request, body);
    let session = Session::new(router, ConnInfo::new(Proto::Http, None, None, 0), if https { "https" } else { "http" }, target);
    Ok(session.send_once(request, SEND_MAX).await)
}

/// What is read of the answer to `send`: more than the inspector keeps.
const SEND_MAX: usize = 64 << 20;

/// Serves plain HTTP from a client (a proxy client, or a TUN flow to port 80); `pre` is what
/// was already read from it.
pub async fn serve_plain<S: AsyncStream + 'static>(stream: S, pre: Vec<u8>, router: Arc<Router>, target: Target, base: ConnInfo) -> Result<()> {
    let session = Arc::new(Session::new(router, base, "http", target));
    serve_http(TokioIo::new(Prefixed::new(pre, stream)), session, false).await
}

async fn serve_http<I>(io: I, session: Arc<Session>, h2: bool) -> Result<()>
where
    I: hyper::rt::Read + hyper::rt::Write + Unpin + Send + 'static,
{
    let svc = hyper::service::service_fn(move |req| {
        let s = session.clone();
        async move { s.handle(req.map(|body: Incoming| body.boxed())).await }
    });
    if h2 {
        hyper::server::conn::http2::Builder::new(TokioExecutor::new()).serve_connection(io, svc).await?;
    } else {
        hyper::server::conn::http1::Builder::new().serve_connection(io, svc).with_upgrades().await?;
    }
    Ok(())
}

/// A stream that first yields bytes already read from it.
pub struct Prefixed<S> {
    pre: Vec<u8>,
    pos: usize,
    inner: S,
}

impl<S> Prefixed<S> {
    pub fn new(pre: Vec<u8>, inner: S) -> Self {
        Prefixed { pre, pos: 0, inner }
    }
}

impl<S: AsyncRead + Unpin> AsyncRead for Prefixed<S> {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut TaskCx<'_>, buf: &mut ReadBuf<'_>) -> Poll<std::io::Result<()>> {
        if self.pos < self.pre.len() {
            let n = (self.pre.len() - self.pos).min(buf.remaining());
            let pos = self.pos;
            buf.put_slice(&self.pre[pos..pos + n]);
            self.pos += n;
            return Poll::Ready(Ok(()));
        }
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for Prefixed<S> {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut TaskCx<'_>, buf: &[u8]) -> Poll<std::io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut TaskCx<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut TaskCx<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests;
