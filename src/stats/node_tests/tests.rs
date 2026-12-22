use super::*;
use std::sync::atomic::{AtomicU64, Ordering};

/// A clock tests move by hand; starts well past the retention so nothing expires by accident.
fn clock(at: u64) -> (Clock, Arc<AtomicU64>) {
    let now = Arc::new(AtomicU64::new(at));
    let read = now.clone();
    (Arc::new(move || read.load(Ordering::SeqCst)), now)
}

const NOW: u64 = 100 * 24 * 3600 * 1000;
const HOUR: u64 = 3600 * 1000;

fn fresh() -> History {
    History::new(clock(NOW).0)
}

fn record(node: &str, time_ms: u64, rtt: Option<u64>) -> Record {
    Record {
        time_ms,
        node: node.into(),
        identity: Some(format!("ss|{node}.example|1")),
        source: Source::Background,
        test_url: "http://test.invalid/".into(),
        outbound: Some(node.into()),
        ok: rtt.is_some(),
        connect_ms: rtt.map(|_| 10),
        first_response_ms: rtt.map(|_| 30),
        rtt_ms: rtt,
        rtt_unavailable: None,
        error: rtt.is_none().then(|| "refused".into()),
    }
}

fn scratch(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("sluice-node-tests-{tag}-{}-{}", std::process::id(), rand::random::<u64>()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

#[test]
fn repeated_failures_and_equal_readings_are_each_a_record() {
    let history = fresh();
    for t in 0..3 {
        history.record(record("A", NOW - 10 + t, None));
    }
    for t in 0..2 {
        history.record(record("A", NOW - 5 + t, Some(42)));
    }
    let records = history.query(&[], 0).records;
    assert_eq!(records.len(), 5);
    assert_eq!(records.iter().filter(|r| !r.ok).count(), 3);
    assert_eq!(records.iter().filter(|r| r.rtt_ms == Some(42)).count(), 2);
}

#[test]
fn query_filters_by_node_and_time_oldest_first() {
    let history = fresh();
    history.record(record("B", NOW - 100, Some(1)));
    history.record(record("A", NOW - 300, Some(2)));
    history.record(record("A", NOW - 200, None));
    let all = history.query(&[], 0).records;
    assert_eq!(all.iter().map(|r| (r.node.as_str(), r.time_ms)).collect::<Vec<_>>(), [("A", NOW - 300), ("A", NOW - 200), ("B", NOW - 100)]);
    assert_eq!(history.query(&["A".into()], NOW - 250).records.len(), 1);
    assert_eq!(history.query(&["missing".into()], 0), Span::default());
}

/// The template checks every node twice every five minutes: two weeks of that must still be two
/// weeks, by the hour past the first day.
#[test]
fn two_weeks_of_frequent_tests_stay_two_weeks_by_the_hour() {
    let (clock, now) = clock(NOW - RETENTION_MS + HOUR);
    let history = History::new(clock);
    let mut t = NOW - RETENTION_MS + HOUR;
    let mut tests = 0u64;
    while t < NOW {
        now.store(t, Ordering::SeqCst);
        history.record(record("HK", t, if (t / 150_000).is_multiple_of(10) { None } else { Some(40) }));
        tests += 1;
        t += 150_000;
    }
    now.store(NOW, Ordering::SeqCst);
    let span = history.query(&[], 0);
    let in_hours: u64 = span.hours.iter().map(|h| h.tests).sum();
    assert_eq!(in_hours + span.records.len() as u64, tests, "every test is counted, none dropped");
    assert!(span.records.iter().all(|r| r.time_ms + DETAIL_MS >= NOW), "only the last day test by test");
    assert!(span.hours.first().unwrap().hour_ms + RETENTION_MS < NOW + 2 * HOUR, "back to two weeks");
    let failures: u64 = span.hours.iter().map(|h| h.failures).sum();
    assert!(failures > 0 && span.hours.iter().all(|h| h.rtt_count == h.tests - h.failures && h.rtt_total_ms == 40 * h.rtt_count));
}

#[test]
fn past_a_limit_the_oldest_fold_into_hours_and_past_retention_they_go() {
    let (clock, now) = clock(NOW);
    let history = History::new(clock);
    history.record(record("Old", NOW - RETENTION_MS - HOUR, Some(1)));
    for i in 0..PER_NODE_LIMIT as u64 + 10 {
        history.record(record("Busy", NOW - 100_000 + i, Some(1)));
    }
    let busy = history.query(&["Busy".into()], 0);
    assert_eq!(busy.records.len(), PER_NODE_LIMIT);
    assert_eq!(busy.records[0].time_ms, NOW - 100_000 + 10);
    assert_eq!(busy.hours.iter().map(|h| h.tests).sum::<u64>(), 10, "the ten oldest are in their hour, not lost");
    assert_eq!(history.query(&["Old".into()], 0), Span::default(), "past the retention when recorded");
    // As the clock moves on, the detailed day becomes hours, and hours past two weeks go.
    now.store(NOW + DETAIL_MS + HOUR, Ordering::SeqCst);
    let later = history.query(&["Busy".into()], 0);
    assert!(later.records.is_empty());
    assert_eq!(later.hours.iter().map(|h| h.tests).sum::<u64>(), PER_NODE_LIMIT as u64 + 10);
    now.store(NOW + RETENTION_MS + 2 * HOUR, Ordering::SeqCst);
    assert_eq!(history.query(&["Busy".into()], 0), Span::default());
}

#[test]
fn the_total_limit_folds_the_oldest_records_of_any_node() {
    let history = fresh();
    let nodes = TOTAL_LIMIT / PER_NODE_LIMIT + 1;
    for n in 0..nodes {
        for i in 0..PER_NODE_LIMIT as u64 {
            history.record(record(&format!("N{n}"), NOW - 10_000_000 + (n as u64) * 10_000 + i, Some(1)));
        }
    }
    let span = history.query(&[], 0);
    assert_eq!(span.records.len(), TOTAL_LIMIT);
    assert_eq!(span.hours.iter().map(|h| h.tests).sum::<u64>() as usize, nodes * PER_NODE_LIMIT - TOTAL_LIMIT, "folded, not lost");
    assert!(span.hours.iter().all(|h| h.node == "N0"), "the oldest node's records first");
}

#[test]
fn processes_sharing_the_file_see_each_others_tests() {
    let dir = scratch("shared");
    let file = dir.join(FILE_NAME);
    let (core, cli) = (fresh(), fresh());
    core.attach(file.clone());
    cli.attach(file.clone());
    core.record(record("A", NOW - 2, Some(5)));
    cli.record(record("A", NOW - 1, None));
    // The CLI only appends, and flushes before it exits; the core reads what it appended.
    cli.flush();
    let records = core.query(&[], 0).records;
    assert_eq!(records.len(), 2, "{records:?}");
    // A later core starts from the file; identities come back with the records.
    let later = fresh();
    later.attach(file.clone());
    assert_eq!(later.query(&[], 0).records, records);
    assert_eq!(records[0].identity.as_deref(), Some("ss|A.example|1"));
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_process_that_exits_after_testing_flushes_its_records() {
    let dir = scratch("flush");
    let file = dir.join(FILE_NAME);
    let cli = fresh();
    cli.attach(file.clone());
    for t in 0..50 {
        cli.record(record("A", NOW - 100 + t, Some(1)));
    }
    cli.flush();
    assert_eq!(std::fs::read_to_string(&file).unwrap().lines().count(), 50, "all in the file when flush returns");
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn recording_never_waits_for_the_file_or_a_reader() {
    let dir = scratch("blocked");
    let file = dir.join(FILE_NAME);
    let history = Arc::new(fresh());
    history.attach(file.clone());
    // Another process holds the lock, and a query is stuck behind it: recording still returns at once.
    let held = lock(&file, libc::LOCK_EX).unwrap();
    history.record(record("A", NOW - 1, Some(1)));
    let reader = {
        let history = history.clone();
        std::thread::spawn(move || history.query(&[], 0))
    };
    std::thread::sleep(std::time::Duration::from_millis(50));
    let started = std::time::Instant::now();
    history.record(record("A", NOW, Some(1)));
    assert!(started.elapsed() < std::time::Duration::from_millis(50), "{:?}", started.elapsed());
    drop(held);
    reader.join().unwrap();
    assert_eq!(history.query(&[], 0).records.len(), 2, "written once the lock was free");
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn an_append_after_a_half_written_line_starts_a_line_of_its_own() {
    let dir = scratch("partial");
    let file = dir.join(FILE_NAME);
    let whole = serde_json::to_string(&record("A", NOW - 3, Some(1))).unwrap();
    std::fs::write(&file, format!("not json\n{whole}\n{}", &whole[..10])).unwrap();
    let history = fresh();
    history.attach(file.clone());
    history.record(record("A", NOW - 1, Some(2)));
    let records = history.query(&[], 0).records;
    assert_eq!(records.iter().map(|r| r.rtt_ms).collect::<Vec<_>>(), [Some(1), Some(2)], "the broken lines are skipped, the new one kept");
    let reader = fresh();
    reader.attach(file.clone());
    assert_eq!(reader.query(&[], 0).records.len(), 2);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn the_file_is_rewritten_by_size_into_hours_and_the_detailed_day() {
    let dir = scratch("rewrite");
    let file = dir.join(FILE_NAME);
    // Older than a day (becomes hours) and past retention (goes), big enough to be rewritten.
    let aged = serde_json::to_string(&record("Aged", NOW - 2 * DETAIL_MS, Some(7))).unwrap() + "\n";
    let gone = serde_json::to_string(&record("Gone", NOW - RETENTION_MS - HOUR, Some(1))).unwrap() + "\n";
    let count = REWRITE_BYTES as usize / (aged.len() + gone.len()) + 1;
    std::fs::write(&file, (aged.clone() + &gone).repeat(count)).unwrap();
    let reader = fresh();
    reader.attach(file.clone());
    assert_eq!(reader.query(&["Aged".into()], 0).hours.iter().map(|h| h.tests).sum::<u64>() as usize, count);
    let writer = fresh();
    writer.attach(file.clone());
    writer.record(record("New", NOW, Some(1)));
    let line = serde_json::to_string(&record("New", NOW, Some(1))).unwrap().len() as u64 + 1;
    let size = std::fs::metadata(&file).unwrap().len();
    for _ in 0..size.div_ceil(line) + 10 {
        writer.record(record("New", NOW, Some(1)));
    }
    writer.flush();
    let text = std::fs::read_to_string(&file).unwrap();
    assert!((text.len() as u64) < REWRITE_BYTES, "rewritten to {} bytes", text.len());
    assert!(!text.contains("\"Gone\""));
    assert!(text.contains("\"hour_ms\""), "aged tests kept as their hour");
    // The other process notices the new file and reads it whole: the same counts.
    let again = reader.query(&["Aged".into()], 0);
    assert_eq!(again.hours.iter().map(|h| h.tests).sum::<u64>() as usize, count);
    assert_eq!(again.hours[0].rtt_total_ms as usize, 7 * count);
    assert_eq!(reader.query(&["New".into()], 0).records.len(), PER_NODE_LIMIT);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn only_a_profile_that_exists_gets_a_file() {
    assert_eq!(path_for("/nonexistent/sluice/profile.conf"), None);
    let dir = scratch("profile");
    let profile = dir.join("Default.conf");
    std::fs::write(&profile, "").unwrap();
    assert_eq!(path_for(profile.to_str().unwrap()), Some(dir.join(FILE_NAME)));
    std::fs::remove_dir_all(dir).unwrap();
}
