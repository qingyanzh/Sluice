use super::*;
use std::sync::atomic::{AtomicU64, Ordering};

/// A clock tests move by hand; starts well past the retention so nothing expires by accident.
fn clock(at: u64) -> (Clock, Arc<AtomicU64>) {
    let now = Arc::new(AtomicU64::new(at));
    let read = now.clone();
    (Arc::new(move || read.load(Ordering::SeqCst)), now)
}

const NOW: u64 = 100 * 24 * 3600 * 1000;

fn fresh() -> History { History::new(clock(NOW).0) }

fn record(node: &str, time_ms: u64, rtt: Option<u64>) -> Record {
    Record {
        time_ms, node: node.into(), identity: Some(format!("ss|{node}.example|1")), source: Source::Background,
        test_url: "http://test.invalid/".into(), outbound: Some(node.into()), ok: rtt.is_some(),
        connect_ms: rtt.map(|_| 10), first_response_ms: rtt.map(|_| 30), rtt_ms: rtt, rtt_unavailable: None,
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
    for t in 0..3 { history.record(record("A", NOW - 10 + t, None)); }
    for t in 0..2 { history.record(record("A", NOW - 5 + t, Some(42))); }
    let records = history.query(&[], 0);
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
    let all = history.query(&[], 0);
    assert_eq!(all.iter().map(|r| (r.node.as_str(), r.time_ms)).collect::<Vec<_>>(), [("A", NOW - 300), ("A", NOW - 200), ("B", NOW - 100)]);
    assert_eq!(history.query(&["A".into()], NOW - 250).len(), 1);
    assert!(history.query(&["missing".into()], 0).is_empty());
}

#[test]
fn retention_follows_the_clock_and_each_node_keeps_its_limit() {
    let (clock, now) = clock(NOW);
    let history = History::new(clock);
    history.record(record("Old", NOW - RETENTION_MS - 1, Some(1)));
    history.record(record("Edge", NOW - RETENTION_MS + 1000, Some(1)));
    for i in 0..PER_NODE_LIMIT as u64 + 10 { history.record(record("Busy", NOW - 100_000 + i, Some(1))); }
    let busy = history.query(&["Busy".into()], 0);
    assert_eq!(busy.len(), PER_NODE_LIMIT);
    assert_eq!(busy[0].time_ms, NOW - 100_000 + 10, "the oldest go first");
    assert!(history.query(&["Old".into()], 0).is_empty(), "past the retention when recorded");
    assert_eq!(history.query(&["Edge".into()], 0).len(), 1);
    now.store(NOW + 2000, Ordering::SeqCst);
    assert!(history.query(&["Edge".into()], 0).is_empty(), "past the retention as the clock moves on");
    // A record from a clock that ran ahead is kept, not taken as the new now.
    history.record(record("Ahead", NOW + 30 * 24 * 3600 * 1000, Some(1)));
    assert_eq!(history.query(&["Busy".into()], 0).len(), PER_NODE_LIMIT, "others are not expired by it");
}

#[test]
fn the_total_limit_drops_the_oldest_records_of_any_node() {
    let history = fresh();
    let nodes = TOTAL_LIMIT / PER_NODE_LIMIT + 1;
    for n in 0..nodes {
        for i in 0..PER_NODE_LIMIT as u64 { history.record(record(&format!("N{n}"), NOW - 10_000_000 + (n as u64) * 10_000 + i, Some(1))); }
    }
    assert_eq!(history.query(&[], 0).len(), TOTAL_LIMIT);
    assert!(history.query(&["N0".into()], 0).len() < PER_NODE_LIMIT, "the oldest node lost records first");
    assert_eq!(history.query(&[format!("N{}", nodes - 1)], 0).len(), PER_NODE_LIMIT);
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
    // The CLI only appends; the core reads what it appended.
    let records = core.query(&[], 0);
    assert_eq!(records.len(), 2, "{records:?}");
    // A later core starts from the file; identities come back with the records.
    let later = fresh();
    later.attach(file.clone());
    assert_eq!(later.query(&[], 0), records);
    assert_eq!(records[0].identity.as_deref(), Some("ss|A.example|1"));
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn recording_never_waits_for_the_file() {
    let dir = scratch("blocked");
    let file = dir.join(FILE_NAME);
    let history = fresh();
    history.attach(file.clone());
    // Another process holds the lock: the record call still returns at once.
    let held = lock(&file, libc::LOCK_EX).unwrap();
    let started = std::time::Instant::now();
    history.record(record("A", NOW, Some(1)));
    assert!(started.elapsed() < std::time::Duration::from_millis(200), "{:?}", started.elapsed());
    drop(held);
    assert_eq!(history.query(&[], 0).len(), 1, "written once the lock was free");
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
    let records = history.query(&[], 0);
    assert_eq!(records.iter().map(|r| r.rtt_ms).collect::<Vec<_>>(), [Some(1), Some(2)], "the broken lines are skipped, the new one kept");
    // Another reader that had read up to the half line still finds the new record.
    let reader = fresh();
    reader.attach(file.clone());
    assert_eq!(reader.query(&[], 0).len(), 2);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn the_file_is_rewritten_by_size_without_expired_records() {
    let dir = scratch("rewrite");
    let file = dir.join(FILE_NAME);
    // An expired history big enough to be rewritten at the next append.
    let old = serde_json::to_string(&record("Old", NOW - RETENTION_MS - 1, Some(1))).unwrap() + "\n";
    std::fs::write(&file, old.repeat((REWRITE_BYTES as usize / old.len()) + 1)).unwrap();
    let reader = fresh();
    reader.attach(file.clone());
    assert!(reader.query(&[], 0).is_empty());
    let writer = fresh();
    writer.attach(file.clone());
    writer.record(record("New", NOW, Some(1)));
    // The writer's first append only learns the size; the file is rewritten once it has doubled.
    let line = serde_json::to_string(&record("New", NOW, Some(1))).unwrap().len() as u64 + 1;
    let size = std::fs::metadata(&file).unwrap().len();
    for _ in 0..size.div_ceil(line) + 10 { writer.record(record("New", NOW, Some(1))); }
    writer.query(&[], 0);
    let after = std::fs::metadata(&file).unwrap().len();
    assert!(after < REWRITE_BYTES, "rewritten to {after} bytes");
    assert!(!std::fs::read_to_string(&file).unwrap().contains("\"Old\""));
    // The other process notices the new file and reads it whole.
    assert_eq!(reader.query(&["New".into()], 0).len(), PER_NODE_LIMIT);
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
