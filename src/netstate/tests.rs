use super::*;

#[tokio::test]
async fn isolated_background_work_does_not_wait_for_the_hosts_display() {
    assert!(!dark(), "unit tests must not read the host's Power Nap state");
    tokio::time::timeout(Duration::from_millis(50), wait_ready()).await.expect("isolated background work was suspended");
    assert!(background_ready(true, || false));
    assert!(!background_ready(true, || true), "real dark wake still suspends background work");
    assert!(!background_ready(false, || false));
    assert!(!background_ready(false, || true));
    assert!(!background_ready(false, || panic!("unsettled work must not query host power")));
}

/// Stands in for the monitor loop: never reads this Mac's network or probes.
async fn idle() {
    std::future::pending::<()>().await
}

/// Like the system extension's: a multi-thread runtime of its own, in this process.
fn runtime() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_multi_thread().worker_threads(1).enable_all().build().unwrap()
}

#[test]
fn each_runtime_gets_its_own_monitor() {
    let slot = Mutex::new(None);
    let first = runtime();
    first.block_on(async {
        assert!(ensure_running(&slot, idle));
        assert!(!ensure_running(&slot, idle), "a second call on the same runtime starts nothing");
    });
    assert_eq!(first.metrics().num_alive_tasks(), 1);
    first.shutdown_timeout(Duration::from_secs(2));
    assert!(slot.lock().as_ref().is_some_and(|m: &Monitor| m.task.is_finished()), "the task ends with its runtime");
    // The system extension builds a new runtime in the same process for each start.
    let second = runtime();
    second.block_on(async {
        assert!(ensure_running(&slot, idle), "the next runtime starts its own monitor");
        assert!(!ensure_running(&slot, idle));
    });
    assert_eq!(second.metrics().num_alive_tasks(), 1);
}

#[test]
fn a_new_runtime_takes_over_from_one_still_running() {
    let slot = Mutex::new(None);
    let (old, new) = (runtime(), runtime());
    old.block_on(async {
        assert!(ensure_running(&slot, idle));
    });
    new.block_on(async {
        assert!(ensure_running(&slot, idle));
    });
    assert_eq!(new.metrics().num_alive_tasks(), 1);
    let deadline = Instant::now() + Duration::from_secs(5);
    while old.metrics().num_alive_tasks() > 0 && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(old.metrics().num_alive_tasks(), 0, "never two monitors feeding the one state");
}

#[test]
fn a_new_monitor_proves_the_network_again() {
    let t = Instant::now();
    let mut m = Machine::new(t, Duration::ZERO);
    m.start_watching(t);
    m.observe_network(net("en0|a"), t);
    m.observe_success(t, Source::OwnConnection);
    m.probing = true; // the old runtime ended mid-probe
    let generation = m.generation;
    m.start_watching(at(t, 300));
    assert!(!m.settled(at(t, 300)), "nothing watched the network while no monitor ran");
    assert!(m.observe_network(net("en0|a"), at(t, 301)), "the same network is read afresh");
    assert_eq!(m.state, State::Connected);
    assert!(m.generation > generation, "work begun before the gap counts as disrupted");
    assert!(m.wants_probe(at(t, 301)), "a probe lost with the old runtime does not block new ones");
}

