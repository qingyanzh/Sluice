//! Recent routing decisions, newest last, for the control API's `/v1/connections`.

use parking_lot::Mutex;
use std::collections::VecDeque;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

/// Finished decisions kept for `/v1/connections`. Ones still open are kept on top of these
/// until they finish, so a long download keeps reporting its bytes and its end; `CEILING`
/// bounds the whole list should thousands stay open at once.
const KEEP: usize = 500;
const CEILING: usize = 8 * KEEP;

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

/// What a decrypted (or plain HTTP) request and its response looked like on the wire,
/// for `/v1/connections/<id>/http`. Headers only: bodies are streamed and never kept.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct HttpExchange {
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
}

/// How much of a body is kept for the inspector. The body itself is never buffered:
/// frames are copied here as they are forwarded, up to this many bytes.
pub const BODY_PREVIEW: usize = 32 * 1024;

#[derive(Debug, Default, Clone, PartialEq)]
pub struct BodyPreview {
    pub bytes: Vec<u8>,
    /// Bytes seen so far, including those beyond the preview.
    pub total: u64,
}

impl BodyPreview {
    pub fn truncated(&self) -> bool {
        self.total > self.bytes.len() as u64
    }
}

/// A body preview shared between the forwarding stream that fills it and the log entry.
#[derive(Debug, Default, Clone)]
pub struct BodyCapture(Arc<Mutex<BodyPreview>>);

impl BodyCapture {
    pub fn push(&self, data: &[u8]) {
        let mut preview = self.0.lock();
        preview.total += data.len() as u64;
        let room = BODY_PREVIEW.saturating_sub(preview.bytes.len());
        preview.bytes.extend_from_slice(&data[..data.len().min(room)]);
    }
    pub fn snapshot(&self) -> BodyPreview {
        self.0.lock().clone()
    }
}

impl PartialEq for BodyCapture {
    fn eq(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.0, &other.0) || self.snapshot() == other.snapshot()
    }
}

const KEEP_HTTP: usize = 300;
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

pub fn has_http(id: u64) -> bool {
    HTTP.lock().iter().any(|(known, _)| *known == id)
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

    /// 2026-11-28: a 27 GB download stayed at 2.3 GB in the app because 500 newer requests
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

        let mut headers = http::HeaderMap::new();
        headers.insert("cookie", http::HeaderValue::from_str(&"a".repeat(MAX_HEADER_VALUE + 500)).unwrap());
        headers.insert("accept", http::HeaderValue::from_static("*/*"));
        let pairs = header_pairs(&headers);
        let cookie = &pairs.iter().find(|(name, _)| name == "cookie").unwrap().1;
        assert!(cookie.ends_with('…') && cookie.len() <= MAX_HEADER_VALUE + '…'.len_utf8());
        assert!(pairs.contains(&("accept".to_string(), "*/*".to_string())));
    }
}
