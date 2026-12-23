//! Requests and responses held for a person to look at and change before they go on.
//!
//! Only while someone looks: the panel renews its lease with every read. Once it stops (the window
//! closed, the app ended), or a message has waited `HOLD`, it goes on unchanged, so a forgotten
//! breakpoint can slow an app down but never leaves it hanging. Nothing of this is in the profile.

use std::collections::BTreeMap;
use std::time::{Duration, Instant};

use anyhow::{bail, Context, Result};
use base64::Engine;
use parking_lot::Mutex;
use serde::Deserialize;
use tokio::sync::oneshot;

/// How long a message waits for its answer.
const HOLD: Duration = Duration::from_secs(120);
/// How long the breakpoints outlive the last read of them.
const LEASE: Duration = Duration::from_secs(10);
/// A body larger than this goes on as it came; only its message's head can be changed.
pub const MAX_BODY: usize = 2 << 20;
/// How long a body may take to arrive before its message is held without it: a long poll or a slow
/// upload is not over when its head is here, and may never be.
const BODY_WAIT: Duration = Duration::from_secs(5);
/// How often a wait looks whether somebody still reads the breakpoints.
const CHECK: Duration = Duration::from_millis(500);
/// Messages held at once: a page that loads a hundred things is not a hundred questions.
const MAX_HELD: usize = 20;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Phase {
    Request,
    Response,
}

#[derive(Clone, Deserialize, serde::Serialize, PartialEq, Debug)]
pub struct Point {
    /// Part of the address, or the whole of it with `*` for any run of characters.
    pub pattern: String,
    #[serde(default)]
    pub request: bool,
    #[serde(default)]
    pub response: bool,
}

impl Point {
    fn matches(&self, url: &str, phase: Phase) -> bool {
        (match phase {
            Phase::Request => self.request,
            Phase::Response => self.response,
        }) && matches(&self.pattern, url)
    }
}

fn matches(pattern: &str, url: &str) -> bool {
    if !pattern.contains('*') {
        return !pattern.is_empty() && url.contains(pattern);
    }
    let mut parts = pattern.split('*');
    let Some(mut rest) = url.strip_prefix(parts.next().unwrap_or_default()) else { return false };
    let mut parts: Vec<&str> = parts.collect();
    let last = parts.pop().unwrap_or_default();
    for part in parts {
        let Some(at) = rest.find(part) else { return false };
        rest = &rest[at + part.len()..];
    }
    rest.ends_with(last)
}

/// What a message is while it waits, and what it is when it goes on.
#[derive(Clone, Debug, PartialEq)]
pub struct Message {
    pub method: String,
    pub url: String,
    pub status: Option<u16>,
    pub headers: Vec<(String, String)>,
    /// `None` when it is too large to hold.
    pub body: Option<Vec<u8>>,
}

#[derive(Debug, PartialEq)]
pub enum Answer {
    Unchanged,
    Changed(Message),
    Abort,
}

struct Held {
    phase: Phase,
    message: Message,
    since: Instant,
    answer: oneshot::Sender<Answer>,
}

#[derive(Default)]
struct State {
    points: Vec<Point>,
    seen: Option<Instant>,
    held: BTreeMap<u64, Held>,
    /// Messages held or having their bodies read for it: each `Place` counts one.
    places: usize,
    next: u64,
}

impl State {
    fn alive(&self) -> bool {
        self.seen.is_some_and(|seen| seen.elapsed() < LEASE)
    }

    fn wants(&self, url: &str, phase: Phase) -> bool {
        self.alive() && self.points.iter().any(|point| point.matches(url, phase))
    }
}

#[derive(Default)]
pub struct Breakpoints(Mutex<State>);

static SHARED: std::sync::LazyLock<Breakpoints> = std::sync::LazyLock::new(Breakpoints::default);

pub fn shared() -> &'static Breakpoints {
    &SHARED
}

/// Takes a message off the list when its wait ends, however it ends: answered, timed out, or
/// dropped because the client went away.
struct Listed<'a>(&'a Breakpoints, u64);

impl Drop for Listed<'_> {
    fn drop(&mut self) {
        self.0 .0.lock().held.remove(&self.1);
    }
}

