//! SOCKS5 UDP ASSOCIATE.

use super::*;
use crate::live::{ConnMeta, LiveConn, UdpLive};
use crate::router::Decision;
use std::collections::HashSet;
use std::net::SocketAddr;
use tokio::sync::mpsc;
use tokio::time::Instant;

const MAX_FLOWS: usize = 4096;
const IDLE: Duration = Duration::from_secs(60);
/// How long a rejected destination is dropped before it is routed again: a guard that rejected
/// the first packet while its exit was unverified may allow it later.
const REJECTED_RETRY: Duration = Duration::from_secs(5);
/// The first packet after this long takes a held QUIC Initial with it, named or not; one that
/// no packet follows is dropped after `HELD_KEPT`.
const HELD_WAIT: Duration = Duration::from_millis(300);
const HELD_KEPT: Duration = Duration::from_secs(10);

/// Relays `RSV(2) FRAG ATYP addr port data` datagrams until the TCP control connection closes.
/// Each destination is routed on its first packet; all that go through one outbound share its
/// association, and replies carry their real source, so the association is full-cone.
pub(super) async fn associate(mut sock: TcpStream, router: Arc<Router>) -> Result<()> {
    let local = sock.local_addr()?;
    let socket = UdpSocket::bind((local.ip(), 0)).await?;
    let bound = socket.local_addr()?;
    let relay = Relay {
        router,
        socket: Arc::new(socket),
        control_peer: sock.peer_addr()?,
        client: None,
        in_port: local.port(),
        bound_port: bound.port(),
        table: Table::default(),
        rejected: HashMap::new(),
        held: HashMap::new(),
        replies: tokio::task::JoinSet::new(),
    };
    let mut reply = vec![5, 0, 0];
    Target::new(&bound.ip().to_string(), bound.port()).write_socks_addr(&mut reply)?;
    sock.write_all(&reply).await?;
    let mut probe = [0u8; 1];
    tokio::select! {
        result = relay.run() => result,
        _ = sock.read(&mut probe) => Ok(()),
    }
}

struct Relay {
    router: Arc<Router>,
    socket: Arc<UdpSocket>,
    control_peer: SocketAddr,
    /// Where the client sends from: the first valid packet's source.
    client: Option<SocketAddr>,
    in_port: u16,
    bound_port: u16,
    table: Table,
    /// Rejected destinations, and since when.
    rejected: HashMap<String, Instant>,
    /// QUIC Initial packets held back until their ClientHello names the server (a large
    /// ClientHello spans several Initials), so rules and the egress guard see that name
    /// for a destination given only as an IP, as on the TUN.
    held: HashMap<String, (Vec<Vec<u8>>, Instant)>,
    replies: tokio::task::JoinSet<()>,
}

/// Where a destination goes: the outbound, how it is listed, and the target it is sent as
/// (`Router::destination`).
struct Route {
    outbound: String,
    meta: ConnMeta,
    target: Target,
    decision: Decision,
}

/// An association's sending half, its receiving half when it was just opened, and when it last
/// carried traffic.
struct Pipe {
    tx: mpsc::Sender<Packet>,
    rx: Option<mpsc::Receiver<Packet>>,
    activity: Activity,
}

type Activity = Arc<Mutex<Instant>>;

fn now() -> Activity {
    Arc::new(Mutex::new(Instant::now()))
}

impl Relay {
    async fn run(mut self) -> Result<()> {
        let mut buf = vec![0u8; MAX_PACKET];
        let mut cleanup = tokio::time::interval(Duration::from_millis(250));
        loop {
            tokio::select! {
                packet = self.socket.recv_from(&mut buf) => {
                    let (n, from) = packet?;
                    self.receive(&buf[..n], from).await;
                }
                _ = cleanup.tick() => self.clean(),
            }
        }
    }

    fn clean(&mut self) {
        while self.replies.try_join_next().is_some() {}
        self.table.retire();
        self.rejected.retain(|_, at| at.elapsed() < REJECTED_RETRY);
        self.held.retain(|_, (_, at)| at.elapsed() < HELD_KEPT);
    }

