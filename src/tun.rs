//! TUN inbound ("enhanced mode"): a utun device feeding a userspace TCP/IP stack.

use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{anyhow, Result};
use ipstack::{IpStack, IpStackConfig, IpStackStream, IpStackTcpStream, IpStackUdpStream};
use log::{debug, warn};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tun::AbstractDevice;

use crate::dns::FakeDns;
use crate::reload::RouterHandle;
use crate::router::Router;
use crate::rule::{ConnInfo, Proto};
use crate::udp::Packet;
use crate::util::{Host, Target};

/// Creates the utun device as a point-to-point link `address -> peer`; returns it and its name.
pub fn create(address: Ipv4Addr, peer: Ipv4Addr, mtu: u16) -> Result<(tun::AsyncDevice, String)> {
    // A core that is not root gets the device, already configured, from netops.
    if let Some((fd, name)) = crate::privileged::open_utun(address, peer, mtu)? {
        use std::os::fd::IntoRawFd;
        let mut c = tun::Configuration::default();
        c.raw_fd(fd.into_raw_fd()).mtu(mtu);
        #[cfg(target_os = "macos")]
        c.platform_config(|p| { p.packet_information(true); });
        let dev = tun::create_as_async(&c).map_err(|e| anyhow!("use the TUN device from netops: {e}"))?;
        close_on_exec(&dev);
        return Ok((dev, name));
    }
    let mut c = tun::Configuration::default();
    c.address(address).destination(peer).netmask((255, 255, 255, 255)).mtu(mtu).up();
    // utun frames every packet with a 4-byte address-family header; with this on, the
    // tun crate strips it on read and adds it on write, so ipstack sees bare IP packets.
    #[cfg(target_os = "macos")]
    c.platform_config(|p| {
        p.packet_information(true);
    });
    let dev = tun::create_as_async(&c).map_err(|e| anyhow!("create TUN device: {e} (needs root: run with sudo)"))?;
    close_on_exec(&dev);
    let name = dev.tun_name()?;
    Ok((dev, name))
}

/// The tun crate opens the utun control socket without `FD_CLOEXEC` (macOS has no
/// `SOCK_CLOEXEC`), so every program the core starts afterwards would hold the whole Mac's
/// tunnel: the commands in `sysnet` and, worse, the sandboxed script workers, for which the
/// sandbox does not cover a descriptor already open. Mark it before anything is spawned.
fn close_on_exec(dev: &tun::AsyncDevice) {
    use std::os::fd::AsRawFd;
    let fd = dev.as_raw_fd();
    unsafe {
        let flags = libc::fcntl(fd, libc::F_GETFD);
        if flags < 0 || libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC) < 0 {
            warn!("utun descriptor stays open across exec: {}", std::io::Error::last_os_error());
        }
    }
}

/// DNS over TCP to the tunnel's own resolver address: the retry after a truncated UDP
/// answer. Each message is length-prefixed (RFC 1035 4.2.2).
async fn serve_tcp_dns(mut tcp: IpStackTcpStream, fake: Arc<FakeDns>) -> Result<()> {
    loop {
        let mut len = [0u8; 2];
        if tcp.read_exact(&mut len).await.is_err() { return Ok(()); }
        let mut query = vec![0u8; usize::from(u16::from_be_bytes(len))];
        tcp.read_exact(&mut query).await?;
        let Some(resp) = fake.handle(&query).await else { return Ok(()) };
        let Ok(n) = u16::try_from(resp.len()) else { return Ok(()) };
        tcp.write_all(&n.to_be_bytes()).await?;
        tcp.write_all(&resp).await?;
    }
}

