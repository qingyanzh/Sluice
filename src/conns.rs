//! Recent routing decisions, newest last, for the control API's `/v1/connections`.

use parking_lot::Mutex;
use std::collections::VecDeque;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

/// Finished decisions kept for `/v1/connections`. Ones still open are kept on top of these
/// until they finish, so a long download keeps reporting its bytes and its end; `CEILING`
/// bounds the whole list should thousands stay open at once.
const KEEP: usize = 1000;
const CEILING: usize = 4 * KEEP;

/// Shared with the live stream so totals remain available after it closes.
#[derive(Debug, Default)]
pub struct Traffic {
    /// Final outcome shared by routing, protocol setup and live I/O.
    pub failure: Mutex<Option<crate::connection_failure::Failure>>,
    pub failure_stage: Mutex<crate::connection_failure::Stage>,
    pub up: Arc<AtomicU64>,
    pub down: Arc<AtomicU64>,
    /// Unix ms when the connection closed or failed; 0 while it is open.
    pub ended_ms: AtomicU64,
    /// Highest one-second rates seen, in bytes per second.
    pub peak_up: AtomicU64,
    pub peak_down: AtomicU64,
    /// Bytes per second over the last sampler tick (`stats`), while open; 0 once it ended.
    pub rate_up: AtomicU64,
    pub rate_down: AtomicU64,
}

impl Traffic {
    pub fn fail(&self, error: &anyhow::Error, fallback: crate::connection_failure::Code) {
        *self.failure.lock() = Some(crate::connection_failure::Failure::of(error, *self.failure_stage.lock(), fallback));
        self.end();
    }

    pub fn fail_io(&self, error: &std::io::Error) {
        let mut failure = self.failure.lock();
        if failure.is_none() {
            *failure = Some(crate::connection_failure::Failure::of_io(error, *self.failure_stage.lock()));
        }
    }

    pub fn end(&self) {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64);
        let _ = self.ended_ms.compare_exchange(0, now.max(1), Ordering::Relaxed, Ordering::Relaxed);
        self.rate_up.store(0, Ordering::Relaxed);
        self.rate_down.store(0, Ordering::Relaxed);
    }

    /// The current rates, or none once it ended (a finished request has no speed).
    pub fn rates(&self) -> Option<(u64, u64)> {
        (self.ended_ms.load(Ordering::Relaxed) == 0).then(|| (self.rate_up.load(Ordering::Relaxed), self.rate_down.load(Ordering::Relaxed)))
    }
}

/// Who opened a connection, beyond the process name rules match.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Client {
    pub pid: Option<i32>,
    /// Full executable path; the app takes the icon and bundle name from it.
    pub path: Option<String>,
    /// Sluice's own request (subscription, rule set, probe), with no client at all.
    pub internal: bool,
    /// A client on this Mac whose process this core may not see: another user's (usually a
    /// system service running as root) while the core runs as the user.
    pub hidden_owner: bool,
}

/// How long each step before the first byte took.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Timing {
    /// Matching the rules, DNS lookups for IP rules included.
    pub rule_ms: Option<u64>,
    /// Opening the stream through the chosen outbound, handshakes included.
    pub connect_ms: Option<u64>,
}

/// One thing worth telling about how a connection was handled. `kind` is one of
/// `rule`, `connected`, `failed`, `timeout`, `retry`, `rejected`; the app words it.
#[derive(Clone, Debug, PartialEq)]
pub struct Note {
    pub kind: &'static str,
    pub node: Option<String>,
    pub ms: Option<u64>,
    pub detail: Option<String>,
}

impl Note {
    pub fn new(kind: &'static str) -> Self {
        Note { kind, node: None, ms: None, detail: None }
    }
    pub fn node(mut self, node: &str) -> Self {
        self.node = Some(node.to_string());
        self
    }
    pub fn ms(mut self, ms: u64) -> Self {
        self.ms = Some(ms);
        self
    }
    pub fn detail(mut self, detail: impl Into<String>) -> Self {
        self.detail = Some(detail.into());
        self
    }
}

/// Where a connection went: the node's server for a proxy, with what GeoIP knows of it.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Remote {
    /// `host:port` of the proxy server, or the target itself for DIRECT.
    pub address: Option<String>,
    pub country: Option<String>,
    pub asn: Option<u32>,
}

