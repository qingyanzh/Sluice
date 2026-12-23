use std::net::{IpAddr, SocketAddr};

#[test]
fn owned_setting_audit_confirms_changes_and_never_writes_on_unknown_readings() {
    use std::cell::Cell;
    let current = Cell::new(0);
    let writes = Cell::new(0);
    assert_eq!(
        super::audit_value(
            &1,
            || Ok(current.get()),
            || {
                writes.set(writes.get() + 1);
                current.set(1);
                Ok(())
            }
        ),
        (0, 0, 1)
    );
    assert_eq!(writes.get(), 1);
    assert_eq!(super::audit_value(&1, || Ok(1), || panic!("no write when correct")), (0, 0, 0));
    assert_eq!(super::audit_value(&1, || anyhow::bail!("unreadable"), || panic!("unknown must not overwrite")), (0, 1, 0));
    assert_eq!(super::audit_value(&1, || Ok(0), || anyhow::bail!("write failed")), (1, 0, 0));
    let calls = Cell::new(0);
    assert_eq!(
        super::audit_value(
            &1,
            || {
                calls.set(calls.get() + 1);
                if calls.get() == 1 {
                    Ok(0)
                } else {
                    anyhow::bail!("confirmation failed")
                }
            },
            || Ok(())
        ),
        (1, 1, 0)
    );
}

#[test]
fn route_audit_checks_blocking_flags_repairs_and_confirms_without_guessing() {
    use super::*;
    let cancelled = AtomicBool::new(false);
    let nets = vec![("::/1".to_string(), true), ("8000::/1".to_string(), true)];
    let mut calls = Vec::new();
    let mut first = true;
    let result = audit_routes("utun6", &nets, &cancelled, &mut |p, a| {
        calls.push(format!("{p} {}", a.join(" ")));
        if a.contains(&"get") {
            if first {
                first = false;
                return Ok("interface: en0\nflags: <UP,STATIC>".into());
            }
            return Ok("interface: utun6\nflags: <UP,BLACKHOLE,STATIC>".into());
        }
        Ok(String::new())
    });
    assert_eq!((result.1, result.2, result.3), (0, 0, 1));
    assert!(calls.iter().any(|c| c.contains("add -inet6 -net ::/1 -interface utun6 -blackhole")));
    let (_, failed, unknown, _) = audit_routes("utun6", &nets, &cancelled, &mut |_, _| anyhow::bail!("query unavailable"));
    assert_eq!((failed, unknown), (0, 2));
    let (_, failed, unknown, _) = audit_routes("utun6", &nets, &cancelled, &mut |_, a| {
        if a.contains(&"get") {
            Ok("interface: en0\nflags: <UP>".into())
        } else {
            anyhow::bail!("refused")
        }
    });
    assert_eq!((failed, unknown), (2, 0));
    let (_, failed, _, repaired) = audit_routes("utun6", &nets, &cancelled, &mut |_, _| Ok("interface: utun6\nflags: <UP>".into()));
    assert_eq!((failed, repaired), (2, 0), "same interface with missing blocking flag is not healthy");
    assert!(observe_route("interface: utun6").is_none());
}

#[test]
fn a_reject_route_on_the_right_interface_is_not_reported_as_capture() {
    use super::*;
    let cancelled = AtomicBool::new(false);
    let nets = vec![("0.0.0.0/1".to_string(), false)];
    let mut calls = Vec::new();
    let (_, failed, unknown, repaired) = audit_routes("utun6", &nets, &cancelled, &mut |p, a| {
        calls.push(format!("{p} {}", a.join(" ")));
        if a.contains(&"add") {
            anyhow::bail!("File exists");
        }
        Ok("interface: utun6\nflags: <UP,REJECT,STATIC>".into())
    });
    assert_eq!((failed, unknown, repaired), (1, 0, 0));
    assert!(calls.iter().any(|line| line.contains(" change ")), "the rejected route needs repair");
    let mut rejecting = true;
    let (_, failed, unknown, repaired) = audit_routes("utun6", &nets, &cancelled, &mut |_, a| {
        if a.contains(&"get") {
            Ok(format!("interface: utun6\nflags: <UP,STATIC{}>", if rejecting { ",REJECT" } else { "" }))
        } else {
            rejecting = false;
            Ok(String::new())
        }
    });
    assert_eq!((failed, unknown, repaired), (0, 0, 1));
}

