//! Quality of routed connections, independent of the bounded request log and smart ranking.
use serde::Serialize;
use std::{
    collections::VecDeque,
    sync::Arc,
    time::{Duration, Instant},
};

/// Bands of a real connection's opening time, which runs through the node's handshake and the
/// node reaching the target: a first response, not a round trip. Since 2026-12-11 the app's
/// `LatencyClassification` judges node tests' round trips with bands of its own (100/200), so the
/// two are no longer the same numbers.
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
        while self.samples.front().is_some_and(|s| now.saturating_duration_since(s.at) >= WINDOW) {
            self.samples.pop_front();
        }
    }

    pub fn record(&mut self, now: Instant, connect_ms: Option<u64>, traffic: Arc<crate::conns::Traffic>) {
        self.expire(now);
        self.samples.push_back(Attempt { at: now, connect_ms, traffic });
    }

    pub fn snapshot(&mut self, now: Instant) -> Summary {
        let mut tally = Tally::default();
        tally.add(self, now);
        tally.summary()
    }
}

/// The attempts of one window, or of several together: a median cannot be made from the windows'
/// own medians, so the whole core's summary counts every attempt.
#[derive(Default)]
pub(crate) struct Tally {
    counts: Summary,
    times: Vec<u64>,
}

impl Tally {
    pub fn add(&mut self, window: &mut Window, now: Instant) {
        window.expire(now);
        self.counts.total += window.samples.len() as u64;
        for sample in &window.samples {
            match *sample.traffic.failure.lock() {
                Some(f) if f.stage == crate::connection_failure::Stage::Node => self.counts.node_failures += 1,
                Some(_) => {} // A failed target says nothing about node reliability.
                None => {
                    self.counts.success += 1;
                    if let Some(ms) = sample.connect_ms {
                        self.times.push(ms);
                    }
                }
            }
        }
    }

    pub fn summary(self) -> Summary {
        let Tally { counts: mut result, mut times } = self;
        times.sort_unstable();
        if !times.is_empty() {
            let middle = times.len() / 2;
            result.connect_ms = Some(if times.len() % 2 == 0 { times[middle - 1] as f64 / 2.0 + times[middle] as f64 / 2.0 } else { times[middle] as f64 });
        }
        let count = result.success + result.node_failures;
        result.success_rate = (count > 0).then(|| result.success as f64 / count as f64);
        if count >= MIN_SAMPLES {
            let percent = u128::from(result.success) * 100;
            let count = u128::from(count);
            result.verdict = if percent < count * 90 || result.connect_ms.is_some_and(|ms| ms >= SLOW_MAX_MS as f64) {
                Some("problem")
            } else if percent < count * 98 || result.connect_ms.is_some_and(|ms| ms >= NORMAL_MAX_MS as f64) {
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

/// Consecutive node failures, newest first, that make the exit layer fail (`netstate`): one
/// failed connection can be the node's hiccup, two in a row with no success between are not.
pub(crate) const EXIT_FAILURES: usize = 2;

/// What the newest samples say about one outbound forwarding at all (the exit layer of
/// `netstate`'s path). Target failures say nothing about the node (K4).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ExitOutcome {
    /// No sample, or a single failure with nothing before it.
    Unknown,
    Forwarding,
    /// `EXIT_FAILURES` node failures in a row, with the newest one's code.
    Failing(crate::connection_failure::Code),
}

/// The exit layer's evidence for the fallback route: the node it resolves to now and what was
/// seen of it, passively (`quality`) or by an on-demand check (`exit_check`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ExitReading {
    pub node: Option<String>,
    /// A digest of the node's whole definition (`Router::node_fingerprint`): a reload that
    /// keeps the name but changes the server or its settings is another node to the evidence.
    pub fingerprint: Option<String>,
    pub outcome: ExitOutcome,
    pub checked: bool,
}

impl ExitReading {
    pub fn unknown() -> Self {
        ExitReading { node: None, fingerprint: None, outcome: ExitOutcome::Unknown, checked: false }
    }
}

impl Window {
    /// The newest samples' verdict on forwarding: the newest success wins, `EXIT_FAILURES` node
    /// failures in a row fail. Samples from before `since` (another network) do not count. A
    /// connection counts as forwarding only once data came back: many protocols report "open"
    /// as soon as the request header is written, before the node has forwarded anything.
    pub fn exit_outcome(&mut self, now: Instant, since: Instant) -> ExitOutcome {
        self.expire(now);
        let mut failures = 0;
        let mut newest = None;
        for sample in self.samples.iter().rev().take_while(|s| s.at >= since) {
            match *sample.traffic.failure.lock() {
                Some(f) if f.stage == crate::connection_failure::Stage::Node => {
                    newest.get_or_insert(f.code);
                    failures += 1;
                    if failures >= EXIT_FAILURES {
                        return ExitOutcome::Failing(newest.unwrap());
                    }
                }
                Some(_) => return ExitOutcome::Forwarding,
                None if sample.traffic.down.load(std::sync::atomic::Ordering::Relaxed) > 0 => return ExitOutcome::Forwarding,
                None => {}
            }
        }
        ExitOutcome::Unknown
    }
}

#[cfg(test)]
#[path = "quality_tests.rs"]
mod tests;
