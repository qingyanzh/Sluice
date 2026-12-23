//! Live TCP connections and UDP flows, and the event bus behind the control API's
//! `/v1/connections/active` and `/v1/events`.
//!
//! Each proxied TCP stream is wrapped by [`crate::stats::counted_live`], which registers
//! a [`LiveConn`] here and removes it on drop. Closing one through the API marks it and
//! wakes its pending I/O, which then fails with `ConnectionAborted`.

use parking_lot::Mutex;
use std::collections::BTreeMap;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::task::Waker;
use std::time::{SystemTime, UNIX_EPOCH};

use tokio::sync::broadcast;

use crate::stats::{AppClient, Bucket};

pub fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)
}

/// What is known about a connection when it opens.
#[derive(Clone, Debug, Default)]
pub struct ConnMeta {
    pub network: &'static str,
    pub target: String,
    pub src: Option<String>,
    pub rule: String,
    pub policy: String,
    /// Policy groups followed from the rule's policy down to the node, node last.
    pub chain: Vec<String>,
    pub outbound: String,
    pub process: Option<String>,
    pub client: crate::conns::Client,
    pub traffic: Arc<crate::conns::Traffic>,
    /// The egress guard that carried it, by name (names survive a profile reload).
    pub guard: Option<String>,
    /// The name read from the connection itself (TLS or QUIC server name, HTTP `Host`).
    pub name: Option<String>,
    /// How to find the client's process (UDP or TCP, its address, the port it connected to)
    /// when the lookup at routing time found none: tried again while the connection is open.
    pub lookup: Option<(bool, std::net::SocketAddr, u16)>,
}

pub struct LiveConn {
    pub id: u64,
    pub start_ms: u64,
    pub meta: ConnMeta,
    pub up: Arc<AtomicU64>,
    pub down: Arc<AtomicU64>,
    /// Totals at the last tick, for the rates (kept on `meta.traffic`, shared with the
    /// recent-requests record).
    pub(crate) seen: Mutex<(u64, u64)>,
    pub(crate) buckets: [Arc<Bucket>; 2],
    /// The app's counter (`stats::Kind::App`), taken once the client's process is known: at
    /// the first bytes, or when a late lookup finds it, or at the end (then under no name).
    app_bucket: OnceLock<Arc<Bucket>>,
    closed: AtomicBool,
    wakers: Mutex<Vec<Waker>>,
    /// The client's process, found after the connection opened (`identify_open`).
    pub late_owner: OnceLock<crate::process::Owner>,
    /// Rounds of `identify_open` it has been through without a name.
    unidentified_rounds: AtomicU32,
    /// Tests only: the test thread that listed it (see [`active`]).
    #[cfg(test)]
    test_thread: std::thread::ThreadId,
}

impl LiveConn {
    /// The client's process name: known at routing time, or found since.
    pub fn process(&self) -> Option<&str> {
        self.meta.process.as_deref().or_else(|| self.late_owner.get().map(|o| o.name.as_str()))
    }

    pub fn pid(&self) -> Option<i32> {
        self.meta.client.pid.or_else(|| self.late_owner.get().map(|o| o.pid).filter(|pid| *pid > 0))
    }

    pub fn path(&self) -> Option<&str> {
        self.meta.client.path.as_deref().or_else(|| self.late_owner.get().and_then(|o| o.path.as_deref()))
    }

