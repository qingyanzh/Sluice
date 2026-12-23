//! How a node's server certificate is checked when the profile says more than the usual: one
//! certificate and no other (`server-cert-fingerprint-sha256`; mihomo's `fingerprint`, a share
//! link's `pinSHA256`), or another name than the one sent (`server-cert-verify-name`).

use std::sync::Arc;

use anyhow::{bail, Result};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{verify_tls12_signature, verify_tls13_signature, CryptoProvider};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{ClientConfig, DigitallySignedStruct, SignatureScheme};
use sha2::{Digest, Sha256};

pub const PIN: &str = "server-cert-fingerprint-sha256";
pub const NAME: &str = "server-cert-verify-name";

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ServerCheck {
    /// SHA-256 of the server's own certificate (not of its issuer's). It takes the place of every
    /// other check, `skip-cert-verify` included: a server with another certificate is refused.
    pub pin: Option<[u8; 32]>,
    /// The name the certificate has to be for, when it is not the SNI.
    pub name: Option<String>,
}

impl ServerCheck {
    /// `option` is what the source calls the pin, for its error.
    pub fn new(option: &str, pin: Option<&str>, name: Option<&str>) -> Result<Self> {
        let given = |value: Option<&str>| value.map(str::trim).filter(|value| !value.is_empty()).map(str::to_string);
        let pin = given(pin).map(|text| decode_pin(option, &text)).transpose()?;
        let name = given(name);
        if let Some(name) = &name {
            if ServerName::try_from(name.clone()).is_err() {
                bail!("unsupported proxy parameter(s): {NAME} {name:?} is not a host name");
            }
        }
        Ok(ServerCheck { pin, name })
    }

    pub fn is_default(&self) -> bool {
        *self == Self::default()
    }

    /// As a node's line writes it.
    pub fn parts(&self) -> Vec<String> {
        let pin = self.pin.map(|pin| format!("{PIN}={}", hex::encode(pin)));
        pin.into_iter().chain(self.name.iter().map(|name| format!("{NAME}={name}"))).collect()
    }

    /// Puts the check into `config`, which was made with or without verification as `skip` says.
    pub fn apply(&self, config: &mut ClientConfig, skip: bool) -> Result<()> {
        if let Some(verifier) = self.verifier(skip)? {
            config.dangerous().set_certificate_verifier(verifier);
        }
        Ok(())
    }

    /// `None`: the protocol's usual check stands.
    pub fn verifier(&self, skip: bool) -> Result<Option<Arc<dyn ServerCertVerifier>>> {
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        if let Some(pin) = self.pin {
            return Ok(Some(Arc::new(Pinned { pin, provider })));
        }
        let Some(name) = self.name.as_ref().filter(|_| !skip) else { return Ok(None) };
        let roots = Arc::new(rustls::RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() });
        let usual = rustls::client::WebPkiServerVerifier::builder_with_provider(roots, provider).build()?;
        Ok(Some(Arc::new(Named { name: ServerName::try_from(name.clone())?, usual })))
    }
}

/// 64 hexadecimal digits, with or without `:` between the bytes (as `openssl x509` prints it).
fn decode_pin(option: &str, text: &str) -> Result<[u8; 32]> {
    let digits: String = text.chars().filter(|c| *c != ':').collect();
    match hex::decode(digits).ok().and_then(|bytes| bytes.try_into().ok()) {
        Some(pin) => Ok(pin),
        None => bail!("unsupported proxy parameter(s): {option} must be the SHA-256 of one certificate, 64 hexadecimal digits"),
    }
}

/// Only the pinned certificate. The handshake signature is checked as always: a certificate is
/// public, and it is the signature that shows the server holds its key.
#[derive(Debug)]
struct Pinned {
    pin: [u8; 32],
    provider: Arc<CryptoProvider>,
}

impl ServerCertVerifier for Pinned {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let presented = Sha256::digest(end_entity);
        if presented.as_slice() == self.pin {
            return Ok(ServerCertVerified::assertion());
        }
        Err(rustls::Error::General(format!("the server's certificate is not the pinned one (its SHA-256 is {})", hex::encode(presented))))
    }

    fn verify_tls12_signature(&self, message: &[u8], cert: &CertificateDer<'_>, dss: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls12_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
    }

    fn verify_tls13_signature(&self, message: &[u8], cert: &CertificateDer<'_>, dss: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls13_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider.signature_verification_algorithms.supported_schemes()
    }
}

