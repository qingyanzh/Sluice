//! Run a QUIC/WireGuard transport over a previous proxy's UDP association.
use crate::{
    udp::{Packet, UdpPipe},
    util::Target,
};
use anyhow::{bail, Result};
use std::{
    fmt,
    io::{self, IoSliceMut},
    net::SocketAddr,
    pin::Pin,
    sync::{Arc, Mutex},
    task::{Context, Poll, Waker},
};

tokio::task_local! { static PATH: Mutex<Option<UdpPipe>>; }
pub async fn through<F: std::future::Future>(pipe: UdpPipe, future: F) -> F::Output {
    PATH.scope(Mutex::new(Some(pipe)), future).await
}
pub fn take() -> Result<Option<UdpPipe>> {
    match PATH.try_with(|path| path.lock().unwrap().take()) {
        Ok(Some(pipe)) => Ok(Some(pipe)),
        Ok(None) => bail!("relay datagram transport already consumed"),
        Err(_) => Ok(None),
    }
}
pub fn supplied() -> bool {
    PATH.try_with(|_| ()).is_ok()
}

pub struct DatagramSocket {
    tx: tokio::sync::mpsc::Sender<Packet>,
    rx: Mutex<tokio::sync::mpsc::Receiver<Packet>>,
    peer: SocketAddr,
    writers: Arc<Mutex<Vec<Waker>>>,
}
impl fmt::Debug for DatagramSocket {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DatagramSocket")
            .field("peer", &self.peer)
            .finish()
    }
}
impl DatagramSocket {
    pub fn new(mut pipe: UdpPipe, peer: SocketAddr, target: Target) -> Arc<Self> {
        let (tx, mut rx) = tokio::sync::mpsc::channel::<Packet>(256);
        let writers = Arc::new(Mutex::new(Vec::<Waker>::new()));
        let wake = writers.clone();
        let (incoming, received) = tokio::sync::mpsc::channel(256);
        tokio::spawn(async move {
            let upload = async {
                while let Some(mut packet) = rx.recv().await {
                    for waker in wake.lock().unwrap().drain(..) {
                        waker.wake();
                    }
                    packet.addr = target.clone();
                    if pipe.tx.send(packet).await.is_err() {
                        break;
                    }
                }
            };
            let download = async {
                while let Some(packet) = pipe.rx.recv().await {
                    if incoming.send(packet).await.is_err() {
                        break;
                    }
                }
            };
            tokio::select! { _ = incoming.closed() => {}, _ = upload => {}, _ = download => {} }
            drop(rx);
            for waker in wake.lock().unwrap().drain(..) {
                waker.wake();
            }
        });
        Arc::new(Self {
            tx,
            rx: Mutex::new(received),
            peer,
            writers,
        })
    }
}
#[derive(Debug)]
struct Poller(Arc<DatagramSocket>);
impl quinn::UdpPoller for Poller {
    fn poll_writable(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        if self.0.tx.is_closed() {
            return Poll::Ready(Err(io::ErrorKind::BrokenPipe.into()));
        }
        if self.0.tx.capacity() > 0 {
            return Poll::Ready(Ok(()));
        }
        let mut writers = self.0.writers.lock().unwrap();
        if !writers.iter().any(|w| w.will_wake(cx.waker())) {
            writers.push(cx.waker().clone());
        }
        if self.0.tx.capacity() > 0 {
            Poll::Ready(Ok(()))
        } else {
            Poll::Pending
        }
    }
}
impl quinn::AsyncUdpSocket for DatagramSocket {
    fn create_io_poller(self: Arc<Self>) -> Pin<Box<dyn quinn::UdpPoller>> {
        Box::pin(Poller(self))
    }
    fn try_send(&self, packet: &quinn::udp::Transmit<'_>) -> io::Result<()> {
        self.tx
            .try_send(Packet {
                addr: Target::new(&self.peer.ip().to_string(), self.peer.port()),
                data: packet.contents.to_vec(),
            })
            .map_err(|error| match error {
                tokio::sync::mpsc::error::TrySendError::Full(_) => io::ErrorKind::WouldBlock.into(),
                _ => io::ErrorKind::BrokenPipe.into(),
            })
    }
    fn poll_recv(
        &self,
        cx: &mut Context<'_>,
        buffers: &mut [IoSliceMut<'_>],
        meta: &mut [quinn::udp::RecvMeta],
    ) -> Poll<io::Result<usize>> {
        let packet = match std::task::ready!(self.rx.lock().unwrap().poll_recv(cx)) {
            Some(packet) => packet,
            None => return Poll::Ready(Err(io::ErrorKind::BrokenPipe.into())),
        };
        if buffers.is_empty() || meta.is_empty() || buffers[0].len() < packet.data.len() {
            return Poll::Ready(Err(io::ErrorKind::InvalidData.into()));
        }
        buffers[0][..packet.data.len()].copy_from_slice(&packet.data);
        meta[0] = quinn::udp::RecvMeta {
            addr: self.peer,
            len: packet.data.len(),
            stride: packet.data.len(),
            ecn: None,
            dst_ip: None,
        };
        Poll::Ready(Ok(1))
    }
    fn local_addr(&self) -> io::Result<SocketAddr> {
        Ok(if self.peer.is_ipv4() {
            "0.0.0.0:0"
        } else {
            "[::]:0"
        }
        .parse()
        .unwrap())
    }
}
