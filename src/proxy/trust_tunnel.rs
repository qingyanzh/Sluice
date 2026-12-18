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
mod tests;
