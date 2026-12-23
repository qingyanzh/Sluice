//! A slow or failing network for the HTTP requests the core reads, to see how an app copes.
//!
//! As the breakpoints, only while the panel renews it: closed or ended, the network is itself
//! again within `LEASE`. Nothing of this is in the profile.

use std::time::{Duration, Instant};

use anyhow::{bail, Context, Result};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};

const LEASE: Duration = Duration::from_secs(10);
/// The slowest that can be set, in bytes a second: below it nothing loads at all.
const SLOWEST: u64 = 100;
/// How often something that waits looks whether it still has to.
const CHECK: Duration = Duration::from_millis(250);
/// A second's bytes go in this many parts, so that one large frame neither waits for all of itself
/// nor keeps the other requests waiting.
const PARTS: u64 = 8;

#[derive(Clone, Default, PartialEq, Debug, Serialize, Deserialize)]
pub struct Conditions {
    /// Only addresses that contain this; all of them when empty.
    #[serde(default)]
    pub pattern: String,
    /// Before a request goes out.
    #[serde(default)]
    pub latency_ms: u64,
    /// Bytes a second for all requests together; 0 is no limit.
    #[serde(default)]
    pub down: u64,
    #[serde(default)]
    pub up: u64,
    /// Of a hundred requests, how many fail.
    #[serde(default)]
    pub fail_percent: u8,
}

#[derive(Default)]
struct State {
    set: Option<Conditions>,
    seen: Option<Instant>,
    /// When each direction is free again.
    free: [Option<Instant>; 2],
    /// Counts the times they were set: a wait belongs to the ones it began under.
    version: u64,
}

#[derive(Default)]
pub struct Shaper(Mutex<State>);

static SHARED: std::sync::LazyLock<Shaper> = std::sync::LazyLock::new(Shaper::default);

pub fn shared() -> &'static Shaper {
    &SHARED
}

#[derive(Clone, Copy, Debug)]
pub struct Wait {
    until: Instant,
    version: u64,
}

impl State {
    fn current(&self) -> Option<&Conditions> {
        self.set.as_ref().filter(|_| self.seen.is_some_and(|seen| seen.elapsed() < LEASE))
    }
}

impl Shaper {
    /// Sets them, or with `null` ends them.
    pub fn set(&self, json: &[u8]) -> Result<()> {
        let set: Option<Conditions> = serde_json::from_slice(json).context("network conditions")?;
        if set.as_ref().is_some_and(|set| set.latency_ms > 60_000 || set.fail_percent > 100 || set.pattern.len() > 2048) {
            bail!("latency is at most 60 s, and failures at most 100 percent");
        }
        if set.as_ref().is_some_and(|set| [set.down, set.up].iter().any(|rate| (1..SLOWEST).contains(rate))) {
            bail!("a speed is at least {SLOWEST} bytes a second, or 0 for no limit");
        }
        let mut state = self.0.lock();
        *state = State { set, seen: Some(Instant::now()), free: [None; 2], version: state.version + 1 };
        Ok(())
    }

    /// What is set. Reading it is what keeps it.
    pub fn json(&self) -> String {
        let mut state = self.0.lock();
        if state.current().is_some() {
            state.seen = Some(Instant::now());
        } else {
            state.set = None;
        }
        serde_json::to_string(&state.set).unwrap_or_else(|_| "null".into())
    }

    /// What `url` is to go through, if anything.
    pub fn for_url(&self, url: &str) -> Option<Conditions> {
        self.0.lock().current().filter(|set| url.contains(&set.pattern)).cloned()
    }

    /// The next part of `bytes` going `down` (or up), and its wait for those before it; `None`
    /// when there is no limit.
    pub fn turn(&self, down: bool, bytes: usize) -> Option<(usize, Wait)> {
        let mut state = self.0.lock();
        let rate = state.current().map(|set| if down { set.down } else { set.up }).filter(|rate| *rate > 0)?;
        let part = bytes.min((rate / PARTS).max(1) as usize);
        let now = Instant::now();
        let start = state.free[usize::from(down)].filter(|free| *free > now).unwrap_or(now);
        let until = start + Duration::from_secs_f64(part as f64 / rate as f64);
        state.free[usize::from(down)] = Some(until);
        Some((part, Wait { until, version: state.version }))
    }

    /// `delay` from now, under the conditions as they are.
    pub fn delay(&self, delay: Duration) -> Wait {
        Wait { until: Instant::now() + delay, version: self.0.lock().version }
    }

    /// How long to sleep before asking again; `None` when `wait` is over, by its time or because
    /// its conditions are.
    pub fn left(&self, wait: Wait) -> Option<Duration> {
        let state = self.0.lock();
        let left = wait.until.saturating_duration_since(Instant::now());
        (!left.is_zero() && state.version == wait.version && state.current().is_some()).then(|| left.min(CHECK))
    }

    pub async fn sleep(&self, wait: Wait) {
        while let Some(left) = self.left(wait) {
            tokio::time::sleep(left).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn requests_share_the_bandwidth_and_a_lapsed_set_is_none() {
        let shaper = Shaper::default();
        assert!(shaper.turn(true, 1 << 20).is_none());
        shaper.set(br#"{"pattern":"a.test","down":1000,"latency_ms":5}"#).unwrap();
        assert!(shaper.for_url("https://a.test/").is_some() && shaper.for_url("https://b.test/").is_none());
        let start = Instant::now();
        let mut turn = || shaper.turn(true, 500).unwrap();
        let ((first, one), (second, two)) = (turn(), turn());
        assert_eq!((first, second), (125, 125), "an eighth of a second's worth at a time");
        let (one, two) = ((one.until - start).as_secs_f64(), (two.until - start).as_secs_f64());
        assert!((0.12..0.2).contains(&one) && (0.24..0.33).contains(&two), "{one} {two}");
        assert!(shaper.turn(false, 500).is_none(), "no limit upwards");
        let waiting = shaper.delay(Duration::from_secs(60));
        assert_eq!(shaper.left(waiting), Some(CHECK));
        shaper.0.lock().seen = Instant::now().checked_sub(LEASE);
        assert!(shaper.for_url("https://a.test/").is_none());
        assert!(shaper.left(waiting).is_none() && shaper.turn(true, 500).is_none());
        assert_eq!(shaper.json(), "null");
        shaper.set(br#"{"down":1000}"#).unwrap();
        assert!(shaper.left(waiting).is_none(), "set again: that wait was under other conditions");
    }

    #[test]
    fn what_makes_no_sense_is_refused() {
        let shaper = Shaper::default();
        for json in [r#"{"latency_ms":60001}"#, r#"{"fail_percent":101}"#, r#"{"down":1}"#, r#"{"up":99}"#, "x"] {
            assert!(shaper.set(json.as_bytes()).is_err(), "{json}");
        }
        shaper.set(b"null").unwrap();
    }
}