async fn handle_tcp(mut tcp: IpStackTcpStream, router: Arc<Router>, fake: Arc<FakeDns>) {
    if tcp.peer_addr() == SocketAddr::new(IpAddr::V4(fake.addr(2)), 53) {
        let _ = tokio::time::timeout(Duration::from_secs(30), serve_tcp_dns(tcp, fake)).await;
        return;
    }
    // The address the app connected to; `Router::destination` says what it meant.
    let raw = Target::from(tcp.peer_addr());
    let (src, port) = (tcp.local_addr(), tcp.peer_addr().port());
    // A fake address the table lost can only be routed by the name the app sends first.
    let stale = router.needs_name(&raw);
    let known = if stale { None } else { router.destination(&raw, None).ok() };
    // Who opened it, now: reading its first bytes (the TLS name) can take seconds, and a
    // short-lived client is gone by then.
    crate::process::prefetch_tunnel_owner(false, src, port);
    let mut prefix = Vec::new();
    // An app that resolved a guarded name itself (its own DoH) still names it in the TLS
    // ClientHello: sniff it so the egress guard sees the domain, not just an address.
    let guard_sniff = matches!(port, 443 | 80) && !router.guard().is_empty();
    let (tls, http, _) = router.sniff_ports(port);
    let intercept = router.mitm().is_some_and(|m| m.may_match_port(port));
    let mut sniffed_domain = None;
    let address = known.as_ref().is_none_or(|t| matches!(t.host, Host::Ip(_)));
    // With a guard, a domain is read too: the name inside may be another service's.
    if stale || (address && (tls || http || intercept)) || guard_sniff {
        let (read, name) = crate::mitm::sniff_tcp_name(&mut tcp, stale || tls || (guard_sniff && port == 443) || intercept, stale || http || (guard_sniff && port == 80)).await;
        sniffed_domain = name;
        prefix = read;
    }
    let target = match router.destination(&raw, sniffed_domain.as_deref()) {
        Ok(target) => target,
        Err(error) => { debug!("TUN {src} -> {raw}: {error:#}"); return; }
    };
    let mut tcp = crate::mitm::Prefixed::new(prefix, tcp);
    if let Some(kind) = crate::mitm::intercept_for(&router, &target) {
        let r = match kind {
            crate::mitm::Intercept::Tls => crate::mitm::serve_tls(tcp, router, target.clone(), ConnInfo::new(Proto::Https, Some(src), None, port)).await,
            crate::mitm::Intercept::PlainHttp => {
                crate::mitm::serve_plain(tcp, Vec::new(), router, target.clone(), ConnInfo::new(Proto::Http, Some(src), None, port)).await
            }
        };
        if let Err(e) = r {
            debug!("{target}: {e:#}");
        }
        return;
    }
    let mut ctx = ConnInfo::new(Proto::Tcp, Some(src), None, port);
    ctx.sniffed_domain = sniffed_domain;
    match router.dispatch_with(&target, &ctx).await {
        Ok(Some(mut up)) => {
            if let Err(e) = tokio::io::copy_bidirectional(&mut tcp, &mut up).await {
                debug!("{target}: {e}");
            }
        }
        Ok(None) => {}
        Err(e) => crate::util::warn_failed_connection(&target.to_string(), &format!("{e:#}")),
    }
}

/// How long a UDP flow may go without a datagram either way before it is closed.
const UDP_IDLE: Duration = Duration::from_secs(60);

/// ipstack reverses this flow's original tuple, preserving the fake destination as
/// the reply source even when a proxy reports the server's resolved, real address.
/// One write is one datagram; write_all would split an oversized reply into unrelated
/// UDP packets because ipstack truncates each write to the MTU.
async fn write_reply(udp: &mut IpStackUdpStream, packet: &Packet, mtu: u16) -> Result<()> {
    let overhead = if udp.peer_addr().is_ipv4() { 28 } else { 48 };
    if packet.data.len() > usize::from(mtu).saturating_sub(overhead) {
        anyhow::bail!("TUN UDP reply exceeds MTU");
    }
    let n = udp.write(&packet.data).await?;
    if n != packet.data.len() {
        anyhow::bail!("TUN UDP reply exceeds MTU");
    }
    Ok(())
}