/// The usual check, for `name` whatever the SNI was.
#[derive(Debug)]
struct Named {
    name: ServerName<'static>,
    usual: Arc<dyn ServerCertVerifier>,
}

impl ServerCertVerifier for Named {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        ocsp: &[u8],
        now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        self.usual.verify_server_cert(end_entity, intermediates, &self.name, ocsp, now)
    }

    fn verify_tls12_signature(&self, message: &[u8], cert: &CertificateDer<'_>, dss: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
        self.usual.verify_tls12_signature(message, cert, dss)
    }

    fn verify_tls13_signature(&self, message: &[u8], cert: &CertificateDer<'_>, dss: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
        self.usual.verify_tls13_signature(message, cert, dss)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.usual.supported_verify_schemes()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::{parse_proxy, parse_subscription_proxy};
    use crate::router::{build_outbound, Outbound};
    use crate::util::Target;
    use std::time::Duration;

    const TLS: [&str; 6] = [
        "trojan, HOST, PORT, password=p",
        "anytls, HOST, PORT, password=p",
        "https, HOST, PORT",
        "socks5, HOST, PORT, tls=true",
        "vless, HOST, PORT, uuid=0233d11c-15a4-47d3-ade3-48ffca0ce119, tls=true",
        "trust-tunnel, HOST, PORT, username=u, password=p",
    ];
    const QUIC: [&str; 4] = [
        "hysteria2, HOST, PORT, password=p",
        "hysteria, HOST, PORT, auth=a, up=1, down=1",
        "tuic, HOST, PORT, uuid=0233d11c-15a4-47d3-ade3-48ffca0ce119, password=p",
        "trust-tunnel, HOST, PORT, username=u, password=p, http-version=h3",
    ];

    fn server(alpn: &[&[u8]]) -> (rustls::ServerConfig, String) {
        let cert = rcgen::generate_simple_self_signed(vec!["proxy.example".into()]).unwrap();
        let pin = hex::encode(Sha256::digest(cert.cert.der()));
        let key = rustls::pki_types::PrivateKeyDer::Pkcs8(cert.key_pair.serialize_der().into());
        let mut config = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_protocol_versions(&[&rustls::version::TLS13])
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![cert.cert.der().clone()], key)
            .unwrap();
        // Nothing to send after the handshake: a client that already hung up is not an error.
        config.send_tls13_tickets = 0;
        config.alpn_protocols = alpn.iter().map(|p| p.to_vec()).collect();
        (config, pin)
    }

    fn node(line: &str, port: u16, rest: &str) -> Outbound {
        let line = format!("A = {}, sni=proxy.example, {rest}", line.replace("HOST", "127.0.0.1").replace("PORT", &port.to_string()));
        let (name, def) = parse_proxy(&line).unwrap_or_else(|e| panic!("{line}: {e:#}"));
        let again = parse_proxy(&def.to_line(&name)).unwrap().1;
        assert_eq!(again.tls_options(), def.tls_options(), "{line}: written back with its check");
        build_outbound(&name, &def).unwrap()
    }

    async fn dial(outbound: &Outbound) -> Result<()> {
        let target = Target::new("example.test", 443);
        match outbound {
            Outbound::Trojan(n) => n.connect(&target).await.map(drop),
            Outbound::AnyTls(n) => n.connect(&target).await.map(drop),
            Outbound::Upstream(n) => n.connect(&target).await.map(drop),
            Outbound::Vless(n) => n.connect(&target).await.map(drop),
            Outbound::TrustTunnel(n) => n.connect(&target).await.map(drop),
            Outbound::Hysteria2(n) => n.connect(&target).await.map(drop),
            Outbound::Hysteria(n) => n.connect(&target).await.map(drop),
            Outbound::Tuic(n) => n.connect(&target).await.map(drop),
            _ => unreachable!(),
        }
    }

    fn cases(pin: &str) -> [(String, bool); 5] {
        let other = "ab".repeat(32);
        [
            (format!("{PIN}={pin}"), true),
            (format!("{PIN}={pin}, skip-cert-verify=true"), true),
            (format!("{PIN}={other}"), false),
            // The pin is not let go of because the node also says not to verify.
            (format!("{PIN}={other}, skip-cert-verify=true"), false),
            ("skip-cert-verify=false".into(), false),
        ]
    }

    #[tokio::test]
    async fn nodes_over_tls_take_only_the_pinned_certificate() {
        for line in TLS {
            let (config, pin) = server(if line.starts_with("trust") { &[b"h2"] } else { &[] });
            let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(config));
            for (rest, accepted) in cases(&pin) {
                let outbound = node(line, 443, &rest);
                let (local, remote) = tokio::io::duplex(65536);
                let serve = async { acceptor.accept(remote).await.is_ok() };
                let client = crate::transport::through(Box::new(local), dial(&outbound));
                // The answers after the handshake never come; whether it ended is the question.
                let (served, _) = tokio::join!(serve, tokio::time::timeout(Duration::from_millis(300), client));
                assert_eq!(served, accepted, "{line}, {rest}");
            }
        }
    }

    #[tokio::test]
    async fn nodes_over_quic_take_only_the_pinned_certificate() {
        for line in QUIC {
            let (config, pin) = server(&[b"h3", b"hysteria"]);
            let crypto = quinn::crypto::rustls::QuicServerConfig::try_from(config).unwrap();
            let endpoint = quinn::Endpoint::server(quinn::ServerConfig::with_crypto(Arc::new(crypto)), "127.0.0.1:0".parse().unwrap()).unwrap();
            let port = endpoint.local_addr().unwrap().port();
            for (rest, accepted) in cases(&pin) {
                let outbound = node(line, port, &rest);
                let serve = async { endpoint.accept().await.unwrap().await };
                let (served, _) =
                    tokio::join!(tokio::time::timeout(Duration::from_secs(5), serve), tokio::time::timeout(Duration::from_millis(400), dial(&outbound)));
                assert_eq!(served.unwrap().is_ok(), accepted, "{line}, {rest}");
            }
        }
    }

    /// AnyTLS's own way of not verifying takes unsigned handshakes too; a pin must not.
    #[test]
    fn a_pin_still_checks_the_handshake_signature() {
        let (_, pin) = server(&[]);
        let verifier = ServerCheck::new(PIN, Some(&pin), None).unwrap().verifier(true).unwrap().unwrap();
        assert!(!verifier.supported_verify_schemes().contains(&SignatureScheme::RSA_PKCS1_SHA1));
        assert!(format!("{verifier:?}").starts_with("Pinned"));
        assert!(ServerCheck::default().verifier(false).unwrap().is_none());
    }

    #[test]
    fn another_name_is_checked_with_the_usual_roots() {
        let ca_key = rcgen::KeyPair::generate().unwrap();
        let mut ca = rcgen::CertificateParams::new(vec![]).unwrap();
        ca.is_ca = rcgen::IsCa::Ca(rcgen::BasicConstraints::Unconstrained);
        let issuer_cert = ca.self_signed(&ca_key).unwrap();
        let leaf_key = rcgen::KeyPair::generate().unwrap();
        let leaf = rcgen::CertificateParams::new(vec!["real.example".into()]).unwrap().signed_by(&leaf_key, &issuer_cert, &ca_key).unwrap();
        let mut roots = rustls::RootCertStore::empty();
        roots.add(issuer_cert.der().clone()).unwrap();
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let usual = rustls::client::WebPkiServerVerifier::builder_with_provider(Arc::new(roots), provider).build().unwrap();
        let sent = ServerName::try_from("front.example").unwrap();
        for (name, accepted) in [("real.example", true), ("front.example", false)] {
            let named = Named { name: ServerName::try_from(name).unwrap(), usual: usual.clone() };
            assert_eq!(named.verify_server_cert(leaf.der(), &[], &sent, &[], UnixTime::now()).is_ok(), accepted, "{name}");
        }
        // Without verification there is nothing for the name to change.
        let check = ServerCheck::new(PIN, None, Some("real.example")).unwrap();
        assert!(check.verifier(true).unwrap().is_none() && check.verifier(false).unwrap().is_some());
    }

    #[test]
    fn every_spelling_of_a_pin_is_read_and_a_bad_one_refuses_the_node() {
        let pin = "0123456789abcdef0123456789abcdef0123456789ABCDEF0123456789ABCDEF";
        let colons = pin.as_bytes().chunks(2).map(|b| std::str::from_utf8(b).unwrap()).collect::<Vec<_>>().join(":");
        let expected = hex::decode(pin).unwrap();
        let yaml =
            format!("proxies:\n  - {{name: A, type: hysteria2, server: h.example, port: 443, password: p, skip-cert-verify: true, fingerprint: '{colons}'}}\n");
        for text in [
            yaml.clone(),
            yaml.replace("type: hysteria2", "type: anytls"),
            yaml.replace("type: hysteria2", "type: trojan, client-fingerprint: chrome"),
            format!("hysteria2://p@h.example:443?insecure=1&pinSHA256={colons}#A"),
            format!("trojan://p@h.example:443?allowInsecure=1&pcs={pin}#A"),
            format!("A = tuic-v5, h.example, 443, uuid=0233d11c-15a4-47d3-ade3-48ffca0ce119, password=p, {PIN}=\"{colons}\""),
        ] {
            let (nodes, skipped) = crate::subscription::parse(&text);
            assert!(skipped.is_empty(), "{text}: {skipped:?}");
            assert_eq!(nodes[0].1.tls_options().check.pin.unwrap().as_slice(), expected, "{text}");
        }
        let vmess = |more: &str| {
            use base64::Engine;
            let json = format!(
                r#"{{"v":"2","ps":"A","add":"h.example","port":"443","id":"0233d11c-15a4-47d3-ade3-48ffca0ce119","net":"tcp","allowInsecure":"1",{more}}}"#
            );
            format!("vmess://{}", base64::engine::general_purpose::STANDARD.encode(json))
        };
        let tuic = "tuic://0233d11c-15a4-47d3-ade3-48ffca0ce119:p@h.example:443?insecure=1&";
        for link in [
            format!("{tuic}pinSHA256={pin}#A"),
            format!("{tuic}fingerprint={colons}#A"),
            format!("hysteria://h.example:443?auth=a&upmbps=1&downmbps=1&insecure=1&pinSHA256={colons}#A"),
            format!("https://u:p@h.example:443?insecure=1&pinSHA256={pin}#A"),
            format!("socks5://u:p@h.example:443?tls=1&insecure=1&pcs={pin}#A"),
            vmess(&format!(r#""tls":"tls","pinSHA256":"{pin}""#)),
            vmess(&format!(r#""tls":"tls","pcs":"{pin}""#)),
        ] {
            let (_, def, ignored) = crate::subscription::parse_link_reporting(&link).unwrap();
            assert_eq!(def.tls_options().check.pin.unwrap().as_slice(), expected, "{link}");
            assert!(ignored.is_empty(), "{link}: {ignored:?}");
            assert_eq!(parse_proxy(&def.to_line("A")).unwrap().1.tls_options().check, def.tls_options().check, "{link}");
        }
        // A pin under a name Sluice does not know, or where nothing can be pinned, is no pin at all.
        for link in [
            format!("{tuic}pinned_peer_cert_sha256={pin}#A"),
            format!("hy2://p@h.example:443?insecure=1&cert-sha256={pin}#A"),
            format!("http://u:p@h.example:80?pinSHA256={pin}#A"),
            vmess(&format!(r#""tls":"tls","pinnedPeerCertSha256":"{pin}""#)),
            vmess(&format!(r#""pcs":"{pin}""#)),
        ] {
            assert!(crate::subscription::parse_link_reporting(&link).is_err(), "{link}");
        }
        assert!(crate::subscription::parse_link_reporting(&format!("{tuic}fingerprint=chrome#A")).is_ok(), "the browser to look like");
        for (text, key) in [
            (yaml.replace(&colons, "chrome"), "node-option:fingerprint"),
            ("trojan://p@h.example:443?allowInsecure=1&pcs=aa,bb#A".into(), "node-option:pcs"),
            (yaml.replace("type: hysteria2", "type: vless, uuid: 0233d11c-15a4-47d3-ade3-48ffca0ce119, tls: true, servername: a.example, reality-opts: {public-key: jNXHt1yRo0vDuchQlIP6Z0ZvjT3KtzVI-T4E7RoLJS0}"), "node:invalid"),
        ] {
            let (nodes, skipped) = crate::subscription::parse(&text);
            // REALITY is refused when the node is built, as every subscription node is.
            let built = nodes.iter().any(|(name, def)| build_outbound(name, def).is_ok());
            assert!(!built, "{text}");
            assert!(key == "node:invalid" || skipped[0].key == key, "{text}: {skipped:?}");
        }
        assert!(parse_subscription_proxy(&format!("A = ss, h.example, 1, encrypt-method=aes-128-gcm, password=p, {PIN}={pin}")).is_err(), "no TLS to pin");
        assert!(parse_proxy(&format!("A = trojan, h.example, 1, password=p, {NAME}=bad name")).is_err());
    }
}
