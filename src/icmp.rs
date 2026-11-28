//! Forward ICMP queries and their genuine replies/errors; never invent success.
use crate::{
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

fn reply_type(payload: &[u8], ipv4: bool) -> Option<u8> {
    if payload.len() < 8 || payload[1] != 0 { return None; }
    match (ipv4, payload[0]) {
        (true, 8) => Some(0),
        (true, 13) if payload.len() >= 20 => Some(14),
        (true, 15) => Some(16),
        (true, 17) if payload.len() >= 12 => Some(18),
        (false, 128) => Some(129),
        _ => None,
    }
}

pub(crate) fn is_error(payload: &[u8], ipv4: bool) -> bool {
    payload.len() >= 8 && if ipv4 { matches!(payload[0], 3 | 11 | 12) } else { matches!(payload[0], 1..=4) }
}

/// A raw socket can see unrelated ICMP. Match both the quoted destination and
/// identifier/sequence before returning an error to this client flow.
pub(crate) fn matches_response(request: &[u8], reply: &[u8], destination: IpAddr) -> bool {
    let ipv4 = destination.is_ipv4();
    let Some(expected) = reply_type(request, ipv4) else { return false; };
    if reply.len() >= 8 && reply[0] == expected && reply[1] == 0 {
        if request[4..8] != reply[4..8] { return false; }
        return match request[0] {
            8 | 128 => reply[8..] == request[8..],
            13 => reply.len() >= 20 && reply[8..12] == request[8..12],
            17 => reply.len() >= 12,
            _ => true,
        };
    }
    if !is_error(reply, ipv4) { return false; }
    let quote = &reply[8..];
    let offset = match destination {
        IpAddr::V4(destination) if quote.len() >= 28 && quote[0] >> 4 == 4 && quote[9] == 1 && quote[16..20] == destination.octets() => {
            let offset = usize::from(quote[0] & 15) * 4;
            if offset < 20 { return false; }
            offset
        },
        IpAddr::V6(destination) if quote.len() >= 48 && quote[0] >> 4 == 6 && quote[6] == 58 && quote[24..40] == destination.octets() => 40,
        _ => return false,
    };
    quote.get(offset..offset + 8).is_some_and(|original| original[0..2] == request[0..2] && original[4..8] == request[4..8])
}

/// Translate the inner packet of an actual ICMP error back to the original TUN
/// tuple, so clients can associate PMTU/unreachable/time-exceeded with their flow.
pub(crate) fn translate_error(reply: &mut [u8], source: IpAddr, destination: IpAddr) {
    if !is_error(reply, destination.is_ipv4()) { return; }
    let quote = &mut reply[8..];
    match (source, destination) {
        (IpAddr::V4(source), IpAddr::V4(destination)) if quote.len() >= 20 && quote[0] >> 4 == 4 => {
            let header = usize::from(quote[0] & 15) * 4;
            if header < 20 || quote.len() < header { return; }
            quote[12..16].copy_from_slice(&source.octets());
            quote[16..20].copy_from_slice(&destination.octets());
            quote[10..12].fill(0);
            let check = checksum(&quote[..header]);
            quote[10..12].copy_from_slice(&check.to_be_bytes());
        },
        (IpAddr::V6(source), IpAddr::V6(destination)) if quote.len() >= 48 && quote[0] >> 4 == 6 => {
            // RFC 1624 incremental update: even a truncated quote contains the
            // ICMP checksum, but not necessarily the complete original message.
            let old = quote[8..40].to_vec();
            let new = [source.octets(), destination.octets()].concat();
            let mut sum = u32::from(!u16::from_be_bytes([quote[42], quote[43]]));
            for (before, after) in old.as_chunks::<2>().0.iter().zip(new.as_chunks::<2>().0) {
                sum += u32::from(!u16::from_be_bytes(*before));
                sum += u32::from(u16::from_be_bytes(*after));
            }
            while sum > 65535 { sum = (sum & 65535) + (sum >> 16); }
            quote[42..44].copy_from_slice(&(!(sum as u16)).to_be_bytes());
            quote[8..40].copy_from_slice(&new);
        },
        _ => {},
    }
}

pub async fn forward(
    packet: IpStackUnknownTransport,
    router: Arc<Router>,
) -> Result<()> {
    let protocol = packet.ip_protocol().0;
    let payload = packet.payload();
    if !matches!(protocol, 1 | 58) || reply_type(payload, protocol == 1).is_none() {
        return Ok(());
    }
    let Ok(_permit) = SLOTS.try_acquire() else {
        return Ok(());
    };
    // A fake address goes by its name (`Router::destination`); one the table lost is
    // dropped: a ping carries no name to recover it from.
    let target = router.destination(&Target::new(&packet.dst_addr().to_string(), 0), None)?;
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
    // Rejected (an egress guard, or a rule): answer nothing, and resolve nothing locally.
    if decision.outbound == "REJECT" { return Ok(()); }
    let address = crate::util::resolve(&target.host_str(), 0)
        .await?
        .into_iter()
        .find(|a| a.is_ipv4() == packet.dst_addr().is_ipv4())
        .ok_or_else(|| anyhow::anyhow!("no ICMP destination of the requested family"))?;
    if decision.outbound != "DIRECT" {
        let mut reply = router
            .echo(&decision.outbound, address.ip(), payload)
            .await?;
        translate_error(&mut reply, packet.src_addr(), packet.dst_addr());
        repair_checksum(&mut reply, packet.dst_addr(), packet.src_addr());
        packet.send(reply)?;
        return Ok(());
    }
    // Echo-only ping sockets are available without root; enhanced helper mode
    // uses raw sockets to also carry Timestamp/Information/Address-Mask queries
    // and receive genuine router errors from a different source address. A core
    // that runs as a user gets its raw sockets from netops.
    let raw = crate::sysnet::is_root() || crate::privileged::remote() || !matches!(payload[0], 8 | 128);
    let from_netops = if raw { crate::privileged::raw_icmp(address.is_ipv6())? } else { None };
    let socket = match from_netops {
        Some(fd) => Socket::from(fd),
        None => Socket::new(
            if address.is_ipv4() {
                Domain::IPV4
            } else {
                Domain::IPV6
            },
            if raw { Type::RAW } else { Type::DGRAM },
            Some(if address.is_ipv4() {
                Protocol::ICMPV4
            } else {
                Protocol::ICMPV6
            }),
        )?,
    };
    crate::util::bind_egress(SockRef::from(&socket), &address)?;
    socket.set_nonblocking(true)?;
    if !raw { socket.connect(&address.into())?; }
    // SAFETY: the owned socket remains registered until AsyncFd is dropped.
    let socket = unsafe { AsyncFd::register(socket) }?;
    let mut request = payload.to_vec();
    // The kernel may replace the identifier on ping sockets; preserve it downstream.
    let identifier = [request[4], request[5]];
    repair_checksum(&mut request, packet.src_addr(), address.ip());
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let mut ready = socket.writable().await?;
            if let Ok(result) = ready.try_io(|s| if raw { s.get_ref().send_to(&request, &address.into()) } else { s.get_ref().send(&request) }) {
                result?;
                break;
            }
        }
        let mut reply = [std::mem::MaybeUninit::<u8>::uninit(); 65535];
        loop {
            let mut ready = socket.readable().await?;
            let (count, remote) = match ready.try_io(|s| s.get_ref().recv_from(&mut reply)) {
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
            let mut checked = bytes.to_vec();
            if !is_error(&checked, address.is_ipv4()) && remote.as_socket().is_some_and(|peer| peer.ip() != address.ip()) { continue; }
            // Ping sockets rewrite the identifier, but still demultiplex replies
            // by it in the kernel. Raw sockets preserve and validate the full id.
            if !raw && checked.len() >= 8 && !is_error(&checked, address.is_ipv4()) { checked[4..6].copy_from_slice(&identifier); }
            if !matches_response(payload, &checked, address.ip()) {
                continue;
            }
            let mut reply = checked;
            translate_error(&mut reply, packet.src_addr(), packet.dst_addr());
            repair_checksum(&mut reply, packet.dst_addr(), packet.src_addr());
            packet.send(reply)?;
            return Ok::<_, anyhow::Error>(());
        }
    })
    .await??;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn query_replies_validate_identifiers_and_allow_real_timestamp_fields() {
        let destination = "192.0.2.1".parse().unwrap();
        let mut request = vec![13, 0, 0, 0, 0x12, 0x34, 0, 9, 0, 0, 0, 7, 0, 0, 0, 0, 0, 0, 0, 0];
        let mut reply = request.clone();
        reply[0] = 14;
        reply[12..20].copy_from_slice(&[0, 0, 0, 11, 0, 0, 0, 12]);
        assert!(matches_response(&request, &reply, destination));
        reply[7] ^= 1;
        assert!(!matches_response(&request, &reply, destination));
        request[0] = 17;
        request.truncate(12);
        let mut reply = request.clone();
        reply[0] = 18;
        reply[8..12].copy_from_slice(&[255, 255, 255, 0]);
        assert!(matches_response(&request, &reply, destination));
        assert!(reply_type(&[13, 0, 0, 0, 0, 0, 0, 0], true).is_none());
    }

    #[test]
    fn actual_ipv4_errors_match_quoted_probe_and_translate_back_to_client_tuple() {
        let request = [8, 0, 0, 0, 0x12, 0x34, 0, 1, 9, 8, 7];
        let mut error = vec![3, 4, 0, 0, 0, 0, 5, 0];
        let mut quote = vec![0; 20];
        quote[0] = 0x45; quote[9] = 1;
        quote[12..16].copy_from_slice(&[172, 20, 10, 3]);
        quote[16..20].copy_from_slice(&[192, 0, 2, 1]);
        error.extend_from_slice(&quote);
        error.extend_from_slice(&request[..8]);
        assert!(matches_response(&request, &error, "192.0.2.1".parse().unwrap()));
        assert!(!matches_response(&request, &error, "192.0.2.2".parse().unwrap()));
        translate_error(&mut error, "10.0.0.5".parse().unwrap(), "198.18.0.2".parse().unwrap());
        assert_eq!(&error[20..24], &[10, 0, 0, 5]);
        assert_eq!(&error[24..28], &[198, 18, 0, 2]);
        assert_eq!(checksum(&error[8..28]), 0);
        assert_eq!(&error[4..8], &[0, 0, 5, 0], "Keep the actual path MTU");
        error[35] ^= 1;
        assert!(!matches_response(&request, &error, "198.18.0.2".parse().unwrap()));
    }

    #[test]
    fn ipv6_error_translation_updates_truncated_quoted_pseudoheader_checksum() {
        let source: IpAddr = "2001:db8::1".parse().unwrap();
        let destination: IpAddr = "2001:db8::2".parse().unwrap();
        let mut request = vec![128, 0, 0, 0, 0x12, 0x34, 0, 1, 4, 5, 6, 7];
        repair_checksum(&mut request, source, destination);
        let mut error = vec![2, 0, 0, 0, 0, 0, 5, 0];
        let mut quote = vec![0; 40];
        quote[0] = 0x60; quote[6] = 58;
        if let (IpAddr::V6(source), IpAddr::V6(destination)) = (source, destination) {
            quote[8..24].copy_from_slice(&source.octets());
            quote[24..40].copy_from_slice(&destination.octets());
        }
        error.extend_from_slice(&quote);
        error.extend_from_slice(&request[..8]);
        assert!(matches_response(&request, &error, destination));
        let client: IpAddr = "fd00::5".parse().unwrap();
        let target: IpAddr = "2001:db8::99".parse().unwrap();
        translate_error(&mut error, client, target);
        let mut expected = request;
        repair_checksum(&mut expected, client, target);
        assert_eq!(&error[48..56], &expected[..8]);
        assert!(matches_response(&expected, &error, target));
    }
}