#[test]
fn cancelling_a_route_session_waits_only_for_the_inflight_command_and_does_not_poison_the_next() {
    use super::*;
    use std::sync::mpsc;
    use std::time::Duration;
    let cancelled = Arc::new(AtomicBool::new(false));
    let audit_turn = Arc::new(parking_lot::Mutex::new(()));
    let (entered_tx, entered_rx) = mpsc::channel();
    let (release_tx, release_rx) = mpsc::channel();
    let (cancelled_tx, cancelled_rx) = mpsc::channel();
    let (cleaned_tx, cleaned_rx) = mpsc::channel();
    let worker_cancelled = cancelled.clone();
    let worker_turn = audit_turn.clone();
    let worker = std::thread::spawn(move || {
        let _turn = worker_turn.lock();
        let nets = vec![("::/1".to_string(), true); 100];
        let mut commands = 0;
        audit_routes("utun6", &nets, &worker_cancelled, &mut |_, _| {
            commands += 1;
            entered_tx.send(()).unwrap();
            release_rx.recv_timeout(Duration::from_secs(2)).unwrap();
            Ok("interface: en0\nflags: <UP>".into())
        });
        commands
    });
    entered_rx.recv_timeout(Duration::from_secs(2)).unwrap();
    let stopping = cancelled.clone();
    let stop = std::thread::spawn(move || {
        stopping.store(true, Ordering::Release);
        cancelled_tx.send(()).unwrap();
        let _turn = audit_turn.lock();
        cleaned_tx.send(()).unwrap();
    });
    cancelled_rx.recv_timeout(Duration::from_secs(2)).unwrap();
    assert!(matches!(cleaned_rx.try_recv(), Err(mpsc::TryRecvError::Empty)), "cleanup must wait for the current command");
    release_tx.send(()).unwrap();
    cleaned_rx.recv_timeout(Duration::from_secs(2)).expect("cleanup must not wait for all remaining routes");
    assert_eq!(worker.join().unwrap(), 1, "no repair or query can follow cancellation");
    stop.join().unwrap();
    let fresh = Arc::new(AtomicBool::new(false));
    assert!(!Arc::ptr_eq(&fresh, &cancelled));
    let mut commands = 0;
    let (_, failed, unknown, repaired) = audit_routes("utun7", &[("::/1".into(), true)], &fresh, &mut |_, _| {
        commands += 1;
        Ok("interface: utun7\nflags: <UP,BLACKHOLE>".into())
    });
    assert_eq!((commands, failed, unknown, repaired), (1, 0, 0, 0), "the next session has its own active token");
}

#[test]
fn same_interface_change_follows_the_new_dhcp_dns_but_never_our_fake_dns() {
    let packet = "op = BOOTREPLY\nyiaddr = 10.0.0.9\ndomain_name_server (ip_mult): {172.28.103.10, 172.28.103.11}\nend (none):\n";
    let ips: Vec<IpAddr> = vec!["172.28.103.10".parse().unwrap(), "172.28.103.11".parse().unwrap()];
    assert_eq!(super::parse_dhcp_dns(packet), ips);
    assert!(super::parse_dhcp_dns("yiaddr = 10.0.0.9\n").is_empty());
    let addrs = |list: &[&str]| list.iter().map(|ip| SocketAddr::new(ip.parse().unwrap(), 53)).collect::<Vec<_>>();
    // Startup: follow only when the system's servers were exactly the lease's.
    assert!(super::same_servers(&addrs(&["172.28.103.11", "172.28.103.10"]), &addrs(&["172.28.103.10", "172.28.103.11"])));
    assert!(!super::same_servers(&addrs(&["1.1.1.1"]), &addrs(&["172.28.103.10"])), "a manual server is kept");
    assert!(!super::same_servers(&[], &[]));
    let fake = (u32::from(std::net::Ipv4Addr::new(198, 18, 0, 0)), u32::MAX << 17);
    // The store shows our fake DNS (Sluice owns system DNS): the new lease's servers.
    let store: Vec<IpAddr> = vec!["198.18.0.2".parse().unwrap()];
    assert_eq!(super::followed_dns(&store, &addrs(&["192.168.1.1"]), fake), Some(addrs(&["192.168.1.1"])));
    // The store shows real servers: those, without duplicates or our own.
    let store: Vec<IpAddr> = vec!["10.1.1.1".parse().unwrap(), "198.19.0.2".parse().unwrap(), "10.1.1.1".parse().unwrap()];
    assert_eq!(super::followed_dns(&store, &addrs(&["192.168.1.1"]), fake), Some(addrs(&["10.1.1.1"])));
    // Nothing readable yet (the lease is still coming): keep the current servers.
    assert_eq!(super::followed_dns(&["198.18.0.2".parse().unwrap()], &[], fake), None);
}

/// Enhanced mode's IPv6 follows the network for as long as it runs: every change of the
/// network's IPv6 moves it, both ways, in place. The commands are recorded, not run.
mod ipv6_follows_the_network {
    use super::super::{Ipv6Mode, Ipv6Routes, RoutePlan};
    use crate::policy::PhysicalNetwork;
    use std::time::{Duration, Instant};

