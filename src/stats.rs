//! Process-wide traffic counters. They survive config reloads. Totals are also kept per
//! policy, per node and per app (process, exit and policy), and a 1s sampler keeps the last ten
//! minutes of rates and, coarser, the whole run (`run_history`).

use parking_lot::Mutex;
use std::collections::{BTreeMap, VecDeque};
use std::io;
use std::pin::Pin;
use std::sync::atomic::{AtomicI64, AtomicU64, Ordering};
use std::sync::Arc;
use std::task::{Context, Poll};

use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

use crate::util::BoxStream;

pub mod node_tests;
pub(crate) mod quality;
pub mod run_history;

static UP: AtomicU64 = AtomicU64::new(0);
static DOWN: AtomicU64 = AtomicU64::new(0);
static ACTIVE: AtomicI64 = AtomicI64::new(0);

pub fn udp_open() {
    ACTIVE.fetch_add(1, Ordering::Relaxed);
}
pub fn udp_close() {
    ACTIVE.fetch_sub(1, Ordering::Relaxed);
}

pub fn add_up(n: usize) {
    UP.fetch_add(n as u64, Ordering::Relaxed);
}

pub fn add_down(n: usize) {
    DOWN.fetch_add(n as u64, Ordering::Relaxed);
}

/// (bytes sent upstream, bytes received, connections open now).
pub fn snapshot() -> (u64, u64, i64) {
    (UP.load(Ordering::Relaxed), DOWN.load(Ordering::Relaxed), ACTIVE.load(Ordering::Relaxed).max(0))
}

/// Cumulative bytes for one policy or node.
#[derive(Default)]
pub struct Bucket {
    pub up: AtomicU64,
    pub down: AtomicU64,
}

