//! HTTP/3 CONNECT streams and optional RFC 9297 datagrams over the existing UDP path.
use anyhow::{anyhow, bail, Context, Result};
use bytes::{Buf, Bytes};
use rustls::pki_types::{pem::PemObject, CertificateDer, PrivateKeyDer};
use std::{collections::HashMap, path::Path, sync::Arc, time::Duration};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::util::{BoxStream, Target};

#[derive(Clone, Debug, Default)]
pub struct ClientIdentity {
    certificate: Option<String>,
    private_key: Option<String>,
    ca: Option<String>,
}
impl ClientIdentity {
    pub fn parse(params: &mut HashMap<String, String>) -> Result<Self> {
        let identity = Self {
            certificate: params.remove("client-cert"),
            private_key: params.remove("client-key"),
            ca: params.remove("ca-cert"),
        };
        if identity.certificate.is_some() != identity.private_key.is_some() {
            bail!("client-cert and client-key must be configured together");
        }
        Ok(identity)
    }
    pub fn resolve_paths(&mut self, base: &Path) {
        for path in [&mut self.certificate, &mut self.private_key, &mut self.ca]
            .into_iter()
            .flatten()
        {
            if !Path::new(path).is_absolute() {
                *path = base.join(&*path).to_string_lossy().into_owned();
            }
        }
    }
    pub fn parts(&self, output: &mut Vec<String>) {
        for (key, value) in [
            ("client-cert", &self.certificate),
            ("client-key", &self.private_key),
            ("ca-cert", &self.ca),
        ] {
            if let Some(value) = value {
                output.push(format!("{key}={value}"));
            }
        }
    }
    pub fn apply(&self, config: &mut rustls::ClientConfig) -> Result<()> {
        if let Some(path) = &self.ca {
            let bytes = std::fs::read(path).context("read proxy CA certificate")?;
            let mut roots = rustls::RootCertStore {
                roots: webpki_roots::TLS_SERVER_ROOTS.to_vec(),
            };
            let certificates = CertificateDer::pem_slice_iter(&bytes)
                .collect::<std::result::Result<Vec<_>, _>>()?;
            if certificates.is_empty() {
                bail!("proxy CA file contains no certificates");
            }
            for certificate in certificates {
                roots.add(certificate)?;
            }
            let verifier = rustls::client::WebPkiServerVerifier::builder_with_provider(
                Arc::new(roots),
                config.crypto_provider().clone(),
            )
            .build()?;
            config.dangerous().set_certificate_verifier(verifier);
        }
        if let Some((certificate, key)) = self.certificate.as_ref().zip(self.private_key.as_ref()) {
            let bytes = std::fs::read(certificate).context("read proxy client certificate")?;
            let certificates = CertificateDer::pem_slice_iter(&bytes)
                .collect::<std::result::Result<Vec<_>, _>>()?;
            if certificates.is_empty() {
                bail!("client-cert file contains no certificates");
            }
            let key = PrivateKeyDer::from_pem_slice(
                &std::fs::read(key).context("read proxy client private key")?,
            )?;
            let key =
                rustls::sign::CertifiedKey::from_der(certificates, key, config.crypto_provider())?;
            config.client_auth_cert_resolver = Arc::new(rustls::sign::SingleCertAndKey::from(key));
        }
        Ok(())
    }
}

struct Session {
    _endpoint: quinn::Endpoint,
    connection: quinn::Connection,
    driver: tokio::task::JoinHandle<()>,
}
impl Drop for Session {
    fn drop(&mut self) {
        self.connection.close(0u32.into(), b"tunnel closed");
        self.driver.abort();
    }
}

/// One CONNECT request per connection: no competing readers can consume another
/// request's QUIC datagrams. DATAGRAM-less peers use reliable capsules instead.
#[derive(Clone)]
pub struct Datagrams {
    session: Arc<Session>,
    quarter_stream_id: u64,
}
impl Datagrams {
    /// Available HTTP datagram payload after the flow identifier. CONNECT-IP
    /// must fragment IP packets to this size, rather than silently sending them
    /// as unknown capsules when an HTTP/3 peer negotiated QUIC datagrams.
    pub fn max_payload_size(&self) -> Option<usize> {
        let mut flow = Vec::new();
        put_varint(self.quarter_stream_id, &mut flow);
        self.session.connection.max_datagram_size().map(|size| size.saturating_sub(flow.len()))
    }
    pub fn send(&self, payload: &[u8]) -> Result<bool> {
        let Some(maximum) = self.session.connection.max_datagram_size() else {
            return Ok(false);
        };
        let mut bytes = Vec::new();
        put_varint(self.quarter_stream_id, &mut bytes);
        bytes.extend_from_slice(payload);
        if bytes.len() > maximum {
            return Ok(false);
        }
        self.session.connection.send_datagram(Bytes::from(bytes))?;
        Ok(true)
    }
    pub async fn receive(&self) -> Result<Vec<u8>> {
        loop {
            let bytes = self.session.connection.read_datagram().await?;
            let mut bytes = bytes.as_ref();
            let id = get_varint(&mut bytes)?;
            if id == self.quarter_stream_id {
                return Ok(bytes.to_vec());
            }
        }
    }
}