async fn handle_udp(mut udp: IpStackUdpStream, router: Arc<Router>, fake: Arc<FakeDns>, mtu: u16) -> Result<()> {
    let dst = udp.peer_addr();
    let mut buf = vec![0u8; 65535];
    if fake.hijacks(dst) {
        let _carried = crate::live::hold_port(true, udp.local_addr().port());
        loop {
            let n = udp.read(&mut buf).await?;
            if n == 0 {
                return Ok(());
            }
            if let Some(resp) = fake.handle(&buf[..n]).await {
                // One write is one datagram (see `write_reply`). An answer too large for the
                // MTU goes back truncated with TC set; the resolver then asks over TCP.
                let overhead = if dst.is_ipv4() { 28 } else { 48 };
                let resp = if resp.len() > usize::from(mtu).saturating_sub(overhead) { crate::dns::truncated(&resp) } else { resp };
                let _datagram = udp.write(&resp).await?;
            }
        }
    }
    // Who sent it (not for the DNS answered above: that is the system resolver, every time).
    crate::process::prefetch_tunnel_owner(true, udp.local_addr(), dst.port());

    let raw = Target::from(dst);
    let stale = router.needs_name(&raw);
    let known = if stale { None } else { router.destination(&raw, None).ok() };
    let mut initial = Vec::new();
    let mitm = router.mitm().filter(|m| m.may_match_port(dst.port()));
    let guard_sniff = dst.port() == 443 && !router.guard().is_empty();
    let sniff = known.as_ref().is_none_or(|t| matches!(t.host, Host::Ip(_))) && router.sniff_ports(dst.port()).2;
    // The first datagram tells a STUN request (WebRTC address discovery) on any port.
    let webrtc = router.blocks_webrtc_leak();
    let mut sniffed_domain = None;
    let mut http3 = false;
    if stale || mitm.is_some() || guard_sniff || sniff || webrtc {
        let count = udp.read(&mut buf).await?;
        if count == 0 { return Ok(()); }
        initial.push(buf[..count].to_vec());
        if crate::mitm::quic_sni::is_initial(&initial[0]) {
            let deadline = tokio::time::Instant::now() + Duration::from_millis(300);
            loop {
                if let Some(hello) = crate::mitm::quic_sni::inspect(&initial) {
                    sniffed_domain = hello.server_name.clone();
                    http3 = hello.http3;
                    break;
                }
                if initial.len() >= 8 || initial.iter().map(Vec::len).sum::<usize>() >= 65536 { break; }
                let Ok(read) = tokio::time::timeout_at(deadline, udp.read(&mut buf)).await else { break; };
                let count = read?;
                if count == 0 { break; }
                initial.push(buf[..count].to_vec());
            }
        }
    }
    let target = match router.destination(&raw, sniffed_domain.as_deref()) {
        Ok(target) => target,
        Err(error) => { debug!("TUN UDP {} -> {raw}: {error:#}", udp.local_addr()); return Ok(()); }
    };
    let decrypt_quic = http3 && mitm.is_some_and(|m| m.matches(&target.host_str(), dst.port()));
    if decrypt_quic {
        let peer = udp.local_addr();
        let ctx = ConnInfo::new(Proto::Quic, Some(peer), None, dst.port());
        let (pipe, mut bridge) = crate::udp::pipe_pair();
        let service = crate::mitm::serve_quic(pipe, peer, router, target.clone(), ctx);
        let io = async {
            for data in initial { bridge.tx.send(Packet { addr: peer.into(), data }).await.map_err(|_| anyhow!("MITM QUIC service closed"))?; }
            loop {
                tokio::select! {
                    read = udp.read(&mut buf) => {
                        let count = read?;
                        if count == 0 { return Ok::<_, anyhow::Error>(()); }
                        if bridge.tx.send(Packet { addr: peer.into(), data: buf[..count].to_vec() }).await.is_err() { return Ok(()); }
                    },
                    reply = bridge.rx.recv() => match reply {
                        Some(reply) => write_reply(&mut udp, &reply, mtu).await?,
                        None => return Ok(()),
                    },
                }
            }
        };
        return tokio::select! { result = service => result, result = io => result };
    }
    let proto = if dst.port() == 443 { Proto::Quic } else { Proto::Udp };
    let mut ctx = ConnInfo::new(proto, Some(udp.local_addr()), None, dst.port());
    ctx.sniffed_domain = sniffed_domain;
    ctx.stun = initial.first().is_some_and(|data| crate::guard::is_stun_request(data));
    let Some(decision) = router.route_udp_decision_with(&target, &ctx).await? else {
        return Ok(());
    };
    let mut pipe = router.open_udp(&decision.outbound, &target).await?;
    let live = crate::live::UdpLive::new(router.udp_meta(&target, &ctx, &decision));
    debug!("TUN UDP {} -> {target}: flow open", udp.local_addr());
    let (mut sent, mut received) = (0u64, 0u64);
    // ipstack ends the stream after its UDP idle timeout, which closes the pipe. Each
    // ipstack stream is one 5-tuple, so replies from other sources are answered as if
    // from `dst` (the app sees a restricted cone, as before).
    let result = async {
        for data in initial {
            let length = data.len();
            pipe.tx.send(Packet { addr: target.clone(), data }).await.map_err(|_| anyhow!("UDP outbound closed"))?;
            sent += 1;
            crate::stats::add_up(length);
            live.add(length, 0);
        }
        // Our own idle deadline, moved only by datagrams: the 250 ms close check polls
        // `udp.read` again each time, and ipstack restarts its timeout on every poll, so a
        // flow whose app went quiet would otherwise never expire.
        let mut last_activity = tokio::time::Instant::now();
        loop {
            if live.is_closed() { break Ok(()); }
            tokio::select! {
                _ = tokio::time::sleep(Duration::from_millis(250)) => {
                    if last_activity.elapsed() >= UDP_IDLE { break Ok(()); }
                },
                r = udp.read(&mut buf) => {
                    let n = r?;
                    if n == 0 { break Ok(()); }
                    last_activity = tokio::time::Instant::now();
                    if pipe.tx.send(Packet { addr: target.clone(), data: buf[..n].to_vec() }).await.is_err() {
                        debug!("TUN UDP {target}: outbound stopped accepting packets");
                        break Ok(());
                    }
                    if sent == 0 { debug!("TUN UDP {target}: first packet queued ({n} bytes)"); }
                    sent += 1;
                    crate::stats::add_up(n);
                    live.add(n, 0);
                }
                p = pipe.rx.recv() => match p {
                    Some(p) => {
                        last_activity = tokio::time::Instant::now();
                        write_reply(&mut udp, &p, mtu).await?;
                        if received == 0 { debug!("TUN UDP {target}: first reply from {} written to TUN ({} bytes)", p.addr, p.data.len()); }
                        received += 1;
                        crate::stats::add_down(p.data.len());
                        live.add(0, p.data.len());
                    }
                    None => break Ok(()),
                },
            }
        }
    }
    .await;
    debug!("TUN UDP {} -> {target}: flow closed, {sent} packets sent, {received} received", udp.local_addr());
    result
}