    struct Recorder {
        commands: Vec<String>,
        fail_on: Option<&'static str>,
    }
    impl Recorder {
        fn run(&mut self, program: &str, args: &[&str]) -> anyhow::Result<String> {
            let line = format!("{program} {}", args.join(" "));
            if program == "netstat" {
                return Ok("Destination Gateway Flags Netif\ndefault fe80::9%en0 UGc en0\n".into());
            }
            self.commands.push(line.clone());
            if self.fail_on.is_some_and(|f| line.contains(f)) {
                anyhow::bail!("refused: {line}");
            }
            Ok(String::new())
        }
        fn take(&mut self) -> Vec<String> {
            std::mem::take(&mut self.commands)
        }
        fn take_mode(&mut self) -> Vec<String> {
            self.take().into_iter().filter(|c| !c.contains("/2 ") && !c.contains("inet6 fe80::1 ")).collect()
        }
    }
    fn net(router6: Option<&str>) -> PhysicalNetwork {
        PhysicalNetwork { interface: "en0".into(), router: Some("10.152.0.1".parse().unwrap()), router6: router6.map(String::from), dns: Vec::new() }
    }
    fn plan(hold: bool) -> RoutePlan {
        RoutePlan { capture_ipv6: hold, ..Default::default() }
    }
    const HELD: [&str; 2] = ["route -n add -inet6 -net ::/1 -interface utun6 -blackhole", "route -n add -inet6 -net 8000::/1 -interface utun6 -blackhole"];
    const UNHOLD: [&str; 2] = ["route -n delete -inet6 -net 8000::/1 -interface utun6", "route -n delete -inet6 -net ::/1 -interface utun6"];

    /// The network WeChat failed on: a router advertising an IPv6 default route but no
    /// prefix. Enhanced mode used to read the route as "has IPv6", capture IPv6 and never
    /// let go; now it holds IPv6 back, captures it once the network really has it, and lets
    /// go again the moment it does not.
    #[test]
    fn held_captured_and_held_again_as_the_network_changes() {
        let mut rec = Recorder { commands: Vec::new(), fail_on: None };
        let mut state = Ipv6Routes::new("utun6", "en0", &plan(true));
        let t0 = Instant::now();
        let at = |s: u64| t0 + Duration::from_secs(s);
        let router = Some("fe80::434:cfff:fe2f:2964%en0");
        let mut run = |p: &str, a: &[&str]| rec.run(p, a);
        // Start: a router, no address.
        assert_eq!(state.follow(&net(router), false, at(0), &mut run).unwrap(), Some(Ipv6Mode::Held));
        assert_eq!(rec.take_mode(), HELD);
        // An address arrives: nothing until it has held for the settle time.
        let mut run = |p: &str, a: &[&str]| rec.run(p, a);
        assert_eq!(state.follow(&net(router), true, at(2), &mut run).unwrap(), None);
        assert_eq!(state.follow(&net(router), true, at(2 + crate::ipv6net::SETTLE.as_secs() - 1), &mut run).unwrap(), None);
        assert_eq!(state.follow(&net(router), true, at(2 + crate::ipv6net::SETTLE.as_secs()), &mut run).unwrap(), Some(Ipv6Mode::Captured));
        let mut expected: Vec<String> = UNHOLD.iter().map(|c| c.to_string()).collect();
        expected.extend(
            [
                "ifconfig utun6 inet6 fdfe:dcba:9876::1 prefixlen 64",
                "route -n add -inet6 -ifscope en0 -net default fe80::434:cfff:fe2f:2964%en0",
                "route -n add -inet6 -net ::/1 -interface utun6",
                "route -n add -inet6 -net 8000::/1 -interface utun6",
            ]
            .map(String::from),
        );
        assert_eq!(rec.take_mode(), expected);
        // The router moves (another access point): the routes follow it.
        let mut run = |p: &str, a: &[&str]| rec.run(p, a);
        assert_eq!(state.follow(&net(Some("fe80::777%en0")), true, at(40), &mut run).unwrap(), Some(Ipv6Mode::Captured));
        assert!(rec.take_mode().iter().any(|c| c == "route -n add -inet6 -ifscope en0 -net default fe80::777%en0"));
        // The address goes (the network now advertises no prefix): held again at once.
        let mut run = |p: &str, a: &[&str]| rec.run(p, a);
        assert_eq!(state.follow(&net(router), false, at(42), &mut run).unwrap(), Some(Ipv6Mode::Held));
        let mut expected: Vec<String> = [
            "route -n delete -inet6 -net 8000::/1 -interface utun6",
            "route -n delete -inet6 -net ::/1 -interface utun6",
            "route -n delete -inet6 -ifscope en0 -net default",
            "ifconfig utun6 inet6 fdfe:dcba:9876::1 delete",
        ]
        .map(String::from)
        .to_vec();
        expected.extend(HELD.iter().map(|c| c.to_string()));
        assert_eq!(rec.take_mode(), expected);
        // Stopping removes the held routes.
        assert_eq!(state.route_deletes().len(), 2);
    }