/// A process-wide "started" flag outlives the runtime its task ran on (the system
/// extension builds a new one in the same process for each start).
#[test]
fn no_process_flag_guards_a_runtime_task() {
    fn files(dir: &std::path::Path, out: &mut Vec<std::path::PathBuf>) {
        for entry in std::fs::read_dir(dir).unwrap().flatten() {
            let path = entry.path();
            if path.is_dir() {
                files(&path, out);
            } else if path.extension().is_some_and(|e| e == "rs") {
                out.push(path);
            }
        }
    }
    let mut all = Vec::new();
    files(&std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src"), &mut all);
    let flag = regex::Regex::new(r"^\s*static \w+: .*\b(Once|AtomicBool)\b").unwrap();
    let mut found = Vec::new();
    for path in all {
        let text = std::fs::read_to_string(&path).unwrap();
        let lines: Vec<&str> = text.lines().collect();
        for (i, line) in lines.iter().enumerate() {
            if !flag.is_match(line) {
                continue;
            }
            let window = lines[i..lines.len().min(i + 12)].join("\n");
            // A flag reset when its task is dropped (`live::policies_changed`) follows the runtime.
            if (window.contains("tokio::spawn(") || window.contains(".spawn(async")) && !window.contains("impl Drop") {
                found.push(format!("{}:{}", path.display(), i + 1));
            }
        }
    }
    assert!(found.is_empty(), "keep the task's own handle (netstate::ensure_running): {found:?}");
}

fn at(start: Instant, secs: u64) -> Instant {
    start + Duration::from_secs(secs)
}
const NET: Option<Option<String>> = None;
fn net(sig: &str) -> Option<Option<String>> {
    Some(Some(sig.to_string()))
}

#[test]
fn physical_dns_changes_advance_the_same_network_identity() {
    let mut network = crate::policy::PhysicalNetwork {
        interface: "en0".into(),
        router: Some("192.0.2.1".parse().unwrap()),
        dns: vec!["192.0.2.2".parse().unwrap(), "192.0.2.3".parse().unwrap()],
        ..Default::default()
    };
    let before = signature(&network);
    network.dns.reverse();
    assert_eq!(signature(&network), before, "resolver enumeration order is not a network change");
    network.dns = vec!["192.0.2.4".parse().unwrap()];
    assert_ne!(signature(&network), before);
}

#[test]
fn work_waits_for_the_monitors_first_reading() {
    let t = Instant::now();
    let mut m = Machine::new(t, Duration::ZERO);
    m.expected = true;
    assert!(!m.settled(t), "health checks must not run before the network is read");
    assert!(m.settled(at(t, SETTLE.as_secs())), "an unreadable store must not stop updates for good");
    m.observe_network(net("en0|a"), t);
    assert!(!m.settled(t));
    m.observe_success(t, Source::OwnConnection);
    let g = m.generation;
    m.captive_answered(g, CaptiveAnswer::Clear, t);
    assert!(m.settled(t));
}

#[test]
fn a_network_is_proven_before_it_counts_and_settles_without_proof_after_a_minute() {
    let t = Instant::now();
    let mut m = Machine::new(t, Duration::ZERO);
    assert_eq!(m.state, State::Unknown);
    assert!(m.settled(t), "without the monitor nothing waits");
    assert!(m.observe_network(net("en0|a"), t));
    assert_eq!(m.state, State::Connected);
    assert!(!m.settled(at(t, 5)));
    assert!(m.wants_probe(t));
    assert!(m.observe_success(at(t, 1), Source::OwnConnection));
    assert_eq!(m.state, State::Online);
    let g = m.generation;
    m.captive_answered(g, CaptiveAnswer::Clear, at(t, 1));
    assert!(m.settled(at(t, 1)));
    assert!(!m.observe_network(net("en0|a"), at(t, 2)), "the same reading changes nothing");
    assert_eq!(m.generation, g);
    // Another router: a new network that has to prove itself again.
    assert!(m.observe_network(net("en0|b"), at(t, 3)));
    assert_eq!((m.state, m.generation), (State::Connected, g + 1));
    assert!(!m.settled(at(t, 30)));
    assert!(m.settled(at(t, 3 + SETTLE.as_secs())), "a network that blocks the probes must not stop updates for good");
}

#[test]
fn no_router_is_offline_and_an_unreadable_store_changes_nothing() {
    let t = Instant::now();
    let mut m = Machine::new(t, Duration::ZERO);
    m.observe_network(net("en0|a"), t);
    m.observe_success(t, Source::OwnConnection);
    assert!(!m.observe_network(NET, at(t, 1)), "unknown is not gone");
    assert_eq!(m.state, State::Online);
    assert!(m.observe_network(Some(None), at(t, 2)));
    assert_eq!(m.state, State::Offline);
    assert!(!m.settled(at(t, 600)), "offline never settles");
    assert!(!m.observe_success(at(t, 3), Source::OwnConnection), "a success without a network proves nothing new");
    assert!(m.observe_network(net("en0|a"), at(t, 4)));
    assert_eq!(m.state, State::Connected);
}

/// What the reload loop renews sessions on: a link that came back or another one, never the first
/// reading, a wake (renewed on its own) or a change of DNS servers alone.
#[test]
fn joining_a_network_while_awake_is_counted() {
    let t = Instant::now();
    let mut m = Machine::new(t, Duration::ZERO);
    let mut seen = Vec::new();
    for (i, reading) in [net("en0|a|x|d1"), net("en0|a|x|d2"), net("en0|a|y|d2"), Some(None), net("en0|a|x|d1"), net("en0|b|x|d1"), NET, net("en1|b|x|d1")]
        .into_iter()
        .enumerate()
    {
        m.observe_network(reading, at(t, i as u64));
        seen.push(m.joins);
    }
    assert_eq!(seen, [0, 0, 0, 0, 1, 2, 2, 3]);
    assert_eq!(m.joined_at, at(t, 7));
    assert!(m.observe_clock(Duration::from_secs(600), at(t, 8)));
    m.observe_network(net("en1|b|x|d1"), at(t, 9));
    assert_eq!(m.joins, 3, "the same network after a wake");
}

#[test]
fn a_wake_starts_a_generation_that_must_be_proven_and_the_same_network_does_not_start_another() {
    let t = Instant::now();
    let mut m = Machine::new(t, Duration::from_secs(100));
    m.observe_network(net("en0|a"), t);
    m.observe_success(t, Source::OwnConnection);
    let g = m.generation;
    assert!(!m.observe_clock(Duration::from_secs(105), at(t, 1)), "a few seconds is not a sleep");
    assert!(m.observe_clock(Duration::from_secs(3700), at(t, 2)));
    assert_eq!((m.state, m.generation), (State::Connected, g + 1));
    assert!(!m.settled(at(t, 3)));
    // The store reports the same network after the wake: still this generation.
    m.observe_network(net("en0|a"), at(t, 3));
    assert_eq!((m.state, m.generation), (State::Connected, g + 1));
    assert!(m.observe_success(at(t, 4), Source::OwnConnection));
    assert_eq!(m.state, State::Online);
    // Without the monitor (the CLI, tests) a wake changes nothing.
    let mut idle = Machine::new(t, Duration::ZERO);
    idle.observe_clock(Duration::from_secs(3600), t);
    assert_eq!(idle.state, State::Unknown);
}

#[test]
fn probes_back_off_and_only_one_runs_at_a_time() {
    let t = Instant::now();
    let mut m = Machine::new(t, Duration::ZERO);
    m.observe_network(net("en0|a"), t);
    assert!(m.wants_probe(t));
    m.probing = true;
    assert!(!m.wants_probe(t));
    m.probe_failed(t);
    assert!(!m.wants_probe(at(t, 1)));
    assert!(m.wants_probe(at(t, 2)));
    for _ in 0..10 {
        m.probe_failed(t);
    }
    assert!(!m.wants_probe(at(t, 14)));
    assert!(m.wants_probe(at(t, 15)), "the wait stops growing at 15 s");
}

#[test]
fn only_public_addresses_prove_the_network() {
    for private in ["127.0.0.1", "192.168.1.1", "10.0.0.1", "172.16.0.1", "169.254.1.1", "100.64.0.1", "198.18.0.1", "::1", "fe80::1", "fd00::1"] {
        assert!(!is_public(private.parse().unwrap()), "{private}");
    }
    for public in ["1.1.1.1", "223.5.5.5", "2606:4700::1111"] {
        assert!(is_public(public.parse().unwrap()), "{public}");
    }
}

#[test]
fn errors_that_name_this_macs_own_network_are_the_networks() {
    let local = anyhow::Error::new(std::io::Error::from(std::io::ErrorKind::AddrNotAvailable)).context("connect to x:443");
    assert!(local_network_error(&local));
    let refused = anyhow::Error::new(std::io::Error::from(std::io::ErrorKind::ConnectionRefused));
    assert!(!local_network_error(&refused), "a server that refuses is the server's problem");
    let tagged = Attempt { generation: 0, settled: false }.tag(anyhow::Error::new(crate::problem::Cause::new(crate::problem::Code::FetchTimeout, "timed out")));
    assert!(is_network(&tagged), "the network's mark wins over the code closer to the failure");
    assert_eq!(crate::problem::Failure::of(&tagged).code, crate::problem::Code::NetworkNotReady);
}

#[test]
fn time_asleep_never_goes_back() {
    let a = asleep_so_far();
    assert!(asleep_so_far() + Duration::from_millis(1) >= a);
    assert_eq!(woke_from_sleep(Duration::from_secs(100), Duration::from_secs(100)), None);
    assert_eq!(woke_from_sleep(Duration::from_secs(100), Duration::from_secs(105)), None);
    assert_eq!(woke_from_sleep(Duration::from_secs(100), Duration::from_secs(3700)), Some(Duration::from_secs(3600)));
    assert_eq!(woke_from_sleep(Duration::from_secs(100), Duration::from_secs(50)), None);
}

// The path: one test per row of the state and transition table of the
// network path. Clocks, readings and probe results are all given; nothing here reads
// this Mac's network or sends a probe.

use crate::connection_failure::Code as K4;
use path::{CaptiveAnswer, Verdict};

const OK: LayerState = LayerState::Ok;
const FAILED: LayerState = LayerState::Failed;
const UNKNOWN: LayerState = LayerState::Unknown;

fn states(m: &Machine, now: Instant) -> [LayerState; 4] {
    m.reports(now).map(|r| r.state)
}
fn verdict(m: &Machine, now: Instant) -> Verdict {
    path::verdict(&m.reports(now))
}
fn concluded(layer: Layer, state: LayerState) -> Verdict {
    Verdict { layer: Some(layer), state }
}
const FINE: Verdict = Verdict { layer: None, state: LayerState::Ok };

fn exit(node: &str, outcome: ExitOutcome) -> ExitReading {
    ExitReading { node: Some(node.into()), fingerprint: Some(format!("{node}-v1")), outcome, checked: false }
}

/// A watched network whose router just appeared.
fn connected(t: Instant) -> Machine {
    let mut m = Machine::new(t, Duration::ZERO);
    m.start_watching(t);
    m.observe_network(net("en0|a"), t);
    m
}

/// Connected, no login page, and proven by one of Sluice's own connections.
fn online(t: Instant) -> Machine {
    let mut m = connected(t);
    let g = m.generation;
    m.captive_answered(g, CaptiveAnswer::Clear, t);
    m.observe_success(t, Source::OwnConnection);
    m
}

fn give_exit(m: &mut Machine, reading: ExitReading) {
    let since = m.exit_since;
    m.observe_exit(reading, since);
}

#[test]
fn the_core_starting_reports_nothing_before_its_first_reading() {
    let t = Instant::now();
    let mut m = Machine::new(t, Duration::ZERO);
    m.start_watching(t);
    assert_eq!(states(&m, t), [UNKNOWN; 4]);
    assert_eq!(verdict(&m, t), concluded(Layer::Link, UNKNOWN), "no network problem before the first reading");
}

#[test]
fn no_router_fails_the_link_and_nothing_above_is_judged() {
    let t = Instant::now();
    let mut m = Machine::new(t, Duration::ZERO);
    m.start_watching(t);
    m.observe_network(Some(None), t);
    give_exit(&mut m, exit("HK", ExitOutcome::Failing(K4::Timeout)));
    let reports = m.reports(t);
    assert_eq!(reports.clone().map(|r| r.state), [FAILED, UNKNOWN, UNKNOWN, UNKNOWN]);
    assert_eq!(reports[0].code, Some(path::Code::Network(Reason::NoRouter)));
    assert_eq!(reports[3].node, None, "a node's failures follow from the missing network");
    assert_eq!(verdict(&m, t), concluded(Layer::Link, FAILED));
    assert_eq!(m.due(t, false), Due::default(), "nothing to probe without a router");
}

#[test]
fn a_route_appearing_checks_for_a_login_once_and_proves_the_internet() {
    let t = Instant::now();
    let mut m = Machine::new(t, Duration::ZERO);
    m.start_watching(t);
    m.observe_network(Some(None), t);
    m.observe_network(net("en0|a"), at(t, 1));
    let g = m.generation;
    assert_eq!(m.due(at(t, 1), false), Due { internet: Some(g), captive: Some(g), exit: None });
    assert_eq!(m.due(at(t, 1), false), Due::default(), "one of each at a time");
    assert_eq!(verdict(&m, at(t, 1)), concluded(Layer::Captive, UNKNOWN), "confirming");
    assert!(m.captive_answered(g, CaptiveAnswer::Clear, at(t, 2)));
    assert_eq!(verdict(&m, at(t, 2)), concluded(Layer::Internet, UNKNOWN));
    assert!(m.probed(g, true, at(t, 2)));
    assert_eq!(states(&m, at(t, 2)), [OK, OK, OK, UNKNOWN]);
    assert_eq!(m.reports(at(t, 2))[2].source, Source::DirectProbe);
    assert_eq!(verdict(&m, at(t, 2)), FINE, "no exit sample is no problem");
    assert_eq!(m.due(at(t, 600), false), Due::default(), "the login check runs once a generation; no polling once proven");
}

#[test]
fn losing_the_route_voids_this_networks_evidence() {
    let t = Instant::now();
    let mut m = online(t);
    give_exit(&mut m, exit("HK", ExitOutcome::Forwarding));
    let g = m.generation;
    assert!(m.observe_network(Some(None), at(t, 1)));
    assert_eq!(m.generation, g + 1);
    assert_eq!(states(&m, at(t, 1)), [FAILED, UNKNOWN, UNKNOWN, UNKNOWN]);
    assert_eq!(m.exit, ExitReading::unknown(), "the old exit evidence is gone");
    assert_eq!(m.captive, None);
}

#[test]
fn a_flapping_link_starts_a_generation_each_time_and_checks_each_at_most_once() {
    let t = Instant::now();
    let mut m = connected(t);
    let mut checks = 0;
    for i in 0..6u64 {
        let reading = if i % 2 == 0 { net("en0|a") } else { Some(None) };
        let before = m.generation;
        m.observe_network(reading, at(t, i + 1));
        assert!(m.generation > before || i == 0);
        for _ in 0..3 {
            if m.due(at(t, i + 1), false).captive.is_some() {
                checks += 1;
            }
        }
        // The check started for this generation answers after the next flip: dropped.
        let g = m.generation;
        m.captive_answered(g.wrapping_sub(1), CaptiveAnswer::Portal(Reason::CaptiveRedirect), at(t, i + 1));
        assert!(!m.portal(), "an answer from an earlier generation counts for nothing");
        m.captive_answered(g, CaptiveAnswer::Silent, at(t, i + 1));
    }
    assert!(checks <= 4, "at most one web-login check per generation with a router: {checks}");
}

#[test]
fn a_login_page_fails_the_captive_layer_and_proves_nothing_above() {
    let t = Instant::now();
    let mut m = connected(t);
    let g = m.generation;
    m.due(t, false);
    m.captive_answered(g, CaptiveAnswer::Portal(Reason::CaptiveRedirect), t);
    // Behind the login page handshakes still connect.
    m.observe_success(at(t, 1), Source::OwnConnection);
    give_exit(&mut m, exit("HK", ExitOutcome::Failing(K4::Handshake)));
    let reports = m.reports(at(t, 1));
    assert_eq!(reports.clone().map(|r| r.state), [OK, FAILED, UNKNOWN, FAILED]);
    assert_eq!(reports[1].code, Some(path::Code::Network(Reason::CaptiveRedirect)));
    assert_eq!(verdict(&m, at(t, 1)), concluded(Layer::Captive, FAILED));
    assert!(!m.settled(at(t, 1 + SETTLE.as_secs())), "background work waits for the login");
    assert_eq!(m.state, State::Online, "the old field stays as it was");
    assert!(m.settled_before_path(at(t, 1)), "an app that still runs its own check keeps running it");
}

#[test]
fn a_finished_login_is_found_by_the_next_check_after_a_first_hop_gets_through() {
    let t = Instant::now();
    let mut m = connected(t);
    let g = m.generation;
    m.due(t, false);
    m.captive_answered(g, CaptiveAnswer::Portal(Reason::CaptiveRewrite), t);
    assert!(m.due(at(t, 30), false).captive.is_none(), "no polling while the login page stands");
    m.observe_success(at(t, 31), Source::OwnConnection);
    assert!(m.due(at(t, 31), false).captive.is_some(), "a first hop that gets through checks again");
    m.captive_answered(g, CaptiveAnswer::Clear, at(t, 32));
    assert_eq!(states(&m, at(t, 32))[..3], [OK, OK, OK]);
    assert_eq!(verdict(&m, at(t, 32)), FINE);
    assert!(m.settled(at(t, 32)));
}

#[test]
fn the_internet_falls_back_after_two_destinations_fail_and_a_probe_confirms() {
    let t = Instant::now();
    let mut m = online(t);
    let g = m.generation;
    give_exit(&mut m, exit("HK", ExitOutcome::Failing(K4::Timeout)));
    m.observe_lost("hk.node.example", false, at(t, 1));
    m.observe_lost("hk.node.example", false, at(t, 2));
    assert!(!m.suspected(at(t, 2)), "one destination is that destination's problem");
    assert!(m.due(at(t, 2), false).internet.is_none());
    m.observe_lost("jp.node.example", false, at(t, 3));
    let due = m.due(at(t, 3), false);
    assert_eq!((due.internet, due.captive), (Some(g), Some(g)), "a probe confirms; a login page is looked for with it");
    assert_eq!(states(&m, at(t, 3))[2], OK, "suspected is not failed");
    assert!(m.probed(g, false, at(t, 4)));
    let reports = m.reports(at(t, 4));
    assert_eq!(reports.clone().map(|r| r.state), [OK, OK, FAILED, UNKNOWN], "the exit is not judged below a failed internet");
    assert_eq!(reports[2].code, Some(path::Code::Network(Reason::InternetSilent)));
    assert_eq!(verdict(&m, at(t, 4)), concluded(Layer::Internet, FAILED));
    assert!(!m.settled(at(t, 4)));
    assert!(m.state == State::Online && m.settled_before_path(at(t, 4)), "the fields apps before `path` read keep their meaning");
    assert_eq!(m.generation, g, "an outage is not a network change");
}

#[test]
fn the_internet_does_not_fall_back_without_two_destinations_in_the_window_or_with_a_success_between() {
    let t = Instant::now();
    let mut m = online(t);
    m.observe_lost("a.example", false, at(t, 1));
    m.observe_success(at(t, 2), Source::OwnConnection);
    m.observe_lost("b.example", false, at(t, 3));
    assert!(!m.suspected(at(t, 3)), "a first hop reached between clears the suspicion");
    m.observe_lost("c.example", false, at(t, 3 + SUSPECT_WINDOW.as_secs() + 1));
    assert!(!m.suspected(at(t, 3 + SUSPECT_WINDOW.as_secs() + 1)), "too far apart");
    // Suspected, but the confirming probe gets through.
    m.observe_lost("d.example", false, at(t, 40));
    assert!(m.suspected(at(t, 40)));
    let g = m.generation;
    m.due(at(t, 40), false);
    m.probed(g, true, at(t, 41));
    assert_eq!(states(&m, at(t, 41))[2], OK);
    assert!(!m.suspected(at(t, 41)));
    // An unproven network has nothing to fall back from.
    let mut fresh = connected(t);
    fresh.observe_lost("a.example", false, t);
    fresh.observe_lost("b.example", false, t);
    assert!(!fresh.suspected(t));
}

#[test]
fn every_proxied_connection_failing_is_found_through_the_node_servers_first_hops() {
    // All traffic goes through nodes: the node servers' handshakes are the first hops.
    let t = Instant::now();
    let mut m = online(t);
    let g = m.generation;
    for (i, server) in ["203.0.113.10", "198.51.100.20"].iter().enumerate() {
        let addr: SocketAddr = format!("{server}:443").parse().unwrap();
        assert!(is_public(addr.ip()));
        assert_eq!(first_hop(&std::io::Error::from(std::io::ErrorKind::TimedOut)), Some(Hop::Lost));
        m.observe_lost(server, true, at(t, i as u64));
    }
    m.due(at(t, 2), false);
    m.probed(g, false, at(t, 3));
    assert_eq!(verdict(&m, at(t, 3)), concluded(Layer::Internet, FAILED));
}

#[test]
fn an_outage_where_the_login_check_never_answered_is_the_internet_down() {
    // The login check gets no answer on this network (its address blocked, or silent): proven by
    // a first hop, the login layer reads fine; once the upstream goes, the conclusion is the
    // internet's, never a login check that stays unconfirmed for good (found in the test VM).
    let t = Instant::now();
    let mut m = connected(t);
    let g = m.generation;
    m.captive_answered(g, CaptiveAnswer::Silent, t);
    m.observe_success(t, Source::OwnConnection);
    assert_eq!(verdict(&m, t), FINE);
    m.observe_lost("a.example", false, at(t, 1));
    m.observe_lost("b.example", false, at(t, 1));
    m.due(at(t, 1), false);
    m.probed(g, false, at(t, 2));
    assert_eq!(verdict(&m, at(t, 2)), concluded(Layer::Internet, FAILED));
    assert!(m.observe_success(at(t, 5), Source::OwnConnection));
    assert_eq!(verdict(&m, at(t, 5)), FINE);
    // Never proven, no outage: the silent check stays unknown (a login page may be hiding).
    let mut fresh = connected(t);
    let g = fresh.generation;
    fresh.captive_answered(g, CaptiveAnswer::Silent, t);
    assert_eq!(verdict(&fresh, t).state, LayerState::Unknown);
}

#[test]
fn an_outage_ends_with_any_first_hop_and_keeps_probing_until_then() {
    let t = Instant::now();
    let mut m = online(t);
    let g = m.generation;
    m.observe_lost("a.example", false, t);
    m.observe_lost("b.example", false, t);
    m.due(t, false);
    m.probed(g, false, at(t, 1));
    assert!(m.wants_probe(at(t, 3)), "probing goes on, backing off, to see the end of it");
    assert!(!m.wants_probe(at(t, 2)));
    assert!(m.observe_success(at(t, 5), Source::OwnConnection));
    assert_eq!(states(&m, at(t, 5))[2], OK);
    assert_eq!(m.reports(at(t, 5))[2].source, Source::OwnConnection);
    assert_eq!(m.generation, g, "recovery is not a network change: no takeover recovery follows from it");
    assert!(m.settled(at(t, 5)));
}

#[test]
fn a_refusal_proves_the_network_and_blames_the_node() {
    // The node server's port is closed: the network carried the packet.
    assert_eq!(first_hop(&std::io::Error::from(std::io::ErrorKind::ConnectionRefused)), Some(Hop::Reached));
    assert_eq!(first_hop(&std::io::Error::from(std::io::ErrorKind::ConnectionReset)), Some(Hop::Reached));
    for lost in
        [std::io::ErrorKind::NetworkUnreachable, std::io::ErrorKind::HostUnreachable, std::io::ErrorKind::NetworkDown, std::io::ErrorKind::AddrNotAvailable]
    {
        assert_eq!(first_hop(&std::io::Error::from(lost)), Some(Hop::Lost), "{lost:?}");
    }
    assert_eq!(first_hop(&std::io::Error::from(std::io::ErrorKind::PermissionDenied)), None);
    let t = Instant::now();
    let mut m = connected(t);
    let g = m.generation;
    m.captive_answered(g, CaptiveAnswer::Clear, t);
    m.observe_success(t, Source::OwnConnection);
    give_exit(&mut m, exit("HK", ExitOutcome::Failing(K4::Refused)));
    assert_eq!(states(&m, t), [OK, OK, OK, FAILED]);
    assert_eq!(verdict(&m, t), concluded(Layer::Exit, FAILED));
}

#[test]
fn blocked_probe_addresses_with_working_nodes_are_proven_by_the_nodes() {
    let t = Instant::now();
    let mut m = connected(t);
    let g = m.generation;
    m.captive_answered(g, CaptiveAnswer::Clear, t);
    for i in 0..5 {
        m.due(at(t, i * 20), false);
        m.probed(g, false, at(t, i * 20));
    }
    assert_eq!(m.state, State::Connected);
    m.observe_success(at(t, 100), Source::OwnConnection);
    give_exit(&mut m, exit("HK", ExitOutcome::Forwarding));
    assert_eq!(states(&m, at(t, 100)), [OK, OK, OK, OK]);
    assert_eq!(verdict(&m, at(t, 100)), FINE);
}

#[test]
fn blocked_probe_addresses_while_idle_stay_unproven_and_never_fail() {
    let t = Instant::now();
    let mut m = connected(t);
    let g = m.generation;
    m.captive_answered(g, CaptiveAnswer::Clear, t);
    for i in 0..10 {
        m.due(at(t, i * 20), false);
        m.probed(g, false, at(t, i * 20));
    }
    assert_eq!(states(&m, at(t, 200)), [OK, OK, UNKNOWN, UNKNOWN]);
    assert_eq!(verdict(&m, at(t, 200)), concluded(Layer::Internet, UNKNOWN), "connected, unproven; never 'internet down'");
    assert!(m.settled(at(t, SETTLE.as_secs())), "background work runs after SETTLE");
    // The login check got no answer either: nothing was seen in the way, nothing proven.
    let mut silent = connected(t);
    let g = silent.generation;
    silent.captive_answered(g, CaptiveAnswer::Silent, t);
    assert_eq!(states(&silent, t)[1], UNKNOWN);
    assert!(silent.wants_captive(at(t, 2)), "retried, backing off, while unproven");
    silent.observe_success(at(t, 3), Source::OwnConnection);
    assert_eq!(states(&silent, at(t, 3))[1], OK, "no answer and the internet works: no login page in the way");
    assert!(!silent.wants_captive(at(t, 60)));
}

#[test]
fn one_broken_node_with_a_working_network_is_an_exit_problem_only() {
    let t = Instant::now();
    let mut m = online(t);
    give_exit(&mut m, exit("HK 01", ExitOutcome::Failing(K4::Timeout)));
    let reports = m.reports(t);
    assert_eq!(reports.clone().map(|r| r.state), [OK, OK, OK, FAILED]);
    assert_eq!((reports[3].node.as_deref(), reports[3].code), (Some("HK 01"), Some(path::Code::Connection(K4::Timeout))));
    assert_eq!(reports[3].source, Source::Quality);
    assert_eq!(verdict(&m, t), concluded(Layer::Exit, FAILED));
    assert!(m.settled(t), "a node failure never holds background work back as the network's");
}

#[test]
fn a_node_failing_while_the_network_is_unproven_is_only_evidence() {
    let t = Instant::now();
    let mut m = connected(t);
    give_exit(&mut m, exit("HK", ExitOutcome::Failing(K4::Timeout)));
    assert_eq!(states(&m, t), [OK, UNKNOWN, UNKNOWN, FAILED]);
    assert_eq!(verdict(&m, t), concluded(Layer::Captive, UNKNOWN), "confirming the network, not reporting the node");
}

#[test]
fn single_sites_failing_say_nothing_about_the_path() {
    let t = Instant::now();
    let mut m = online(t);
    give_exit(&mut m, exit("HK", ExitOutcome::Forwarding));
    for i in 0..20 {
        m.observe_lost("blocked.site.example", false, at(t, i));
    }
    assert!(!m.suspected(at(t, 20)));
    assert_eq!(verdict(&m, at(t, 20)), FINE);
}

#[test]
fn switching_the_node_or_reloading_drops_the_old_routes_evidence() {
    let t = Instant::now();
    let mut m = online(t);
    m.recheck(t);
    give_exit(&mut m, exit("HK", ExitOutcome::Unknown));
    let g = m.generation;
    assert_eq!(m.due(t, false).exit, Some(g));
    m.exit_checked(g, ExitReading { checked: true, ..exit("HK", ExitOutcome::Failing(K4::Handshake)) }, t);
    assert_eq!(verdict(&m, t), concluded(Layer::Exit, FAILED));
    assert_eq!(m.reports(t)[3].source, Source::ExitCheck);
    // Another node is selected: HK's check says nothing about it.
    give_exit(&mut m, exit("JP", ExitOutcome::Unknown));
    assert_eq!(states(&m, at(t, 1))[3], UNKNOWN);
    assert_eq!(verdict(&m, at(t, 1)), FINE);
    assert_eq!(m.due(at(t, 61), false).exit, Some(g), "the new node is checked when asked, after the spacing");
    // It recovers, or real connections come back: they win over the check.
    give_exit(&mut m, exit("JP", ExitOutcome::Forwarding));
    assert_eq!(m.reports(at(t, 62))[3].source, Source::Quality);
    assert_eq!(states(&m, at(t, 62))[3], OK);
}

#[test]
fn the_exit_check_runs_only_when_asked_idle_and_below_is_fine() {
    let t = Instant::now();
    let mut m = online(t);
    give_exit(&mut m, exit("HK", ExitOutcome::Unknown));
    assert_eq!(m.due(t, false).exit, None, "nobody asked");
    m.recheck(t);
    give_exit(&mut m, exit("HK", ExitOutcome::Forwarding));
    assert_eq!(m.due(t, false).exit, None, "real connections already answer");
    give_exit(&mut m, exit("HK", ExitOutcome::Unknown));
    assert_eq!(m.due(t, true).exit, None, "not in a dark wake");
    let g = m.generation;
    assert_eq!(m.due(t, false).exit, Some(g));
    assert_eq!(m.due(at(t, 1), false).exit, None, "one at a time");
    m.exit_checked(g, ExitReading { checked: true, ..exit("HK", ExitOutcome::Forwarding) }, at(t, 2));
    assert_eq!(states(&m, at(t, 2))[3], OK);
    assert_eq!(m.due(at(t, 100), false).exit, None, "a fresh answer stands");
    assert_eq!(m.due(at(t, 2 + EXIT_DEMAND.as_secs()), false).exit, None, "the request has lapsed");
    assert_eq!(states(&m, at(t, 2 + EXIT_CHECK_FRESH.as_secs()))[3], UNKNOWN, "an old check is no evidence");
    // Not while the network below is unproven.
    let mut unproven = connected(t);
    unproven.recheck(t);
    assert_eq!(unproven.due(t, false).exit, None);
}

#[test]
fn a_wake_starts_over_and_a_dark_wake_probes_nothing() {
    let t = Instant::now();
    let mut m = online(t);
    give_exit(&mut m, exit("HK", ExitOutcome::Failing(K4::Timeout)));
    let g = m.generation;
    assert!(m.observe_clock(Duration::from_secs(3600), at(t, 1)));
    assert_eq!(m.generation, g + 1);
    assert_eq!(states(&m, at(t, 1)), [OK, UNKNOWN, UNKNOWN, UNKNOWN]);
    assert_eq!(verdict(&m, at(t, 1)), concluded(Layer::Captive, UNKNOWN));
    assert_eq!(m.due(at(t, 1), true), Due::default(), "a dark wake runs no probe");
    let due = m.due(at(t, 1), false);
    assert!(due.internet.is_some() && due.captive.is_some(), "the full wake checks again");
}

#[test]
fn another_router_or_resolver_is_a_new_network_to_check() {
    let t = Instant::now();
    let mut m = online(t);
    let g = m.generation;
    assert!(m.observe_network(net("en0|a|dns2"), at(t, 1)));
    assert_eq!(m.generation, g + 1);
    assert_eq!(m.captive, None);
    assert!(m.due(at(t, 1), false).captive.is_some());
    assert_eq!(verdict(&m, at(t, 1)), concluded(Layer::Captive, UNKNOWN));
}

#[test]
fn results_from_an_earlier_generation_are_dropped() {
    let t = Instant::now();
    let mut m = connected(t);
    m.recheck(t);
    let old = m.generation;
    let due = m.due(t, false);
    assert_eq!((due.internet, due.captive), (Some(old), Some(old)));
    m.observe_network(net("en0|b"), at(t, 1));
    assert!(!m.probed(old, true, at(t, 2)));
    assert_eq!(m.state, State::Connected, "the old network's success proves nothing here");
    assert!(!m.captive_answered(old, CaptiveAnswer::Portal(Reason::CaptiveRedirect), at(t, 2)));
    assert_eq!(m.captive, None);
    assert!(!m.exit_checked(old, exit("HK", ExitOutcome::Failing(K4::Timeout)), at(t, 2)));
    assert!(m.exit_checked.is_none());
    assert_eq!((m.probing, m.captive_flight), (false, None), "the old probes no longer block new ones");
    assert!(m.wants_probe(at(t, 2)) && m.wants_captive(at(t, 2)));
    // A reading made for the old generation is dropped too.
    m.observe_exit(exit("HK", ExitOutcome::Failing(K4::Timeout)), m.exit_since - Duration::from_millis(1));
    assert_eq!(m.exit, ExitReading::unknown());
}

#[test]
fn a_restarted_monitor_forgets_the_last_runs_path() {
    let t = Instant::now();
    let mut m = online(t);
    give_exit(&mut m, exit("HK", ExitOutcome::Failing(K4::Timeout)));
    m.observe_lost("a.example", false, t);
    m.observe_lost("b.example", false, t);
    let g = m.generation;
    m.due(t, false);
    m.probed(g, false, at(t, 1));
    m.start_watching(at(t, 10));
    assert_eq!(states(&m, at(t, 10)), [UNKNOWN; 4]);
    assert_eq!((m.outage, m.captive, m.captive_flight, m.exit_flight), (None, None, None, None));
}

#[test]
fn the_exit_demand_runs_only_the_exit_check_and_keeps_its_spacing() {
    let t = Instant::now();
    let mut m = online(t);
    give_exit(&mut m, exit("HK", ExitOutcome::Unknown));
    let g = m.generation;
    m.demand_exit(t);
    assert_eq!(m.due(t, false), Due { internet: None, captive: None, exit: Some(g) }, "never the login check or the probe");
    m.exit_checked(g, ExitReading { checked: true, ..exit("HK", ExitOutcome::Unknown) }, at(t, 2));
    m.demand_exit(at(t, 3));
    assert_eq!(m.due(at(t, 3), false), Due::default(), "the exit check's spacing holds");
    assert_eq!(m.due(at(t, EXIT_SPACING.as_secs()), false).exit, Some(g), "asked again after the spacing");
    // Unproven below: nothing at all, not even the probe a full recheck would start.
    let mut unproven = connected(t);
    let g = unproven.generation;
    let first = unproven.due(t, false);
    assert_eq!((first.internet, first.captive), (Some(g), Some(g)));
    unproven.probed(g, false, at(t, 1));
    unproven.captive_answered(g, CaptiveAnswer::Clear, at(t, 1));
    unproven.demand_exit(at(t, 2));
    assert_eq!(unproven.due(at(t, 2), false), Due::default(), "the exit demand starts no probe or login check");
}

#[test]
fn recheck_is_spaced_and_only_reprobes_what_is_unproven() {
    let t = Instant::now();
    let mut m = online(t);
    m.recheck(t);
    let g = m.generation;
    let due = m.due(t, false);
    assert_eq!((due.internet, due.captive), (None, Some(g)), "a proven internet is not probed again");
    m.captive_answered(g, CaptiveAnswer::Clear, at(t, 1));
    m.recheck(at(t, 2));
    assert!(m.due(at(t, 11), false).captive.is_none(), "requests closer than the spacing only keep the exit check wanted");
    m.recheck(at(t, 12));
    assert!(m.due(at(t, 12), false).captive.is_some());
}

#[test]
fn the_verdict_is_the_lowest_failure_and_unknown_below_wins() {
    let layer = |layer, state| LayerReport::new(layer, state, Source::Quality);
    let path =
        |s: [LayerState; 4]| path::verdict(&[layer(Layer::Link, s[0]), layer(Layer::Captive, s[1]), layer(Layer::Internet, s[2]), layer(Layer::Exit, s[3])]);
    assert_eq!(path([OK, OK, OK, OK]), FINE);
    assert_eq!(path([OK, OK, OK, UNKNOWN]), FINE, "an idle exit is no problem");
    assert_eq!(path([OK, FAILED, FAILED, FAILED]), concluded(Layer::Captive, FAILED));
    assert_eq!(path([OK, OK, UNKNOWN, FAILED]), concluded(Layer::Internet, UNKNOWN));
    assert_eq!(path([OK, UNKNOWN, OK, FAILED]), concluded(Layer::Captive, UNKNOWN));
    assert_eq!(path([UNKNOWN, OK, OK, OK]), concluded(Layer::Link, UNKNOWN));
    assert_eq!(path([OK, OK, OK, FAILED]), concluded(Layer::Exit, FAILED));
}

#[test]
fn background_work_waits_while_a_lower_layer_fails() {
    let t = Instant::now();
    let mut portal = connected(t);
    let g = portal.generation;
    portal.captive_answered(g, CaptiveAnswer::Portal(Reason::CaptiveRedirect), t);
    assert!(!portal.settled(at(t, 600)), "a login page never settles");
    let mut down = online(t);
    let g = down.generation;
    down.observe_lost("a.example", false, t);
    down.observe_lost("b.example", false, t);
    down.due(t, false);
    down.probed(g, false, t);
    assert!(!down.settled(at(t, 600)));
    let attempt = Attempt { generation: g, settled: down.settled(t) };
    assert!(!attempt.settled, "work begun during an outage is the network's when it fails");
    let mut idle = connected(t);
    give_exit(&mut idle, exit("HK", ExitOutcome::Failing(K4::Timeout)));
    assert!(idle.settled(at(t, SETTLE.as_secs())), "unproven still settles; the exit never holds work back");
}

#[test]
fn the_login_page_check_reads_redirects_and_rewrites() {
    let ok = b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>";
    assert_eq!(path::classify_captive(ok), CaptiveAnswer::Clear);
    let redirect = b"HTTP/1.1 302 Found\r\nLocation: http://login.portal.example/\r\n\r\n";
    assert_eq!(path::classify_captive(redirect), CaptiveAnswer::Portal(Reason::CaptiveRedirect));
    let rewritten = b"HTTP/1.0 200 OK\r\n\r\n<html><form action=/login>Welcome</form></html>";
    assert_eq!(path::classify_captive(rewritten), CaptiveAnswer::Portal(Reason::CaptiveRewrite));
    assert_eq!(path::classify_captive(b"HTTP/1.1 511 Network Authentication Required\r\n\r\n"), CaptiveAnswer::Portal(Reason::CaptiveRewrite));
    assert_eq!(path::classify_captive(b"garbage"), CaptiveAnswer::Silent, "not HTTP: no evidence");
    assert_eq!(path::classify_captive(b"HTTP/1.1 403 Forbidden\r\n\r\nblocked"), CaptiveAnswer::Silent, "a block page is not a login page");
    assert_eq!(path::classify_captive(b"HTTP/1.1 503 Service Unavailable\r\n\r\n"), CaptiveAnswer::Silent);
    assert_eq!(path::classify_captive(b""), CaptiveAnswer::Silent);
}

#[tokio::test]
async fn the_login_page_check_sends_plain_http_and_reads_the_answer() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (client, mut server) = tokio::io::duplex(65536);
    let serving = tokio::spawn(async move {
        let mut request = vec![0u8; 1024];
        let n = server.read(&mut request).await.unwrap();
        let request = String::from_utf8_lossy(&request[..n]).to_string();
        server.write_all(b"HTTP/1.1 302 Found\r\nLocation: http://portal.example/\r\nConnection: close\r\n\r\n").await.unwrap();
        drop(server);
        request
    });
    assert_eq!(captive_exchange(client).await.0, CaptiveAnswer::Portal(Reason::CaptiveRedirect));
    let request = serving.await.unwrap();
    assert!(request.starts_with(&format!("GET {} HTTP/1.1\r\nHost: {}\r\n", path::CAPTIVE_PATH, path::CAPTIVE_HOST)), "{request}");
    // Nobody answers: no evidence.
    let (client, _server) = tokio::io::duplex(64);
    tokio::time::pause();
    assert_eq!(captive_exchange(client).await.0, CaptiveAnswer::Silent);
}

