//! RFC 9484 CONNECT-IP over HTTP/2 or HTTP/3, with optional mTLS and
//! server-assigned local addresses. No kernel interface or host routes are needed.
use crate::{
    transport::Transport,
    udp::{pipe_pair, Packet, UdpPipe},
    util::{BoxStream, Target},
};
use anyhow::{anyhow, bail, Result};
use base64::Engine;
use std::{
    collections::HashMap,
    net::{IpAddr, SocketAddr},
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWriteExt},
    sync::{mpsc, Mutex},
};
use tokio_smoltcp::{
    smoltcp::{
        iface,
        phy::{DeviceCapabilities, Medium},
        wire::{HardwareAddress, IpCidr},
    },
    Net, NetConfig,
};

#[derive(Clone, Debug)]
pub struct Config {
    pub server: String,
    pub port: u16,
    path: String,
    sni: Option<String>,
    skip: bool,
    username: Option<String>,
    password: Option<String>,
    addresses: Vec<IpCidr>,
    mtu: usize,
    http3: bool,
    identity: crate::proxy::h3_tunnel::ClientIdentity,
}
impl Config {
    pub fn parse(server: String, port: u16, params: &mut HashMap<String, String>) -> Result<Self> {
        let raw_addresses = params.remove("local-address").unwrap_or_default();
        let addresses = raw_addresses
            .split('|')
            .filter(|v| !v.is_empty() && *v != "auto")
            .map(|v| {
                v.parse()
                    .map_err(|_| anyhow!("invalid MASQUE local-address"))
            })
            .collect::<Result<Vec<IpCidr>>>()?;
        if addresses.len() > 2
            || addresses.len() == 2
                && addresses[0].address().version() == addresses[1].address().version()
        {
            bail!("MASQUE needs one local-address per IP family");
        }
        let path = params.remove("path").unwrap_or_else(|| "/".into());
        if !path.starts_with('/') {
            bail!("MASQUE path must start with /");
        }
        let username = params.remove("username");
        let password = params.remove("password");
        if username.is_some() != password.is_some()
            || username.as_ref().is_some_and(|v| v.contains(':'))
        {
            bail!("invalid MASQUE Basic credentials");
        }
        let mtu = params
            .remove("mtu")
            .map_or(Ok(1280), |v| v.parse::<usize>())?;
        if !(1280..=9000).contains(&mtu) {
            bail!("MASQUE mtu must be 1280 through 9000");
        }
        let http3 = match params.remove("http-version").as_deref() {
            None | Some("h2" | "http2") => false,
            Some("h3" | "http3" | "quic") => true,
            _ => bail!("MASQUE http-version must be h2 or h3"),
        };
        let identity = crate::proxy::h3_tunnel::ClientIdentity::parse(params)?;
        Ok(Self {
            server,
            port,
            path,
            username,
            password,
            addresses,
            mtu,
            http3,
            identity,
            sni: params.remove("sni"),
            skip: matches!(
                params.remove("skip-cert-verify").as_deref(),
                Some("true" | "1")
            ),
        })
    }
    pub fn parts(&self) -> Vec<String> {
        let mut parts = vec![
            "masque".into(),
            self.server.clone(),
            self.port.to_string(),
            format!("path={}", self.path),
            format!(
                "local-address={}",
                if self.addresses.is_empty() {
                    "auto".to_string()
                } else {
                    self.addresses
                        .iter()
                        .map(ToString::to_string)
                        .collect::<Vec<_>>()
                        .join("|")
                }
            ),
            format!("mtu={}", self.mtu),
        ];
        for (key, value) in [
            ("sni", &self.sni),
            ("username", &self.username),
            ("password", &self.password),
        ] {
            if let Some(value) = value {
                parts.push(format!("{key}={value}"));
            }
        }
        if self.skip {
            parts.push("skip-cert-verify=true".into());
        }
        if self.http3 {
            parts.push("http-version=h3".into());
        }
        self.identity.parts(&mut parts);
        parts
    }
    pub fn resolve_paths(&mut self, base: &std::path::Path) {
        self.identity.resolve_paths(base);
    }
}
pub struct Masque {
    config: Config,
    transport: Transport,
    live: Mutex<Option<Arc<Live>>>,
}
struct Live {
    route: Option<Vec<String>>,
    nets: Vec<Net>,
    outgoing: mpsc::Sender<Vec<u8>>,
    mtu: usize,
    addresses: Vec<IpCidr>,
    tasks: Vec<tokio::task::JoinHandle<()>>,
}
impl Drop for Live {
    fn drop(&mut self) {
        for task in &self.tasks {
            task.abort();
        }
    }
}
impl Masque {
    pub fn requires_udp(&self) -> bool {
        self.config.http3
    }
    pub fn new(config: Config) -> Result<Self> {
        let transport = Transport::http2_identity(
            config.server.clone(),
            config.port,
            config.sni.clone(),
            config.skip,
            &config.identity,
        )?;
        Ok(Self {
            config,
            transport,
            live: Mutex::new(None),
        })
    }
    async fn current(&self) -> Result<Arc<Live>> {
        let mut cache = self.live.lock().await;
        let supplied = crate::transport::supplied() || crate::quic_pipe::supplied();
        let route = if supplied { crate::quic_pipe::route() } else { Some(Vec::new()) };
        if route.is_some() {
            if let Some(live) = cache
                .as_ref()
                .filter(|v| v.route == route && v.tasks.iter().all(|task| !task.is_finished()))
            {
                return Ok(live.clone());
            }
        }
        let config = &self.config;
        let host = if config.server.contains(':') {
            format!("[{}]", config.server)
        } else {
            config.server.clone()
        };
        let mut request = http::Request::builder()
            .method("CONNECT")
            .uri(format!("https://{host}:{}{}", config.port, config.path))
            .header("capsule-protocol", "?1");
        if let Some((user, pass)) = config.username.as_ref().zip(config.password.as_ref()) {
            request = request.header(
                "proxy-authorization",
                format!(
                    "Basic {}",
                    base64::engine::general_purpose::STANDARD.encode(format!("{user}:{pass}"))
                ),
            );
        }
        let mut request = request.body(())?;
        let (wire, datagrams) = if config.http3 {
            request
                .extensions_mut()
                .insert(h3::ext::Protocol::CONNECT_IP);
            let mut tls = crate::proxy::trojan::quic_tls_config(config.skip, b"h3")?;
            config.identity.apply(&mut tls)?;
            crate::proxy::h3_tunnel::open(
                &config.server,
                config.port,
                config.sni.as_deref(),
                tls,
                request,
                true,
            )
            .await?
        } else {
            request
                .extensions_mut()
                .insert(h2::ext::Protocol::from_static("connect-ip"));
            let wire = tokio::time::timeout(Duration::from_secs(15), async {
                crate::proxy::h2_connect::request_tunnel(self.transport.connect().await?, request).await
            })
            .await??;
            (wire, None)
        };
        let (mut read, mut write) = tokio::io::split(wire);
        let mut requested = Vec::new();
        let dynamic = vec![
            "0.0.0.0/0".parse::<IpCidr>().expect("static CIDR"),
            "::/0".parse::<IpCidr>().expect("static CIDR"),
        ];
        let requested_addresses = if config.addresses.is_empty() {
            &dynamic
        } else {
            &config.addresses
        };
        for (index, address) in requested_addresses.iter().enumerate() {
            varint((index + 1) as u64, &mut requested);
            match IpAddr::from(address.address()) {
                IpAddr::V4(ip) => {
                    requested.push(4);
                    requested.extend_from_slice(&ip.octets());
                }
                IpAddr::V6(ip) => {
                    requested.push(6);
                    requested.extend_from_slice(&ip.octets());
                }
            }
            requested.push(if config.addresses.is_empty() {
                0
            } else if IpAddr::from(address.address()).is_ipv4() {
                32
            } else {
                128
            });
        }
        write.write_all(&capsule(2, &requested)).await?;
        write.flush().await?;
        let addresses = tokio::time::timeout(Duration::from_secs(10), async {
            for _ in 0..32 {
                let kind = read_varint(&mut read).await?;
                let size = read_varint(&mut read).await?;
                if size > 65535 {
                    bail!("MASQUE assignment capsule too large");
                }
                let mut data = vec![0; size as usize];
                read.read_exact(&mut data).await?;
                if kind == 1 {
                    return parse_assignment(&data, &config.addresses).await;
                }
            }
            bail!("MASQUE did not assign requested local addresses")
        })
        .await??;
        let (outgoing, mut rx) = mpsc::channel::<Vec<u8>>(256);
        let mut nets = Vec::new();
        let mut receivers = Vec::new();
        for address in &addresses {
            let (tx, rx) = mpsc::channel(256);
            receivers.push((IpAddr::from(address.address()).is_ipv4(), tx));
            let mut caps = DeviceCapabilities::default();
            caps.medium = Medium::Ip;
            caps.max_transmission_unit = if IpAddr::from(address.address()).is_ipv4() {
                datagrams.as_ref().and_then(|d| d.max_payload_size()).map_or(config.mtu, |size| config.mtu.min(size.saturating_sub(1)))
            } else { config.mtu };
            log::debug!("MASQUE IP MTU {} (configured {}, HTTP datagram capacity {:?})", caps.max_transmission_unit, config.mtu, datagrams.as_ref().and_then(|d| d.max_payload_size()));
            let device = crate::proxy::wireguard::Device {
                rx,
                tx: tokio_util::sync::PollSender::new(outgoing.clone()),
                caps,
                fragments: Default::default(),
            };
            let mut interface = iface::Config::new(HardwareAddress::Ip);
            interface.random_seed = rand::random();
            nets.push(Net::new(
                device,
                NetConfig::new(interface, *address, vec![address.address()]),
            ));
        }
        let raw_outgoing = outgoing.clone();
        let mtu = datagrams.as_ref().and_then(|d| d.max_payload_size()).map_or(config.mtu, |size| config.mtu.min(size.saturating_sub(1)));
        drop(outgoing);
        let outgoing_datagrams = datagrams.clone();
        let upload = tokio::spawn(async move {
            let result = async {
                while let Some(packet) = rx.recv().await {
                    let mut payload = vec![0];
                    payload.extend_from_slice(&packet);
                    if let Some(datagrams) = &outgoing_datagrams {
                        if datagrams.send(&payload)? {
                            continue;
                        }
                    }
                    log::debug!("MASQUE reliable fallback: {} bytes, HTTP datagram capacity {:?}", payload.len(), outgoing_datagrams.as_ref().and_then(|d| d.max_payload_size()));
                    write.write_all(&capsule(0, &payload)).await?;
                    write.flush().await?;
                }
                Ok::<_, anyhow::Error>(())
            }
            .await;
            if let Err(error) = result {
                log::debug!("MASQUE upload: {error:#}");
            }
        });
        let assigned_addresses = addresses.clone();
        let download = tokio::spawn(async move {
            let result: Result<()> = async {
                loop {
                    // Keep an in-progress reliable capsule read alive when an
                    // unreliable datagram arrives; cancelling a partial header
                    // read would corrupt framing.
                    let capsule = async {
                        let kind = read_varint(&mut read).await?;
                        let size = read_varint(&mut read).await?;
                        if size > 1024 * 1024 {
                            bail!("MASQUE capsule exceeds 1 MiB");
                        }
                        let mut data = vec![0; size as usize];
                        read.read_exact(&mut data).await?;
                        Ok::<_, anyhow::Error>((kind, data))
                    };
                    tokio::pin!(capsule);
                    let (kind, data) = loop {
                        if let Some(datagrams) = &datagrams {
                            tokio::select! {
                                result = &mut capsule => break result?,
                                data = datagrams.receive() => {
                                    deliver_packet(&data?, &receivers).await?;
                                }
                            }
                        } else {
                            break capsule.await?;
                        }
                    };
                    if kind == 1 {
                        validate_assignment(&data, &assigned_addresses).await?;
                        continue;
                    }
                    if kind == 0 {
                        deliver_packet(&data, &receivers).await?;
                    }
                }
            }
            .await;
            if let Err(error) = result {
                log::debug!("MASQUE download: {error:#}");
            }
        });
        let live = Arc::new(Live {
            route: route.clone(),
            nets,
            outgoing: raw_outgoing,
            mtu,
            addresses,
            tasks: vec![upload, download],
        });
        if route.is_some() {
            *cache = Some(live.clone());
        }
        Ok(live)
    }
    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        let live = self.current().await?;
        // Every address the tunnel can reach is tried in turn; the last failure is reported
        // only when none of them answers.
        let mut last = None;
        for address in crate::util::resolve(&target.host_str(), target.port).await? {
            if let Some((net, _)) = live
                .nets
                .iter()
                .zip(&live.addresses)
                .find(|(_, local)| IpAddr::from(local.address()).is_ipv4() == address.is_ipv4())
            {
                match tokio::time::timeout(Duration::from_secs(15), net.tcp_connect(address)).await {
                    Ok(Ok(wire)) => return Ok(crate::util::keep_stream(Box::new(wire), live)),
                    Ok(Err(e)) => last = Some(anyhow::Error::from(e).context(format!("connect {address}"))),
                    Err(elapsed) => last = Some(elapsed.into()),
                }
            }
        }
        Err(crate::connection_failure::tag(last.unwrap_or_else(|| anyhow!("MASQUE has no address for destination family")), crate::connection_failure::Stage::Target, crate::connection_failure::Code::Connect))
    }
    pub async fn open_udp(&self) -> Result<UdpPipe> {
        let live = self.current().await?;
        let mut sockets = Vec::new();
        let mut incoming = tokio::task::JoinSet::new();
        let (app, mut side) = pipe_pair();
        for (net, local) in live.nets.iter().zip(&live.addresses) {
            let socket = Arc::new(
                net.udp_bind(SocketAddr::new(local.address().into(), 0))
                    .await?,
            );
            sockets.push(socket.clone());
            let tx = side.tx.clone();
            incoming.spawn(async move {
                let mut data = vec![0; 65535];
                while let Ok((count, source)) = socket.recv_from(&mut data).await {
                    if tx
                        .send(Packet {
                            addr: source.into(),
                            data: data[..count].to_vec(),
                        })
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
            });
        }
        tokio::spawn(crate::dns::privacy::inherit(async move {
            let _live = live;
            loop {
                tokio::select! {
                    _=side.tx.closed()=>break,
                    _=incoming.join_next()=>break,
                    packet=side.rx.recv()=>match packet {Some(packet)=>{
                        if let Ok(addresses)=crate::util::resolve(&packet.addr.host_str(),packet.addr.port).await {
                            for address in addresses {if let Some(socket)=sockets.iter().find(|s|s.local_addr().is_ok_and(|a|a.is_ipv4()==address.is_ipv4())){let _=crate::tunnel_udp::send(socket,&packet.data,address,_live.mtu,&_live.outgoing).await;break;}}
                        }
                    },None=>break},
                }
            }
        }));
        Ok(app)
    }

    pub async fn echo(&self, destination: IpAddr, payload: &[u8]) -> Result<Vec<u8>> {
        use tokio_smoltcp::smoltcp::wire::{IpProtocol, IpVersion};
        if payload.len() < 8 {
            bail!("MASQUE ICMP packet is too short");
        }
        let live = self.current().await?;
        let (net, address) = live
            .nets
            .iter()
            .zip(&live.addresses)
            .find(|(_, address)| IpAddr::from(address.address()).is_ipv4() == destination.is_ipv4())
            .ok_or_else(|| anyhow!("MASQUE has no address for ICMP destination family"))?;
        let source = IpAddr::from(address.address());
        let socket = net
            .raw_socket(
                if destination.is_ipv4() {
                    IpVersion::Ipv4
                } else {
                    IpVersion::Ipv6
                },
                if destination.is_ipv4() {
                    IpProtocol::Icmp
                } else {
                    IpProtocol::Icmpv6
                },
            )
            .await?;
        let mut message = payload.to_vec();
        crate::icmp::repair_checksum(&mut message, source, destination);
        let header_length = if destination.is_ipv4() { 20 } else { 40 };
        if message.len() + header_length > self.config.mtu {
            bail!("MASQUE ICMP packet exceeds tunnel MTU");
        }
        let mut packet = vec![0; header_length];
        match (source, destination) {
            (IpAddr::V4(source), IpAddr::V4(destination)) => {
                packet[0] = 0x45;
                packet[2..4]
                    .copy_from_slice(&((header_length + message.len()) as u16).to_be_bytes());
                packet[8] = 64;
                packet[9] = 1;
                packet[12..16].copy_from_slice(&source.octets());
                packet[16..20].copy_from_slice(&destination.octets());
                let checksum = crate::icmp::checksum(&packet);
                packet[10..12].copy_from_slice(&checksum.to_be_bytes());
            }
            (IpAddr::V6(source), IpAddr::V6(destination)) => {
                packet[0] = 0x60;
                packet[4..6].copy_from_slice(&(message.len() as u16).to_be_bytes());
                packet[6] = 58;
                packet[7] = 64;
                packet[8..24].copy_from_slice(&source.octets());
                packet[24..40].copy_from_slice(&destination.octets());
            }
            _ => unreachable!(),
        }
        packet.extend_from_slice(&message);
        tokio::time::timeout(Duration::from_secs(5), async {
            socket.send(&packet).await?;
            let mut bytes = vec![0; 65535];
            loop {
                let length = socket.recv(&mut bytes).await?;
                let packet = &bytes[..length];
                let offset = if destination.is_ipv4() {
                    usize::from(packet.first().copied().unwrap_or(0) & 15) * 4
                } else {
                    40
                };
                let Some(reply) = packet.get(offset..) else {
                    continue;
                };
                if crate::icmp::matches_response(&message, reply, destination) {
                    return Ok(reply.to_vec());
                }
            }
        })
        .await?
    }
}