    /// The client's address where it is not this Mac's loopback. The app leaves out this Mac's
    /// other addresses, as it does for the requests.
    fn device(&self) -> Option<String> {
        let ip = self.meta.src.as_deref()?.parse::<std::net::SocketAddr>().ok()?.ip().to_canonical();
        (!ip.is_loopback()).then(|| ip.to_string())
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::SeqCst)
    }

    /// Remembers who to wake if the connection is closed while I/O is pending.
    pub(crate) fn park(&self, w: &Waker) {
        let mut ws = self.wakers.lock();
        if !ws.iter().any(|x| x.will_wake(w)) {
            if ws.len() >= 4 {
                ws.remove(0);
            }
            ws.push(w.clone());
        }
    }

    pub(crate) fn add(&self, up: usize, down: usize) {
        if up > 0 {
            self.up.fetch_add(up as u64, Ordering::Relaxed);
            self.buckets.iter().for_each(|b| b.add(up, 0));
        }
        if down > 0 {
            self.down.fetch_add(down as u64, Ordering::Relaxed);
            self.buckets.iter().for_each(|b| b.add(0, down));
        }
        self.add_to_app(up, down, false);
    }

    /// Adds to the app's counter. Until the client's process is known (a late lookup still
    /// pending) nothing is added; the first time it is, the connection's bytes so far go in at
    /// once. `last`: the connection is ending, so an unknown process is counted under no name.
    fn add_to_app(&self, up: usize, down: usize, last: bool) {
        if let Some(bucket) = self.app_bucket.get() {
            bucket.add(up, down);
            return;
        }
        if !last && self.meta.lookup.is_some() && self.late_owner.get().is_none() {
            return;
        }
        let device = self.device();
        let client = match self.process() {
            Some(name) => AppClient::App(name),
            None if self.meta.client.internal => AppClient::Internal,
            None if self.meta.client.hidden_owner => AppClient::Hidden,
            None => device.as_deref().map_or(AppClient::Unknown, AppClient::Device),
        };
        let bucket = crate::stats::bucket(crate::stats::Kind::App, &crate::stats::app_key(&client, &self.meta.outbound, &self.meta.policy));
        match self.app_bucket.set(bucket.clone()) {
            Ok(()) => {
                let (total_up, total_down) = (self.up.load(Ordering::Relaxed), self.down.load(Ordering::Relaxed));
                bucket.up.fetch_add(total_up, Ordering::Relaxed);
                bucket.down.fetch_add(total_down, Ordering::Relaxed);
            }
            Err(_) => {
                if let Some(won) = self.app_bucket.get() {
                    won.add(up, down)
                }
            }
        }
    }

    pub(crate) fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
        for w in self.wakers.lock().drain(..) {
            w.wake();
        }
    }
}

static NEXT_ID: AtomicU64 = AtomicU64::new(1);
static ACTIVE: Mutex<BTreeMap<u64, Arc<LiveConn>>> = Mutex::new(BTreeMap::new());

pub fn register(meta: ConnMeta) -> Arc<LiveConn> {
    let buckets = [crate::stats::bucket(crate::stats::Kind::Policy, &meta.policy), crate::stats::bucket(crate::stats::Kind::Node, &meta.outbound)];
    let c = Arc::new(LiveConn {
        id: NEXT_ID.fetch_add(1, Ordering::Relaxed),
        start_ms: now_ms(),
        up: meta.traffic.up.clone(),
        down: meta.traffic.down.clone(),
        meta,
        seen: Mutex::new((0, 0)),
        buckets,
        app_bucket: OnceLock::new(),
        closed: AtomicBool::new(false),
        wakers: Mutex::new(Vec::new()),
        late_owner: OnceLock::new(),
        unidentified_rounds: AtomicU32::new(0),
        #[cfg(test)]
        test_thread: std::thread::current().id(),
    });
    if c.meta.lookup.is_some() {
        spawn_identifier();
    }
    {
        let mut active = ACTIVE.lock();
        active.insert(c.id, c.clone());
        // Publish before another thread can observe and unregister this connection.
        publish("conn_open", &conn_json(&c));
    }
    c
}

/// Owns one routed UDP flow until its inbound stops or the API closes it.
pub struct UdpLive(pub Arc<LiveConn>);

impl UdpLive {
    pub fn new(meta: ConnMeta) -> Self {
        crate::stats::udp_open();
        Self(register(meta))
    }

    pub fn add(&self, up: usize, down: usize) {
        self.0.add(up, down);
    }
    pub fn is_closed(&self) -> bool {
        self.0.is_closed()
    }
}