/// The names the API sends are exactly `resources/network-path.txt`, which stage 2's decoder
/// reads; every layer the machine builds uses only those names.
#[test]
fn the_path_tables_match_the_contract() {
    let listed = include_str!("../../resources/network-path.txt");
    let mut sections: std::collections::BTreeMap<String, Vec<String>> = Default::default();
    let mut current = String::new();
    for line in listed.lines().map(str::trim).filter(|l| !l.is_empty() && !l.starts_with('#')) {
        if let Some(name) = line.strip_prefix('[').and_then(|l| l.strip_suffix(']')) {
            current = name.to_string();
            continue;
        }
        sections.entry(current.clone()).or_default().push(line.to_string());
    }
    let names = |v: Vec<&'static str>| v.into_iter().map(String::from).collect::<Vec<_>>();
    assert_eq!(sections["layer"], names(Layer::ALL.iter().map(|l| l.name()).collect()));
    assert_eq!(sections["state"], names(LayerState::ALL.iter().map(|s| s.name()).collect()));
    assert_eq!(sections["source"], names(Source::ALL.iter().map(|s| s.name()).collect()));
    let codes: Vec<&'static str> = Reason::ALL.iter().map(|r| r.name()).chain(K4::ALL.iter().map(|c| c.name())).collect();
    assert_eq!(sections["code"], names(codes));
    assert_eq!(sections.len(), 4);

    // A path through every kind of layer, serialized as the API sends it.
    let t = Instant::now();
    let mut m = online(t);
    give_exit(&mut m, exit("HK 01", ExitOutcome::Failing(K4::Timeout)));
    let layers: Vec<(LayerReport, u64)> = m.reports(t).into_iter().map(|r| (r, 1)).collect();
    let json = path::json(m.generation, &layers);
    assert_eq!(json["generation"], m.generation);
    assert_eq!(json["verdict"], serde_json::json!({"layer": "exit", "state": "failed"}));
    let exit_layer = &json["layers"][3];
    assert_eq!(exit_layer["code"], "connection.timeout");
    assert_eq!((exit_layer["stage"].as_str(), exit_layer["node"].as_str()), (Some("node"), Some("HK 01")));
    for layer in json["layers"].as_array().unwrap() {
        assert!(sections["layer"].contains(&layer["layer"].as_str().unwrap().to_string()), "{layer}");
        assert!(sections["state"].contains(&layer["state"].as_str().unwrap().to_string()), "{layer}");
        assert!(sections["source"].contains(&layer["source"].as_str().unwrap().to_string()), "{layer}");
        if let Some(code) = layer.get("code") {
            assert!(sections["code"].contains(&code.as_str().unwrap().to_string()), "{layer}");
        }
        assert!(layer["since_ms"].is_u64());
    }
    let fine = path::json(1, &[]);
    assert_eq!(fine["verdict"], serde_json::json!({"layer": null, "state": "ok"}));
}