async fn deliver_packet(
    mut data: &[u8],
    receivers: &[(bool, mpsc::Sender<std::io::Result<Vec<u8>>>)],
) -> Result<()> {
    let Ok(context) = read_varint(&mut data).await else {
        return Ok(());
    };
    if context != 0 {
        return Ok(());
    }
    let Some(first) = data.first() else {
        return Ok(());
    };
    if !matches!(first >> 4, 4 | 6) {
        return Ok(());
    }
    if let Some((_, receiver)) = receivers.iter().find(|(v4, _)| *v4 == (first >> 4 == 4)) {
        receiver
            .send(Ok(data.to_vec()))
            .await
            .map_err(|_| anyhow!("MASQUE network stack closed"))?;
    }
    Ok(())
}
fn varint(value: u64, out: &mut Vec<u8>) {
    if value < 64 {
        out.push(value as u8);
    } else if value < 16384 {
        out.extend_from_slice(&((value as u16) | 0x4000).to_be_bytes());
    } else if value < (1 << 30) {
        out.extend_from_slice(&((value as u32) | 0x80000000).to_be_bytes());
    } else {
        out.extend_from_slice(&(value | 0xc000000000000000).to_be_bytes());
    }
}
fn capsule(kind: u64, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    varint(kind, &mut out);
    varint(payload.len() as u64, &mut out);
    out.extend_from_slice(payload);
    out
}
async fn read_varint<R: AsyncRead + Unpin>(read: &mut R) -> Result<u64> {
    let first = read.read_u8().await?;
    let length = 1usize << (first >> 6);
    let mut value = u64::from(first & 63);
    for _ in 1..length {
        value = (value << 8) | u64::from(read.read_u8().await?);
    }
    Ok(value)
}

