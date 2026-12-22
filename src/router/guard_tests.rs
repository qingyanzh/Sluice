use super::*;
use crate::rule::Proto;
use std::sync::atomic::{AtomicUsize, Ordering};

const CONFIG: &str =
    "[Proxy]\nGood = trojan, 203.0.113.1, 443, password=x\nOther = trojan, 203.0.113.2, 443, password=x\nBad = trojan, 203.0.113.3, 443, password=x\n\
    [Proxy Group]\nAI = select, Good, Other, Bad\n\
    [Egress Guard]\nchatgpt = domains=\"chatgpt.com,openai.com\", mode=route, policy=AI, expect-ip=\"198.51.100.0/28\"\n\
    [Rule]\nDOMAIN-SUFFIX,chatgpt.com,DIRECT\nFINAL,DIRECT\n";

/// Good and Other exit inside the range, Bad outside it; DIRECT is this machine.
fn guarded(exits: impl Fn(&str) -> Result<IpAddr> + Send + Sync + 'static) -> (Router, Arc<AtomicUsize>) {
    let mut router = Router::new(&Config::parse(CONFIG).unwrap()).unwrap();
    let probes = Arc::new(AtomicUsize::new(0));
    let (count, exits) = (probes.clone(), Arc::new(exits));
    router.set_guard_probe(Arc::new(move |node, _url| {
        if node != "DIRECT" {
            count.fetch_add(1, Ordering::SeqCst);
        }
        let answer = exits(&node);
        Box::pin(async move { answer })
    }));
    (router, probes)
}

fn standard(node: &str) -> Result<IpAddr> {
    Ok(match node {
        "Good" => "198.51.100.1",
        "Other" => "198.51.100.2",
        "Bad" => "203.0.113.200",
        _ => "192.0.2.50",
    }
    .parse()
    .unwrap())
}

fn chatgpt() -> Target {
    Target::new("api.chatgpt.com", 443)
}