// Source checks: the path has one owner.

/// Every Rust source with its lines, comments dropped, paths relative to the crate.
fn sources() -> Vec<(String, Vec<String>)> {
    fn walk(dir: &std::path::Path, out: &mut Vec<std::path::PathBuf>) {
        for entry in std::fs::read_dir(dir).unwrap().flatten() {
            let path = entry.path();
            if path.is_dir() {
                walk(&path, out);
            } else if path.extension().is_some_and(|e| e == "rs") {
                out.push(path);
            }
        }
    }
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let mut files = Vec::new();
    walk(&root.join("src"), &mut files);
    files.sort();
    files
        .into_iter()
        .map(|path| {
            let text = std::fs::read_to_string(&path).unwrap();
            let lines = text.lines().map(|l| l.split("//").next().unwrap_or("").to_string()).collect();
            (path.strip_prefix(root).unwrap().display().to_string(), lines)
        })
        .collect()
}

fn netstate_file(path: &str) -> bool {
    path == "src/netstate.rs" || path.starts_with("src/netstate/")
}

/// Lines outside `allowed` files that match `pattern`, except `except` lines.
fn found(pattern: &str, allowed: impl Fn(&str) -> bool, except: impl Fn(&str) -> bool) -> Vec<String> {
    let pattern = regex::Regex::new(pattern).unwrap();
    let mut found = Vec::new();
    for (path, lines) in sources() {
        if allowed(&path) {
            continue;
        }
        for (i, line) in lines.iter().enumerate() {
            if pattern.is_match(line) && !except(line) {
                found.push(format!("{path}:{}: {}", i + 1, line.trim()));
            }
        }
    }
    found
}

