//! RFC 9484 CONNECT-IP over HTTP/2 with RFC 9297 DATAGRAM capsules.
//! Local tunnel addresses are explicit; no kernel interface or host routes are needed.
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
}
impl Config {
    pub fn parse(server: String, port: u16, params: &mut HashMap<String, String>) -> Result<Self> {
        let addresses = params
            .remove("local-address")
            .ok_or_else(|| anyhow!("MASQUE requires local-address CIDRs separated by |"))?
            .split('|')
            .map(|v| {
                v.parse()
                    .map_err(|_| anyhow!("invalid MASQUE local-address"))
            })
            .collect::<Result<Vec<IpCidr>>>()?;
        if addresses.is_empty()
            || addresses.len() > 2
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
        Ok(Self {
            server,
            port,
            path,
            username,
            password,
            addresses,
            mtu,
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
                self.addresses
                    .iter()
                    .map(ToString::to_string)
                    .collect::<Vec<_>>()
                    .join("|")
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
        parts
    }
}
pub struct Masque {
    config: Config,
    transport: Transport,
    live: Mutex<Option<Arc<Live>>>,
}
struct Live {
    nets: Vec<Net>,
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
    pub fn new(config: Config) -> Result<Self> {
        let transport = Transport::http2(
            config.server.clone(),
            config.port,
            true,
            config.sni.clone(),
            config.skip,
        )?;
        Ok(Self {
            config,
            transport,
            live: Mutex::new(None),
        })
    }
    async fn current(&self) -> Result<Arc<Live>> {
        let mut cache = self.live.lock().await;
        if !crate::transport::supplied() {
            if let Some(live) = cache
                .as_ref()
                .filter(|v| v.tasks.iter().all(|task| !task.is_finished()))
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
        request
            .extensions_mut()
            .insert(h2::ext::Protocol::from_static("connect-ip"));
        let wire = tokio::time::timeout(Duration::from_secs(15), async {
            crate::h2_connect::request_tunnel(self.transport.connect().await?, request).await
        })
        .await??;
        let (mut read, mut write) = tokio::io::split(wire);
        let mut requested = Vec::new();
        for (index, address) in config.addresses.iter().enumerate() {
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
            requested.push(if IpAddr::from(address.address()).is_ipv4() {
                32
            } else {
                128
            });
        }
        write.write_all(&capsule(2, &requested)).await?;
        write.flush().await?;
        tokio::time::timeout(Duration::from_secs(10), async {
            for _ in 0..32 {
                let kind = read_varint(&mut read).await?;
                let size = read_varint(&mut read).await?;
                if size > 65535 {
                    bail!("MASQUE assignment capsule too large");
                }
                let mut data = vec![0; size as usize];
                read.read_exact(&mut data).await?;
                if kind == 1 {
                    validate_assignment(&data, &config.addresses).await?;
                    return Ok::<_, anyhow::Error>(());
                }
            }
            bail!("MASQUE did not assign requested local addresses")
        })
        .await??;
        let (outgoing, mut rx) = mpsc::channel::<Vec<u8>>(256);
        let mut nets = Vec::new();
        let mut receivers = Vec::new();
        for address in &config.addresses {
            let (tx, rx) = mpsc::channel(256);
            receivers.push((IpAddr::from(address.address()).is_ipv4(), tx));
            let mut caps = DeviceCapabilities::default();
            caps.medium = Medium::Ip;
            caps.max_transmission_unit = config.mtu;
            let device = crate::wireguard::Device {
                rx,
                tx: tokio_util::sync::PollSender::new(outgoing.clone()),
                caps,
            };
            let mut interface = iface::Config::new(HardwareAddress::Ip);
            interface.random_seed = rand::random();
            nets.push(Net::new(
                device,
                NetConfig::new(interface, *address, vec![address.address()]),
            ));
        }
        drop(outgoing);
        let upload = tokio::spawn(async move {
            let result = async {
                while let Some(packet) = rx.recv().await {
                    let mut payload = vec![0];
                    payload.extend_from_slice(&packet);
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
        let addresses = config.addresses.clone();
        let download = tokio::spawn(async move {
            let result = async {
                loop {
                    let kind = read_varint(&mut read).await?;
                    let size = read_varint(&mut read).await?;
                    if size > 1024 * 1024 {
                        bail!("MASQUE capsule exceeds 1 MiB");
                    }
                    let mut data = vec![0; size as usize];
                    read.read_exact(&mut data).await?;
                    if kind == 1 {
                        validate_assignment(&data, &addresses).await?;
                        continue;
                    }
                    if kind != 0 || data.first() != Some(&0) {
                        continue;
                    }
                    let packet = &data[1..];
                    let Some(first) = packet.first() else {
                        continue;
                    };
                    if !matches!(first >> 4, 4 | 6) {
                        continue;
                    }
                    if let Some((_, tx)) = receivers.iter().find(|(v4, _)| *v4 == (first >> 4 == 4))
                    {
                        if tx.send(Ok(packet.to_vec())).await.is_err() {
                            break;
                        }
                    }
                }
                Ok::<_, anyhow::Error>(())
            }
            .await;
            if let Err(error) = result {
                log::debug!("MASQUE download: {error:#}");
            }
        });
        let live = Arc::new(Live {
            nets,
            tasks: vec![upload, download],
        });
        if !crate::transport::supplied() {
            *cache = Some(live.clone());
        }
        Ok(live)
    }
    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        let live = self.current().await?;
        for address in crate::util::resolve(&target.host_str(), target.port).await? {
            if let Some((net, _)) = live
                .nets
                .iter()
                .zip(&self.config.addresses)
                .find(|(_, local)| IpAddr::from(local.address()).is_ipv4() == address.is_ipv4())
            {
                let wire = tokio::time::timeout(Duration::from_secs(15), net.tcp_connect(address))
                    .await??;
                return Ok(crate::util::keep_stream(Box::new(wire), live));
            }
        }
        bail!("MASQUE has no address for destination family")
    }
    pub async fn open_udp(&self) -> Result<UdpPipe> {
        let live = self.current().await?;
        let mut sockets = Vec::new();
        let mut incoming = tokio::task::JoinSet::new();
        let (app, mut side) = pipe_pair();
        for (net, local) in live.nets.iter().zip(&self.config.addresses) {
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
        tokio::spawn(async move {
            let _live = live;
            loop {
                tokio::select! {
                    _=side.tx.closed()=>break,
                    _=incoming.join_next()=>break,
                    packet=side.rx.recv()=>match packet {Some(packet)=>{
                        if let Ok(addresses)=crate::util::resolve(&packet.addr.host_str(),packet.addr.port).await {
                            for address in addresses {if let Some(socket)=sockets.iter().find(|s|s.local_addr().is_ok_and(|a|a.is_ipv4()==address.is_ipv4())){let _=socket.send_to(&packet.data,address).await;break;}}
                        }
                    },None=>break},
                }
            }
        });
        Ok(app)
    }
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

async fn validate_assignment(mut data: &[u8], addresses: &[IpCidr]) -> Result<()> {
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
        assigned.push(ip);
    }
    if addresses
        .iter()
        .any(|address| !assigned.contains(&IpAddr::from(address.address())))
    {
        bail!("MASQUE server did not assign the configured local-address; update profile to the server's allowed addresses");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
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
