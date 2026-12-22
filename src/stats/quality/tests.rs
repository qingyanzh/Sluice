use super::*;
use crate::connection_failure::{Code, Failure, Stage};

fn traffic(stage: Option<Stage>) -> Arc<crate::conns::Traffic> {
    let traffic = Arc::new(crate::conns::Traffic::default());
    *traffic.failure.lock() = stage.map(|stage| Failure::new(Code::Refused, stage));
    traffic
}

fn summary(success: usize, failed: usize, ms: Option<u64>) -> Summary {
    let now = Instant::now();
    let mut window = Window::default();
    for _ in 0..success {
        window.record(now, ms, traffic(None));
    }
    for _ in 0..failed {
        window.record(now, None, traffic(Some(Stage::Node)));
    }
    window.snapshot(now)
}

#[test]
fn k1_sample_rate_and_latency_boundaries() {
    assert_eq!(summary(0, 0, None).verdict, None);
    assert_eq!(summary(9, 0, Some(1)).verdict, None);
    for (ok, failed, ms, verdict) in [
        (10, 0, 299, "ok"),
        (98, 2, 299, "ok"),
        (97, 3, 299, "attention"),
        (90, 10, 299, "attention"),
        (89, 11, 299, "problem"),
        (0, 10, 0, "problem"),
        (10, 0, 300, "attention"),
        (10, 0, 499, "attention"),
        (10, 0, 500, "problem"),
        (98, 2, 500, "problem"),
        (89, 11, 1, "problem"),
    ] {
        assert_eq!(summary(ok, failed, Some(ms)).verdict, Some(verdict), "{ok}/{failed}/{ms}");
    }
    assert_eq!(summary(10, 0, None).verdict, None, "missing timing cannot certify normal");
    assert_eq!(summary(9, 1, None).verdict, Some("attention"));
}

#[test]
fn k1_median_excludes_failed_handshakes_and_uses_middle_pair() {
    let now = Instant::now();
    let mut window = Window::default();
    for ms in [700, 100, 400] {
        window.record(now, Some(ms), traffic(None));
    }
    assert_eq!(window.snapshot(now).connect_ms, Some(400.0));
    window.record(now, Some(101), traffic(None));
    assert_eq!(window.snapshot(now).connect_ms, Some(250.5));
    window.record(now, Some(99999), traffic(Some(Stage::Node)));
    window.record(now, Some(99999), traffic(Some(Stage::Target)));
    let s = window.snapshot(now);
    assert_eq!((s.total, s.success, s.node_failures), (6, 4, 1));
    assert_eq!(s.connect_ms, Some(250.5));
    assert_eq!(s.success_rate, Some(0.8));
}

#[test]
fn k1_later_io_failure_revises_success_without_double_counting() {
    let now = Instant::now();
    let mut window = Window::default();
    let connection = traffic(None);
    window.record(now, Some(10), connection.clone());
    assert_eq!(window.snapshot(now).success, 1);
    *connection.failure.lock() = Some(Failure::new(Code::Timeout, Stage::Node));
    let s = window.snapshot(now);
    assert_eq!((s.total, s.success, s.node_failures, s.connect_ms), (1, 0, 1, None));
    *connection.failure.lock() = Some(Failure::new(Code::Tls, Stage::Target));
    let s = window.snapshot(now);
    assert_eq!((s.total, s.success, s.node_failures, s.success_rate), (1, 0, 0, None));
}

#[test]
fn k1_target_only_samples_do_not_satisfy_minimum_or_improve_rate() {
    let now = Instant::now();
    let mut window = Window::default();
    for _ in 0..100 {
        window.record(now, None, traffic(Some(Stage::Target)));
    }
    for _ in 0..9 {
        window.record(now, Some(1), traffic(None));
    }
    assert_eq!(window.snapshot(now).verdict, None);
    window.record(now, None, traffic(Some(Stage::Node)));
    let s = window.snapshot(now);
    assert_eq!((s.total, s.success, s.node_failures, s.success_rate, s.verdict), (110, 9, 1, Some(0.9), Some("attention")));
}

