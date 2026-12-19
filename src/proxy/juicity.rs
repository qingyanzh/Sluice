//! Juicity: QUIC (TLS 1.3, ALPN `h3`) with TUIC-style authentication. Each QUIC
//! connection authenticates once on a unidirectional stream: `0x00 0x00 uuid(16)
//! token(32)`, the token being the TLS exporter output for label = the raw UUID bytes and
//! context = the password; the client does not wait for it. A TCP connection is one
//! bidirectional stream starting `0x01 address`; a UDP association is one stream starting
//! `0x03 address`, then packets `address len(u16) payload` both ways. Addresses are
//! SOCKS-style (`0x01` IPv4, `0x03` domain, `0x04` IPv6, then the port big-endian), as the
//! reference client (daeuniverse/outbound) writes them.
//!
//! `pinned-certchain-sha256` replaces certificate-authority checks with a hash of the
//! chain the server sends: `h = sha256(cert[0])`, then `h = sha256(h ‖ sha256(cert[i]))`,
//! in base64 (URL-safe or standard).
use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{anyhow, bail, Result};
use base64::Engine;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{verify_tls12_signature, verify_tls13_signature, CryptoProvider};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{DigitallySignedStruct, SignatureScheme};
use sha2::{Digest, Sha256};

use crate::udp::{pipe_pair, UdpPipe};
use crate::util::{BoxStream, Target};

const TIMEOUT: Duration = Duration::from_secs(8);

#[derive(Clone, Debug)]
pub struct Juicity {
    pub server: String,
    pub port: u16,
    uuid: [u8; 16],
    password: String,
    sni: Option<String>,
    skip: bool,
    congestion: Congestion,
    pinned: Option<[u8; 32]>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Congestion {
    Bbr,
    Cubic,
    NewReno,
}

impl Congestion {
    fn parse(value: &str) -> Result<Self> {
        match value.to_ascii_lowercase().replace('-', "_").as_str() {
            "" | "bbr" => Ok(Self::Bbr),
            "cubic" => Ok(Self::Cubic),
            "new_reno" | "newreno" | "reno" => Ok(Self::NewReno),
            other => bail!("juicity congestion-controller {other:?} must be bbr, cubic or new_reno"),
        }
    }
    fn name(self) -> &'static str {
        match self {
            Self::Bbr => "bbr",
            Self::Cubic => "cubic",
            Self::NewReno => "new_reno",
        }
    }
    fn factory(self) -> Arc<dyn quinn::congestion::ControllerFactory + Send + Sync> {
        match self {
            Self::Bbr => Arc::new(quinn::congestion::BbrConfig::default()),
            Self::Cubic => Arc::new(quinn::congestion::CubicConfig::default()),
            Self::NewReno => Arc::new(quinn::congestion::NewRenoConfig::default()),
        }
    }
}

/// The juicity chain hash of DER certificates, end-entity first.
pub fn chain_hash(chain: &[&[u8]]) -> [u8; 32] {
    let mut hash: [u8; 32] = Sha256::digest(chain.first().copied().unwrap_or_default()).into();
    for cert in chain.iter().skip(1) {
        let mut h = Sha256::new();
        h.update(hash);
        h.update(Sha256::digest(cert));
        hash = h.finalize().into();
    }
    hash
}

fn decode_pin(value: &str) -> Result<[u8; 32]> {
    let value = value.trim();
    let bytes = [&base64::engine::general_purpose::URL_SAFE, &base64::engine::general_purpose::STANDARD]
        .iter()
        .find_map(|engine| engine.decode(value).ok())
        .or_else(|| base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(value.trim_end_matches('=')).ok())
        .or_else(|| hex::decode(value).ok())
        .ok_or_else(|| anyhow!("juicity pinned-certchain-sha256 must be base64"))?;
    bytes.try_into().map_err(|_| anyhow!("juicity pinned-certchain-sha256 must be 32 bytes"))
}

