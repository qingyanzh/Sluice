//! WireGuard with an in-process userspace IP stack; no host routes or kernel device.
use crate::{
    udp::{pipe_pair, Packet, UdpPipe},
    util::{BoxStream, Target},
};
use anyhow::{anyhow, bail, Result};
use base64::Engine;
use boringtun::noise::{Tunn, TunnResult};
use futures_util::{Sink, Stream};
use std::{
    collections::HashMap,
    io,
    net::{IpAddr, SocketAddr},
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
    time::Duration,
};
use tokio::sync::{mpsc, Mutex};
use tokio_smoltcp::{
    smoltcp::{
        iface,
        phy::{DeviceCapabilities, Medium},
        wire::{HardwareAddress, IpCidr},
    },
    Net, NetConfig,
};
use tokio_util::sync::PollSender;

#[derive(Clone, Debug)]
pub struct Config {
    pub server: String,
    pub port: u16,
    private_key: [u8; 32],
    public_key: [u8; 32],
    preshared_key: Option<[u8; 32]>,
    addresses: Vec<IpCidr>,
    mtu: usize,
    keepalive: u16,
    reserved: [u8; 3],
}
impl Config {
    pub fn parse(server: String, port: u16, params: &mut HashMap<String, String>) -> Result<Self> {
        fn key(value: Option<String>, name: &str) -> Result<[u8; 32]> {
            base64::engine::general_purpose::STANDARD
                .decode(value.ok_or_else(|| anyhow!("WireGuard needs {name}"))?)?
                .try_into()
                .map_err(|_| anyhow!("WireGuard {name} must be 32 bytes"))
        }
        let private_key = key(params.remove("private-key"), "private-key")?;
        let public_key = key(params.remove("public-key"), "public-key")?;
        let preshared_key = params
            .remove("preshared-key")
            .map(|value| key(Some(value), "preshared-key"))
            .transpose()?;
        let addresses = params
            .remove("local-address")
            .ok_or_else(|| anyhow!("WireGuard needs local-address CIDRs separated by |"))?
            .split('|')
            .map(|value| {
                value
                    .trim()
                    .parse::<IpCidr>()
                    .map_err(|_| anyhow!("invalid WireGuard local-address"))
            })
            .collect::<Result<Vec<_>>>()?;
        if addresses.is_empty() || addresses.len() > 2 {
            bail!("WireGuard needs one address per configured IP family");
        }
        // The interface takes a unicast address only; anything else is refused here instead
        // of panicking the first connection that builds the interface.
        for cidr in &addresses {
            let ip: std::net::IpAddr = cidr.address().into();
            let unicast = match ip {
                std::net::IpAddr::V4(v4) => !(v4.is_multicast() || v4.is_broadcast() || v4.is_unspecified()),
                std::net::IpAddr::V6(v6) => !(v6.is_multicast() || v6.is_unspecified()),
            };
            if !unicast { bail!("WireGuard local-address {ip} is not a unicast address"); }
        }
        if addresses.len() == 2
            && addresses[0].address().version() == addresses[1].address().version()
        {
            bail!("WireGuard has duplicate local address family");
        }
        let mtu = params
            .remove("mtu")
            .map_or(Ok(1420), |value| value.parse::<usize>())?;
        if !(1280..=9000).contains(&mtu) {
            bail!("WireGuard mtu must be 1280 through 9000");
        }
        let keepalive = params
            .remove("keepalive")
            .map_or(Ok(25), |value| value.parse::<u16>())?;
        let reserved = params
            .remove("reserved")
            .map(|value| {
                value
                    .split('|')
                    .map(str::parse::<u8>)
                    .collect::<std::result::Result<Vec<_>, _>>()
            })
            .transpose()?
            .unwrap_or_else(|| vec![0; 3]);
        let reserved = reserved
            .try_into()
            .map_err(|_| anyhow!("WireGuard reserved needs three bytes separated by |"))?;
        Ok(Self {
            server,
            port,
            private_key,
            public_key,
            preshared_key,
            addresses,
            mtu,
            keepalive,
            reserved,
        })
    }
    pub fn parts(&self) -> Vec<String> {
        let b64 = &base64::engine::general_purpose::STANDARD;
        let mut parts = vec![
            "wireguard".into(),
            self.server.clone(),
            self.port.to_string(),
            format!("private-key={}", b64.encode(self.private_key)),
            format!("public-key={}", b64.encode(self.public_key)),
            format!(
                "local-address={}",
                self.addresses
                    .iter()
                    .map(ToString::to_string)
                    .collect::<Vec<_>>()
                    .join("|")
            ),
            format!("mtu={}", self.mtu),
            format!("keepalive={}", self.keepalive),
        ];
        if let Some(key) = &self.preshared_key {
            parts.push(format!("preshared-key={}", b64.encode(key)));
        }
        if self.reserved != [0; 3] {
            parts.push(format!(
                "reserved={}|{}|{}",
                self.reserved[0], self.reserved[1], self.reserved[2]
            ));
        }
        parts
    }
}
pub struct WireGuard {
    config: Config,
    live: Mutex<Option<Arc<Live>>>,
}
struct Live {
    route: Option<Vec<String>>,
    networks: Vec<Net>,
    outgoing: mpsc::Sender<Vec<u8>>,
    task: tokio::task::JoinHandle<()>,
}
impl Drop for Live {
    fn drop(&mut self) {
        self.task.abort();
    }
}
impl WireGuard {
    pub fn new(config: Config) -> Self {
        Self {
            config,
            live: Mutex::new(None),
        }
    }
    async fn current(&self) -> Result<Arc<Live>> {
        let mut cache = self.live.lock().await;
        let route = if crate::quic_pipe::supplied() { crate::quic_pipe::route() } else { Some(Vec::new()) };
        if route.is_some() {
            if let Some(live) = cache.as_ref().filter(|live| live.route == route && !live.task.is_finished()) { return Ok(live.clone()); }
        }
        // One WireGuard peer has one endpoint. Stop the previous path before a
        // new prefix can make its keepalives roam the server back and forth.
        if let Some(previous) = cache.take() { previous.task.abort(); }
        let mut live = self.dial().await?;
        live.route = route.clone();
        let live = Arc::new(live);
        if route.is_some() { *cache = Some(live.clone()); }
        Ok(live)
    }
    async fn dial(&self) -> Result<Live> {
        let config = &self.config;
        let mut pipe = crate::quic_pipe::take()?.unwrap_or_else(crate::udp::direct_proxy);
        let endpoint = Target::new(&config.server, config.port);
        let (tx, mut outgoing) = mpsc::channel::<Vec<u8>>(256);
        let mut networks = Vec::new();
        let mut receivers = Vec::new();
        for address in &config.addresses {
            let (incoming, rx) = mpsc::channel(256);
            let mut caps = DeviceCapabilities::default();
            caps.medium = Medium::Ip;
            caps.max_transmission_unit = config.mtu;
            let device = Device {
                rx,
                tx: PollSender::new(tx.clone()),
                caps,
                fragments: Default::default(),
            };
            let mut interface = iface::Config::new(HardwareAddress::Ip);
            interface.random_seed = rand::random();
            let mut net_config = NetConfig::new(interface, *address, vec![address.address()]);
            net_config.buffer_size.udp_tx_size = 65535;
            net_config.buffer_size.udp_rx_size = 65535;
            let net = Net::new(device, net_config);
            networks.push(net);
            receivers.push(incoming);
        }
        let raw_outgoing = tx.clone();
        drop(tx);
        let mut tunnel = Tunn::new(
            boringtun::x25519::StaticSecret::from(config.private_key),
            boringtun::x25519::PublicKey::from(config.public_key),
            config.preshared_key,
            Some(config.keepalive),
            rand::random::<u32>() >> 8,
            None,
        );
        let reserved = config.reserved;
        let families: Vec<u8> = config
            .addresses
            .iter()
            .map(|address| {
                if IpAddr::from(address.address()).is_ipv4() {
                    4
                } else {
                    6
                }
            })
            .collect();
        let task = tokio::spawn(async move {
            let mut buffer = vec![0u8; 65535 + 256];
            let mut timer = tokio::time::interval(Duration::from_millis(250));
            loop {
                let mut from_network = false;
                let mut received = Vec::new();
                let result = tokio::select! {
                    packet = outgoing.recv() => match packet { Some(packet) => tunnel.encapsulate(&packet, &mut buffer), None => break },
                    packet = pipe.rx.recv() => match packet {
                        Some(packet) => { received = packet.data; if received.len() >= 4 { received[1..4].fill(0); } from_network = true; tunnel.decapsulate(None, &received, &mut buffer) },
                        None => break,
                    },
                    _ = timer.tick() => tunnel.update_timers(&mut buffer),
                };
                let mut result = result;
                loop {
                    match result {
                        TunnResult::Done | TunnResult::Err(_) => break,
                        TunnResult::WriteToNetwork(bytes) => {
                            let mut data = bytes.to_vec();
                            if data.len() >= 4 {
                                data[1..4].copy_from_slice(&reserved);
                            }
                            if pipe
                                .tx
                                .send(Packet {
                                    addr: endpoint.clone(),
                                    data,
                                })
                                .await
                                .is_err()
                            {
                                return;
                            }
                        }
                        TunnResult::WriteToTunnelV4(bytes, _)
                        | TunnResult::WriteToTunnelV6(bytes, _) => {
                            let version = bytes.first().map(|byte| byte >> 4).unwrap_or(0);
                            let index = families.iter().position(|family| *family == version);
                            if let Some(index) = index {
                                if receivers[index].send(Ok(bytes.to_vec())).await.is_err() {
                                    return;
                                }
                            }
                        }
                    }
                    if !from_network {
                        break;
                    }
                    result = tunnel.decapsulate(None, &[], &mut buffer);
                }
                // Keep the received buffer alive until decapsulation/draining completes.
                drop(received);
            }
        });
        Ok(Live { route: None, networks, task, outgoing: raw_outgoing })
    }
    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        let live = self.current().await?;
        let mut error = anyhow!("no WireGuard address for destination");
        for address in crate::util::resolve(&target.host_str(), target.port).await? {
            if let Some(net) =
                live.networks
                    .iter()
                    .zip(&self.config.addresses)
                    .find_map(|(net, ip)| {
                        (IpAddr::from(ip.address()).is_ipv4() == address.is_ipv4()).then_some(net)
                    })
            {
                match tokio::time::timeout(Duration::from_secs(15), net.tcp_connect(address)).await
                {
                    Ok(Ok(stream)) => return Ok(crate::util::keep_stream(Box::new(stream), live)),
                    Ok(Err(e)) => error = e.into(),
                    Err(elapsed) => error = elapsed.into(),
                }
            }
        }
        Err(crate::connection_failure::tag(error, crate::connection_failure::Stage::Target, crate::connection_failure::Code::Connect))
    }
    pub async fn open_udp(&self) -> Result<UdpPipe> {
        let live = self.current().await?;
        let mut sockets = Vec::new();
        for (net, address) in live.networks.iter().zip(&self.config.addresses) {
            sockets.push(Arc::new(
                net.udp_bind(SocketAddr::new(address.address().into(), 0))
                    .await?,
            ));
        }
        let (app, mut side) = pipe_pair();
        let mut incoming = tokio::task::JoinSet::new();
        for socket in &sockets {
            let socket = socket.clone();
            let tx = side.tx.clone();
            incoming.spawn(async move {
                let mut data = vec![0; 65535];
                while let Ok((count, address)) = socket.recv_from(&mut data).await {
                    if tx
                        .send(Packet {
                            addr: address.into(),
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
        let mtu = self.config.mtu;
        tokio::spawn(crate::dns::privacy::inherit(async move {
            let _live = live;
            tokio::select! {
                _ = side.tx.closed() => {},
                _ = incoming.join_next() => {},
                _ = async {
                    while let Some(packet) = side.rx.recv().await {
                        if let Ok(addresses) = crate::util::resolve(&packet.addr.host_str(), packet.addr.port).await {
                            for address in addresses {
                                if let Some(socket) = sockets.iter().find(|socket| socket.local_addr().is_ok_and(|local| local.is_ipv4() == address.is_ipv4())) {
                                    let _ = crate::tunnel_udp::send(socket, &packet.data, address, mtu, &_live.outgoing).await;
                                    break;
                                }
                            }
                        }
                    }
                } => {},
            }
        }));
        Ok(app)
    }

    pub async fn echo(&self, destination: IpAddr, payload: &[u8]) -> Result<Vec<u8>> {
        use tokio_smoltcp::smoltcp::wire::{IpProtocol, IpVersion};
        let live = self.current().await?;
        let (net, address) = live
            .networks
            .iter()
            .zip(&self.config.addresses)
            .find(|(_, address)| IpAddr::from(address.address()).is_ipv4() == destination.is_ipv4())
            .ok_or_else(|| anyhow!("WireGuard has no address for ICMP destination family"))?;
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
        let mut echo = payload.to_vec();
        crate::icmp::repair_checksum(&mut echo, source, destination);
        let header_len = if destination.is_ipv4() { 20 } else { 40 };
        if echo.len() + header_len > self.config.mtu {
            bail!("WireGuard ICMP packet exceeds tunnel MTU");
        }
        let mut packet = vec![0u8; header_len];
        match (source, destination) {
            (IpAddr::V4(src), IpAddr::V4(dst)) => {
                packet[0] = 0x45;
                packet[2..4].copy_from_slice(&((header_len + echo.len()) as u16).to_be_bytes());
                packet[8] = 64;
                packet[9] = 1;
                packet[12..16].copy_from_slice(&src.octets());
                packet[16..20].copy_from_slice(&dst.octets());
                let checksum = crate::icmp::checksum(&packet);
                packet[10..12].copy_from_slice(&checksum.to_be_bytes());
            }
            (IpAddr::V6(src), IpAddr::V6(dst)) => {
                packet[0] = 0x60;
                packet[4..6].copy_from_slice(&(echo.len() as u16).to_be_bytes());
                packet[6] = 58;
                packet[7] = 64;
                packet[8..24].copy_from_slice(&src.octets());
                packet[24..40].copy_from_slice(&dst.octets());
            }
            _ => unreachable!(),
        }
        packet.extend_from_slice(&echo);
        tokio::time::timeout(Duration::from_secs(5), async {
            socket.send(&packet).await?;
            let mut bytes = vec![0; 65535];
            loop {
                let count = socket.recv(&mut bytes).await?;
                let bytes = &bytes[..count];
                let offset = if destination.is_ipv4() {
                    usize::from(bytes.first().copied().unwrap_or(0) & 15) * 4
                } else {
                    40
                };
                let Some(reply) = bytes.get(offset..) else {
                    continue;
                };
                // An Echo Reply must come from the address asked; ICMP errors may come from any
                // router on the way (and carry the original packet, which `matches_response` checks).
                let source: Option<IpAddr> = if destination.is_ipv4() {
                    bytes.get(12..16).and_then(|b| <[u8; 4]>::try_from(b).ok()).map(IpAddr::from)
                } else {
                    bytes.get(8..24).and_then(|b| <[u8; 16]>::try_from(b).ok()).map(IpAddr::from)
                };
                let echo_reply = matches!((destination.is_ipv4(), reply.first()), (true, Some(0)) | (false, Some(129)));
                if echo_reply && source != Some(destination) {
                    continue;
                }
                if crate::icmp::matches_response(&echo, reply, destination) {
                    return Ok::<_, anyhow::Error>(reply.to_vec());
                }
            }
        })
        .await?
    }
}

pub(crate) struct Device {
    pub(crate) rx: mpsc::Receiver<io::Result<Vec<u8>>>,
    pub(crate) tx: PollSender<Vec<u8>>,
    pub(crate) caps: DeviceCapabilities,
    pub(crate) fragments: crate::tunnel_udp::Reassembler,
}
impl Stream for Device {
    type Item = io::Result<Vec<u8>>;
    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        loop {
            match self.rx.poll_recv(cx) {
                Poll::Ready(Some(Ok(packet))) => if let Some(packet) = self.fragments.feed(packet) { return Poll::Ready(Some(Ok(packet))); },
                other => return other,
            }
        }
    }
}
impl Sink<Vec<u8>> for Device {
    type Error = io::Error;
    fn poll_ready(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        self.tx.poll_reserve(cx).map_err(io::Error::other)
    }
    fn start_send(mut self: Pin<&mut Self>, packet: Vec<u8>) -> io::Result<()> {
        self.tx.send_item(packet).map_err(io::Error::other)
    }
    fn poll_flush(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
    fn poll_close(mut self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        self.tx.close();
        Poll::Ready(Ok(()))
    }
}
impl tokio_smoltcp::device::AsyncDevice for Device {
    fn capabilities(&self) -> &DeviceCapabilities {
        &self.caps
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    #[tokio::test]
    async fn dropping_udp_cancels_a_blocked_fragment_send() {
        let config = Config {
            server: "memory.invalid".into(), port: 1234,
            private_key: [7; 32], public_key: [9; 32], preshared_key: None,
            addresses: vec!["fd00::1/64".parse().unwrap()], mtu: 1280,
            keepalive: 0, reserved: [0; 3],
        };
        let (outgoing, _blocked) = mpsc::channel(1);
        outgoing.send(vec![0]).await.unwrap();
        let (_incoming, rx) = mpsc::channel(1);
        let mut caps = DeviceCapabilities::default();
        caps.medium = Medium::Ip;
        caps.max_transmission_unit = 1280;
        let device = Device { rx, tx: PollSender::new(outgoing.clone()), caps, fragments: Default::default() };
        let net = Net::new(device, NetConfig::new(iface::Config::new(HardwareAddress::Ip), config.addresses[0], vec![config.addresses[0].address()]));
        let live = Arc::new(Live { route: Some(Vec::new()), networks: vec![net], outgoing,
            task: tokio::spawn(std::future::pending()) });
        let node = WireGuard::new(config);
        *node.live.lock().await = Some(live.clone());
        let owners = Arc::strong_count(&live);
        let pipe = node.open_udp().await.unwrap();
        pipe.tx.send(Packet { addr: Target::new("fd00::2", 53), data: vec![1; 9000] }).await.unwrap();
        // Let the worker enter its first blocked raw-fragment send.
        tokio::task::yield_now().await;
        assert_eq!(live.outgoing.capacity(), 0);
        drop(pipe);
        tokio::time::timeout(Duration::from_secs(1), async {
            while Arc::strong_count(&live) != owners { tokio::task::yield_now().await; }
        }).await.expect("a blocked UDP send retained its tunnel");
    }

    #[tokio::test]
    async fn authenticated_peers_forward_tcp_udp_and_icmp_over_supplied_paths() {
        let first = [7u8; 32];
        let second = [9u8; 32];
        let public = |secret| {
            boringtun::x25519::PublicKey::from(&boringtun::x25519::StaticSecret::from(secret))
                .to_bytes()
        };
        let config = |private_key, public_key, ip: &str| Config {
            server: "127.0.0.1".into(),
            port: 1234,
            private_key,
            public_key,
            preshared_key: Some([3; 32]),
            addresses: vec![ip.parse().unwrap()],
            mtu: 1420,
            keepalive: 0,
            reserved: [0; 3],
        };
        let client = WireGuard::new(config(first, public(second), "10.77.0.1/24"));
        let server = WireGuard::new(config(second, public(first), "10.77.0.2/24"));
        let (a, b) = pipe_pair();
        let mut left = crate::quic_pipe::through(a, client.current())
            .await
            .unwrap();
        let mut right = crate::quic_pipe::through(b, server.current())
            .await
            .unwrap();
        // This fixture installs its in-memory transport as the direct path.
        // Production never reuses an anonymous supplied path as a direct one.
        Arc::get_mut(&mut left).unwrap().route = Some(Vec::new());
        Arc::get_mut(&mut right).unwrap().route = Some(Vec::new());
        *client.live.lock().await = Some(left);
        *server.live.lock().await = Some(right.clone());
        let mut listener = right.networks[0]
            .tcp_bind("10.77.0.2:8080".parse().unwrap())
            .await
            .unwrap();
        let echo = tokio::spawn(async move {
            let (mut wire, _) = listener.accept().await.unwrap();
            let mut bytes = [0; 4];
            wire.read_exact(&mut bytes).await.unwrap();
            assert_eq!(&bytes, b"ping");
            wire.write_all(b"pong").await.unwrap();
            wire.flush().await.unwrap();
            tokio::time::sleep(Duration::from_millis(100)).await;
        });
        let mut wire = tokio::time::timeout(
            Duration::from_secs(5),
            client.connect(&Target::new("10.77.0.2", 8080)),
        )
        .await
        .unwrap()
        .unwrap();
        wire.write_all(b"ping").await.unwrap();
        let mut bytes = [0; 4];
        tokio::time::timeout(Duration::from_secs(5), wire.read_exact(&mut bytes))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&bytes, b"pong");
        echo.await.unwrap();
        let socket = right.networks[0]
            .udp_bind("10.77.0.2:5353".parse().unwrap())
            .await
            .unwrap();
        let echo = tokio::spawn(async move {
            let mut bytes = vec![0; 65535];
            for size in [9000, 8] {
                let (count, source) = socket.recv_from(&mut bytes).await.unwrap();
                assert_eq!(count, size);
                socket.send_to(&bytes[..count], source).await.unwrap();
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        });
        let live = client.live.lock().await.as_ref().unwrap().clone();
        let owners = Arc::strong_count(&live);
        let mut pipe = client.open_udp().await.unwrap();
        for size in [9000, 8] {
            let data: Vec<u8> = (0..size).map(|i| i as u8).collect();
            pipe.tx.send(Packet { addr: Target::new("10.77.0.2", 5353), data: data.clone() }).await.unwrap();
            let reply = tokio::time::timeout(Duration::from_secs(5), pipe.rx.recv()).await.unwrap().unwrap();
            assert_eq!(reply.data, data);
            assert_eq!(reply.addr.to_string(), "10.77.0.2:5353");
        }
        drop(pipe);
        tokio::time::timeout(Duration::from_secs(1), async {
            while Arc::strong_count(&live) != owners { tokio::task::yield_now().await; }
        }).await.expect("UDP worker must release its tunnel owner");
        echo.await.unwrap();
        let raw = right.networks[0]
            .raw_socket(
                tokio_smoltcp::smoltcp::wire::IpVersion::Ipv4,
                tokio_smoltcp::smoltcp::wire::IpProtocol::Icmp,
            )
            .await
            .unwrap();
        let echo = tokio::spawn(async move {
            let mut bytes = vec![0; 1500];
            for kind in [8, 13] {
            let count = raw.recv(&mut bytes).await.unwrap();
            let mut bytes = bytes[..count].to_vec();
            assert_eq!(bytes[20], kind);
            bytes[20] = if kind == 8 { 0 } else { 14 };
            if kind == 13 { bytes[32..40].copy_from_slice(&[0, 0, 0, 1, 0, 0, 0, 2]); }
            for offset in 0..4 {
                bytes.swap(12 + offset, 16 + offset);
            }
            crate::icmp::repair_checksum(
                &mut bytes[20..],
                "10.77.0.2".parse().unwrap(),
                "10.77.0.1".parse().unwrap(),
            );
            bytes[10..12].fill(0);
            let sum = crate::icmp::checksum(&bytes[..20]);
            bytes[10..12].copy_from_slice(&sum.to_be_bytes());
            raw.send(&bytes).await.unwrap();
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        });
        let reply = client
            .echo(
                "10.77.0.2".parse().unwrap(),
                &[8, 0, 0, 0, 0x12, 0x34, 0, 1, 7, 8, 9],
            )
            .await
            .unwrap();
        assert_eq!(reply[0], 0);
        assert_eq!(&reply[4..], &[0x12, 0x34, 0, 1, 7, 8, 9]);
        let reply = client.echo("10.77.0.2".parse().unwrap(), &[13, 0, 0, 0, 0x12, 0x34, 0, 2, 0, 0, 0, 9, 0, 0, 0, 0, 0, 0, 0, 0]).await.unwrap();
        assert_eq!(reply[0], 14);
        assert_eq!(&reply[8..12], &[0, 0, 0, 9]);
        assert_eq!(&reply[12..20], &[0, 0, 0, 1, 0, 0, 0, 2]);
        echo.await.unwrap();
    }
}