#[derive(Clone, Debug)]
pub struct ConnRecord {
    pub id: u64,
    /// Unix time in milliseconds.
    pub time_ms: u64,
    pub network: &'static str,
    pub target: String,
    pub src: Option<String>,
    pub rule: String,
    pub policy: String,
    pub outbound: String,
    /// Owning process, when the local socket owner can be identified.
    pub process: Option<String>,
    /// Request URL when known: plain HTTP, CONNECT (`https://host/`), or a decrypted request.
    pub url: Option<String>,
    /// Whether this was a request decrypted by MITM.
    pub mitm: bool,
    pub traffic: Arc<Traffic>,
    pub client: Client,
    pub remote: Remote,
    pub timing: Timing,
    pub notes: Vec<Note>,
}

static NEXT_ID: AtomicU64 = AtomicU64::new(1);
static RECENT: Mutex<VecDeque<ConnRecord>> = Mutex::new(VecDeque::new());

/// The entry of a `[URL Rewrite]` or `[Map Local]` section that took a request, as the profile writes it.
#[derive(Clone, Debug, PartialEq, serde::Serialize)]
pub struct AppliedRewrite {
    pub section: &'static str,
    pub entry: String,
}

/// What a decrypted (or plain HTTP) request and its response looked like on the wire,
/// for `/v1/connections/<id>/http`.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct HttpExchange {
    /// What answered it or gave it another address, in order.
    pub rewrites: Vec<AppliedRewrite>,
    pub scripts: Vec<crate::script::ScriptRun>,
    pub method: String,
    pub url: String,
    /// As sent upstream, after header rewrites, in order.
    pub request_headers: Vec<(String, String)>,
    /// `None` while the response has not arrived, or when the request failed.
    pub status: Option<u16>,
    pub response_headers: Vec<(String, String)>,
    /// Time from sending the request to the response headers.
    pub duration_ms: Option<u64>,
    pub error: Option<String>,
    /// The start of each body as it passed through, filled in while it streams.
    pub request_body: BodyCapture,
    pub response_body: BodyCapture,
    /// The messages of a WebSocket; their contents are the two bodies.
    pub messages: Option<crate::websocket::Messages>,
}

/// How much of one body is kept for the inspector. The body itself is never held back: frames are
/// copied here as they are forwarded, up to this many bytes.
pub const BODY_PREVIEW: usize = 2 * 1024 * 1024;
/// What all kept bodies may take together. Past it the oldest requests give theirs up and keep
/// everything else (`BodyPreview::dropped`), so a day of large downloads costs no more than this.
const BODY_BUDGET: usize = 96 * 1024 * 1024;
static BODY_BYTES: AtomicUsize = AtomicUsize::new(0);

#[derive(Debug, Default, Clone, PartialEq)]
pub struct BodyPreview {
    pub bytes: Vec<u8>,
    /// Bytes seen so far, including those beyond the preview.
    pub total: u64,
    /// The kept bytes were given up for newer requests' (`BODY_BUDGET`).
    pub dropped: bool,
}

impl BodyPreview {
    pub fn truncated(&self) -> bool {
        self.total > self.bytes.len() as u64
    }
}

/// The kept part of one body, counted in `BODY_BYTES` for as long as it is held.
#[derive(Debug, Default)]
struct Kept(BodyPreview);

impl Kept {
    /// Gives the bytes up; what still arrives is only counted.
    fn drop_bytes(&mut self) {
        BODY_BYTES.fetch_sub(self.0.bytes.len(), Ordering::Relaxed);
        self.0.bytes = Vec::new();
        self.0.dropped = self.0.total > 0;
    }
}

impl Drop for Kept {
    fn drop(&mut self) {
        BODY_BYTES.fetch_sub(self.0.bytes.len(), Ordering::Relaxed);
    }
}

/// A body preview shared between the forwarding stream that fills it and the log entry.
#[derive(Debug, Default, Clone)]
pub struct BodyCapture(Arc<Mutex<Kept>>);