pub async fn open(
    server: &str,
    port: u16,
    sni: Option<&str>,
    tls: rustls::ClientConfig,
    request: http::Request<()>,
    datagrams: bool,
) -> Result<(BoxStream, Option<Datagrams>)> {
    if crate::transport::supplied() {
        bail!("HTTP/3 needs a UDP-capable relay path, not a supplied TCP stream");
    }
    tokio::time::timeout(Duration::from_secs(20), async {
        let peer = crate::util::resolve_proxy(server, port)
            .await?
            .into_iter()
            .next()
            .ok_or_else(|| anyhow!("HTTP/3 proxy has no address"))?;
        let endpoint = match crate::quic_pipe::take()? {
            Some(pipe) => quinn::Endpoint::new_with_abstract_socket(
                quinn::EndpointConfig::default(),
                None,
                crate::quic_pipe::DatagramSocket::new(pipe, peer, Target::new(server, port)),
                Arc::new(quinn::TokioRuntime),
            )?,
            None => quinn::Endpoint::new(
                quinn::EndpointConfig::default(),
                None,
                crate::util::udp_socket_std(&peer)?,
                Arc::new(quinn::TokioRuntime),
            )?,
        };
        let mut client = quinn::ClientConfig::new(Arc::new(
            quinn::crypto::rustls::QuicClientConfig::try_from(tls)?,
        ));
        let mut transport = quinn::TransportConfig::default();
        transport.keep_alive_interval(Some(Duration::from_secs(10)));
        transport.max_idle_timeout(Some(Duration::from_secs(60).try_into()?));
        client.transport_config(Arc::new(transport));
        let connection = endpoint
            .connect_with(client, peer, sni.unwrap_or(server))?
            .await?;
        crate::util::note_udp_reply(&connection.remote_address());
        let mut builder = h3::client::builder();
        builder
            .enable_datagram(datagrams)
            .enable_extended_connect(true);
        let (mut driver, mut sender) = builder
            .build::<_, _, Bytes>(h3_quinn::Connection::new(connection.clone()))
            .await?;
        let task = tokio::spawn(async move {
            let _ = driver.wait_idle().await;
        });
        let session = Arc::new(Session {
            _endpoint: endpoint,
            connection,
            driver: task,
        });
        let mut stream = sender.send_request(request).await?;
        let response = stream.recv_response().await?;
        if !response.status().is_success() {
            return Err(crate::connection_failure::Failure::http_status(response.status().as_u16()).error(format!("HTTP/3 CONNECT rejected (status {})", response.status())));
        }
        let packets = (datagrams && sender.peer_supports_datagrams()).then(|| Datagrams {
            session: session.clone(),
            quarter_stream_id: stream.id().index(),
        });
        let (mut send, mut receive) = stream.split();
        let (app, bridge) = tokio::io::duplex(64 * 1024);
        let (mut input, mut output) = tokio::io::split(bridge);
        let mut tasks = tokio::task::JoinSet::new();
        tasks.spawn(async move {
            let _session = session;
            let _sender = sender;
            let upload = async {
                let mut buffer = [0; 16384];
                loop {
                    let count = input.read(&mut buffer).await?;
                    if count == 0 {
                        send.finish().await?;
                        break;
                    }
                    send.send_data(Bytes::copy_from_slice(&buffer[..count]))
                        .await?;
                }
                Ok::<_, anyhow::Error>(())
            };
            let download = async {
                while let Some(mut data) = receive.recv_data().await? {
                    while data.has_remaining() {
                        let chunk = data.chunk();
                        output.write_all(chunk).await?;
                        let count = chunk.len();
                        data.advance(count);
                    }
                }
                output.shutdown().await?;
                Ok::<_, anyhow::Error>(())
            };
            let _ = tokio::try_join!(upload, download);
        });
        Ok((crate::util::keep_stream(Box::new(app), tasks), packets))
    })
    .await
    .context("HTTP/3 proxy handshake timed out")?
}