/// Gateway mode's DNS for other devices: queries on UDP port 53 answered by the same
/// fake-IP resolver the tunnel uses, so their connections come back through it.
pub async fn serve_lan_dns(socket: tokio::net::UdpSocket, fake: Arc<FakeDns>, handle: Arc<RouterHandle>) -> Result<()> {
    let socket = Arc::new(socket);
    let mut buf = vec![0u8; 4096];
    loop {
        let (n, peer) = socket.recv_from(&mut buf).await?;
        if !handle.current().lan().admits(peer.ip()) { continue; }
        let query = buf[..n].to_vec();
        let (socket, fake) = (socket.clone(), fake.clone());
        tokio::spawn(async move {
            if let Some(answer) = fake.handle(&query).await { let _ = socket.send_to(&answer, peer).await; }
        });
    }
}

pub async fn serve<D: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static>(dev: D, mtu: u16, handle: Arc<RouterHandle>, fake: Arc<FakeDns>) -> Result<()> {
    let mut cfg = IpStackConfig::default();
    cfg.mtu(mtu).map_err(|e| anyhow!("ipstack mtu: {e:?}"))?;
    cfg.udp_timeout(UDP_IDLE);
    let mut stack = IpStack::new(cfg, dev);
    loop {
        match stack.accept().await.map_err(|e| anyhow!("TUN stack: {e:?}"))? {
            IpStackStream::Tcp(tcp) => {
                tokio::spawn(handle_tcp(tcp, handle.current(), fake.clone()));
            }
            IpStackStream::Udp(udp) => {
                let (router, fake) = (handle.current(), fake.clone());
                tokio::spawn(async move {
                    let (src, dst) = (udp.local_addr(), udp.peer_addr());
                    if let Err(e) = handle_udp(udp, router, fake, mtu).await {
                        debug!("TUN UDP {src} -> {dst}: {e:#}");
                    }
                });
            }
            IpStackStream::UnknownTransport(packet) => {
                let router = handle.current();
                tokio::spawn(async move {
                    if let Err(error) = crate::icmp::forward(packet, router).await { debug!("ICMP: {error:#}"); }
                });
            }
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn query(src: SocketAddr, dst: SocketAddr) -> Vec<u8> {
        let (IpAddr::V4(src_ip), IpAddr::V4(dst_ip)) = (src.ip(), dst.ip()) else { unreachable!() };
        let mut p = vec![0u8; 32];
        p[0] = 0x45;
        p[2..4].copy_from_slice(&32u16.to_be_bytes());
        p[8] = 64;
        p[9] = 17;
        p[12..16].copy_from_slice(&src_ip.octets());
        p[16..20].copy_from_slice(&dst_ip.octets());
        let sum: u32 = p[..20].as_chunks::<2>().0.iter().map(|b| u16::from_be_bytes(*b) as u32).sum();
        let checksum = !((sum & 65535) + (sum >> 16)) as u16;
        p[10..12].copy_from_slice(&checksum.to_be_bytes());
        p[20..22].copy_from_slice(&src.port().to_be_bytes());
        p[22..24].copy_from_slice(&dst.port().to_be_bytes());
        p[24..26].copy_from_slice(&12u16.to_be_bytes());
        p[28..].copy_from_slice(b"STUN");
        p
    }

    #[tokio::test]
    async fn proxy_reply_uses_original_fake_ip_and_port() {
        let fake = FakeDns::new(Ipv4Addr::new(198, 18, 0, 0), 15, vec![]);
        let _installed = crate::fakeip::install(fake.pool().clone());
        let router = Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT").unwrap()).unwrap();
        let src: SocketAddr = "10.0.0.5:43210".parse().unwrap();
        let dst = SocketAddr::new(fake.alloc("stun.l.google.com").into(), 19302);
        assert_eq!(router.destination(&Target::from(dst), None).unwrap().to_string(), "stun.l.google.com:19302");
        assert!(router.destination(&Target::new("198.18.99.99", 19302), None).is_err());
        assert_eq!(router.destination(&Target::new("8.8.8.8", 123), None).unwrap().to_string(), "8.8.8.8:123");
        let (device, mut wire) = tokio::io::duplex(4096);
        let mut stack = IpStack::new(IpStackConfig::default(), device);
        wire.write_all(&query(src, dst)).await.unwrap();
        let IpStackStream::Udp(mut flow) = stack.accept().await.unwrap() else { panic!("UDP flow") };
        let mut payload = [0u8; 4];
        flow.read_exact(&mut payload).await.unwrap();
        assert_eq!(&payload, b"STUN");
        // Real IP returned by VMess/VLESS/Trojan/SS must not replace the fake source.
        write_reply(&mut flow, &Packet { addr: Target::new("74.125.250.129", 19302), data: b"reply".to_vec() }, 1500).await.unwrap();
        let mut response = [0u8; 33];
        tokio::time::timeout(Duration::from_secs(1), wire.read_exact(&mut response)).await.unwrap().unwrap();
        assert_eq!(
            &response[12..16],
            &match dst.ip() {
                IpAddr::V4(ip) => ip.octets(),
                _ => unreachable!(),
            }
        );
        assert_eq!(&response[16..20], &[10, 0, 0, 5]);
        assert_eq!(&response[20..22], &19302u16.to_be_bytes());
        assert_eq!(&response[22..24], &43210u16.to_be_bytes());
        assert_eq!(&response[28..], b"reply");
    }

    /// The tunnel goes through the same gate as the proxy listeners: a fake address by the
    /// name it stands for (rules that only know the name route it), a lost one nowhere.
    #[tokio::test]
    async fn tunnel_udp_to_a_fake_address_goes_by_its_name_and_a_lost_one_nowhere() {
        let echo = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let fake = Arc::new(FakeDns::new(Ipv4Addr::new(198, 18, 0, 0), 15, vec![]));
        let _installed = crate::fakeip::install(fake.pool().clone());
        let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nDOMAIN,localhost,DIRECT\nFINAL,REJECT").unwrap()).unwrap());
        for (dst, reaches) in [(SocketAddr::new(fake.alloc("localhost").into(), echo.local_addr().unwrap().port()), true),
                               (SocketAddr::new(Ipv4Addr::new(198, 18, 0, 250).into(), echo.local_addr().unwrap().port()), false)] {
            let (device, mut wire) = tokio::io::duplex(4096);
            let mut stack = IpStack::new(IpStackConfig::default(), device);
            wire.write_all(&query("10.0.0.5:43212".parse().unwrap(), dst)).await.unwrap();
            let IpStackStream::Udp(flow) = stack.accept().await.unwrap() else { panic!("UDP flow") };
            let task = tokio::spawn(handle_udp(flow, router.clone(), fake.clone(), 1500));
            let mut payload = [0u8; 4];
            let got = tokio::time::timeout(Duration::from_millis(if reaches { 2000 } else { 300 }), echo.recv_from(&mut payload)).await;
            assert_eq!(got.is_ok(), reaches, "{dst}");
            if reaches {
                assert!(crate::live::active().iter().any(|c| c.meta.target == format!("localhost:{}", dst.port())), "listed by its name");
                task.abort();
            } else {
                tokio::time::timeout(Duration::from_secs(1), task).await.unwrap().unwrap().unwrap();
            }
        }
    }

    #[tokio::test]
    async fn routed_udp_appears_in_active_connections_and_can_be_closed() {
        let echo = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let dst = echo.local_addr().unwrap();
        let src: SocketAddr = "10.0.0.5:43211".parse().unwrap();
        let (device, mut wire) = tokio::io::duplex(4096);
        let mut stack = IpStack::new(IpStackConfig::default(), device);
        wire.write_all(&query(src, dst)).await.unwrap();
        let IpStackStream::Udp(flow) = stack.accept().await.unwrap() else { panic!("UDP flow") };
        let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT").unwrap()).unwrap());
        let fake = Arc::new(FakeDns::new(Ipv4Addr::new(198, 18, 0, 0), 15, vec![]));
        let task = tokio::spawn(handle_udp(flow, router, fake, 1500));
        let mut payload = [0u8; 4];
        let (n, from) = tokio::time::timeout(Duration::from_secs(2), echo.recv_from(&mut payload)).await.unwrap().unwrap();
        assert_eq!(&payload[..n], b"STUN");
        echo.send_to(b"reply", from).await.unwrap();
        let mut reply = [0u8; 33];
        tokio::time::timeout(Duration::from_secs(2), wire.read_exact(&mut reply)).await.unwrap().unwrap();
        assert_eq!(&reply[28..], b"reply");
        let live = crate::live::active().into_iter().find(|c| c.meta.target == dst.to_string()).unwrap();
        let item: serde_json::Value = serde_json::from_str(&crate::live::conn_json(&live)).unwrap();
        assert_eq!(item["network"], "UDP");
        assert_eq!(item["up"], 4);
        assert_eq!(item["down"], 5);
        assert!(crate::live::close(live.id));
        tokio::time::timeout(Duration::from_secs(2), task).await.unwrap().unwrap().unwrap();
        assert!(!crate::live::active().iter().any(|c| c.id == live.id));
    }
}
