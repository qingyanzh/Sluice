//! Read-only QUIC v1/v2 Initial inspection (RFC 9001 / RFC 9369). Initial keys
//! are public; handshake/application secrets are never derived here. All input
//! datagrams stay untouched so an excluded flow can be relayed byte-for-byte.
use std::io::Cursor;

pub struct ClientHello {
    pub server_name: Option<String>,
    pub http3: bool,
}

fn integer(bytes: &[u8], at: &mut usize) -> Option<u64> {
    let first = *bytes.get(*at)?;
    let length = 1usize << (first >> 6);
    let end = at.checked_add(length)?;
    let data = bytes.get(*at..end)?;
    *at = end;
    Some(data.iter().skip(1).fold(u64::from(first & 63), |value, byte| (value << 8) | u64::from(*byte)))
}

pub fn is_initial(bytes: &[u8]) -> bool {
    if bytes.len() < 7 || bytes[0] & 0xc0 != 0xc0 {
        return false;
    }
    match u32::from_be_bytes(bytes[1..5].try_into().unwrap()) {
        1 => bytes[0] & 0x30 == 0,
        0x6b3343cf => bytes[0] & 0x30 == 0x10,
        _ => false,
    }
}

pub fn inspect(datagrams: &[Vec<u8>]) -> Option<ClientHello> {
    let mut crypto = Vec::<u8>::new();
    let mut present = Vec::<bool>::new();
    let mut largest = None::<u64>;
    let mut connection_id = None::<Vec<u8>>;
    for datagram in datagrams {
        let mut begin = 0;
        while is_initial(datagram.get(begin..)?) {
            let bytes = &datagram[begin..];
            let version = if bytes[4] == 1 { rustls::quic::Version::V1 } else { rustls::quic::Version::V2 };
            let destination_length = usize::from(bytes[5]);
            if destination_length > 20 {
                return None;
            }
            let destination = bytes.get(6..6 + destination_length)?;
            if connection_id.as_deref().is_some_and(|id| id != destination) {
                return None;
            }
            connection_id = Some(destination.to_vec());
            let mut at = 6 + destination_length;
            let source_length = usize::from(*bytes.get(at)?);
            if source_length > 20 {
                return None;
            }
            at = at.checked_add(1 + source_length)?;
            let token_length = usize::try_from(integer(bytes, &mut at)?).ok()?;
            at = at.checked_add(token_length)?;
            let length = usize::try_from(integer(bytes, &mut at)?).ok()?;
            let end = at.checked_add(length)?;
            let mut packet = bytes.get(..end)?.to_vec();
            let suite = rustls::crypto::ring::cipher_suite::TLS13_AES_128_GCM_SHA256.tls13()?;
            let keys = rustls::quic::Keys::initial(version, suite, suite.quic?, destination, rustls::Side::Server);
            let sample = packet.get(at + 4..at + 4 + keys.remote.header.sample_len())?.to_vec();
            let mut first = packet[0];
            keys.remote.header.decrypt_in_place(&sample, &mut first, packet.get_mut(at..at + 4)?).ok()?;
            packet[0] = first;
            let number_length = usize::from(first & 3) + 1;
            let truncated = packet.get(at..at + number_length)?.iter().fold(0u64, |value, byte| (value << 8) | u64::from(*byte));
            let expected = largest.map_or(0, |value| value + 1);
            let window = 1u64 << (number_length * 8);
            let mut number = (expected & !(window - 1)) | truncated;
            if number + window / 2 <= expected {
                number += window;
            } else if number > expected + window / 2 && number >= window {
                number -= window;
            }
            largest = Some(largest.map_or(number, |old| old.max(number)));
            let header_end = at + number_length;
            let (header, payload) = packet.split_at_mut(header_end);
            let plaintext = keys.remote.packet.decrypt_in_place(number, header, payload).ok()?;
            let mut frame_at = 0;
            while frame_at < plaintext.len() {
                match integer(plaintext, &mut frame_at)? {
                    0 | 1 => {}
                    kind @ (2 | 3) => {
                        integer(plaintext, &mut frame_at)?;
                        integer(plaintext, &mut frame_at)?;
                        let ranges = integer(plaintext, &mut frame_at)?;
                        if ranges > 256 {
                            return None;
                        }
                        integer(plaintext, &mut frame_at)?;
                        for _ in 0..ranges {
                            integer(plaintext, &mut frame_at)?;
                            integer(plaintext, &mut frame_at)?;
                        }
                        if kind == 3 {
                            for _ in 0..3 {
                                integer(plaintext, &mut frame_at)?;
                            }
                        }
                    }
                    6 => {
                        let offset = usize::try_from(integer(plaintext, &mut frame_at)?).ok()?;
                        let count = usize::try_from(integer(plaintext, &mut frame_at)?).ok()?;
                        let stop = offset.checked_add(count)?;
                        if stop > 65536 {
                            return None;
                        }
                        let fragment = plaintext.get(frame_at..frame_at.checked_add(count)?)?;
                        if crypto.len() < stop {
                            crypto.resize(stop, 0);
                            present.resize(stop, false);
                        }
                        for (index, byte) in fragment.iter().enumerate() {
                            if present[offset + index] && crypto[offset + index] != *byte {
                                return None;
                            }
                            crypto[offset + index] = *byte;
                            present[offset + index] = true;
                        }
                        frame_at += count;
                    }
                    _ => return None,
                }
            }
            begin += end;
            if crypto.len() >= 4 && present[..4].iter().all(|value| *value) {
                if crypto[0] != 1 {
                    return None;
                }
                let hello_length = ((usize::from(crypto[1]) << 16) | (usize::from(crypto[2]) << 8) | usize::from(crypto[3])) + 4;
                if hello_length > 65536 {
                    return None;
                }
                if crypto.len() >= hello_length && present[..hello_length].iter().all(|value| *value) {
                    let mut records = Vec::new();
                    for part in crypto[..hello_length].chunks(16384) {
                        records.extend_from_slice(&[22, 3, 3]);
                        records.extend_from_slice(&(part.len() as u16).to_be_bytes());
                        records.extend_from_slice(part);
                    }
                    let mut acceptor = rustls::server::Acceptor::default();
                    let mut input = Cursor::new(records);
                    loop {
                        if acceptor.read_tls(&mut input).ok()? == 0 {
                            return None;
                        }
                        if let Some(accepted) = acceptor.accept().ok()? {
                            let hello = accepted.client_hello();
                            return Some(ClientHello {
                                server_name: hello.server_name().map(String::from),
                                http3: hello.alpn().is_some_and(|mut protocols| protocols.any(|value| value == b"h3")),
                            });
                        }
                    }
                }
            }
            if begin == datagram.len() {
                break;
            }
        }
    }
    None
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::sync::Arc;

    /// The Initial packets of a client asking for `name`, its ClientHello spread over `count`
    /// of them. Quinn negotiates QUIC v1 only, so these are built as v2 from a real TLS
    /// ClientHello with the protection keys of RFC 9369.
    pub(crate) fn initials(name: &str, count: usize) -> Vec<Vec<u8>> {
        let mut tls = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_root_certificates(rustls::RootCertStore::empty())
            .with_no_client_auth();
        tls.alpn_protocols = vec![b"h3".to_vec()];
        let mut client = rustls::ClientConnection::new(Arc::new(tls), name.to_string().try_into().unwrap()).unwrap();
        let mut records = Vec::new();
        client.write_tls(&mut records).unwrap();
        let hello = &records[5..];
        let cid = [0x11; 8];
        let suite = rustls::crypto::ring::cipher_suite::TLS13_AES_128_GCM_SHA256.tls13().unwrap();
        let keys = rustls::quic::Keys::initial(rustls::quic::Version::V2, suite, suite.quic.unwrap(), &cid, rustls::Side::Client);
        let size = hello.len().div_ceil(count);
        let packet = |(number, part): (usize, &[u8])| {
            // One CRYPTO frame: its offset in the ClientHello, its length, its bytes.
            let mut payload = vec![6];
            payload.extend_from_slice(&((number * size) as u16 | 0x4000).to_be_bytes());
            payload.extend_from_slice(&(part.len() as u16 | 0x4000).to_be_bytes());
            payload.extend_from_slice(part);
            payload.resize(1200, 0);
            let mut packet = vec![0xd0, 0x6b, 0x33, 0x43, 0xcf, 8];
            packet.extend_from_slice(&cid);
            packet.extend_from_slice(&[0, 0]);
            packet.extend_from_slice(&((payload.len() + 17) as u16 | 0x4000).to_be_bytes());
            let pn = packet.len();
            packet.push(number as u8);
            let tag = keys.local.packet.encrypt_in_place(number as u64, &packet, &mut payload).unwrap();
            packet.extend_from_slice(&payload);
            packet.extend_from_slice(tag.as_ref());
            let sample = packet[pn + 4..pn + 4 + keys.local.header.sample_len()].to_vec();
            let mut first = packet[0];
            keys.local.header.encrypt_in_place(&sample, &mut first, &mut packet[pn..pn + 1]).unwrap();
            packet[0] = first;
            packet
        };
        hello.chunks(size).enumerate().map(packet).collect()
    }

    #[tokio::test]
    async fn extracts_authenticated_initial_client_hello_for_both_versions_without_changing_packets() {
        {
            let version = 1;
            let mut tls = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_root_certificates(rustls::RootCertStore::empty())
                .with_no_client_auth();
            tls.alpn_protocols = vec![b"h3".to_vec()];
            let mut config = quinn::ClientConfig::new(Arc::new(quinn::crypto::rustls::QuicClientConfig::try_from(tls).unwrap()));
            config.version(version);
            let peer = "127.0.0.1:443".parse().unwrap();
            let (client, mut capture) = crate::udp::pipe_pair();
            let socket = crate::quic_pipe::DatagramSocket::new(client, peer, peer.into());
            let mut endpoint =
                quinn::Endpoint::new_with_abstract_socket(quinn::EndpointConfig::default(), None, socket, Arc::new(quinn::TokioRuntime)).unwrap();
            endpoint.set_default_client_config(config);
            let connecting = endpoint.connect(peer, "inspect.example").unwrap();
            let packet = tokio::time::timeout(std::time::Duration::from_secs(2), capture.rx.recv()).await.unwrap().unwrap().data;
            let before = packet.clone();
            assert!(is_initial(&packet));
            let hello = inspect(&[packet]).expect("QUIC Initial contains a complete ClientHello");
            assert_eq!(hello.server_name.as_deref(), Some("inspect.example"));
            assert!(hello.http3);
            let mut corrupted = before.clone();
            let last = corrupted.len() - 1;
            corrupted[last] ^= 1;
            assert!(inspect(&[corrupted]).is_none(), "A failed Initial AEAD tag must not produce a hostname");
            assert!(inspect(&[before[..10].to_vec()]).is_none());
            drop(connecting);
            endpoint.close(0u32.into(), b"done");
        }
        let packets = initials("v2.example", 1);
        let hello = inspect(&packets).unwrap();
        assert_eq!(hello.server_name.as_deref(), Some("v2.example"));
        assert!(hello.http3);
        assert!(!is_initial(b"not QUIC"));
    }
}