    /// The first reading counts at once: a network with IPv6 is captured at startup.
    #[test]
    fn a_network_with_ipv6_is_captured_from_the_start() {
        let mut rec = Recorder { commands: Vec::new(), fail_on: None };
        let mut state = Ipv6Routes::new("utun6", "en0", &RoutePlan { capture_ipv6: true, excluded6: vec!["2001:db8::/32".into()], ..Default::default() });
        let mut run = |p: &str, a: &[&str]| rec.run(p, a);
        assert_eq!(state.follow(&net(Some("fe80::1%en0")), true, Instant::now(), &mut run).unwrap(), Some(Ipv6Mode::Captured));
        let commands = rec.take_mode();
        assert!(commands.contains(&"route -n add -inet6 -net 2001:db8::/32 fe80::1%en0".to_string()), "{commands:?}");
        let deletes = state.route_deletes();
        assert_eq!(deletes.len(), 4, "two halves, the excluded route and the scoped default: {deletes:?}");
    }

    /// With bypass blocking off, a network without IPv6 gets nothing of Sluice's, and losing
    /// IPv6 takes the capture away again.
    #[test]
    fn without_bypass_blocking_no_ipv6_means_nothing_in_place() {
        let mut rec = Recorder { commands: Vec::new(), fail_on: None };
        let mut state = Ipv6Routes::new("utun6", "en0", &plan(false));
        let mut run = |p: &str, a: &[&str]| rec.run(p, a);
        let t0 = Instant::now();
        assert_eq!(state.follow(&net(Some("fe80::1%en0")), false, t0, &mut run).unwrap(), None, "already off");
        assert_eq!(state.follow(&net(Some("fe80::1%en0")), true, t0 + Duration::from_secs(30), &mut run).unwrap(), None, "settling");
        assert_eq!(state.follow(&net(Some("fe80::1%en0")), true, t0 + Duration::from_secs(60), &mut run).unwrap(), Some(Ipv6Mode::Captured));
        assert_eq!(state.follow(&net(None), false, t0 + Duration::from_secs(62), &mut run).unwrap(), Some(Ipv6Mode::Off));
        assert!(rec.take_mode().last().is_some_and(|c| c == "ifconfig utun6 inet6 fdfe:dcba:9876::1 delete"));
        assert!(state.route_deletes().is_empty());
    }

    /// `ipv6 = false`: a network with IPv6 is held back, not routed in to be refused.
    #[test]
    fn a_profile_without_ipv6_holds_it_back_even_on_a_network_that_has_it() {
        let mut rec = Recorder { commands: Vec::new(), fail_on: None };
        let mut state = Ipv6Routes::new("utun6", "en0", &RoutePlan { capture_ipv6: true, refuse_ipv6: true, ..Default::default() });
        let mut run = |p: &str, a: &[&str]| rec.run(p, a);
        assert_eq!(state.follow(&net(Some("fe80::1%en0")), true, Instant::now(), &mut run).unwrap(), Some(Ipv6Mode::Held));
        assert_eq!(rec.take_mode(), HELD);
        let mut off = Ipv6Routes::new("utun6", "en0", &RoutePlan { refuse_ipv6: true, ..Default::default() });
        let mut run = |p: &str, a: &[&str]| rec.run(p, a);
        assert_eq!(off.follow(&net(Some("fe80::1%en0")), true, Instant::now(), &mut run).unwrap(), None, "bypass blocking off: nothing");
    }

    /// A reloaded profile moves IPv6 too: turning IPv6 off holds it back, turning bypass
    /// blocking off removes the hold, all without a restart.
    #[test]
    fn profile_changes_are_followed_in_place() {
        let mut rec = Recorder { commands: Vec::new(), fail_on: None };
        let mut state = Ipv6Routes::new("utun6", "en0", &plan(true));
        let t0 = Instant::now();
        let mut run = |p: &str, a: &[&str]| rec.run(p, a);
        assert_eq!(state.follow(&net(Some("fe80::1%en0")), true, t0, &mut run).unwrap(), Some(Ipv6Mode::Captured));
        state.refuse = true;
        assert_eq!(state.follow(&net(Some("fe80::1%en0")), true, t0 + Duration::from_secs(2), &mut run).unwrap(), Some(Ipv6Mode::Held));
        state.hold_when_absent = false;
        assert_eq!(state.follow(&net(Some("fe80::1%en0")), true, t0 + Duration::from_secs(4), &mut run).unwrap(), Some(Ipv6Mode::Off));
        state.refuse = false;
        assert_eq!(
            state.follow(&net(Some("fe80::1%en0")), true, t0 + Duration::from_secs(6), &mut run).unwrap(),
            Some(Ipv6Mode::Captured),
            "the network's IPv6 had long settled"
        );
    }

    /// Another interface carrying the traffic is no IPv6 for the pinned one (enhanced mode
    /// restarts on it anyway, `refresh_pinned`).
    #[test]
    fn ipv6_on_another_interface_is_not_this_one() {
        let mut rec = Recorder { commands: Vec::new(), fail_on: None };
        let mut state = Ipv6Routes::new("utun6", "en0", &plan(true));
        let mut run = |p: &str, a: &[&str]| rec.run(p, a);
        let other = PhysicalNetwork { interface: "en5".into(), ..net(Some("fe80::1%en5")) };
        assert_eq!(state.follow(&other, true, Instant::now(), &mut run).unwrap(), Some(Ipv6Mode::Held));
    }

