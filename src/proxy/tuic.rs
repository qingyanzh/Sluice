//! TUIC v5, per-session authenticated QUIC with TCP and full-cone UDP.
use crate::{
    udp::{pipe_pair, Packet, UdpPipe},
    util::{BoxStream, Host, Target},
};
use anyhow::{anyhow, bail, Context, Result};
use bytes::Bytes;
use std::{
    collections::HashMap,
    net::{IpAddr, Ipv4Addr, Ipv6Addr},
    sync::Arc,
    time::Duration,
};

#[derive(Clone, Debug)]
pub struct Tuic {
    pub server: String,
    pub port: u16,
    uuid: [u8; 16],
    password: String,
    sni: Option<String>,
    skip: bool,
    alpn: Vec<String>,
    disable_sni: bool,
    heartbeat: Duration,
    request_timeout: Duration,
    stream_udp: bool,
    congestion: Congestion,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Congestion {
    Cubic,
    NewReno,
    Bbr,
}

impl Congestion {
    fn parse(value: &str) -> Result<Self> {
        match value.to_ascii_lowercase().replace('-', "_").as_str() {
            "cubic" => Ok(Self::Cubic),
            "new_reno" => Ok(Self::NewReno),
            "bbr" => Ok(Self::Bbr),
            _ => bail!("TUIC congestion-controller must be cubic, new_reno or bbr"),
        }
    }

    fn name(self) -> &'static str {
        match self {
            Self::Cubic => "cubic",
            Self::NewReno => "new_reno",
            Self::Bbr => "bbr",
        }
    }

