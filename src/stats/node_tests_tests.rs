use super::*;

fn record(node: &str, time_ms: u64, rtt: Option<u64>) -> Record {
    Record {
        time_ms, node: node.into(), source: Source::Background, test_url: "http://test.invalid/".into(),
        outbound: Some(node.into()), ok: rtt.is_some(), connect_ms: rtt.map(|_| 10), first_response_ms: rtt.map(|_| 30),
        rtt_ms: rtt, rtt_unavailable: None, error: rtt.is_none().then(|| "refused".into()),
    }
}

fn scratch(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("sluice-node-tests-{tag}-{}-{}", std::process::id(), rand::random::<u64>()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

#[test]
fn repeated_failures_and_equal_readings_are_each_a_record() {
    let history = History::default();
    for t in 0..3 { history.record(record("A", 1_000 + t, None)); }
    for t in 0..2 { history.record(record("A", 2_000 + t, Some(42))); }
    let records = history.query(&[], 0);
    assert_eq!(records.len(), 5);
    assert_eq!(records.iter().filter(|r| !r.ok).count(), 3);
    assert_eq!(records.iter().filter(|r| r.rtt_ms == Some(42)).count(), 2);
}

#[test]
fn query_filters_by_node_and_time_oldest_first() {
    let history = History::default();
    history.record(record("B", 300, Some(1)));
    history.record(record("A", 100, Some(2)));
    history.record(record("A", 200, None));
    let all = history.query(&[], 0);
    assert_eq!(all.iter().map(|r| (r.node.as_str(), r.time_ms)).collect::<Vec<_>>(), [("A", 100), ("A", 200), ("B", 300)]);
    assert_eq!(history.query(&["A".into()], 150).len(), 1);
    assert!(history.query(&["missing".into()], 0).is_empty());
}

#[test]
fn old_records_expire_and_each_node_keeps_its_limit() {
    let history = History::default();
    history.record(record("Old", 0, Some(1)));
    for i in 0..PER_NODE_LIMIT as u64 + 10 { history.record(record("Busy", RETENTION_MS + 3_600_000 + i, Some(1))); }
    let busy = history.query(&["Busy".into()], 0);
    assert_eq!(busy.len(), PER_NODE_LIMIT);
    assert_eq!(busy[0].time_ms, RETENTION_MS + 3_600_000 + 10, "the oldest go first");
    assert!(history.query(&["Old".into()], 0).is_empty(), "past the retention");
    assert_eq!(history.len(), PER_NODE_LIMIT);
}

#[test]
fn the_total_limit_drops_the_oldest_records_of_any_node() {
    let history = History::default();
    let nodes = TOTAL_LIMIT / PER_NODE_LIMIT + 1;
    for n in 0..nodes {
        for i in 0..PER_NODE_LIMIT as u64 { history.record(record(&format!("N{n}"), (n as u64) * 10_000 + i, Some(1))); }
    }
    assert_eq!(history.len(), TOTAL_LIMIT);
    assert!(history.query(&["N0".into()], 0).len() < PER_NODE_LIMIT, "the oldest node lost records first");
    assert_eq!(history.query(&[format!("N{}", nodes - 1)], 0).len(), PER_NODE_LIMIT);
}

#[test]
fn processes_sharing_the_file_see_each_others_tests_and_a_rewrite() {
    let dir = scratch("shared");
    let file = dir.join(FILE_NAME);
    let (core, cli) = (History::default(), History::default());
    core.attach(file.clone());
    cli.attach(file.clone());
    core.record(record("A", 100, Some(5)));
    cli.record(record("A", 200, None));
    assert_eq!(core.query(&[], 0).len(), 2, "the core reads what the CLI appended");
    // A later core starts from the file.
    let later = History::default();
    later.attach(file.clone());
    assert_eq!(later.query(&[], 0), core.query(&[], 0));
    // Enough records to rewrite the file without the expired ones; the others notice the new file.
    let written = 2 * PER_NODE_LIMIT + 1100;
    for i in 0..written as u64 { core.record(record("B", 1_000 + i, Some(1))); }
    let lines = std::fs::read_to_string(&file).unwrap().lines().count();
    assert!(lines < written, "rewritten, {lines} lines");
    assert_eq!(cli.query(&["B".into()], 0).len(), PER_NODE_LIMIT);
    assert_eq!(cli.query(&["A".into()], 0).len(), 2);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_half_written_line_waits_and_a_broken_line_is_skipped() {
    let dir = scratch("partial");
    let file = dir.join(FILE_NAME);
    let line = serde_json::to_string(&record("A", 1, Some(1))).unwrap();
    std::fs::write(&file, format!("not json\n{line}\n{}", &line[..10])).unwrap();
    let history = History::default();
    history.attach(file.clone());
    assert_eq!(history.query(&[], 0).len(), 1);
    std::fs::write(&file, format!("not json\n{line}\n{line}\n")).unwrap();
    assert_eq!(history.query(&[], 0).len(), 2, "the rest of the line arrived");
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
