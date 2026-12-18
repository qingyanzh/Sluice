//! Trojan client: TLS, then `hex(sha224(password)) CRLF CMD ATYP ADDR PORT CRLF payload`.

use std::sync::Arc;

use anyhow::{anyhow, Result};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{ring, verify_tls12_signature, verify_tls13_signature, CryptoProvider};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{ClientConfig, DigitallySignedStruct, RootCertStore, SignatureScheme};
use sha2::{Digest, Sha224};
use tokio::io::AsyncWriteExt;
use tokio_rustls::TlsConnector;

use crate::udp::{over_stream, pipe_pair, Framing, UdpPipe};
use crate::transport::Transport;
use crate::util::{BoxStream, Target};

/// Accepts any certificate; only used with `skip-cert-verify=true`.
#[derive(Debug)]
pub(crate) struct NoVerify(pub(crate) Arc<CryptoProvider>);

impl ServerCertVerifier for NoVerify {
    fn verify_server_cert(
        &self,
        _: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls12_signature(message, cert, dss, &self.0.signature_verification_algorithms)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls13_signature(message, cert, dss, &self.0.signature_verification_algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.0.signature_verification_algorithms.supported_schemes()
    }
}

pub struct TrojanServer {
    hash: String,
    transport: Transport,
}

/// TLS 1.3-only client config for QUIC-based protocols, with the given ALPN.
pub fn quic_tls_config(skip_cert_verify: bool, alpn: &[u8]) -> Result<ClientConfig> {
    let provider = Arc::new(ring::default_provider());
    let builder = ClientConfig::builder_with_provider(provider.clone()).with_protocol_versions(&[&rustls::version::TLS13])?;
    let mut config = if skip_cert_verify {
        builder.dangerous().with_custom_certificate_verifier(Arc::new(NoVerify(provider))).with_no_client_auth()
    } else {
        let roots = RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() };
        builder.with_root_certificates(roots).with_no_client_auth()
    };
    config.alpn_protocols = vec![alpn.to_vec()];
    Ok(config)
}

/// TLS client setup shared by Trojan and VLESS: connector plus the SNI to send.
pub fn tls_client(server: &str, sni: Option<String>, skip_cert_verify: bool) -> Result<(TlsConnector, ServerName<'static>)> {
    tls_client_alpn(server, sni, skip_cert_verify, &[])
}

/// Like [`tls_client`], offering the given ALPN protocols (e.g. `h2` for gRPC).
pub fn tls_client_alpn(
    server: &str,
    sni: Option<String>,
    skip_cert_verify: bool,
    alpn: &[&[u8]],
) -> Result<(TlsConnector, ServerName<'static>)> {
    let (config, sni) = tls_client_config(server, sni, skip_cert_verify, alpn)?;
    Ok((TlsConnector::from(config), sni))
}

pub fn tls_client_config(
    server: &str,
    sni: Option<String>,
    skip_cert_verify: bool,
    alpn: &[&[u8]],
) -> Result<(Arc<ClientConfig>, ServerName<'static>)> {
    let provider = Arc::new(ring::default_provider());
    let builder = ClientConfig::builder_with_provider(provider.clone()).with_safe_default_protocol_versions()?;
    let mut config = if skip_cert_verify {
        builder.dangerous().with_custom_certificate_verifier(Arc::new(NoVerify(provider))).with_no_client_auth()
    } else {
        let roots = RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() };
        builder.with_root_certificates(roots).with_no_client_auth()
    };
    config.alpn_protocols = alpn.iter().map(|p| p.to_vec()).collect();
    let sni_name = sni.unwrap_or_else(|| server.to_string());
    let sni = ServerName::try_from(sni_name.clone()).map_err(|_| anyhow!("invalid sni {sni_name:?}"))?;
    Ok((Arc::new(config), sni))
}

