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
mod tests {
    #[tokio::test]
    async fn exhausted_uni_credit_cannot_retain_a_udp_worker() {
        // Keep the authentication stream unread; no second stream can open.
        for (upload, dispose) in [(false, true), (true, true), (true, false)] {
            let mut config = server_config();
            let mut transport = quinn::TransportConfig::default();
            transport.max_concurrent_uni_streams(1u32.into());
            config.transport_config(Arc::new(transport));
            let (path, endpoint) = crate::quic_pipe::test_server(config).unwrap();
            let (ready, waiting) = tokio::sync::oneshot::channel();
            let peer = tokio::spawn(async move {
                let connection = endpoint.accept().await.unwrap().await.unwrap();
                let _auth = connection.accept_uni().await.unwrap();
                ready.send(()).unwrap();
                tokio::time::timeout(Duration::from_secs(2), connection.closed()).await.expect("UDP worker never closed its QUIC connection");
            });
            let (_, crate::config::ProxyDef::Tuic(mut node)) = crate::config::parse_proxy(
                "T=tuic,127.0.0.1,443,uuid=01010101-0101-0101-0101-010101010101,password=secret,sni=localhost,skip-cert-verify=true,alpn=tuic-test,udp-relay-mode=quic"
            ).unwrap() else { panic!() };
            node.request_timeout = Duration::from_millis(50);
            let mut pipe = crate::quic_pipe::through(path, node.open_udp()).await.unwrap();
            waiting.await.unwrap();
            if upload {
                pipe.tx.send(Packet { addr: Target::new("1.1.1.1", 53), data: b"query".to_vec() }).await.unwrap();
                tokio::task::yield_now().await;
            }
            if dispose {
                drop(pipe);
            } else {
                // A live pipe must also stop once a send misses its deadline.
                assert!(tokio::time::timeout(Duration::from_secs(2), pipe.rx.recv()).await.unwrap().is_none());
            }
            peer.await.unwrap();
        }
    }

    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    fn server_config() -> quinn::ServerConfig {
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
        tls.alpn_protocols = vec![b"tuic-test".to_vec()];
        quinn::ServerConfig::with_crypto(Arc::new(
            quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap(),
        ))
    }

