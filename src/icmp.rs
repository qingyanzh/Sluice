//! Forward echo requests through kernel ICMP sockets; never invent successful replies.
use crate::{
    dns::FakeDns,
    router::Router,
    rule::{ConnInfo, Proto},
    util::Target,
};
use anyhow::Result;
use ipstack::IpStackUnknownTransport;
use socket2::{Domain, Protocol, SockRef, Socket, Type};
use std::{
    net::{IpAddr, SocketAddr},
    sync::Arc,
    time::Duration,
};
use tokio::io::unix::AsyncFd;

static SLOTS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(64);

pub fn checksum(bytes: &[u8]) -> u16 {
    let mut sum: u32 = bytes
        .chunks(2)
        .map(|p| u16::from_be_bytes([p[0], *p.get(1).unwrap_or(&0)]) as u32)
        .sum();
    while sum > 65535 {
        sum = (sum & 65535) + (sum >> 16);
    }
    !(sum as u16)
}

pub(crate) fn repair_checksum(packet: &mut [u8], src: IpAddr, dst: IpAddr) {
    packet[2..4].fill(0);
    let mut input = Vec::new();
    if let (IpAddr::V6(src), IpAddr::V6(dst)) = (src, dst) {
        input.extend_from_slice(&src.octets());
        input.extend_from_slice(&dst.octets());
        input.extend_from_slice(&(packet.len() as u32).to_be_bytes());
        input.extend_from_slice(&[0, 0, 0, 58]);
    }
    input.extend_from_slice(packet);
    packet[2..4].copy_from_slice(&checksum(&input).to_be_bytes());
}

pub async fn forward(
    packet: IpStackUnknownTransport,
    router: Arc<Router>,
    fake: Arc<FakeDns>,
) -> Result<()> {
    let protocol = packet.ip_protocol().0;
    let payload = packet.payload();
    if payload.len() < 8 || !matches!((protocol, payload[0], payload[1]), (1, 8, 0) | (58, 128, 0))
    {
        return Ok(());
    }
    let Ok(_permit) = SLOTS.try_acquire() else {
        return Ok(());
    };
    let target = match packet.dst_addr() {
        IpAddr::V4(ip) if fake.contains(ip) => Target::new(
            &fake
                .lookup(ip)
                .ok_or_else(|| anyhow::anyhow!("unknown fake IP"))?,
            0,
        ),
        ip => Target::new(&ip.to_string(), 0),
    };
    let decision = router
        .decide_with(
            &target,
            &ConnInfo::new(
                Proto::Icmp,
                Some(SocketAddr::new(packet.src_addr(), 0)),
                None,
                0,
            ),
        )
        .await?;
    let address = crate::util::resolve(&target.host_str(), 0)
        .await?
        .into_iter()
        .find(|a| a.is_ipv4() == packet.dst_addr().is_ipv4())
        .ok_or_else(|| anyhow::anyhow!("no ICMP destination of the requested family"))?;
    if decision.outbound != "DIRECT" {
        let mut reply = router
            .echo(&decision.outbound, address.ip(), payload)
            .await?;
        repair_checksum(&mut reply, packet.dst_addr(), packet.src_addr());
        packet.send(reply)?;
        return Ok(());
    }
    let socket = Socket::new(
        if address.is_ipv4() {
            Domain::IPV4
        } else {
            Domain::IPV6
        },
        Type::DGRAM,
        Some(if address.is_ipv4() {
            Protocol::ICMPV4
        } else {
            Protocol::ICMPV6
        }),
    )?;
    crate::util::bind_egress(SockRef::from(&socket), &address)?;
    socket.set_nonblocking(true)?;
    socket.connect(&address.into())?;
    // SAFETY: the owned socket remains registered until AsyncFd is dropped.
    let socket = unsafe { AsyncFd::register(socket) }?;
    let mut request = payload.to_vec();
    // The kernel may replace the identifier on ping sockets; preserve it downstream.
    let identifier = [request[4], request[5]];
    repair_checksum(&mut request, packet.src_addr(), address.ip());
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let mut ready = socket.writable().await?;
            if let Ok(result) = ready.try_io(|s| s.get_ref().send(&request)) {
                result?;
                break;
            }
        }
        let mut reply = [std::mem::MaybeUninit::<u8>::uninit(); 65535];
        loop {
            let mut ready = socket.readable().await?;
            let count = match ready.try_io(|s| s.get_ref().recv(&mut reply)) {
                Ok(result) => result?,
                Err(_) => continue,
            };
            // SAFETY: recv initialized exactly count bytes.
            let bytes = unsafe { std::slice::from_raw_parts(reply.as_ptr().cast::<u8>(), count) };
            let bytes = if address.is_ipv4() && bytes.first().is_some_and(|b| b >> 4 == 4) {
                bytes
                    .get(usize::from(bytes[0] & 15) * 4..)
                    .unwrap_or_default()
            } else {
                bytes
            };
            if bytes.len() < 8
                || bytes[0] != if address.is_ipv4() { 0 } else { 129 }
                || bytes[1] != 0
                || bytes[6..] != payload[6..]
            {
                continue;
            }
            let mut reply = bytes.to_vec();
            reply[4..6].copy_from_slice(&identifier);
            repair_checksum(&mut reply, packet.dst_addr(), packet.src_addr());
            packet.send(reply)?;
            return Ok::<_, anyhow::Error>(());
        }
    })
    .await??;
    Ok(())
}