impl Juicity {
    pub fn parse(server: String, port: u16, options: &mut HashMap<String, String>) -> Result<Self> {
        if server.is_empty() || port == 0 {
            bail!("juicity needs a server and a nonzero port");
        }
        let uuid = crate::proxy::vless::parse_uuid(&options.remove("uuid").ok_or_else(|| anyhow!("juicity needs uuid"))?)?;
        let password = options.remove("password").ok_or_else(|| anyhow!("juicity needs password"))?;
        let skip = match options.remove("skip-cert-verify").as_deref() {
            None | Some("false" | "0") => false,
            Some("true" | "1") => true,
            _ => bail!("juicity skip-cert-verify must be true or false"),
        };
        Ok(Juicity {
            server,
            port,
            uuid,
            password,
            sni: options.remove("sni").filter(|s| !s.is_empty()),
            skip,
            congestion: Congestion::parse(&options.remove("congestion-controller").unwrap_or_default())?,
            pinned: options.remove("pinned-certchain-sha256").filter(|s| !s.is_empty()).map(|p| decode_pin(&p)).transpose()?,
        })
    }

    pub fn parts(&self) -> Vec<String> {
        let mut parts = vec![
            "juicity".into(),
            self.server.clone(),
            self.port.to_string(),
            format!("uuid={}", uuid_text(&self.uuid)),
            format!("password={}", self.password),
            format!("congestion-controller={}", self.congestion.name()),
        ];
        if let Some(sni) = &self.sni {
            parts.push(format!("sni={sni}"));
        }
        if self.skip {
            parts.push("skip-cert-verify=true".into());
        }
        if let Some(pin) = &self.pinned {
            parts.push(format!("pinned-certchain-sha256={}", base64::engine::general_purpose::URL_SAFE.encode(pin)));
        }
        parts
    }

    fn tls(&self) -> Result<rustls::ClientConfig> {
        let mut tls = match self.pinned {
            Some(pin) => {
                let provider = Arc::new(rustls::crypto::ring::default_provider());
                rustls::ClientConfig::builder_with_provider(provider.clone())
                    .with_protocol_versions(&[&rustls::version::TLS13])?
                    .dangerous()
                    .with_custom_certificate_verifier(Arc::new(PinnedChain { pin, provider }))
                    .with_no_client_auth()
            }
            None => crate::proxy::trojan::quic_tls_config(self.skip, b"h3")?,
        };
        tls.alpn_protocols = vec![b"h3".to_vec()];
        Ok(tls)
    }

    async fn dial(&self) -> Result<Session> {
        let peer = crate::util::resolve_proxy(&self.server, self.port).await?.into_iter().next().ok_or_else(|| anyhow!("no juicity server address"))?;
        let endpoint = match crate::quic_pipe::take()? {
            Some(pipe) => quinn::Endpoint::new_with_abstract_socket(
                quinn::EndpointConfig::default(),
                None,
                crate::quic_pipe::DatagramSocket::new(pipe, peer, Target::new(&self.server, self.port)),
                Arc::new(quinn::TokioRuntime),
            )?,
            None => quinn::Endpoint::new(quinn::EndpointConfig::default(), None, crate::util::udp_socket_std(&peer)?, Arc::new(quinn::TokioRuntime))?,
        };
        let mut client = quinn::ClientConfig::new(Arc::new(quinn::crypto::rustls::QuicClientConfig::try_from(self.tls()?)?));
        let mut transport = quinn::TransportConfig::default();
        transport.congestion_controller_factory(self.congestion.factory());
        transport.keep_alive_interval(Some(Duration::from_secs(5)));
        transport.max_idle_timeout(Some(Duration::from_secs(30).try_into()?));
        client.transport_config(Arc::new(transport));
        let connection = tokio::time::timeout(TIMEOUT, endpoint.connect_with(client, peer, self.sni.as_deref().unwrap_or(&self.server))?).await??;
        crate::util::note_udp_reply(&connection.remote_address());
        let mut token = [0u8; 32];
        connection.export_keying_material(&mut token, &self.uuid, self.password.as_bytes()).map_err(|_| anyhow!("juicity TLS exporter failed"))?;
        let mut command = vec![0u8, 0];
        command.extend_from_slice(&self.uuid);
        command.extend_from_slice(&token);
        Ok(Session::new(endpoint, connection, command))
    }