    /// A failed replacement must retain the complete barrier and retry without claiming
    /// a partially installed mode is ready.
    #[test]
    fn a_failed_switch_retains_the_barrier_and_is_tried_again() {
        let mut rec = Recorder { commands: Vec::new(), fail_on: Some("8000::/1") };
        let mut state = Ipv6Routes::new("utun6", "en0", &plan(true));
        let t0 = Instant::now();
        assert!(state.follow(&net(None), false, t0, &mut |p, a| rec.run(p, a)).is_err());
        assert_eq!(state.mode, Ipv6Mode::Off);
        assert_eq!(state.barrier.len(), 4, "all IPv6 stays blocked after the failure");
        assert_eq!(state.held, ["::/1"], "partial installation stays owned for cleanup");
        rec.fail_on = None;
        assert_eq!(state.follow(&net(None), false, t0 + Duration::from_secs(2), &mut |p, a| rec.run(p, a)).unwrap(), Some(Ipv6Mode::Held));
        assert!(state.barrier.is_empty());
        assert_eq!(state.held.len(), 2);
    }

    #[test]
    fn replacing_ipv6_routes_installs_a_barrier_before_removing_any_protection() {
        let mut rec = Recorder { commands: Vec::new(), fail_on: None };
        let mut state = Ipv6Routes::new("utun6", "en0", &plan(true));
        let at = Instant::now();
        state.follow(&net(Some("fe80::1%en0")), true, at, &mut |p, a| rec.run(p, a)).unwrap();
        rec.take();
        state.follow(&net(None), false, at + Duration::from_secs(1), &mut |p, a| rec.run(p, a)).unwrap();
        let commands = rec.take();
        let first_delete = commands.iter().position(|c| c.contains(" delete ")).unwrap();
        for part in ["::/2", "4000::/2", "8000::/2", "c000::/2"] {
            let barrier = format!("route -n add -inet6 -net {part} -interface utun6 -blackhole");
            assert!(commands[..first_delete].contains(&barrier), "{part} unprotected during replacement: {commands:?}");
        }
    }

    /// Model the routing table after EVERY successful command, injecting one failure at
    /// every operation in both directions, including barrier installation and removal.
    #[test]
    fn ipv6_stays_covered_at_every_step_and_after_every_failure() {
        use std::{cell::Cell, collections::HashSet};
        for from_usable in [false, true] {
            for fail_at in 0..24 {
                let mut state = Ipv6Routes::new("utun6", "en0", &plan(true));
                let at = Instant::now();
                let router = net(Some("fe80::9%en0"));
                let absent = net(None);
                let mut routes = HashSet::<String>::new();
                let step = Cell::new(0);
                let checking = Cell::new(false);
                let mut run = |p: &str, a: &[&str]| -> anyhow::Result<String> {
                    if p == "netstat" {
                        return Ok("Destination Gateway Flags Netif\ndefault fe80::9%en0 UGc en0\n".into());
                    }
                    if checking.get() {
                        step.set(step.get() + 1);
                        if step.get() == fail_at {
                            anyhow::bail!("injected failure");
                        }
                    }
                    if p == "route" && a.contains(&"-interface") {
                        let dest = a[a.iter().position(|s| *s == "-net").unwrap() + 1];
                        if a.contains(&"add") {
                            assert!(routes.insert(dest.to_string()), "duplicate route: {dest}");
                        }
                        if a.contains(&"delete") {
                            assert!(routes.remove(dest), "forgot a deletion: {dest}");
                        }
                    }
                    if checking.get() {
                        for (half, quarters) in [("::/1", ["::/2", "4000::/2"]), ("8000::/1", ["8000::/2", "c000::/2"])] {
                            assert!(
                                routes.contains(half) || quarters.iter().all(|q| routes.contains(*q)),
                                "gap: from usable {from_usable}, fail at {fail_at}, step {}, {p} {a:?}, routes {routes:?}",
                                step.get()
                            );
                        }
                    }
                    Ok(String::new())
                };
                state.follow(if from_usable { &router } else { &absent }, from_usable, at, &mut run).unwrap();
                if !from_usable {
                    state.follow(&router, true, at + Duration::from_secs(1), &mut run).unwrap();
                }
                checking.set(true);
                let _ = state.follow(if from_usable { &absent } else { &router }, !from_usable, at + Duration::from_secs(20), &mut run);
                state.follow(if from_usable { &absent } else { &router }, !from_usable, at + Duration::from_secs(22), &mut run).unwrap();
                assert_eq!(state.mode, if from_usable { Ipv6Mode::Held } else { Ipv6Mode::Captured });
                assert!(state.barrier.is_empty());
                assert_eq!(state.route_deletes().len(), if from_usable { 2 } else { 3 });
            }
        }
    }
}