    /// One datagram from `client`, sent on or dropped.
    async fn receive(&mut self, packet: &[u8], client: SocketAddr) {
        // A UDP association belongs to its TCP control client. Pin the first
        // valid UDP source port and ignore packets from other senders.
        if client.ip() != self.control_peer.ip() || self.client.is_some_and(|known| known != client) {
            return;
        }
        // Fragmented datagrams (FRAG != 0) are not supported, as in most clients.
        if packet.len() < 4 || packet[2] != 0 {
            return;
        }
        let Some((target, offset)) = parse_socks_addr(&packet[3..]) else { return };
        self.client = Some(client);
        let key = target.to_string();
        if !self.admit(&key) {
            return;
        }
        let payload = packet[3 + offset..].to_vec();
        crate::stats::add_up(payload.len());
        let Some((payloads, name)) = self.named(&key, &target, payload) else { return };
        let Some(route) = self.route(&key, &target, client, &payloads, name).await else { return };
        if !payloads.is_empty() {
            self.send(key, target, client, &route, payloads).await;
        }
    }

    /// Whether a packet for this destination is handled now: it is not one just rejected, and
    /// there is room for it. A flow closed from outside is forgotten, to be routed again.
    fn admit(&mut self, key: &str) -> bool {
        self.table.forget_closed(key);
        if self.rejected.get(key).is_some_and(|at| at.elapsed() < REJECTED_RETRY) {
            return false;
        }
        if !self.table.flows.contains_key(key) && self.table.flows.len() >= MAX_FLOWS {
            self.table.retire();
            if self.table.flows.len() >= MAX_FLOWS {
                warn!("SOCKS5 UDP association reached {MAX_FLOWS} active destinations; dropping {key}");
                return false;
            }
        }
        true
    }

    /// The packets to send now and the server name read from them, if the destination needs
    /// one. `None` while the packet is held back for the rest of its ClientHello.
    fn named(&mut self, key: &str, target: &Target, payload: Vec<u8>) -> Option<(Vec<Vec<u8>>, Option<String>)> {
        let first = !self.table.routes.contains_key(key);
        if !(first && self.sniffs(target) && (self.held.contains_key(key) || crate::mitm::quic_sni::is_initial(&payload))) {
            return Some((vec![payload], None));
        }
        if self.held.len() >= MAX_FLOWS {
            self.held.clear();
        }
        let (packets, since) = self.held.entry(key.to_string()).or_insert_with(|| (Vec::new(), Instant::now()));
        packets.push(payload);
        let hello = crate::mitm::quic_sni::inspect(packets);
        if hello.is_none() && packets.len() < 8 && packets.iter().map(Vec::len).sum::<usize>() < 65536 && since.elapsed() < HELD_WAIT {
            return None;
        }
        let packets = self.held.remove(key).map(|(packets, _)| packets).unwrap_or_default();
        Some((packets, hello.and_then(|hello| hello.server_name)))
    }

    fn sniffs(&self, target: &Target) -> bool {
        let by_port = || (target.port == 443 && !self.router.guard().is_empty()) || self.router.sniff_ports(target.port).2;
        self.router.needs_name(target) || (matches!(target.host, crate::util::Host::Ip(_)) && by_port())
    }

    /// The destination's route, decided on its first packet. `None` when it is not sent.
    async fn route(&mut self, key: &str, target: &Target, client: SocketAddr, payloads: &[Vec<u8>], name: Option<String>) -> Option<Arc<Route>> {
        if let Some(route) = self.table.routes.get(key) {
            return Some(route.clone());
        }
        let resolved = match self.router.destination(target, name.as_deref()) {
            Ok(resolved) => resolved,
            Err(e) => {
                debug!("UDP {target}: {e:#}");
                self.reject(key);
                return None;
            }
        };
        let proto = if target.port == 443 { Proto::Quic } else { Proto::Udp };
        let mut ctx = ConnInfo::new(proto, Some(client), Some(self.in_port), self.bound_port);
        ctx.sniffed_domain = name;
        ctx.stun = payloads.first().is_some_and(|data| crate::guard::is_stun_request(data));
        let decision = match self.router.route_udp_decision_with(&resolved, &ctx).await {
            Ok(Some(decision)) => decision,
            Ok(None) => {
                self.reject(key);
                return None;
            }
            Err(e) => {
                warn!("UDP {target}: {e:#}");
                return None;
            }
        };
        let meta = self.router.udp_meta(&resolved, &ctx, &decision);
        let route = Arc::new(Route { outbound: decision.outbound.clone(), meta, target: resolved, decision });
        if self.table.routes.len() > MAX_FLOWS {
            self.table.routes.clear();
        }
        self.table.routes.insert(key.to_string(), route.clone());
        Some(route)
    }

