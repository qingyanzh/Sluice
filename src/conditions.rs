//! A slow or failing network for the HTTP requests the core reads, to see how an app copes.
//!
//! As the breakpoints, only while the panel renews it: closed or ended, the network is itself
//! again within `LEASE`. Nothing of this is in the profile.

use std::time::{Duration, Instant};

use anyhow::{bail, Context, Result};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};

const LEASE: Duration = Duration::from_secs(10);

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
}

#[derive(Default)]
pub struct Shaper(Mutex<State>);

static SHARED: std::sync::LazyLock<Shaper> = std::sync::LazyLock::new(Shaper::default);

pub fn shared() -> &'static Shaper {
    &SHARED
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
        *self.0.lock() = State { set, seen: Some(Instant::now()), free: [None; 2] };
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

    /// How long `bytes` going `down` (or up) wait for those before them.
    pub fn wait(&self, down: bool, bytes: usize) -> Duration {
        let mut state = self.0.lock();
        let Some(rate) = state.current().map(|set| if down { set.down } else { set.up }).filter(|rate| *rate > 0) else { return Duration::ZERO };
        let now = Instant::now();
        let start = state.free[usize::from(down)].filter(|free| *free > now).unwrap_or(now);
        let end = start + Duration::from_secs_f64(bytes as f64 / rate as f64);
        state.free[usize::from(down)] = Some(end);
        end - now
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn requests_share_the_bandwidth_and_a_lapsed_set_is_none() {
        let shaper = Shaper::default();
        assert_eq!(shaper.wait(true, 1 << 20), Duration::ZERO);
        shaper.set(br#"{"pattern":"a.test","down":1000,"latency_ms":5}"#).unwrap();
        assert!(shaper.for_url("https://a.test/").is_some() && shaper.for_url("https://b.test/").is_none());
        let (first, second) = (shaper.wait(true, 500), shaper.wait(true, 500));
        assert!((0.45..0.55).contains(&first.as_secs_f64()) && (0.9..1.05).contains(&second.as_secs_f64()), "{first:?} {second:?}");
        assert_eq!(shaper.wait(false, 500), Duration::ZERO, "no limit upwards");
        shaper.0.lock().seen = Instant::now().checked_sub(LEASE);
        assert!(shaper.for_url("https://a.test/").is_none());
        assert_eq!((shaper.wait(true, 500), shaper.json().as_str()), (Duration::ZERO, "null"));
    }

    #[test]
    fn what_makes_no_sense_is_refused() {
        let shaper = Shaper::default();
        for json in [r#"{"latency_ms":60001}"#, r#"{"fail_percent":101}"#, "x"] {
            assert!(shaper.set(json.as_bytes()).is_err(), "{json}");
        }
        shaper.set(b"null").unwrap();
    }
}
