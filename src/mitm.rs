//! HTTPS decryption (`[MITM]`) and the HTTP engine that applies [`rewrite`](crate::rewrite)s.
//!
//! A flow to a matching `hostname` is answered with a leaf certificate signed on the fly by
//! the configured CA, then served as HTTP/1.1 or HTTP/2 (per ALPN). Every request is routed
//! on its own, with its full URL for URL-REGEX rules, and sent upstream over a fresh TLS
//! connection that verifies the real server (unless `skip-server-cert-verify`).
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

use std::collections::HashMap;
#[cfg(test)]
use std::convert::Infallible;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;
use parking_lot::Mutex;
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

#[path = "mitm_h3.rs"]
mod http3;
#[path = "mitm_script.rs"]
mod scripts;
pub use http3::serve as serve_quic;
#[path = "quic_sni.rs"]
pub mod quic_sni;

/// Largest body buffered for a `[Body Rewrite]`; bigger ones pass through unchanged.
const MAX_REWRITE_BODY: usize = 8 * 1024 * 1024;
const RESPONSE_HEADER_TIMEOUT: Duration = Duration::from_secs(30);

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

/// Where `sluice mitm gen-ca` keeps its CA.
/// `~/Library/Application Support/Sluice` of the profile's owner (see
/// [`crate::resource_cache::user_home`]): the same folder for the user's core and the
/// helper's root core, which has no `HOME`.
pub fn default_dir() -> Result<PathBuf> {
    Ok(crate::resource_cache::user_home().context("find the home folder for the MITM CA")?.join("Library/Application Support/Sluice"))
}

fn expand(p: &str) -> Result<PathBuf> {
    crate::resource_cache::profile_path(p).with_context(|| format!("resolve MITM path {p}"))
}

pub struct Ca {
    cert_der: CertificateDer<'static>,
    issuer: rcgen::Certificate,
    key: KeyPair,
}

impl Ca {
    /// A new self-signed CA: `(cert_pem, key_pem)`.
    pub fn generate() -> Result<(String, String)> {
        let key = KeyPair::generate_for(&rcgen::PKCS_ECDSA_P256_SHA256)?;
        let mut p = CertificateParams::default();
        let mut dn = DistinguishedName::new();
        let tag = hex::encode(rand::random::<[u8; 3]>()).to_uppercase();
        dn.push(DnType::CommonName, format!("Sluice MITM CA {tag}"));
        dn.push(DnType::OrganizationName, "Sluice");
        p.distinguished_name = dn;
        p.is_ca = IsCa::Ca(BasicConstraints::Constrained(0));
        p.key_usages = vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::CrlSign, KeyUsagePurpose::DigitalSignature];
        let now = time::OffsetDateTime::now_utc();
        p.not_before = now - time::Duration::days(1);
        p.not_after = now + time::Duration::days(3650);
        let cert = p.self_signed(&key)?;
        Ok((cert.pem(), key.serialize_pem()))
    }

    fn from_parts(cert_der: CertificateDer<'static>, key: KeyPair) -> Result<Self> {
        let params = CertificateParams::from_ca_cert_der(&cert_der).context("parse CA certificate")?;
        // Re-signed only to serve as the issuer: subject and key are what leaves refer to.
        let issuer = params.self_signed(&key)?;
        Ok(Ca { cert_der, issuer, key })
    }

    pub fn from_pem(cert_pem: &str, key_pem: &str) -> Result<Self> {
        let der = pem_block(cert_pem, "CERTIFICATE")?;
        Self::from_parts(CertificateDer::from(der), KeyPair::from_pem(key_pem).context("parse CA key")?)
    }

    pub fn from_p12(data: &[u8], pass: &str) -> Result<Self> {
        let ks = p12_keystore::KeyStore::from_pkcs12(data, pass).map_err(|e| anyhow!("read PKCS#12: {e}"))?;
        let chain = ks
            .entries()
            .find_map(|(_, e)| match e {
                p12_keystore::KeyStoreEntry::PrivateKeyChain(c) => Some(c.clone()),
                _ => None,
            })
            .ok_or_else(|| anyhow!("PKCS#12 has no private key"))?;
        let cert = chain.chain().first().ok_or_else(|| anyhow!("PKCS#12 has no certificate"))?;
        let key = KeyPair::try_from(chain.key()).context("parse PKCS#12 key")?;
        Self::from_parts(CertificateDer::from(cert.as_der().to_vec()), key)
    }

    pub fn load(cfg: &MitmConfig) -> Result<Self> {
        if let Some(p12) = &cfg.ca_p12 {
            let path = expand(p12)?;
            let data = if path.is_file() { std::fs::read(&path)? } else { p12.as_bytes().to_vec() };
            let text = String::from_utf8_lossy(&data);
            let compact: String = text.chars().filter(|c| !c.is_whitespace()).collect();
            let der = base64::engine::general_purpose::STANDARD.decode(&compact).unwrap_or(data);
            return Self::from_p12(&der, cfg.ca_passphrase.as_deref().unwrap_or("")).context("ca-p12");
        }
        let dir = default_dir()?;
        let cert = match cfg.ca_cert.as_deref() { Some(p) => expand(p)?, None => dir.join("ca.crt") };
        let key = match cfg.ca_key.as_deref() { Some(p) => expand(p)?, None => dir.join("ca.key") };
        let read = |p: &Path| {
            std::fs::read_to_string(p)
                .with_context(|| format!("read MITM CA {} (create one with `sluice mitm gen-ca`, or set ca-p12)", p.display()))
        };
        if let Some(problem) = key_exposure(&key) { log::warn!("MITM CA: {problem}"); }
        Self::from_pem(&read(&cert)?, &read(&key)?)
    }

    /// A leaf for `host` signed by this CA, carrying `key`'s public key.
    pub fn leaf(&self, host: &str, key: &KeyPair) -> Result<CertificateDer<'static>> {
        let mut p = CertificateParams::default();
        let mut dn = DistinguishedName::new();
        dn.push(DnType::CommonName, host);
        p.distinguished_name = dn;
        p.subject_alt_names = vec![match host.parse::<std::net::IpAddr>() {
            Ok(ip) => SanType::IpAddress(ip),
            Err(_) => SanType::DnsName(host.try_into()?),
        }];
        p.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
        p.key_usages = vec![KeyUsagePurpose::DigitalSignature, KeyUsagePurpose::KeyEncipherment];
        p.use_authority_key_identifier_extension = true;
        let now = time::OffsetDateTime::now_utc();
        p.not_before = now - time::Duration::days(1);
        // Apple rejects TLS leaves valid for more than 398 days.
        p.not_after = now + time::Duration::days(365);
        p.serial_number = Some(rcgen::SerialNumber::from_slice(&rand::random::<[u8; 16]>()[..]));
        Ok(p.signed_by(key, &self.issuer, &self.key)?.der().clone())
    }
}

fn pem_block(pem: &str, label: &str) -> Result<Vec<u8>> {
    let begin = format!("-----BEGIN {label}-----");
    let end = format!("-----END {label}-----");
    let start = pem.find(&begin).ok_or_else(|| anyhow!("no {label} in PEM"))? + begin.len();
    let stop = pem[start..].find(&end).ok_or_else(|| anyhow!("unterminated {label} PEM"))? + start;
    let b64: String = pem[start..stop].chars().filter(|c| !c.is_whitespace()).collect();
    Ok(base64::engine::general_purpose::STANDARD.decode(b64)?)
}