    async fn stream(&self, network: u8, target: &Target) -> Result<(BoxStream, Session)> {
        let session = self.dial().await?;
        let mut header = vec![network];
        target.write_socks_addr(&mut header)?;
        let (send, recv) = tokio::time::timeout(TIMEOUT, async {
            let (mut send, recv) = session.connection.open_bi().await?;
            send.write_all(&header).await?;
            Ok::<_, anyhow::Error>((send, recv))
        })
        .await??;
        Ok((Box::new(tokio::io::join(recv, send)), session))
    }

    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        let (stream, owner) = self.stream(1, target).await?;
        Ok(crate::util::keep_stream(stream, owner))
    }

    pub async fn open_udp(&self, first: &Target) -> Result<UdpPipe> {
        let (stream, owner) = self.stream(3, first).await?;
        let (app, side) = pipe_pair();
        let UdpPipe { tx, rx } = side;
        crate::udp::over_stream(stream, crate::udp::Framing::SingMux, rx, tx, false);
        Ok(crate::udp::keep_pipe(app, owner))
    }
}

struct Session {
    _endpoint: quinn::Endpoint,
    connection: quinn::Connection,
    authentication: tokio::task::JoinHandle<()>,
}
impl Session {
    fn new(endpoint: quinn::Endpoint, connection: quinn::Connection, command: Vec<u8>) -> Self {
        let auth = connection.clone();
        let authentication = tokio::spawn(async move {
            let result = tokio::time::timeout(TIMEOUT, async {
                let mut stream = auth.open_uni().await?;
                stream.write_all(&command).await?;
                stream.finish()?;
                Ok::<_, anyhow::Error>(())
            })
            .await;
            if !matches!(result, Ok(Ok(()))) {
                log::debug!("juicity: authentication failed or timed out");
                auth.close(0u32.into(), b"authentication failed");
            }
        });
        Self { _endpoint: endpoint, connection, authentication }
    }
}
impl Drop for Session {
    fn drop(&mut self) {
        self.authentication.abort();
        self.connection.close(0u32.into(), b"session closed");
    }
}

fn uuid_text(id: &[u8; 16]) -> String {
    let h = hex::encode(id);
    format!("{}-{}-{}-{}-{}", &h[..8], &h[8..12], &h[12..16], &h[16..20], &h[20..])
}

/// Accepts exactly the certificate chain whose juicity hash was pinned.
#[derive(Debug)]
struct PinnedChain {
    pin: [u8; 32],
    provider: Arc<CryptoProvider>,
}

