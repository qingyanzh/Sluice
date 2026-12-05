//! Quality of routed connections, independent of the bounded request log and smart ranking.
use serde::Serialize;
use std::{
    collections::VecDeque,
    sync::Arc,
    time::{Duration, Instant},
};

/// Same boundaries as SluiceMenuKit's LatencyClassification (checked from its source).
const NORMAL_MAX_MS: u64 = 300;
const SLOW_MAX_MS: u64 = 500;
const WINDOW: Duration = Duration::from_secs(5 * 60);
const MIN_SAMPLES: u64 = 10;

/// A monotonic clock that also advances while the Mac sleeps.
pub(crate) fn now() -> Instant {
    Instant::now() + crate::netstate::asleep_so_far()
}

#[derive(Default)]
pub(crate) struct Window {
    samples: VecDeque<Attempt>,
}

struct Attempt {
    at: Instant,
    connect_ms: Option<u64>,
    traffic: Arc<crate::conns::Traffic>,
}

#[derive(Default, Serialize)]
pub(crate) struct Summary {
    pub total: u64,
    pub success: u64,
    pub node_failures: u64,
    pub success_rate: Option<f64>,
    /// Median successful opening time, including proxy handshakes; null if unmeasured.
    pub connect_ms: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub verdict: Option<&'static str>,
}

impl Window {
    fn expire(&mut self, now: Instant) {
        while self
            .samples
            .front()
            .is_some_and(|s| now.saturating_duration_since(s.at) >= WINDOW)
        {
            self.samples.pop_front();
        }
    }

    pub fn record(
        &mut self,
        now: Instant,
        connect_ms: Option<u64>,
        traffic: Arc<crate::conns::Traffic>,
    ) {
        self.expire(now);
        self.samples.push_back(Attempt {
            at: now,
            connect_ms,
            traffic,
        });
    }

    pub fn snapshot(&mut self, now: Instant) -> Summary {
        self.expire(now);
        let mut result = Summary {
            total: self.samples.len() as u64,
            ..Default::default()
        };
        let mut times = Vec::new();
        for sample in &self.samples {
            match *sample.traffic.failure.lock() {
                Some(f) if f.stage == crate::connection_failure::Stage::Node => {
                    result.node_failures += 1
                }
                Some(_) => {} // A failed target says nothing about node reliability.
                None => {
                    result.success += 1;
                    if let Some(ms) = sample.connect_ms {
                        times.push(ms);
                    }
                }
            }
        }
        times.sort_unstable();
        if !times.is_empty() {
            let middle = times.len() / 2;
            result.connect_ms = Some(if times.len() % 2 == 0 {
                times[middle - 1] as f64 / 2.0 + times[middle] as f64 / 2.0
            } else {
                times[middle] as f64
            });
        }
        let count = result.success + result.node_failures;
        result.success_rate = (count > 0).then(|| result.success as f64 / count as f64);
        if count >= MIN_SAMPLES {
            let percent = u128::from(result.success) * 100;
            let count = u128::from(count);
            result.verdict = if percent < count * 90
                || result.connect_ms.is_some_and(|ms| ms >= SLOW_MAX_MS as f64)
            {
                Some("problem")
            } else if percent < count * 98
                || result
                    .connect_ms
                    .is_some_and(|ms| ms >= NORMAL_MAX_MS as f64)
            {
                Some("attention")
            } else if result.connect_ms.is_some() {
                Some("ok")
            } else {
                None
            };
        }
        result
    }
}

#[cfg(test)]
#[path = "quality_tests.rs"]
mod tests;