/// `sluice mitm gen-ca`: writes `ca.crt` / `ca.key` to [`default_dir`] and prints how to trust it.
pub fn gen_ca(force: bool) -> Result<()> {
    let dir = default_dir()?;
    let (crt, key) = (dir.join("ca.crt"), dir.join("ca.key"));
    if crt.exists() && !force {
        bail!("{} already exists (pass --force to replace it)", crt.display());
    }
    std::fs::create_dir_all(&dir)?;
    let (cert_pem, key_pem) = Ca::generate()?;
    write_ca(&dir, &cert_pem, &key_pem)?;
    println!("wrote {} and {}", crt.display(), key.display());
    println!("Sluice does not install it. To trust it for HTTPS decryption, run:");
    println!("  sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain \"{}\"", crt.display());
    println!("then list the hosts to decrypt under [MITM] hostname = ...");
    Ok(())
}

/// Writes a new CA pair into `dir` as `ca.key` (owner-only) and `ca.crt`. Both are written to
/// fresh files first and renamed into place, key first: a failure leaves the old pair whole, an
/// old key file's looser permissions are not inherited, and a link planted at either name is
/// replaced rather than followed.
fn write_ca(dir: &Path, cert_pem: &str, key_pem: &str) -> Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let stage = |name: &str, body: &str, mode: u32| -> Result<std::path::PathBuf> {
        let path = dir.join(format!(".{name}.{}.{:08x}", std::process::id(), rand::random::<u32>()));
        let mut f = std::fs::OpenOptions::new().write(true).create_new(true).mode(mode).custom_flags(libc::O_NOFOLLOW).open(&path)
            .with_context(|| format!("create {}", path.display()))?;
        f.write_all(body.as_bytes())?;
        f.sync_all()?;
        Ok(path)
    };
    let key = stage("ca.key", key_pem, 0o600)?;
    let cert = match stage("ca.crt", cert_pem, 0o644) {
        Ok(cert) => cert,
        Err(e) => { let _ = std::fs::remove_file(&key); return Err(e); }
    };
    if let Err(e) = std::fs::rename(&key, dir.join("ca.key")) {
        let _ = std::fs::remove_file(&key);
        let _ = std::fs::remove_file(&cert);
        return Err(e.into());
    }
    std::fs::rename(&cert, dir.join("ca.crt"))?;
    Ok(())
}

/// Why a CA key file is exposed, if it is: readable by its group or by everyone.
fn key_exposure(path: &Path) -> Option<String> {
    use std::os::unix::fs::PermissionsExt;
    let mode = std::fs::metadata(path).ok()?.permissions().mode() & 0o777;
    (mode & 0o077 != 0).then(|| format!("{} is readable by other users (mode {mode:o}); run chmod 600 on it", path.display()))
}

/// One `hostname` entry: a glob (`*` wildcard) with an optional `:port` (default 443).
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
        self.port.is_none_or(|p| p == port) && glob(&self.glob, host)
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
                let exposed = cfg.ca_p12.is_none().then(|| {
                    let key = cfg.ca_key.as_deref().map(expand).unwrap_or_else(|| default_dir().map(|d| d.join("ca.key")));
                    key.ok().and_then(|k| key_exposure(&k))
                }).flatten();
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
        self.include.iter().any(|p| p.port.unwrap_or(443) == port)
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