/// One of the `MAX_HELD` places, taken before the message's body is read: requests that arrive
/// together would all find room if only the ones already waiting counted.
pub struct Place<'a> {
    points: &'a Breakpoints,
    url: String,
    phase: Phase,
}

impl Drop for Place<'_> {
    fn drop(&mut self) {
        self.points.0.lock().places -= 1;
    }
}

impl Place<'_> {
    /// Ends when the message's body is not worth waiting for any longer.
    pub async fn body_given_up(&self) {
        let deadline = tokio::time::Instant::now() + BODY_WAIT;
        while tokio::time::Instant::now() < deadline && self.points.0.lock().wants(&self.url, self.phase) {
            tokio::time::sleep(CHECK).await;
        }
    }

    /// Waits for the answer to `message`.
    pub async fn hold(self, message: Message) -> Answer {
        let (answer, mut answered) = oneshot::channel();
        let id = {
            let mut state = self.points.0.lock();
            if !state.wants(&self.url, self.phase) {
                return Answer::Unchanged;
            }
            state.next += 1;
            let id = state.next;
            state.held.insert(id, Held { phase: self.phase, message, since: Instant::now(), answer });
            id
        };
        let _listed = Listed(self.points, id);
        crate::live::publish("breakpoints", "{}");
        let deadline = tokio::time::Instant::now() + HOLD;
        loop {
            tokio::select! {
                answer = &mut answered => return answer.unwrap_or(Answer::Unchanged),
                () = tokio::time::sleep(CHECK) => {
                    if !self.points.0.lock().alive() || tokio::time::Instant::now() >= deadline {
                        return Answer::Unchanged;
                    }
                }
            }
        }
    }
}

impl Breakpoints {
    /// Whether a message of `url` would be held, were there room.
    pub fn wants(&self, url: &str, phase: Phase) -> bool {
        self.0.lock().wants(url, phase)
    }

    /// A place for a message that is to be held; `None` lets it pass.
    pub fn place(&self, url: &str, phase: Phase) -> Option<Place<'_>> {
        let mut state = self.0.lock();
        if state.places >= MAX_HELD || !state.wants(url, phase) {
            return None;
        }
        state.places += 1;
        Some(Place { points: self, url: url.to_string(), phase })
    }

    /// Replaces the breakpoints; an empty list lets everything held go on.
    pub fn set(&self, json: &[u8]) -> Result<()> {
        #[derive(Deserialize)]
        struct Body {
            points: Vec<Point>,
        }
        let body: Body = serde_json::from_slice(json).context("breakpoints")?;
        if body.points.len() > 100 || body.points.iter().any(|point| point.pattern.is_empty() || point.pattern.len() > 2048) {
            bail!("a breakpoint needs a pattern of 1 to 2048 characters, and there may be 100");
        }
        let mut state = self.0.lock();
        state.points = body.points;
        state.seen = Some(Instant::now());
        if state.points.is_empty() {
            // Their senders dropped, they go on unchanged.
            state.held.clear();
        }
        Ok(())
    }

    /// The breakpoints and what they hold. Reading them is what keeps them.
    pub fn json(&self) -> String {
        let mut state = self.0.lock();
        // A lapsed set stays lapsed: what the reader sees is that there are none.
        if state.alive() {
            state.seen = Some(Instant::now());
        } else {
            state.points.clear();
        }
        let held: Vec<_> = state
            .held
            .iter()
            .map(|(id, held)| {
                serde_json::json!({
                    "id": id,
                    "phase": if held.phase == Phase::Request { "request" } else { "response" },
                    "method": held.message.method,
                    "url": held.message.url,
                    "status": held.message.status,
                    "headers": held.message.headers,
                    "base64": held.message.body.as_ref().map(|body| base64::engine::general_purpose::STANDARD.encode(body)),
                    "remaining_ms": HOLD.saturating_sub(held.since.elapsed()).as_millis() as u64,
                })
            })
            .collect();
        serde_json::json!({ "points": state.points, "held": held }).to_string()
    }

    /// Lets one message go on: as it was, as `json` changes it, or not at all.
    pub fn answer(&self, id: u64, json: &[u8]) -> Result<bool> {
        #[derive(Deserialize)]
        struct Body {
            action: String,
            method: Option<String>,
            url: Option<String>,
            status: Option<u16>,
            headers: Option<Vec<(String, String)>>,
            base64: Option<String>,
        }
        let body: Body = serde_json::from_slice(json).context("breakpoint answer")?;
        let mut state = self.0.lock();
        let Some(held) = state.held.get(&id) else { return Ok(false) };
        let answer = match body.action.as_str() {
            "abort" => Answer::Abort,
            "continue" => {
                let mut message = held.message.clone();
                message.method = body.method.unwrap_or(message.method);
                message.url = body.url.unwrap_or(message.url);
                message.status = body.status.or(message.status);
                message.headers = body.headers.unwrap_or(message.headers);
                if let Some(text) = body.base64 {
                    message.body = Some(base64::engine::general_purpose::STANDARD.decode(text).context("body")?);
                }
                // Checked while the person can still be told; the message waits on.
                http::Method::from_bytes(message.method.as_bytes()).context("method")?;
                let url: http::Uri = message.url.parse().context("address")?;
                if held.phase == Phase::Request && (!matches!(url.scheme_str(), Some("http" | "https")) || url.host().is_none()) {
                    bail!("an address starts with http:// or https:// and names a host");
                }
                header_map(&message.headers)?;
                if let Some(status) = message.status {
                    // Lower ones are not final answers; a client would wait for another.
                    if !(200..=999).contains(&status) {
                        bail!("a status is 200 to 999");
                    }
                }
                if message == held.message {
                    Answer::Unchanged
                } else {
                    Answer::Changed(message)
                }
            }
            other => bail!("unknown action {other:?}"),
        };
        if let Some(held) = state.held.remove(&id) {
            let _ = held.answer.send(answer);
        }
        Ok(true)
    }
}

