//! Hysteria packet obfuscation, as a socket wrapper under quinn so QUIC itself is unaware
//! of it. Hysteria2 "Salamander": `salt(8) | payload XOR BLAKE2b-256(password | salt)`.
//! Hysteria v1 "xplus": `salt(16) | payload XOR SHA-256(password | salt)`. Both repeat
//! the 32-byte key over the payload.

use std::fmt;
use std::io::{self, IoSliceMut};
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};

use blake2::{Blake2b, Digest};
use quinn::udp::{RecvMeta, Transmit};
use quinn::{AsyncUdpSocket, UdpPoller};
use rand::RngCore;

type Blake2b256 = Blake2b<blake2::digest::consts::U32>;

/// Which obfuscation a wrapped socket applies.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Scheme {
    Salamander,
    XPlus,
}

impl Scheme {
    fn salt(self) -> usize {
        match self {
            Scheme::Salamander => 8,
            Scheme::XPlus => 16,
        }
    }

    fn keystream(self, password: &[u8], salt: &[u8]) -> [u8; 32] {
        match self {
            Scheme::Salamander => {
                let mut h = Blake2b256::new();
                h.update(password);
                h.update(salt);
                h.finalize().into()
            }
            Scheme::XPlus => {
                use sha2::Digest as _;
                let mut h = sha2::Sha256::new();
                h.update(password);
                h.update(salt);
                h.finalize().into()
            }
        }
    }
}

fn xor(data: &mut [u8], key: &[u8; 32]) {
    for (i, b) in data.iter_mut().enumerate() {
        *b ^= key[i % 32];
    }
}

pub fn obfuscate(password: &[u8], payload: &[u8]) -> Vec<u8> {
    obfuscate_with(Scheme::Salamander, password, payload)
}

pub fn obfuscate_with(scheme: Scheme, password: &[u8], payload: &[u8]) -> Vec<u8> {
    let salt = scheme.salt();
    let mut out = vec![0u8; salt + payload.len()];
    rand::thread_rng().fill_bytes(&mut out[..salt]);
    out[salt..].copy_from_slice(payload);
    let key = scheme.keystream(password, &out[..salt]);
    xor(&mut out[salt..], &key);
    out
}

/// Reverses [`obfuscate`] in place; returns the payload length (0 if too short).
pub fn deobfuscate_in_place(password: &[u8], packet: &mut [u8]) -> usize {
    deobfuscate_with(Scheme::Salamander, password, packet)
}

pub fn deobfuscate_with(scheme: Scheme, password: &[u8], packet: &mut [u8]) -> usize {
    let salt = scheme.salt();
    if packet.len() <= salt {
        return 0;
    }
    let key = scheme.keystream(password, &packet[..salt]);
    xor(&mut packet[salt..], &key);
    packet.copy_within(salt.., 0);
    packet.len() - salt
}

pub struct Salamander {
    inner: Arc<dyn AsyncUdpSocket>,
    password: Vec<u8>,
    scheme: Scheme,
}

impl Salamander {
    pub fn new(inner: Arc<dyn AsyncUdpSocket>, password: &str) -> Self {
        Self::with_scheme(inner, password, Scheme::Salamander)
    }

    pub fn with_scheme(inner: Arc<dyn AsyncUdpSocket>, password: &str, scheme: Scheme) -> Self {
        Salamander { inner, password: password.as_bytes().to_vec(), scheme }
    }
}

impl fmt::Debug for Salamander {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:?}", self.scheme)
    }
}

impl AsyncUdpSocket for Salamander {
    fn create_io_poller(self: Arc<Self>) -> Pin<Box<dyn UdpPoller>> {
        self.inner.clone().create_io_poller()
    }

    fn try_send(&self, transmit: &Transmit) -> io::Result<()> {
        // max_transmit_segments() is 1, so each transmit is exactly one datagram.
        let contents = obfuscate_with(self.scheme, &self.password, transmit.contents);
        self.inner.try_send(&Transmit {
            destination: transmit.destination,
            ecn: transmit.ecn,
            contents: &contents,
            segment_size: None,
            src_ip: transmit.src_ip,
        })
    }

    fn poll_recv(&self, cx: &mut Context, bufs: &mut [IoSliceMut<'_>], meta: &mut [RecvMeta]) -> Poll<io::Result<usize>> {
        let n = match self.inner.poll_recv(cx, bufs, meta) {
            Poll::Ready(Ok(n)) => n,
            other => return other,
        };
        for (buf, m) in bufs.iter_mut().zip(meta.iter_mut()).take(n) {
            // With receive offload (Linux GRO) one buffer holds several datagrams of `stride`
            // bytes each (the last may be shorter). Each has its own salt: undo them one by one
            // and pack the results back to back, so Quinn splits them by the new stride.
            let stride = m.stride.max(1);
            let (mut read, mut written, mut new_stride) = (0, 0, 0);
            while read < m.len {
                let segment = stride.min(m.len - read);
                let len = deobfuscate_with(self.scheme, &self.password, &mut buf[read..read + segment]);
                buf.copy_within(read..read + len, written);
                if new_stride == 0 {
                    new_stride = len;
                }
                read += segment;
                written += len;
            }
            m.len = written;
            m.stride = new_stride.max(1);
        }
        Poll::Ready(Ok(n))
    }

    fn local_addr(&self) -> io::Result<std::net::SocketAddr> {
        self.inner.local_addr()
    }

    fn may_fragment(&self) -> bool {
        self.inner.may_fragment()
    }

    fn max_transmit_segments(&self) -> usize {
        1
    }

    fn max_receive_segments(&self) -> usize {
        1
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_and_wrong_password() {
        let payload: Vec<u8> = (0..1300u32).map(|i| i as u8).collect();
        let mut wire = obfuscate(b"secret", &payload);
        assert_eq!(wire.len(), payload.len() + 8);
        assert_ne!(&wire[8..], &payload[..]);
        let mut other = wire.clone();
        let n = deobfuscate_in_place(b"secret", &mut wire);
        assert_eq!(&wire[..n], &payload[..]);
        let n = deobfuscate_in_place(b"wrong", &mut other);
        assert_ne!(&other[..n], &payload[..]);
        assert_eq!(deobfuscate_in_place(b"x", &mut [1, 2, 3]), 0);
    }

    /// Matches apernet/hysteria v1 `XPlusObfuscator`: 16-byte salt, SHA-256(key | salt).
    #[test]
    fn xplus_matches_the_v1_layout() {
        use sha2::Digest as _;
        let payload = b"hello hysteria v1, longer than one 32-byte key block".to_vec();
        let mut wire = obfuscate_with(Scheme::XPlus, b"pw", &payload);
        assert_eq!(wire.len(), payload.len() + 16);
        let key: [u8; 32] = sha2::Sha256::digest([b"pw".as_slice(), &wire[..16]].concat()).into();
        let manual: Vec<u8> = wire[16..].iter().enumerate().map(|(i, c)| c ^ key[i % 32]).collect();
        assert_eq!(manual, payload);
        let n = deobfuscate_with(Scheme::XPlus, b"pw", &mut wire);
        assert_eq!(&wire[..n], &payload[..]);
    }
}
