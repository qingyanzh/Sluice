//! TrustTunnel HTTP/2 or HTTP/3 CONNECT, UDP and ICMP multiplexing.
use crate::{
    transport::Transport,
    udp::{pipe_pair, Packet, UdpPipe},
    util::{BoxStream, Target},
};
use anyhow::{anyhow, bail, Result};
use std::{
    collections::HashMap,
    net::{IpAddr, Ipv4Addr, Ipv6Addr},
    time::Duration,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

#[derive(Clone, Debug)]
pub struct Config {
    pub server: String,
    pub port: u16,
    username: String,
    password: String,
    sni: Option<String>,
    skip: bool,
    http3: bool,
}
impl Config {
    pub fn parse(server: String, port: u16, params: &mut HashMap<String, String>) -> Result<Self> {
        let username = params
            .remove("username")
            .ok_or_else(|| anyhow!("TrustTunnel needs username"))?;
        let password = params
            .remove("password")
            .ok_or_else(|| anyhow!("TrustTunnel needs password"))?;
        if username.contains(':') {
            bail!("TrustTunnel username cannot contain a colon");
        }
        let http3 = match params.remove("http-version").as_deref() {
            None | Some("h2" | "http2") => false,
            Some("h3" | "http3" | "quic") => true,
            _ => bail!("TrustTunnel http-version must be h2 or h3"),
        };
        Ok(Self {
            server,
            port,
            username,
            password,
            http3,
            sni: params.remove("sni"),
            skip: matches!(
                params.remove("skip-cert-verify").as_deref(),
                Some("true" | "1")
            ),
        })
    }
    pub fn parts(&self) -> Vec<String> {
        let mut parts = vec![
            "trust-tunnel".into(),
            self.server.clone(),
            self.port.to_string(),
            format!("username={}", self.username),
            format!("password={}", self.password),
        ];
        if let Some(sni) = &self.sni {
            parts.push(format!("sni={sni}"));
        }
        if self.skip {
            parts.push("skip-cert-verify=true".into());
        }
        if self.http3 {
            parts.push("http-version=h3".into());
        }
        parts
    }
}
pub struct TrustTunnel {
    config: Config,
    transport: Transport,
}
impl TrustTunnel {
    pub fn requires_udp(&self) -> bool {
        self.config.http3
    }
    pub fn new(config: Config) -> Result<Self> {
        let transport = Transport::http2(
            config.server.clone(),
            config.port,
            true,
            config.sni.clone(),
            config.skip,
        )?;
        Ok(Self { config, transport })
    }
    async fn tunnel(&self, target: &str, agent: &str) -> Result<BoxStream> {
        tokio::time::timeout(Duration::from_secs(15), async {
            if self.config.http3 {
                use base64::Engine;
                let request = http::Request::builder()
                    .method("CONNECT")
                    .uri(target)
                    .header("user-agent", agent)
                    .header(
                        "proxy-authorization",
                        format!(
                            "Basic {}",
                            base64::engine::general_purpose::STANDARD.encode(format!(
                                "{}:{}",
                                self.config.username, self.config.password
                            ))
                        ),
                    )
                    .body(())?;
                let tls = crate::proxy::trojan::quic_tls_config(self.config.skip, b"h3")?;
                return Ok(crate::proxy::h3_tunnel::open(
                    &self.config.server,
                    self.config.port,
                    self.config.sni.as_deref(),
                    tls,
                    request,
                    false,
                )
                .await?
                .0);
            }
            crate::proxy::h2_connect::tunnel(
                self.transport.connect().await?,
                target,
                Some((&self.config.username, &self.config.password)),
                Some(agent),
            )
            .await
        })
        .await
        .map_err(|_| anyhow!("TrustTunnel handshake timed out"))?
    }
    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        self.tunnel(&target.to_string(), "macos Sluice/0.1").await
    }
    /// The official TrustTunnel _icmp protocol carries the identifier, sequence,
    /// TTL and data size. It reports an actual endpoint probe; payload bytes are
    /// retained locally and returned only after a matching successful reply.
    pub async fn echo(&self, destination: IpAddr, payload: &[u8]) -> Result<Vec<u8>> {
        if payload.len() < 8
            || payload[0] != if destination.is_ipv4() { 8 } else { 128 }
            || payload[1] != 0
        {
            bail!("TrustTunnel only carries ICMP Echo requests");
        }
        let data_size = u16::try_from(payload.len() - 8)
            .map_err(|_| anyhow!("TrustTunnel ICMP data too large"))?;
        tokio::time::timeout(Duration::from_secs(8), async {
            let mut wire = self.tunnel("_icmp", "macos _icmp").await?;
            let mut request = Vec::with_capacity(23);
            request.extend_from_slice(&payload[4..6]);
            request.extend_from_slice(&padded_ip(destination));
            request.extend_from_slice(&payload[6..8]);
            request.push(64);
            request.extend_from_slice(&data_size.to_be_bytes());
            wire.write_all(&request).await?;
            wire.flush().await?;
            let mut reply = [0; 22];
            wire.read_exact(&mut reply).await?;
            if reply[..2] != payload[4..6] || reply[20..] != payload[6..8] {
                bail!("TrustTunnel ICMP reply identifier mismatch");
            }
            if parse_ip(reply[2..18].try_into().unwrap()) != destination {
                bail!("TrustTunnel ICMP reply from unexpected source");
            }
            if reply[18] != if destination.is_ipv4() { 0 } else { 129 } || reply[19] != 0 {
                bail!(
                    "TrustTunnel ICMP endpoint returned type {} code {}",
                    reply[18],
                    reply[19]
                );
            }
            let mut echo = payload.to_vec();
            echo[0] = if destination.is_ipv4() { 0 } else { 129 };
            echo[2..4].fill(0);
            Ok(echo)
        })
        .await
        .map_err(|_| anyhow!("TrustTunnel ICMP request timed out"))?
    }
    pub async fn open_udp(&self) -> Result<UdpPipe> {
        let (mut read, mut write) = tokio::io::split(self.tunnel("_udp2", "macos _udp2").await?);
        let (app, mut side) = pipe_pair();
        tokio::spawn(crate::dns::privacy::inherit(async move {
            let upload = async {
                while let Some(packet) = side.rx.recv().await {
                    if packet.data.len() > 65507 {
                        continue;
                    }
                    let address = crate::util::resolve(&packet.addr.host_str(), packet.addr.port)
                        .await?
                        .into_iter()
                        .next()
                        .ok_or_else(|| anyhow!("no TrustTunnel UDP destination"))?;
                    let mut frame = Vec::with_capacity(48 + packet.data.len());
                    frame.extend_from_slice(&((43 + packet.data.len()) as u32).to_be_bytes());
                    frame.extend_from_slice(&[0; 18]);
                    frame.extend_from_slice(&padded_ip(address.ip()));
                    frame.extend_from_slice(&address.port().to_be_bytes());
                    frame.extend_from_slice(b"\x06Sluice");
                    frame.extend_from_slice(&packet.data);
                    write.write_all(&frame).await?;
                    write.flush().await?;
                }
                Ok::<_, anyhow::Error>(())
            };
            let download = async {
                loop {
                    let length = read.read_u32().await? as usize;
                    if !(36..=36 + 65507).contains(&length) {
                        bail!("invalid TrustTunnel UDP frame length");
                    }
                    let mut frame = vec![0; length];
                    read.read_exact(&mut frame).await?;
                    let address = parse_ip(frame[..16].try_into().unwrap());
                    let port = u16::from_be_bytes([frame[16], frame[17]]);
                    if side
                        .tx
                        .send(Packet {
                            addr: Target::new(&address.to_string(), port),
                            data: frame[36..].to_vec(),
                        })
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
                Ok::<_, anyhow::Error>(())
            };
            tokio::select! { _ = side.tx.closed() => {}, _ = upload => {}, _ = download => {} }
        }));
        Ok(app)
    }
}
fn padded_ip(address: IpAddr) -> [u8; 16] {
    match address {
        IpAddr::V6(ip) => ip.octets(),
        IpAddr::V4(ip) => {
            let mut bytes = [0; 16];
            bytes[12..].copy_from_slice(&ip.octets());
            bytes
        }
    }
}
fn parse_ip(bytes: [u8; 16]) -> IpAddr {
    if bytes[..12] == [0; 12] && bytes != Ipv6Addr::LOCALHOST.octets() {
        IpAddr::V4(Ipv4Addr::new(bytes[12], bytes[13], bytes[14], bytes[15]))
    } else {
        IpAddr::V6(Ipv6Addr::from(bytes))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    #[tokio::test]
    async fn http3_connect_uses_authority_only_and_relays_tcp_over_udp() {
        let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(
            vec![cert.cert.der().clone()],
            rustls::pki_types::PrivateKeyDer::Pkcs8(cert.key_pair.serialize_der().into()),
        )
        .unwrap();
        tls.alpn_protocols = vec![b"h3".to_vec()];
        let endpoint = quinn::Endpoint::server(
            quinn::ServerConfig::with_crypto(Arc::new(
                quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap(),
            )),
            "127.0.0.1:0".parse().unwrap(),
        )
        .unwrap();
        let port = endpoint.local_addr().unwrap().port();
        let peer = tokio::spawn(async move {
            let connection = endpoint.accept().await.unwrap().await.unwrap();
            let mut h3 = h3::server::Connection::<_, bytes::Bytes>::new(h3_quinn::Connection::new(
                connection,
            ))
            .await
            .unwrap();
            let (request, mut stream) = h3
                .accept()
                .await
                .unwrap()
                .unwrap()
                .resolve_request()
                .await
                .unwrap();
            assert_eq!(request.method(), "CONNECT");
            assert_eq!(
                request.uri().authority().unwrap().as_str(),
                "[2001:db8::1]:443"
            );
            assert!(request.uri().scheme().is_none());
            assert!(request.uri().path_and_query().is_none());
            assert_eq!(
                request.headers()["proxy-authorization"],
                "Basic dXNlcjpwYXNz"
            );
            stream.send_response(http::Response::new(())).await.unwrap();
            let driver =
                tokio::spawn(async move { while h3.accept().await.ok().flatten().is_some() {} });
            use bytes::Buf;
            let mut received = Vec::new();
            while received.len() < 4 {
                let mut data = stream.recv_data().await.unwrap().unwrap();
                received.extend_from_slice(&data.copy_to_bytes(data.remaining()));
            }
            assert_eq!(received, b"ping");
            stream
                .send_data(bytes::Bytes::from_static(b"pong"))
                .await
                .unwrap();
            stream.finish().await.unwrap();
            tokio::time::sleep(Duration::from_millis(100)).await;
            driver.abort();
        });
        let config = Config::parse(
            "127.0.0.1".into(),
            port,
            &mut HashMap::from([
                ("username".into(), "user".into()),
                ("password".into(), "pass".into()),
                ("sni".into(), "localhost".into()),
                ("skip-cert-verify".into(), "true".into()),
                ("http-version".into(), "h3".into()),
            ]),
        )
        .unwrap();
        let node = TrustTunnel::new(config).unwrap();
        let mut wire = crate::quic_pipe::through(
            crate::udp::direct(),
            node.connect(&Target::new("2001:db8::1", 443)),
        )
        .await
        .unwrap();
        wire.write_all(b"ping").await.unwrap();
        let mut response = [0; 4];
        tokio::time::timeout(Duration::from_secs(3), wire.read_exact(&mut response))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&response, b"pong");
        peer.await.unwrap();
    }

    #[tokio::test]
    async fn icmp_stream_checks_real_reply_and_does_not_report_failure_as_success() {
        for success in [true, false] {
            let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
            let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(
                rustls::crypto::ring::default_provider(),
            ))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(
                vec![cert.cert.der().clone()],
                rustls::pki_types::PrivateKeyDer::Pkcs8(cert.key_pair.serialize_der().into()),
            )
            .unwrap();
            tls.alpn_protocols = vec![b"h2".to_vec()];
            let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(tls));
            let (wire, server) = tokio::io::duplex(65536);
            let peer = tokio::spawn(async move {
                let mut connection = h2::server::handshake(acceptor.accept(server).await.unwrap())
                    .await
                    .unwrap();
                let (request, mut response) = connection.accept().await.unwrap().unwrap();
                assert_eq!(request.uri().authority().unwrap().as_str(), "_icmp");
                assert_eq!(request.headers()["user-agent"], "macos _icmp");
                let mut send = response
                    .send_response(http::Response::new(()), false)
                    .unwrap();
                let driver =
                    tokio::spawn(async move { while connection.accept().await.is_some() {} });
                let mut receive = request.into_body();
                let mut bytes = Vec::new();
                while bytes.len() < 23 {
                    let data = receive.data().await.unwrap().unwrap();
                    bytes.extend_from_slice(&data);
                    receive.flow_control().release_capacity(data.len()).unwrap();
                }
                assert_eq!(&bytes[..2], &[0x12, 0x34]);
                assert_eq!(
                    parse_ip(bytes[2..18].try_into().unwrap()),
                    "192.0.2.1".parse::<IpAddr>().unwrap()
                );
                assert_eq!(&bytes[18..], &[0, 2, 64, 0, 4]);
                let mut reply = bytes[..20].to_vec();
                reply[18..20].copy_from_slice(if success { &[0, 0] } else { &[3, 1] });
                reply.extend_from_slice(&[0, 2]);
                send.send_data(bytes::Bytes::from(reply), true).unwrap();
                tokio::time::sleep(Duration::from_millis(100)).await;
                driver.abort();
            });
            let config = Config::parse(
                "localhost".into(),
                443,
                &mut HashMap::from([
                    ("username".into(), "user".into()),
                    ("password".into(), "pass".into()),
                    ("skip-cert-verify".into(), "true".into()),
                ]),
            )
            .unwrap();
            let node = TrustTunnel::new(config).unwrap();
            let payload = [8, 0, 0, 0, 0x12, 0x34, 0, 2, 1, 2, 3, 4];
            let reply = crate::transport::through(
                Box::new(wire),
                node.echo("192.0.2.1".parse().unwrap(), &payload),
            )
            .await;
            if success {
                let reply = reply.unwrap();
                assert_eq!(reply[0], 0);
                assert_eq!(reply[4..], payload[4..]);
            } else {
                assert!(reply.unwrap_err().to_string().contains("type 3 code 1"));
            }
            peer.await.unwrap();
        }
    }
    #[tokio::test]
    async fn authenticated_h2_udp_frames_preserve_ipv6_sources() {
        let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let key = rustls::pki_types::PrivateKeyDer::Pkcs8(
            rustls::pki_types::PrivatePkcs8KeyDer::from(cert.key_pair.serialize_der()),
        );
        let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![cert.cert.der().clone()], key)
        .unwrap();
        tls.alpn_protocols = vec![b"h2".to_vec()];
        let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(tls));
        let (wire, server) = tokio::io::duplex(65536);
        let peer = tokio::spawn(async move {
            let mut connection = h2::server::handshake(acceptor.accept(server).await.unwrap())
                .await
                .unwrap();
            let (request, mut response) = connection.accept().await.unwrap().unwrap();
            assert_eq!(request.uri().authority().unwrap().as_str(), "_udp2");
            assert_eq!(request.headers()["user-agent"], "macos _udp2");
            assert_eq!(
                request.headers()["proxy-authorization"],
                "Basic dXNlcjpwYXNz"
            );
            let mut send = response
                .send_response(http::Response::new(()), false)
                .unwrap();
            let driver = tokio::spawn(async move { while connection.accept().await.is_some() {} });
            let mut receive = request.into_body();
            let mut bytes = Vec::new();
            while bytes.len() < 4
                || bytes.len() < 4 + u32::from_be_bytes(bytes[..4].try_into().unwrap()) as usize
            {
                let data = receive.data().await.unwrap().unwrap();
                bytes.extend_from_slice(&data);
                receive.flow_control().release_capacity(data.len()).unwrap();
            }
            assert_eq!(&bytes[4..22], &[0; 18]);
            assert_eq!(
                parse_ip(bytes[22..38].try_into().unwrap()),
                "2001:db8::8".parse::<IpAddr>().unwrap()
            );
            assert_eq!(&bytes[40..47], b"\x06Sluice");
            assert_eq!(&bytes[47..], b"ping");
            let mut reply = Vec::new();
            reply.extend_from_slice(&40u32.to_be_bytes());
            reply.extend_from_slice(&bytes[22..40]);
            reply.extend_from_slice(&[0; 18]);
            reply.extend_from_slice(b"pong");
            send.send_data(bytes::Bytes::from(reply), false).unwrap();
            tokio::time::sleep(Duration::from_millis(100)).await;
            driver.abort();
        });
        let config = Config::parse(
            "localhost".into(),
            443,
            &mut HashMap::from([
                ("username".into(), "user".into()),
                ("password".into(), "pass".into()),
                ("skip-cert-verify".into(), "true".into()),
            ]),
        )
        .unwrap();
        let node = TrustTunnel::new(config).unwrap();
        let mut pipe = crate::transport::through(Box::new(wire), node.open_udp())
            .await
            .unwrap();
        pipe.tx
            .send(Packet {
                addr: Target::new("2001:db8::8", 5353),
                data: b"ping".to_vec(),
            })
            .await
            .unwrap();
        let reply = tokio::time::timeout(Duration::from_secs(3), pipe.rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(reply.addr.to_string(), "[2001:db8::8]:5353");
        assert_eq!(reply.data, b"pong");
        peer.await.unwrap();
    }
}