#[test]
fn direct_and_web_login_probes_live_only_in_netstate() {
    let found = found(
        r"\b(connect_physical|lookup_physical|classify_captive|captive_exchange|captive_probe|probe_once)\s*\(|\bCAPTIVE_(HOST|PATH)\b",
        netstate_file,
        |line| line.contains("fn connect_physical") || line.contains("fn lookup_physical"),
    );
    assert!(found.is_empty(), "the network's own probes belong to netstate, which alone judges the network: {found:#?}");
}

#[test]
fn layer_states_and_the_verdict_are_built_only_in_netstate() {
    let found = found(r"\b(LayerReport|LayerState::|Verdict\s*\{)|netstate::path\b|path::verdict\s*\(", netstate_file, |_| false);
    assert!(found.is_empty(), "read `/v1/status` `path`; never make a layer state or verdict elsewhere: {found:#?}");
}

#[test]
fn only_netstates_attempt_marks_a_failure_as_the_networks() {
    let found = found(r"Cause::new\(\s*(crate::problem::)?Code::NetworkNotReady", |path| path == "src/netstate.rs", |_| false);
    assert!(found.is_empty(), "`network.not_ready` means netstate's readiness only; give other failures their own code: {found:#?}");
}

#[test]
fn netstates_probes_never_go_through_the_router() {
    let pattern = regex::Regex::new(
        r"\bRouter\b|crate::router|crate::services|crate::reload|dispatch_with|connect_decided|util::connect_tcp|connect_proxy_tcp|dns::resolver\s*\(",
    )
    .unwrap();
    let mut found = Vec::new();
    for (path, lines) in sources() {
        if !netstate_file(&path) || path.ends_with("tests.rs") {
            continue;
        }
        for (i, line) in lines.iter().enumerate() {
            if pattern.is_match(line) {
                found.push(format!("{path}:{}: {}", i + 1, line.trim()));
            }
        }
    }
    assert!(found.is_empty(), "netstate's probes leave by the physical interface only; the exit layer comes through `ExitSource`: {found:#?}");
}

