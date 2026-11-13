//! Recent routing decisions, newest last, for the control API's `/v1/connections`.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

const KEEP: usize = 500;

/// Shared with the live stream so totals remain available after it closes.
#[derive(Debug, Default)]
pub struct Traffic {
    pub up: Arc<AtomicU64>,
    pub down: Arc<AtomicU64>,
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
}

static NEXT_ID: AtomicU64 = AtomicU64::new(1);
static RECENT: Mutex<VecDeque<ConnRecord>> = Mutex::new(VecDeque::new());

/// What a decrypted (or plain HTTP) request and its response looked like on the wire,
/// for `/v1/connections/<id>/http`. Headers only: bodies are streamed and never kept.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct HttpExchange {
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
}

const KEEP_HTTP: usize = 300;
/// Largest header value kept; longer ones are cut so one request cannot hold megabytes.
const MAX_HEADER_VALUE: usize = 4096;
static HTTP: Mutex<VecDeque<(u64, HttpExchange)>> = Mutex::new(VecDeque::new());

/// Header pairs for an [`HttpExchange`], with oversized values truncated.
pub fn header_pairs(headers: &http::HeaderMap) -> Vec<(String, String)> {
    headers.iter().map(|(name, value)| {
        let mut text = String::from_utf8_lossy(value.as_bytes()).into_owned();
        if text.len() > MAX_HEADER_VALUE {
            let mut end = MAX_HEADER_VALUE;
            while !text.is_char_boundary(end) { end -= 1; }
            text.truncate(end);
            text.push('…');
        }
        (name.as_str().to_string(), text)
    }).collect()
}

/// Stores or replaces the HTTP details of connection `id` (0 means "not recorded").
pub fn attach_http(id: u64, exchange: HttpExchange) {
    if id == 0 { return; }
    let mut q = HTTP.lock().unwrap();
    if let Some(slot) = q.iter_mut().find(|(known, _)| *known == id) {
        slot.1 = exchange;
        return;
    }
    if q.len() >= KEEP_HTTP { q.pop_front(); }
    q.push_back((id, exchange));
}

pub fn http(id: u64) -> Option<HttpExchange> {
    HTTP.lock().unwrap().iter().find(|(known, _)| *known == id).map(|(_, exchange)| exchange.clone())
}

pub fn has_http(id: u64) -> bool {
    HTTP.lock().unwrap().iter().any(|(known, _)| *known == id)
}

/// Records the decision and returns its id.
pub fn record(mut r: ConnRecord) -> u64 {
    r.id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    let id = r.id;
    r.time_ms = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64);
    let mut q = RECENT.lock().unwrap();
    if q.len() >= KEEP {
        q.pop_front();
    }
    q.push_back(r);
    id
}

pub fn recent() -> Vec<ConnRecord> {
    RECENT.lock().unwrap().iter().cloned().collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn http_details_are_replaced_per_connection_bounded_and_truncate_huge_values() {
        let base = 9_000_000_000u64;
        attach_http(0, HttpExchange::default());
        assert!(!has_http(0), "id 0 means the decision was never logged");
        attach_http(base, HttpExchange { method: "GET".into(), ..Default::default() });
        attach_http(base, HttpExchange { method: "GET".into(), status: Some(204), ..Default::default() });
        assert_eq!(http(base).unwrap().status, Some(204), "the response replaces the pending entry");
        for i in 1..=KEEP_HTTP as u64 { attach_http(base + i, HttpExchange::default()); }
        assert!(!has_http(base), "the oldest entry is dropped once the log is full");
        assert!(HTTP.lock().unwrap().len() <= KEEP_HTTP);

        let mut headers = http::HeaderMap::new();
        headers.insert("cookie", http::HeaderValue::from_str(&"a".repeat(MAX_HEADER_VALUE + 500)).unwrap());
        headers.insert("accept", http::HeaderValue::from_static("*/*"));
        let pairs = header_pairs(&headers);
        let cookie = &pairs.iter().find(|(name, _)| name == "cookie").unwrap().1;
        assert!(cookie.ends_with('…') && cookie.len() <= MAX_HEADER_VALUE + '…'.len_utf8());
        assert!(pairs.contains(&("accept".to_string(), "*/*".to_string())));
    }
}
