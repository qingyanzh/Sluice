//! TrustTunnel HTTP/2 CONNECT and addressed UDP multiplexing.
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
        Ok(Self {
            server,
            port,
            username,
            password,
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
        parts
    }
}
pub struct TrustTunnel {
    config: Config,
    transport: Transport,
}
impl TrustTunnel {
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
            crate::h2_connect::tunnel(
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
    pub async fn open_udp(&self) -> Result<UdpPipe> {
        let (mut read, mut write) = tokio::io::split(self.tunnel("_udp2", "macos _udp2").await?);
        let (app, mut side) = pipe_pair();
        tokio::spawn(async move {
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
        });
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