#[test]
fn blocked_direct_sites_do_not_turn_into_a_stream_of_probes() {
    let t = Instant::now();
    let mut m = online(t);
    let g = m.generation;
    let mut probes = 0;
    for second in 0..60u64 {
        // Two more blocked sites time out every second; each confirming probe gets through.
        m.observe_lost(&format!("a{second}.example"), false, at(t, second));
        m.observe_lost(&format!("b{second}.example"), false, at(t, second));
        if m.due(at(t, second), false).internet.is_some() {
            probes += 1;
            m.probed(g, true, at(t, second));
        }
    }
    assert!(probes <= 60 / CONFIRM_SPACING.as_secs() + 1, "{probes} probes in a minute");
    assert!(probes >= 2, "suspicions are still confirmed");
    assert_eq!(states(&m, at(t, 60))[2], OK);
}

#[test]
fn everything_behind_one_node_still_finds_the_upstream_gone() {
    // The common profile: FINAL goes to one node, so its server is the only first hop.
    let t = Instant::now();
    let mut m = online(t);
    let g = m.generation;
    m.observe_lost("hk.node.example", true, at(t, 1));
    assert!(!m.suspected(at(t, 1)));
    m.observe_lost("hk.node.example", true, at(t, 5));
    assert!(m.suspected(at(t, 5)), "a node server failing twice is the whole path failing");
    assert_eq!(m.due(at(t, 5), false).internet, Some(g));
    m.probed(g, false, at(t, 6));
    assert_eq!(verdict(&m, at(t, 6)), concluded(Layer::Internet, FAILED));
    // A direct site failing twice is still that site's problem.
    let mut site = online(t);
    site.observe_lost("blocked.example", false, t);
    site.observe_lost("blocked.example", false, at(t, 1));
    assert!(!site.suspected(at(t, 1)));
}