impl Drop for UdpLive {
    fn drop(&mut self) {
        unregister(self.0.id);
        crate::stats::udp_close();
    }
}

/// Local ports of flows Sluice answers itself without a connection record (DNS it hijacks),
/// so the whole-Mac sweep counts them as carried.
static HELD: Mutex<Vec<(bool, u16)>> = Mutex::new(Vec::new());

/// Holds a flow's local port as carried until the returned value is dropped.
pub struct HeldPort((bool, u16));

pub fn hold_port(udp: bool, port: u16) -> HeldPort {
    HELD.lock().push((udp, port));
    HeldPort((udp, port))
}

impl Drop for HeldPort {
    fn drop(&mut self) {
        let mut held = HELD.lock();
        if let Some(i) = held.iter().position(|p| *p == self.0) {
            held.swap_remove(i);
        }
    }
}

pub fn held_ports() -> Vec<(bool, u16)> {
    HELD.lock().clone()
}

/// Whether a flow's `network` (`Proto::name`: TCP, HTTP, HTTPS, UDP, QUIC) runs over UDP.
fn is_udp(network: &str) -> bool {
    network.eq_ignore_ascii_case("udp") || network.eq_ignore_ascii_case("quic")
}

/// The local ports (TCP or UDP) of every flow Sluice carries right now.
pub fn carried_ports() -> std::collections::HashSet<(bool, u16)> {
    active()
        .iter()
        .filter_map(|c| Some((is_udp(c.meta.network), c.meta.src.as_deref()?.parse::<std::net::SocketAddr>().ok()?.port())))
        .chain(held_ports())
        .collect()
}

pub fn unregister(id: u64) {
    if let Some(c) = ACTIVE.lock().remove(&id) {
        c.add_to_app(0, 0, true);
        c.meta.traffic.end();
        publish("conn_close", &conn_json(&c));
    }
}

/// Open connections, oldest first.
///
/// The table is one for the whole process, and everything that closes connections in bulk
/// (`close_all`, a guard rerouting, a network change) scans it. In tests every `#[tokio::test]`
/// runs on its own thread at the same time as the others, so each test sees only the
/// connections listed from its own thread; otherwise one test's reroute closed another test's
/// connection (`inheriting_global_mode_does_not_close_guarded_connections` failed at random).
pub fn active() -> Vec<Arc<LiveConn>> {
    let all = ACTIVE.lock();
    #[cfg(test)]
    {
        let me = std::thread::current().id();
        all.values().filter(|c| c.test_thread == me).cloned().collect()
    }
    #[cfg(not(test))]
    {
        all.values().cloned().collect()
    }
}

/// Closes one connection; false if no such id is open.
pub fn close(id: u64) -> bool {
    let c = ACTIVE.lock().get(&id).cloned();
    c.inspect(|c| c.close()).is_some()
}

/// Closes every open connection and returns how many there were.
pub fn close_all() -> usize {
    let all = active();
    all.iter().for_each(|c| c.close());
    all.len()
}

/// Open connections whose client was not identified at routing time, looked up again.
/// The first lookup can miss (the socket was mid-scan, or the client was busy opening a
/// burst); a connection that stays open should not stay "未识别应用" for its whole life.
/// Fills the live entry and its recent record. Blocking: run off the async runtime.
///
/// One walk over the Mac's processes answers a whole round, and a connection is looked up in
/// rounds 1, 2, 4 … 64 only (two minutes): one whose client is gone is never found. Each was
/// walked for on its own, every round for as long as it stayed open, and with 7,000 of them
/// netops, which does the walking, used a whole CPU core for hours.
pub fn identify_open() -> usize {
    let mut found = 0;
    let unnamed: Vec<_> = active()
        .into_iter()
        .filter(|c| c.late_owner.get().is_none() && c.meta.process.is_none() && !c.is_closed())
        .filter_map(|c| c.meta.lookup.map(|socket| (c, socket)))
        .filter(|(c, _)| {
            let round = c.unidentified_rounds.fetch_add(1, Ordering::Relaxed).saturating_add(1);
            round.is_power_of_two() && round <= 64
        })
        .collect();
    let sockets: Vec<_> = unnamed.iter().map(|(_, socket)| *socket).collect();
    for ((conn, _), owner) in unnamed.into_iter().zip(crate::process::lookup_owners(&sockets)) {
        let Some(owner) = owner else { continue };
        crate::conns::identify(&conn.meta.traffic, &owner);
        if conn.late_owner.set(owner).is_ok() {
            found += 1;
        }
    }
    found
}

