//! Sliding-window rate limits kept in memory. One instance per process: good for a single
//! account server; several instances need a shared store instead.

use std::collections::{HashMap, VecDeque};
use std::sync::Mutex;
use std::time::{Duration, Instant};

#[derive(Default)]
pub struct Limiter {
    hits: Mutex<HashMap<String, Bucket>>,
    last_prune: Mutex<Option<Instant>>,
}

struct Bucket {
    hits: VecDeque<Instant>,
    retention: Duration,
}
const MAX_KEYS: usize = 100_000;

impl Limiter {
    /// Records a hit for `key` if fewer than `max` happened within `window`; otherwise
    /// returns how long until the oldest hit leaves the window.
    pub fn check(&self, key: &str, max: usize, window: Duration) -> Result<(), Duration> {
        self.check_at(key, max, window, Instant::now())
    }

    pub fn check_at(&self, key: &str, max: usize, window: Duration, now: Instant) -> Result<(), Duration> {
        if max == 0 {
            return Err(window);
        }
        let mut hits = self.hits.lock().unwrap_or_else(|e| e.into_inner());
        if !hits.contains_key(key) && hits.len() >= MAX_KEYS {
            // A flood against a full table must not rescan every identity on every request.
            let mut last = self.last_prune.lock().unwrap_or_else(|e| e.into_inner());
            if last.is_none_or(|previous| now.saturating_duration_since(previous) >= Duration::from_secs(1)) {
                hits.retain(|_, bucket| bucket.hits.back().is_some_and(|t| now.saturating_duration_since(*t) < bucket.retention));
                *last = Some(now);
            }
            // Preserve existing limits: evicting live buckets would let a flood
            // of new identities reset another account's daily quota.
            if hits.len() >= MAX_KEYS {
                return Err(window);
            }
        }
        let bucket = hits.entry(key.to_string()).or_insert_with(|| Bucket { hits: VecDeque::new(), retention: window });
        bucket.retention = bucket.retention.max(window);
        let queue = &mut bucket.hits;
        while queue.front().is_some_and(|t| now.duration_since(*t) >= window) {
            queue.pop_front();
        }
        if queue.len() >= max {
            let oldest = *queue.front().expect("non-empty");
            return Err(window.saturating_sub(now.duration_since(oldest)));
        }
        queue.push_back(now);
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
    fn zero_limit_rejects_without_panicking_or_allocating() {
        let limit = Limiter::default();
        assert_eq!(limit.check("disabled", 0, Duration::from_secs(60)), Err(Duration::from_secs(60)));
        assert!(limit.hits.lock().unwrap().is_empty());
    }

    #[test]
    fn identity_flood_is_bounded_and_never_discards_daily_limits() {
        let limit = Limiter::default();
        let now = Instant::now();
        let hour = Duration::from_secs(3600);
        let day = hour * 24;
        limit.check_at("daily", 1, day, now).unwrap();
        for index in 1..MAX_KEYS {
            limit.check_at(&index.to_string(), 1, hour, now).unwrap();
        }
        assert_eq!(limit.check_at("extra", 1, hour, now), Err(hour));
        assert_eq!(limit.hits.lock().unwrap().len(), MAX_KEYS);
        for millis in 1..100 {
            assert_eq!(limit.check_at("extra", 1, hour, now + Duration::from_millis(millis)), Err(hour));
        }
        assert_eq!(*limit.last_prune.lock().unwrap(), Some(now), "a full-table flood gets one scan per second, not one per rejected request");
        limit.check_at("extra", 1, hour, now + hour * 2).unwrap();
        assert_eq!(limit.check_at("daily", 1, day, now + hour * 2), Err(hour * 22));
        assert_eq!(limit.hits.lock().unwrap().len(), 2);
    }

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