#[test]
fn ipv6_refresh_repairs_stale_gateways_without_claiming_existing_routes() {
    let table = "Destination Gateway Flags Netif\ndefault fe80::a%en0 UGcIg en0\ndefault fe80::b%en1 UGcIg en1\n";
    let mut calls = Vec::new();
    let result = scoped_default6("en0", "fe80::b%en0", |program, args| {
        calls.push((program.to_string(), args.iter().map(|s| s.to_string()).collect::<Vec<_>>()));
        Ok(if program == "netstat" { table.to_string() } else { String::new() })
    })
    .unwrap();
    assert_eq!(result, ScopedRouteChange::Repaired, "an existing route stays owned by its original creator");
    assert_eq!(calls[1].0, "route");
    assert_eq!(calls[1].1, ["-n", "change", "-inet6", "-ifscope", "en0", "-net", "default", "fe80::b%en0"]);
    assert_eq!(
        scoped_default6("en0", "fe80::a", |program, _| {
            assert_eq!(program, "netstat", "a correct gateway needs no mutation");
            Ok(table.into())
        })
        .unwrap(),
        ScopedRouteChange::Unchanged
    );
    let mut verbs = Vec::new();
    assert_eq!(
        scoped_default6("en2", "fe80::c", |program, args| {
            if program == "route" {
                verbs.push(args[1].to_string());
            }
            Ok(table.into())
        })
        .unwrap(),
        ScopedRouteChange::Added,
        "only newly added routes require later deletion"
    );
    assert_eq!(verbs, ["add"]);
    assert!(scoped_default6("en0", "fe80::b", |program, _| {
        if program == "route" {
            bail!("injected route failure");
        }
        Ok(table.into())
    })
    .is_err());
}

/// The route was added once per run, so a VPN that reconnected kept its policy failing.
#[test]
fn a_bound_interface_that_comes_back_gets_its_route_again() {
    let with_route = "Destination Gateway Flags Netif\ndefault link#20 UCSIg utun4\n";
    let mut added = Vec::new();
    let mut routes = 0;
    for table in ["", with_route, "", with_route] {
        bound_scoped_default("utun4", &mut added, &mut |program, _| {
            routes += usize::from(program == "route");
            Ok(table.to_string())
        })
        .unwrap();
    }
    assert_eq!((routes, added), (2, vec!["utun4".to_string()]), "added when missing, removed once at the end");
}

/// Joining another Wi-Fi left them on the first network's router: every excluded address was
/// unreachable until enhanced mode was started again.
#[test]
fn excluded_routes_move_to_the_new_networks_router() {
    let (first, second): (IpAddr, IpAddr) = ("192.168.1.1".parse().unwrap(), "10.0.0.1".parse().unwrap());
    let cancelled = Arc::new(AtomicBool::new(false));
    let mut routes = Excluded4 { nets: vec!["203.0.113.0/24".into(), "198.51.100.0/24".into()], gateway: Some(first), cancelled: cancelled.clone() };
    let follow = |routes: &mut Excluded4, gateway, lost, fail: bool| {
        let mut calls = Vec::new();
        routes.follow(gateway, lost, &mut |program, args| {
            let args: Vec<String> = args.iter().map(|a| a.to_string()).collect();
            crate::privileged::check(program, &args, None).expect("netops allows it");
            calls.push(args[1..].join(" "));
            anyhow::ensure!(!fail || args[1] != "add", "injected");
            Ok(String::new())
        });
        calls
    };
    let moved = |via: &str| {
        ["203.0.113.0/24", "198.51.100.0/24"].iter().flat_map(|net| [format!("delete -net {net}"), format!("add -net {net} {via}")]).collect::<Vec<_>>()
    };
    assert!(follow(&mut routes, first, false, false).is_empty(), "the same network changes nothing");
    assert_eq!(follow(&mut routes, second, false, false), moved("10.0.0.1"));
    assert!(follow(&mut routes, second, false, false).is_empty());
    assert_eq!(follow(&mut routes, second, true, false), moved("10.0.0.1"), "losing the link removed them");
    assert_eq!(follow(&mut routes, first, false, true).len(), 4);
    assert_eq!(follow(&mut routes, first, false, false), moved("192.168.1.1"), "a failure is tried again");
    cancelled.store(true, Ordering::Release);
    assert!(follow(&mut routes, second, false, false).is_empty(), "stopping: nothing is added after the cleanup");
}