async fn parse_assignment(mut data: &[u8], addresses: &[IpCidr]) -> Result<Vec<IpCidr>> {
    let mut assigned = Vec::new();
    while !data.is_empty() {
        let _id = read_varint(&mut data).await?;
        let ip = match data.read_u8().await? {
            4 => {
                let mut bytes = [0; 4];
                data.read_exact(&mut bytes).await?;
                IpAddr::V4(bytes.into())
            }
            6 => {
                let mut bytes = [0; 16];
                data.read_exact(&mut bytes).await?;
                IpAddr::V6(bytes.into())
            }
            _ => bail!("invalid MASQUE assigned address family"),
        };
        let prefix = data.read_u8().await?;
        if prefix > if ip.is_ipv4() { 32 } else { 128 } {
            bail!("invalid MASQUE assigned prefix");
        }
        if ip.is_unspecified() || ip.is_multicast() {
            continue;
        }
        assigned.push(IpCidr::new(ip.into(), prefix));
    }
    if addresses.iter().any(|address| {
        !assigned
            .iter()
            .any(|assigned| assigned.address() == address.address())
    }) {
        bail!("MASQUE server did not assign the configured local-address; update profile to the server's allowed addresses");
    }
    let mut families = std::collections::HashSet::new();
    assigned.retain(|address| families.insert(IpAddr::from(address.address()).is_ipv4()));
    if assigned.is_empty() {
        bail!("MASQUE server did not assign a usable address");
    }
    Ok(assigned)
}