    #[tokio::test]
    async fn memory_peer_verifies_v5_exporter_and_relays_tcp_and_both_udp_modes() {
        for stream_udp in [false, true] {
            for udp in [false, true] {
                let (path, endpoint) = crate::quic_pipe::test_server(server_config()).unwrap();
                let peer = tokio::spawn(async move {
                    let connection = endpoint.accept().await.unwrap().await.unwrap();
                    let negotiated = connection
                        .handshake_data()
                        .unwrap()
                        .downcast::<quinn::crypto::rustls::HandshakeData>()
                        .unwrap();
                    assert_eq!(
                        negotiated.protocol.as_deref(),
                        Some(b"tuic-test".as_slice())
                    );
                    assert!(
                        negotiated.server_name.is_none(),
                        "disable-sni must reach TLS"
                    );
                    let mut auth = connection.accept_uni().await.unwrap();
                    let bytes = auth.read_to_end(50).await.unwrap();
                    assert_eq!(bytes.len(), 50);
                    assert_eq!(&bytes[..2], &[5, 0]);
                    assert_eq!(&bytes[2..18], &[1; 16]);
                    let mut expected = [0; 32];
                    connection
                        .export_keying_material(&mut expected, &[1; 16], b"secret")
                        .unwrap();
                    assert_eq!(&bytes[18..], &expected);
                    if udp {
                        for expected in [b"ping".to_vec(), (0..5000).map(|i| i as u8).collect()] {
                            let mut frames = Vec::new();
                            let mut payloads = Vec::new();
                            let mut association = None;
                            let mut packet_id = None;
                            loop {
                                let raw = if stream_udp {
                                    connection
                                        .accept_uni()
                                        .await
                                        .unwrap()
                                        .read_to_end(65535 + 300)
                                        .await
                                        .unwrap()
                                } else {
                                    let raw = connection.read_datagram().await.unwrap();
                                    if raw.as_ref() == [5, 4] {
                                        continue;
                                    }
                                    raw.to_vec()
                                };
                                // This peer parses the wire directly rather than using our codecs.
                                assert_eq!(&raw[..2], &[5, 2]);
                                let this_association =
                                    u16::from_be_bytes(raw[2..4].try_into().unwrap());
                                assert_eq!(
                                    *association.get_or_insert(this_association),
                                    this_association
                                );
                                let this_id = u16::from_be_bytes(raw[4..6].try_into().unwrap());
                                assert_eq!(*packet_id.get_or_insert(this_id), this_id);
                                let total = usize::from(raw[6]);
                                let index = usize::from(raw[7]);
                                assert!(total > 0 && index < total);
                                if payloads.is_empty() {
                                    payloads.resize(total, None);
                                }
                                assert_eq!(payloads.len(), total);
                                assert!(payloads[index].is_none());
                                let start = if index == 0 {
                                    assert_eq!(&raw[10..12], &[0, 11]);
                                    assert_eq!(&raw[12..23], b"example.com");
                                    assert_eq!(&raw[23..25], &5353u16.to_be_bytes());
                                    25
                                } else {
                                    assert_eq!(raw[10], 0xff);
                                    11
                                };
                                assert_eq!(
                                    usize::from(u16::from_be_bytes(raw[8..10].try_into().unwrap())),
                                    raw.len() - start
                                );
                                payloads[index] = Some(raw[start..].to_vec());
                                frames.push(raw);
                                if payloads.iter().all(Option::is_some) {
                                    break;
                                }
                            }
                            assert_eq!(
                                payloads
                                    .into_iter()
                                    .flat_map(Option::unwrap)
                                    .collect::<Vec<_>>(),
                                expected
                            );
                            if expected.len() == 5000 && !stream_udp {
                                assert!(frames.len() > 1);
                            }
                            // Reverse the fragments to exercise the client's network receive path.
                            for frame in frames.into_iter().rev() {
                                if stream_udp {
                                    let mut stream = connection.open_uni().await.unwrap();
                                    stream.write_all(&frame).await.unwrap();
                                    stream.finish().unwrap();
                                } else {
                                    connection.send_datagram(Bytes::from(frame)).unwrap();
                                }
                            }
                        }
                    } else {
                        let (mut send, mut recv) = connection.accept_bi().await.unwrap();
                        let mut request = [0; 21];
                        recv.read_exact(&mut request).await.unwrap();
                        assert_eq!(&request[..4], &[5, 1, 0, 11]);
                        assert_eq!(&request[4..15], b"example.com");
                        assert_eq!(&request[15..17], &443u16.to_be_bytes());
                        assert_eq!(&request[17..], b"ping");
                        send.write_all(b"pong").await.unwrap();
                        send.finish().unwrap();
                    }
                    connection.closed().await;
                });
                let mode = if stream_udp { "quic" } else { "native" };
                let (_, crate::config::ProxyDef::Tuic(node)) = crate::config::parse_proxy(&format!(
                    "T=tuic,127.0.0.1,443,uuid=01010101-0101-0101-0101-010101010101,password=secret,sni=localhost,skip-cert-verify=true,alpn=tuic-test,disable-sni=true,udp-relay-mode={mode}"
                )).unwrap() else { panic!() };
                let exchange = async {
                    if udp {
                        let mut pipe = crate::quic_pipe::through(path, node.open_udp())
                            .await
                            .unwrap();
                        for payload in [b"ping".to_vec(), (0..5000).map(|i| i as u8).collect()] {
                            pipe.tx
                                .send(Packet {
                                    addr: Target::new("example.com", 5353),
                                    data: payload.clone(),
                                })
                                .await
                                .unwrap();
                            let response = pipe.rx.recv().await.unwrap();
                            assert_eq!(response.addr.to_string(), "example.com:5353");
                            assert_eq!(response.data, payload);
                        }
                    } else {
                        let mut wire = crate::quic_pipe::through(
                            path,
                            node.connect(&Target::new("example.com", 443)),
                        )
                        .await
                        .unwrap();
                        wire.write_all(b"ping").await.unwrap();
                        let mut response = [0; 4];
                        wire.read_exact(&mut response).await.unwrap();
                        assert_eq!(&response, b"pong");
                    }
                };
                let result = tokio::time::timeout(Duration::from_secs(4), exchange).await;
                peer.abort();
                if let Err(error) = peer.await {
                    assert!(error.is_cancelled(), "peer failed: {error}");
                }
                result.unwrap();
            }
        }
    }

    #[tokio::test]
    async fn request_timeout_bounds_an_unresponsive_handshake() {
        let (path, _blackhole) = pipe_pair();
        let (_, crate::config::ProxyDef::Tuic(node)) = crate::config::parse_proxy(
            "T=tuic,127.0.0.1,443,uuid=01010101-0101-0101-0101-010101010101,password=p,request-timeout=20"
        ).unwrap() else { panic!() };
        let result = tokio::time::timeout(
            Duration::from_secs(1),
            crate::quic_pipe::through(path, node.open_udp()),
        )
        .await;
        let Err(error) = result.unwrap() else { panic!("unresponsive QUIC handshake succeeded") };
        assert!(error.to_string().contains("TUIC QUIC handshake timed out"), "{error:#}");
    }

