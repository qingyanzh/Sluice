//! Source fragmentation for IPv6 UDP, which smoltcp does not emit itself.
use anyhow::{bail, Result};
use std::net::{Ipv6Addr, SocketAddr};
use tokio::sync::mpsc;

pub(crate) async fn send(
    socket: &tokio_smoltcp::UdpSocket,
    payload: &[u8],
    destination: SocketAddr,
    mtu: usize,
    outgoing: &mpsc::Sender<Vec<u8>>,
) -> Result<()> {
    match (socket.local_addr()?, destination) {
        (SocketAddr::V6(source), SocketAddr::V6(destination)) if payload.len() + 48 > mtu => {
            for packet in fragments(
                *source.ip(),
                source.port(),
                *destination.ip(),
                destination.port(),
                payload,
                mtu,
                rand::random(),
            )? {
                outgoing.send(packet).await?;
            }
        }
        _ => {
            socket.send_to(payload, destination).await?;
        }
    }
    Ok(())
}

fn fragments(
    source: Ipv6Addr,
    source_port: u16,
    destination: Ipv6Addr,
    destination_port: u16,
    payload: &[u8],
    mtu: usize,
    identifier: u32,
) -> Result<Vec<Vec<u8>>> {
    if payload.len() > 65527 {
        bail!("IPv6 UDP payload exceeds 65527 bytes");
    }
    let chunk = mtu.saturating_sub(48) / 8 * 8;
    if chunk < 8 {
        bail!("IPv6 tunnel MTU is too small");
    }
    let length = payload.len() + 8;
    let mut udp = Vec::with_capacity(length);
    udp.extend_from_slice(&source_port.to_be_bytes());
    udp.extend_from_slice(&destination_port.to_be_bytes());
    udp.extend_from_slice(&(length as u16).to_be_bytes());
    udp.extend_from_slice(&[0, 0]);
    udp.extend_from_slice(payload);
    let mut pseudo = Vec::with_capacity(40 + length);
    pseudo.extend_from_slice(&source.octets());
    pseudo.extend_from_slice(&destination.octets());
    pseudo.extend_from_slice(&(length as u32).to_be_bytes());
    pseudo.extend_from_slice(&[0, 0, 0, 17]);
    pseudo.extend_from_slice(&udp);
    let checksum = crate::icmp::checksum(&pseudo);
    udp[6..8].copy_from_slice(&if checksum == 0 { u16::MAX } else { checksum }.to_be_bytes());
    let mut packets = Vec::new();
    for (index, data) in udp.chunks(chunk).enumerate() {
        let offset = index * chunk;
        let mut packet = vec![0; 48];
        packet[0] = 0x60;
        packet[4..6].copy_from_slice(&((data.len() + 8) as u16).to_be_bytes());
        packet[6] = 44; // IPv6 Fragment extension
        packet[7] = 64;
        packet[8..24].copy_from_slice(&source.octets());
        packet[24..40].copy_from_slice(&destination.octets());
        packet[40] = 17; // Reassembled payload is UDP.
        let field = offset as u16 | u16::from(offset + data.len() < length);
        packet[42..44].copy_from_slice(&field.to_be_bytes());
        packet[44..48].copy_from_slice(&identifier.to_be_bytes());
        packet.extend_from_slice(data);
        packets.push(packet);
    }
    Ok(packets)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fragment_offsets_lengths_and_udp_checksum_follow_ipv6_wire_format() {
        let source: Ipv6Addr = "fd53::2".parse().unwrap();
        let destination: Ipv6Addr = "fd53::1".parse().unwrap();
        let payload = vec![0x5a; 4097];
        let packets = fragments(source, 30001, destination, 9053, &payload, 1280, 42).unwrap();
        assert_eq!(packets.len(), 4);
        let mut udp = Vec::new();
        for (index, packet) in packets.iter().enumerate() {
            assert!(packet.len() <= 1280);
            assert_eq!(&packet[6..8], &[44, 64]);
            assert_eq!(&packet[40..42], &[17, 0]);
            assert_eq!(
                u16::from_be_bytes(packet[42..44].try_into().unwrap()) & !7,
                udp.len() as u16
            );
            assert_eq!(packet[43] & 1, u8::from(index + 1 != packets.len()));
            assert_eq!(&packet[44..48], &42u32.to_be_bytes());
            udp.extend_from_slice(&packet[48..]);
        }
        assert_eq!(&udp[..6], &[0x75, 0x31, 0x23, 0x5d, 0x10, 0x09]);
        assert_eq!(&udp[8..], &payload);
        let mut pseudo = Vec::new();
        pseudo.extend_from_slice(&source.octets());
        pseudo.extend_from_slice(&destination.octets());
        pseudo.extend_from_slice(&(udp.len() as u32).to_be_bytes());
        pseudo.extend_from_slice(&[0, 0, 0, 17]);
        pseudo.extend_from_slice(&udp);
        assert_eq!(crate::icmp::checksum(&pseudo), 0);
        assert!(fragments(source, 1, destination, 2, &vec![0; 65528], 1280, 1).is_err());
        let mut reassembly = Reassembler::default();
        let mut complete = None;
        for packet in packets.iter().rev() {
            complete = reassembly.feed(packet.clone()).or(complete);
        }
        let complete = complete.expect("all fragments received in reverse order");
        assert_eq!(complete[6], 17);
        assert_eq!(&complete[40..], udp);
        assert_eq!(
            u16::from_be_bytes(complete[4..6].try_into().unwrap()) as usize,
            udp.len()
        );
        let mut overlaps = Reassembler::default();
        assert!(overlaps.feed(packets[0].clone()).is_none());
        assert!(overlaps.feed(packets[0].clone()).is_none());
        for packet in &packets[1..] {
            assert!(overlaps.feed(packet.clone()).is_none());
        }
    }
}