pub(crate) async fn sniff_tcp_name<S: AsyncRead + Unpin>(
    stream: &mut S,
    tls: bool,
    http: bool,
) -> (Vec<u8>, Option<String>) {
    use tokio::io::AsyncReadExt;
    let mut bytes = Vec::new();
    let sniff = async {
        let mut acceptor = rustls::server::Acceptor::default();
        let mut buffer = [0u8; 4096];
        while bytes.len() < 65536 {
            let available = buffer.len().min(65536 - bytes.len());
            let count = stream.read(&mut buffer[..available]).await.ok()?;
            if count == 0 { return None; }
            bytes.extend_from_slice(&buffer[..count]);
            if bytes[0] != 22 && bytes[0] & 0xC0 == 0 && bytes.len() < 20 {
                // A fragmented STUN header must be classified before opening its upstream.
                // Once there are 8 bytes the magic cookie decides whether to keep reading.
                if bytes.len() < 8 || bytes[4..8] == [0x21, 0x12, 0xA4, 0x42] { continue; }
            }
            if bytes[0] != 22 {
                if !http || !bytes[0].is_ascii_uppercase() { return None; }
                if let Some(end) = bytes.windows(4).position(|window| window == b"\r\n\r\n") {
                    let headers = std::str::from_utf8(&bytes[..end]).ok()?;
                    let mut lines = headers.split("\r\n");
                    if !lines.next()?.contains(" HTTP/1.") { return None; }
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
                if bytes.len() > 16 * 1024 { return None; }
                continue;
            }
            if !tls { return None; }
            let mut input = std::io::Cursor::new(&buffer[..count]);
            acceptor.read_tls(&mut input).ok()?;
            match acceptor.accept() {
                Ok(Some(hello)) => return hello.client_hello().server_name().map(String::from),
                Ok(None) => {},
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
    if crate::script::internal() { return None; }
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

enum Sender {
    H1(hyper::client::conn::http1::SendRequest<Body>),
    H2(hyper::client::conn::http2::SendRequest<Body>),
}

/// One client connection's state: where its requests default to, and reusable upstreams.
struct Session {
    router: Arc<Router>,
    base: ConnInfo,
    scheme: &'static str,
    default: Target,
    pool: Mutex<HashMap<String, Vec<Sender>>>,
}

/// Copies the start of `body` into `capture` as its frames are forwarded. Nothing is
/// buffered or delayed: the inspector sees what has passed so far.
fn observed<B>(body: B, capture: crate::conns::BodyCapture) -> Body
where B: hyper::body::Body<Data = Bytes, Error = hyper::Error> + Send + Sync + 'static {
    body.map_frame(move |frame| {
        if let Some(data) = frame.data_ref() { capture.push(data); }
        frame
    }).boxed()
}

/// Signal when Hyper has consumed the upload. A slow streaming upload must not
/// spend the response-header budget, and an early response need not wait for EOF.
struct UploadBody {
    inner: Body,
    complete: Option<oneshot::Sender<Instant>>,
}

impl UploadBody {
    fn finish(&mut self) {
        if let Some(complete) = self.complete.take() { let _ = complete.send(Instant::now()); }
    }
}

impl hyper::body::Body for UploadBody {
    type Data = Bytes;
    type Error = hyper::Error;

    fn poll_frame(mut self: Pin<&mut Self>, cx: &mut TaskCx<'_>) -> Poll<Option<Result<hyper::body::Frame<Bytes>, hyper::Error>>> {
        let frame = Pin::new(&mut self.inner).poll_frame(cx);
        if matches!(frame, Poll::Ready(None) | Poll::Ready(Some(Err(_)))) || self.inner.is_end_stream() {
            self.finish();
        }
        frame
    }

    fn is_end_stream(&self) -> bool { self.inner.is_end_stream() }
    fn size_hint(&self) -> hyper::body::SizeHint { self.inner.size_hint() }
}

impl Drop for UploadBody {
    fn drop(&mut self) { self.finish(); }
}

fn upload_body(body: Body) -> (Body, oneshot::Receiver<Instant>) {
    let (complete, receiver) = oneshot::channel();
    let mut upload = UploadBody { inner: body, complete: Some(complete) };
    if upload.inner.is_end_stream() { upload.finish(); }
    (upload.boxed(), receiver)
}

async fn response_headers<T>(
    response: impl std::future::Future<Output = Result<T, hyper::Error>>,
    uploaded: oneshot::Receiver<Instant>,
    timeout: Duration,
) -> Result<T> {
    tokio::pin!(response);
    tokio::select! {
        // An origin can respond before the upload ends (e.g. a 413 or an upgrade).
        biased;
        result = &mut response => Ok(result?),
        completed = uploaded => {
            let deadline = completed.unwrap_or_else(|_| Instant::now()) + timeout;
            Ok(tokio::time::timeout_at(deadline, response).await.context("MITM response headers timed out")??)
        }
    }
}

fn simple(status: StatusCode, location: Option<&str>) -> Response<Body> {
    let mut r = Response::new(Empty::new().map_err(|n| match n {}).boxed());
    *r.status_mut() = status;
    if let Some(l) = location.and_then(|l| HeaderValue::from_str(l).ok()) {
        r.headers_mut().insert(header::LOCATION, l);
    }
    r
}

fn full(b: Vec<u8>) -> Body {
    Full::new(Bytes::from(b)).map_err(|n| match n {}).boxed()
}

const HOP: [&str; 7] = ["connection", "keep-alive", "proxy-connection", "proxy-authorization", "te", "transfer-encoding", "upgrade"];

fn strip_hop(h: &mut HeaderMap, upgrade: bool) {
    for n in HOP {
        if !(upgrade && matches!(n, "connection" | "upgrade")) {
            h.remove(n);
        }
    }
}

fn is_upgrade(h: &HeaderMap) -> bool {
    h.contains_key(header::UPGRADE)
}

/// Buffers a body for rewriting; `Err` gives back what was read if it is too big to rewrite.
async fn collect(body: Body) -> Result<Vec<u8>> {
    let limited = http_body_util::Limited::new(body, MAX_REWRITE_BODY);
    Ok(limited.collect().await.map_err(|e| anyhow!("body: {e}"))?.to_bytes().to_vec())
}

impl Session {
    fn new(router: Arc<Router>, base: ConnInfo, scheme: &'static str, default: Target) -> Self {
        router.scripts.bind(&router);
        Session { router, base, scheme, default, pool: Mutex::new(HashMap::new()) }
    }

    pub(crate) async fn handle(&self, req: Request<Body>) -> Result<Response<Body>> {
        match self.forward(req).await {
            Ok(r) => Ok(r),
            Err(e) if e.is::<scripts::ScriptAbort>() => Err(e),
            Err(e) => {
                debug!("MITM {}: {e:#}", self.default);
                Ok(simple(StatusCode::BAD_GATEWAY, None))
            }
        }
    }

    /// The full URL a request names: absolute-form, `:authority`, `Host`, or the flow's target.
    fn url_of(&self, req: &Request<Body>) -> String {
        let authority = req
            .uri()
            .authority()
            .map(|a| a.to_string())
            .or_else(|| req.headers().get(header::HOST).and_then(|h| h.to_str().ok()).map(String::from))
            .unwrap_or_else(|| self.default.to_string());
        let scheme = req.uri().scheme_str().unwrap_or(self.scheme);
        let default_port = if scheme == "https" { ":443" } else { ":80" };
        let authority = authority.strip_suffix(default_port).unwrap_or(&authority);
        let path = req.uri().path_and_query().map_or("/", |p| p.as_str());
        format!("{scheme}://{authority}{path}")
    }

    async fn forward(&self, mut req: Request<Body>) -> Result<Response<Body>> {
        let rw: Arc<Rewrites> = self.router.rewrites().clone();
        let mut url = self.url_of(&req);
        match rw.rewrite_url(&url) {
            UrlOutcome::Pass => {}
            UrlOutcome::Redirect(code, to) => {
                debug!("URL rewrite {url} -> {code} {to}");
                return Ok(simple(StatusCode::from_u16(code)?, Some(&to)));
            }
            UrlOutcome::Reject(rejection) => {
                debug!("URL rewrite {url} -> {rejection:?}");
                let (status, kind, body) = rejection.response();
                let mut response = Response::new(full(if req.method() == http::Method::HEAD { Vec::new() } else { body.to_vec() }));
                *response.status_mut() = StatusCode::from_u16(status)?;
                if let Some(kind) = kind { response.headers_mut().insert(header::CONTENT_TYPE, HeaderValue::from_static(kind)); }
                response.headers_mut().insert(header::CONTENT_LENGTH, body.len().into());
                return Ok(response);
            }
            UrlOutcome::Rewritten(to) => url = to,
        }
        if let Some(map) = rw.local.iter().find(|map| map.matches(&url)) {
            let head = req.method() == http::Method::HEAD;
            let empty = map.status == StatusCode::NO_CONTENT || map.status == StatusCode::NOT_MODIFIED;
            let mut response = Response::new(full(if head || empty { Vec::new() } else { map.body.clone() }));
            *response.status_mut() = map.status;
            *response.headers_mut() = map.headers.clone();
            rw.rewrite_headers(true, &url, response.headers_mut());
            response.headers_mut().remove(header::TRANSFER_ENCODING);
            response.headers_mut().remove(header::CONTENT_LENGTH);
            if !empty { response.headers_mut().insert(header::CONTENT_LENGTH, map.body.len().into()); }
            return Ok(response);
        }
        let method=req.method().to_string();
        let original_headers=crate::conns::header_pairs(req.headers());
        let (script_req, mock_response, script_runs) = match scripts::request(&self.router, req, &mut url, self.base.internal || crate::script::internal()).await {
            Ok(result)=>result,
            Err(error)=>{
                if let Some(abort)=error.downcast_ref::<scripts::ScriptAbort>() {
                    let ctx=self.base.child(Proto::Http).with_url(url.clone());
                    if let Ok(decision)=self.router.decide_logged(&self.default,&ctx).await {
                        decision.traffic.end();
                        crate::conns::attach_http(decision.record,crate::conns::HttpExchange {method,url,request_headers:original_headers,scripts:vec![abort.run.clone()],error:Some(error.to_string()),..Default::default()});
                    }
                }
                return Err(error);
            }
        };
        req = script_req;
        let uri: Uri = url.parse().with_context(|| format!("bad URL {url:?}"))?;
        let https = uri.scheme_str() == Some("https");
        let host = uri.host().ok_or_else(|| anyhow!("no host in {url}"))?.trim_start_matches('[').trim_end_matches(']').to_string();
        let port = uri.port_u16().unwrap_or(if https { 443 } else { 80 });
        let target = Target::new(&host, port);

        let upgrade = is_upgrade(req.headers());
        let down_upgrade = upgrade.then(|| hyper::upgrade::on(&mut req));
        let (mut parts, body) = req.into_parts();
        rw.rewrite_headers(false, &url, &mut parts.headers);
        strip_hop(&mut parts.headers, upgrade);
        if rw.has_body(true, &url) || scripts::needs_response_body(&self.router, &url) {
            // So the response arrives uncompressed and can be rewritten.
            parts.headers.remove(header::ACCEPT_ENCODING);
        }
        let mut body: Body = body.boxed();
        if rw.has_body(false, &url) {
            let raw = collect(body).await?;
            body = full(rw.rewrite_body(false, &url, &raw));
            parts.headers.remove(header::CONTENT_LENGTH);
        }

        let mut ctx = self.base.child(if https { Proto::Https } else { Proto::Http }).with_url(url.clone());
        ctx.mitm = https;
        let d = self.router.decide_logged(&target, &ctx).await?;
        // What was asked, kept for the request inspector; the response is added below.
        let mut exchange = crate::conns::HttpExchange {
            scripts: script_runs,
            method: parts.method.as_str().to_string(), url: url.clone(),
            request_headers: crate::conns::header_pairs(&parts.headers), ..Default::default()
        };
        let script_request = serde_json::json!({"url":url,"method":parts.method.as_str(),"headers":crate::script::http::headers_value(&parts.headers,false)});
        if let Some(response) = mock_response {
            // Recorded like an upstream response: a response script that aborts still leaves
            // the request's HTTP details and its error.
            let (mut response,run)=match scripts::response(&self.router,response,&url,script_request.clone(),self.base.internal || crate::script::internal()).await {
                Ok(result) => result,
                Err(error) => {
                    if let Some(abort)=error.downcast_ref::<scripts::ScriptAbort>() {exchange.scripts.push(abort.run.clone());}
                    exchange.error = Some(crate::connection_failure::chain_text(&error));
                    crate::conns::attach_http(d.record, exchange);
                    return Err(error);
                }
            };
            if let Some(run)=run {exchange.scripts.push(run);}
            if rw.has_body(true,&url) {
                let (mut parts,body)=response.into_parts();let raw=collect(body).await?;
                parts.headers.remove(header::CONTENT_LENGTH);
                response=Response::from_parts(parts,full(rw.rewrite_body(true,&url,&raw)));
            }
            rw.rewrite_headers(true, &url, response.headers_mut());
            exchange.status = Some(response.status().as_u16());
            exchange.response_headers = crate::conns::header_pairs(response.headers());
            let capture = exchange.response_body.clone();
            crate::conns::attach_http(d.record, exchange);
            let (parts, body) = response.into_parts();
            return Ok(Response::from_parts(parts, observed(body, capture)));
        }
        crate::conns::attach_http(d.record, exchange.clone());
        // As sent upstream (after any body rewrite) and as delivered to the client.
        let body = observed(body, exchange.request_body.clone());
        let started = std::time::Instant::now();
        // The guard's exit family is part of the key: a pooled connection opened for one
        // family must not carry a request that the guard restricts to the other.
        let key = format!("{}|{}|{target}|{}", d.outbound, uri.scheme_str().unwrap_or("http"), self.router.exit_family(&d).name());
        let mut sender = match (!upgrade).then(|| self.take(&key)).flatten() {
            Some(s) => s,
            None => match self.connect(&d, &target, &ctx, https, upgrade).await {
                Ok(Some(s)) => s,
                Ok(None) => {
                    exchange.status = Some(StatusCode::FORBIDDEN.as_u16());
                    exchange.error = Some("rejected by policy".into());
                    crate::conns::attach_http(d.record, exchange);
                    return Ok(simple(StatusCode::FORBIDDEN, None));
                }
                Err(error) => {
                    exchange.error = Some(crate::connection_failure::chain_text(&error));
                    crate::conns::attach_http(d.record, exchange);
                    return Err(error);
                }
            },
        };

        let (body, uploaded) = upload_body(body);
        let authority = uri.authority().map(|a| a.as_str().to_string()).unwrap_or_else(|| host.clone());
        let up = match &sender {
            Sender::H1(_) => {
                parts.headers.insert(header::HOST, HeaderValue::from_str(&authority)?);
                parts.version = Version::HTTP_11;
                parts.uri = uri.path_and_query().map_or("/", |p| p.as_str()).parse()?;
                Request::from_parts(parts, body)
            }
            Sender::H2(_) => {
                parts.headers.remove(header::HOST);
                parts.version = Version::HTTP_2;
                parts.uri = uri.clone();
                Request::from_parts(parts, body)
            }
        };
        let sent = response_headers(async {
            match &mut sender {
                Sender::H1(s) => s.send_request(up).await,
                Sender::H2(s) => s.send_request(up).await,
            }
        }, uploaded, RESPONSE_HEADER_TIMEOUT).await;
        let mut resp = match sent {
            Ok(resp) => resp,
            Err(error) => {
                d.traffic.fail(&error, crate::connection_failure::Code::Failed);
                exchange.error = Some(error.to_string());
                crate::conns::attach_http(d.record, exchange);
                return Err(error);
            }
        };
        exchange.status = Some(resp.status().as_u16());
        exchange.response_headers = crate::conns::header_pairs(resp.headers());
        exchange.duration_ms = Some(started.elapsed().as_millis() as u64);
        let response_body = exchange.response_body.clone();
        crate::conns::attach_http(d.record, exchange.clone());
        if !upgrade {
            self.pool.lock().entry(key).or_default().push(sender);
        }

        if resp.status() == StatusCode::SWITCHING_PROTOCOLS {
            if let Some(down) = down_upgrade {
                let upstream = hyper::upgrade::on(&mut resp);
                tokio::spawn(async move {
                    if let (Ok(d), Ok(u)) = (down.await, upstream.await) {
                        let _ = tokio::io::copy_bidirectional(&mut TokioIo::new(d), &mut TokioIo::new(u)).await;
                    }
                });
            }
            let (parts, _) = resp.into_parts();
            return Ok(Response::from_parts(parts, Empty::new().map_err(|n| match n {}).boxed()));
        }

        let (resp_parts, resp_body) = resp.into_parts();
        let (resp, script_run) = match scripts::response(&self.router, Response::from_parts(resp_parts, resp_body.boxed()), &url, script_request, self.base.internal || crate::script::internal()).await {
            Ok(result)=>result,
            Err(error)=>{
                if let Some(abort)=error.downcast_ref::<scripts::ScriptAbort>() {exchange.scripts.push(abort.run.clone());}
                exchange.error=Some(error.to_string());crate::conns::attach_http(d.record,exchange);return Err(error);
            }
        };
        if let Some(run) = script_run { exchange.scripts.push(run); }
        let (mut parts, body) = resp.into_parts();
        rw.rewrite_headers(true, &url, &mut parts.headers);
        exchange.status = Some(parts.status.as_u16());
        exchange.response_headers = crate::conns::header_pairs(&parts.headers);
        crate::conns::attach_http(d.record, exchange);
        strip_hop(&mut parts.headers, false);
        parts.version = Version::HTTP_11;
        let encoded = parts.headers.get(header::CONTENT_ENCODING).is_some_and(|e| e != "identity");
        let mut body: Body = body.boxed();
        if rw.has_body(true, &url) && !encoded {
            let raw = collect(body).await?;
            body = full(rw.rewrite_body(true, &url, &raw));
            parts.headers.remove(header::CONTENT_LENGTH);
        }
        Ok(Response::from_parts(parts, observed(body, response_body)))
    }

    /// A pooled upstream for `key` that can take a request now.
    fn take(&self, key: &str) -> Option<Sender> {
        let mut pool = self.pool.lock();
        let list = pool.get_mut(key)?;
        list.retain(|s| match s {
            Sender::H1(s) => !s.is_closed(),
            Sender::H2(s) => !s.is_closed(),
        });
        let i = list.iter().position(|s| match s {
            Sender::H1(s) => s.is_ready(),
            Sender::H2(s) => s.is_ready(),
        })?;
        Some(list.swap_remove(i))
    }

    async fn connect(&self, d: &crate::router::Decision, target: &Target, ctx: &crate::rule::ConnInfo, https: bool, upgrade: bool) -> Result<Option<Sender>> {
        let result = self.setup_upstream(self.router.connect_decided(d, target, ctx), target, https, upgrade, crate::router::OPEN_TIMEOUT).await;
        if let Err(error) = &result { d.traffic.fail(error, crate::connection_failure::Code::Handshake); }
        result
    }

    async fn setup_upstream(&self, opening: impl std::future::Future<Output = Result<Option<BoxStream>>>, target: &Target, https: bool, upgrade: bool, timeout: Duration) -> Result<Option<Sender>> {
        // One absolute budget covers the proxy's own handshake, destination TLS,
        // and the HTTP handshake; no stage gets to restart the clock.
        let stage = std::sync::atomic::AtomicBool::new(false);
        let opening = async {
            let result = opening.await;
            if matches!(result, Ok(Some(_))) { stage.store(true, std::sync::atomic::Ordering::Relaxed); }
            result
        };
        tokio::time::timeout(timeout, self.connect_upstream(opening, target, https, upgrade))
            .await.map_err(|elapsed| {
                let error = anyhow::Error::new(elapsed).context("MITM upstream setup timed out");
                if stage.load(std::sync::atomic::Ordering::Relaxed) {
                    crate::connection_failure::Failure::new(crate::connection_failure::Code::Timeout, crate::connection_failure::Stage::Target).wrap(error)
                } else { error }
            })?
    }

    async fn connect_upstream(&self, opening: impl std::future::Future<Output = Result<Option<BoxStream>>>, target: &Target, https: bool, upgrade: bool) -> Result<Option<Sender>> {
        let Some(stream) = opening.await? else { return Ok(None) };
        let (stream, h2): (BoxStream, bool) = if https {
            let skip = self.router.mitm().is_some_and(|m| m.skip_verify);
            // Upgrades (WebSocket) need HTTP/1.1 end to end.
            let alpn: &[&[u8]] = if upgrade { &[b"http/1.1"] } else { &[b"h2", b"http/1.1"] };
            let sni = match &target.host {
                Host::Domain(d) => Some(d.clone()),
                Host::Ip(_) => None,
            };
            let tls_failure = crate::connection_failure::Failure::new(crate::connection_failure::Code::Tls, crate::connection_failure::Stage::Target);
            let (conn, name) = crate::proxy::trojan::tls_client_alpn(&target.host_str(), sni, skip, alpn).map_err(|e| tls_failure.wrap(e))?;
            let tls = conn.connect(name, stream).await.map_err(|e| tls_failure.wrap(e)).with_context(|| format!("TLS to {target}"))?;
            let h2 = tls.get_ref().1.alpn_protocol() == Some(b"h2");
            (Box::new(tls), h2)
        } else {
            (stream, false)
        };
        let io = TokioIo::new(stream);
        Ok(Some(if h2 {
            let (s, conn) = hyper::client::conn::http2::handshake(TokioExecutor::new(), io).await?;
            tokio::spawn(conn);
            Sender::H2(s)
        } else {
            let (s, conn) = hyper::client::conn::http1::handshake(io).await?;
            tokio::spawn(conn.with_upgrades());
            Sender::H1(s)
        }))
    }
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
mod tests {
    #[allow(unused_imports)]
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    /// A replaced CA key is owner-only even when the old file was not, a link planted at
    /// either name is replaced instead of written through, and the pair loads.
    #[test]
    fn a_new_ca_is_written_owner_only_without_following_links() {
        use std::os::unix::fs::PermissionsExt;
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-ca-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("ca.key"), "old").unwrap();
        std::fs::set_permissions(dir.join("ca.key"), std::fs::Permissions::from_mode(0o644)).unwrap();
        let outside = dir.join("outside.txt");
        std::fs::write(&outside, "untouched").unwrap();
        std::os::unix::fs::symlink(&outside, dir.join("ca.crt")).unwrap();
        assert!(key_exposure(&dir.join("ca.key")).is_some(), "a 644 key is reported");
        let (cert, key) = Ca::generate().unwrap();
        write_ca(&dir, &cert, &key).unwrap();
        assert_eq!(std::fs::metadata(dir.join("ca.key")).unwrap().permissions().mode() & 0o777, 0o600);
        assert!(key_exposure(&dir.join("ca.key")).is_none());
        assert!(!std::fs::symlink_metadata(dir.join("ca.crt")).unwrap().file_type().is_symlink());
        assert_eq!(std::fs::read_to_string(&outside).unwrap(), "untouched");
        Ca::from_pem(&std::fs::read_to_string(dir.join("ca.crt")).unwrap(), &std::fs::read_to_string(dir.join("ca.key")).unwrap()).unwrap();
        assert!(std::fs::read_dir(&dir).unwrap().all(|e| !e.unwrap().file_name().to_string_lossy().starts_with('.')), "no staging files left");
    }

    use super::*;

    #[tokio::test]
    async fn k4_mitm_origin_tls_failure_is_recorded_as_target_tls() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let peer = tokio::spawn(async move {
            let (mut wire, _) = listener.accept().await.unwrap();
            let mut hello = [0; 1024];
            let _ = wire.read(&mut hello).await;
            wire.write_all(b"HTTP/1.1 400 Plaintext\r\n\r\n").await.unwrap();
        });
        let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap()).unwrap());
        let target = Target::new("127.0.0.1", port);
        let context = ConnInfo::new(Proto::Https, None, None, 443).with_process("k4-mitm-tls");
        let decision = router.decide_logged(&target, &context).await.unwrap();
        let session = Session::new(router, ConnInfo::new(Proto::Https, None, None, 443), "https", target.clone());
        assert!(session.connect(&decision, &target, &context, true, false).await.is_err());
        assert_eq!(*decision.traffic.failure.lock(), Some(crate::connection_failure::Failure::new(crate::connection_failure::Code::Tls, crate::connection_failure::Stage::Target)));
        assert!(decision.traffic.ended_ms.load(std::sync::atomic::Ordering::Relaxed) > 0);
        peer.await.unwrap();
    }

    #[tokio::test]
    async fn upstream_setup_deadline_closes_stalled_proxy_and_origin_tls() {
        use tokio::io::AsyncReadExt;
        for stalled_open in [false, true] {
            let (client, mut server) = tokio::io::duplex(4096);
            let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap()).unwrap());
            let target = Target::new("origin.test", 443);
            let session = Session::new(router, ConnInfo::new(Proto::Https, None, None, 443), "https", target.clone());
            let peer = tokio::spawn(async move {
                let mut bytes = Vec::new();
                server.read_to_end(&mut bytes).await.unwrap();
                assert_eq!(bytes.is_empty(), stalled_open, "origin TLS starts only after outbound setup");
            });
            let opening = async move {
                if stalled_open { std::future::pending::<()>().await; }
                Ok(Some(Box::new(client) as BoxStream))
            };
            let result = session.setup_upstream(opening, &target, true, false, Duration::from_millis(60)).await;
            assert!(matches!(result, Err(ref error) if error.to_string().contains("setup timed out")));
            let failure = crate::connection_failure::Failure::of(result.as_ref().err().unwrap(), crate::connection_failure::Stage::Node, crate::connection_failure::Code::Failed);
            assert_eq!(failure.code, crate::connection_failure::Code::Timeout);
            assert_eq!(failure.stage, if stalled_open { crate::connection_failure::Stage::Node } else { crate::connection_failure::Stage::Target });
            tokio::time::timeout(Duration::from_secs(2), peer).await.expect("timing out drops the upstream socket").unwrap();
        }
    }

    async fn test_sender(h2: bool, stream: tokio::io::DuplexStream) -> Sender {
        let io = TokioIo::new(stream);
        if h2 {
            let (sender, connection) = hyper::client::conn::http2::handshake(TokioExecutor::new(), io).await.unwrap();
            tokio::spawn(connection);
            Sender::H2(sender)
        } else {
            let (sender, connection) = hyper::client::conn::http1::handshake(io).await.unwrap();
            tokio::spawn(connection);
            Sender::H1(sender)
        }
    }

    async fn test_send(sender: &mut Sender, body: Body, timeout: Duration) -> Result<Response<Incoming>> {
        let (body, uploaded) = upload_body(body);
        let request = Request::post("http://test/upload").header(header::HOST, "test").body(body).unwrap();
        response_headers(async {
            match sender {
                Sender::H1(sender) => sender.send_request(request).await,
                Sender::H2(sender) => sender.send_request(request).await,
            }
        }, uploaded, timeout).await
    }

    #[tokio::test]
    async fn silent_response_headers_time_out_for_http1_and_http2() {
        for h2 in [false, true] {
            let (client, server) = tokio::io::duplex(4096);
            let service = hyper::service::service_fn(|request: Request<Incoming>| async {
                request.into_body().collect().await.unwrap();
                std::future::pending::<Result<Response<Body>, Infallible>>().await
            });
            let peer = tokio::spawn(async move {
                if h2 {
                    let _ = hyper::server::conn::http2::Builder::new(TokioExecutor::new()).serve_connection(TokioIo::new(server), service).await;
                } else {
                    let _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(server), service).await;
                }
            });
            let mut sender = test_sender(h2, client).await;
            let result = test_send(&mut sender, full(b"uploaded".to_vec()), Duration::from_millis(60)).await;
            assert!(matches!(result, Err(ref error) if error.to_string().contains("response headers timed out")));
            drop(sender);
            peer.abort();
        }
    }

    #[tokio::test]
    async fn response_deadline_excludes_slow_uploads_and_streaming_responses() {
        for h2 in [false, true] {
            let (client, server) = tokio::io::duplex(4096);
            let service = hyper::service::service_fn(|request: Request<Incoming>| async {
                let body = request.into_body().collect().await.unwrap().to_bytes();
                assert_eq!(body, "slow upload");
                // Headers arrive immediately, but the response body takes longer
                // than the header budget and must still be delivered completely.
                let stream = futures_util::stream::once(async {
                    tokio::time::sleep(Duration::from_millis(120)).await;
                    Ok::<_, hyper::Error>(hyper::body::Frame::data(Bytes::from_static(b"slow response")))
                });
                Ok::<_, Infallible>(Response::new(http_body_util::StreamBody::new(stream).boxed()))
            });
            let peer = tokio::spawn(async move {
                if h2 {
                    let _ = hyper::server::conn::http2::Builder::new(TokioExecutor::new()).serve_connection(TokioIo::new(server), service).await;
                } else {
                    let _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(server), service).await;
                }
            });
            let mut sender = test_sender(h2, client).await;
            let stream = futures_util::stream::once(async {
                tokio::time::sleep(Duration::from_millis(120)).await;
                Ok::<_, hyper::Error>(hyper::body::Frame::data(Bytes::from_static(b"slow upload")))
            });
            let upload = http_body_util::StreamBody::new(stream).boxed();
            let response = test_send(&mut sender, upload, Duration::from_millis(60)).await.unwrap();
            assert_eq!(response.into_body().collect().await.unwrap().to_bytes(), "slow response");
            drop(sender);
            peer.abort();
        }
    }

    #[tokio::test]
    async fn early_response_does_not_wait_for_upload_completion() {
        for h2 in [false, true] {
            let (client, server) = tokio::io::duplex(4096);
            let service = hyper::service::service_fn(|_request: Request<Incoming>| async {
                Ok::<_, Infallible>(simple(StatusCode::PAYLOAD_TOO_LARGE, None))
            });
            let peer = tokio::spawn(async move {
                if h2 {
                    let _ = hyper::server::conn::http2::Builder::new(TokioExecutor::new()).serve_connection(TokioIo::new(server), service).await;
                } else {
                    let _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(server), service).await;
                }
            });
            let mut sender = test_sender(h2, client).await;
            let stream = futures_util::stream::pending::<Result<hyper::body::Frame<Bytes>, hyper::Error>>();
            let response = tokio::time::timeout(Duration::from_secs(1), test_send(&mut sender, http_body_util::StreamBody::new(stream).boxed(), Duration::from_millis(60)))
                .await.expect("an early reply does not wait for the upload").unwrap();
            assert_eq!(response.status(), StatusCode::PAYLOAD_TOO_LARGE);
            drop(sender);
            peer.abort();
        }
    }

    fn cfg(hosts: &str) -> MitmConfig {
        let mut c = MitmConfig::new();
        c.set("hostname", hosts);
        c
    }

    fn test_ca() -> Ca {
        let (c, k) = Ca::generate().unwrap();
        Ca::from_pem(&c, &k).unwrap()
    }

    #[test]
    fn hostname_patterns() {
        let m = Mitm::with_ca(&cfg("*.example.com, example.org, -skip.example.com, alt.test:8443"), test_ca()).unwrap();
        assert!(m.matches("www.example.com", 443));
        assert!(m.matches("WWW.Example.com", 443));
        assert!(!m.matches("example.com", 443));
        assert!(!m.matches("www.example.com", 8443));
        assert!(m.matches("example.org", 443));
        assert!(!m.matches("skip.example.com", 443));
        assert!(m.matches("alt.test", 8443));
        assert!(!m.matches("alt.test", 443));
        assert!(glob("a*b?c", "aXXbYc") && !glob("a*b", "ac") && glob("*", ""));
    }

    #[test]
    fn leaf_chains_to_ca() {
        let m = Mitm::with_ca(&cfg("*"), test_ca()).unwrap();
        let a = m.server_config("a.test").unwrap();
        assert!(Arc::ptr_eq(&a, &m.server_config("a.test").unwrap()));
        assert_eq!(a.alpn_protocols[0], b"h2");
        m.ca.leaf("127.0.0.1", &m.leaf_key).unwrap();
    }

    #[test]
    fn p12_ca() {
        // A PKCS#12 bundle of a freshly generated CA, written by p12-keystore itself.
        let (c, k) = Ca::generate().unwrap();
        let key = KeyPair::from_pem(&k).unwrap();
        let cert = p12_keystore::Certificate::from_der(&pem_block(&c, "CERTIFICATE").unwrap()).unwrap();
        let mut ks = p12_keystore::KeyStore::new();
        ks.add_entry("ca", p12_keystore::KeyStoreEntry::PrivateKeyChain(p12_keystore::PrivateKeyChain::new(key.serialize_der(), [1u8; 20], [cert])));
        let der = ks.writer("pw").write().unwrap();
        let b64 = base64::engine::general_purpose::STANDARD.encode(&der);
        let mut mc = cfg("*");
        mc.ca_p12 = Some(b64);
        mc.ca_passphrase = Some("pw".into());
        let ca = Ca::load(&mc).unwrap();
        ca.leaf("x.test", &key).unwrap();
        mc.ca_passphrase = Some("wrong".into());
        assert!(Ca::load(&mc).is_err());
    }

    /// A TLS origin on loopback echoing the `x-sluice` request header in its body.
    async fn origin() -> u16 {
        let ca = test_ca();
        let key = KeyPair::generate_for(&rcgen::PKCS_ECDSA_P256_SHA256).unwrap();
        let leaf = ca.leaf("127.0.0.1", &key).unwrap();
        let mut sc = ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![leaf], PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key.serialize_der())))
            .unwrap();
        sc.alpn_protocols = vec![b"http/1.1".to_vec()];
        let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(sc));
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = l.local_addr().unwrap().port();
        tokio::spawn(async move {
            loop {
                let (s, _) = l.accept().await.unwrap();
                let acceptor = acceptor.clone();
                tokio::spawn(async move {
                    let tls = acceptor.accept(s).await.unwrap();
                    let svc = hyper::service::service_fn(|req: Request<Incoming>| async move {
                        let echo = req.headers().get("x-sluice").map_or("none".to_string(), |v| v.to_str().unwrap().to_string());
                        let mut r = Response::new(Full::new(Bytes::from(format!("Example {echo} {}", req.uri().path()))));
                        r.headers_mut().insert("server", HeaderValue::from_static("origin"));
                        Ok::<_, Infallible>(r)
                    });
                    let _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(tls), svc).await;
                });
            }
        });
        port
    }

    #[tokio::test]
    async fn sni_sniff_preserves_client_hello_and_plaintext() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let mitm = Mitm::with_ca(&cfg("matched.test"), test_ca()).unwrap();
        let mut roots = rustls::RootCertStore::empty();
        roots.add(mitm.ca.cert_der.clone()).unwrap();
        let cc = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions().unwrap().with_root_certificates(roots).with_no_client_auth();
        let (client, mut server) = tokio::io::duplex(65536);
        let client = tokio::spawn(async move {
            let mut tls = tokio_rustls::TlsConnector::from(Arc::new(cc))
                .connect("matched.test".try_into().unwrap(), client).await.unwrap();
            tls.write_all(b"hello").await.unwrap();
            let mut ack = [0];
            tls.read_exact(&mut ack).await.unwrap();
        });
        let (prefix, name) = sniff_tls(&mut server).await;
        assert_eq!(name.as_deref(), Some("matched.test"));
        let mut tls = tokio_rustls::TlsAcceptor::from(mitm.server_config("matched.test").unwrap())
            .accept(Prefixed::new(prefix, server)).await.unwrap();
        let mut text = [0; 5];
        tls.read_exact(&mut text).await.unwrap();
        assert_eq!(&text, b"hello");
        tls.write_all(b"!").await.unwrap();
        client.await.unwrap();
        let (mut sender, mut receiver) = tokio::io::duplex(64);
        sender.write_all(b"not tls").await.unwrap();
        let (prefix, name) = sniff_tls(&mut receiver).await;
        assert!(name.is_none());
        assert_eq!(prefix, b"not tls");
    }

    #[tokio::test]
    async fn tcp_stun_sniff_preserves_fragmented_headers_before_routing() {
        use tokio::io::AsyncWriteExt;
        let request: Vec<u8> = [0, 1, 0, 0, 0x21, 0x12, 0xA4, 0x42].into_iter().chain([0; 12]).collect();
        let (mut sender, mut receiver) = tokio::io::duplex(64);
        let expected = request.clone();
        let send = tokio::spawn(async move {
            for chunk in [0..1, 1..7, 7..20] {
                sender.write_all(&request[chunk]).await.unwrap();
                tokio::task::yield_now().await;
            }
        });
        let (prefix, name) = sniff_tcp_name(&mut receiver, true, false).await;
        send.await.unwrap();
        assert!(name.is_none());
        assert_eq!(prefix, expected);
        assert!(crate::guard::is_stun_request_prefix(&prefix));
        let mut coalesced = prefix.clone();
        coalesced.extend_from_slice(&prefix);
        assert!(crate::guard::is_stun_request_prefix(&coalesced));
        assert!(!crate::guard::is_stun_request(&coalesced));
    }

    #[tokio::test]
    async fn http3_decrypts_verified_quic_and_applies_rewrites_and_url_rules() {
        use bytes::Buf;
        let port = origin().await;
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-h3-mitm-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&dir).unwrap();
        let (cert, key) = Ca::generate().unwrap();
        std::fs::write(dir.join("ca.crt"), &cert).unwrap();
        std::fs::write(dir.join("ca.key"), &key).unwrap();
        let config = crate::config::Config::parse(&format!(
            "[MITM]\nhostname=127.0.0.1:{port}\nca-cert={d}/ca.crt\nca-key={d}/ca.key\nskip-server-cert-verify=true\n\
             [Header Rewrite]\nhttp-request ^https://127\\.0\\.0\\.1 header-add X-Sluice yes\nhttp-response ^https://127\\.0\\.0\\.1 header-del Server\n\
             [Body Rewrite]\nhttp-response ^https://127\\.0\\.0\\.1 Example Sluice\n\
             [Rule]\nURL-REGEX,^https://127\\.0\\.0\\.1:\\d+/blocked,REJECT\nFINAL,DIRECT\n", d=dir.display())).unwrap();
        let router = Arc::new(Router::new(&config).unwrap());
        let (client_pipe, server_pipe) = crate::udp::pipe_pair();
        let client_addr: std::net::SocketAddr = "127.0.0.1:32001".parse().unwrap();
        let server_addr: std::net::SocketAddr = "127.0.0.1:443".parse().unwrap();
        let service = tokio::spawn(serve_quic(server_pipe, client_addr, router.clone(), Target::new("127.0.0.1", port), ConnInfo::new(Proto::Quic, Some(client_addr), None, port)));
        let socket = crate::quic_pipe::DatagramSocket::new(client_pipe, server_addr, server_addr.into());
        let mut endpoint = quinn::Endpoint::new_with_abstract_socket(quinn::EndpointConfig::default(), None, socket, Arc::new(quinn::TokioRuntime)).unwrap();
        let mut roots = rustls::RootCertStore::empty();
        roots.add(CertificateDer::from(pem_block(&cert, "CERTIFICATE").unwrap())).unwrap();
        let mut tls = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions().unwrap().with_root_certificates(roots).with_no_client_auth();
        tls.alpn_protocols = vec![b"h3".to_vec()];
        endpoint.set_default_client_config(quinn::ClientConfig::new(Arc::new(quinn::crypto::rustls::QuicClientConfig::try_from(tls).unwrap())));
        let connection = tokio::time::timeout(std::time::Duration::from_secs(5), endpoint.connect(server_addr, "127.0.0.1").unwrap()).await.unwrap().unwrap();
        let (mut driver, mut sender) = h3::client::new(h3_quinn::Connection::new(connection)).await.unwrap();
        let driver = tokio::spawn(async move { driver.wait_idle().await });
        for (path, status, expected) in [("/new", StatusCode::OK, Some("Sluice yes /new")), ("/blocked", StatusCode::FORBIDDEN, None)] {
            let mut request = sender.send_request(Request::get(format!("https://127.0.0.1:{port}{path}")).body(()).unwrap()).await.unwrap();
            request.finish().await.unwrap();
            let response = tokio::time::timeout(std::time::Duration::from_secs(5), request.recv_response()).await.unwrap().unwrap();
            assert_eq!(response.status(), status);
            assert!(!response.headers().contains_key("server"));
            let mut body = Vec::new();
            while let Some(mut data) = request.recv_data().await.unwrap() { body.extend_from_slice(&data.copy_to_bytes(data.remaining())); }
            if let Some(expected) = expected { assert_eq!(body, expected.as_bytes()); }
        }
        drop(sender);
        endpoint.close(0u32.into(), b"done");
        driver.abort();
        service.abort();
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn http3_early_response_survives_a_streaming_post_and_receive_backpressure() {
        use bytes::Buf;
        use std::time::Duration;
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-h3-early-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&dir).unwrap();
        let (cert, key) = Ca::generate().unwrap();
        std::fs::write(dir.join("ca.crt"), &cert).unwrap();
        std::fs::write(dir.join("ca.key"), key).unwrap();
        let response_body = "x".repeat(512 * 1024);
        let config = crate::config::Config::parse(&format!(
            "[MITM]\nhostname=early.test\nca-cert={d}/ca.crt\nca-key={d}/ca.key\n\
             [Map Local]\n^https://early.test/early data-type=text, data={response_body}\n\
             [Rule]\nFINAL,DIRECT\n", d=dir.display())).unwrap();
        let router = Arc::new(Router::new(&config).unwrap());
        let (client_pipe, server_pipe) = crate::udp::pipe_pair();
        let client_addr = "127.0.0.1:32002".parse().unwrap();
        let server_addr = "127.0.0.1:443".parse().unwrap();
        let service = tokio::spawn(serve_quic(server_pipe, client_addr, router,
            Target::new("early.test", 443), ConnInfo::new(Proto::Quic, Some(client_addr), None, 443)));
        let socket = crate::quic_pipe::DatagramSocket::new(client_pipe, server_addr, server_addr.into());
        let mut endpoint = quinn::Endpoint::new_with_abstract_socket(quinn::EndpointConfig::default(), None, socket, Arc::new(quinn::TokioRuntime)).unwrap();
        let mut roots = rustls::RootCertStore::empty();
        roots.add(CertificateDer::from(pem_block(&cert, "CERTIFICATE").unwrap())).unwrap();
        let mut tls = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions().unwrap().with_root_certificates(roots).with_no_client_auth();
        tls.alpn_protocols = vec![b"h3".to_vec()];
        let mut client = quinn::ClientConfig::new(Arc::new(quinn::crypto::rustls::QuicClientConfig::try_from(tls).unwrap()));
        let mut transport = quinn::TransportConfig::default();
        transport.stream_receive_window(65536u32.into());
        client.transport_config(Arc::new(transport));
        endpoint.set_default_client_config(client);
        let connection = endpoint.connect(server_addr, "early.test").unwrap().await.unwrap();
        let (mut driver, mut sender) = h3::client::new(h3_quinn::Connection::new(connection)).await.unwrap();
        let driver = tokio::spawn(async move { driver.wait_idle().await });
        let mut request = sender.send_request(Request::post("https://early.test/early").body(()).unwrap()).await.unwrap();
        // An early local response must not depend on the client finishing its
        // upload. Its body exceeds the receive window so sending remains pending.
        let response = tokio::time::timeout(Duration::from_secs(2), request.recv_response()).await.unwrap().unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()[header::CONTENT_LENGTH], response_body.len().to_string());
        // The peer may stop this unneeded upload; either outcome is valid.
        let _ = request.send_data(Bytes::from(vec![b'p'; 32000])).await;
        let _ = request.finish().await;
        let body = tokio::time::timeout(Duration::from_secs(2), async {
            let mut body = Vec::new();
            while let Some(mut data) = request.recv_data().await.unwrap() {
                body.extend_from_slice(&data.copy_to_bytes(data.remaining()));
            }
            body
        }).await.unwrap();
        assert_eq!(body, response_body.as_bytes(), "Closing an unused upload must not truncate the response");
        endpoint.close(0u32.into(), b"done");
        driver.abort();
        service.abort();
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn tls_round_trip() {
        let port = origin().await;
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-mitm-test-{}", std::process::id())));
        std::fs::create_dir_all(&dir).unwrap();
        let (c, k) = Ca::generate().unwrap();
        std::fs::write(dir.join("ca.crt"), &c).unwrap();
        std::fs::write(dir.join("ca.key"), &k).unwrap();
        let conf = format!(
            "[MITM]\nhostname = 127.0.0.1:{port}\nca-cert = {d}/ca.crt\nca-key = {d}/ca.key\nskip-server-cert-verify = true\n\
             [URL Rewrite]\n^https://127\\.0\\.0\\.1:{port}/old(.*) https://new.test/$1 302\n\
             [Header Rewrite]\nhttp-request ^https://127\\.0\\.0\\.1 header-add X-Sluice yes\n\
             http-response ^https://127\\.0\\.0\\.1 header-del Server\n\
             [Body Rewrite]\nhttp-response ^https://127\\.0\\.0\\.1 Example Sluice\n\
             [Rule]\nURL-REGEX,^https://127\\.0\\.0\\.1:\\d+/blocked,REJECT\nFINAL,DIRECT\n",
            d = dir.display()
        );
        let router = Arc::new(Router::new(&crate::config::Config::parse(&conf).unwrap()).unwrap());
        let target = Target::new("127.0.0.1", port);
        assert!(matches!(intercept_for(&router, &target), Some(Intercept::Tls)));

        let mut roots = rustls::RootCertStore::empty();
        roots.add(CertificateDer::from(pem_block(&c, "CERTIFICATE").unwrap())).unwrap();
        for h2 in [false, true] {
            let (client, server) = tokio::io::duplex(64 * 1024);
            let ctx = ConnInfo::new(Proto::Https, None, None, port);
            tokio::spawn(serve_tls(server, router.clone(), target.clone(), ctx));
            let mut cc = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_root_certificates(roots.clone())
                .with_no_client_auth();
            cc.alpn_protocols = vec![if h2 { b"h2".to_vec() } else { b"http/1.1".to_vec() }];
            let name = rustls::pki_types::ServerName::try_from("127.0.0.1").unwrap();
            let tls = tokio_rustls::TlsConnector::from(Arc::new(cc)).connect(name, client).await.expect("client trusts the leaf");
            assert_eq!(tls.get_ref().1.alpn_protocol() == Some(b"h2"), h2);
            let io = TokioIo::new(tls);
            let base = format!("https://127.0.0.1:{port}");
            let get = |path: &str| {
                let mut b = Request::get(format!("{base}{path}"));
                if !h2 {
                    b = Request::get(path).header("host", format!("127.0.0.1:{port}"));
                }
                b.body(Empty::<Bytes>::new()).unwrap()
            };
            let (status, headers, body) = if h2 {
                let (mut s, conn) = hyper::client::conn::http2::handshake(TokioExecutor::new(), io).await.unwrap();
                tokio::spawn(conn);
                let mut out = Vec::new();
                for p in ["/hello", "/oldx", "/blocked"] {
                    let r = s.send_request(get(p)).await.unwrap();
                    let (parts, b) = r.into_parts();
                    out.push((parts.status, parts.headers, b.collect().await.unwrap().to_bytes()));
                }
                (out.iter().map(|o| o.0).collect::<Vec<_>>(), out.iter().map(|o| o.1.clone()).collect::<Vec<_>>(), out.iter().map(|o| o.2.clone()).collect::<Vec<_>>())
            } else {
                let (mut s, conn) = hyper::client::conn::http1::handshake(io).await.unwrap();
                tokio::spawn(conn);
                let mut out = Vec::new();
                for p in ["/hello", "/oldx", "/blocked"] {
                    let r = s.send_request(get(p)).await.unwrap();
                    let (parts, b) = r.into_parts();
                    out.push((parts.status, parts.headers, b.collect().await.unwrap().to_bytes()));
                }
                (out.iter().map(|o| o.0).collect::<Vec<_>>(), out.iter().map(|o| o.1.clone()).collect::<Vec<_>>(), out.iter().map(|o| o.2.clone()).collect::<Vec<_>>())
            };
            assert_eq!(status[0], StatusCode::OK, "h2={h2}");
            assert_eq!(&body[0][..], b"Sluice yes /hello", "h2={h2}");
            assert!(headers[0].get("server").is_none());
            assert_eq!(status[1], StatusCode::FOUND);
            assert_eq!(headers[1]["location"], "https://new.test/x");
            assert_eq!(status[2], StatusCode::FORBIDDEN);
        }
        let recs = crate::conns::recent();
        let hit = recs.iter().rev().find(|r| r.url.as_deref() == Some(&format!("https://127.0.0.1:{port}/hello"))).unwrap();
        assert!(hit.mitm && hit.network == "HTTPS");
        // The inspector's view of that request: what was sent and what came back.
        let exchange = crate::conns::http(hit.id).expect("decrypted requests keep their HTTP details");
        assert_eq!(exchange.method, "GET");
        assert_eq!(exchange.url, format!("https://127.0.0.1:{port}/hello"));
        assert_eq!(exchange.status, Some(200));
        assert!(exchange.duration_ms.is_some() && exchange.error.is_none());
        assert!(exchange.request_headers.contains(&("x-sluice".to_string(), "yes".to_string())), "headers as sent upstream, after rewrites: {:?}", exchange.request_headers);
        assert!(!exchange.response_headers.is_empty());
        let delivered = exchange.response_body.snapshot();
        assert_eq!(delivered.bytes, b"Sluice yes /hello", "the preview is the body as the client received it, after rewrites");
        assert_eq!(delivered.total, 17);
        assert!(!delivered.truncated() && exchange.request_body.snapshot().bytes.is_empty());
        assert_eq!(crate::conns::http(u64::MAX), None);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