    fn factory(self) -> Arc<dyn quinn::congestion::ControllerFactory + Send + Sync> {
        match self {
            Self::Cubic => Arc::new(quinn::congestion::CubicConfig::default()),
            Self::NewReno => Arc::new(quinn::congestion::NewRenoConfig::default()),
            Self::Bbr => Arc::new(quinn::congestion::BbrConfig::default()),
        }
    }
}
impl Tuic {
    pub fn parse(server: String, port: u16, options: &mut HashMap<String, String>) -> Result<Self> {
        if server.is_empty() || port == 0 {
            bail!("TUIC needs a server and a nonzero port");
        }
        let uuid = crate::proxy::vless::parse_uuid(
            &options
                .remove("uuid")
                .ok_or_else(|| anyhow!("TUIC needs uuid"))?,
        )?;
        let password = options
            .remove("password")
            .ok_or_else(|| anyhow!("TUIC needs password"))?;
        let mode = options
            .remove("udp-relay-mode")
            .unwrap_or_else(|| "native".into());
        if !matches!(mode.as_str(), "native" | "quic") {
            bail!("TUIC udp-relay-mode must be native or quic");
        }
        let congestion = options.remove("congestion-controller");
        let alias = options.remove("congestion-control");
        if let (Some(preferred), Some(alias)) = (&congestion, &alias) {
            if Congestion::parse(preferred)? != Congestion::parse(alias)? {
                bail!("conflicting TUIC congestion control parameters");
            }
        }
        let congestion = Congestion::parse(congestion.or(alias).as_deref().unwrap_or("cubic"))?;
        let alpn: Vec<String> = options
            .remove("alpn")
            .map(|value| value.split('|').map(String::from).collect())
            .unwrap_or_else(|| vec!["h3".into()]);
        if alpn.iter().any(|value| {
            value.is_empty()
                || value.len() > 255
                || value.chars().any(|ch| ch.is_control() || ch == ',')
        }) || alpn.iter().map(|value| 1 + value.len()).sum::<usize>() > 65535
        {
            bail!("TUIC alpn must be nonempty protocols of at most 255 bytes, separated by | without empty items");
        }
        let millis = |value: Option<String>, name: &str, default: u64| -> Result<Duration> {
            let value = value
                .map(|value| value.parse::<u64>())
                .transpose()
                .map_err(|_| anyhow!("invalid TUIC {name}"))?
                .unwrap_or(default);
            let duration = Duration::from_millis(value);
            if value == 0 || std::time::Instant::now().checked_add(duration).is_none() {
                bail!("TUIC {name} is out of range");
            }
            Ok(duration)
        };
        let heartbeat = millis(
            options.remove("heartbeat-interval"),
            "heartbeat-interval",
            10_000,
        )?;
        let request_timeout = millis(options.remove("request-timeout"), "request-timeout", 8_000)?;
        let _: quinn::IdleTimeout = heartbeat
            .checked_mul(3)
            .ok_or_else(|| anyhow!("TUIC heartbeat-interval is too large"))?
            .try_into()?;
        let boolean = |value: Option<String>, name: &str| -> Result<bool> {
            match value.as_deref() {
                None | Some("false" | "0") => Ok(false),
                Some("true" | "1") => Ok(true),
                _ => bail!("TUIC {name} must be true or false"),
            }
        };
        Ok(Self {
            server,
            port,
            uuid,
            password,
            sni: options.remove("sni"),
            skip: boolean(options.remove("skip-cert-verify"), "skip-cert-verify")?,
            alpn,
            disable_sni: boolean(options.remove("disable-sni"), "disable-sni")?,
            heartbeat,
            request_timeout,
            stream_udp: mode == "quic",
            congestion,
        })
    }
    pub fn parts(&self) -> Vec<String> {
        let uuid = hex::encode(self.uuid);
        let mut parts = vec![
            "tuic".into(),
            self.server.clone(),
            self.port.to_string(),
            format!("uuid={uuid}"),
            format!("password={}", self.password),
            format!("congestion-controller={}", self.congestion.name()),
            format!("alpn={}", self.alpn.join("|")),
            format!("heartbeat-interval={}", self.heartbeat.as_millis()),
            format!("request-timeout={}", self.request_timeout.as_millis()),
            format!(
                "udp-relay-mode={}",
                if self.stream_udp { "quic" } else { "native" }
            ),
        ];
        if let Some(sni) = &self.sni {
            parts.push(format!("sni={sni}"));
        }
        if self.skip {
            parts.push("skip-cert-verify=true".into());
        }
        if self.disable_sni {
            parts.push("disable-sni=true".into());
        }
        parts
    }
    async fn dial(&self) -> Result<(quinn::Endpoint, quinn::Connection)> {
        let peer = crate::util::resolve_proxy(&self.server, self.port)
            .await?
            .into_iter()
            .next()
            .ok_or_else(|| anyhow!("no TUIC server address"))?;
        let endpoint = match crate::quic_pipe::take()? {
            Some(pipe) => quinn::Endpoint::new_with_abstract_socket(
                quinn::EndpointConfig::default(),
                None,
                crate::quic_pipe::DatagramSocket::new(
                    pipe,
                    peer,
                    Target::new(&self.server, self.port),
                ),
                Arc::new(quinn::TokioRuntime),
            )?,
            None => quinn::Endpoint::new(
                quinn::EndpointConfig::default(),
                None,
                crate::util::udp_socket_std(&peer)?,
                Arc::new(quinn::TokioRuntime),
            )?,
        };
        let mut tls = crate::proxy::trojan::quic_tls_config(self.skip, b"h3")?;
        tls.alpn_protocols = self
            .alpn
            .iter()
            .map(|protocol| protocol.as_bytes().to_vec())
            .collect();
        tls.enable_sni = !self.disable_sni;
        let mut client = quinn::ClientConfig::new(Arc::new(
            quinn::crypto::rustls::QuicClientConfig::try_from(tls)?,
        ));
        let mut transport = quinn::TransportConfig::default();
        transport.congestion_controller_factory(self.congestion.factory());
        transport.keep_alive_interval(Some(self.heartbeat));
        transport.max_idle_timeout(Some(
            self.heartbeat
                .checked_mul(3)
                .ok_or_else(|| anyhow!("TUIC heartbeat-interval is too large"))?
                .try_into()?,
        ));
        client.transport_config(Arc::new(transport));
        let connection = tokio::time::timeout(
            self.request_timeout,
            endpoint.connect_with(client, peer, self.sni.as_deref().unwrap_or(&self.server))?,
        )
        .await.context("TUIC QUIC handshake timed out")?.context("TUIC QUIC handshake failed")?;
        crate::util::note_udp_reply(&connection.remote_address());
        let mut token = [0; 32];
        connection
            .export_keying_material(&mut token, &self.uuid, self.password.as_bytes())
            .map_err(|_| anyhow!("TUIC TLS exporter failed"))?;
        tokio::time::timeout(self.request_timeout, async {
            let mut auth = connection.open_uni().await?;
            let mut command = vec![5, 0];
            command.extend_from_slice(&self.uuid);
            command.extend_from_slice(&token);
            auth.write_all(&command).await?;
            auth.finish()?;
            Ok::<_, anyhow::Error>(())
        })
        .await.context("TUIC authentication timed out")?.context("TUIC authentication failed")?;
        let heartbeat = connection.clone();
        let heartbeat_interval = self.heartbeat;
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(heartbeat_interval);
            loop {
                tokio::select! {
                    _ = heartbeat.closed() => break,
                    _ = interval.tick() => { if heartbeat.send_datagram(Bytes::from_static(&[5,4])).is_err() { break; } },
                }
            }
        });
        Ok((endpoint, connection))
    }
    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        let (endpoint, connection) = self.dial().await?;
        let mut header = vec![5, 1];
        encode_address(target, &mut header)?;
        let (send, recv) = tokio::time::timeout(self.request_timeout, async {
            let (mut send, recv) = connection.open_bi().await?;
            send.write_all(&header).await?;
            Ok::<_, anyhow::Error>((send, recv))
        })
        .await.context("TUIC TCP stream setup timed out")?.context("TUIC TCP stream setup failed")?;
        // The connection is this stream's own (one per request): it is closed once the stream
        // is dropped, which also ends its heartbeat (that otherwise keeps it alive for good).
        // A short grace lets the last data written before the drop reach the server.
        struct CloseOnDrop(Option<(quinn::Endpoint, quinn::Connection)>);
        impl Drop for CloseOnDrop {
            fn drop(&mut self) {
                let Some((endpoint, connection)) = self.0.take() else { return };
                let close = async move {
                    let _ = tokio::time::timeout(Duration::from_secs(5), connection.closed()).await;
                    connection.close(0u32.into(), b"");
                    drop(endpoint);
                };
                if let Ok(runtime) = tokio::runtime::Handle::try_current() { runtime.spawn(close); }
            }
        }
        Ok(crate::util::keep_stream(
            Box::new(tokio::io::join(recv, send)),
            CloseOnDrop(Some((endpoint, connection))),
        ))
    }
    pub async fn open_udp(&self) -> Result<UdpPipe> {
        let (endpoint, connection) = self.dial().await?;
        let (app, mut side) = pipe_pair();
        let stream_mode = self.stream_udp;
        let request_timeout = self.request_timeout;
        tokio::spawn(async move {
            struct Close(quinn::Connection);
            impl Drop for Close {
                fn drop(&mut self) { self.0.close(0u32.into(), b"association closed"); }
            }
            let _close = Close(connection.clone());
            let _endpoint = endpoint;
            let association = rand::random::<u16>();
            let mut packet_id = rand::random::<u16>();
            let mut partial = HashMap::<u16, Assembly>::new();
            // Enclose the whole worker: awaits inside a selected branch (stream
            // credit, writes, incoming reads and channel backpressure) must cancel too.
            let closed = side.tx.clone();
            let run = async {
                loop {
                    let raw = tokio::select! {
                        _ = side.tx.closed() => break,
                        _ = connection.closed() => break,
                        packet = side.rx.recv() => {
                            let Some(packet) = packet else { break };
                            let max = if stream_mode { 65535 } else { connection.max_datagram_size().unwrap_or(1200) };
                            let Ok(frames) = fragment(association, packet_id, &packet, max) else { continue };
                            packet_id = packet_id.wrapping_add(1);
                            let mut failed = false;
                            for frame in frames {
                                if stream_mode {
                                    let result = tokio::time::timeout(request_timeout, async {
                                        let mut stream = connection.open_uni().await?;
                                        stream.write_all(&frame).await?;
                                        stream.finish()?;
                                        Ok::<_, anyhow::Error>(())
                                    }).await;
                                    if !matches!(result, Ok(Ok(()))) { failed = true; break; }
                                } else if connection.send_datagram(Bytes::from(frame)).is_err() { failed = true; break; }
                            }
                            if failed { break; } continue;
                        },
                        frame = connection.read_datagram() => match frame { Ok(frame) => frame.to_vec(), Err(_) => break },
                        stream = connection.accept_uni() => match stream {
                            Ok(mut stream) => match tokio::time::timeout(Duration::from_secs(5), stream.read_to_end(65535 + 300)).await { Ok(Ok(frame)) => frame, _ => continue },
                            Err(_) => break,
                        },
                    };
                    if let Some(packet) = reassemble(&raw, association, &mut partial) {
                        if side.tx.send(packet).await.is_err() {
                            break;
                        }
                    }
                    partial.retain(|_, value| value.started.elapsed() < Duration::from_secs(10));
                }
            };
            tokio::select! { _ = closed.closed() => {}, _ = run => {} }
            // No stream credit may be left. Dissociation is best effort and must
            // never prevent the connection owner from closing the association.
            let _ = tokio::time::timeout(Duration::from_millis(250), async {
                let mut stream = connection.open_uni().await?;
                let mut data = vec![5, 3];
                data.extend_from_slice(&association.to_be_bytes());
                stream.write_all(&data).await?;
                stream.finish()?;
                Ok::<_, anyhow::Error>(())
            }).await;
        });
        Ok(app)
    }
}
fn encode_address(target: &Target, output: &mut Vec<u8>) -> Result<()> {
    match &target.host {
        Host::Domain(name) => {
            if name.len() > 255 {
                bail!("TUIC domain too long");
            }
            output.extend_from_slice(&[0, name.len() as u8]);
            output.extend_from_slice(name.as_bytes());
        }
        Host::Ip(IpAddr::V4(ip)) => {
            output.push(1);
            output.extend_from_slice(&ip.octets());
        }
        Host::Ip(IpAddr::V6(ip)) => {
            output.push(2);
            output.extend_from_slice(&ip.octets());
        }
    }
    output.extend_from_slice(&target.port.to_be_bytes());
    Ok(())
}
fn decode_address(input: &[u8]) -> Option<(Option<Target>, usize)> {
    let (host, size) = match *input.first()? {
        0xff => return Some((None, 1)),
        0 => {
            let len = *input.get(1)? as usize;
            (
                Host::Domain(std::str::from_utf8(input.get(2..2 + len)?).ok()?.into()),
                2 + len,
            )
        }
        1 => (
            Host::Ip(IpAddr::V4(Ipv4Addr::from(
                <[u8; 4]>::try_from(input.get(1..5)?).ok()?,
            ))),
            5,
        ),
        2 => (
            Host::Ip(IpAddr::V6(Ipv6Addr::from(
                <[u8; 16]>::try_from(input.get(1..17)?).ok()?,
            ))),
            17,
        ),
        _ => return None,
    };
    Some((
        Some(Target {
            host,
            port: u16::from_be_bytes(input.get(size..size + 2)?.try_into().ok()?),
        }),
        size + 2,
    ))
}
fn fragment(association: u16, id: u16, packet: &Packet, max: usize) -> Result<Vec<Vec<u8>>> {
    if packet.data.len() > 65507 {
        bail!("TUIC UDP payload too large");
    }
    let mut address = Vec::new();
    encode_address(&packet.addr, &mut address)?;
    let room = max
        .checked_sub(10 + address.len())
        .filter(|room| *room > 0)
        .ok_or_else(|| anyhow!("TUIC datagram capacity too small"))?;
    let total = packet.data.len().div_ceil(room).max(1);
    if total > 255 {
        bail!("too many TUIC fragments");
    }
    let mut output = Vec::new();
    for index in 0..total {
        let part = &packet.data
            [(index * room).min(packet.data.len())..((index + 1) * room).min(packet.data.len())];
        let mut frame = vec![5, 2];
        frame.extend_from_slice(&association.to_be_bytes());
        frame.extend_from_slice(&id.to_be_bytes());
        frame.extend_from_slice(&[total as u8, index as u8]);
        frame.extend_from_slice(&(part.len() as u16).to_be_bytes());
        if index == 0 {
            frame.extend_from_slice(&address);
        } else {
            frame.push(0xff);
        }
        frame.extend_from_slice(part);
        output.push(frame);
    }
    Ok(output)
}
struct Assembly {
    started: std::time::Instant,
    address: Option<Target>,
    parts: Vec<Option<Vec<u8>>>,
    size: usize,
}
fn reassemble(
    raw: &[u8],
    association: u16,
    partial: &mut HashMap<u16, Assembly>,
) -> Option<Packet> {
    partial.retain(|_, value| value.started.elapsed() < Duration::from_secs(10));
    if raw.get(..2)? != [5, 2] || u16::from_be_bytes(raw.get(2..4)?.try_into().ok()?) != association
    {
        return None;
    }
    let id = u16::from_be_bytes(raw.get(4..6)?.try_into().ok()?);
    let (total, index) = (*raw.get(6)? as usize, *raw.get(7)? as usize);
    if total == 0 || index >= total {
        return None;
    }
    let size = u16::from_be_bytes(raw.get(8..10)?.try_into().ok()?) as usize;
    let (address, consumed) = decode_address(raw.get(10..)?)?;
    let payload = raw.get(10 + consumed..)?;
    if size != payload.len() || (index == 0) != address.is_some() {
        return None;
    }
    if partial.len() >= 128 && !partial.contains_key(&id) {
        return None;
    }
    let state = partial.entry(id).or_insert_with(|| Assembly {
        started: std::time::Instant::now(),
        address: None,
        parts: vec![None; total],
        size: 0,
    });
    if state.parts.len() != total || state.parts[index].is_some() {
        return None;
    }
    state.size += size;
    if state.size > 65507 {
        partial.remove(&id);
        return None;
    }
    if address.is_some() {
        state.address = address;
    }
    state.parts[index] = Some(payload.to_vec());
    if state.parts.iter().any(Option::is_none) {
        return None;
    }
    let state = partial.remove(&id)?;
    Some(Packet {
        addr: state.address?,
        data: state.parts.into_iter().flatten().flatten().collect(),
    })
}

#[cfg(test)]
mod tests;