/// Starts `identify_open` every two seconds, once per process.
pub fn spawn_identifier() {
    static STARTED: std::sync::Once = std::sync::Once::new();
    STARTED.call_once(|| {
        let _ = std::thread::Builder::new().name("sluice-identify".into()).spawn(|| loop {
            std::thread::sleep(std::time::Duration::from_secs(2));
            if identify_open() > 0 {
                publish("connections", "{\"identified\":true}");
            }
        });
    });
}

pub fn json_str(s: &str) -> String {
    serde_json::Value::String(s.to_string()).to_string()
}

fn json_opt(s: Option<&str>) -> String {
    s.map_or("null".to_string(), json_str)
}

pub fn conn_json(c: &LiveConn) -> String {
    let m = &c.meta;
    let chain: Vec<String> = m.chain.iter().map(|s| json_str(s)).collect();
    format!(
        "{{\"id\":{},\"start_ms\":{},\"network\":\"{}\",\"target\":{},\"src\":{},\"rule\":{},\"policy\":{},\"chain\":[{}],\"outbound\":{},\"process\":{},\"pid\":{},\"process_path\":{},\"internal\":{},\"hidden_owner\":{},\"peak_up\":{},\"peak_down\":{},\"up\":{},\"down\":{},\"rate_up\":{},\"rate_down\":{}}}",
        c.id,
        c.start_ms,
        m.network,
        json_str(&m.target),
        json_opt(m.src.as_deref()),
        json_str(&m.rule),
        json_str(&m.policy),
        chain.join(","),
        json_str(&m.outbound),
        json_opt(c.process()),
        c.pid().map_or("null".to_string(), |p| p.to_string()),
        json_opt(c.path()),
        m.client.internal,
        m.client.hidden_owner && c.late_owner.get().is_none(),
        m.traffic.peak_up.load(Ordering::Relaxed),
        m.traffic.peak_down.load(Ordering::Relaxed),
        c.up.load(Ordering::Relaxed),
        c.down.load(Ordering::Relaxed),
        m.traffic.rate_up.load(Ordering::Relaxed),
        m.traffic.rate_down.load(Ordering::Relaxed),
    )
}

/// One event for `/v1/events`: its name and a JSON payload.
#[derive(Clone, Debug)]
pub struct Event {
    pub kind: &'static str,
    pub data: String,
}

fn bus() -> &'static broadcast::Sender<Event> {
    static BUS: OnceLock<broadcast::Sender<Event>> = OnceLock::new();
    BUS.get_or_init(|| broadcast::channel(1024).0)
}

pub fn publish(kind: &'static str, data: &str) {
    // No subscribers is the common case; the send error just means that.
    let _ = bus().send(Event { kind, data: data.to_string() });
}

/// Tells event listeners that what `/v1/policies`, `/v1/mode` or `/v1/global` returns changed
/// (a selection, an automatic pick, a latency, the mode or the global exit), so the app reads
/// them only then instead of polling. Changes within 250 ms send one `policies` event.
pub fn policies_changed() {
    static PENDING: AtomicBool = AtomicBool::new(false);
    /// Sends the event when the wait ends or its task is dropped (its runtime shut down), so
    /// a change is never left waiting with `PENDING` stuck on.
    struct Send;
    impl Drop for Send {
        fn drop(&mut self) {
            PENDING.store(false, Ordering::Release);
            publish("policies", "{}");
        }
    }
    if PENDING.swap(true, Ordering::AcqRel) {
        return;
    }
    let send = Send;
    let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
    runtime.spawn(async move {
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;
        drop(send);
    });
}