impl BodyCapture {
    pub fn push(&self, data: &[u8]) {
        // Counted before the lock is let go: given up in between, these bytes would be taken off a
        // total they are not in yet, and one below zero gives up every body there is.
        let over = {
            let mut held = self.0.lock();
            let preview = &mut held.0;
            preview.total += data.len() as u64;
            let room = if preview.dropped { 0 } else { BODY_PREVIEW.saturating_sub(preview.bytes.len()) };
            let taken = data.len().min(room);
            preview.bytes.extend_from_slice(&data[..taken]);
            taken > 0 && BODY_BYTES.fetch_add(taken, Ordering::Relaxed) + taken > BODY_BUDGET
        };
        if over {
            trim_bodies(&HTTP.lock(), BODY_BUDGET);
        }
    }
    /// The body was not read to its end: it counts as longer than what is kept, by its declared
    /// `size` when it had one.
    pub fn cut(&self, size: Option<u64>) {
        let mut held = self.0.lock();
        held.0.total = size.unwrap_or(0).max(held.0.total).max(held.0.bytes.len() as u64 + 1);
    }
    pub fn snapshot(&self) -> BodyPreview {
        self.0.lock().0.clone()
    }
    /// Bytes kept so far.
    pub fn kept(&self) -> usize {
        self.0.lock().0.bytes.len()
    }
    /// Bytes seen so far, without copying what is kept.
    pub fn total(&self) -> u64 {
        self.0.lock().0.total
    }
}

/// The oldest requests give their bodies up until all of them fit `budget`, with a little room so
/// the next frame does not start over.
fn trim_bodies(log: &VecDeque<(u64, HttpExchange)>, budget: usize) {
    let goal = budget - budget / 16;
    for (_, exchange) in log {
        if BODY_BYTES.load(Ordering::Relaxed) <= goal {
            return;
        }
        exchange.request_body.0.lock().drop_bytes();
        exchange.response_body.0.lock().drop_bytes();
    }
}

impl PartialEq for BodyCapture {
    fn eq(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.0, &other.0) || self.snapshot() == other.snapshot()
    }
}

/// As many as the requests listed (`KEEP`): every listed request that was read shows what it was.
const KEEP_HTTP: usize = KEEP;
/// Largest header value kept; longer ones are cut so one request cannot hold megabytes.
const MAX_HEADER_VALUE: usize = 4096;
static HTTP: Mutex<VecDeque<(u64, HttpExchange)>> = Mutex::new(VecDeque::new());

/// Header pairs for an [`HttpExchange`], with oversized values truncated.
pub fn header_pairs(headers: &http::HeaderMap) -> Vec<(String, String)> {
    headers
        .iter()
        .map(|(name, value)| {
            let mut text = String::from_utf8_lossy(value.as_bytes()).into_owned();
            if text.len() > MAX_HEADER_VALUE {
                let mut end = MAX_HEADER_VALUE;
                while !text.is_char_boundary(end) {
                    end -= 1;
                }
                text.truncate(end);
                text.push('…');
            }
            (name.as_str().to_string(), text)
        })
        .collect()
}

/// Stores or replaces the HTTP details of connection `id` (0 means "not recorded").
pub fn attach_http(id: u64, exchange: HttpExchange) {
    if id == 0 {
        return;
    }
    attach_http_to(&mut HTTP.lock(), id, exchange);
}

fn attach_http_to(q: &mut VecDeque<(u64, HttpExchange)>, id: u64, exchange: HttpExchange) {
    if id == 0 {
        return;
    }
    if let Some(slot) = q.iter_mut().find(|(known, _)| *known == id) {
        slot.1 = exchange;
        return;
    }
    if q.len() >= KEEP_HTTP {
        q.pop_front();
    }
    q.push_back((id, exchange));
}

pub fn http(id: u64) -> Option<HttpExchange> {
    HTTP.lock().iter().find(|(known, _)| *known == id).map(|(_, exchange)| exchange.clone())
}

/// What the request list shows of an exchange, without its headers and bodies.
#[derive(Clone, Debug, PartialEq)]
pub struct HttpSummary {
    pub method: String,
    pub status: Option<u16>,
    /// The response's media type, without parameters.
    pub content_type: Option<String>,
    pub request_bytes: u64,
    pub response_bytes: u64,
    pub duration_ms: Option<u64>,
    pub failed: bool,
}

/// Every kept exchange's summary, by connection id.
pub fn http_summaries() -> std::collections::HashMap<u64, HttpSummary> {
    HTTP.lock()
        .iter()
        .map(|(id, e)| {
            let content_type = e.response_headers.iter().find(|(name, _)| name.eq_ignore_ascii_case("content-type"));
            let summary = HttpSummary {
                method: e.method.clone(),
                status: e.status,
                content_type: content_type.map(|(_, value)| value.split(';').next().unwrap_or("").trim().to_ascii_lowercase()).filter(|v| !v.is_empty()),
                request_bytes: e.request_body.total(),
                response_bytes: e.response_body.total(),
                duration_ms: e.duration_ms,
                failed: e.error.is_some(),
            };
            (*id, summary)
        })
        .collect()
}