    fn reject(&mut self, key: &str) {
        if self.rejected.len() >= MAX_FLOWS {
            self.rejected.clear();
        }
        self.rejected.insert(key.to_string(), Instant::now());
    }

    async fn send(&mut self, key: String, target: Target, client: SocketAddr, route: &Route, payloads: Vec<Vec<u8>>) {
        // Sent somewhere other than the address the client gave (a fake address's name, a
        // guarded name): its replies may come from any address, so this destination has an
        // association of its own and every reply is reported as from the address it used.
        let alias = (route.target.to_string() != key).then_some(target);
        let association = AssociationKey::new(&route.outbound, &key, alias.is_some(), route.decision.guard);
        let Some(Pipe { tx, rx, activity }) = self.pipe(&key, &association, route).await else { return };
        let mut sent = 0;
        for data in payloads {
            let local = || ConnInfo::new(Proto::Udp, Some(client), Some(self.in_port), self.bound_port).is_local_client();
            if self.router.stun_datagram_would_leak(&route.outbound, &data) && local() {
                return;
            }
            sent += data.len();
            if tx.send(Packet { addr: route.target.clone(), data }).await.is_err() {
                return;
            }
            *activity.lock() = Instant::now();
        }
        self.table.record(&key, &association, &route.meta, sent);
        let Some(rx) = rx else { return };
        while self.replies.try_join_next().is_some() {}
        // A reply receiver owns the pipe's receiving half. Retire it with
        // this control connection so blocked protocol sends can cancel too.
        let reply = self.replies.spawn(deliver(rx, self.socket.clone(), client, alias, self.table.markers.clone(), activity.clone()));
        self.table.associations.insert(association, Association { tx, reply, activity });
    }

    /// The association to send through, opened if there is none.
    async fn pipe(&mut self, key: &str, association: &AssociationKey, route: &Route) -> Option<Pipe> {
        if !has_capacity(&self.table.associations, association) {
            self.table.retire();
            if !has_capacity(&self.table.associations, association) {
                warn!("SOCKS5 UDP association reached {MAX_FLOWS} transports; dropping {key}");
                return None;
            }
        }
        if let Some(open) = self.table.associations.get(association).filter(|open| !open.tx.is_closed()) {
            return Some(Pipe { tx: open.tx.clone(), rx: None, activity: open.activity.clone() });
        }
        match self.router.open_udp_decided(&route.decision, &route.target).await {
            Ok(UdpPipe { tx, rx }) => Some(Pipe { tx, rx: Some(rx), activity: now() }),
            Err(e) => {
                warn!("UDP {key} via {}: {e:#}", route.outbound);
                None
            }
        }
    }
}

/// Passes an association's replies back to the client, as from `alias` when it has one.
async fn deliver(
    mut replies: mpsc::Receiver<Packet>,
    socket: Arc<UdpSocket>,
    client: SocketAddr,
    alias: Option<Target>,
    markers: Arc<Markers>,
    activity: Activity,
) {
    while let Some(packet) = replies.recv().await {
        let from = alias.clone().unwrap_or(packet.addr);
        debug!("SOCKS5 UDP reply {} bytes from {from} to {client}", packet.data.len());
        let marker = markers.lock().get(&from.to_string()).cloned();
        if marker.as_ref().is_some_and(|flow| flow.live.is_closed()) {
            continue;
        }
        crate::stats::add_down(packet.data.len());
        if let Some(flow) = &marker {
            flow.live.add(0, packet.data.len());
        }
        let mut out = vec![0u8, 0, 0];
        if from.write_socks_addr(&mut out).is_err() {
            continue;
        }
        out.extend_from_slice(&packet.data);
        match socket.send_to(&out, client).await {
            Ok(sent) if sent == out.len() => {
                let now = Instant::now();
                *activity.lock() = now;
                if let Some(flow) = &marker {
                    *flow.activity.lock() = now;
                }
                debug!("SOCKS5 UDP delivered {sent} bytes from {from} to {client}");
            }
            Ok(sent) => debug!("SOCKS5 UDP short reply from {from} to {client}: {sent} of {} bytes", out.len()),
            Err(error) => debug!("SOCKS5 UDP reply from {from} to {client} failed: {error}"),
        }
    }
}

