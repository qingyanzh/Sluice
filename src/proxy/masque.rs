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
mod tests;
