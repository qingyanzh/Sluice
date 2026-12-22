//! The whole run's traffic over time, for the activity page's “this run” chart: a fixed number of
//! equal spans whose width doubles as the run grows, so memory and the API answer stay bounded
//! however long the core runs. The spans count the time the sampler ran (awake), as its ticks do.
use parking_lot::Mutex;
use serde::Serialize;
use std::collections::{BTreeMap, VecDeque};

/// At most this many finished spans; at the limit neighbours merge and the width doubles.
const MAX_SPANS: usize = 120;
/// The first width: a chart worth reading a minute into the run.
const FIRST_SPAN_SECS: f64 = 5.0;

/// Bytes moved in one span, in total and by node (only the nodes that moved any).
#[derive(Clone, Debug, Default, PartialEq)]
struct Span {
    time_ms: u64,
    secs: f64,
    up: u64,
    down: u64,
    nodes: BTreeMap<String, (u64, u64)>,
}

impl Span {
    /// Adds the span that follows this one.
    fn absorb(&mut self, next: Span) {
        if self.secs == 0.0 {
            self.time_ms = next.time_ms;
        }
        self.secs += next.secs;
        self.up += next.up;
        self.down += next.down;
        for (node, (up, down)) in next.nodes {
            let entry = self.nodes.entry(node).or_default();
            entry.0 += up;
            entry.1 += down;
        }
    }
}

pub struct RunHistory {
    width: f64,
    done: VecDeque<Span>,
    open: Span,
    last_total: (u64, u64),
    last_node: BTreeMap<String, (u64, u64)>,
}

#[derive(Serialize)]
struct NodeBytes<'a> {
    node: &'a str,
    up: u64,
    down: u64,
}

#[derive(Serialize)]
struct SpanJson<'a> {
    time_ms: u64,
    secs: f64,
    up: u64,
    down: u64,
    nodes: Vec<NodeBytes<'a>>,
}

impl Default for RunHistory {
    fn default() -> Self {
        RunHistory { width: FIRST_SPAN_SECS, done: VecDeque::new(), open: Span::default(), last_total: (0, 0), last_node: BTreeMap::new() }
    }
}

impl RunHistory {
    /// Records what moved since the last call, over `secs` seconds ending at `time_ms`. The
    /// counters start at zero with the core, so the first call counts everything before it.
    pub fn tick(&mut self, time_ms: u64, secs: f64, total: (u64, u64), nodes: &[(String, u64, u64)]) {
        let last = std::mem::replace(&mut self.last_total, total);
        let mut moved = Span {
            time_ms: time_ms.saturating_sub((secs * 1000.0) as u64),
            secs,
            up: total.0.saturating_sub(last.0),
            down: total.1.saturating_sub(last.1),
            nodes: BTreeMap::new(),
        };
        for (node, up, down) in nodes {
            let (pu, pd) = self.last_node.insert(node.clone(), (*up, *down)).unwrap_or((0, 0));
            let (u, d) = (up.saturating_sub(pu), down.saturating_sub(pd));
            if u > 0 || d > 0 {
                moved.nodes.insert(node.clone(), (u, d));
            }
        }
        self.open.absorb(moved);
        // Ticks jitter around a second: half a tick short is this span, not one tick of the next.
        if self.open.secs + secs / 2.0 < self.width {
            return;
        }
        self.done.push_back(std::mem::take(&mut self.open));
        if self.done.len() >= MAX_SPANS {
            let mut merged = VecDeque::with_capacity(MAX_SPANS);
            let mut spans = std::mem::take(&mut self.done).into_iter();
            while let Some(mut first) = spans.next() {
                if let Some(second) = spans.next() {
                    first.absorb(second);
                }
                merged.push_back(first);
            }
            self.done = merged;
            self.width *= 2.0;
        }
    }

    /// `[{time_ms, secs, up, down, nodes: [{node, up, down}]}]`, oldest first, bytes per span;
    /// the last one is still filling.
    pub fn json(&self) -> serde_json::Value {
        let spans: Vec<SpanJson> = self
            .done
            .iter()
            .chain((self.open.secs > 0.0).then_some(&self.open))
            .map(|s| SpanJson {
                time_ms: s.time_ms,
                secs: s.secs,
                up: s.up,
                down: s.down,
                nodes: s.nodes.iter().map(|(node, (up, down))| NodeBytes { node, up: *up, down: *down }).collect(),
            })
            .collect();
        serde_json::to_value(spans).expect("run history serializes")
    }
}

static RUN: Mutex<Option<RunHistory>> = Mutex::new(None);

pub(super) fn record(time_ms: u64, secs: f64, total: (u64, u64), nodes: &[(String, u64, u64)]) {
    RUN.lock().get_or_insert_with(RunHistory::default).tick(time_ms, secs, total, nodes);
}

/// The run so far (`RunHistory::json`); empty before the first tick.
pub fn json() -> serde_json::Value {
    RUN.lock().as_ref().map_or_else(|| serde_json::Value::Array(vec![]), RunHistory::json)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sum(spans: &serde_json::Value, key: &str) -> u64 {
        spans.as_array().unwrap().iter().map(|s| s[key].as_u64().unwrap()).sum()
    }

    #[test]
    fn spans_add_up_to_the_run_however_long_it_is() {
        let mut run = RunHistory::default();
        // Three hours, a tick a second: A moves in the first hour only, B always.
        let (mut a, mut b) = (0u64, 0u64);
        for second in 1..=10_800u64 {
            if second <= 3_600 {
                a += 1_000;
            }
            b += 10;
            run.tick(second * 1000, 1.0, (0, a + b), &[("A".into(), 0, a), ("B".into(), 0, b)]);
        }
        let spans = run.json();
        let list = spans.as_array().unwrap();
        assert!(list.len() <= MAX_SPANS && list.len() >= MAX_SPANS / 2, "{} spans", list.len());
        assert_eq!(sum(&spans, "down"), a + b, "nothing lost as spans merge");
        assert_eq!(list.iter().map(|s| s["secs"].as_f64().unwrap()).sum::<f64>(), 10_800.0);
        assert_eq!(list[0]["time_ms"], 0, "the first span starts with the run");
        assert_eq!(list[0]["nodes"].as_array().unwrap().len(), 2);
        let last = list.last().unwrap()["nodes"].as_array().unwrap();
        assert_eq!((last.len(), last[0]["node"].as_str()), (1, Some("B")), "a node that moved nothing is not listed");
    }

    #[test]
    fn the_first_minute_already_has_a_shape() {
        let mut run = RunHistory::default();
        assert_eq!(run.json().as_array().unwrap().len(), 0);
        for second in 1..=60u64 {
            // Late and early ticks: a span still holds five of them.
            let secs = if second % 2 == 0 { 1.02 } else { 0.98 };
            run.tick(second * 1000, secs, (second, second * 2), &[]);
        }
        let spans = run.json();
        assert_eq!(spans.as_array().unwrap().len(), 12);
        assert_eq!((sum(&spans, "up"), sum(&spans, "down")), (60, 120));
    }
}