impl TrojanServer {
    /// `transport` should have TLS enabled; Trojan has no encryption of its own.
    pub fn new(transport: Transport, password: &str) -> Self {
        TrojanServer { hash: hex::encode(Sha224::digest(password.as_bytes())), transport }
    }

    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        self.connect_cmd(target, 1).await
    }

    /// UDP ASSOCIATE (cmd 3): every packet is `ATYP addr port len CRLF payload`.
    /// Full-cone: every packet in the stream carries its own address.
    pub async fn open_udp(&self, target: &Target) -> Result<UdpPipe> {
        let stream = self.connect_cmd(target, 3).await?;
        let (app, side) = pipe_pair();
        over_stream(stream, Framing::Trojan, side.rx, side.tx, false);
        Ok(app)
    }

    pub async fn open_udp_over(&self, wire: BoxStream, target: &Target) -> Result<UdpPipe> {
        let stream = crate::transport::through(wire, self.connect_cmd(target, 3)).await?;
        let (app, side) = pipe_pair();
        over_stream(stream, Framing::Trojan, side.rx, side.tx, false);
        Ok(app)
    }

    async fn connect_cmd(&self, target: &Target, cmd: u8) -> Result<BoxStream> {
        let mut stream = self.transport.connect().await?;
        let mut req = Vec::with_capacity(64);
        req.extend_from_slice(self.hash.as_bytes());
        req.extend_from_slice(b"\r\n");
        req.push(cmd);
        target.write_socks_addr(&mut req)?;
        req.extend_from_slice(b"\r\n");
        stream.write_all(&req).await?;
        stream.flush().await?;
        Ok(stream)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[tokio::test]
    async fn udp_uses_supplied_relay_stream_through_tls() {
        let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let config = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions().unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![cert.cert.der().clone()], rustls::pki_types::PrivatePkcs8KeyDer::from(cert.key_pair.serialize_der()).into()).unwrap();
        let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(config));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let task = tokio::spawn(async move {
            let (raw, _) = listener.accept().await.unwrap();
            let mut wire = acceptor.accept(raw).await.unwrap();
            let mut hash = [0u8; 56];
            wire.read_exact(&mut hash).await.unwrap();
            assert_eq!(&hash, hex::encode(Sha224::digest(b"secret")).as_bytes());
            let mut crlf = [0u8; 2];
            wire.read_exact(&mut crlf).await.unwrap();
            assert_eq!(&crlf, b"\r\n");
            assert_eq!(wire.read_u8().await.unwrap(), 3);
            let request = crate::udp::read_socks_addr(&mut wire).await.unwrap();
            assert_eq!(request.to_string(), "stun.example:19302");
            wire.read_exact(&mut crlf).await.unwrap();
            assert_eq!(&crlf, b"\r\n");
            let packet = crate::udp::read_socks_addr(&mut wire).await.unwrap();
            assert_eq!(packet.to_string(), request.to_string());
            assert_eq!(wire.read_u16().await.unwrap(), 5);
            wire.read_exact(&mut crlf).await.unwrap();
            let mut data = [0u8; 5];
            wire.read_exact(&mut data).await.unwrap();
            assert_eq!(&data, b"probe");
            let mut reply = Vec::new();
            packet.write_socks_addr(&mut reply).unwrap();
            reply.extend_from_slice(&5u16.to_be_bytes());
            reply.extend_from_slice(b"\r\nreply");
            wire.write_all(&reply).await.unwrap();
        });
        let transport = Transport::new("must-not-dial.invalid".into(), port, true, Some("localhost".into()), true, None).unwrap();
        let server = TrojanServer::new(transport, "secret");
        let raw = tokio::net::TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        let target = Target::new("stun.example", 19302);
        let mut pipe = server.open_udp_over(Box::new(raw), &target).await.unwrap();
        pipe.tx.send(crate::udp::Packet { addr: target.clone(), data: b"probe".to_vec() }).await.unwrap();
        let reply = tokio::time::timeout(std::time::Duration::from_secs(2), pipe.rx.recv()).await.unwrap().unwrap();
        assert_eq!(reply.addr.to_string(), target.to_string());
        assert_eq!(reply.data, b"reply");
        task.await.unwrap();
    }
}