/// Which destinations share an association: all of one outbound, except that a guarded or
/// aliased destination has one of its own.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct AssociationKey {
    outbound: String,
    guard: Option<usize>,
    target: Option<String>,
}

impl AssociationKey {
    fn new(outbound: &str, target: &str, alias: bool, guard: Option<usize>) -> Self {
        Self { outbound: outbound.into(), guard, target: (alias || guard.is_some()).then(|| target.into()) }
    }
}

struct Association {
    tx: mpsc::Sender<Packet>,
    reply: tokio::task::AbortHandle,
    activity: Activity,
}

impl Drop for Association {
    fn drop(&mut self) {
        self.reply.abort();
    }
}

fn has_capacity<T>(associations: &HashMap<AssociationKey, T>, key: &AssociationKey) -> bool {
    associations.contains_key(key) || associations.len() < MAX_FLOWS
}

/// What an association's reply task knows of one destination: its listed
/// connection, and when it last carried traffic in either direction.
#[derive(Clone)]
struct Marker {
    live: Arc<LiveConn>,
    activity: Activity,
}

type Markers = Mutex<HashMap<String, Marker>>;

/// One destination in use, listed as a connection.
struct Flow {
    live: UdpLive,
    association: AssociationKey,
    /// Shared with the reply task, which records delivered replies: a flow that
    /// only receives stays listed, so the guard audit and the API can close it.
    activity: Activity,
}

impl Flow {
    fn new(live: UdpLive, association: AssociationKey) -> Self {
        Self { live, association, activity: now() }
    }

    fn marker(&self) -> Marker {
        Marker { live: self.live.0.clone(), activity: self.activity.clone() }
    }

    fn active(&self) -> bool {
        !self.live.is_closed() && self.activity.lock().elapsed() < IDLE
    }
}

/// What is open, by destination as the client gave it; associations by what shares them.
#[derive(Default)]
struct Table {
    routes: HashMap<String, Arc<Route>>,
    flows: HashMap<String, Flow>,
    associations: HashMap<AssociationKey, Association>,
    markers: Arc<Markers>,
}

impl Table {
    /// Counts `sent` bytes for a destination, listing it if it is new.
    fn record(&mut self, key: &str, association: &AssociationKey, meta: &ConnMeta, sent: usize) {
        let markers = &self.markers;
        let flow = self.flows.entry(key.to_string()).or_insert_with(|| {
            let flow = Flow::new(UdpLive::new(meta.clone()), association.clone());
            markers.lock().insert(key.to_string(), flow.marker());
            flow
        });
        flow.live.add(sent, 0);
        flow.association = association.clone();
        *flow.activity.lock() = Instant::now();
    }

    /// Drops a flow that was closed from outside, with its association if no other active flow
    /// uses it. Its closed marker stays until a new flow replaces it.
    fn forget_closed(&mut self, key: &str) {
        if !self.flows.get(key).is_some_and(|flow| flow.live.is_closed()) {
            return;
        }
        if let Some(flow) = self.flows.remove(key) {
            if !self.flows.values().any(|other| other.association == flow.association && other.active()) {
                self.associations.remove(&flow.association);
            }
        }
        self.routes.remove(key);
    }

    /// Drops idle and closed flows, and the associations nothing uses any more.
    fn retire(&mut self) {
        let mut explicitly_closed = HashSet::new();
        let ended: Vec<_> = self.flows.iter().filter(|(_, flow)| !flow.active()).map(|(key, _)| key.clone()).collect();
        for key in ended {
            self.routes.remove(&key);
            // Guard-closed destinations keep their marker until routed afresh.
            if let Some(flow) = self.flows.remove(&key) {
                if flow.live.is_closed() {
                    explicitly_closed.insert(flow.association);
                } else {
                    self.markers.lock().remove(&key);
                }
            }
        }
        let used: HashSet<_> = self.flows.values().map(|flow| &flow.association).collect();
        self.associations
            .retain(|key, open| !open.tx.is_closed() && (used.contains(key) || (!explicitly_closed.contains(key) && open.activity.lock().elapsed() < IDLE)));
        let mut markers = self.markers.lock();
        if markers.len() > 2 * MAX_FLOWS {
            markers.retain(|_, flow| !flow.live.is_closed());
        }
    }
}

#[cfg(test)]
mod tests;