pub fn subscribe() -> broadcast::Receiver<Event> {
    bus().subscribe()
}

/// Forwards to the real logger and also publishes each record as a `log` event.
pub struct EventLogger<L>(pub L);

impl<L: log::Log> log::Log for EventLogger<L> {
    fn enabled(&self, m: &log::Metadata) -> bool {
        self.0.enabled(m)
    }

    fn log(&self, r: &log::Record) {
        if !self.0.enabled(r.metadata()) {
            return;
        }
        self.0.log(r);
        if bus().receiver_count() > 0 {
            let data = format!("{{\"time_ms\":{},\"level\":\"{}\",\"message\":{}}}", now_ms(), r.level(), json_str(&r.args().to_string()));
            publish("log", &data);
        }
    }

    fn flush(&self) {
        self.0.flush()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn meta(target: &str) -> ConnMeta {
        ConnMeta { network: "tcp", target: target.into(), policy: "P".into(), outbound: "N".into(), ..Default::default() }
    }

    fn next_conn_event(rx: &mut broadcast::Receiver<Event>, id: u64) -> Event {
        loop {
            let event = rx.try_recv().expect("expected a connection event");
            if matches!(event.kind, "conn_open" | "conn_close") {
                let data: serde_json::Value = serde_json::from_str(&event.data).unwrap();
                if data["id"].as_u64() == Some(id) {
                    return event;
                }
            }
        }
    }

    #[test]
    fn carried_flows_are_told_apart_by_transport() {
        for (network, udp) in [("TCP", false), ("HTTP", false), ("HTTPS", false), ("UDP", true), ("QUIC", true)] {
            assert_eq!(super::is_udp(network), udp, "{network}");
        }
    }

    /// Clients that are gone are never found: a whole round of them costs one walk over the Mac's
    /// processes, and they are given up after a while.
    #[test]
    fn unnamed_connections_share_one_scan_and_are_given_up() {
        let open: Vec<_> = (0..60)
            .map(|i| register(ConnMeta { lookup: Some((false, std::net::SocketAddr::from(([127, 0, 0, 1], 20_000 + i)), 1)), ..meta("gone.example:443") }))
            .collect();
        let scans = || crate::process::SCANS.with(|n| n.get());
        let before = scans();
        assert_eq!(identify_open(), 0);
        assert_eq!(scans() - before, 1, "one walk for sixty connections");
        for _ in 0..500 {
            identify_open();
        }
        assert_eq!(scans() - before, 7, "rounds 1, 2, 4 … 64, then no more");
        open.iter().for_each(|c| unregister(c.id));
        // One that opens now is still looked for, and found (only macOS reads processes).
        #[cfg(target_os = "macos")]
        {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let client = std::net::TcpStream::connect(listener.local_addr().unwrap()).unwrap();
            let port = listener.local_addr().unwrap().port();
            let found = register(ConnMeta { lookup: Some((false, client.local_addr().unwrap(), port)), ..meta("here.example:443") });
            assert_eq!(identify_open(), 1);
            assert_eq!(found.pid(), Some(std::process::id() as i32));
            unregister(found.id);
        }
    }

    #[test]
    fn close_wakes_parked_waker() {
        use std::sync::atomic::AtomicUsize;
        use std::task::Wake;
        struct Count(AtomicUsize);
        impl Wake for Count {
            fn wake(self: Arc<Self>) {
                self.0.fetch_add(1, Ordering::SeqCst);
            }
        }
        let n = Arc::new(Count(AtomicUsize::new(0)));
        let w = Waker::from(n.clone());
        let c = register(meta("wake-test.example:443"));
        c.park(&w);
        assert!(close(c.id));
        assert_eq!(n.0.load(Ordering::SeqCst), 1);
        unregister(c.id);
    }

    #[test]
    fn an_owner_found_later_fills_the_live_entry_and_its_record() {
        let traffic = std::sync::Arc::new(crate::conns::Traffic::default());
        let id = crate::conns::record(crate::conns::ConnRecord {
            id: 0,
            time_ms: 0,
            network: "TCP",
            target: "late.example:443".into(),
            src: Some("127.0.0.1:61234".into()),
            rule: "FINAL".into(),
            policy: "P".into(),
            outbound: "N".into(),
            process: None,
            url: None,
            mitm: false,
            traffic: traffic.clone(),
            client: crate::conns::Client { hidden_owner: true, ..Default::default() },
            remote: Default::default(),
            timing: Default::default(),
            notes: vec![],
        });
        let conn = register(ConnMeta {
            network: "tcp",
            target: "late.example:443".into(),
            traffic: traffic.clone(),
            lookup: Some((false, "127.0.0.1:61234".parse().unwrap(), 6152)),
            ..Default::default()
        });
        assert_eq!(conn.process(), None);
        let owner = crate::process::Owner {
            pid: 4242,
            name: "Google Chrome Helper".into(),
            path: Some("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome".into()),
        };
        crate::conns::identify(&traffic, &owner);
        conn.late_owner.set(owner.clone()).unwrap();
        assert_eq!(conn.process(), Some("Google Chrome Helper"));
        assert_eq!(conn.pid(), Some(4242));
        let json: serde_json::Value = serde_json::from_str(&conn_json(&conn)).unwrap();
        assert_eq!(json["process"], "Google Chrome Helper");
        assert_eq!(json["hidden_owner"], false);
        let record = crate::conns::recent().into_iter().find(|r| r.id == id).unwrap();
        assert_eq!(record.process.as_deref(), Some("Google Chrome Helper"));
        assert_eq!(record.client.pid, Some(4242));
        assert!(!record.client.hidden_owner);
        // A record that already has its owner keeps it.
        crate::conns::identify(&traffic, &crate::process::Owner { pid: 1, name: "other".into(), path: None });
        assert_eq!(crate::conns::recent().into_iter().find(|r| r.id == id).unwrap().process.as_deref(), Some("Google Chrome Helper"));
        unregister(conn.id);
    }

    fn app_bytes(process: &str, outbound: &str, policy: &str) -> Option<(u64, u64)> {
        crate::stats::app_totals().into_iter().find(|(p, o, pol, _, _)| p == process && o == outbound && pol == policy).map(|(_, _, _, u, d)| (u, d))
    }

    #[test]
    fn bytes_count_per_app_exit_and_policy() {
        let conn = register(ConnMeta {
            network: "tcp",
            target: "app-total.example:443".into(),
            policy: "AppTotalP".into(),
            outbound: "AppTotalN".into(),
            process: Some("AppTotalChrome".into()),
            ..Default::default()
        });
        conn.add(10, 100);
        conn.add(5, 0);
        assert_eq!(app_bytes("AppTotalChrome", "AppTotalN", "AppTotalP"), Some((15, 100)));
        unregister(conn.id);
        assert_eq!(app_bytes("AppTotalChrome", "AppTotalN", "AppTotalP"), Some((15, 100)), "ending adds nothing twice");
    }

    #[test]
    fn an_app_found_later_gets_the_bytes_moved_before() {
        let conn = register(ConnMeta {
            network: "udp",
            target: "app-late.example:443".into(),
            policy: "AppLateP".into(),
            outbound: "AppLateN".into(),
            lookup: Some((true, "127.0.0.1:61299".parse().unwrap(), 6152)),
            ..Default::default()
        });
        conn.add(7, 70);
        assert_eq!(app_bytes("AppLateApp", "AppLateN", "AppLateP"), None, "not counted while the lookup is pending");
        conn.late_owner.set(crate::process::Owner { pid: 4243, name: "AppLateApp".into(), path: None }).unwrap();
        conn.add(3, 30);
        assert_eq!(app_bytes("AppLateApp", "AppLateN", "AppLateP"), Some((10, 100)), "the bytes before the owner was found count too");
        unregister(conn.id);
    }

    /// Bytes go to the client the request is listed under: Sluice itself, another user's process
    /// or another device, not all of them to an unknown app.
    #[test]
    fn bytes_without_a_process_go_to_the_client_the_request_names() {
        use crate::conns::Client;
        for (name, src, client, expected) in [
            ("Own", None, Client { internal: true, ..Default::default() }, AppClient::Internal),
            ("Hid", Some("127.0.0.1:5000"), Client { hidden_owner: true, ..Default::default() }, AppClient::Hidden),
            ("Dev", Some("[::ffff:192.0.2.7]:5000"), Client::default(), AppClient::Device("192.0.2.7")),
            ("Non", Some("127.0.0.1:5000"), Client::default(), AppClient::Unknown),
        ] {
            let outbound = format!("AppClient{name}");
            let conn = register(ConnMeta { network: "tcp", outbound: outbound.clone(), src: src.map(Into::into), client, ..Default::default() });
            conn.add(154, 179);
            unregister(conn.id);
            let found: Vec<_> = crate::stats::app_totals().into_iter().filter(|(_, o, ..)| *o == outbound).collect();
            assert_eq!(found.len(), 1, "{name}");
            assert_eq!((AppClient::read(&found[0].0), found[0].3, found[0].4), (expected, 154, 179));
        }
    }

    #[test]
    fn an_app_never_found_is_counted_without_a_name_at_the_end() {
        let conn = register(ConnMeta {
            network: "udp",
            target: "app-none.example:443".into(),
            policy: "AppNoneP".into(),
            outbound: "AppNoneN".into(),
            lookup: Some((true, "127.0.0.1:61298".parse().unwrap(), 6152)),
            ..Default::default()
        });
        conn.add(4, 40);
        unregister(conn.id);
        assert_eq!(app_bytes("", "AppNoneN", "AppNoneP"), Some((4, 40)));
    }

    /// Tests run at once on their own threads and share the table: what closes connections
    /// in bulk in one test must not reach another test's (a reroute in one test closed another
    /// test's guarded connection at random).
    #[test]
    fn each_test_sees_and_closes_only_its_own_connections() {
        let elsewhere = std::thread::spawn(|| register(meta("other-test.example:443"))).join().unwrap();
        let mine = register(meta("this-test.example:443"));
        let seen: Vec<u64> = active().iter().map(|c| c.id).collect();
        assert!(seen.contains(&mine.id) && !seen.contains(&elsewhere.id));
        close_all();
        assert!(mine.is_closed() && !elsewhere.is_closed());
        unregister(mine.id);
        unregister(elsewhere.id);
    }

    #[test]
    fn register_close_unregister() {
        let mut rx = subscribe();
        // The bus is process-wide: unrelated tests and streams publish here too.
        let other = register(meta("live-test.example:443"));
        unregister(other.id);
        let c = register(meta("live-test.example:443"));
        assert!(active().iter().any(|x| x.id == c.id));
        assert_eq!(next_conn_event(&mut rx, c.id).kind, "conn_open");
        c.add(10, 20);
        let j: serde_json::Value = serde_json::from_str(&conn_json(&c)).unwrap();
        assert_eq!((j["up"].as_u64(), j["down"].as_u64()), (Some(10), Some(20)));
        assert_eq!(j["target"], "live-test.example:443");
        assert!(close(c.id) && c.is_closed());
        assert!(!close(u64::MAX));
        let other = register(meta("live-test.example:443"));
        unregister(other.id);
        unregister(c.id);
        assert!(!active().iter().any(|x| x.id == c.id));
        assert_eq!(next_conn_event(&mut rx, c.id).kind, "conn_close");
    }
}