/// All of every header: `conns::header_pairs` cuts long values, and these go on to the other side.
pub fn header_list(headers: &http::HeaderMap) -> Vec<(String, String)> {
    headers.iter().map(|(name, value)| (name.to_string(), String::from_utf8_lossy(value.as_bytes()).into_owned())).collect()
}

pub fn header_map(headers: &[(String, String)]) -> Result<http::HeaderMap> {
    let mut map = http::HeaderMap::new();
    for (name, value) in headers {
        let name = http::HeaderName::from_bytes(name.as_bytes()).with_context(|| format!("header name {name:?}"))?;
        map.append(name, http::HeaderValue::from_bytes(value.as_bytes()).context("header value")?);
    }
    Ok(map)
}

/// `original` with what a person changed. A header left alone keeps its bytes: a value that is not
/// UTF-8 was shown to them as text, and that text is not the value.
pub fn edited_headers(original: &http::HeaderMap, edited: &[(String, String)]) -> Result<http::HeaderMap> {
    let shown = header_list(original);
    let mut kept: Vec<_> = shown.iter().zip(original.values()).map(Some).collect();
    let mut map = http::HeaderMap::new();
    for pair in edited {
        let same = kept.iter_mut().find(|slot| slot.is_some_and(|((name, text), _)| name.eq_ignore_ascii_case(&pair.0) && *text == pair.1));
        let value = match same.and_then(Option::take) {
            Some((_, value)) => value.clone(),
            None => http::HeaderValue::from_bytes(pair.1.as_bytes()).context("header value")?,
        };
        map.append(http::HeaderName::from_bytes(pair.0.as_bytes()).context("header name")?, value);
    }
    Ok(map)
}

/// Tests that set the shared breakpoints or network conditions take turns.
#[cfg(test)]
pub(crate) static TURN: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

#[cfg(test)]
mod tests {
    use super::*;

    fn message() -> Message {
        Message { method: "GET".into(), url: "https://a.test/x".into(), status: None, headers: vec![("a".into(), "1".into())], body: Some(b"hi".to_vec()) }
    }

    async fn hold(points: &Breakpoints) -> Answer {
        points.place("https://a.test/x", Phase::Request).unwrap().hold(message()).await
    }