/// Bounded IPv6 reassembly before smoltcp: its IPv6 fragmentation feature only
/// handles 6LoWPAN, not ordinary IP interfaces. RFC 5722 overlaps discard a flow.
#[derive(Default)]
pub(crate) struct Reassembler {
    pending: std::collections::HashMap<(Ipv6Addr, Ipv6Addr, u32), Partial>,
}
struct Partial {
    prefix: Vec<u8>,
    previous_next: usize,
    next: u8,
    pieces: std::collections::BTreeMap<usize, Vec<u8>>,
    length: Option<usize>,
    touched: std::time::Instant,
}
impl Reassembler {
    pub(crate) fn feed(&mut self, packet: Vec<u8>) -> Option<Vec<u8>> {
        if packet.first().is_none_or(|byte| byte >> 4 != 6) {
            return Some(packet);
        }
        if packet.len() < 40 {
            return None;
        }
        let mut next = packet[6];
        let (mut offset, mut previous_next) = (40usize, 6usize);
        for _ in 0..8 {
            if next == 44 {
                break;
            }
            let length = match next {
                0 | 43 | 60 => usize::from(*packet.get(offset + 1)?) * 8 + 8,
                51 => (usize::from(*packet.get(offset + 1)?) + 2) * 4,
                _ => return Some(packet),
            };
            next = *packet.get(offset)?;
            previous_next = offset;
            offset = offset.checked_add(length)?;
            if offset > packet.len() {
                return None;
            }
        }
        if next != 44
            || offset + 8 > packet.len()
            || usize::from(u16::from_be_bytes([packet[4], packet[5]])) + 40 != packet.len()
        {
            return None;
        }
        let key = (
            Ipv6Addr::from(<[u8; 16]>::try_from(&packet[8..24]).ok()?),
            Ipv6Addr::from(<[u8; 16]>::try_from(&packet[24..40]).ok()?),
            u32::from_be_bytes(packet[offset + 4..offset + 8].try_into().ok()?),
        );
        let field = u16::from_be_bytes(packet[offset + 2..offset + 4].try_into().ok()?);
        let start = usize::from(field & !7);
        let more = field & 1 != 0;
        let data = &packet[offset + 8..];
        let end = start + data.len();
        if packet[offset + 1] != 0
            || field & 6 != 0
            || data.is_empty()
            || more && !data.len().is_multiple_of(8)
            || end + offset - 40 > 65535
        {
            self.pending.remove(&key);
            return None;
        }
        self.pending
            .retain(|_, value| value.touched.elapsed() < std::time::Duration::from_secs(30));
        if !self.pending.contains_key(&key) && self.pending.len() >= 32 {
            if let Some(oldest) = self
                .pending
                .iter()
                .min_by_key(|(_, value)| value.touched)
                .map(|(key, _)| *key)
            {
                self.pending.remove(&oldest);
            }
        }
        let partial = self.pending.entry(key).or_insert_with(|| Partial {
            prefix: packet[..offset].to_vec(),
            previous_next,
            next: packet[offset],
            pieces: Default::default(),
            length: None,
            touched: std::time::Instant::now(),
        });
        let overlap = partial
            .pieces
            .range(..=start)
            .next_back()
            .is_some_and(|(at, bytes)| *at + bytes.len() > start)
            || partial
                .pieces
                .range(start..)
                .next()
                .is_some_and(|(at, _)| *at < end);
        let inconsistent = partial.prefix.len() != offset
            || partial.previous_next != previous_next
            || partial.next != packet[offset]
            || partial.prefix[..4] != packet[..4]
            || partial.prefix[6..] != packet[6..offset]
            || partial
                .length
                .is_some_and(|length| end > length || !more && end != length)
            || !more
                && partial
                    .pieces
                    .iter()
                    .any(|(at, bytes)| *at + bytes.len() > end);
        if overlap || inconsistent {
            self.pending.remove(&key);
            return None;
        }
        partial.touched = std::time::Instant::now();
        if !more {
            partial.length = Some(end);
        }
        partial.pieces.insert(start, data.to_vec());
        let length = partial.length?;
        if partial.pieces.values().map(Vec::len).sum::<usize>() != length {
            return None;
        }
        let partial = self.pending.remove(&key)?;
        let mut complete = partial.prefix;
        complete[partial.previous_next] = partial.next;
        let payload_length = (complete.len() - 40 + length) as u16;
        complete[4..6].copy_from_slice(&payload_length.to_be_bytes());
        for (_, bytes) in partial.pieces {
            complete.extend_from_slice(&bytes);
        }
        Some(complete)
    }
}