#[test]
fn a_proof_before_the_web_login_check_answers_does_not_release_background_work() {
    let t = Instant::now();
    let mut m = connected(t);
    m.observe_success(t, Source::OwnConnection);
    assert!(!m.settled(at(t, 5)), "a login page can fake handshakes: wait for the check");
    assert!(m.settled(at(t, SETTLE.as_secs())), "a check that never answers does not hold work for good");
    let g = m.generation;
    m.captive_answered(g, CaptiveAnswer::Silent, at(t, 6));
    assert!(m.settled(at(t, 6)));
}

#[test]
fn a_login_page_that_stays_is_asked_less_and_less_often() {
    let t = Instant::now();
    let mut m = connected(t);
    let g = m.generation;
    let mut asked = vec![];
    for second in 0..600u64 {
        m.observe_success(at(t, second), Source::OwnConnection);
        if m.due(at(t, second), false).captive.is_some() {
            asked.push(second);
            m.captive_answered(g, CaptiveAnswer::Portal(Reason::CaptiveRedirect), at(t, second));
        }
    }
    assert!(asked.len() <= 10, "traffic behind a login page must not become a check every 10 s: {asked:?}");
    assert!(asked.windows(2).all(|w| w[1] - w[0] <= 120), "still asked at least every two minutes: {asked:?}");
}