#[tokio::test]
async fn retirement_cancels_guard_checks_waiting_for_a_probe() {
    let started = Arc::new(tokio::sync::Notify::new());
    let release = Arc::new(tokio::sync::Notify::new());
    let dropped = Arc::new(AtomicUsize::new(0));
    struct PendingProbe(Arc<AtomicUsize>);
    impl Drop for PendingProbe {
        fn drop(&mut self) {
            self.0.fetch_add(1, Ordering::SeqCst);
        }
    }
    let mut router = Router::new(&Config::parse(&CONFIG.replace("chatgpt", "retirement-probe")).unwrap()).unwrap();
    router.set_guard_probe(Arc::new({
        let (started, release, dropped) = (started.clone(), release.clone(), dropped.clone());
        move |_, _| {
            let (started, release, pending) = (started.clone(), release.clone(), PendingProbe(dropped.clone()));
            Box::pin(async move {
                let _pending = pending;
                started.notify_one();
                release.notified().await;
                Ok("198.51.100.1".parse().unwrap())
            })
        }
    }));
    let router = Arc::new(router);
    router.spawn_health_checks();
    tokio::time::timeout(Duration::from_secs(1), started.notified()).await.unwrap();
    router.retire();
    // Make the awaited probe ready too: cancellation must win over its result.
    release.notify_waiters();
    tokio::time::timeout(Duration::from_secs(1), async {
        while dropped.load(Ordering::SeqCst) == 0 {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    assert!(router.guard.exit(0, "Good").is_none(), "a retired check must not record or publish its result");
}

#[tokio::test]
async fn guarded_traffic_takes_a_verified_node_whatever_the_rules_and_mode_say() {
    let (router, probes) = guarded(standard);
    let d = router.decide(&chatgpt()).await.unwrap();
    assert_eq!((d.rule.as_str(), d.outbound.as_str()), ("GUARD,chatgpt", "Good"), "a DIRECT rule does not apply");
    assert_eq!(probes.load(Ordering::SeqCst), 3, "three samples");
    router.set_mode(Mode::Direct);
    assert_eq!(router.decide(&chatgpt()).await.unwrap().outbound, "Good", "direct mode does not apply either");
    router.set_mode(Mode::Global);
    assert_eq!(router.decide(&chatgpt()).await.unwrap().outbound, "Good");
    assert_eq!(probes.load(Ordering::SeqCst), 3, "a fresh result is reused");
    assert_eq!(router.decide(&Target::new("example.com", 443)).await.unwrap().rule, "GLOBAL-MODE", "unguarded traffic is untouched");
}

#[tokio::test]
async fn an_address_carrying_a_guarded_name_is_guarded() {
    let (router, _) = guarded(standard);
    let mut ctx = ConnInfo::new(Proto::Tcp, None, None, 443);
    ctx.sniffed_domain = Some("ab.chatgpt.com".into());
    let d = router.decide_with(&Target::new("104.18.32.47", 443), &ctx).await.unwrap();
    assert_eq!((d.rule.as_str(), d.outbound.as_str()), ("GUARD,chatgpt", "Good"), "its own DoH or a cached answer does not escape");
    let plain = ConnInfo::new(Proto::Tcp, None, None, 443);
    assert_ne!(router.decide_with(&Target::new("104.18.32.47", 443), &plain).await.unwrap().rule, "GUARD,chatgpt");
    // A domain whose connection names another service is that service's.
    let d = router.decide_with(&Target::new("cdn.example.org", 443), &ctx).await.unwrap();
    assert_eq!(d.rule, "GUARD,chatgpt", "the name inside wins over the name asked for");
}

#[tokio::test]
async fn a_mismatched_selection_falls_back_to_a_verified_node_or_is_rejected() {
    let (router, _) = guarded(standard);
    assert_eq!(router.decide(&chatgpt()).await.unwrap().outbound, "Good");
    router.select("AI", "Bad").unwrap();
    let d = router.decide(&chatgpt()).await.unwrap();
    assert_eq!(d.outbound, "Good", "another node of the guard's policy already verified");
    let (router, _) = guarded(standard);
    router.select("AI", "Bad").unwrap();
    let d = router.decide(&chatgpt()).await.unwrap();
    assert_eq!(d.outbound, "REJECT", "nothing verified yet: rejected, never sent through Bad");
    assert!(d.notes[0].detail.as_deref().unwrap().contains("outside 198.51.100.0/28"), "{:?}", d.notes);
    assert_eq!(router.guard().exit(0, "Bad").unwrap().state, crate::guard::State::Mismatch);
}

#[tokio::test]
async fn leaking_rotating_and_unanswered_exits_are_rejected() {
    // A node that exits from this machine's own address (say, a misconfigured local relay).
    let (router, _) = guarded(|_| Ok("192.0.2.50".parse().unwrap()));
    assert_eq!(router.decide(&chatgpt()).await.unwrap().outbound, "REJECT");
    assert_eq!(router.guard().exit(0, "Good").unwrap().state, crate::guard::State::Leak);

    let turn = AtomicUsize::new(0);
    let (router, _) = guarded(move |node| {
        if node == "DIRECT" {
            standard(node)
        } else {
            Ok(if turn.fetch_add(1, Ordering::SeqCst).is_multiple_of(2) { "198.51.100.1" } else { "198.51.100.3" }.parse().unwrap())
        }
    });
    assert_eq!(router.decide(&chatgpt()).await.unwrap().outbound, "REJECT", "both inside the range, but rotating");
    assert_eq!(router.guard().exit(0, "Good").unwrap().state, crate::guard::State::Unstable);

    let (router, _) = guarded(|node| if node == "DIRECT" { standard(node) } else { Err(anyhow!("connection refused")) });
    let d = router.decide(&chatgpt()).await.unwrap();
    assert_eq!(d.outbound, "REJECT");
    assert_eq!(router.guard().exit(0, "Good").unwrap().state, crate::guard::State::Failed);
    assert!(d.notes[0].detail.as_deref().unwrap().contains("could not check"));
}

#[tokio::test]
async fn guarded_udp_icmp_and_ipv6_are_blocked() {
    let (router, probes) = guarded(standard);
    for proto in [Proto::Udp, Proto::Quic, Proto::Icmp] {
        let d = router.decide_with(&chatgpt(), &ConnInfo::new(proto, None, None, 0)).await.unwrap();
        assert_eq!(d.outbound, "REJECT", "{proto:?}");
    }
    assert!(router.route_udp_decision_with(&chatgpt(), &ConnInfo::new(Proto::Quic, None, None, 0)).await.unwrap().is_none());
    assert_eq!(probes.load(Ordering::SeqCst), 0, "rejected before any check");
    assert!(!router.guard().config.defs[0].udp);
}

#[tokio::test]
async fn retries_stay_on_verified_nodes_and_failures_bring_the_check_forward() {
    let (router, _) = guarded(standard);
    assert_eq!(router.decide(&chatgpt()).await.unwrap().outbound, "Good");
    assert!(router.guard().allows(0, "Good"));
    assert!(!router.guard().allows(0, "Other"), "never checked, so never a retry candidate");
    router.guard().mark_stale(0, "Good");
    assert!(router.guard().allows(0, "Good") && router.guard().wants_refresh(0, "Good"));
}

#[tokio::test]
async fn every_connection_of_a_guarded_app_is_guarded_whatever_its_domain() {
    let root = std::env::temp_dir().join(format!("sluice-guard-app-{}", std::process::id()));
    let bin = root.join("Chat.app/Contents/Frameworks/Chat Helper.app/Contents/MacOS");
    std::fs::create_dir_all(&bin).unwrap();
    let mut info = plist::Dictionary::new();
    info.insert("CFBundleIdentifier".into(), "com.example.chat".into());
    plist::Value::Dictionary(info).to_file_xml(root.join("Chat.app/Contents/Info.plist")).unwrap();
    let text = CONFIG.replace("chatgpt = domains=\"chatgpt.com,openai.com\"", "chatgpt = apps=com.example.chat");
    let mut router = Router::new(&Config::parse(&text).unwrap()).unwrap();
    router.set_guard_probe(Arc::new(|node, _| {
        let a = standard(&node);
        Box::pin(async move { a })
    }));
    let helper = crate::process::Owner { pid: 7, name: "Chat Helper".into(), path: Some(bin.join("Chat Helper").to_string_lossy().into()) };
    let ctx = ConnInfo::new(Proto::Tcp, Some("127.0.0.1:50000".parse().unwrap()), Some(6152), 6152).with_owner(helper);
    let d = router.decide_with(&Target::new("telemetry.example", 443), &ctx).await.unwrap();
    assert_eq!((d.rule.as_str(), d.outbound.as_str()), ("GUARD,chatgpt", "Good"));
    let other = crate::process::Owner { pid: 8, name: "curl".into(), path: Some("/usr/bin/curl".into()) };
    let ctx = ConnInfo::new(Proto::Tcp, Some("127.0.0.1:50001".parse().unwrap()), Some(6152), 6152).with_owner(other);
    assert_eq!(router.decide_with(&Target::new("telemetry.example", 443), &ctx).await.unwrap().outbound, "DIRECT");
    std::fs::remove_dir_all(root).ok();
}

#[tokio::test]
async fn process_bundle_rules_route_every_process_of_an_app() {
    let root = std::env::temp_dir().join(format!("sluice-bundle-rule-{}", std::process::id()));
    let bin = root.join("Meet.app/Contents/Frameworks/Meet Helper.app/Contents/MacOS");
    std::fs::create_dir_all(&bin).unwrap();
    let mut info = plist::Dictionary::new();
    info.insert("CFBundleIdentifier".into(), "com.example.Meet".into());
    plist::Value::Dictionary(info).to_file_xml(root.join("Meet.app/Contents/Info.plist")).unwrap();
    let router =
        Router::new(&Config::parse("[Proxy]\nHK = trojan, 203.0.113.9, 8443, password=x\n[Rule]\nPROCESS-BUNDLE,com.example.meet,DIRECT\nFINAL,HK\n").unwrap())
            .unwrap();
    let helper = crate::process::Owner { pid: 9, name: "Meet Helper".into(), path: Some(bin.join("Meet Helper").to_string_lossy().into()) };
    let ctx = ConnInfo::new(Proto::Tcp, Some("127.0.0.1:50002".parse().unwrap()), Some(6152), 6152).with_owner(helper);
    assert_eq!(router.decide_with(&Target::new("media.example", 443), &ctx).await.unwrap().outbound, "DIRECT", "a helper of the app matches");
    let other = crate::process::Owner { pid: 10, name: "curl".into(), path: Some("/usr/bin/curl".into()) };
    let ctx = ConnInfo::new(Proto::Tcp, Some("127.0.0.1:50003".parse().unwrap()), Some(6152), 6152).with_owner(other);
    assert_eq!(router.decide_with(&Target::new("media.example", 443), &ctx).await.unwrap().outbound, "HK");
    std::fs::remove_dir_all(root).ok();
}

#[tokio::test]
async fn strict_mode_refuses_apps_own_encrypted_dns_but_not_sluices() {
    let (router, _) = guarded(standard);
    let client = || ConnInfo::new(Proto::Tcp, Some("127.0.0.1:50000".parse().unwrap()), Some(6152), 6152).with_process("Chrome");
    let d = router.decide_with(&Target::new("dns.google", 443), &client()).await.unwrap();
    assert_eq!((d.rule.as_str(), d.outbound.as_str()), ("GUARD-DNS", "REJECT"));
    assert_eq!(router.decide_with(&Target::new("1.1.1.1", 853), &client()).await.unwrap().outbound, "REJECT");
    assert_eq!(router.decide(&Target::new("dns.google", 443)).await.unwrap().outbound, "DIRECT", "Sluice's own lookups have no client");
    let relaxed = CONFIG.replace("[Egress Guard]\n", "[Egress Guard]\nstrict = false\n");
    let router = Router::new(&Config::parse(&relaxed).unwrap()).unwrap();
    assert_eq!(router.decide_with(&Target::new("dns.google", 443), &client()).await.unwrap().outbound, "DIRECT", "only strict mode");
}

const WATCH: &str = "[Proxy]\nGood = trojan, 203.0.113.1, 443, password=x\nBad = trojan, 203.0.113.3, 443, password=x\n\
    [Proxy Group]\nAI = select, Good, Bad, DIRECT\n\
    [Egress Guard]\nchatgpt = domains=chatgpt.com, expect-ip=198.51.100.0/28\n\
    [Rule]\nDOMAIN-SUFFIX,chatgpt.com,AI\nFINAL,DIRECT\n";

fn watching() -> Router {
    let mut router = Router::new(&Config::parse(WATCH).unwrap()).unwrap();
    router.set_guard_probe(Arc::new(|node, _| {
        let a = standard(&node);
        Box::pin(async move { a })
    }));
    router
}

#[tokio::test]
async fn manual_checks_follow_watch_rules_and_preserve_the_selected_node() {
    let router = watching();
    assert!(router.guard_def_nodes(0).is_empty(), "watch mode has no fixed policy");
    assert_eq!(router.guard_check_nodes(0).await, ["Good"]);
    router.select("AI", "Bad").unwrap();
    assert_eq!(router.guard_check_nodes(0).await, ["Bad"]);
    router.select("AI", "DIRECT").unwrap();
    assert!(router.guard_check_nodes(0).await.is_empty(), "direct traffic has no proxy exit to verify");
    assert_eq!(router.resolve("AI").unwrap(), "DIRECT");
    let (route, _) = guarded(standard);
    assert_eq!(route.guard_check_nodes(0).await, route.guard_def_nodes(0));
}

#[tokio::test]
async fn watch_mode_keeps_the_rules_path_and_only_lets_a_verified_exit_through() {
    let router = watching();
    let d = router.decide(&chatgpt()).await.unwrap();
    assert_eq!((d.rule.as_str(), d.outbound.as_str()), ("DOMAIN-SUFFIX,chatgpt.com", "Good"), "the rule's own path");
    assert_eq!(d.guard, Some(0));
    router.select("AI", "Bad").unwrap();
    let d = router.decide(&chatgpt()).await.unwrap();
    assert_eq!(d.outbound, "REJECT", "Good is verified, but watch mode never switches nodes");
    assert_eq!(d.rule, "GUARD,chatgpt");
    let status: serde_json::Value = serde_json::from_str(&router.guard().status_json(&|p| router.guard_policy_nodes(p))).unwrap();
    let block = &status["guards"][0]["recent"][0];
    assert_eq!(
        (block["target"].as_str(), block["node"].as_str(), block["ips"][0].as_str()),
        (Some("api.chatgpt.com:443"), Some("Bad"), Some("203.0.113.200")),
        "the card shows what was refused, through which node and its exit"
    );
    let logged = router.decide_logged(&chatgpt(), &ConnInfo::default()).await.unwrap();
    let status: serde_json::Value = serde_json::from_str(&router.guard().status_json(&|p| router.guard_policy_nodes(p))).unwrap();
    assert_eq!(status["guards"][0]["recent"][0]["request_id"].as_u64(), Some(logged.record), "a block links to its request record");
    assert!(status["guards"][0]["recent"][1]["request_id"].is_null(), "an unlogged decision has no record");
    router.select("AI", "DIRECT").unwrap();
    let d = router.decide(&chatgpt()).await.unwrap();
    assert_eq!(d.outbound, "REJECT");
    assert!(d.notes[0].detail.as_deref().unwrap().contains("sends it directly"), "{:?}", d.notes);
    router.select("AI", "Good").unwrap();
    router.set_mode(Mode::Direct);
    assert_eq!(router.decide(&chatgpt()).await.unwrap().outbound, "REJECT", "direct mode is caught, not rerouted");
    router.set_mode(Mode::Global);
    router.select_global("Good").unwrap();
    assert_eq!(router.decide(&chatgpt()).await.unwrap().outbound, "Good", "global mode's own node, verified");
    router.set_mode(Mode::Rule);
    assert_eq!(router.decide(&Target::new("example.com", 443)).await.unwrap().outbound, "DIRECT", "others untouched");
}

#[tokio::test]
async fn route_mode_uses_its_own_exit_nodes_in_order_groups_and_single_nodes_alike() {
    // Bad first (rejected after its check), then the group whose current choice is Good.
    let text = CONFIG.replace("mode=route, policy=AI", "mode=route, nodes=\"Bad,AI\"");
    let mut router = Router::new(&Config::parse(&text).unwrap()).unwrap();
    router.set_guard_probe(Arc::new(|node, _| {
        let a = standard(&node);
        Box::pin(async move { a })
    }));
    assert_eq!(router.guard().config.defs[0].nodes, ["Bad", "AI"]);
    assert_eq!(router.guard_route_nodes(0, &chatgpt()).iter().map(|(n, _)| n.as_str()).collect::<Vec<_>>(), ["Bad", "Good", "Other"]);
    let mut checked = router.guard_def_nodes(0);
    checked.sort();
    assert_eq!(checked, ["Bad", "Good", "Other"], "\"check now\" covers a route-mode guard's own exit nodes");
    // Good gets checked by the first decision's fallback only once it is verified; check it.
    router.guard().verify(&router, 0, "Good").await;
    let d = router.decide(&chatgpt()).await.unwrap();
    assert_eq!((d.outbound.as_str(), d.policy.as_str()), ("Good", "AI"), "the first verified candidate, under its group");
    for bad in ["mode=route, nodes=\"Missing\"", "mode=route, nodes=\"DIRECT\"", "nodes=\"Good\""] {
        let text = CONFIG.replace("mode=route, policy=AI", bad);
        assert!(Config::parse(&text).and_then(|c| Router::new(&c)).is_err(), "{bad}");
    }
}

#[tokio::test]
async fn switching_nodes_or_modes_closes_guarded_connections_so_they_are_checked_again() {
    let (router, _) = guarded(standard);
    let open = |target: &str| {
        crate::live::register(crate::live::ConnMeta {
            network: "TCP",
            target: target.into(),
            src: None,
            rule: "GUARD,chatgpt".into(),
            policy: "AI".into(),
            chain: vec![],
            outbound: "Good".into(),
            process: None,
            client: Default::default(),
            traffic: Default::default(),
            guard: target.contains("chatgpt").then(|| "chatgpt".into()),
            name: None,
            lookup: None,
        })
    };
    let guarded_conn = open("reroute.chatgpt.com:443");
    let other = open("reroute-other.example:443");
    router.select("AI", "Other").unwrap();
    assert!(guarded_conn.is_closed(), "an old Codex conversation must not keep using the previous node");
    assert!(!other.is_closed(), "unguarded traffic is left alone");
    let again = open("reroute2.chatgpt.com:443");
    router.set_mode(Mode::Global);
    assert!(again.is_closed());
    crate::live::unregister(other.id);
    crate::live::unregister(guarded_conn.id);
    crate::live::unregister(again.id);
}

#[tokio::test]
async fn a_dual_stack_node_is_told_apart_and_an_exit_family_checks_it_over_that_family() {
    // The node's server has both: it picks IPv6 when handed a name, IPv4 when told to.
    let dual: crate::guard::ProbeFn = Arc::new(|node, url| {
        let ip: IpAddr = if node == "DIRECT" {
            "192.0.2.50"
        } else if url.ends_with("#ipv4") {
            "198.51.100.1"
        } else {
            "2001:db8::9"
        }
        .parse()
        .unwrap();
        Box::pin(async move { Ok(ip) })
    });
    let mut any = Router::new(&Config::parse(CONFIG).unwrap()).unwrap();
    any.set_guard_probe(dual.clone());
    any.guard().verify(&any, 0, "Good").await;
    assert!(!any.guard().allows(0, "Good"), "the node leaves over IPv6, outside the allowed IPv4");
    let exit = any.guard().exit(0, "Good").unwrap();
    assert!(crate::guard::dual_stack(&any.guard().config.defs[0], &exit), "told apart from a wrong node");
    assert!(any.guard_reason(0, "Good").contains("both IPv4 and IPv6"));
    let v4 = CONFIG.replace("expect-ip=\"198.51.100.0/28\"", "expect-ip=\"198.51.100.0/28\", exit-family=ipv4");
    let mut family = Router::new(&Config::parse(&v4).unwrap()).unwrap();
    family.set_guard_probe(dual);
    family.guard().verify(&family, 0, "Good").await;
    assert!(family.guard().allows(0, "Good"), "checked over IPv4, the way its connections go");
    assert!(family.guard().status_json(&|_| vec!["Good".into()]).contains("\"exit_family\":\"ipv4\""));
    // HTTP/MITM and rule-set downloads open a decided outbound later; they must keep
    // the guard's family instead of letting the node pick (`connect_decided`).
    let d = family.decide(&Target::new("chatgpt.com", 443)).await.unwrap();
    assert!(d.guard.is_some());
    assert_eq!(family.exit_family(&d), crate::guard::ExitFamily::V4);
    let plain = family.decide(&Target::new("unguarded.example", 443)).await.unwrap();
    assert_eq!(family.exit_family(&plain), crate::guard::ExitFamily::Any);
}

#[test]
fn removing_a_guard_keeps_its_open_connections_while_a_new_guard_reroutes() {
    let two = CONFIG.replace("[Rule]", "claude = domains=\"claude.ai\", mode=route, policy=AI, expect-ip=\"198.51.100.0/28\"\n[Rule]");
    let base = Router::new(&Config::parse(&two).unwrap()).unwrap();
    let open = |target: &str, guard: Option<&str>| {
        crate::live::register(crate::live::ConnMeta {
            network: "TCP",
            target: target.into(),
            src: None,
            rule: "FINAL".into(),
            policy: "AI".into(),
            chain: vec![],
            outbound: "Good".into(),
            process: None,
            client: Default::default(),
            traffic: Default::default(),
            guard: guard.map(Into::into),
            name: None,
            lookup: None,
        })
    };
    let chat = open("removed.chatgpt.com:443", Some("chatgpt"));
    let claude = open("kept.claude.ai:443", Some("claude"));
    let without_chatgpt = two.replace("chatgpt = domains=\"chatgpt.com,openai.com\", mode=route, policy=AI, expect-ip=\"198.51.100.0/28\"\n", "");
    let removed = Router::new(&Config::parse(&without_chatgpt).unwrap()).unwrap();
    removed.reroute_after_reload(&base);
    assert!(!chat.is_closed(), "a conversation whose guard was removed keeps running");
    assert!(!claude.is_closed(), "an unchanged guard's connections are left alone");
    let plain = open("newly.example.org:443", None);
    let added = Router::new(
        &Config::parse(&without_chatgpt.replace("[Rule]", "example = domains=\"example.org\", mode=route, policy=AI, expect-ip=\"198.51.100.0/28\"\n[Rule]"))
            .unwrap(),
    )
    .unwrap();
    added.reroute_after_reload(&removed);
    assert!(plain.is_closed(), "a connection a new guard covers reconnects to be guarded");
    assert!(!claude.is_closed());
    let changed = Router::new(
        &Config::parse(
            &without_chatgpt
                .replace("claude.ai\", mode=route, policy=AI, expect-ip=\"198.51.100.0/28", "claude.ai\", mode=route, policy=AI, expect-ip=\"198.51.100.0/29"),
        )
        .unwrap(),
    )
    .unwrap();
    changed.reroute_after_reload(&removed);
    assert!(claude.is_closed(), "a guard whose allowed exits changed checks its connections again");
    for c in [chat, claude, plain] {
        crate::live::unregister(c.id);
    }
}

#[test]
fn toggling_guard_switches_keeps_guarded_connections_while_routing_changes_reroute_them() {
    let base = Router::new(&Config::parse(CONFIG).unwrap()).unwrap();
    let switches = CONFIG.replace("[Egress Guard]\n", "[Egress Guard]\nstrict = false\nkill-switch = false\nlocal-dns = false\n");
    assert!(Router::new(&Config::parse(&switches).unwrap()).unwrap().routes_like(&base), "switches only: no interruption");
    let exits = CONFIG.replace("198.51.100.0/28", "198.51.100.0/29");
    assert!(!Router::new(&Config::parse(&exits).unwrap()).unwrap().routes_like(&base), "other allowed exits: check again");
    let rules = CONFIG.replace("FINAL,DIRECT", "DOMAIN,x.test,REJECT\nFINAL,DIRECT");
    assert!(!Router::new(&Config::parse(&rules).unwrap()).unwrap().routes_like(&base));
    let moved = Router::new(&Config::parse(CONFIG).unwrap()).unwrap();
    moved.select("AI", "Other").unwrap();
    assert!(!moved.routes_like(&base), "a different selection is a different path");
}

#[test]
fn changing_webrtc_protection_recreates_cached_direct_flows_both_ways_without_named_guards() {
    for before in [false, true] {
        let make = |on: bool| Router::new(&Config::parse(&format!("[Egress Guard]\nblock-webrtc-leak = {on}\n[Rule]\nFINAL,DIRECT\n")).unwrap()).unwrap();
        let old = make(before);
        let new = make(!before);
        let live = |network, target: &str, outbound: &str| {
            crate::live::register(crate::live::ConnMeta {
                network,
                target: target.into(),
                src: Some("127.0.0.1:30000".into()),
                outbound: outbound.into(),
                ..Default::default()
            })
        };
        let udp = live("UDP", "discovery.example:10000", "DIRECT");
        let tcp = live("TCP", "discovery.example:3478", "DIRECT");
        let ordinary = live("TCP", "web.example:443", "DIRECT");
        let proxied = live("UDP", "discovery.example:3478", "SomeProxy");
        new.reroute_privacy_changes(&old);
        assert!(udp.is_closed() && tcp.is_closed());
        assert!(!ordinary.is_closed() && !proxied.is_closed());
        for c in [udp, tcp, ordinary, proxied] {
            crate::live::unregister(c.id);
        }
    }
}

#[test]
fn changing_only_a_rule_policy_reroutes_guarded_connections() {
    let before = Router::new(&Config::parse(CONFIG).unwrap()).unwrap();
    let after = Router::new(&Config::parse(&CONFIG.replace("FINAL,DIRECT", "FINAL,AI")).unwrap()).unwrap();
    assert!(!after.routes_like(&before));
    let connection = crate::live::register(crate::live::ConnMeta {
        network: "TCP",
        target: "policy-reload.chatgpt.com:443".into(),
        src: None,
        rule: "FINAL".into(),
        policy: "AI".into(),
        chain: vec![],
        outbound: "Good".into(),
        process: None,
        client: Default::default(),
        traffic: Default::default(),
        guard: Some("chatgpt".into()),
        name: None,
        lookup: None,
    });
    after.reroute_after_reload(&before);
    assert!(connection.is_closed());
    crate::live::unregister(connection.id);
}

#[test]
fn switches_parse_and_watch_mode_needs_no_policy() {
    let text = WATCH.replace("[Egress Guard]\n", "[Egress Guard]\nlocal-dns = false\nblock-encrypted-dns = false\nkill-switch = false\n");
    let cfg = Config::parse(&text).unwrap();
    assert!(!cfg.guard.local_dns && !cfg.guard.block_encrypted_dns && !cfg.guard.kill_switch);
    assert!(!cfg.guard.defs[0].route && cfg.guard.defs[0].policy.is_empty());
    assert!(Router::new(&cfg).is_ok());
    let route_without_policy = WATCH.replace("expect-ip=198.51.100.0/28", "mode=route, expect-ip=198.51.100.0/28");
    assert!(Config::parse(&route_without_policy).is_err());
    let route_via_direct = WATCH.replace("expect-ip=198.51.100.0/28", "mode=route, policy=AI, expect-ip=198.51.100.0/28");
    assert!(Router::new(&Config::parse(&route_via_direct).unwrap()).is_err(), "route mode refuses a group that can go direct");
}

#[tokio::test]
async fn encrypted_dns_blocking_has_its_own_switch() {
    let text = CONFIG.replace("[Egress Guard]\n", "[Egress Guard]\nblock-encrypted-dns = false\n");
    let router = Router::new(&Config::parse(&text).unwrap()).unwrap();
    let ctx = ConnInfo::new(Proto::Tcp, Some("127.0.0.1:50000".parse().unwrap()), Some(6152), 6152).with_process("Chrome");
    assert_eq!(router.decide_with(&Target::new("dns.google", 443), &ctx).await.unwrap().outbound, "DIRECT");
}

#[test]
fn a_guard_policy_that_can_reach_direct_does_not_load() {
    for (group, expected) in [("AI = select, Good, DIRECT", "connects directly"), ("AI = select, REJECT", "has no proxy node")] {
        let text = format!("[Proxy]\nGood = trojan, 203.0.113.1, 443, password=x\n[Proxy Group]\n{group}\n[Egress Guard]\nc = domains=chatgpt.com, mode=route, policy=AI, expect-ip=198.51.100.1\n[Rule]\nFINAL,DIRECT\n");
        let error = Router::new(&Config::parse(&text).unwrap()).err().unwrap().to_string();
        assert!(error.contains(expected), "{error}");
    }
    let text = "[Egress Guard]\nc = domains=chatgpt.com, policy=Missing, expect-ip=198.51.100.1\n[Rule]\nFINAL,DIRECT\n";
    assert!(Router::new(&Config::parse(text).unwrap()).is_err());
}

/// The public API's static support is separate from TCP success, and guarded UDP must
/// not open a business socket on a mismatching, unmeasured or changed UDP exit.
#[tokio::test]
async fn guarded_udp_checks_its_own_exit_and_rechecks_after_network_changes() {
    let (mut router, _) = guarded(standard);
    router.guard.config.defs[0].udp = true;
    let samples = Arc::new(AtomicUsize::new(0));
    router.set_guard_datagram_probe(Arc::new({
        let samples = samples.clone();
        move |node, family| {
            assert_eq!(node, "Good");
            assert_eq!(family, crate::guard::ExitFamily::V4);
            samples.fetch_add(1, Ordering::SeqCst);
            Ok(vec!["198.51.100.1".parse().unwrap(); 3])
        }
    }));
    let decision = router.decide_with(&chatgpt(), &ConnInfo::new(Proto::Quic, None, None, 0)).await.unwrap();
    assert_eq!(decision.outbound, "Good");
    for _ in 0..2 {
        assert_eq!(router.guard.ensure_datagram(&router, 0, "Good").await.unwrap(), crate::guard::ExitFamily::V4);
    }
    assert_eq!(samples.load(Ordering::SeqCst), 1);
    let (mut same, _) = guarded(standard);
    same.guard.config.defs[0].udp = true;
    same.guard.inherit(&router.guard, &|_| true);
    assert!(same.guard.datagram_allows(0, "Good", "api.chatgpt.com:443"), "harmless reload keeps the independent UDP measurement");
    let (mut changed, _) = guarded(standard);
    changed.guard.config.defs[0].udp = true;
    changed.guard.inherit(&router.guard, &|_| false);
    assert!(!changed.guard.datagram_allows(0, "Good", "api.chatgpt.com:443"), "node identity changes discard UDP measurements");
    router.guard.recheck_datagram(&router, 0, "Good").await.unwrap();
    assert_eq!(samples.load(Ordering::SeqCst), 2, "manual checks bypass the UDP cache");
    assert!(router.guard.datagram_allows(0, "Good", "api.chatgpt.com:443"));
    router.guard.invalidate_all();
    assert!(!router.guard.datagram_allows(0, "Good", "api.chatgpt.com:443"));
    router.guard.ensure_datagram(&router, 0, "Good").await.unwrap();
    assert_eq!(samples.load(Ordering::SeqCst), 3);
    let status: serde_json::Value = serde_json::from_str(&router.guard_status_json()).unwrap();
    assert_eq!(status["guards"][0]["nodes"][0]["udp_exit"]["state"], "verified");

    let (mut mismatch, _) = guarded(standard);
    mismatch.guard.config.defs[0].udp = true;
    mismatch.set_guard_datagram_probe(Arc::new(|_, _| Ok(vec!["198.51.100.2".parse().unwrap(); 3])));
    assert!(mismatch.guard.ensure_datagram(&mismatch, 0, "Good").await.is_err(), "a different UDP IP inside the allowed range still differs from TCP");
    assert_eq!(mismatch.guard.datagram_status(0, "Good")["state"], "mismatch");
    assert!(!mismatch.guard.datagram_allows(0, "Good", "api.chatgpt.com:443"));
}

#[tokio::test]
async fn guarded_quic_checks_every_datagram_of_the_real_udp_transport() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let proxy_port = listener.local_addr().unwrap().port();
    let relay_port = relay.local_addr().unwrap().port();
    let (seen_tx, mut seen_rx) = tokio::sync::mpsc::channel(4);
    let server = tokio::spawn(async move {
        let (mut wire, _) = listener.accept().await.unwrap();
        let mut hello = [0; 3];
        wire.read_exact(&mut hello).await.unwrap();
        assert_eq!(hello, [5, 1, 0]);
        wire.write_all(&[5, 0]).await.unwrap();
        let mut command = [0; 10];
        wire.read_exact(&mut command).await.unwrap();
        assert_eq!(&command[..4], &[5, 3, 0, 1]);
        let mut response = vec![5, 0, 0, 1, 127, 0, 0, 1];
        response.extend_from_slice(&relay_port.to_be_bytes());
        wire.write_all(&response).await.unwrap();
        let mut buf = [0; 2048];
        loop {
            tokio::select! {
                packet=relay.recv_from(&mut buf)=>{let (len,_)=packet.unwrap();if seen_tx.send(buf[..len].to_vec()).await.is_err(){break;}},
                ended=wire.read_u8()=>{let _=ended;break;}
            }
        }
    });
    let config=Config::parse(&format!("[Proxy]\nS=socks5,127.0.0.1,{proxy_port}\n[Egress Guard]\nservice=ips=203.0.113.0/24,mode=route,policy=S,expect-ip=198.51.100.9,udp=quic\n[Rule]\nFINAL,DIRECT\n")).unwrap();
    let mut router = Router::new(&config).unwrap();
    router.set_guard_probe(Arc::new(|node, _| Box::pin(async move { Ok(if node == "DIRECT" { "192.0.2.5" } else { "198.51.100.9" }.parse().unwrap()) })));
    router.set_guard_datagram_probe(Arc::new(|_, _| Ok(vec!["198.51.100.9".parse().unwrap(); 3])));
    let router = Arc::new(router);
    let target = Target::new("203.0.113.2", 443);
    let ctx = ConnInfo::new(Proto::Quic, None, None, 0);
    let decision = router.route_udp_decision_with(&target, &ctx).await.unwrap().unwrap();
    let pipe = router.open_udp_decided(&decision, &target).await.unwrap();
    let initial = vec![0xc0, 0, 0, 0, 1, 0, 0];
    pipe.tx.send(crate::udp::Packet { addr: target.clone(), data: initial.clone() }).await.unwrap();
    let packet = tokio::time::timeout(Duration::from_secs(2), seen_rx.recv()).await.unwrap().unwrap();
    assert!(packet.ends_with(&initial));
    let (_, stun) = crate::guard::udp::request();
    pipe.tx.send(crate::udp::Packet { addr: target, data: stun }).await.unwrap();
    tokio::time::timeout(Duration::from_secs(2), pipe.tx.closed()).await.unwrap();
    assert!(seen_rx.recv().await.is_none(), "only the first QUIC packet reached the UDP relay");
    server.await.unwrap();
}

#[test]
fn local_udp_inbounds_cannot_bypass_the_shared_guarded_transport() {
    let [tun, inbound, socks_udp] = [include_str!("../tun.rs"), include_str!("../inbound.rs"), include_str!("../inbound/socks_udp.rs")];
    for source in [tun, inbound, socks_udp] {
        assert!(!source.contains("router.open_udp("), "use open_udp_decided, including NE's shared TUN path");
    }
    assert!(tun.contains("router.open_udp_decided(") && socks_udp.contains("router.open_udp_decided("));
}

#[tokio::test]
async fn a_late_udp_probe_cannot_authorize_a_new_network() {
    let (mut router, _) = guarded(standard);
    router.guard.config.defs[0].udp = true;
    let weak = Arc::new(parking_lot::Mutex::new(std::sync::Weak::<Router>::new()));
    router.set_guard_datagram_probe(Arc::new({
        let weak = weak.clone();
        move |_, _| {
            weak.lock().upgrade().unwrap().guard.invalidate_all();
            Ok(vec!["198.51.100.1".parse().unwrap(); 3])
        }
    }));
    let router = Arc::new(router);
    *weak.lock() = Arc::downgrade(&router);
    assert!(router.guard.ensure_datagram(&router, 0, "Good").await.is_err());
    assert_eq!(router.guard.datagram_status(0, "Good")["state"], "unchecked");
}

#[tokio::test]
async fn ech_outer_names_cannot_switch_a_guarded_origin_to_another_service() {
    let text = CONFIG.replace("[Egress Guard]", "[Egress Guard]\nech=true\nouter=domains=public.ech.example,mode=route,policy=Good,expect-ip=198.51.100.0/28");
    let router = Router::new(&Config::parse(&text).unwrap()).unwrap();
    let mut ctx = ConnInfo::default();
    ctx.sniffed_domain = Some("public.ech.example".into());
    let d = router.decide_with(&chatgpt(), &ctx).await.unwrap();
    assert_eq!(d.outbound, "REJECT");
    assert!(d.notes.iter().any(|note| note.detail.as_deref().is_some_and(|s| s.contains("conflicting"))));
}

#[tokio::test]
async fn changing_a_relay_hop_invalidates_its_tcp_udp_and_dns_identity() {
    let text = CONFIG.replace("AI = select, Good, Other, Bad", "AI = select, Good, Other, Bad\nHop=select,Other,Bad\nRelay=relay,Hop,Good");
    let mut router = Router::new(&Config::parse(&text).unwrap()).unwrap();
    router.guard.config.defs[0].udp = true;
    router.set_guard_probe(Arc::new(|node, _| Box::pin(async move { Ok(if node == "DIRECT" { "192.0.2.8" } else { "198.51.100.1" }.parse().unwrap()) })));
    router.set_guard_datagram_probe(Arc::new(|_, _| Ok(vec!["198.51.100.1".parse().unwrap(); 3])));
    router.guard.verify(&router, 0, "Good").await;
    router.guard.ensure_datagram(&router, 0, "Relay").await.unwrap();
    assert!(router.guard.allows(0, "Relay"));
    router.select("Hop", "Bad").unwrap();
    assert!(!router.guard.allows(0, "Relay"), "a relay name cannot reuse its old hop's TCP result");
    assert!(!router.guard.datagram_allows(0, "Relay", "api.chatgpt.com:443"));
    assert!(router.guard.allows(0, "Good"), "concrete endpoint measurements remain valid");
}

/// A service check of a guarded service is Sluice's own probe. Its refusal by the
/// guard says why on the decision, but never enters the guard's count or recent list (those are
/// the apps'), so the activity page shows no refused app and no “本次拦截” for it.
#[tokio::test]
async fn a_previewed_refusal_is_not_an_apps_refusal() {
    let router = watching();
    router.select("AI", "Bad").unwrap();
    let previewed = preview_route(router.decide_with(&chatgpt(), &ConnInfo::default())).await.unwrap();
    assert_eq!(previewed.outbound, "REJECT");
    assert_eq!(previewed.notes[0].kind, "guard", "the reason stays on the decision");
    let status: serde_json::Value = serde_json::from_str(&router.guard().status_json(&|p| router.guard_policy_nodes(p))).unwrap();
    assert_eq!(status["guards"][0]["blocked"].as_u64(), Some(0), "{status}");
    assert_eq!(status["guards"][0]["recent"].as_array().map(Vec::len), Some(0), "{status}");
    // An app's own connection is still counted.
    router.decide(&chatgpt()).await.unwrap();
    let status: serde_json::Value = serde_json::from_str(&router.guard().status_json(&|p| router.guard_policy_nodes(p))).unwrap();
    assert_eq!(status["guards"][0]["recent"].as_array().map(Vec::len), Some(1), "{status}");
}