/// Records the decision and returns its id.
pub fn record(mut r: ConnRecord) -> u64 {
    r.id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    let id = r.id;
    r.time_ms = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64);
    let mut q = RECENT.lock();
    make_room(&mut q);
    q.push_back(r);
    id
}

/// Whether a record will not change any more: its connection ended, or nothing but this list
/// holds its counters (a rejected or failed decision, whose traffic never opened).
fn settled(r: &ConnRecord) -> bool {
    r.traffic.ended_ms.load(Ordering::Relaxed) != 0 || Arc::strong_count(&r.traffic) == 1
}

/// Frees a place for one more record: the oldest settled one goes first, an open connection
/// only when the list is at `CEILING`.
fn make_room(q: &mut VecDeque<ConnRecord>) {
    if q.len() < KEEP {
        return;
    }
    if let Some(i) = q.iter().position(settled) {
        q.remove(i);
    } else if q.len() >= CEILING {
        q.pop_front();
    }
}

/// A client found after its connection was recorded (`live::identify_open`): the record with
/// this traffic gets the owner, unless it already has one.
pub fn identify(traffic: &Arc<Traffic>, owner: &crate::process::Owner) {
    let mut q = RECENT.lock();
    if let Some(r) = q.iter_mut().rev().find(|r| Arc::ptr_eq(&r.traffic, traffic)) {
        if r.process.is_some() {
            return;
        }
        r.process = Some(owner.name.clone());
        r.client.pid = (owner.pid > 0).then_some(owner.pid);
        r.client.path = owner.path.clone();
        r.client.hidden_owner = false;
    }
}