#[test]
fn a_check_still_running_from_the_last_network_does_not_hold_up_this_ones() {
    let t = Instant::now();
    let mut m = connected(t);
    let old = m.generation;
    assert_eq!(m.due(t, false).captive, Some(old));
    m.observe_network(net("en0|b"), at(t, 1));
    assert_eq!(m.due(at(t, 1), false).captive, Some(old + 1), "the new network is checked at once");
    assert!(!m.captive_answered(old, CaptiveAnswer::Portal(Reason::CaptiveRedirect), at(t, 2)));
    assert_eq!(m.captive_flight, Some(old + 1), "the old answer does not clear the new check's mark");
}

#[test]
fn a_reload_that_changes_a_node_under_the_same_name_voids_its_check() {
    let t = Instant::now();
    let mut m = online(t);
    m.recheck(t);
    give_exit(&mut m, exit("HK", ExitOutcome::Unknown));
    let g = m.generation;
    m.due(t, false);
    m.exit_checked(g, ExitReading { checked: true, ..exit("HK", ExitOutcome::Failing(K4::Timeout)) }, t);
    assert_eq!(states(&m, t)[3], FAILED);
    // Reloaded: still "HK", another server or password.
    give_exit(&mut m, ExitReading { fingerprint: Some("HK-v2".into()), ..exit("HK", ExitOutcome::Unknown) });
    assert_eq!(states(&m, at(t, 1))[3], UNKNOWN, "the old node's answer is not the new node's evidence");
    assert_eq!(verdict(&m, at(t, 1)), FINE);
    assert_eq!(m.due(at(t, 61), false).exit, Some(g), "the new definition is checked again");
}

/// Every place Sluice opens a UDP first hop registers its first reply (rule 3), through the
/// same entry as TCP (`util::note_udp_reply`).
#[test]
fn udp_first_hops_register_their_first_reply() {
    let opens = regex::Regex::new(r"udp_socket(_std)?\s*\(|\.connect_with\s*\(").unwrap();
    let mut missing = Vec::new();
    for (path, lines) in sources() {
        if path == "src/util.rs" || path.ends_with("tests.rs") || netstate_file(&path) {
            continue;
        }
        if lines.iter().any(|l| opens.is_match(l)) && !lines.iter().any(|l| l.contains("note_udp_reply(")) {
            missing.push(path);
        }
    }
    assert!(missing.is_empty(), "register the first reply with `util::note_udp_reply`: {missing:?}");
}

/// Where a login page points: a redirect's or a refresh tag's absolute address, never a
/// relative one (it stays on the host that answered).
#[test]
fn a_login_page_names_where_it_lives() {
    let redirect = b"HTTP/1.1 302 Found\r\nLocation: https://login.hotel.example:8443/portal?x=1\r\n\r\n";
    assert_eq!(path::portal_location(redirect).as_deref(), Some("login.hotel.example"));
    let literal = b"HTTP/1.1 302 Found\r\nlocation: http://10.0.0.1/login\r\n\r\n";
    assert_eq!(path::portal_location(literal).as_deref(), Some("10.0.0.1"));
    let refresh = b"HTTP/1.1 200 OK\r\n\r\n<html><meta http-equiv=\"refresh\" content=\"0;url=http://203.0.113.9/auth\"></html>";
    assert_eq!(path::portal_location(refresh).as_deref(), Some("203.0.113.9"));
    assert_eq!(path::portal_location(b"HTTP/1.1 302 Found\r\nLocation: /login\r\n\r\n"), None);
    assert_eq!(path::portal_location(b"HTTP/1.1 302 Found\r\nLocation: javascript:alert(1)\r\n\r\n"), None);
    // A Location line in the body is not a header.
    assert_eq!(path::portal_location(b"HTTP/1.1 200 OK\r\n\r\nLocation: http://evil.example/\r\n"), None);
}

/// The kill switch's web-login pass follows the verdict: only while this generation's check
/// saw a login page, gone with the next network or once the page clears.
#[test]
fn the_web_login_pass_follows_the_verdict() {
    let t = Instant::now();
    let mut m = Machine::new(t, Duration::ZERO);
    m.start_watching(t);
    m.observe_network(net("en0|a"), t);
    let portal_ip: IpAddr = "203.0.113.9".parse().unwrap();
    let dns: Vec<IpAddr> = vec!["192.168.1.1".parse().unwrap(), "198.18.0.2".parse().unwrap()];
    let found = (m.generation, vec![portal_ip]);
    assert_eq!(wanted_pass(&m, "en0", &found, &dns), None, "no login page seen yet");
    m.captive_answered(m.generation, CaptiveAnswer::Portal(Reason::CaptiveRedirect), at(t, 1));
    let pass = wanted_pass(&m, "en0", &found, &dns).expect("a login page in the way");
    assert_eq!(pass.portal, vec![portal_ip]);
    assert_eq!(pass.dns, vec!["192.168.1.1".parse::<IpAddr>().unwrap()], "never Sluice's own fake DNS");
    assert_eq!(wanted_pass(&m, "", &found, &dns), None, "no interface, nothing to pass on");
    assert_eq!(wanted_pass(&m, "en0", &(m.generation, Vec::new()), &dns), None, "no address, nothing to pass");
    m.captive_answered(m.generation, CaptiveAnswer::Clear, at(t, 30));
    assert_eq!(wanted_pass(&m, "en0", &found, &dns), None, "logged in");
    m.captive_answered(m.generation, CaptiveAnswer::Portal(Reason::CaptiveRedirect), at(t, 60));
    m.observe_network(net("en0|b"), at(t, 61));
    assert_eq!(wanted_pass(&m, "en0", &found, &dns), None, "another network: the old login page counts for nothing");
}
