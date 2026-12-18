//! VLESS client (protocol version 0) over any stream transport (TCP, TLS, WebSocket).
//!
//! Request:  ver(0) uuid(16) addons_len addons cmd(1=tcp) port(2) atyp addr, then payload.
//! The only addon is the flow (protobuf field 1), set for XTLS-Vision; see [`crate::proxy::vision`].
//! Response: ver addons_len addons..., then payload.

use std::io;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};

use anyhow::{bail, Result};
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt, ReadBuf};

use crate::transport::Transport;
use crate::udp::{write_port_addr, UdpPipe};
use crate::util::{BoxStream, Target};

pub fn parse_uuid(s: &str) -> Result<[u8; 16]> {
    let hex: String = s.chars().filter(|c| *c != '-').collect();
    let bytes = hex::decode(&hex).map_err(|_| anyhow::anyhow!("bad uuid {s:?}"))?;
    match <[u8; 16]>::try_from(bytes) {
        Ok(b) => Ok(b),
        Err(_) => bail!("bad uuid {s:?}: expected 16 bytes"),
    }
}

/// A VMess or VLESS user id: a UUID, or any other text mapped to one the way Xray and
/// mihomo do (UUIDv5 of the text in the all-zero namespace), so `uuid: mypassword` reaches
/// a server that was set up with the same text.
pub fn parse_user_id(s: &str) -> Result<[u8; 16]> {
    if let Ok(id) = parse_uuid(s) {
        return Ok(id);
    }
    if s.is_empty() || s.len() > 30 {
        bail!("bad uuid {s:?}: expected a UUID or up to 30 bytes of text");
    }
    use sha1::{Digest, Sha1};
    let mut hasher = Sha1::new();
    hasher.update([0u8; 16]);
    hasher.update(s.as_bytes());
    let digest = hasher.finalize();
    let mut id = [0u8; 16];
    id.copy_from_slice(&digest[..16]);
    id[6] = (id[6] & 0x0f) | 0x50;
    id[8] = (id[8] & 0x3f) | 0x80;
    Ok(id)
}

const CMD_TCP: u8 = 1;

const CMD_MUX: u8 = 3;

/// Addresses use Xray's `port type addr`; Mux (XUDP) requests carry none.
fn request_header(uuid: &[u8; 16], flow: Option<&str>, cmd: u8, target: Option<&Target>) -> Result<Vec<u8>> {
    let mut h = Vec::with_capacity(64);
    h.push(0);
    h.extend_from_slice(uuid);
    match flow {
        Some(f) => h.extend_from_slice(&[f.len() as u8 + 2, 0x0a, f.len() as u8]),
        None => h.push(0),
    }
    h.extend_from_slice(flow.unwrap_or_default().as_bytes());
    h.push(cmd);
    if let Some(t) = target {
        write_port_addr(t, &mut h)?;
    }
    Ok(h)
}

/// Propagates `Pending` out of `poll_read` from inside its loop.
macro_rules! ready {
    ($e:expr) => {
        match $e {
            Poll::Ready(r) => r,
            Poll::Pending => return Poll::Pending,
        }
    };
}

enum Head {
    Version,
    AddonsLen,
    Addons(usize),
    Done,
}

/// Strips the response header off the inner stream before handing data to the reader.
struct VlessStream<S> {
    inner: S,
    head: Head,
}

fn eof(msg: &str) -> io::Error {
    io::Error::new(io::ErrorKind::UnexpectedEof, format!("vless: {msg}"))
}