#[test]
fn k1_five_minute_window_expires_on_read_and_on_record() {
    let now = Instant::now();
    let mut window = Window::default();
    for _ in 0..10 {
        window.record(now, Some(1), traffic(None));
    }
    assert_eq!(window.snapshot(now + Duration::from_millis(299999)).total, 10);
    assert_eq!(window.snapshot(now + Duration::from_secs(300)).total, 0);
    assert!(window.samples.is_empty());
    window.record(now, Some(1), traffic(None));
    window.record(now + Duration::from_secs(301), Some(1), traffic(None));
    assert_eq!(window.samples.len(), 1);
    assert_eq!(window.snapshot(now + Duration::from_secs(601)).verdict, None);
    assert!(window.samples.is_empty());
}

#[test]
fn k1_quality_bands_are_first_responses_not_the_apps_round_trip_bands() {
    // The app's classification is of node tests' round trips; these are real connections'
    // opening times. Each owns its numbers; this keeps either from being "aligned" to the other.
    assert_eq!((NORMAL_MAX_MS, SLOW_MAX_MS), (300, 500));
    let swift = include_str!("../../../apps/macos/Sources/SluiceMenuKit/LatencyClassification.swift");
    assert!(swift.contains("case .some(0..<100): self = .good") && swift.contains("case .some(100..<200): self = .ok"));
}

#[test]
fn k1_window_keeps_more_samples_than_the_connection_log_holds() {
    // The window is its own store: more than the 500 finished records the connection log
    // keeps are all counted, so the quality never shrinks when the log rolls over.
    let summary = summary(510, 0, Some(100));
    assert_eq!((summary.total, summary.success), (510, 510));
    assert_eq!(summary.verdict, Some("ok"));
}

#[test]
fn exit_outcome_follows_the_newest_samples() {
    let since = Instant::now();
    let now = since + Duration::from_secs(1);
    let mut window = Window::default();
    assert_eq!(window.exit_outcome(now, since), ExitOutcome::Unknown, "idle: no evidence");
    window.record(now, None, traffic(Some(Stage::Node)));
    assert_eq!(window.exit_outcome(now, since), ExitOutcome::Unknown, "one failure alone is not a verdict");
    window.record(now, None, traffic(Some(Stage::Node)));
    assert_eq!(window.exit_outcome(now, since), ExitOutcome::Failing(Code::Refused));
    window.record(now, Some(20), answered());
    assert_eq!(window.exit_outcome(now, since), ExitOutcome::Forwarding, "a success after failures recovers at once");
    window.record(now, None, traffic(Some(Stage::Node)));
    assert_eq!(window.exit_outcome(now, since), ExitOutcome::Forwarding, "one failure after a success is a hiccup");
    window.record(now, None, traffic(Some(Stage::Target)));
    assert_eq!(window.exit_outcome(now, since), ExitOutcome::Forwarding, "a failed site says nothing about the node");
    assert_eq!(window.exit_outcome(now + WINDOW, since), ExitOutcome::Unknown, "old samples expire");
    window.record(now, Some(20), answered());
    assert_eq!(window.exit_outcome(now, now + Duration::from_secs(1)), ExitOutcome::Unknown, "evidence from before this network does not count");
    let mut quiet = Window::default();
    quiet.record(now, None, traffic(Some(Stage::Node)));
    quiet.record(now, None, traffic(Some(Stage::Node)));
    quiet.record(now, Some(20), traffic(None));
    assert_eq!(quiet.exit_outcome(now, since), ExitOutcome::Failing(Code::Refused), "opened but nothing back yet is not forwarding");
}

fn answered() -> Arc<crate::conns::Traffic> {
    let traffic = traffic(None);
    traffic.down.store(1, std::sync::atomic::Ordering::Relaxed);
    traffic
}

/// The whole core's median is over every attempt: 100 and 100, 100, 900 give 100, not the mean
/// or the median of the two windows' own medians.
#[test]
fn the_total_counts_every_window_together() {
    let now = Instant::now();
    let (mut a, mut b) = (Window::default(), Window::default());
    a.record(now, Some(900), traffic(None));
    for _ in 0..3 {
        b.record(now, Some(100), traffic(None));
    }
    b.record(now, None, traffic(Some(Stage::Node)));
    b.record(now, None, traffic(Some(Stage::Target)));
    let mut tally = Tally::default();
    tally.add(&mut a, now);
    tally.add(&mut b, now);
    let all = tally.summary();
    assert_eq!((all.total, all.success, all.node_failures), (6, 4, 1));
    assert_eq!(all.connect_ms, Some(100.0));
    assert_eq!(all.success_rate, Some(0.8));
}