impl Bucket {
    pub fn add(&self, up: usize, down: usize) {
        self.up.fetch_add(up as u64, Ordering::Relaxed);
        self.down.fetch_add(down as u64, Ordering::Relaxed);
    }
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
pub enum Kind {
    Policy,
    Node,
    /// One client process through one exit by one policy: the key is [`app_key`].
    App,
}

/// Whose bytes they are, told apart as the records of requests tell their clients: counted
/// together under no name, Sluice's own requests were listed with no bytes.
#[derive(Debug, PartialEq)]
pub enum AppClient<'a> {
    App(&'a str),
    /// Sluice's own request.
    Internal,
    /// Another user's process on this Mac, which this core may not see.
    Hidden,
    /// Another device, by its address.
    Device(&'a str),
    Unknown,
}
impl<'a> AppClient<'a> {
    /// Its part of the key: the process name, or a mark no name contains.
    fn write(&self) -> String {
        match self {
            Self::App(name) => name.to_string(),
            Self::Internal => "\u{1E}internal".into(),
            Self::Hidden => "\u{1E}hidden".into(),
            Self::Device(ip) => format!("\u{1E}device:{ip}"),
            Self::Unknown => String::new(),
        }
    }
    pub fn read(written: &'a str) -> Self {
        match written.strip_prefix('\u{1E}') {
            Some("internal") => Self::Internal,
            Some("hidden") => Self::Hidden,
            Some(rest) => rest.strip_prefix("device:").map_or(Self::Unknown, Self::Device),
            None if written.is_empty() => Self::Unknown,
            None => Self::App(written),
        }
    }
}

/// The [`Kind::App`] key: the client, the node it left through and the policy that chose it,
/// joined by a unit separator (no name contains one).
pub fn app_key(client: &AppClient, outbound: &str, policy: &str) -> String {
    format!("{}\u{1F}{outbound}\u{1F}{policy}", client.write())
}

/// (client as [`AppClient::read`] reads it, node, policy, up, down) for every app seen so far,
/// since the core started.
pub fn app_totals() -> Vec<(String, String, String, u64, u64)> {
    totals(Kind::App)
        .into_iter()
        .filter_map(|(key, up, down)| {
            let mut parts = key.splitn(3, '\u{1F}');
            Some((parts.next()?.to_string(), parts.next()?.to_string(), parts.next()?.to_string(), up, down))
        })
        .collect()
}

type Buckets = BTreeMap<(Kind, String), Arc<Bucket>>;
static BUCKETS: Mutex<Buckets> = Mutex::new(BTreeMap::new());

/// The counter for a policy or node, created on first use.
pub fn bucket(kind: Kind, name: &str) -> Arc<Bucket> {
    BUCKETS.lock().entry((kind, name.to_string())).or_default().clone()
}

/// (name, up, down) for every policy or node seen so far.
pub fn totals(kind: Kind) -> Vec<(String, u64, u64)> {
    BUCKETS
        .lock()
        .iter()
        .filter(|((k, _), _)| *k == kind)
        .map(|((_, n), b)| (n.clone(), b.up.load(Ordering::Relaxed), b.down.load(Ordering::Relaxed)))
        .collect()
}

/// One second of traffic: bytes per second in total and for each policy and node that moved data.
#[derive(Clone, Debug, PartialEq)]
pub struct Sample {
    pub time_ms: u64,
    pub up: u64,
    pub down: u64,
    pub policies: Vec<(String, u64, u64)>,
    pub nodes: Vec<(String, u64, u64)>,
}

/// The last `cap` samples, oldest first, plus the totals seen at the previous tick.
pub struct Ring {
    cap: usize,
    samples: VecDeque<Sample>,
    last_total: Option<(u64, u64)>,
    last_policy: BTreeMap<String, (u64, u64)>,
    last_node: BTreeMap<String, (u64, u64)>,
}

impl Ring {
    pub fn new(cap: usize) -> Self {
        Ring { cap, samples: VecDeque::with_capacity(cap), last_total: None, last_policy: BTreeMap::new(), last_node: BTreeMap::new() }
    }

    /// Records the change since the previous call, over `secs` seconds. The first call
    /// only sets the baseline.
    pub fn tick(&mut self, time_ms: u64, secs: f64, total: (u64, u64), policies: &[(String, u64, u64)], nodes: &[(String, u64, u64)]) -> Option<&Sample> {
        let rate = |now: u64, then: u64| (now.saturating_sub(then) as f64 / secs.max(0.001)).round() as u64;
        let prev_total = self.last_total.replace(total);
        let moved = |last: &mut BTreeMap<String, (u64, u64)>, totals: &[(String, u64, u64)]| {
            let mut per = Vec::new();
            for (name, up, down) in totals {
                let (pu, pd) = last.insert(name.clone(), (*up, *down)).unwrap_or((0, 0));
                let (ru, rd) = (rate(*up, pu), rate(*down, pd));
                if prev_total.is_some() && (ru > 0 || rd > 0) {
                    per.push((name.clone(), ru, rd));
                }
            }
            per
        };
        let policies = moved(&mut self.last_policy, policies);
        let nodes = moved(&mut self.last_node, nodes);
        let (pu, pd) = prev_total?;
        if self.samples.len() >= self.cap {
            self.samples.pop_front();
        }
        self.samples.push_back(Sample { time_ms, up: rate(total.0, pu), down: rate(total.1, pd), policies, nodes });
        self.samples.back()
    }

    pub fn samples(&self) -> Vec<Sample> {
        self.samples.iter().cloned().collect()
    }
}

/// Ten minutes at one sample per second.
pub const RING_SECS: usize = 600;
static RING: Mutex<Option<Ring>> = Mutex::new(None);

pub fn history() -> Vec<Sample> {
    RING.lock().as_ref().map_or_else(Vec::new, Ring::samples)
}

pub fn sample_json(s: &Sample) -> String {
    let list = |key: &str, per: &[(String, u64, u64)]| -> String {
        per.iter().map(|(n, u, d)| format!("{{\"{key}\":{},\"up\":{u},\"down\":{d}}}", crate::live::json_str(n))).collect::<Vec<_>>().join(",")
    };
    format!(
        "{{\"time_ms\":{},\"up\":{},\"down\":{},\"policies\":[{}],\"nodes\":[{}]}}",
        s.time_ms,
        s.up,
        s.down,
        list("policy", &s.policies),
        list("node", &s.nodes)
    )
}

/// Starts the 1s sampler (once per process): fills the rate ring, updates each live
/// connection's rate and publishes a `traffic` event.
pub fn spawn_sampler() {
    // One sampler per runtime: the Network Extension shuts its runtime down and starts a new
    // one in the same process (sleep, network recovery), which ends the old sampler with it.
    static SAMPLER: parking_lot::Mutex<Option<tokio::task::JoinHandle<()>>> = parking_lot::Mutex::new(None);
    let mut sampler = SAMPLER.lock();
    if sampler.as_ref().is_some_and(|task| !task.is_finished()) {
        return;
    }
    *sampler = Some({
        tokio::spawn(async {
            let mut tick = tokio::time::interval(std::time::Duration::from_secs(1));
            tick.tick().await;
            let mut last = tokio::time::Instant::now();
            loop {
                tick.tick().await;
                let secs = last.elapsed().as_secs_f64();
                last = tokio::time::Instant::now();
                let (up, down, active) = snapshot();
                let (now_ms, nodes) = (crate::live::now_ms(), totals(Kind::Node));
                run_history::record(now_ms, secs, (up, down), &nodes);
                let sample = {
                    let mut ring = RING.lock();
                    let ring = ring.get_or_insert_with(|| Ring::new(RING_SECS));
                    ring.tick(now_ms, secs, (up, down), &totals(Kind::Policy), &nodes).cloned()
                };
                for c in crate::live::active() {
                    let (u, d) = (c.up.load(Ordering::Relaxed), c.down.load(Ordering::Relaxed));
                    let (pu, pd) = std::mem::replace(&mut *c.seen.lock(), (u, d));
                    let (ru, rd) = (((u - pu) as f64 / secs) as u64, ((d - pd) as f64 / secs) as u64);
                    if c.meta.traffic.ended_ms.load(Ordering::Relaxed) == 0 {
                        c.meta.traffic.rate_up.store(ru, Ordering::Relaxed);
                        c.meta.traffic.rate_down.store(rd, Ordering::Relaxed);
                    }
                    c.meta.traffic.peak_up.fetch_max(ru, Ordering::Relaxed);
                    c.meta.traffic.peak_down.fetch_max(rd, Ordering::Relaxed);
                }
                if let Some(s) = sample {
                    let mut j = sample_json(&s);
                    j.pop();
                    j.push_str(&format!(",\"total_up\":{up},\"total_down\":{down},\"active\":{active}}}"));
                    crate::live::publish("traffic", &j);
                }
            }
        })
    });
}

/// Counts bytes as they flow, so long-lived connections show up in rates while open.
struct Counted {
    inner: BoxStream,
    live: Option<Arc<crate::live::LiveConn>>,
}

impl Drop for Counted {
    fn drop(&mut self) {
        ACTIVE.fetch_sub(1, Ordering::Relaxed);
        if let Some(c) = &self.live {
            crate::live::unregister(c.id);
        }
    }
}

impl Counted {
    fn observe_error<T>(&self, result: &Poll<io::Result<T>>) {
        if let (Some(live), Poll::Ready(Err(error))) = (&self.live, result) {
            live.meta.traffic.fail_io(error);
        }
    }

    /// Fails I/O once the API closed this connection; otherwise registers for that wake-up.
    fn check_closed(&self, cx: &Context<'_>) -> io::Result<()> {
        match &self.live {
            Some(c) => {
                // Park before checking: a `close` that lands in between then still finds our waker.
                c.park(cx.waker());
                if c.is_closed() {
                    return Err(io::Error::new(io::ErrorKind::ConnectionAborted, "closed via control API"));
                }
                Ok(())
            }
            None => Ok(()),
        }
    }
}

impl AsyncRead for Counted {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
        self.check_closed(cx)?;
        let before = buf.filled().len();
        let r = Pin::new(&mut self.inner).poll_read(cx, buf);
        let n = buf.filled().len() - before;
        add_down(n);
        if let Some(c) = &self.live {
            c.add(0, n);
        }
        self.observe_error(&r);
        r
    }
}

impl AsyncWrite for Counted {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<io::Result<usize>> {
        self.check_closed(cx)?;
        let r = Pin::new(&mut self.inner).poll_write(cx, buf);
        if let Poll::Ready(Ok(n)) = r {
            add_up(n);
            if let Some(c) = &self.live {
                c.add(n, 0);
            }
        }
        self.observe_error(&r);
        r
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let result = Pin::new(&mut self.inner).poll_flush(cx);
        self.observe_error(&result);
        result
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let result = Pin::new(&mut self.inner).poll_shutdown(cx);
        self.observe_error(&result);
        result
    }
}

/// Wraps an upstream stream so its traffic and lifetime are counted.
pub fn counted(inner: BoxStream) -> BoxStream {
    ACTIVE.fetch_add(1, Ordering::Relaxed);
    Box::new(Counted { inner, live: None })
}

/// Like [`counted`], and also lists the stream in `/v1/connections/active` until dropped.
pub fn counted_live(inner: BoxStream, meta: crate::live::ConnMeta) -> BoxStream {
    counted_registered(inner, crate::live::register(meta))
}

/// [`counted_live`] for a connection already listed (the caller checks it once listed).
pub fn counted_registered(inner: BoxStream, live: std::sync::Arc<crate::live::LiveConn>) -> BoxStream {
    ACTIVE.fetch_add(1, Ordering::Relaxed);
    Box::new(Counted { inner, live: Some(live) })
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[tokio::test]
    async fn k4_live_io_failure_survives_drop_but_control_close_is_not_failure() {
        struct Failing;
        impl AsyncRead for Failing {
            fn poll_read(self: Pin<&mut Self>, _: &mut Context<'_>, _: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
                Poll::Ready(Err(io::Error::new(io::ErrorKind::TimedOut, "fixture")))
            }
        }
        impl AsyncWrite for Failing {
            fn poll_write(self: Pin<&mut Self>, _: &mut Context<'_>, _: &[u8]) -> Poll<io::Result<usize>> {
                Poll::Ready(Err(io::Error::new(io::ErrorKind::BrokenPipe, "fixture")))
            }
            fn poll_flush(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
                Poll::Ready(Ok(()))
            }
            fn poll_shutdown(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
                Poll::Ready(Ok(()))
            }
        }
        for stage in [crate::connection_failure::Stage::Node, crate::connection_failure::Stage::Target] {
            let traffic = Arc::new(crate::conns::Traffic::default());
            *traffic.failure_stage.lock() = stage;
            let mut stream = counted_live(Box::new(Failing), crate::live::ConnMeta { traffic: traffic.clone(), ..Default::default() });
            assert!(stream.read_u8().await.is_err());
            let _ = stream.write_all(b"x").await;
            drop(stream);
            assert_eq!(
                *traffic.failure.lock(),
                Some(crate::connection_failure::Failure::new(crate::connection_failure::Code::Timeout, stage)),
                "keep the first failure"
            );
            assert!(traffic.ended_ms.load(Ordering::Relaxed) > 0);
        }
        let traffic = Arc::new(crate::conns::Traffic::default());
        let live = crate::live::register(crate::live::ConnMeta { traffic: traffic.clone(), ..Default::default() });
        let mut stream = counted_registered(Box::new(Failing), live.clone());
        live.close();
        assert!(stream.read_u8().await.is_err());
        drop(stream);
        assert!(traffic.failure.lock().is_none());
    }

    /// Both stream tests read the process-wide counters, so they must not overlap.
    static COUNTERS: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

    #[tokio::test]
    async fn counts_both_directions() {
        let _serial = COUNTERS.lock().await;
        let (a, mut b) = tokio::io::duplex(1024);
        let (up0, down0, active0) = snapshot();
        let mut s = counted(Box::new(a));
        assert_eq!(snapshot().2, active0 + 1);
        s.write_all(b"hello").await.unwrap();
        b.write_all(b"worlds!").await.unwrap();
        let mut buf = [0u8; 7];
        s.read_exact(&mut buf).await.unwrap();
        let (up, down, _) = snapshot();
        assert!(up - up0 >= 5 && down - down0 >= 7);
        drop(s);
        assert_eq!(snapshot().2, active0);
    }

    #[test]
    fn ring_rates_and_capacity() {
        let mut r = Ring::new(3);
        assert!(r.tick(0, 1.0, (100, 200), &[("P".into(), 10, 0)], &[("A".into(), 10, 5)]).is_none());
        let s = r.tick(1000, 1.0, (150, 400), &[("P".into(), 30, 0), ("Q".into(), 0, 0)], &[("A".into(), 10, 5), ("B".into(), 7, 90)]).unwrap().clone();
        assert_eq!((s.up, s.down), (50, 200));
        assert_eq!(s.policies, vec![("P".to_string(), 20, 0)]);
        assert_eq!(s.nodes, vec![("B".to_string(), 7, 90)], "only the nodes that moved data");
        let j: serde_json::Value = serde_json::from_str(&sample_json(&s)).unwrap();
        assert_eq!((j["policies"][0]["policy"].as_str(), j["nodes"][0]["node"].as_str()), (Some("P"), Some("B")));
        assert_eq!(j["nodes"][0]["down"], 90);
        let s = r.tick(1500, 0.5, (200, 400), &[("P".into(), 30, 0)], &[]).unwrap();
        assert_eq!((s.up, s.down), (100, 0));
        assert!(s.policies.is_empty());
        r.tick(2000, 1.0, (200, 400), &[], &[]);
        r.tick(3000, 1.0, (200, 400), &[], &[]);
        let all = r.samples();
        assert_eq!(all.len(), 3);
        assert_eq!(all[0].time_ms, 1500);
        let j: serde_json::Value = serde_json::from_str(&sample_json(&all[0])).unwrap();
        assert_eq!(j["up"], 100);
    }

    #[tokio::test]
    async fn live_stream_is_listed_counted_and_closable() {
        let _serial = COUNTERS.lock().await;
        let (a, mut b) = tokio::io::duplex(1024);
        let meta =
            crate::live::ConnMeta { network: "tcp", target: "stats-test:1".into(), policy: "StatsP".into(), outbound: "StatsN".into(), ..Default::default() };
        let mut s = counted_live(Box::new(a), meta);
        let c = crate::live::active().into_iter().find(|c| c.meta.target == "stats-test:1").unwrap();
        s.write_all(b"abc").await.unwrap();
        b.write_all(b"xy").await.unwrap();
        let mut buf = [0u8; 2];
        s.read_exact(&mut buf).await.unwrap();
        assert_eq!((c.up.load(Ordering::Relaxed), c.down.load(Ordering::Relaxed)), (3, 2));
        assert!(totals(Kind::Node).iter().any(|(n, u, d)| n == "StatsN" && *u == 3 && *d == 2));
        // A read pending when the API closes the connection must fail promptly.
        let reader = tokio::spawn(async move {
            let mut buf = [0u8; 1];
            s.read(&mut buf).await
        });
        tokio::task::yield_now().await;
        assert!(crate::live::close(c.id));
        let r = tokio::time::timeout(std::time::Duration::from_secs(2), reader).await.unwrap().unwrap();
        assert_eq!(r.unwrap_err().kind(), io::ErrorKind::ConnectionAborted);
        assert!(!crate::live::active().iter().any(|x| x.id == c.id));
    }
}