    fn set(points: &Breakpoints) {
        points.set(br#"{"points":[{"pattern":"a.test","request":true}]}"#).unwrap();
    }

    async fn held(points: &Breakpoints) -> u64 {
        loop {
            if let Some(id) = points.0.lock().held.keys().next().copied() {
                return id;
            }
            tokio::task::yield_now().await;
        }
    }

    #[test]
    fn a_pattern_is_a_part_of_the_address_or_all_of_it_with_stars() {
        for (pattern, url, wanted) in [
            ("a.test", "https://a.test/x", true),
            ("https://*.test/*", "https://a.test/x", true),
            ("https://a.test/", "https://b.test/", false),
            ("*x", "https://a.test/xy", false),
            ("https://a*a", "https://a", false),
            ("", "https://a.test/", false),
        ] {
            assert_eq!(matches(pattern, url), wanted, "{pattern} {url}");
        }
    }

    #[tokio::test]
    async fn a_held_message_goes_on_as_it_was_answered() {
        let points = Breakpoints::default();
        assert!(!points.wants("https://a.test/x", Phase::Request), "none set");
        set(&points);
        assert!(points.wants("https://a.test/x", Phase::Request));
        assert!(!points.wants("https://a.test/x", Phase::Response));
        let answer = async {
            let id = held(&points).await;
            assert!(points.answer(id, br#"{"action":"continue","url":"no"}"#).is_err(), "refused, and still held");
            assert!(points.answer(id, br#"{"action":"continue","headers":[["b","2"]],"base64":"eW8="}"#).unwrap());
            assert!(!points.answer(id, br#"{"action":"abort"}"#).unwrap(), "answered once");
        };
        let (got, ()) = tokio::join!(hold(&points), answer);
        assert_eq!(got, Answer::Changed(Message { headers: vec![("b".into(), "2".into())], body: Some(b"yo".to_vec()), ..message() }));
    }

    #[tokio::test]
    async fn nobody_reading_them_lets_everything_go_on() {
        let points = Breakpoints::default();
        set(&points);
        let lapse = async {
            held(&points).await;
            points.0.lock().seen = Instant::now().checked_sub(LEASE);
        };
        let (got, ()) = tokio::join!(hold(&points), lapse);
        assert_eq!(got, Answer::Unchanged);
        assert!(!points.wants("https://a.test/x", Phase::Request));
        assert!(points.json().contains(r#""points":[]"#));
    }

    #[tokio::test(start_paused = true)]
    async fn a_message_waits_two_minutes_at_most() {
        let points = Breakpoints::default();
        set(&points);
        let start = tokio::time::Instant::now();
        assert_eq!(hold(&points).await, Answer::Unchanged);
        assert!((HOLD..HOLD + Duration::from_secs(1)).contains(&start.elapsed()));
        assert!(points.0.lock().held.is_empty());
    }

    #[test]
    fn a_place_is_taken_before_the_body_is_read_and_given_back() {
        let points = Breakpoints::default();
        set(&points);
        let place = || points.place("https://a.test/x", Phase::Request);
        let places: Vec<_> = (0..30).filter_map(|_| place()).collect();
        assert_eq!(places.len(), MAX_HELD);
        drop(places);
        assert!(place().is_some());
        assert_eq!(points.0.lock().places, 0);
    }

    #[test]
    fn only_a_changed_header_is_written_anew() {
        let mut original = http::HeaderMap::new();
        let raw = http::HeaderValue::from_bytes(b"caf\xe9").unwrap();
        original.append("x-raw", raw.clone());
        original.append("x-twice", "1".parse().unwrap());
        original.append("x-twice", "2".parse().unwrap());
        let mut edited = header_list(&original);
        edited[2].1 = "3".into();
        edited.push(("X-New".into(), "é".into()));
        let map = edited_headers(&original, &edited).unwrap();
        assert_eq!(map["x-raw"], raw, "not the text it was shown as");
        assert_eq!(map.get_all("x-twice").iter().collect::<Vec<_>>(), ["1", "3"]);
        assert_eq!(map["x-new"].as_bytes(), "é".as_bytes());
        assert_eq!(map.len(), 4);
    }

    #[tokio::test]
    async fn clearing_them_or_a_client_that_leaves_ends_the_wait() {
        let points = Breakpoints::default();
        set(&points);
        let clear = async {
            held(&points).await;
            points.set(br#"{"points":[]}"#).unwrap();
        };
        let (got, ()) = tokio::join!(hold(&points), clear);
        assert_eq!(got, Answer::Unchanged);
        set(&points);
        let left = tokio::time::timeout(Duration::from_millis(50), hold(&points)).await;
        assert!(left.is_err());
        assert!(points.0.lock().held.is_empty());
    }
}