#[test]
fn a_partial_gateway_setup_restores_forwarding_without_touching_the_system() {
    for fail_read in [true, false] {
        let state = std::cell::RefCell::new(std::collections::HashMap::from([
            ("net.inet.ip.forwarding".to_string(), "0".to_string()),
            ("net.inet6.ip6.forwarding".to_string(), "0".to_string()),
        ]));
        let result = super::enable_forwarding(
            |key| {
                if fail_read && key.contains("inet6") {
                    anyhow::bail!("read failed");
                }
                Ok(state.borrow()[key].clone())
            },
            &|key, value| {
                if !fail_read && key.contains("inet6") && value == "1" {
                    anyhow::bail!("write failed");
                }
                state.borrow_mut().insert(key.to_string(), value.to_string());
                Ok(())
            },
        );
        assert!(result.is_err());
        assert!(state.borrow().values().all(|value| value == "0"));
    }
}

#[test]
fn system_dns_output_preserves_ipv6_and_fake_ranges_are_safe_for_every_entry_point() {
    assert_eq!(super::nameserver_address("  nameserver[0] : 2001:4860:4860::8888"), Some("2001:4860:4860::8888".parse().unwrap()));
    assert_eq!(super::nameserver_address("nameserver[1] : 1.1.1.1"), Some("1.1.1.1".parse().unwrap()));
    for range in ["0.0.0.0/0", "198.18.0.0/31", "198.18.0.1/32"] {
        assert!(super::RoutePlan::new(range, &[], &[]).is_err());
    }
    assert!(super::RoutePlan::new("198.18.0.0/15", &[], &[]).is_ok());
}

