//! Sliding-window rate limits kept in memory. One instance per process: good for a single
//! account server; several instances need a shared store instead.

use std::collections::{HashMap, VecDeque};
use std::sync::Mutex;
use std::time::{Duration, Instant};

#[derive(Default)]
pub struct Limiter {
    hits: Mutex<HashMap<String, VecDeque<Instant>>>,
}

impl Limiter {
    /// Records a hit for `key` if fewer than `max` happened within `window`; otherwise
    /// returns how long until the oldest hit leaves the window.
    pub fn check(&self, key: &str, max: usize, window: Duration) -> Result<(), Duration> {
        self.check_at(key, max, window, Instant::now())
    }

    pub fn check_at(&self, key: &str, max: usize, window: Duration, now: Instant) -> Result<(), Duration> {
        let mut hits = self.hits.lock().unwrap_or_else(|e| e.into_inner());
        let queue = hits.entry(key.to_string()).or_default();
        while queue.front().is_some_and(|t| now.duration_since(*t) >= window) {
            queue.pop_front();
        }
        if queue.len() >= max {
            let oldest = *queue.front().expect("non-empty");
            return Err(window.saturating_sub(now.duration_since(oldest)));
        }
        queue.push_back(now);
        // Keep the map from growing without bound.
        if hits.len() > 100_000 {
            hits.retain(|_, q| q.back().is_some_and(|t| now.duration_since(*t) < Duration::from_secs(3600)));
        }
        Ok(())
    }

    /// Forgets a key (for example after a successful sign-in).
    pub fn reset(&self, key: &str) {
        self.hits.lock().unwrap_or_else(|e| e.into_inner()).remove(key);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allows_up_to_max_then_waits_for_the_window() {
        let l = Limiter::default();
        let t = Instant::now();
        let w = Duration::from_secs(60);
        assert!(l.check_at("a", 2, w, t).is_ok());
        assert!(l.check_at("a", 2, w, t + Duration::from_secs(10)).is_ok());
        assert_eq!(l.check_at("a", 2, w, t + Duration::from_secs(20)), Err(Duration::from_secs(40)));
        assert!(l.check_at("b", 2, w, t).is_ok());
        assert!(l.check_at("a", 2, w, t + Duration::from_secs(61)).is_ok());
        l.reset("a");
        assert!(l.check_at("a", 1, w, t + Duration::from_secs(62)).is_ok());
    }
}