impl<S: AsyncRead + Unpin> AsyncRead for VlessStream<S> {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
        let this = &mut *self;
        loop {
            let want = match this.head {
                Head::Done => return Pin::new(&mut this.inner).poll_read(cx, buf),
                Head::Version | Head::AddonsLen => 1,
                Head::Addons(left) => left,
            };
            let mut scratch = [0u8; 255];
            let mut rb = ReadBuf::new(&mut scratch[..want]);
            ready!(Pin::new(&mut this.inner).poll_read(cx, &mut rb))?;
            let got = rb.filled();
            if got.is_empty() {
                return Poll::Ready(Err(eof("closed before response header")));
            }
            this.head = match this.head {
                Head::Version if got[0] != 0 => {
                    return Poll::Ready(Err(io::Error::new(io::ErrorKind::InvalidData, "vless: bad response version")))
                }
                Head::Version => Head::AddonsLen,
                Head::AddonsLen if got[0] == 0 => Head::Done,
                Head::AddonsLen => Head::Addons(got[0] as usize),
                Head::Addons(left) if got.len() == left => Head::Done,
                Head::Addons(left) => Head::Addons(left - got.len()),
                Head::Done => unreachable!(),
            };
        }
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for VlessStream<S> {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

pub struct VlessServer {
    uuid: [u8; 16],
    transport: Arc<Transport>,
    vision: bool,
}

impl VlessServer {
    pub fn new(transport: Transport, uuid: &str, flow: Option<&str>) -> Result<Self> {
        let vision = match flow.unwrap_or_default() {
            "" => false,
            f if crate::proxy::vision::is_vision(f) => true,
            other => bail!("unsupported VLESS flow {other:?}"),
        };
        Ok(VlessServer { uuid: parse_user_id(uuid)?, transport: Arc::new(transport), vision })
    }

    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        if !self.vision {
            return self.connect_cmd(target, CMD_TCP).await;
        }
        let header = request_header(&self.uuid, Some(crate::proxy::vision::FLOW), CMD_TCP, Some(target))?;
        let (raw, tls) = self.transport.connect_records().await?;
        Ok(crate::proxy::vision::connect(raw, tls, self.uuid, header))
    }

    /// UDP is XUDP (command Mux, no address in the header), so one connection reaches
    /// any number of remotes. Vision doesn't apply: Xray takes XUDP without a flow even
    /// from Vision users, as long as the first Mux frame comes with the header.
    pub fn open_udp(&self, target: &Target) -> UdpPipe {
        let (uuid, transport) = (self.uuid, self.transport.clone());
        crate::udp::xudp(target, move |first| async move {
            let mut req = request_header(&uuid, None, CMD_MUX, None)?;
            req.extend_from_slice(&first);
            let mut stream = transport.connect().await?;
            stream.write_all(&req).await?;
            stream.flush().await?;
            Ok(Box::new(VlessStream { inner: stream, head: Head::Version }) as BoxStream)
        })
    }

    pub async fn open_udp_over(&self, wire: BoxStream, target: &Target) -> Result<UdpPipe> {
        let stream = crate::transport::through(wire, self.transport.connect()).await?;
        let uuid = self.uuid;
        Ok(crate::udp::xudp(target, move |first| async move {
            let mut req = request_header(&uuid, None, CMD_MUX, None)?;
            req.extend_from_slice(&first);
            let mut stream = stream;
            stream.write_all(&req).await?;
            stream.flush().await?;
            Ok(Box::new(VlessStream { inner: stream, head: Head::Version }) as BoxStream)
        }))
    }

    async fn connect_cmd(&self, target: &Target, cmd: u8) -> Result<BoxStream> {
        let header = request_header(&self.uuid, None, cmd, Some(target))?;
        let mut stream = self.transport.connect().await?;
        stream.write_all(&header).await?;
        stream.flush().await?;
        Ok(Box::new(VlessStream { inner: stream, head: Head::Version }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::AsyncReadExt;

    #[tokio::test]
    async fn only_tcp_mux_udp_consumes_the_relay_and_exchanges_xudp() {
        let transport = Transport::new("memory.invalid".into(), 1, false, None, false, None).unwrap();
        let node = VlessServer::new(transport, "b831381d-6324-4d53-ad4f-8cda48b30811", None).unwrap();
        let header = request_header(&node.uuid, None, CMD_MUX, None).unwrap();
        let mux = crate::proxy::singmux::Mux::new(crate::proxy::singmux::Base::Vless(node), crate::proxy::singmux::MuxOptions {
            protocol: crate::proxy::singmux::Protocol::Smux, padding: false, only_tcp: true,
        });
        let target = Target::new("1.1.1.1", 53);
        let (wire, mut peer) = tokio::io::duplex(4096);
        let mut pipe = crate::transport::through(Box::new(wire), mux.open_udp_unshared(&target)).await.unwrap();
        pipe.tx.send(crate::udp::Packet { addr: target.clone(), data: b"query".to_vec() }).await.unwrap();
        let frame = crate::udp::xudp_frame(true, &target, b"query").unwrap();
        let mut bytes = vec![0; header.len() + frame.len()];
        tokio::time::timeout(std::time::Duration::from_secs(1), peer.read_exact(&mut bytes)).await.unwrap().unwrap();
        assert_eq!(&bytes[..header.len()], header);
        assert_eq!(&bytes[header.len()..], frame);
        peer.write_all(&[0, 0]).await.unwrap();
        peer.write_all(&crate::udp::xudp_frame(true, &target, b"answer").unwrap()).await.unwrap();
        let reply = tokio::time::timeout(std::time::Duration::from_secs(1), pipe.rx.recv()).await.unwrap().unwrap();
        assert_eq!(reply.data, b"answer");
        assert_eq!(reply.addr.to_string(), target.to_string());
    }

    #[test]
    fn uuid_and_header() {
        let u = parse_uuid("b831381d-6324-4d53-ad4f-8cda48b30811").unwrap();
        assert_eq!(u[0], 0xb8);
        assert!(parse_uuid("1234").is_err());
        // Xray's mapping: `xray uuid -i example` prints this id.
        let mapped = parse_user_id("example").unwrap();
        assert_eq!(hex::encode(mapped), "feb54431301b52bb a6dd e1e93e81bb9e".replace(' ', ""));
        assert_eq!(parse_user_id("b831381d-6324-4d53-ad4f-8cda48b30811").unwrap(), u);
        assert!(parse_user_id("").is_err());
        assert!(parse_user_id(&"x".repeat(31)).is_err());
        let h = request_header(&u, None, CMD_TCP, Some(&Target::new("a.com", 443))).unwrap();
        assert_eq!(&h[17..], &[0, 1, 1, 187, 2, 5, b'a', b'.', b'c', b'o', b'm']);
        let h = request_header(&u, Some("xtls-rprx-vision"), CMD_TCP, Some(&Target::new("a.com", 443))).unwrap();
        assert_eq!(&h[17..20], &[18, 0x0a, 16]);
        assert_eq!(&h[20..36], b"xtls-rprx-vision");
        assert_eq!(&h[36..], &[1, 1, 187, 2, 5, b'a', b'.', b'c', b'o', b'm']);
        assert_eq!(&request_header(&u, None, CMD_MUX, None).unwrap()[17..], &[0, 3]);
    }

    #[tokio::test]
    async fn strips_response_header() {
        for wire in [&b"\x00\x00hello"[..], &b"\x00\x03abchello"[..]] {
            let mut s = VlessStream { inner: wire, head: Head::Version };
            let mut out = Vec::new();
            s.read_to_end(&mut out).await.unwrap();
            assert_eq!(out, b"hello");
        }
        let mut s = VlessStream { inner: &b"\x01\x00x"[..], head: Head::Version };
        assert!(s.read_to_end(&mut Vec::new()).await.is_err());
    }
}