#[test]
fn dns_journal_lock_excludes_live_owner_and_checks_generation() {
    let dir = std::env::temp_dir().join(format!("sluice-dns-lock-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("backup");
    let lock_path = dir.join("backup.lock");
    let lock_path = lock_path.to_str().unwrap();
    let owner = dns_journal_lock(lock_path).unwrap();
    assert!(dns_journal_lock(lock_path).is_err(), "recovery must not enter while a core owns tunnel DNS");
    std::fs::write(&path, "old generation").unwrap();
    assert!(owns_dns_journal(path.to_str().unwrap(), "old generation"));
    std::fs::write(&path, "replacement generation").unwrap();
    assert!(!owns_dns_journal(path.to_str().unwrap(), "old generation"));
    drop(owner);
    assert!(std::path::Path::new(lock_path).exists(), "the lock inode is permanent");
    let next = dns_journal_lock(lock_path).unwrap();
    drop(next);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn dns_journal_rejects_links_writable_files_and_oversized_input_without_clobbering() {
    use std::os::unix::fs::{symlink, PermissionsExt};
    let dir = std::env::temp_dir().join(format!("sluice-dns-security-{:032x}", rand::random::<u128>()));
    std::fs::create_dir(&dir).unwrap();
    let backup = dir.join("backup");
    let target = dir.join("target");
    std::fs::write(&target, "keep me").unwrap();
    symlink(&target, &backup).unwrap();
    let path = backup.to_str().unwrap();
    assert!(read_dns_journal(path).is_err());
    assert!(dns_journal_lock(path).is_err());
    assert!(write_dns_journal(path, "new").is_err());
    assert_eq!(std::fs::read_to_string(&target).unwrap(), "keep me");
    std::fs::remove_file(&backup).unwrap();
    write_dns_journal(path, "Wi-Fi\t192.0.2.53\n").unwrap();
    assert_eq!(read_dns_journal(path).unwrap().unwrap(), "Wi-Fi\t192.0.2.53\n");
    assert!(write_dns_journal(path, "replacement").is_err());
    std::fs::set_permissions(&backup, std::fs::Permissions::from_mode(0o666)).unwrap();
    assert!(read_dns_journal(path).is_err());
    assert!(dns_journal_lock(path).is_err());
    std::fs::set_permissions(&backup, std::fs::Permissions::from_mode(0o600)).unwrap();
    std::fs::hard_link(&backup, dir.join("alias")).unwrap();
    assert!(read_dns_journal(path).is_err());
    std::fs::remove_file(dir.join("alias")).unwrap();
    std::fs::OpenOptions::new().write(true).open(&backup).unwrap().set_len(DNS_JOURNAL_LIMIT + 1).unwrap();
    assert!(read_dns_journal(path).is_err());
    std::fs::remove_file(&backup).unwrap();
    let fifo = std::ffi::CString::new(path).unwrap();
    assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o600) }, 0);
    assert!(read_dns_journal(path).is_err());
    assert!(dns_journal_lock(path).is_err());
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_network_change_restarts_enhanced_mode_only_on_another_interface() {
    let ip = |s: &str| Some(s.parse::<std::net::IpAddr>().unwrap());
    let pinned = ("en0", ip("192.168.1.1"));
    assert_eq!(network_verdict(pinned, ("en0", ip("192.168.1.1")), true), NetworkVerdict::Unchanged);
    assert_eq!(network_verdict(pinned, ("en0", ip("10.0.0.1")), true), NetworkVerdict::Repaired, "another Wi-Fi on the same card");
    assert_eq!(network_verdict(pinned, ("en0", ip("192.168.1.1")), false), NetworkVerdict::Repaired, "the route was dropped");
    assert_eq!(network_verdict(pinned, ("en5", ip("192.168.1.1")), true), NetworkVerdict::Restart, "Ethernet took over");
    assert_eq!(network_verdict(pinned, ("", None), false), NetworkVerdict::Unchanged, "no network yet: wait for it");
    assert_eq!(network_verdict(("en0", None), ("en0", ip("10.0.0.1")), true), NetworkVerdict::Unchanged);
}

use super::*;

#[test]
fn tunnel_routes_are_probed_inside_and_read_back_from_route_get() {
    assert_eq!(route_probe("0.0.0.0/1"), Some("64.0.0.1".parse().unwrap()));
    assert_eq!(route_probe("128.0.0.0/1"), Some("192.0.0.1".parse().unwrap()));
    assert_eq!(route_probe("198.18.0.0/15"), Some("198.19.0.1".parse().unwrap()));
    assert_eq!(route_probe("::/1"), Some("4000::1".parse().unwrap()));
    assert_eq!(route_probe("8000::/1"), Some("c000::1".parse().unwrap()));
    assert_eq!(route_probe("203.0.113.7/32"), Some("203.0.113.7".parse().unwrap()));
    assert_eq!(route_probe("bad"), None);
    let out = "   route to: 64.0.0.1\ndestination: 0.0.0.0\n       mask: 128.0.0.0\n  interface: utun6\n      flags: <UP,DONE,STATIC>\n";
    assert_eq!(parse_route_interface(out).as_deref(), Some("utun6"));
    assert_eq!(parse_route_interface("route: writing to routing socket: not in table"), None);
    assert!(reclaim_routes().is_empty(), "nothing to take back outside enhanced mode");
}

#[test]
fn route_plan_validates_and_normalizes_exceptions_without_changing_network() {
    let plan =
        RoutePlan::new("198.18.0.0/15", &["192.168.1.99/32".into(), "2001:db8:1::123/64".into()], &["203.0.113.19/32".into(), "2001:db8:2::9/64".into()])
            .unwrap();
    assert_eq!(plan.included4, ["192.168.1.99/32"]);
    assert_eq!(plan.included6, ["2001:db8:1::/64"]);
    assert_eq!(plan.excluded4, ["203.0.113.19/32"]);
    assert_eq!(plan.excluded6, ["2001:db8:2::/64"]);
    for (include, exclude, reason) in [
        (vec!["0.0.0.0/1".into()], vec![], "more specific than /1"),
        (vec![], vec!["198.18.5.0/24".into()], "overlaps fake-ip-range"),
        (vec!["bad".into()], vec![], "invalid CIDR"),
        (vec!["192.0.2.1/24".into(), "192.0.2.2/24".into()], vec![], "duplicate route"),
    ] {
        let error = RoutePlan::new("198.18.0.0/15", &include, &exclude).unwrap_err().to_string();
        assert!(error.contains(reason), "{error}");
    }
    let error = RoutePlan::new("198.18.0.0/15", &["203.0.113.0/24".into()], &["203.0.113.99/24".into()]).unwrap_err().to_string();
    assert!(error.contains("both included and excluded"), "{error}");
}

#[test]
fn dns_restore_attempts_every_service_and_keeps_failure_visible() {
    let backup = vec![("Wi-Fi".into(), vec!["192.0.2.53".into()]), ("Ethernet".into(), vec![])];
    let calls = parking_lot::Mutex::new(Vec::new());
    let ok = restore_dns_services(
        &backup,
        &|service, servers| {
            calls.lock().push((service.to_string(), servers.to_vec()));
            if service == "Wi-Fi" {
                bail!("fixture failure");
            }
            Ok(())
        },
        std::time::Duration::ZERO,
    );
    assert!(!ok);
    let calls = calls.into_inner();
    assert_eq!(calls.iter().filter(|(service, _)| service == "Wi-Fi").count(), 2);
    assert!(calls.contains(&("Ethernet".into(), vec![])));
}

#[test]
fn dns_restore_retries_transient_failure_without_repeating_successful_service() {
    let backup = vec![("Wi-Fi".into(), vec![])];
    let attempts = std::sync::atomic::AtomicUsize::new(0);
    assert!(restore_dns_services(
        &backup,
        &|_, _| {
            if attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst) == 0 {
                bail!("retry");
            }
            Ok(())
        },
        std::time::Duration::ZERO
    ));
    assert_eq!(attempts.load(std::sync::atomic::Ordering::SeqCst), 2);
}

#[test]
fn scoped_default_detection() {
    let primary = "default            10.152.0.1         UGScg                 en0\n0/1                link#26            UScg                utun6\n";
    let secondary = "default            link#26            UCSg                utun6\ndefault            10.152.0.1         UGScIg                en0\n";
    assert!(!has_scoped_default(primary, "en0"));
    assert!(has_scoped_default(secondary, "en0"));
    assert!(!has_scoped_default(secondary, "en1"));
}