fn put_varint(value: u64, output: &mut Vec<u8>) {
    if value < 64 {
        output.push(value as u8);
    } else if value < 16384 {
        output.extend_from_slice(&((value as u16) | 0x4000).to_be_bytes());
    } else if value < 1 << 30 {
        output.extend_from_slice(&((value as u32) | 0x8000_0000).to_be_bytes());
    } else {
        output.extend_from_slice(&(value | 0xc000_0000_0000_0000).to_be_bytes());
    }
}
fn get_varint(input: &mut &[u8]) -> Result<u64> {
    let first = *input
        .first()
        .ok_or_else(|| anyhow!("empty HTTP/3 datagram"))?;
    let length = 1usize << (first >> 6);
    if input.len() < length {
        bail!("truncated HTTP/3 datagram stream ID");
    }
    let mut value = u64::from(first & 63);
    for byte in &input[1..length] {
        value = value << 8 | u64::from(*byte);
    }
    *input = &input[length..];
    Ok(value)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn dropping_an_http3_tunnel_closes_a_peer_that_keeps_its_response_open() {
        let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions().unwrap().with_no_client_auth()
            .with_single_cert(vec![cert.cert.der().clone()], PrivateKeyDer::Pkcs8(cert.key_pair.serialize_der().into())).unwrap();
        tls.alpn_protocols = vec![b"h3".to_vec()];
        let config = quinn::ServerConfig::with_crypto(Arc::new(quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap()));
        let (network, endpoint) = crate::quic_pipe::test_server(config).unwrap();
        let (ready, waiting) = tokio::sync::oneshot::channel();
        let peer = tokio::spawn(async move {
            let conn = endpoint.accept().await.unwrap().await.unwrap();
            let mut http = h3::server::Connection::<_, Bytes>::new(h3_quinn::Connection::new(conn.clone())).await.unwrap();
            let request = http.accept().await.unwrap().unwrap();
            let (_, mut stream) = request.resolve_request().await.unwrap();
            stream.send_response(http::Response::new(())).await.unwrap();
            ready.send(conn.clone()).unwrap();
            tokio::select! { _ = conn.closed() => {}, _ = http.accept() => {} }
            drop(stream);
        });
        let request = http::Request::builder().method("CONNECT").uri("example.test:443").body(()).unwrap();
        let tls = crate::proxy::trojan::quic_tls_config(true, b"h3").unwrap();
        let (stream, packets) = tokio::time::timeout(Duration::from_secs(2), crate::quic_pipe::through(network,
            open("127.0.0.1", 4444, Some("localhost"), tls, request, false))).await.unwrap().unwrap();
        assert!(packets.is_none());
        let conn = waiting.await.unwrap();
        drop(stream);
        tokio::time::timeout(Duration::from_secs(2), conn.closed()).await.expect("the stream owns its HTTP/3 bridge and session");
        peer.await.unwrap();
    }

    /// K14-01: the peer ends its response at once, so both directions are done right after the
    /// upload's FIN is queued. The session (and its QUIC connection) closes then; it must not
    /// discard the upload's unacknowledged tail.
    #[tokio::test]
    async fn an_upload_is_delivered_in_full_when_the_response_ended_first() {
        const SIZE: usize = 4 * 1024 * 1024;
        let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions().unwrap().with_no_client_auth()
            .with_single_cert(vec![cert.cert.der().clone()], PrivateKeyDer::Pkcs8(cert.key_pair.serialize_der().into())).unwrap();
        tls.alpn_protocols = vec![b"h3".to_vec()];
        let config = quinn::ServerConfig::with_crypto(Arc::new(quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap()));
        let (network, endpoint) = crate::quic_pipe::test_server(config).unwrap();
        let peer = tokio::spawn(async move {
            let conn = endpoint.accept().await.unwrap().await.unwrap();
            let mut http = h3::server::Connection::<_, Bytes>::new(h3_quinn::Connection::new(conn.clone())).await.unwrap();
            let request = http.accept().await.unwrap().unwrap();
            let (_, mut stream) = request.resolve_request().await.unwrap();
            stream.send_response(http::Response::new(())).await.unwrap();
            stream.finish().await.unwrap();
            let mut received = 0;
            while let Ok(Some(data)) = stream.recv_data().await { received += data.remaining(); }
            received
        });
        let request = http::Request::builder().method("CONNECT").uri("example.test:443").body(()).unwrap();
        let tls = crate::proxy::trojan::quic_tls_config(true, b"h3").unwrap();
        let (mut stream, _) = tokio::time::timeout(Duration::from_secs(2), crate::quic_pipe::through(network,
            open("127.0.0.1", 4444, Some("localhost"), tls, request, false))).await.unwrap().unwrap();
        stream.write_all(&vec![7u8; SIZE]).await.unwrap();
        stream.shutdown().await.unwrap();
        let mut rest = Vec::new();
        stream.read_to_end(&mut rest).await.unwrap();
        let received = tokio::time::timeout(Duration::from_secs(10), peer).await.expect("peer finished").unwrap();
        assert_eq!(received, SIZE, "the whole upload reaches the peer before the session closes");
        drop(stream);
    }
}