    #[test]
    fn quic_options_roundtrip_and_reject_invalid_values() {
        let base = "T=tuic,tuic.example,443,uuid=01010101-0101-0101-0101-010101010101,password=secret";
        let line = format!("{base},alpn=h3|tuic,heartbeat-interval=12000,request-timeout=7000,disable-sni=true,skip-cert-verify=1");
        let (_, proxy) = crate::config::parse_proxy(&line).unwrap();
        let exported = proxy.to_line("T");
        let (_, imported) = crate::config::parse_proxy(&exported).unwrap();
        assert_eq!(exported, imported.to_line("T"));
        let yaml = "proxies:\n- name: T\n  type: tuic\n  server: tuic.example\n  port: 443\n  uuid: 01010101-0101-0101-0101-010101010101\n  password: secret\n  alpn: [h3, tuic]\n  heartbeat-interval: 12000\n  request-timeout: 7000\n  disable-sni: true\n  skip-cert-verify: true\n";
        let (nodes, skipped) = crate::yaml_nodes::parse(yaml).unwrap();
        assert!(skipped.is_empty(), "{skipped:?}");
        assert_eq!(nodes[0].1.to_line("T"), exported);
        let (_, linked) = crate::subscription::parse_link("tuic://01010101-0101-0101-0101-010101010101:secret@tuic.example:443?alpn=h3%2Ctuic&heartbeat-interval=12000&request-timeout=7000&disable-sni=true&insecure=1").unwrap();
        assert_eq!(linked.to_line("T"), exported);
        for option in [
            "alpn=",
            "alpn=h3||tuic",
            "alpn=|h3",
            "alpn=h3|",
            "heartbeat-interval=0",
            "request-timeout=0",
            "heartbeat-interval=18446744073709551615",
            "skip-cert-verify=perhaps",
            "disable-sni=perhaps",
        ] {
            assert!(
                crate::config::parse_proxy(&format!("{base},{option}")).is_err(),
                "{option}"
            );
        }
        assert!(crate::config::parse_proxy(&format!("{base},alpn={}", "a".repeat(256))).is_err());
        assert!(crate::config::parse_proxy(&format!("{base},alpn={}", "a".repeat(255))).is_ok());
    }
    #[test]
    fn congestion_controllers_are_real_quinn_factories_and_roundtrip_all_import_formats() {
        for name in ["cubic", "new_reno", "bbr"] {
            let line = format!("T=tuic,localhost,443,uuid=01010101-0101-0101-0101-010101010101,password=secret,congestion-controller={name}");
            let (_, proxy) = crate::config::parse_proxy(&line).unwrap();
            let crate::config::ProxyDef::Tuic(node) = proxy else {
                panic!()
            };
            let factory = node.congestion.factory();
            let controller = factory.build(std::time::Instant::now(), 1200);
            assert!(controller.initial_window() > 0);
            let controller = controller.into_any();
            assert!(match name {
                "cubic" => controller.is::<quinn::congestion::Cubic>(),
                "new_reno" => controller.is::<quinn::congestion::NewReno>(),
                _ => controller.is::<quinn::congestion::Bbr>(),
            });
            assert!(node
                .parts()
                .contains(&format!("congestion-controller={name}")));
            let link = format!("tuic://01010101-0101-0101-0101-010101010101:secret@localhost:443?congestion_control={name}");
            let (_, crate::config::ProxyDef::Tuic(imported)) =
                crate::subscription::parse_link(&link).unwrap()
            else {
                panic!()
            };
            assert_eq!(imported.congestion, node.congestion);
            let yaml = format!("proxies:\n - name: T\n   type: tuic\n   server: tuic.example\n   port: 443\n   uuid: 01010101-0101-0101-0101-010101010101\n   password: secret\n   congestion-controller: {name}\n");
            let (nodes, skipped) = crate::yaml_nodes::parse(&yaml).unwrap();
            assert!(skipped.is_empty());
            let crate::config::ProxyDef::Tuic(imported) = &nodes[0].1 else {
                panic!()
            };
            assert_eq!(imported.congestion, node.congestion);
        }
        assert!(crate::config::parse_proxy("T=tuic,localhost,443,uuid=01010101-0101-0101-0101-010101010101,password=p,congestion-controller=unknown").is_err());
        assert!(crate::config::parse_proxy("T=tuic,localhost,443,uuid=01010101-0101-0101-0101-010101010101,password=p,congestion-controller=bbr,congestion-control=cubic").is_err());
    }
    #[test]
    fn fragmented_datagrams_reassemble_out_of_order_and_validate_sessions() {
        let packet = Packet {
            addr: Target::new("example.com", 5353),
            data: (0..5000).map(|i| i as u8).collect(),
        };
        let frames = fragment(7, 9, &packet, 1200).unwrap();
        assert!(frames.len() > 1);
        assert!(frames.iter().all(|v| v.len() <= 1200));
        let mut partial = HashMap::new();
        assert!(reassemble(&frames[0], 8, &mut partial).is_none());
        for frame in frames.iter().skip(1).rev() {
            assert!(reassemble(frame, 7, &mut partial).is_none());
        }
        assert!(reassemble(&frames[1], 7, &mut partial).is_none());
        let reply = reassemble(&frames[0], 7, &mut partial).unwrap();
        assert_eq!(reply.data, packet.data);
        assert_eq!(reply.addr.to_string(), packet.addr.to_string());
        assert!(partial.is_empty());
        let mut bad = frames[0].clone();
        bad[6] = 0;
        assert!(reassemble(&bad, 7, &mut partial).is_none());
    }
}