pub fn recent() -> Vec<ConnRecord> {
    RECENT.lock().iter().cloned().collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn decision(traffic: Arc<Traffic>) -> ConnRecord {
        ConnRecord {
            id: 0,
            time_ms: 0,
            network: "TCP",
            target: "example.com:443".into(),
            src: None,
            rule: "FINAL".into(),
            policy: "DIRECT".into(),
            outbound: "DIRECT".into(),
            process: None,
            url: None,
            mitm: false,
            traffic,
            client: Client::default(),
            remote: Remote::default(),
            timing: Timing::default(),
            notes: Vec::new(),
        }
    }

    /// A 27 GB download stayed at 2.3 GB in the app because 500 newer requests
    /// pushed its still-open record out. Open connections stay until they end; finished and
    /// never-opened ones make room first.
    #[test]
    fn an_open_connection_is_kept_until_it_ends() {
        let mut q = VecDeque::new();
        let download = Arc::new(Traffic::default());
        q.push_back(decision(download.clone()));
        for _ in 0..KEEP * 2 {
            make_room(&mut q);
            let ended = Arc::new(Traffic::default());
            ended.end();
            q.push_back(decision(ended));
            make_room(&mut q);
            // Rejected: nothing else holds its traffic.
            q.push_back(decision(Arc::new(Traffic::default())));
        }
        assert!(q.len() <= KEEP);
        assert!(q.iter().any(|r| Arc::ptr_eq(&r.traffic, &download)), "the open download is still listed");
        download.down.store(27_000_000_000, Ordering::Relaxed);
        download.end();
        assert_eq!(q.iter().find(|r| Arc::ptr_eq(&r.traffic, &download)).map(|r| r.traffic.down.load(Ordering::Relaxed)), Some(27_000_000_000));
        // Once it ended it is the oldest settled record and goes next.
        make_room(&mut q);
        assert!(!q.iter().any(|r| Arc::ptr_eq(&r.traffic, &download)));
    }

    #[test]
    fn open_connections_are_bounded_by_the_ceiling() {
        let mut q = VecDeque::new();
        let open: Vec<Arc<Traffic>> = (0..CEILING + 10).map(|_| Arc::new(Traffic::default())).collect();
        for traffic in &open {
            make_room(&mut q);
            q.push_back(decision(traffic.clone()));
        }
        assert_eq!(q.len(), CEILING);
        assert!(Arc::ptr_eq(&q[0].traffic, &open[10]), "the oldest open ones went first");
    }
    /// A body given up by another thread the moment it grew took its bytes off a total they were not
    /// in yet; below zero, the total is over any budget and every kept body went.
    #[test]
    fn the_total_of_kept_bytes_never_falls_below_what_is_kept() {
        const EACH: usize = 1000;
        let capture = BodyCapture::default();
        let done = std::sync::atomic::AtomicBool::new(false);
        std::thread::scope(|scope| {
            scope.spawn(|| {
                (0..2_000_000).for_each(|_| capture.push(&[0; EACH]));
                done.store(true, Ordering::Relaxed);
            });
            let mut below = 0;
            while !done.load(Ordering::Relaxed) {
                let mut held = capture.0.lock();
                held.drop_bytes();
                below += usize::from(BODY_BYTES.load(Ordering::Relaxed) > usize::MAX / 2);
                held.0.dropped = false;
            }
            assert_eq!(below, 0);
        });
    }

    #[test]
    fn a_panic_while_holding_a_table_leaves_it_usable() {
        // With std locks this poisoned the table and every later request failed.
        // A private table must not inject an entry into another API test's missing id.
        let table = Arc::new(Mutex::new(VecDeque::new()));
        let worker_table = table.clone();
        let _ = std::thread::spawn(move || {
            let _held = worker_table.lock();
            panic!("panicked while holding the HTTP table");
        })
        .join();
        attach_http_to(&mut table.lock(), 1, HttpExchange { method: "GET".into(), ..Default::default() });
        assert_eq!(table.lock()[0].1.method, "GET");
    }

    #[test]
    fn http_details_are_replaced_per_connection_bounded_and_truncate_huge_values() {
        let base = 9_000_000_000u64;
        // Capacity tests must not evict HTTP fixtures owned by parallel API/MITM tests.
        let mut table = VecDeque::new();
        attach_http_to(&mut table, 0, HttpExchange::default());
        assert!(table.is_empty(), "id 0 means the decision was never logged");
        attach_http_to(&mut table, base, HttpExchange { method: "GET".into(), ..Default::default() });
        attach_http_to(&mut table, base, HttpExchange { method: "GET".into(), status: Some(204), ..Default::default() });
        assert_eq!((table.len(), table[0].1.status), (1, Some(204)), "the response replaces the pending entry");
        for i in 1..=KEEP_HTTP as u64 {
            attach_http_to(&mut table, base + i, HttpExchange::default());
        }
        assert!(!table.iter().any(|(id, _)| *id == base), "the oldest entry is dropped once the log is full");
        assert_eq!(table.len(), KEEP_HTTP);

        let capture = BodyCapture::default();
        capture.push(&vec![1u8; BODY_PREVIEW - 10]);
        capture.push(&[2u8; 100]);
        capture.push(&[3u8; 5]);
        let preview = capture.snapshot();
        assert_eq!(preview.bytes.len(), BODY_PREVIEW, "the preview stops at its limit");
        assert_eq!(preview.total, (BODY_PREVIEW + 95) as u64, "while the size keeps counting");
        assert!(preview.truncated() && preview.bytes[BODY_PREVIEW - 1] == 2);

        // Over the budget the oldest give their bodies up; their sizes stay, and what still
        // arrives is only counted. (The counter is shared with parallel tests: a budget of zero
        // empties the table whatever they hold.)
        let mut table = VecDeque::new();
        let old = HttpExchange::default();
        old.response_body.push(b"kept");
        attach_http_to(&mut table, 1, old);
        trim_bodies(&table, 0);
        let given_up = table[0].1.response_body.snapshot();
        assert_eq!((given_up.bytes.len(), given_up.total, given_up.dropped), (0, 4, true));
        table[0].1.response_body.push(b"more");
        assert_eq!((table[0].1.response_body.snapshot().bytes.len(), table[0].1.response_body.total()), (0, 8));

        let mut headers = http::HeaderMap::new();
        headers.insert("cookie", http::HeaderValue::from_str(&"a".repeat(MAX_HEADER_VALUE + 500)).unwrap());
        headers.insert("accept", http::HeaderValue::from_static("*/*"));
        let pairs = header_pairs(&headers);
        let cookie = &pairs.iter().find(|(name, _)| name == "cookie").unwrap().1;
        assert!(cookie.ends_with('…') && cookie.len() <= MAX_HEADER_VALUE + '…'.len_utf8());
        assert!(pairs.contains(&("accept".to_string(), "*/*".to_string())));
    }
}