impl ServerCertVerifier for PinnedChain {
    fn verify_server_cert(
        &self,
        end: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let mut chain: Vec<&[u8]> = vec![end.as_ref()];
        chain.extend(intermediates.iter().map(|c| c.as_ref()));
        if chain_hash(&chain) == self.pin {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::General("juicity: the server's certificate chain does not match pinned-certchain-sha256".into()))
        }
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

#[cfg(test)]
mod tests {
    #[tokio::test]
    async fn disposing_tcp_or_udp_cancels_authentication_without_uni_credit() {
        for udp in [false, true] {
            let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
            let mut config = server(&cert);
            let mut transport = quinn::TransportConfig::default();
            transport.max_concurrent_uni_streams(0u32.into());
            config.transport_config(Arc::new(transport));
            let (path, endpoint) = crate::quic_pipe::test_server(config).unwrap();
            let (ready, waiting) = tokio::sync::oneshot::channel();
            let peer = tokio::spawn(async move {
                let connection = endpoint.accept().await.unwrap().await.unwrap();
                let _request = connection.accept_bi().await.unwrap();
                ready.send(()).unwrap();
                tokio::time::timeout(Duration::from_secs(2), connection.closed()).await.expect("detached authentication retained the session");
            });
            let (_, crate::config::ProxyDef::Juicity(node)) = crate::config::parse_proxy(
                "J=juicity,127.0.0.1,443,uuid=01010101-0101-0101-0101-010101010101,password=secret,sni=localhost,skip-cert-verify=true",
            )
            .unwrap() else {
                panic!()
            };
            if udp {
                let pipe = crate::quic_pipe::through(path, node.open_udp(&Target::new("1.1.1.1", 53))).await.unwrap();
                waiting.await.unwrap();
                drop(pipe);
            } else {
                let stream = crate::quic_pipe::through(path, node.connect(&Target::new("example.com", 443))).await.unwrap();
                waiting.await.unwrap();
                drop(stream);
            }
            peer.await.unwrap();
        }
    }

    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    fn server(cert: &rcgen::CertifiedKey) -> quinn::ServerConfig {
        let key = rustls::pki_types::PrivateKeyDer::Pkcs8(rustls::pki_types::PrivatePkcs8KeyDer::from(cert.key_pair.serialize_der()));
        let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![cert.cert.der().clone()], key)
            .unwrap();
        tls.alpn_protocols = vec![b"h3".to_vec()];
        quinn::ServerConfig::with_crypto(Arc::new(quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap()))
    }

    #[tokio::test]
    async fn memory_peer_checks_the_exporter_token_pin_and_relays_tcp_and_udp() {
        let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let pin = base64::engine::general_purpose::URL_SAFE.encode(chain_hash(&[cert.cert.der().as_ref()]));
        for udp in [false, true] {
            let (path, endpoint) = crate::quic_pipe::test_server(server(&cert)).unwrap();
            let peer = tokio::spawn(async move {
                let connection = endpoint.accept().await.unwrap().await.unwrap();
                let (request, auth) = tokio::join!(connection.accept_bi(), async { connection.accept_uni().await.unwrap().read_to_end(64).await.unwrap() });
                assert_eq!(&auth[..2], &[0, 0]);
                assert_eq!(&auth[2..18], &[1; 16]);
                let mut expected = [0u8; 32];
                connection.export_keying_material(&mut expected, &[1; 16], b"secret").unwrap();
                assert_eq!(&auth[18..], &expected);
                let (mut send, mut recv) = request.unwrap();
                if udp {
                    let mut head = [0u8; 1 + 2 + 11 + 2];
                    recv.read_exact(&mut head).await.unwrap();
                    assert_eq!(head[0], 3);
                    assert_eq!(&head[1..3], &[3, 11]);
                    for _ in 0..2 {
                        let addr = crate::udp::read_socks_addr(&mut recv).await.unwrap();
                        let len = recv.read_u16().await.unwrap() as usize;
                        let mut data = vec![0u8; len];
                        recv.read_exact(&mut data).await.unwrap();
                        let mut reply = Vec::new();
                        addr.write_socks_addr(&mut reply).unwrap();
                        reply.extend_from_slice(&(len as u16).to_be_bytes());
                        reply.extend_from_slice(&data);
                        send.write_all(&reply).await.unwrap();
                    }
                } else {
                    let mut head = [0u8; 1 + 2 + 11 + 2 + 4];
                    recv.read_exact(&mut head).await.unwrap();
                    assert_eq!(&head[..3], &[1, 3, 11]);
                    assert_eq!(&head[3..14], b"example.com");
                    assert_eq!(&head[14..16], &443u16.to_be_bytes());
                    assert_eq!(&head[16..], b"ping");
                    send.write_all(b"pong").await.unwrap();
                    send.finish().unwrap();
                }
                connection.closed().await;
            });
            let (_, crate::config::ProxyDef::Juicity(node)) = crate::config::parse_proxy(&format!(
                "J = juicity, 127.0.0.1, 443, uuid=01010101-0101-0101-0101-010101010101, password=secret, sni=localhost, pinned-certchain-sha256={pin}"
            ))
            .unwrap() else {
                panic!()
            };
            let exchange = async {
                if udp {
                    let mut pipe = crate::quic_pipe::through(path, node.open_udp(&Target::new("example.com", 53))).await.unwrap();
                    for (addr, data) in [(Target::new("example.com", 53), b"q1".to_vec()), (Target::new("192.0.2.9", 5353), b"q2".to_vec())] {
                        pipe.tx.send(crate::udp::Packet { addr: addr.clone(), data: data.clone() }).await.unwrap();
                        let reply = pipe.rx.recv().await.unwrap();
                        assert_eq!((reply.addr.to_string(), reply.data), (addr.to_string(), data));
                    }
                } else {
                    let mut wire = crate::quic_pipe::through(path, node.connect(&Target::new("example.com", 443))).await.unwrap();
                    wire.write_all(b"ping").await.unwrap();
                    let mut response = [0u8; 4];
                    wire.read_exact(&mut response).await.unwrap();
                    assert_eq!(&response, b"pong");
                }
            };
            let result = tokio::time::timeout(Duration::from_secs(5), exchange).await;
            peer.abort();
            result.unwrap();
        }
    }

