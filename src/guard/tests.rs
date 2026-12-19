use super::*;

/// 2026-11-25: the Claude card showed a block count with no rows. Thousands of requests
/// held while exits could not be checked had pushed every real refusal out of the list.
#[test]
fn held_requests_never_push_real_refusals_out_of_the_list() {
    let g = Guard::new({
        let mut c = GuardConfig::default();
        c.set(r#"claude = domains=claude.ai, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        c
    });
    let target = Target::new("claude.ai", 443);
    g.record_block(0, &target, Some("N"), "exit 198.51.100.4 of N is outside 203.0.113.0/28", None, "HTTPS");
    for _ in 0..500 {
        g.record_block(0, &target, Some("N"), "the exit of N is not checked yet", None, "HTTPS");
    }
    let status: serde_json::Value = serde_json::from_str(&g.status_json(&|_| Vec::new())).unwrap();
    let recent = status["guards"][0]["recent"].as_array().unwrap();
    assert_eq!(status["guards"][0]["blocked"], 1);
    assert_eq!(status["guards"][0]["held"], 500);
    assert!(recent.iter().any(|b| b["reason"].as_str().unwrap().contains("is outside")), "the refusal is still listed");
    assert_eq!(recent.len(), RECENT_BLOCKS + 1, "held requests keep their own latest {RECENT_BLOCKS}");
    for _ in 0..100 {
        g.record_block(0, &target, Some("N"), "exit 198.51.100.4 of N is outside 203.0.113.0/28", None, "HTTPS");
    }
    let status: serde_json::Value = serde_json::from_str(&g.status_json(&|_| Vec::new())).unwrap();
    assert_eq!(status["guards"][0]["recent"].as_array().unwrap().len(), 2 * RECENT_BLOCKS);
}

/// VM round 13: three refused requests read 已拦截 2, then nothing, after a reload.
#[test]
fn refusal_counts_survive_a_reload() {
    let config = |extra: &str| {
        let mut c = GuardConfig::default();
        c.set(extra).unwrap();
        c.set(r#"claude = domains=claude.ai, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        c
    };
    let old = Guard::new(config(r#"chatgpt = domains=chatgpt.com, policy=P, expect-ip=203.0.113.0/28"#));
    let target = Target::new("claude.ai", 443);
    old.record_block(1, &target, Some("N"), "exit 198.51.100.4 of N is outside 203.0.113.0/28", None, "HTTPS");
    old.record_block(1, &target, Some("N"), "the exit of N is not checked yet", None, "HTTPS");
    // Reloaded with another guard first: counts follow the guard by name, not by place.
    let new = Guard::new(config(r#"gemini = domains=gemini.google.com, policy=P, expect-ip=203.0.113.0/28"#));
    new.inherit(&old, &|_| true);
    // VM round 14: a request that waited for the exit check on the router being replaced
    // records its refusal there after the reload; it still counts, once.
    old.record_block(1, &target, Some("N"), "could not check the exit of N: timed out", None, "HTTPS");
    new.record_block(0, &Target::new("gemini.google.com", 443), Some("N"), "exit 198.51.100.4 of N is outside 203.0.113.0/28", None, "HTTPS");
    let status: serde_json::Value = serde_json::from_str(&new.status_json(&|_| Vec::new())).unwrap();
    let claude = status["guards"].as_array().unwrap().iter().find(|g| g["name"] == "claude").unwrap();
    assert_eq!((claude["blocked"].as_u64(), claude["held"].as_u64()), (Some(1), Some(2)), "every refusal once: 1 blocked, 2 held");
    assert_eq!(claude["recent"].as_array().unwrap().len(), 3);
    let gemini = status["guards"].as_array().unwrap().iter().find(|g| g["name"] == "gemini").unwrap();
    assert_eq!((gemini["blocked"].as_u64(), gemini["held"].as_u64()), (Some(1), Some(0)), "not mixed up with the guard that moved");
}

#[test]
fn refusals_waiting_for_an_exit_check_are_counted_apart() {
    // The texts `Router::guard_reason` writes.
    assert!(held_for_check("the exit of HK is not checked yet"));
    assert!(held_for_check("could not check the exit of HK: resolve proxy endpoint: no upstream DNS server answered"));
    assert!(held_for_check("the check of HK expired"));
    assert!(!held_for_check("exit 1.2.3.4 of HK is outside 5.6.7.0/24"));
    assert!(!held_for_check("HK rotates its exit (1.2.3.4, 1.2.3.5)"));
    assert!(!held_for_check("HK exits from this machine's own address"));
    assert!(!held_for_check("guarded UDP is not allowed"));
}

#[tokio::test]
async fn network_changes_discard_in_flight_exit_and_real_address_results() {
    let mut config = GuardConfig::default();
    config.set("network = domains=network.test, expect-ip=203.0.113.7").unwrap();
    let mut guard = Guard::new(config);
    let started = Arc::new(tokio::sync::Semaphore::new(0));
    let release = Arc::new(tokio::sync::Semaphore::new(0));
    guard.probe = Some(Arc::new({
        let (started, release) = (started.clone(), release.clone());
        move |node, _| {
            let (started, release) = (started.clone(), release.clone());
            Box::pin(async move {
                started.add_permits(1);
                release.acquire().await.unwrap().forget();
                Ok(if node == "DIRECT" { "192.0.2.50" } else { "203.0.113.7" }.parse().unwrap())
            })
        }
    }));
    let guard = Arc::new(guard);
    let router = Arc::new(crate::router::Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT").unwrap()).unwrap());
    let task = tokio::spawn({
        let (guard, router) = (guard.clone(), router.clone());
        async move { guard.verify(&router, 0, "Node").await }
    });
    // Three exit samples and the first of the two DIRECT address samples are pending.
    tokio::time::timeout(Duration::from_secs(2), started.acquire_many(4)).await.unwrap().unwrap().forget();
    guard.invalidate_all();
    release.add_permits(5);
    tokio::time::timeout(Duration::from_secs(2), task).await.unwrap().unwrap();
    assert!(guard.exit(0, "Node").is_none());
    assert!(guard.known_real().is_empty());
    release.add_permits(5);
    guard.verify(&router, 0, "Node").await;
    assert!(guard.allows(0, "Node"), "the new network can still be verified");
    assert_eq!(guard.known_real(), ["192.0.2.50".parse::<IpAddr>().unwrap()]);
}

#[tokio::test]
async fn a_check_the_network_kept_from_measuring_records_nothing() {
    let mut config = GuardConfig::default();
    config.set("offline = domains=offline.test, expect-ip=203.0.113.7").unwrap();
    let mut guard = Guard::new(config);
    guard.probe = Some(Arc::new(|_, _| Box::pin(async { Err(anyhow!("connect: Network is unreachable")) })));
    let router = Arc::new(crate::router::Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT").unwrap()).unwrap());
    crate::netstate::with_network_down(guard.recheck_now(&router, 0, "Node")).await;
    assert!(guard.exit(0, "Node").is_none(), "no \"could not check\" while the network is down");
    guard.recheck_now(&router, 0, "Node").await;
    assert_eq!(guard.exit(0, "Node").map(|e| e.state), Some(State::Failed), "with the network up it is the node's failure");
}

fn def() -> GuardDef {
    let mut c = GuardConfig::default();
    c.set(r#"chatgpt = apps="com.openai.chat", domains="chatgpt.com,*.openai.com", policy=IPEqual, expect-ip="203.0.113.0/28,2001:db8::/64""#).unwrap();
    c.defs.remove(0)
}

#[test]
fn a_check_that_cannot_measure_keeps_a_valid_verified_exit() {
    let mut c = GuardConfig::default();
    c.set(r#"chatgpt = domains="chatgpt.com", policy=P, expect-ip=203.0.113.7/32"#).unwrap();
    let g = Guard::new(c);
    g.record_exit_for_test(0, "N", State::Verified);
    let conn = crate::live::register(crate::live::ConnMeta {
        network: "tcp",
        target: "chatgpt.com:443".into(),
        outbound: "N".into(),
        guard: Some("chatgpt".into()),
        ..Default::default()
    });
    let failed = |state| Exit {
        state,
        ips: vec!["198.51.100.4".parse().unwrap()],
        error: Some("probe timed out".into()),
        checked: Instant::now(),
        asleep: crate::netstate::asleep_so_far(),
        checked_ms: 0,
    };
    g.record(0, "N", failed(State::Failed), 0);
    assert!(g.allows(0, "N"), "a timed-out probe does not revoke an exit verified moments ago");
    assert!(!conn.is_closed(), "and does not close its connections");
    g.record(0, "N", failed(State::Mismatch), 0);
    assert!(!g.allows(0, "N"), "a wrong exit is revoked at once");
    assert!(conn.is_closed());
    crate::live::unregister(conn.id);
    // Without a valid verified result a failure is recorded as before.
    g.record(0, "M", failed(State::Failed), 0);
    assert_eq!(g.exit(0, "M").map(|e| e.state), Some(State::Failed));
}

#[test]
fn parses_an_exit_family_that_the_allowed_exits_can_meet() {
    let mut c = GuardConfig::default();
    c.set(r#"a = domains="a.test", expect-ip="203.0.113.1", exit-family=ipv4"#).unwrap();
    c.set(r#"b = domains="b.test", expect-ip="2001:db8::/64", exit-family=IPv6"#).unwrap();
    c.set(r#"c = domains="c.test", expect-ip="203.0.113.1""#).unwrap();
    assert_eq!(c.defs.iter().map(|d| d.family).collect::<Vec<_>>(), [ExitFamily::V4, ExitFamily::V6, ExitFamily::Any]);
    for bad in [r#"d = domains="d.test", expect-ip="2001:db8::/64", exit-family=ipv4"#, r#"e = domains="e.test", expect-ip="203.0.113.1", exit-family=both"#] {
        assert!(GuardConfig::default().set(bad).is_err(), "{bad}");
    }
}

#[test]
fn a_wrong_exit_in_the_other_family_is_a_dual_stack_node() {
    let mut c = GuardConfig::default();
    c.set(r#"v4 = domains="a.test", expect-ip="203.0.113.1/32""#).unwrap();
    let d = c.defs.remove(0);
    let exit = |state, ips: &[&str]| Exit {
        state,
        ips: ips.iter().map(|i| i.parse().unwrap()).collect(),
        error: None,
        checked: Instant::now(),
        asleep: crate::netstate::asleep_so_far(),
        checked_ms: 0,
    };
    assert!(dual_stack(&d, &exit(State::Mismatch, &["2001:db8::9"])), "IPv6 where only IPv4 is allowed");
    assert!(dual_stack(&d, &exit(State::Unstable, &["203.0.113.1", "2001:db8::9"])), "flipping between the two");
    assert!(!dual_stack(&d, &exit(State::Mismatch, &["198.51.100.9"])), "another IPv4 is just a wrong node");
    assert!(!dual_stack(&d, &exit(State::Unstable, &["203.0.113.1", "203.0.113.2"])), "rotating within IPv4");
    assert!(!dual_stack(&d, &exit(State::Verified, &["203.0.113.1"])));
}

#[test]
fn status_keeps_node_state_and_dual_stack_types_and_exposes_running_checks() {
    let guard = Guard::new(GuardConfig { defs: vec![def()], ..Default::default() });
    let status = || {
        let json = guard.status_json(&|_| vec!["Node".into()]);
        serde_json::from_str::<serde_json::Value>(&json).unwrap()["guards"][0]["nodes"][0].clone()
    };
    assert!(status()["state"].is_null());
    assert_eq!(status()["dual_stack"], false);
    assert_eq!(status()["checking"], false);
    let lock = guard.lock_for(0, "Node");
    let held = lock.try_lock().unwrap();
    assert_eq!(status()["checking"], true);
    drop(held);
    for state in [State::Verified, State::Mismatch, State::Failed] {
        guard.record(
            0,
            "Node",
            Exit {
                state,
                ips: vec!["203.0.113.7".parse().unwrap()],
                error: None,
                checked: Instant::now(),
                asleep: crate::netstate::asleep_so_far(),
                checked_ms: 123,
            },
            0,
        );
        let node = status();
        assert_eq!(node["state"], state.name());
        assert!(node["dual_stack"].is_boolean());
        assert_eq!(node["checking"], false);
        assert_eq!(node["allowed"], state == State::Verified);
        assert_eq!(node["checked_ms"], 123);
    }
}

#[test]
fn reads_the_address_of_one_record_type_from_a_json_dns_answer() {
    let body = br#"{"Status":0,"Answer":[{"name":"chatgpt.com.","type":5,"TTL":30,"data":"x.cdn."},{"name":"x.cdn.","type":1,"TTL":120,"data":"104.18.32.47"},{"name":"x.cdn.","type":28,"TTL":90,"data":"2606:4700::6812:202f"}]}"#;
    assert_eq!(dns_answer(body, 1), Some(("104.18.32.47".parse().unwrap(), 120)));
    assert_eq!(dns_answer(body, 28), Some(("2606:4700::6812:202f".parse().unwrap(), 90)));
    assert_eq!(dns_answer(br#"{"Status":3}"#, 1), None);
}

#[test]
fn stun_requests_are_recognised_by_their_format_on_any_port() {
    let request = |kind: u16, attributes: &[u8]| {
        let mut m = kind.to_be_bytes().to_vec();
        m.extend((attributes.len() as u16).to_be_bytes());
        m.extend([0x21, 0x12, 0xA4, 0x42]);
        m.extend([7u8; 12]);
        m.extend(attributes);
        m
    };
    assert!(is_stun_request(&request(0x0001, &[])), "Binding request");
    assert!(is_stun_request(&request(0x0003, &[0, 0x19, 0, 4, 17, 0, 0, 0])), "TURN Allocate request");
    assert!(!is_stun_request(&request(0x0101, &[])), "a response is not asked for");
    assert!(!is_stun_request(&request(0x0011, &[])), "an indication (keepalive) is not discovery");
    let mut wrong_length = request(0x0001, &[0, 0x19, 0, 4, 17, 0, 0, 0]);
    wrong_length.pop();
    assert!(!is_stun_request(&wrong_length));
    let mut no_cookie = request(0x0001, &[]);
    no_cookie[4] = 0;
    assert!(!is_stun_request(&no_cookie));
    assert!(!is_stun_request(&[0xC3, 0, 0, 0, 1, 8, 1, 2, 3, 4, 5, 6, 7, 8, 0, 0, 0x44, 0xD0, 0, 0]), "a QUIC Initial");
    assert!(!is_stun_request(&[]));
}

#[test]
fn browsers_are_recognised_by_family_and_embedded_chromium_apps_are_not() {
    for path in [
        "/Applications/Google Chrome Beta.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/131/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper",
        "/Applications/Comet.app/Contents/Frameworks/Comet Framework.framework/Versions/1/Helpers/Comet Helper.app/Contents/MacOS/Comet Helper",
        "/Applications/Firefox Developer Edition.app/Contents/MacOS/plugin-container.app/Contents/MacOS/plugin-container",
        "/Applications/Tor Browser.app/Contents/MacOS/firefox",
        "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.Networking.xpc/Contents/MacOS/com.apple.WebKit.Networking",
        "/Applications/Safari.app/Contents/MacOS/Safari",
    ] { assert!(is_browser(path), "{path}"); }
    for path in [
        "/Applications/Slack.app/Contents/Frameworks/Electron Framework.framework/Versions/A/Helpers/chrome_crashpad_handler",
        "/Applications/Slack.app/Contents/Frameworks/Slack Helper.app/Contents/MacOS/Slack Helper",
        "/Applications/Spotify.app/Contents/Frameworks/Chromium Embedded Framework.framework/Helpers/Spotify Helper",
        "/Applications/TencentMeeting.app/Contents/MacOS/TencentMeeting",
        "/usr/bin/curl",
    ] {
        assert!(!is_browser(path), "{path}");
    }
}

#[test]
fn parses_guards_and_section_settings() {
    let d = def();
    assert_eq!(d.domains, ["chatgpt.com", "openai.com"]);
    assert_eq!(d.apps, ["com.openai.chat"]);
    assert_eq!(d.expect.len(), 2);
    assert_eq!(d.probe, DEFAULT_PROBE);
    assert!(!d.udp, "UDP is blocked unless allowed");
    let mut c = GuardConfig::default();
    assert!(c.strict, "strict is the default");
    c.set("strict = false").unwrap();
    c.set("recheck = 30").unwrap();
    assert!(!c.strict);
    assert_eq!(c.recheck, Duration::from_secs(30));
    for bad in [
        "a = policy=P, expect-ip=1.2.3.4",                  // nothing to match
        "a = domains=x.com, mode=route, expect-ip=1.2.3.4", // route mode without a policy
        "a = domains=x.com, mode=steer, expect-ip=1.2.3.4",
        "a = domains=x.com, policy=P",                      // no expected exit
        "a = domains=x.com, policy=P, expect-ip=0.0.0.0/0", // allows everything
        "a = domains=x.com, policy=P, expect-ip=nonsense",
        "a = domains=x.com, policy=P, expect-ip=1.2.3.4, probe=http://plain.test/",
        "a = domains=x.com, policy=P, expect-ip=1.2.3.4, udp=maybe",
        "a = domains=x.com, policy=P, expect-ip=1.2.3.4, color=red",
        "recheck = 1",
    ] {
        assert!(GuardConfig::default().set(bad).is_err(), "{bad}");
    }
    let mut twice = GuardConfig::default();
    twice.set("a = domains=x.com, policy=P, expect-ip=1.2.3.4").unwrap();
    assert!(twice.set("a = domains=y.com, policy=P, expect-ip=1.2.3.4").is_err());
}

#[test]
fn matches_domains_and_their_subdomains_only() {
    let g = Guard::new(GuardConfig { defs: vec![def()], ..Default::default() });
    for name in ["chatgpt.com", "ab.chatgpt.com", "api.openai.com", "OPENAI.COM."] {
        assert_eq!(g.matches(&Target::new(name, 443), None), Some(0), "{name}");
    }
    for name in ["notchatgpt.com", "chatgpt.com.evil.test", "example.com"] {
        assert_eq!(g.matches(&Target::new(name, 443), None), None, "{name}");
    }
}

#[test]
fn visiting_the_service_reconnects_earlier_unguarded_companion_connections() {
    let mut c = GuardConfig::default();
    c.set(r#"gemini = domains="gemini.google.com", companions="accounts.google.com,gstatic.com", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    let g = Guard::new(c);
    let chrome = "/Applications/VisitChrome.app/Contents/MacOS/VisitChrome";
    let other = "/Applications/VisitOther.app/Contents/MacOS/VisitOther";
    g.dismiss_suspect(chrome);
    g.record_exit_ips_for_test(0, "node-allowed", &["203.0.113.5"]);
    let open = |target: &str, outbound: &str, guard: Option<&str>, path: &str| {
        crate::live::register(crate::live::ConnMeta {
            network: "tcp",
            target: target.into(),
            outbound: outbound.into(),
            guard: guard.map(Into::into),
            client: crate::conns::Client { path: Some(path.into()), ..Default::default() },
            ..Default::default()
        })
    };
    let direct = open("accounts.google.com:443", "DIRECT", None, chrome);
    let elsewhere = open("ssl.gstatic.com:443", "node-hk", None, chrome);
    let allowed = open("www.gstatic.com:443", "node-allowed", None, chrome);
    let guarded = open("accounts.google.com:443", "node-hk", Some("gemini"), chrome);
    let unrelated = open("example.org:443", "DIRECT", None, chrome);
    let other_program = open("accounts.google.com:443", "DIRECT", None, other);
    let t0 = Instant::now();
    assert_eq!(g.matches_at(&Target::new("gemini.google.com", 443), Some(chrome), t0), Some(0));
    assert!(
        direct.is_closed() && elsewhere.is_closed() && allowed.is_closed(),
        "every earlier companion connection outside the guard reconnects through it, whatever its exit"
    );
    assert!(!guarded.is_closed() && !unrelated.is_closed() && !other_program.is_closed());
    // Within the window new companion connections are guarded when made: a repeat visit closes nothing.
    let later = open("fonts.gstatic.com:443", "DIRECT", None, chrome);
    g.matches_at(&Target::new("gemini.google.com", 443), Some(chrome), t0 + Duration::from_secs(5));
    assert!(!later.is_closed());
    // Routed before the visit but listed only after its sweep (connecting took a while):
    // the check once listed catches it; outside the window, or guarded, nothing is missed.
    assert_eq!(g.missed_companion(&later.meta, t0 + Duration::from_secs(6)), Some(0));
    assert_eq!(g.missed_companion(&guarded.meta, t0 + Duration::from_secs(6)), None);
    assert_eq!(g.missed_companion(&other_program.meta, t0 + Duration::from_secs(6)), None);
    assert_eq!(g.missed_companion(&unrelated.meta, t0 + Duration::from_secs(6)), None);
    assert_eq!(g.missed_companion(&later.meta, t0 + Duration::from_secs(5) + COMPANION_WINDOW), None);
    for conn in [direct, elsewhere, allowed, guarded, unrelated, other_program, later] {
        crate::live::unregister(conn.id);
    }
}

#[test]
fn companion_hosts_follow_the_program_that_used_the_service() {
    let mut c = GuardConfig::default();
    c.set(r#"chatgpt = domains="chatgpt.com", companions="browser-intake-datadoghq.com,events.statsigapi.net", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    let g = Guard::new(c);
    let (browser, other) = (Some("/Applications/Browser.app/Contents/MacOS/Browser"), Some("/Applications/Other.app/Contents/MacOS/Other"));
    let intake = Target::new("rum.browser-intake-datadoghq.com", 443);
    g.dismiss_suspect(browser.unwrap()); // stands for a browser: never a suspect
    let t0 = Instant::now();
    assert_eq!(g.matches_at(&intake, browser, t0), None, "a shared host alone is not the service");
    assert_eq!(g.matches_at(&Target::new("chatgpt.com", 443), browser, t0), Some(0));
    assert_eq!(g.matches_at(&intake, browser, t0 + Duration::from_secs(5)), Some(0), "the page's statistics are guarded too");
    assert_eq!(g.matches_at(&Target::new("events.statsigapi.net", 443), browser, t0 + Duration::from_secs(5)), Some(0));
    assert_eq!(g.matches_at(&intake, other, t0 + Duration::from_secs(5)), None, "another program using the host is untouched");
    assert_eq!(g.matches_at(&intake, None, t0 + Duration::from_secs(5)), None, "an unknown program is not assumed");
    assert_eq!(g.matches_at(&intake, browser, t0 + COMPANION_WINDOW + Duration::from_secs(1)), None, "the window lapses");
    assert!(GuardConfig::default().set(r#"x = apps=com.a.b, companions=a.example, policy=P, expect-ip=203.0.113.1"#).is_err(), "companions follow domains");
}

/// Reaches `name` as a program that keeps using the service would: three times over 30 s.
fn keep_using(g: &Guard, name: &str, path: Option<&str>, t0: Instant) -> Instant {
    for s in [0, 15, 30] {
        g.matches_at(&Target::new(name, 443), path, t0 + Duration::from_secs(s));
    }
    t0 + SUSPECT_SPREAD
}

/// A socket counted as an unrelated bypass is not looked up again sweep after sweep; once
/// its program becomes a suspect it is counted again, for the guard.
#[test]
fn counted_sockets_are_judged_again_only_when_the_suspects_change() {
    let mut c = GuardConfig::default();
    c.set(r#"claude = domains=claude.ai, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    let g = Guard::new(c);
    let tool = "/Users/x/.local/bin/sweeptool";
    let looked = std::cell::Cell::new(0);
    let paths = |_: i32| {
        looked.set(looked.get() + 1);
        Some(tool.to_string())
    };
    let flows = [crate::process::Flow { udp: false, local: "192.168.1.5:50200".parse().unwrap(), remote: "93.184.216.34:443".parse().unwrap(), pid: 20 }];
    let carried = std::collections::HashSet::new();
    let t0 = Instant::now();
    g.sweep(&flows, &carried, 99, true, &paths, t0);
    assert!(g.sweep(&flows, &carried, 99, true, &paths, t0 + BYPASS_GRACE).is_empty(), "no guard's leak");
    assert!(g.status_json(&|_| Vec::new()).contains(r#""remote":"93.184.216.34:443""#), "listed as an unrelated bypass");
    let after_first = looked.get();
    for i in 2..6 {
        assert!(g.sweep(&flows, &carried, 99, true, &paths, t0 + BYPASS_GRACE * i).is_empty());
    }
    assert_eq!(looked.get(), after_first, "nothing changed: the program is not looked up again");
    let t1 = keep_using(&g, "claude.ai", Some(tool), t0);
    assert_eq!(g.suspects().len(), 1);
    let found = g.sweep(&flows, &carried, 99, true, &paths, t1);
    assert_eq!(found.iter().map(|b| b.index).collect::<Vec<_>>(), vec![Some(0)], "the same socket now counts for the guard");
    assert!(g.sweep(&flows, &carried, 99, true, &paths, t1 + BYPASS_GRACE).is_empty(), "and only once");
}

#[test]
fn one_fetch_of_a_page_is_a_visit_and_coming_back_makes_a_suspect() {
    let mut c = GuardConfig::default();
    c.set(r#"chatgpt = domains=openai.com, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    let g = Guard::new(c);
    let fetcher = Some("/Users/x/bin/page-fetcher");
    let t0 = Instant::now();
    for ms in [0, 200, 400, 900, 2000] {
        assert_eq!(g.matches_at(&Target::new("openai.com", 443), fetcher, t0 + Duration::from_millis(ms)), Some(0), "the page itself is guarded by its domain");
    }
    assert!(g.suspects().is_empty(), "a burst of connections for one page is one visit");
    assert_eq!(g.matches_at(&Target::new("example.net", 443), fetcher, t0 + Duration::from_secs(3)), None, "its other traffic is its own");
    assert!(g.suspects().is_empty());
    g.matches_at(&Target::new("openai.com", 443), fetcher, t0 + SUSPECT_SPREAD);
    assert_eq!(g.suspects().len(), 1, "coming back over half a minute makes it a suspect");
    let later = Guard::new({
        let mut c = GuardConfig::default();
        c.set(r#"chatgpt = domains=openai.com, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        c
    });
    for m in [0, 11, 22] {
        later.matches_at(&Target::new("openai.com", 443), fetcher, t0 + Duration::from_secs(m * 60));
    }
    assert!(later.suspects().is_empty(), "visits far apart (beyond ten minutes) start over");
}

#[test]
fn a_program_reaching_the_service_unnamed_is_guarded_as_a_suspect() {
    let mut c = GuardConfig::default();
    c.set(r#"claude = apps=com.anthropic.claudefordesktop, domains="claude.ai,anthropic.com", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    let g = Guard::new(c);
    let tool = Some("/Users/x/.local/bin/newtool");
    let telemetry = Target::new("telemetry.example.net", 443);
    let t0 = Instant::now();
    assert_eq!(g.matches_at(&telemetry, tool, t0), None, "nothing known about it yet");
    assert_eq!(g.matches_at(&Target::new("api.anthropic.com", 443), tool, t0), Some(0));
    let t0 = keep_using(&g, "api.anthropic.com", tool, t0);
    assert_eq!(g.matches_at(&telemetry, tool, t0 + Duration::from_secs(60)), Some(0), "all its connections follow the service");
    let suspects = g.suspects();
    assert_eq!(suspects.len(), 1);
    assert_eq!(suspects[0].1.app_id(), "exe:newtool");
    assert!(g.status_json(&|_| Vec::new()).contains(r#""app":"exe:newtool""#));
    assert_eq!(g.matches_at(&telemetry, tool, t0 + SUSPECT_WINDOW + Duration::from_secs(61)), None, "the hour lapses");
    assert!(g.dismiss_suspect(&suspects[0].0));
    keep_using(&g, "claude.ai", tool, t0);
    assert!(g.suspects().is_empty(), "a dismissed program is not suspected again");

    for path in ["/usr/bin/curl", "/System/Library/PrivateFrameworks/X.framework/xpcd", "/opt/homebrew/bin/node"] {
        keep_using(&g, "claude.ai", Some(path), t0);
    }
    assert!(g.suspects().is_empty(), "system services and general tools are not suspects");

    let mut c = GuardConfig::default();
    c.set(r#"claude = apps="exe:newtool", domains=claude.ai, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    let g = Guard::new(c);
    assert_eq!(g.matches_at(&telemetry, tool, t0), Some(0), "exe: names a program without a bundle");
    keep_using(&g, "claude.ai", tool, t0);
    assert!(g.suspects().is_empty(), "a named program is no suspect");
    assert!(GuardConfig::default().set("x = teams=ABC, policy=P, expect-ip=203.0.113.1").is_err(), "a Team ID is ten characters");
}

#[test]
fn a_new_suspect_loses_its_direct_connections_only() {
    let mut c = GuardConfig::default();
    c.set(r#"claude = domains=claude.ai, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    let g = Guard::new(c);
    let path = "/Users/x/.local/bin/cut-test-tool";
    let open = |outbound: &str, path: &str| {
        crate::live::register(crate::live::ConnMeta {
            network: "tcp",
            target: "telemetry.example.net:443".into(),
            outbound: outbound.into(),
            client: crate::conns::Client { path: Some(path.into()), ..Default::default() },
            ..Default::default()
        })
    };
    let (direct, proxied, other) = (open("DIRECT", path), open("node-a", path), open("DIRECT", "/Users/x/.local/bin/unrelated"));
    let t0 = Instant::now();
    g.matches_at(&Target::new("claude.ai", 443), Some(path), t0);
    assert!(!direct.is_closed(), "one visit is not enough");
    let t0 = keep_using(&g, "claude.ai", Some(path), t0);
    assert!(direct.is_closed(), "its direct connection is cut, to reconnect through the guard");
    assert!(!proxied.is_closed(), "a proxied one never showed the real address");
    assert!(!other.is_closed(), "other programs are untouched");
    let again = open("DIRECT", path);
    g.matches_at(&Target::new("claude.ai", 443), Some(path), t0 + Duration::from_secs(5));
    assert!(!again.is_closed(), "only when it starts being guarded");
    for c in [&direct, &proxied, &other, &again] {
        crate::live::unregister(c.id);
    }
}

#[test]
fn a_reload_keeps_suspects_dismissals_and_visits() {
    let config = |extra: &str| {
        let mut c = GuardConfig::default();
        c.set(extra).unwrap();
        c.set(r#"claude = domains=anthropic.com, companions=datadoghq.com, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        c
    };
    let old = Guard::new(config(r#"first = domains=first.example, policy=P, expect-ip=203.0.113.0/28"#));
    let (tool, other) = ("/Users/x/bin/reload-tool", "/Users/x/bin/reload-other");
    let t0 = Instant::now();
    keep_using(&old, "api.anthropic.com", Some(tool), t0);
    old.dismiss_suspect(other);
    let new = Guard::new(config(r#"second = domains=second.example, policy=P, expect-ip=203.0.113.0/28"#));
    new.inherit(&old, &|_| true);
    assert_eq!(
        new.suspects().first().map(|(_, s)| new.config.defs[s.index].name.clone()),
        Some("claude".into()),
        "the suspect stays, under its guard's new index"
    );
    assert_eq!(new.matches_at(&Target::new("x.datadoghq.com", 443), Some(tool), t0), Some(1), "so do recent visits");
    keep_using(&new, "claude.ai.anthropic.com", Some(other), t0);
    assert_eq!(new.suspects().len(), 1, "and dismissals");
    // Confirmed: the reloaded configuration names it, so it is no suspect any more.
    let mut confirmed = GuardConfig::default();
    confirmed.set(r#"second = domains=second.example, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    confirmed.set(r#"claude = apps="exe:reload-tool", domains=anthropic.com, companions=datadoghq.com, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    let after = Guard::new(confirmed);
    after.inherit(&new, &|_| true);
    assert!(after.suspects().is_empty(), "added to the guard: gone from the suspects");
    assert!(!after.status_json(&|_| Vec::new()).contains("reload-tool\",\"process"));
}

/// The audit's matcher and the routing decision's are separate code on purpose. They must
/// agree on every kind of connection, or the audit closes good connections (or misses bad
/// ones). Change one, change the other, and add the case here.
#[test]
fn the_audit_and_the_routing_decision_agree() {
    let mut c = GuardConfig::default();
    c.set(r#"claude = apps="exe:claude-tool,com.anthropic.claudefordesktop", domains="anthropic.com,claude.ai", companions="datadoghq.com", ips="160.79.104.0/23", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    c.set(r#"mail = apps="exe:mail-tool", ports="993", domains="mail.example", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    let presets: serde_json::Value = serde_json::from_str(include_str!("../../website/guard/presets.json")).unwrap();
    let list =
        |key: &str| presets["presets"]["muse"][key].as_array().map(|v| v.iter().map(|v| v.as_str().unwrap()).collect::<Vec<_>>().join(",")).unwrap_or_default();
    c.set(&format!("muse = domains=\"{}\", companions=\"{}\", policy=P, expect-ip=203.0.113.0/28", list("domains"), list("companions"))).unwrap();
    let g = Guard::new(c);
    let t0 = Instant::now();
    let (tool, mail, browser, other) = ("/Users/x/bin/claude-tool", "/Users/x/bin/mail-tool", "/Users/x/bin/agree-browser", "/Users/x/bin/agree-other");
    g.dismiss_suspect(browser);
    g.dismiss_suspect(other);
    // The routing decision as `Router::guard_match` makes it: the carried name, then the target.
    let route = |target: &str, name: Option<&str>, path: Option<&str>| {
        let t = Target::parse_authority(target, 443).unwrap();
        name.filter(|n| !n.eq_ignore_ascii_case(&t.host_str()))
            .and_then(|n| g.matches_at(&Target::new(n, t.port), path, t0))
            .or_else(|| g.matches_at(&t, path, t0))
    };
    let audit = |target: &str, name: Option<&str>, path: Option<&str>| {
        let meta = crate::live::ConnMeta {
            target: target.into(),
            name: name.map(Into::into),
            client: crate::conns::Client { path: path.map(Into::into), ..Default::default() },
            ..Default::default()
        };
        g.expected_guard(&meta, t0).map(|(i, _)| i)
    };
    route("claude.ai:443", None, Some(browser)); // the browser has used Claude just now
    assert_eq!(route("static.xx.fbcdn.net:443", None, Some(browser)), Some(2), "Meta-owned resources do not depend on a recent visit");
    assert_eq!(route("accountscenter.meta.com:443", None, Some(browser)), Some(2));
    assert_eq!(route("static.xx.fbcdn.net:443", None, Some(browser)), Some(2));
    assert_eq!(route("static.xx.fbcdn.net:443", None, Some(other)), Some(2), "another browser must not disclose its IP to Meta either");
    let cases: &[(&str, Option<&str>, Option<&str>)] = &[
        ("claude.ai:443", None, None),
        ("api.anthropic.com:443", None, Some(other)),
        ("ANTHROPIC.COM.:443", None, None),
        ("notanthropic.com:443", None, None),
        ("160.79.104.9:443", None, None),
        ("160.79.106.1:443", None, None),
        ("104.18.32.47:443", Some("claude.ai"), None),
        ("cdn.example.org:443", Some("api.anthropic.com"), None),
        ("cdn.example.org:443", Some("cdn.example.org"), None),
        ("telemetry.example.net:443", None, Some(tool)),
        ("imap.example.net:993", None, Some(mail)),
        ("imap.example.net:443", None, Some(mail)),
        ("x.datadoghq.com:443", None, Some(browser)),
        ("x.datadoghq.com:443", None, Some(other)),
        ("example.org:443", None, Some(other)),
        ("[2001:db8::1]:443", None, None),
        // What `Router::destination` hands on (every entry point, the proxy listeners too):
        // a fake address's name with the same name in its hello, an address replaced by the
        // guarded name its hello carried, and a companion reached through a fake address.
        ("api.anthropic.com:443", Some("api.anthropic.com"), Some(other)),
        ("claude.ai:443", Some("claude.ai"), None),
        ("x.datadoghq.com:443", Some("x.datadoghq.com"), Some(browser)),
        ("x.datadoghq.com:443", Some("x.datadoghq.com"), Some(other)),
        // A domain whose hello names another guarded service: the carried name decides,
        // for the audit too (found by the property test below).
        ("claude.ai:443", Some("mail.example"), None),
        ("mail.example:993", Some("api.anthropic.com"), Some(mail)),
        ("accountscenter.meta.com:443", None, Some(browser)),
        ("auth.meta.com:443", None, None),
        ("www.instagram.com:443", None, None),
        ("auth.oculus.com:443", None, None),
        ("static.xx.fbcdn.net:443", None, Some(browser)),
        ("static.xx.fbcdn.net:443", None, Some(other)),
        ("edge.example:443", Some("accountscenter.meta.com"), Some(browser)),
        ("connect.facebook.net:443", None, Some(browser)),
        ("meta.com.attacker.example:443", None, None),
    ];
    for (target, name, path) in cases {
        assert_eq!(route(target, *name, *path), audit(target, *name, *path), "{target} name={name:?} path={path:?}");
    }
}

proptest::proptest! {
    #![proptest_config(proptest::prelude::ProptestConfig::with_cases(300))]
    /// Random sequences of connections (targets, carried names, programs, including
    /// suspects and companions as they come and go): the audit's independent judgement
    /// always names the guard the routing decision chose.
    #[test]
    fn the_audit_agrees_with_routing_on_random_connections(
        calls in proptest::collection::vec((0usize..16, proptest::option::of(0usize..8), proptest::option::of(0usize..5)), 1..40),
        dismissed in proptest::collection::vec(0usize..5, 0..3),
    ) {
        let mut c = GuardConfig::default();
        c.set(r#"claude = apps="exe:claude-tool,com.anthropic.claudefordesktop", domains="anthropic.com,claude.ai", companions="datadoghq.com", ips="160.79.104.0/23", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        c.set(r#"mail = apps="exe:mail-tool", ports="993", domains="mail.example", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let g = Guard::new(c);
        let t0 = Instant::now();
        const TARGETS: [&str; 16] = ["claude.ai:443", "api.anthropic.com:443", "ANTHROPIC.COM.:443", "notanthropic.com:443", "160.79.104.9:443",
            "160.79.106.1:443", "104.18.32.47:443", "cdn.example.org:443", "telemetry.example.net:443", "imap.example.net:993",
            "imap.example.net:443", "x.datadoghq.com:443", "example.org:443", "[2001:db8::1]:443", "mail.example:993", "mail.example:443"];
        const NAMES: [&str; 8] = ["claude.ai", "api.anthropic.com", "cdn.example.org", "x.datadoghq.com", "mail.example", "example.org", "ANTHROPIC.COM", "imap.example.net"];
        const PROGRAMS: [&str; 5] = ["/Users/x/bin/claude-tool", "/Users/x/bin/mail-tool", "/Users/x/bin/prop-browser", "/Users/x/bin/prop-other", "/Users/x/bin/prop-third"];
        for d in dismissed { g.dismiss_suspect(PROGRAMS[d]); }
        for (target, name, program) in calls {
            let (target, name, path) = (TARGETS[target], name.map(|n| NAMES[n]), program.map(|p| PROGRAMS[p]));
            let t = Target::parse_authority(target, 443).unwrap();
            let routed = name.filter(|n| !n.eq_ignore_ascii_case(&t.host_str()))
                .and_then(|n| g.matches_at(&Target::new(n, t.port), path, t0))
                .or_else(|| g.matches_at(&t, path, t0));
            let meta = crate::live::ConnMeta { target: target.into(), name: name.map(Into::into),
                client: crate::conns::Client { path: path.map(Into::into), ..Default::default() }, ..Default::default() };
            let audited = g.expected_guard(&meta, t0).map(|(i, _)| i);
            proptest::prop_assert_eq!(routed, audited, "{} name={:?} path={:?}", target, name, path);
        }
    }
}

#[test]
fn a_node_turning_bad_closes_watch_mode_connections_too() {
    let mut c = GuardConfig::default();
    c.set(r#"claude = domains=anthropic.com, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    let g = Guard::new(c);
    g.record_exit_for_test(0, "node-w", State::Verified);
    // Watch mode: the rule that chose the path stays; only `guard` says the guard carried it.
    let conn = crate::live::register(crate::live::ConnMeta {
        network: "tcp",
        target: "api.anthropic.com:443".into(),
        rule: "DOMAIN-SUFFIX,anthropic.com,P".into(),
        outbound: "node-w".into(),
        guard: Some("claude".into()),
        ..Default::default()
    });
    g.record(
        0,
        "node-w",
        Exit { state: State::Mismatch, ips: Vec::new(), error: None, checked: Instant::now(), asleep: crate::netstate::asleep_so_far(), checked_ms: 0 },
        0,
    );
    assert!(conn.is_closed(), "a connection on a node whose exit turned wrong is closed");
    crate::live::unregister(conn.id);
}

#[test]
fn the_audit_closes_connections_that_do_not_follow_the_guard() {
    let mut c = GuardConfig::default();
    c.set(
        r#"claude = apps="exe:audit-claude", domains="anthropic.com", companions="datadoghq.com", ips="160.79.104.0/23", policy=P, expect-ip=203.0.113.0/28"#,
    )
    .unwrap();
    let g = Guard::new(c);
    let tool = "/Users/x/bin/audit-claude";
    let browser = "/Users/x/bin/audit-browser";
    g.dismiss_suspect(browser);
    let open = |target: &str, outbound: &str, guard: Option<&str>, path: Option<&str>, name: Option<&str>| {
        crate::live::register(crate::live::ConnMeta {
            network: "tcp",
            target: target.into(),
            outbound: outbound.into(),
            guard: guard.map(Into::into),
            name: name.map(Into::into),
            client: crate::conns::Client { path: path.map(Into::into), ..Default::default() },
            ..Default::default()
        })
    };
    let good = open("api.anthropic.com:443", "node-ok", Some("claude"), Some(tool), None);
    let unguarded_domain = open("api.anthropic.com:443", "node-ok", None, Some(browser), None);
    let unguarded_name = open("160.79.104.10:443", "node-ok", None, None, Some("claude.anthropic.com"));
    let unguarded_app = open("telemetry.example.net:443", "node-ok", None, Some(tool), None);
    let guarded_direct = open("api.anthropic.com:443", "DIRECT", Some("claude"), Some(tool), None);
    let bad_exit = open("api.anthropic.com:443", "node-bad", Some("claude"), Some(tool), None);
    let unrelated = open("example.org:443", "DIRECT", None, Some(browser), None);
    let companion_before_visit = open("http-intake.logs.datadoghq.com:443", "DIRECT", None, Some(browser), None);
    g.record_exit_for_test(0, "node-bad", State::Mismatch);
    let all = [&good, &unguarded_domain, &unguarded_name, &unguarded_app, &guarded_direct, &bad_exit, &unrelated, &companion_before_visit];
    let live: Vec<_> = all.iter().map(|c| (*c).clone()).collect();
    let direct = |n: &str| n == "DIRECT";
    let t0 = Instant::now();
    let found = g.audit(&live, &direct, t0);
    let kinds: Vec<_> = found.iter().map(|v| (v.target.as_str(), v.kind, v.why)).collect();
    assert_eq!(
        kinds,
        vec![
            ("api.anthropic.com:443", "unguarded", "domain"),
            ("160.79.104.10:443", "unguarded", "domain"),
            ("telemetry.example.net:443", "unguarded", "app"),
            ("api.anthropic.com:443", "direct", "domain"),
            ("api.anthropic.com:443", "exit", "domain"),
        ]
    );
    assert!(!good.is_closed() && !unrelated.is_closed(), "what follows the guard, and what no guard is about, keeps going");
    assert!(unguarded_domain.is_closed() && bad_exit.is_closed());
    assert!(!companion_before_visit.is_closed(), "a shared host is not the service's by itself");
    // Once the browser uses the service, its earlier telemetry connection (DIRECT) is the
    // service's too: closed at the visit itself, before the audit comes round.
    g.matches_at(&Target::new("claude.anthropic.com", 443), Some(browser), t0);
    assert!(companion_before_visit.is_closed());
    assert!(g.audit(&live, &direct, t0 + Duration::from_secs(1)).is_empty());
    assert!(g.status_json(&|_| Vec::new()).contains(r#""violation_total":5"#));
    for c in all {
        crate::live::unregister(c.id);
    }
    assert_eq!(split_target("[2001:db8::1]:443"), ("2001:db8::1".into(), 443));
    assert_eq!(split_target("a.example:80"), ("a.example".into(), 80));
}

/// VM round 14: after a reload the monitor read “无法查看其他程序” until the next sweep.
#[test]
fn what_the_sweep_could_see_survives_a_reload() {
    let config = || {
        let mut c = GuardConfig::default();
        c.set(r#"telegram = ips="91.108.4.0/22", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        c
    };
    let old = Guard::new(config());
    let body = r#"{"flows":[{"udp":false,"local":"192.168.1.5:51000","remote":"91.108.4.10:443","pid":77,"path":"/Applications/T.app/Contents/MacOS/T"},{"udp":false,"local":"192.168.1.5:51001","remote":"1.1.1.1:443","pid":78,"path":"/usr/bin/x"}]}"#;
    let t0 = Instant::now();
    old.sweep_fed(body, t0).unwrap();
    old.note_own_view(30, t0);
    let before: serde_json::Value = serde_json::from_str(&old.monitor_json()).unwrap();
    let new = Guard::new(config());
    new.inherit(&old, &|_| true);
    let after: serde_json::Value = serde_json::from_str(&new.monitor_json()).unwrap();
    for key in ["processes", "sees_all", "own_processes", "fed"] {
        assert_eq!(after[key], before[key], "{key}");
    }
    assert!(after["processes"].as_u64().unwrap_or(0) > 1 || after["own_processes"].as_u64() == Some(30));
}

#[test]
fn sockets_the_app_sends_are_swept_like_the_cores_own() {
    let mut c = GuardConfig::default();
    c.set(r#"telegram = ips="91.108.4.0/22", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    let g = Guard::new(c);
    let body = r#"{"flows":[{"udp":false,"local":"192.168.1.5:51000","remote":"91.108.4.10:443","pid":77,"path":"/Applications/T.app/Contents/MacOS/T"}]}"#;
    let t0 = Instant::now();
    assert!(!g.fed_recently(t0));
    assert!(g.sweep_fed(body, t0).unwrap().is_empty(), "the grace period holds here too");
    assert!(g.fed_recently(t0 + Duration::from_secs(4)), "so the core's own blind sweep stands aside");
    let leaks = g.sweep_fed(body, t0 + BYPASS_GRACE).unwrap();
    assert_eq!(leaks.len(), 1);
    assert_eq!(leaks[0].path.as_deref(), Some("/Applications/T.app/Contents/MacOS/T"));
    assert!(g.status_json(&|_| Vec::new()).contains(r#""sees_all":false"#));
    assert!(g.sweep_fed("{}", t0).is_err());
    // Once the core's own sweep sees other programs, the app's list is set aside.
    g.note_own_view(30, t0 + BYPASS_GRACE * 2);
    assert!(g.sees_for_itself(t0 + BYPASS_GRACE * 2));
    assert!(g.sweep_fed(body, t0 + BYPASS_GRACE * 2).unwrap().is_empty());
    assert!(!g.fed_recently(t0 + Duration::from_secs(60)));
}

#[test]
fn sockets_leaving_without_sluice_are_found_and_leaks_named() {
    let mut c = GuardConfig::default();
    c.set(r#"telegram = apps="exe:telegram-cli", ips="91.108.4.0/22", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    let mut g = Guard::new(c);
    g.fake_range = Some("198.18.0.0/15".parse().unwrap());
    let flow = |pid: i32, local: &str, remote: &str| crate::process::Flow { udp: false, local: local.parse().unwrap(), remote: remote.parse().unwrap(), pid };
    let paths = |pid: i32| {
        Some(
            match pid {
                10 => "/opt/tg/telegram-cli",
                11 => "/Applications/Other.app/Contents/MacOS/Other",
                _ => "/usr/bin/x",
            }
            .to_string(),
        )
    };
    let flows = [
        flow(10, "192.168.1.5:50000", "149.154.167.51:443"),                 // the guarded program, straight out
        flow(11, "192.168.1.5:50001", "91.108.4.10:443"),                    // any program, to Telegram's addresses
        flow(11, "192.168.1.5:50002", "93.184.216.34:443"),                  // unrelated program, unrelated address
        flow(11, "192.168.1.5:50003", "198.18.0.7:443"),                     // a fake address: Sluice's
        flow(11, "192.168.1.5:50004", "192.168.1.1:80"),                     // the local network
        flow(11, "127.0.0.1:50005", "127.0.0.1:6152"),                       // to Sluice's proxy
        flow(10, "198.18.0.1:50006", "149.154.167.51:443"),                  // carried through the tunnel
        flow(10, "198.18.0.1:50008", "149.154.167.51:443"),                  // through the tunnel of a core before a restart
        flow(10, "[fdfe:dcba:9876::1]:50009", "[2001:67c:4e8:f004::9]:443"), // IPv6 into the tunnel, not carried
        flow(99, "192.168.1.5:50007", "149.154.167.51:443"),                 // Sluice itself
    ];
    let carried: std::collections::HashSet<(bool, u16)> = [(false, 50006)].into();
    let t0 = Instant::now();
    assert!(g.sweep(&flows, &carried, 99, true, &paths, t0).is_empty(), "nothing counts before the grace period");
    let found = g.sweep(&flows, &carried, 99, true, &paths, t0 + BYPASS_GRACE);
    let mut leaks: Vec<_> = found.iter().map(|b| (b.pid, b.remote.to_string(), b.index)).collect();
    leaks.sort();
    assert_eq!(leaks, vec![(10, "149.154.167.51:443".into(), Some(0)), (11, "91.108.4.10:443".into(), Some(0))]);
    assert!(g.sweep(&flows, &carried, 99, true, &paths, t0 + BYPASS_GRACE * 2).is_empty(), "each socket is counted once");
    let status = g.status_json(&|_| Vec::new());
    assert!(status.contains(r#""remote":"93.184.216.34:443""#), "other bypasses are listed apart: {status}");
    assert!(status.contains(r#""sees_all":true"#));
    // A socket that closes before the grace period never counts.
    let short = [flow(10, "192.168.1.5:50100", "149.154.167.51:443")];
    g.sweep(&short, &carried, 99, true, &paths, t0);
    g.sweep(&[], &carried, 99, true, &paths, t0 + Duration::from_secs(1));
    assert!(g.sweep(&short, &carried, 99, true, &paths, t0 + BYPASS_GRACE).is_empty(), "it starts over when it reappears");
    assert!(!leaves_for_internet("100.100.1.1".parse().unwrap(), None), "carrier-grade NAT and Tailscale stay local");
    assert!(!leaves_for_internet("fe80::1".parse().unwrap(), None));
    assert!(!leaves_for_internet("::7f00:1".parse().unwrap(), None), "127.0.0.1 in the IPv4-compatible form is this Mac");
    assert!(!leaves_for_internet("::c0a8:101".parse().unwrap(), None), "and 192.168.1.1 the local network");
    assert!(leaves_for_internet("2001:4860::1".parse().unwrap(), None));
}

/// 2026-11-25: Surge's TUN held 198.18.0.1 like Sluice's. A socket bound there is only
/// Sluice's when no other interface holds that address; otherwise only carried ones are.
#[test]
fn a_tunnel_address_another_interface_holds_is_not_proof_of_sluice() {
    let mut c = GuardConfig::default();
    c.set(r#"telegram = apps="exe:telegram-cli", ips="91.108.4.0/22", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    let mut g = Guard::new(c);
    g.fake_range = Some("198.18.0.0/15".parse().unwrap());
    let flow = |port: u16| crate::process::Flow {
        udp: false,
        local: format!("198.18.0.1:{port}").parse().unwrap(),
        remote: "149.154.167.51:443".parse().unwrap(),
        pid: 10,
    };
    let paths = |_: i32| Some("/opt/tg/telegram-cli".to_string());
    let carried: std::collections::HashSet<(bool, u16)> = [(false, 50006)].into();
    let t0 = Instant::now();
    let flows = [flow(50006), flow(50008)];
    g.sweep(&flows, &carried, 99, true, &paths, t0);
    assert!(g.sweep(&flows, &carried, 99, true, &paths, t0 + BYPASS_GRACE).is_empty(), "only Sluice's tunnel holds the address");
    g.note_tunnel_addresses_elsewhere(["198.18.0.1".parse().unwrap()].into());
    let flows = [flow(50006), flow(50010)];
    g.sweep(&flows, &carried, 99, true, &paths, t0 + BYPASS_GRACE * 2);
    let found = g.sweep(&flows, &carried, 99, true, &paths, t0 + BYPASS_GRACE * 3);
    assert_eq!(found.iter().map(|b| b.remote.to_string()).collect::<Vec<_>>(), ["149.154.167.51:443"], "the uncarried one went out another tunnel");
}

#[cfg(target_os = "macos")]
#[test]
fn apps_signed_by_the_vendor_are_the_service() {
    let app = "/Applications/Claude.app/Contents/MacOS/Claude";
    if !std::path::Path::new(app).exists() {
        return;
    }
    assert_eq!(team_identifier("/Applications/Claude.app").as_deref(), Some("Q6L2SF6YDW"));
    assert_eq!(team_identifier("/bin/ls"), None, "Apple's own code carries no Team ID");
    let mut c = GuardConfig::default();
    c.set(r#"claude = teams=q6l2sf6ydw, domains=claude.ai, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    let g = Guard::new(c);
    assert_eq!(g.matches(&Target::new("sentry.example.net", 443), Some(app)), Some(0));
    assert_eq!(g.matches(&Target::new("sentry.example.net", 443), Some("/bin/ls")), None);
    // Another developer's signed app using the service is a third party, not a suspect.
    let other = "/Applications/Telegram.app/Contents/MacOS/Telegram";
    if team_identifier("/Applications/Telegram.app").is_some() {
        g.matches(&Target::new("claude.ai", 443), Some(other));
        assert!(g.suspects().is_empty(), "a program signed by another developer is not suspected");
    }
}

#[test]
fn scripts_run_by_an_interpreter_are_named_by_their_package() {
    let args = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    assert_eq!(
        script_from_arguments(&args(&["node", "--no-warnings", "/opt/homebrew/lib/node_modules/@google/gemini-cli/bundle/gemini.js"])),
        Some("npm:@google/gemini-cli".into())
    );
    assert_eq!(
        script_from_arguments(&args(&["node", "/usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js"])),
        Some("npm:@anthropic-ai/claude-code".into())
    );
    assert_eq!(script_from_arguments(&args(&["python3", "-u", "/Users/x/tools/fetch.py"])), Some("script:fetch".into()));
    assert_eq!(script_from_arguments(&args(&["node"])), None, "a REPL runs no script");
    assert_eq!(script_identity("/usr/bin/curl", 1), None, "only interpreters");
    assert_eq!(interpreter_name("python3.12"), "python");
    assert_eq!(interpreter_name("Python"), "python");
    assert_eq!(interpreter_name("ruby3.3"), "ruby");
    assert_eq!(interpreter_name("claude"), "claude");
}

#[cfg(target_os = "macos")]
#[test]
fn reads_this_process_arguments() {
    let own = process_arguments(std::process::id() as i32).expect("own argv");
    assert_eq!(
        own.first().map(|a| a.rsplit('/').next().unwrap_or(a).to_string()),
        std::env::current_exe().ok().and_then(|p| p.file_name().map(|n| n.to_string_lossy().into_owned()))
    );
}

#[test]
fn address_ranges_and_read_names_are_guarded() {
    let mut c = GuardConfig::default();
    c.set(r#"telegram = apps=org.telegram.desktop, ips="91.108.4.0/22,2001:b28:f23d::/48", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    c.set(r#"chatgpt = domains=chatgpt.com, companions=statsigapi.net, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
    let g = Guard::new(c);
    assert_eq!(g.matches(&Target::new("91.108.4.17", 443), None), Some(0), "a Telegram address from any program");
    assert_eq!(g.matches(&Target::new("2001:b28:f23d::a", 443), None), Some(0));
    assert_eq!(g.matches(&Target::new("91.108.9.1", 443), None), None);
    assert!(g.names_guarded("chatgpt.com") && g.names_guarded("ab.chatgpt.com") && g.names_guarded("events.statsigapi.net"));
    assert!(!g.names_guarded("example.com"));
    assert!(GuardConfig::default().set(r#"x = ips=0.0.0.0/4, policy=P, expect-ip=203.0.113.1"#).is_err(), "too wide");
    assert!(GuardConfig::default().set(r#"x = ips=91.108.4.0/22, policy=P, expect-ip=203.0.113.1"#).is_ok(), "ranges alone are enough");
}

#[test]
fn judges_every_way_an_exit_can_be_wrong() {
    let d = def();
    let ok: IpAddr = "203.0.113.7".parse().unwrap();
    let other: IpAddr = "198.51.100.4".parse().unwrap();
    let real: IpAddr = "192.0.2.50".parse().unwrap();
    assert_eq!(judge(&d, &[Ok(ok), Ok(ok), Ok(ok)], &[real]).0, State::Verified);
    assert_eq!(judge(&d, &[Ok(other), Ok(other), Ok(other)], &[real]).0, State::Mismatch);
    assert_eq!(
        judge(&d, &[Ok(ok), Ok("203.0.113.8".parse().unwrap()), Ok(ok)], &[real]).0,
        State::Unstable,
        "two allowed addresses still mean the exit rotates"
    );
    assert_eq!(judge(&d, &[Ok(real), Ok(real), Ok(real)], &[real]).0, State::Leak);
    assert_eq!(judge(&d, &[Ok(ok), Ok(real), Ok(ok)], &[real]).0, State::Leak, "one leaking sample is a leak");
    assert_eq!(judge(&d, &[Err("x".into()), Err("y".into())], &[]).0, State::Failed);
    assert_eq!(judge(&d, &[Ok(ok), Err("y".into()), Err("z".into())], &[]).0, State::Failed, "one answer is not enough");
    assert_eq!(judge(&d, &[Ok(ok), Ok(ok), Err("z".into())], &[]).0, State::Verified);
    assert_eq!(judge(&d, &vec![Ok("2001:db8::9".parse().unwrap()); 3], &[]).0, State::Verified);
}

#[test]
fn reads_trace_json_and_plain_answers() {
    assert_eq!(parse_answer(b"fl=1\nh=chatgpt.com\nip=203.0.113.7\nts=1\nloc=US\n").unwrap().to_string(), "203.0.113.7");
    assert_eq!(parse_answer(br#"{"ip":"2001:db8::1"}"#).unwrap().to_string(), "2001:db8::1");
    assert_eq!(parse_answer(b"198.51.100.4\n").unwrap().to_string(), "198.51.100.4");
    assert!(parse_answer(b"<html>blocked</html>").is_err());
}

#[test]
fn recognises_apps_own_encrypted_dns() {
    for (host, port) in [
        ("dns.google", 443),
        ("chrome.cloudflare-dns.com", 443),
        ("abc123.dns.nextdns.io", 443),
        ("1.1.1.1", 443),
        ("2606:4700:4700::1111", 443),
        ("dns.example", 853),
        ("203.0.113.9", 853),
    ] {
        let target = Target::parse_authority(&format!("{}:{port}", if host.contains(':') { format!("[{host}]") } else { host.into() }), port).unwrap();
        assert!(encrypted_dns(&target).is_some(), "{host}:{port}");
    }
    for (host, port) in [("dns.google", 53), ("chatgpt.com", 443), ("1.1.1.1", 80), ("notcloudflare-dns.com", 443)] {
        assert!(encrypted_dns(&Target::new(host, port)).is_none(), "{host}:{port}");
    }
}

#[test]
fn ports_limit_app_matches_only() {
    let mut c = GuardConfig::default();
    c.set("mail = apps=com.apple.webkit.networking, domains=openai.com, ports=\"80,443\", policy=P, expect-ip=203.0.113.7").unwrap();
    assert_eq!(c.defs[0].ports, [80, 443]);
    assert!(GuardConfig::default().set("m = domains=x.com, ports=443, policy=P, expect-ip=1.2.3.4").is_err(), "ports needs apps");
    assert!(GuardConfig::default().set("m = apps=a, ports=0, policy=P, expect-ip=1.2.3.4").is_err());
    let g = Guard::new(c);
    g.bundles.lock().insert("/x/WebKit.Networking".into(), Some("com.apple.webkit.networking".into()));
    assert_eq!(g.matches(&Target::new("pixel.mailer.example", 443), Some("/x/WebKit.Networking")), Some(0));
    assert_eq!(g.matches(&Target::new("imap.mail.example", 993), Some("/x/WebKit.Networking")), None, "IMAP stays out");
    assert_eq!(g.matches(&Target::new("openai.com", 993), None), Some(0), "domains match on any port");
}

#[test]
fn finds_the_outer_bundle_identifier() {
    let root = std::env::temp_dir().join(format!("sluice-guard-{}", std::process::id()));
    let helper = root.join("Outer.app/Contents/Frameworks/Inner Helper.app/Contents/MacOS");
    std::fs::create_dir_all(&helper).unwrap();
    let mut dict = plist::Dictionary::new();
    dict.insert("CFBundleIdentifier".into(), "Test.Outer.App".into());
    plist::Value::Dictionary(dict).to_file_binary(root.join("Outer.app/Contents/Info.plist")).unwrap();
    let path = helper.join("Inner Helper");
    assert_eq!(bundle_identifier(path.to_str().unwrap()).as_deref(), Some("test.outer.app"));
    assert_eq!(bundle_identifier("/usr/bin/curl"), None);
    let xpc = root.join("WebKit.framework/XPCServices/Net.xpc/Contents/MacOS");
    std::fs::create_dir_all(&xpc).unwrap();
    let mut dict = plist::Dictionary::new();
    dict.insert("CFBundleIdentifier".into(), "com.apple.WebKit.Networking".into());
    plist::Value::Dictionary(dict).to_file_xml(root.join("WebKit.framework/XPCServices/Net.xpc/Contents/Info.plist")).unwrap();
    assert_eq!(
        bundle_identifier(xpc.join("Net").to_str().unwrap()).as_deref(),
        Some("com.apple.webkit.networking"),
        "an XPC service outside any app: the WebKit network process for Safari and Mail"
    );
    std::fs::remove_dir_all(root).ok();
}
