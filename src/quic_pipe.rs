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

tokio::task_local! {
    static PATH: Mutex<Option<UdpPipe>>;
    static ROUTE: Option<Vec<String>>;
}
pub async fn through<F: std::future::Future>(pipe: UdpPipe, future: F) -> F::Output {
    ROUTE.scope(None, PATH.scope(Mutex::new(Some(pipe)), future)).await
}
/// Only the router may identify an already-resolved relay prefix for session reuse.
pub(crate) async fn through_route<F: std::future::Future>(pipe: UdpPipe, route: &[String], future: F) -> F::Output {
    with_route(route, PATH.scope(Mutex::new(Some(pipe)), future)).await
}
pub(crate) async fn with_route<F: std::future::Future>(route: &[String], future: F) -> F::Output {
    ROUTE.scope(Some(route.to_vec()), future).await
}
pub(crate) fn route() -> Option<Vec<String>> { ROUTE.try_with(Clone::clone).ok().flatten() }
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

/// In-memory QUIC peer for protocol tests, independent of the host's firewall and DNS.
#[cfg(test)]
pub(crate) fn test_server(config: quinn::ServerConfig) -> Result<(UdpPipe, quinn::Endpoint)> {
    let (client, server) = crate::udp::pipe_pair();
    let peer = "127.0.0.1:4444".parse().unwrap();
    let socket = DatagramSocket::new(server, peer, Target::from(peer));
    let endpoint = quinn::Endpoint::new_with_abstract_socket(
        quinn::EndpointConfig::default(), Some(config), socket, Arc::new(quinn::TokioRuntime),
    )?;
    Ok((client, endpoint))
}

fn wake_writers(writers: &Mutex<Vec<Waker>>) {
    let pending = std::mem::take(&mut *writers.lock().unwrap());
    // Wakers may immediately re-enter a poller; never call them under its lock.
    for waker in pending { waker.wake(); }
}

pub struct DatagramSocket {
    tx: tokio::sync::mpsc::Sender<Packet>,
    rx: Mutex<tokio::sync::mpsc::Receiver<Packet>>,
    peer: SocketAddr,
    preserve_port: bool,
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
    pub fn new(pipe: UdpPipe, peer: SocketAddr, target: Target) -> Arc<Self> {
        Self::with_ports(pipe, peer, target, false)
    }

    /// Keep the server host pinned to the relay target while allowing QUIC's
    /// hopping wrapper to select a different port for every outgoing datagram.
    pub fn hopping(pipe: UdpPipe, peer: SocketAddr, target: Target) -> Arc<Self> {
        Self::with_ports(pipe, peer, target, true)
    }

    fn with_ports(mut pipe: UdpPipe, peer: SocketAddr, target: Target, preserve_port: bool) -> Arc<Self> {
        let (tx, mut rx) = tokio::sync::mpsc::channel::<Packet>(256);
        let writers = Arc::new(Mutex::new(Vec::<Waker>::new()));
        let wake = writers.clone();
        let (incoming, received) = tokio::sync::mpsc::channel(256);
        tokio::spawn(async move {
            let upload = async {
                while let Some(mut packet) = rx.recv().await {
                    wake_writers(&wake);
                    let port = packet.addr.port;
                    packet.addr = target.clone();
                    if preserve_port { packet.addr.port = port; }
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
            wake_writers(&wake);
        });
        Arc::new(Self {
            tx,
            rx: Mutex::new(received),
            peer,
            preserve_port,
            writers,
        })
    }
}
#[derive(Debug)]
struct Poller(Arc<DatagramSocket>);
impl quinn::UdpPoller for Poller {
    fn poll_writable(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        // Serialize state checks with the worker's final wake-up. Otherwise it
        // can close and drain before we register a waker on a full queue.
        let mut writers = self.0.writers.lock().unwrap();
        if self.0.tx.is_closed() {
            return Poll::Ready(Err(io::ErrorKind::BrokenPipe.into()));
        }
        if self.0.tx.capacity() > 0 {
            return Poll::Ready(Ok(()));
        }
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
                addr: Target::new(&self.peer.ip().to_string(), if self.preserve_port { packet.destination.port() } else { self.peer.port() }),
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
            addr: SocketAddr::new(self.peer.ip(), if self.preserve_port { packet.addr.port } else { self.peer.port() }),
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

#[cfg(test)]
mod tests {
    use super::*;
    use quinn::AsyncUdpSocket;

    #[test]
    fn waking_queue_waiters_allows_immediate_poller_reentry() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        struct Reentrant { writers: Arc<Mutex<Vec<Waker>>>, calls: AtomicUsize }
        impl std::task::Wake for Reentrant {
            fn wake(self: Arc<Self>) {
                assert!(self.writers.try_lock().is_ok(), "wake must not retain the poller's lock");
                self.calls.fetch_add(1, Ordering::SeqCst);
            }
        }
        let writers = Arc::new(Mutex::new(Vec::new()));
        let waiter = Arc::new(Reentrant { writers: writers.clone(), calls: AtomicUsize::new(0) });
        writers.lock().unwrap().push(Waker::from(waiter.clone()));
        wake_writers(&writers);
        assert_eq!(waiter.calls.load(Ordering::SeqCst), 1);
        assert!(writers.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn hopping_a_relay_changes_addressed_destination_and_normalizes_replies() {
        let (app, mut relay) = crate::udp::pipe_pair();
        let peer: SocketAddr = "127.0.0.1:443".parse().unwrap();
        let socket = DatagramSocket::hopping(app, peer, Target::new("relay-target.example", 443));
        let make: crate::udphop::MakeSocket = Box::new(move || Ok(socket.clone()));
        let hop = crate::udphop::UdpHop::new(make, peer, vec![8443, 9443], std::time::Duration::from_secs(1)).unwrap();
        let send = || hop.try_send(&quinn::udp::Transmit { destination: peer, ecn: None, contents: b"quic", segment_size: None, src_ip: None });
        send().unwrap();
        let first = relay.rx.recv().await.unwrap();
        assert_eq!(first.addr.host_str(), "relay-target.example");
        assert!([8443, 9443].contains(&first.addr.port));
        tokio::time::sleep(std::time::Duration::from_millis(1010)).await;
        send().unwrap();
        let second = relay.rx.recv().await.unwrap();
        assert_ne!(first.addr.port, second.addr.port);
        relay.tx.send(Packet { addr: Target::new("127.0.0.1", first.addr.port), data: b"old-path reply".to_vec() }).await.unwrap();
        let mut bytes = [0; 64];
        let mut buffers = [IoSliceMut::new(&mut bytes)];
        let mut meta = [quinn::udp::RecvMeta::default()];
        let count = std::future::poll_fn(|cx| hop.poll_recv(cx, &mut buffers, &mut meta)).await.unwrap();
        assert_eq!(count, 1);
        assert_eq!(meta[0].addr, peer);
        assert_eq!(&buffers[0][..meta[0].len], b"old-path reply");
    }
}