    #[tokio::test]
    async fn a_different_certificate_chain_fails_the_pin() {
        let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let (path, endpoint) = crate::quic_pipe::test_server(server(&cert)).unwrap();
        tokio::spawn(async move {
            let _ = endpoint.accept().await.unwrap().await;
        });
        let wrong = base64::engine::general_purpose::URL_SAFE.encode([7u8; 32]);
        let (_, crate::config::ProxyDef::Juicity(node)) = crate::config::parse_proxy(&format!(
            "J = juicity, 127.0.0.1, 443, uuid=01010101-0101-0101-0101-010101010101, password=secret, sni=localhost, pinned-certchain-sha256={wrong}"
        ))
        .unwrap() else {
            panic!()
        };
        let result =
            tokio::time::timeout(Duration::from_secs(5), crate::quic_pipe::through(path, node.connect(&Target::new("example.com", 443)))).await.unwrap();
        assert!(result.is_err());
    }

    #[test]
    fn chain_hash_matches_the_reference_construction_and_lines_round_trip() {
        let (a, b) = (b"leaf".as_slice(), b"intermediate".as_slice());
        let mut h: [u8; 32] = Sha256::digest(a).into();
        let mut next = Sha256::new();
        next.update(h);
        next.update(Sha256::digest(b));
        h = next.finalize().into();
        assert_eq!(chain_hash(&[a, b]), h);
        let line = "J = juicity, h.example, 443, uuid=01010101-0101-0101-0101-010101010101, password=p, congestion-controller=cubic, sni=s.example, skip-cert-verify=true";
        let (_, def) = crate::config::parse_proxy(line).unwrap();
        let (_, back) = crate::config::parse_proxy(&def.to_line("J")).unwrap();
        assert_eq!(def.to_line("J"), back.to_line("J"));
        assert!(def.to_line("J").contains("congestion-controller=cubic"));
        assert!(crate::config::parse_proxy("J = juicity, h, 443, uuid=x, password=p").is_err());
        let pin = base64::engine::general_purpose::URL_SAFE.encode([9u8; 32]);
        let (name, def) = crate::subscription::parse_link(&format!(
            "juicity://01010101-0101-0101-0101-010101010101:p%40ss@h.example:443?congestion_control=new_reno&sni=s.example&allow_insecure=0&pinned_certchain_sha256={pin}#J%201")).unwrap();
        assert_eq!(name.as_deref(), Some("J 1"));
        let line = def.to_line("J");
        assert!(line.contains("congestion-controller=new_reno") && line.contains("sni=s.example") && line.contains(&pin), "{line}");
        assert!(crate::subscription::parse_link("juicity://h.example:443?uuid=x").is_err(), "needs uuid:password");
        assert!(crate::config::parse_proxy("J = juicity, h, 443, uuid=01010101-0101-0101-0101-010101010101, password=p, congestion-controller=hybla").is_err());
    }
}