async fn validate_assignment(data: &[u8], addresses: &[IpCidr]) -> Result<()> {
    parse_assignment(data, addresses).await.map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn http3_mtls_assigns_addresses_dynamically_and_relays_quic_datagrams() {
        use bytes::Buf;
        let root =
            std::env::temp_dir().join(format!("sluice-masque-mtls-{}", rand::random::<u64>()));
        std::fs::create_dir_all(&root).unwrap();
        let server_cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let client_cert = rcgen::generate_simple_self_signed(vec!["sluice-client".into()]).unwrap();
        std::fs::write(root.join("ca.pem"), server_cert.cert.pem()).unwrap();
        std::fs::write(root.join("client.pem"), client_cert.cert.pem()).unwrap();
        std::fs::write(
            root.join("client.key"),
            client_cert.key_pair.serialize_pem(),
        )
        .unwrap();
        let mut roots = rustls::RootCertStore::empty();
        roots.add(client_cert.cert.der().clone()).unwrap();
        let verifier = rustls::server::WebPkiClientVerifier::builder_with_provider(
            Arc::new(roots),
            Arc::new(rustls::crypto::ring::default_provider()),
        )
        .build()
        .unwrap();
        let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_client_cert_verifier(verifier)
        .with_single_cert(
            vec![server_cert.cert.der().clone()],
            rustls::pki_types::PrivateKeyDer::Pkcs8(server_cert.key_pair.serialize_der().into()),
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
            assert!(
                connection.peer_identity().is_some(),
                "MASQUE connection must supply a client certificate"
            );
            let mut builder = h3::server::builder();
            builder.enable_datagram(true).enable_extended_connect(true);
            let mut h3 = builder
                .build::<_, bytes::Bytes>(h3_quinn::Connection::new(connection.clone()))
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
            assert_eq!(
                request.extensions().get::<h3::ext::Protocol>().unwrap(),
                &h3::ext::Protocol::CONNECT_IP
            );
            assert_eq!(request.headers()["capsule-protocol"], "?1");
            assert_eq!(request.uri().path(), "/connect-ip");
            let stream_id = stream.id().index();
            stream
                .send_response(
                    http::Response::builder()
                        .header("capsule-protocol", "?1")
                        .body(())
                        .unwrap(),
                )
                .await
                .unwrap();
            let driver =
                tokio::spawn(async move { while h3.accept().await.ok().flatten().is_some() {} });
            let mut request = Vec::new();
            while request.len() < 28 {
                let mut data = stream.recv_data().await.unwrap().unwrap();
                request.extend_from_slice(&data.copy_to_bytes(data.remaining()));
            }
            let mut request = request.as_slice();
            assert_eq!(read_varint(&mut request).await.unwrap(), 2);
            let length = read_varint(&mut request).await.unwrap() as usize;
            assert_eq!(length, request.len());
            assert_eq!(&request[..7], &[1, 4, 0, 0, 0, 0, 0]);
            assert_eq!(&request[7..10], &[2, 6, 0]);
            stream
                .send_data(bytes::Bytes::from(capsule(1, &[1, 4, 10, 88, 0, 2, 32])))
                .await
                .unwrap();
            let data = connection.read_datagram().await.unwrap();
            let mut data = data.as_ref();
            assert_eq!(read_varint(&mut data).await.unwrap(), stream_id);
            assert_eq!(read_varint(&mut data).await.unwrap(), 0);
            let mut packet = data.to_vec();
            assert_eq!(packet[9], 17);
            assert_eq!(&packet[12..16], &[10, 88, 0, 2]);
            assert_eq!(&packet[28..], b"dynamic-mtls");
            for offset in 0..4 {
                packet.swap(12 + offset, 16 + offset);
            }
            for offset in 0..2 {
                packet.swap(20 + offset, 22 + offset);
            }
            packet[26..28].fill(0);
            packet[10..12].fill(0);
            let checksum = crate::icmp::checksum(&packet[..20]);
            packet[10..12].copy_from_slice(&checksum.to_be_bytes());
            let mut datagram = Vec::new();
            varint(stream_id, &mut datagram);
            varint(0, &mut datagram);
            datagram.extend_from_slice(&packet);
            connection
                .send_datagram(bytes::Bytes::from(datagram))
                .unwrap();
            let data = connection.read_datagram().await.unwrap();
            let mut data = data.as_ref();
            assert_eq!(read_varint(&mut data).await.unwrap(), stream_id);
            assert_eq!(read_varint(&mut data).await.unwrap(), 0);
            let mut packet = data.to_vec();
            assert_eq!(packet[9], 1, "ICMP must be carried as a real IP packet");
            assert_eq!(packet[20], 8);
            assert_eq!(&packet[24..], &[0x12, 0x34, 0, 2, 1, 2, 3, 4]);
            for offset in 0..4 {
                packet.swap(12 + offset, 16 + offset);
            }
            packet[20] = 0;
            packet[22..24].fill(0);
            let checksum = crate::icmp::checksum(&packet[20..]);
            packet[22..24].copy_from_slice(&checksum.to_be_bytes());
            packet[10..12].fill(0);
            let checksum = crate::icmp::checksum(&packet[..20]);
            packet[10..12].copy_from_slice(&checksum.to_be_bytes());
            let mut datagram = Vec::new();
            varint(stream_id, &mut datagram);
            varint(0, &mut datagram);
            datagram.extend_from_slice(&packet);
            connection
                .send_datagram(bytes::Bytes::from(datagram))
                .unwrap();
            tokio::time::sleep(Duration::from_millis(150)).await;
            driver.abort();
        });
        let mut config = Config::parse(
            "127.0.0.1".into(),
            port,
            &mut HashMap::from([
                ("http-version".into(), "h3".into()),
                ("sni".into(), "localhost".into()),
                ("path".into(), "/connect-ip".into()),
                ("client-cert".into(), "client.pem".into()),
                ("client-key".into(), "client.key".into()),
                ("ca-cert".into(), "ca.pem".into()),
            ]),
        )
        .unwrap();
        assert!(config.addresses.is_empty());
        config.resolve_paths(&root);
        let node = Masque::new(config).unwrap();
        let mut pipe = node.open_udp().await.unwrap();
        pipe.tx
            .send(Packet {
                addr: Target::new("10.88.0.1", 5353),
                data: b"dynamic-mtls".to_vec(),
            })
            .await
            .unwrap();
        let packet = tokio::time::timeout(Duration::from_secs(5), pipe.rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(packet.addr.to_string(), "10.88.0.1:5353");
        assert_eq!(packet.data, b"dynamic-mtls");
        let reply = node
            .echo(
                "10.88.0.1".parse().unwrap(),
                &[8, 0, 0, 0, 0x12, 0x34, 0, 2, 1, 2, 3, 4],
            )
            .await
            .unwrap();
        assert_eq!(reply[0], 0);
        assert_eq!(&reply[4..], &[0x12, 0x34, 0, 2, 1, 2, 3, 4]);
        peer.await.unwrap();
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn dynamic_assignment_rejects_unusable_and_duplicate_family_addresses() {
        assert!(parse_assignment(&[1, 4, 0, 0, 0, 0, 0], &[]).await.is_err());
        assert!(parse_assignment(&[1, 4, 224, 0, 0, 1, 32], &[])
            .await
            .is_err());
        let assigned = parse_assignment(&[1, 4, 10, 88, 0, 2, 32, 2, 4, 10, 88, 0, 3, 32], &[])
            .await
            .unwrap();
        assert_eq!(assigned.len(), 1);
        assert_eq!(assigned[0].to_string(), "10.88.0.2/32");
        assert!(Config::parse(
            "host".into(),
            443,
            &mut HashMap::from([("client-cert".into(), "only-cert.pem".into())])
        )
        .is_err());
    }

    #[test]
    fn http3_and_client_identity_survive_yaml_import_and_native_roundtrip() {
        let yaml = "proxies:\n - name: Masque\n   type: masque\n   server: example.test\n   port: 443\n   http-version: h3\n   local-address: auto\n   client-cert: client.pem\n   client-key: client.key\n   ca-cert: ca.pem\n";
        let (nodes, skipped) = crate::yaml_nodes::parse(yaml).unwrap();
        assert!(skipped.is_empty());
        let line = nodes[0].1.to_line(&nodes[0].0);
        for field in ["http-version=h3", "local-address=auto", "client-cert=client.pem", "client-key=client.key", "ca-cert=ca.pem"] {
            assert!(line.contains(field), "{field}: {line}");
        }
        let (_, node) = crate::config::parse_proxy(&line).unwrap();
        assert_eq!(node.to_line("Masque"), line);
        assert!(crate::config::parse_proxy("T=trust-tunnel,h.example,443,username=u,password=p,http-version=invalid").is_err());
    }
    #[tokio::test]
    async fn local_http2_peer_negotiates_addresses_and_relays_real_udp_packets() {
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
            let server = acceptor.accept(server).await.unwrap();
            let mut builder = h2::server::Builder::new();
            builder.enable_connect_protocol();
            let mut connection = builder.handshake::<_, bytes::Bytes>(server).await.unwrap();
            let (request, mut response) = connection.accept().await.unwrap().unwrap();
            assert_eq!(
                request
                    .extensions()
                    .get::<h2::ext::Protocol>()
                    .unwrap()
                    .as_str(),
                "connect-ip"
            );
            assert_eq!(request.headers()["capsule-protocol"], "?1");
            let mut send = response
                .send_response(
                    http::Response::builder()
                        .header("capsule-protocol", "?1")
                        .body(())
                        .unwrap(),
                    false,
                )
                .unwrap();
            let driver = tokio::spawn(async move { while connection.accept().await.is_some() {} });
            let mut receive = request.into_body();
            let (mut input, mut source) = tokio::io::duplex(65536);
            let pump = tokio::spawn(async move {
                while let Some(data) = receive.data().await {
                    let data = data.unwrap();
                    input.write_all(&data).await.unwrap();
                    receive.flow_control().release_capacity(data.len()).unwrap();
                }
            });
            assert_eq!(read_varint(&mut source).await.unwrap(), 2);
            let length = read_varint(&mut source).await.unwrap() as usize;
            let mut assignment = vec![0; length];
            source.read_exact(&mut assignment).await.unwrap();
            assert_eq!(assignment, vec![1, 4, 10, 88, 0, 2, 32]);
            send.send_data(bytes::Bytes::from(capsule(1, &assignment)), false)
                .unwrap();
            assert_eq!(read_varint(&mut source).await.unwrap(), 0);
            let length = read_varint(&mut source).await.unwrap() as usize;
            let mut data = vec![0; length];
            source.read_exact(&mut data).await.unwrap();
            assert_eq!(data[0], 0);
            let packet = &mut data[1..];
            assert_eq!(packet[9], 17);
            assert_eq!(&packet[28..], b"udp-test");
            for offset in 0..4 {
                packet.swap(12 + offset, 16 + offset);
            }
            for offset in 0..2 {
                packet.swap(20 + offset, 22 + offset);
            }
            packet[26..28].fill(0);
            packet[10..12].fill(0);
            let checksum = crate::icmp::checksum(&packet[..20]);
            packet[10..12].copy_from_slice(&checksum.to_be_bytes());
            send.send_data(bytes::Bytes::from(capsule(0, &data)), false)
                .unwrap();
            tokio::time::sleep(Duration::from_millis(100)).await;
            driver.abort();
            pump.abort();
        });
        let config = Config::parse(
            "localhost".into(),
            443,
            &mut HashMap::from([
                ("local-address".into(), "10.88.0.2/32".into()),
                ("skip-cert-verify".into(), "true".into()),
            ]),
        )
        .unwrap();
        let node = Masque::new(config).unwrap();
        let mut pipe = crate::transport::through(Box::new(wire), node.open_udp())
            .await
            .unwrap();
        pipe.tx
            .send(Packet {
                addr: Target::new("10.88.0.1", 5353),
                data: b"udp-test".to_vec(),
            })
            .await
            .unwrap();
        let reply = tokio::time::timeout(Duration::from_secs(3), pipe.rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(reply.data, b"udp-test");
        assert_eq!(reply.addr.to_string(), "10.88.0.1:5353");
        peer.await.unwrap();
    }
    #[tokio::test]
    async fn capsule_varints_and_address_assignment_validation() {
        for value in [
            0,
            63,
            64,
            16383,
            16384,
            (1 << 30) - 1,
            1 << 30,
            (1 << 62) - 1,
        ] {
            let mut bytes = Vec::new();
            varint(value, &mut bytes);
            assert_eq!(read_varint(&mut bytes.as_slice()).await.unwrap(), value);
        }
        let address: IpCidr = "10.55.0.2/32".parse().unwrap();
        assert!(validate_assignment(&[1, 4, 10, 55, 0, 2, 32], &[address])
            .await
            .is_ok());
        assert!(validate_assignment(&[1, 4, 10, 55, 0, 3, 32], &[address])
            .await
            .is_err());
        assert!(validate_assignment(&[1, 4, 10, 55], &[address])
            .await
            .is_err());
        assert_eq!(capsule(0, &[0, 1, 2, 3]), vec![0, 4, 0, 1, 2, 3]);
    }
}
