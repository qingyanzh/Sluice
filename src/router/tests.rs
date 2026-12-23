/// The rule index and the fast path pick the same rule as checking every rule in order,
/// for domains, sniffed names, addresses (v4, v6, mapped), shadowing and mixed rule kinds.
#[tokio::test]
async fn the_rule_index_picks_the_same_rule_as_checking_in_order() {
    let text = "[Proxy]\nA = direct\nB = direct\nC = direct\n[Rule]\n\
        DOMAIN-KEYWORD,shadow,A\nDOMAIN,exact.example,B\nDOMAIN-SUFFIX,example,C\nDOMAIN-SUFFIX,deep.example,A\n\
        DST-PORT,8443,B\nIP-CIDR,10.0.0.0/8,A,no-resolve\nIP-CIDR,10.1.0.0/16,B,no-resolve\nIP-CIDR6,2001:db8::/32,C,no-resolve\n\
        DOMAIN,EXACT.example,A\nDOMAIN-SUFFIX,.,B\nAND,((DOMAIN-SUFFIX,and.test),(DST-PORT,80)),A\nDOMAIN-SUFFIX,and.test,B\n\
        IP-CIDR,192.168.0.0/16,C,no-resolve\nSRC-IP,192.168.1.9,A\nDOMAIN-SUFFIX,late.test,C\nFINAL,DIRECT\n";
    let router = Router::new(&Config::parse(text).unwrap()).unwrap();
    let targets = [
        "exact.example",
        "EXACT.example",
        "a.exact.example",
        "x.deep.example",
        "deep.example",
        "example",
        "notexample",
        "shadow.example",
        "and.test",
        "x.and.test",
        "late.test",
        "a.b.late.test",
        "other.test",
        "trailing.dot.",
        "10.1.2.3",
        "10.2.3.4",
        "192.168.5.5",
        "::ffff:10.1.0.1",
        "2001:db8::1",
        "2001:db9::1",
        "8.8.8.8",
    ];
    for host in targets {
        for port in [80, 443, 8443] {
            for (sniffed, src) in [(None, None), (Some("x.deep.example"), None), (None, Some("192.168.1.9:5000"))] {
                let target = Target::new(host, port);
                let mut ctx = ConnInfo::default();
                ctx.sniffed_domain = sniffed.map(str::to_string);
                ctx.src = src.map(|s: &str| s.parse().unwrap());
                let indexed = router.match_rule(&target, &ctx).await;
                let ordered = router.match_rule_in_order(&target, &ctx).await;
                assert_eq!(
                    (indexed.matcher.to_string(), &indexed.policy),
                    (ordered.matcher.to_string(), &ordered.policy),
                    "{host}:{port} sniffed {sniffed:?} src {src:?}"
                );
            }
        }
    }
}

proptest::proptest! {
    #![proptest_config(proptest::prelude::ProptestConfig::with_cases(1000))]
    /// Random rule lists over overlapping names, suffixes, address ranges and other rule
    /// kinds: the index picks the same rule as checking every rule in order, for any target.
    #[test]
    fn the_rule_index_agrees_with_checking_in_order_on_random_rules(
        rules in proptest::collection::vec((0usize..9, 0usize..10, 0usize..3), 0..24),
        targets in proptest::collection::vec((0usize..14, 0usize..3, proptest::option::of(0usize..14)), 1..12),
    ) {
        const NAMES: [&str; 10] = ["a.test", "b.a.test", "A.TEST", "c.b.a.test", "test", "other.example", "x.other.example", ".", "a.test.", "shadow.example"];
        const RANGES: [&str; 10] = ["10.0.0.0/8", "10.1.0.0/16", "10.1.2.0/24", "192.168.0.0/16", "0.0.0.0/0", "8.8.8.8/32", "172.16.0.0/12", "10.1.2.3/32", "100.64.0.0/10", "203.0.113.0/24"];
        const RANGES6: [&str; 3] = ["2001:db8::/32", "2001:db8:1::/48", "::/0"];
        const HOSTS: [&str; 14] = ["a.test", "b.a.test", "c.b.a.test", "A.Test", "test", "zz.test", "other.example", "x.other.example",
            "shadow.example", "10.1.2.3", "10.9.9.9", "192.168.1.1", "2001:db8:1::5", "::ffff:10.1.2.3"];
        const POLICIES: [&str; 3] = ["A", "B", "C"];
        let mut text = String::from("[Proxy]\nA = direct\nB = direct\nC = direct\n[Rule]\n");
        for (kind, value, policy) in rules {
            let p = POLICIES[policy];
            let line = match kind {
                0 => format!("DOMAIN,{},{p}", NAMES[value]),
                1 | 2 => format!("DOMAIN-SUFFIX,{},{p}", NAMES[value]),
                3 | 4 => format!("IP-CIDR,{},{p},no-resolve", RANGES[value]),
                5 => format!("IP-CIDR6,{},{p},no-resolve", RANGES6[value % 3]),
                6 => format!("DOMAIN-KEYWORD,{},{p}", ["shadow", "other", "a"][value % 3]),
                7 => format!("DST-PORT,{},{p}", [80, 443, 8443][value % 3]),
                _ => format!("SRC-IP,192.168.1.{},{p}", value),
            };
            text.push_str(&line);
            text.push('\n');
        }
        text.push_str("FINAL,DIRECT\n");
        let config = Config::parse(&text).unwrap();
        let router = Router::new(&config).unwrap();
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        for (host, port, sniffed) in targets {
            let target = Target::new(HOSTS[host], [80, 443, 8443][port]);
            let mut ctx = ConnInfo::default();
            ctx.sniffed_domain = sniffed.map(|i| HOSTS[i].to_string()).filter(|h| h.parse::<std::net::IpAddr>().is_err());
            ctx.src = Some("192.168.1.3:5000".parse().unwrap());
            let (indexed, ordered) = runtime.block_on(async {
                let i = router.match_rule(&target, &ctx).await;
                let o = router.match_rule_in_order(&target, &ctx).await;
                ((i.matcher.to_string(), i.policy.clone()), (o.matcher.to_string(), o.policy.clone()))
            });
            proptest::prop_assert_eq!(indexed, ordered, "{}:{} sniffed {:?} in\n{}", HOSTS[host], target.port, ctx.sniffed_domain, text);
        }
    }
}

/// A node's `interface=` and `block-quic=true` survive the profile round trip; the node's
/// own connections resolve the interface first (a missing one fails instead of leaving
/// by the usual egress), and QUIC through a `block-quic` node fails at once.
#[tokio::test]
async fn node_interface_and_block_quic() {
    let line = "Pinned = ss, proxy.example, 8388, encrypt-method=aes-128-gcm, password=pw, interface=sluice-none0, dns-follow-interface=true, block-quic=true";
    let (_, def) = crate::config::parse_proxy(line).unwrap();
    let egress = def.egress().unwrap();
    assert_eq!((egress.interface.interface.as_str(), egress.interface.dns_follow_interface, egress.block_quic), ("sluice-none0", true, true));
    let again = def.to_line("Pinned");
    assert_eq!(crate::config::parse_proxy(&again).unwrap().1.to_line("Pinned"), again);
    assert!(crate::config::parse_proxy("X = ss, p.example, 1, encrypt-method=aes-128-gcm, password=pw, block-quic=maybe").is_err());
    assert!(crate::config::parse_proxy("X = ss, p.example, 1, encrypt-method=aes-128-gcm, password=pw, allow-other-interface=true").is_err());
    let (_, plain) = crate::config::parse_proxy("Plain = ss, p.example, 1, encrypt-method=aes-128-gcm, password=pw").unwrap();
    assert!(plain.egress().is_none());

    let cfg = Config::parse(&format!(
        "[Proxy]\n{line}\nQuic = ss, proxy.example, 8388, encrypt-method=aes-128-gcm, password=pw, block-quic=true\n[Rule]\nFINAL,Pinned\n"
    ))
    .unwrap();
    let router = Router::new(&cfg).unwrap();
    let web = Target::new("example.com", 443);
    let error = router.open("Pinned", &web).await.err().unwrap();
    assert!(format!("{error:#}").contains("interface sluice-none0 is not available"), "{error:#}");
    let quic = router.open_udp("Quic", &web).await.err().unwrap();
    assert!(quic.to_string().contains("QUIC blocked"), "{quic}");
    // Other UDP still goes through the node.
    if let Err(other) = router.open_udp("Quic", &Target::new("127.0.0.1", 53)).await {
        assert!(!other.to_string().contains("QUIC blocked"), "{other}");
    }
}

#[test]
fn direct_in_a_manual_group_is_tested_against_a_directly_reachable_site() {
    let group = crate::config::DEFAULT_TEST_URL;
    assert_eq!(super::option_probe_url(&GroupKind::Select, "DIRECT", group), super::DIRECT_PROBE_URL);
    assert_eq!(super::option_probe_url(&GroupKind::Select, "Proxy", group), group);
    assert_eq!(super::option_probe_url(&GroupKind::UrlTest { tolerance_ms: 50, metric: crate::config::LatencyMetric::Rtt }, "DIRECT", group), group);
    // A URL the user set on the group is respected.
    assert_eq!(super::option_probe_url(&GroupKind::Select, "DIRECT", "http://intranet/check"), "http://intranet/check");
    // A single DIRECT test aims where the group test does.
    let r = router("[Proxy Group]\nG = select, Proxy, DIRECT\nProxy = select, DIRECT\n[Rule]\nFINAL,G\n");
    assert_eq!(r.test_url("DIRECT"), super::DIRECT_PROBE_URL);
    // DIRECT outside every group still goes to a directly reachable site, and a
    // group's own URL wins over it (the app no longer overrides this).
    let r = router("[Proxy Group]\nG = select, REJECT\n[Rule]\nFINAL,G\n");
    assert_eq!(r.test_url("DIRECT"), super::DIRECT_PROBE_URL);
    let r = router("[Proxy Group]\nG = select, DIRECT, url=http://127.0.0.1:9/check\n[Rule]\nFINAL,G\n");
    assert_eq!(r.test_url("DIRECT"), "http://127.0.0.1:9/check");
}

use super::*;

#[tokio::test]
async fn script_retest_is_deduplicated_and_retires_without_publishing_late_health() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let config =
        Config::parse(&format!("[Proxy Group]\nG = select, DIRECT, url=http://{}/check\n[Rule]\nFINAL,DIRECT\n", listener.local_addr().unwrap())).unwrap();
    let router = Arc::new(Router::new(&config).unwrap());
    router.network_initialized.store(true, std::sync::atomic::Ordering::Release);
    let runtime = tokio::runtime::Handle::current();
    assert!(!router.request_script_retest("missing", &runtime));
    assert!(router.request_script_retest("G", &runtime));
    assert!(router.request_script_retest("G", &runtime));
    assert_eq!(router.script_retests.lock().len(), 1);
    let (mut stream, _) = tokio::time::timeout(Duration::from_secs(3), listener.accept()).await.unwrap().unwrap();
    let mut head = [0; 512];
    assert!(stream.read(&mut head).await.unwrap() > 0);
    router.retire();
    assert!(!router.request_script_retest("G", &runtime));
    tokio::time::timeout(Duration::from_secs(2), async {
        while !router.script_retests.lock().is_empty() {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    let closed = tokio::time::timeout(Duration::from_secs(2), stream.read(&mut head)).await.unwrap();
    assert!(matches!(closed, Ok(0) | Err(_)), "retirement closes the old probe");
    assert!(router.latency.read().is_empty(), "a retired check must not publish a failure or result");
    assert!(tokio::time::timeout(Duration::from_millis(30), listener.accept()).await.is_err());
}
use crate::rule::Proto;

/// A dispatched connection records how long the rules and the connect took, and
/// notes the rule, a failed node and the retry that succeeded.
#[tokio::test]
async fn dispatch_records_timing_and_notes_including_a_failed_attempt() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let cfg = Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
    let router = Router::new(&cfg).unwrap();
    let ok = Target::new("127.0.0.1", port);
    let accept = tokio::spawn(async move { listener.accept().await.unwrap() });
    let stream = router.dispatch_with(&ok, &ConnInfo::new(Proto::Tcp, None, None, 0).with_process("timing-test")).await.unwrap();
    assert!(stream.is_some());
    accept.await.unwrap();
    let record = crate::conns::recent().into_iter().rev().find(|c| c.target == ok.to_string() && c.process.as_deref() == Some("timing-test")).unwrap();
    assert!(record.timing.rule_ms.is_some() && record.timing.connect_ms.is_some());
    let kinds: Vec<_> = record.notes.iter().map(|n| n.kind).collect();
    assert_eq!(kinds, ["rule", "connected"]);
    assert_eq!(record.notes[0].detail.as_deref(), Some("FINAL"));
    assert_eq!(record.notes[1].node.as_deref(), Some("DIRECT"));

    let dead = Target::new("dead-node.test", 443);
    let cfg = Config::parse("[Proxy]\nDead = socks5, 127.0.0.1, 9\n[Rule]\nFINAL,Dead\n").unwrap();
    let router = Router::new(&cfg).unwrap();
    assert!(router.dispatch_with(&dead, &ConnInfo::new(Proto::Tcp, None, None, 0).with_process("timing-test")).await.is_err());
    let record = crate::conns::recent().into_iter().rev().find(|c| c.target == dead.to_string()).unwrap();
    let failed = record.notes.iter().find(|n| n.kind == "failed").expect("the failed attempt is noted");
    assert_eq!(failed.node.as_deref(), Some("Dead"));
    assert!(failed.detail.is_some());
    assert_ne!(record.traffic.ended_ms.load(std::sync::atomic::Ordering::Relaxed), 0, "a failed connection has ended");
}

/// Sluice's own requests are marked internal, and each record says where the
/// connection went: the node's server for a proxy, the target for DIRECT.
#[tokio::test]
async fn records_mark_internal_requests_and_their_remote() {
    let cfg = Config::parse("[Proxy]\nHK = trojan, 203.0.113.9, 8443, password=x\n[Rule]\nDOMAIN,direct.test,DIRECT\nFINAL,HK\n").unwrap();
    let router = Router::new(&cfg).unwrap();
    let proxied = Target::new("remote-test.example", 443);
    router.decide_logged(&proxied, &ConnInfo::default()).await.unwrap();
    let direct = Target::new("direct.test", 80);
    router.decide_logged(&direct, &ConnInfo::new(Proto::Tcp, None, None, 0).with_process("curl")).await.unwrap();
    let recent = crate::conns::recent();
    let p = recent.iter().rev().find(|c| c.target == proxied.to_string()).unwrap();
    assert!(p.client.internal && p.client.pid.is_none());
    assert_eq!(p.remote.address.as_deref(), Some("203.0.113.9:8443"));
    let d = recent.iter().rev().find(|c| c.target == direct.to_string()).unwrap();
    assert!(!d.client.internal, "a request with a known process is not internal");
    assert_eq!(d.remote.address.as_deref(), Some("direct.test:80"));
    assert_eq!(d.traffic.ended_ms.load(std::sync::atomic::Ordering::Relaxed), 0, "a decision alone has not ended");
    assert!(!p.client.hidden_owner && !d.client.hidden_owner);
    // A local client nobody owns as far as this core can see: another user's process.
    let hidden = Target::new("hidden-owner.test", 443);
    let src: std::net::SocketAddr = "127.0.0.1:1".parse().unwrap();
    router.decide_logged(&hidden, &ConnInfo::new(Proto::Tcp, Some(src), Some(6152), 6152)).await.unwrap();
    let h = crate::conns::recent().into_iter().rev().find(|c| c.target == hidden.to_string()).unwrap();
    assert_eq!(h.client.hidden_owner, !crate::process::sees_all_processes(), "flagged when the core runs as the user");
}

fn router(text: &str) -> Router {
    Router::new(&Config::parse(text).unwrap()).unwrap()
}

/// A Trojan server that accepts TCP and never answers TLS must not hold a UDP
/// flow's setup forever; the one setup deadline ends it and the peer sees the close.
#[tokio::test]
async fn udp_setup_through_a_silent_tls_peer_ends_at_the_setup_deadline() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let (hello, heard) = tokio::sync::oneshot::channel();
    let peer = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        // Take the client's ClientHello, say so, and never answer.
        let mut first = [0u8; 1];
        stream.read_exact(&mut first).await.unwrap();
        let _ = hello.send(());
        let mut sink = Vec::new();
        let _ = stream.read_to_end(&mut sink).await;
    });
    let r = Arc::new(router(&format!("[Proxy]\nSilent = trojan, 127.0.0.1, {port}, password=fixture, sni=silent.test\n[Rule]\nFINAL,Silent\n")));
    let started = tokio::time::Instant::now();
    let setup = tokio::spawn({
        let r = r.clone();
        async move { r.open_udp("Silent", &Target::new("dns.test", 53)).await.map(|_| ()) }
    });
    // Real time until the TLS handshake is waiting on the peer; only then skip ahead, so a
    // busy machine cannot make the paused clock fire the TCP connect timeout first.
    heard.await.unwrap();
    tokio::time::pause();
    let error = setup.await.unwrap().expect_err("setup must fail, not hang");
    assert!(format!("{error:#}").contains("timed out"), "{error:#}");
    assert!(started.elapsed() >= OPEN_TIMEOUT, "ended by the setup deadline");
    // The abandoned setup dropped its socket: the peer's read ends. In real time: a paused clock
    // jumps straight to this 5 s timer whenever the runtime is idle, before a close the OS
    // delivers a moment later reaches the peer (it failed at random on a busy machine).
    tokio::time::resume();
    tokio::time::timeout(Duration::from_secs(5), peer).await.expect("peer sees the close").unwrap();
}

#[tokio::test]
async fn port_hopping_prefix_builds_independent_vless_associations_per_port() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let peer = tokio::spawn(async move {
        for expected in [8443u16, 9443] {
            let (mut wire, _) = listener.accept().await.unwrap();
            let mut head = [0; 19];
            wire.read_exact(&mut head).await.unwrap();
            assert_eq!(head[18], 3, "VLESS XUDP command");
            wire.write_all(&[0, 0]).await.unwrap();
            let meta_length = wire.read_u16().await.unwrap() as usize;
            let mut metadata = vec![0; meta_length];
            wire.read_exact(&mut metadata).await.unwrap();
            assert_eq!(u16::from_be_bytes([metadata[5], metadata[6]]), expected);
            let size = wire.read_u16().await.unwrap() as usize;
            let mut payload = vec![0; size];
            wire.read_exact(&mut payload).await.unwrap();
            wire.write_all(&crate::udp::xudp_frame(false, &Target::new("127.0.0.1", expected), &payload).unwrap()).await.unwrap();
        }
    });
    let router = router(&format!("[Proxy]\nPrefix=vless,127.0.0.1,{port},uuid=01010101-0101-0101-0101-010101010101\n[Rule]\nFINAL,DIRECT\n"));
    let mut pipe = router.hopping_udp_prefix(&["Prefix".into()]).unwrap();
    for port in [8443, 9443] {
        pipe.tx.send(crate::udp::Packet { addr: Target::new("127.0.0.1", port), data: b"quic".to_vec() }).await.unwrap();
        let reply = tokio::time::timeout(Duration::from_secs(1), pipe.rx.recv()).await.unwrap().unwrap();
        assert_eq!(reply.addr.port, port);
        assert_eq!(reply.data, b"quic");
    }
    peer.await.unwrap();
}

#[tokio::test]
async fn a_rule_list_cidr_with_its_own_no_resolve_still_matches_addresses() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-nores-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    std::fs::write(dir.join("ten.list"), "IP-CIDR,10.0.0.0/8,no-resolve\n").unwrap();
    let path = dir.join("ten.list");
    let r = router(&format!("[Rule]\nRULE-SET,{},REJECT\nFINAL,DIRECT\n", path.display()));
    for set in r.rule_sets() {
        crate::ruleset::load(&set, &dir, Duration::ZERO).await.unwrap();
    }
    assert_eq!(r.decide(&Target::new("10.2.3.4", 443)).await.unwrap().outbound, "REJECT");
    assert_eq!(r.decide(&Target::new("11.0.0.1", 443)).await.unwrap().outbound, "DIRECT");
}

#[test]
fn a_cycle_only_some_destinations_take_is_rejected_at_load() {
    // Without a target, consistent hashing picks DIRECT; example.com would pick G itself.
    let hashed = Config::parse("[Proxy Group]\nG = load-balance,DIRECT,G,strategy=consistent-hashing\n[Rule]\nFINAL,G\n").unwrap();
    assert!(Router::new(&hashed).err().unwrap().to_string().contains("policy loop"));
    let through = Config::parse("[Proxy Group]\nA = fallback,DIRECT,B\nB = url-test,DIRECT,A\n[Rule]\nFINAL,A\n").unwrap();
    assert!(Router::new(&through).is_err(), "a cycle through two automatic groups");
    // A select group follows its choice: listing an option that would loop is fine until chosen.
    let r = router("[Proxy Group]\nS = select,DIRECT,P\nP = fallback,DIRECT,S\n[Rule]\nFINAL,S\n");
    assert!(r.select("S", "P").is_err(), "choosing P would loop through the fallback");
    assert!(r.select("S", "DIRECT").is_ok());
}

#[test]
fn shared_automatic_groups_are_validated_and_walked_once_per_group() {
    // 8 layers of 16 load-balance groups, each listing every group of the next layer:
    // 16^8 paths, but only 128 groups. Walking every path would never finish.
    let mut groups = String::new();
    for layer in 0..8 {
        for i in 0..16 {
            let next = if layer == 7 { "DIRECT".to_string() } else { (0..16).map(|j| format!("L{}_{j}", layer + 1)).collect::<Vec<_>>().join(",") };
            groups += &format!("L{layer}_{i} = load-balance,{next}\n");
        }
    }
    let started = std::time::Instant::now();
    let r = router(&format!("[Proxy Group]\nNetwork = subnet,default=L0_0,SSID:Home=DIRECT\n{groups}[Rule]\nFINAL,Network\n"));
    assert_eq!(r.guard_policy_nodes("Network"), ["DIRECT"]);
    assert!(started.elapsed() < Duration::from_secs(5), "took {:?}", started.elapsed());
    // The depth limit still counts groups along a path that reaches a memoized subgraph.
    let mut deep = String::new();
    for i in 0..17 {
        deep += &format!("D{i} = load-balance,{}\n", if i == 16 { "DIRECT".into() } else { format!("D{}", i + 1) });
    }
    let config = Config::parse(&format!("[Proxy Group]\nNetwork = subnet,default=D0,SSID:Home=D8\n{deep}[Rule]\nFINAL,Network\n")).unwrap();
    assert!(Router::new(&config).is_err(), "a path through 17 groups exceeds the limit");
}

#[tokio::test]
async fn subnet_changes_route_in_order_without_reloading_and_exposes_parameters() {
    let invalid = Config::parse("[Proxy Group]\nN = subnet,default=DIRECT,SSID:Home=N\n[Rule]\nFINAL,N\n").unwrap();
    assert!(Router::new(&invalid).err().unwrap().to_string().contains("loop"));
    let guarded = router("[Proxy Group]\nN = subnet,default=DIRECT,SSID:Home=Choice\nChoice = select,DIRECT,N\n[Rule]\nFINAL,N\n");
    assert!(guarded.select("Choice", "N").unwrap_err().to_string().contains("loop"));
    assert_eq!(guarded.resolve("Choice").unwrap(), "DIRECT");
    let r =
        router("[Proxy Group]\nNetwork = subnet, default=REJECT, SSID:Office-*=DIRECT, TYPE:WIFI=REJECT, IP-CIDR:10.0.0.0/8=DIRECT\n[Rule]\nFINAL,Network\n");
    let target = Target::new("example.test", 443);
    r.set_network_environment(crate::policy::NetworkEnvironment { kind: "WIFI".into(), ssid: Some("Office-East".into()), ..Default::default() });
    assert_eq!(r.decide(&target).await.unwrap().outbound, "DIRECT");
    assert_eq!(r.groups()[0].selected, "DIRECT");
    assert_eq!(r.groups()[0].parameters[1], "SSID:Office-*=DIRECT");
    r.set_network_environment(crate::policy::NetworkEnvironment { kind: "WIFI".into(), ssid: Some("Other".into()), ..Default::default() });
    assert_eq!(r.decide(&target).await.unwrap().outbound, "REJECT");
    r.set_network_environment(crate::policy::NetworkEnvironment { kind: "WIRED".into(), addresses: vec!["10.9.8.7".parse().unwrap()], ..Default::default() });
    assert_eq!(r.decide(&target).await.unwrap().outbound, "DIRECT");
    r.set_network_environment(Default::default());
    assert_eq!(r.decide(&target).await.unwrap().outbound, "REJECT");
}

#[test]
fn smart_reload_preserves_only_unchanged_proxy_identity() {
    let old = router("[Proxy]\nA = trojan,a.example,443,password=old\nB = trojan,b.example,443,password=keep\nRemoved = trojan,removed.example,443,password=gone\n[Proxy Group]\nSmart = smart,B,A,Removed\n[Rule]\nFINAL,Smart\n");
    {
        let mut quality = old.quality.lock();
        for _ in 0..12 {
            quality.record("A", Some("site.test"), Some(20000));
        }
        quality.record("B", Some("site.test"), None);
        quality.record("Removed", Some("site.test"), None);
    }
    // Changing either the endpoint or a credential must reset A, while B's
    // failure must survive. Clearing everything would incorrectly prefer B.
    for definition in ["a.example,443,password=new", "new.example,443,password=old"] {
        let current = router(&format!(
            "[Proxy]\nA = trojan,{definition}\nB = trojan,b.example,443,password=keep\n[Proxy Group]\nSmart = smart,B,A\n[Rule]\nFINAL,Smart\n"
        ));
        current.inherit_state(&old);
        assert_eq!(current.resolve("Smart").unwrap(), "A");
    }
}

#[tokio::test]
async fn smart_retries_a_failed_handshake_through_select_and_subnet_and_observes_real_response() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let unavailable = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let failed_port = unavailable.local_addr().unwrap().port();
    drop(unavailable);
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut header = Vec::new();
        while !header.ends_with(b"\r\n\r\n") {
            header.push(stream.read_u8().await.unwrap());
        }
        assert!(String::from_utf8_lossy(&header).starts_with("CONNECT target.test:443 HTTP/1.1"));
        stream.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n").await.unwrap();
        let mut data = [0; 5];
        stream.read_exact(&mut data).await.unwrap();
        assert_eq!(&data, b"hello");
        stream.write_all(b"reply").await.unwrap();
    });
    let r = router(&format!("[Proxy]\nBad = http,127.0.0.1,{failed_port}\nGood = http,127.0.0.1,{port}\n[Proxy Group]\nAdaptive = smart,Bad,Good\nPool = load-balance,Adaptive\nNetwork = subnet,default=REJECT,SSID:Home=Pool\nMain = select,Network\n[Rule]\nFINAL,Main\n"));
    r.set_network_environment(crate::policy::NetworkEnvironment { kind: "WIFI".into(), ssid: Some("Home".into()), ..Default::default() });
    let target = Target::new("target.test", 443);
    assert_eq!(r.decide(&target).await.unwrap().path, vec!["Main", "Network", "Pool", "Adaptive", "Bad"]);
    let mut stream = r.dispatch_with(&target, &ConnInfo::default()).await.unwrap().unwrap();
    let record = crate::conns::recent().into_iter().rev().find(|c| c.target == target.to_string() && c.policy == "Main").unwrap();
    assert!(record.notes.iter().any(|n| n.kind == "failed"));
    assert!(record.traffic.failure.lock().is_none(), "a retry that succeeds is a successful connection");
    let quality = r.connection_quality_json();
    assert_eq!(quality["Bad"]["total"], 1);
    assert_eq!(quality["Bad"]["node_failures"], 1);
    assert_eq!(quality["Good"]["success"], 1, "a successful retry belongs to Good");
    stream.write_all(b"hello").await.unwrap();
    let mut data = [0; 5];
    stream.read_exact(&mut data).await.unwrap();
    assert_eq!(&data, b"reply");
    server.await.unwrap();
    assert_eq!(r.decide(&target).await.unwrap().outbound, "Good");
    assert_eq!(r.groups()[0].selected, "Good");
    assert_eq!(r.decide(&target).await.unwrap().path, vec!["Main", "Network", "Pool", "Adaptive", "Good"]);
    let sites = r.quality.lock();
    assert_eq!(sites.candidates(&["Bad".into(), "Good".into()], "Bad", Some("target.test"), &[])[0], "Good");
    for member in ["DIRECT", "REJECT", "Nested"] {
        let cfg = Config::parse(&format!("[Proxy Group]\nNested = select,DIRECT\nSmart = smart,{member}\n[Rule]\nFINAL,Smart\n")).unwrap();
        assert!(Router::new(&cfg).err().unwrap().to_string().contains("requires proxy nodes"));
    }
}

#[tokio::test]
async fn balance_preview_and_guard_paths_do_not_consume_extra_connections() {
    let text = "[Proxy]\nA=trojan,a.example,443,password=p\nB=trojan,b.example,443,password=p\n[Proxy Group]\nPool=load-balance,A,B,strategy=round-robin\n[Egress Guard]\nchatgpt=domains=chatgpt.com,mode=route,nodes=Pool,expect-ip=198.51.100.0/28\n[Rule]\nFINAL,Pool\n";
    let r = router(text);
    r.set_network_environment(Default::default());
    for node in ["A", "B"] {
        r.guard.record_exit_for_test(0, node, crate::guard::State::Verified);
    }
    let target = Target::new("api.chatgpt.com", 443);
    let ctx = ConnInfo::new(Proto::Tcp, Some("192.0.2.1:1234".parse().unwrap()), None, 0);
    for _ in 0..3 {
        assert_eq!(preview_route(r.decide_with(&target, &ctx)).await.unwrap().outbound, "A");
        let candidates = preview_route(async { r.guard_route_nodes(0, &target) }).await;
        assert_eq!(candidates[0].0, "A");
    }
    assert_eq!(r.decide_with(&target, &ctx).await.unwrap().outbound, "A");
    assert_eq!(r.decide_with(&target, &ctx).await.unwrap().outbound, "B");
    assert_eq!(r.decide_with(&target, &ctx).await.unwrap().outbound, "A");
}

#[tokio::test]
async fn guarded_sticky_sessions_use_the_client_source_address() {
    let r = router("[Proxy]\nA=trojan,a.example,443,password=p\nB=trojan,b.example,443,password=p\n[Proxy Group]\nPool=load-balance,A,B,strategy=sticky-sessions\n[Egress Guard]\nchatgpt=domains=chatgpt.com,mode=route,nodes=Pool,expect-ip=198.51.100.0/28\n[Rule]\nFINAL,Pool\n");
    r.set_network_environment(Default::default());
    for node in ["A", "B"] {
        r.guard.record_exit_for_test(0, node, crate::guard::State::Verified);
    }
    let target = Target::new("api.chatgpt.com", 443);
    let mut expected = crate::balance::State::default();
    let options = vec!["A".into(), "B".into()];
    let mut choices = HashSet::new();
    for last in 1..=32 {
        let source: IpAddr = format!("192.0.2.{last}").parse().unwrap();
        let wanted = expected.choose(crate::config::BalanceStrategy::StickySessions, "Pool", &options, &[true, true], Some(&target), Some(source));
        let ctx = ConnInfo::new(Proto::Tcp, Some(std::net::SocketAddr::new(source, 1234)), None, 0);
        let actual = r.decide_with(&target, &ctx).await.unwrap().outbound;
        assert_eq!(actual, wanted);
        choices.insert(actual);
    }
    assert_eq!(choices.len(), 2, "distinct sources must reach both members");
}

#[test]
fn persistent_balance_is_stable_across_order_and_avoids_failed_nodes() {
    let nodes = "[Proxy]\nA=http,127.0.0.1,1\nB=http,127.0.0.1,2\nC=http,127.0.0.1,3\n[Proxy Group]\n";
    let first = router(&format!("{nodes}Pool=load-balance,A,B,C,persistent=true\n[Rule]\nFINAL,Pool"));
    let reordered = router(&format!("{nodes}Pool=load-balance,C,A,B,persistent=true\n[Rule]\nFINAL,Pool"));
    let mut selected = std::collections::HashSet::new();
    for i in 0..100 {
        let target = Target::new(&format!("site-{i}.example"), 443);
        let name = first.resolve_for("Pool", Some(&target)).unwrap();
        selected.insert(name.clone());
        assert_eq!(first.resolve_for("Pool", Some(&target)).unwrap(), name);
        assert_eq!(reordered.resolve_for("Pool", Some(&target)).unwrap(), name);
    }
    assert_eq!(selected.len(), 3);
    first.latency.write().insert("B".into(), HealthCheck::from_result(Err(anyhow!("offline"))));
    for i in 0..100 {
        assert_ne!(first.resolve_for("Pool", Some(&Target::new(&format!("site-{i}.example"), 443))).unwrap(), "B");
    }
}

// Real AEAD framing on each hop: the exit target deliberately cannot resolve,
// so this only succeeds if the nested stream reaches both mock proxies.
async fn accept_ss(listener: tokio::net::TcpListener) -> tokio::io::DuplexStream {
    let (wire, _) = listener.accept().await.unwrap();
    let (rd, wr) = wire.into_split();
    let (plain, peer) = tokio::io::duplex(65536);
    let (pr, pw) = tokio::io::split(peer);
    let key = crate::proxy::ss::evp_bytes_to_key(b"secret", 16);
    let decrypt_key = key.clone();
    tokio::spawn(async move {
        let _ = crate::proxy::ss::decrypt_loop(crate::proxy::ss::Method::Aes128Gcm, &decrypt_key, rd, pw).await;
    });
    tokio::spawn(async move {
        let _ = crate::proxy::ss::encrypt_loop(crate::proxy::ss::Method::Aes128Gcm, &key, Vec::new(), pr, wr).await;
    });
    plain
}

#[tokio::test]
async fn relay_sends_real_nested_handshakes_in_order_and_supports_ss_udp_exit() {
    use tokio::net::{TcpListener, TcpStream};
    let entry = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let exit = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let entry_port = entry.local_addr().unwrap().port();
    let exit_addr = exit.local_addr().unwrap();
    let first = tokio::spawn(async move {
        let mut plain = accept_ss(entry).await;
        let next = crate::udp::read_socks_addr(&mut plain).await.unwrap();
        assert_eq!(next.to_string(), exit_addr.to_string());
        let mut next = TcpStream::connect(exit_addr).await.unwrap();
        let _ = tokio::io::copy_bidirectional(&mut plain, &mut next).await;
    });
    let last = tokio::spawn(async move {
        let mut plain = accept_ss(exit).await;
        assert_eq!(crate::udp::read_socks_addr(&mut plain).await.unwrap().to_string(), "destination.invalid:443");
        let mut payload = [0; 5];
        plain.read_exact(&mut payload).await.unwrap();
        assert_eq!(&payload, b"hello");
        plain.write_all(b"chain-ok").await.unwrap();
        plain.shutdown().await.unwrap();
    });
    let r = router(&format!("[Proxy]\nEntry = ss,127.0.0.1,{entry_port},encrypt-method=aes-128-gcm,password=secret\nExit = ss,127.0.0.1,{},encrypt-method=aes-128-gcm,password=secret\n[Proxy Group]\nChain = relay,Entry,Exit\nProxy = select,DIRECT,Chain\n[Rule]\nFINAL,Proxy\n", exit_addr.port()));
    r.select("Proxy", "Chain").unwrap();
    assert_eq!(r.resolve("Proxy").unwrap(), "Chain");
    let target = Target::new("destination.invalid", 443);
    let mut stream = r.connect(&r.resolve("Proxy").unwrap(), &target).await.unwrap().unwrap();
    stream.write_all(b"hello").await.unwrap();
    let mut reply = [0; 8];
    tokio::time::timeout(Duration::from_secs(2), stream.read_exact(&mut reply)).await.unwrap().unwrap();
    assert_eq!(&reply, b"chain-ok");
    last.await.unwrap();
    assert!(r.open_udp("Chain", &target).await.is_ok());
    first.abort();
}

#[tokio::test]
async fn relay_udp_reaches_vless_exit_and_preserves_packet_addresses() {
    use tokio::net::{TcpListener, TcpStream};
    let entry = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let exit = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let entry_port = entry.local_addr().unwrap().port();
    let exit_addr = exit.local_addr().unwrap();
    let first = tokio::spawn(async move {
        let mut plain = accept_ss(entry).await;
        assert_eq!(crate::udp::read_socks_addr(&mut plain).await.unwrap().to_string(), exit_addr.to_string());
        let mut next = TcpStream::connect(exit_addr).await.unwrap();
        let _ = tokio::io::copy_bidirectional(&mut plain, &mut next).await;
    });
    let last = tokio::spawn(async move {
        let mut wire = exit.accept().await.unwrap().0;
        let mut header = [0u8; 19];
        wire.read_exact(&mut header).await.unwrap();
        assert_eq!(header[0], 0);
        assert_eq!(&header[1..17], &[0x11; 16]);
        assert_eq!(&header[17..], &[0, 3]);
        for (index, payload) in [b"one".as_slice(), b"two".as_slice()].into_iter().enumerate() {
            let meta_len = wire.read_u16().await.unwrap() as usize;
            let mut meta = vec![0; meta_len];
            wire.read_exact(&mut meta).await.unwrap();
            assert_eq!(&meta[..4], &[0, 0, if payload == b"one" { 1 } else { 2 }, 1]);
            let (address, _) = crate::udp::parse_port_addr(&meta[5..]).unwrap();
            let length = wire.read_u16().await.unwrap() as usize;
            let mut data = vec![0; length];
            wire.read_exact(&mut data).await.unwrap();
            assert_eq!(data, payload);
            let mut reply = if index == 0 { vec![0, 0] } else { Vec::new() };
            reply.extend_from_slice(&crate::udp::xudp_frame(true, &address, payload).unwrap());
            wire.write_all(&reply).await.unwrap();
        }
    });
    let r = router(&format!("[Proxy]\nEntry=ss,127.0.0.1,{entry_port},encrypt-method=aes-128-gcm,password=secret\nExit=vless,127.0.0.1,{},uuid=11111111-1111-1111-1111-111111111111\n[Proxy Group]\nChain=relay,Entry,Exit\n[Rule]\nFINAL,Chain\n", exit_addr.port()));
    let first_target = Target::new("first.invalid", 53);
    let second_target = Target::new("second.invalid", 5353);
    let mut pipe = r.open_udp("Chain", &first_target).await.unwrap();
    for (target, data) in [(first_target, b"one".to_vec()), (second_target, b"two".to_vec())] {
        pipe.tx.send(crate::udp::Packet { addr: target.clone(), data: data.clone() }).await.unwrap();
        let reply = tokio::time::timeout(Duration::from_secs(2), pipe.rx.recv()).await.unwrap().unwrap();
        assert_eq!(reply.addr.to_string(), target.to_string());
        assert_eq!(reply.data, data);
    }
    last.await.unwrap();
    first.abort();
}

#[test]
fn relay_rejects_invalid_hops_and_saved_selections() {
    let nodes = "[Proxy]\nA=ss,127.0.0.1,1,encrypt-method=aes-128-gcm,password=p\nB=ss,127.0.0.1,2,encrypt-method=aes-128-gcm,password=p\n";
    for groups in ["Chain=relay,A,DIRECT", "Chain=relay,A", "Chain=relay,A,Chain"] {
        assert!(Router::new(&Config::parse(&format!("{nodes}[Proxy Group]\n{groups}\n[Rule]\nFINAL,Chain")).unwrap()).is_err());
    }
    let r = router(&format!("{nodes}[Proxy Group]\nHop=select,A,DIRECT\nChain=relay,Hop,B\n[Rule]\nFINAL,Chain"));
    assert!(r.select("Hop", "DIRECT").is_err());
    r.restore_selections(&[("Hop".into(), "DIRECT".into())].into());
    assert_eq!(r.resolve("Hop").unwrap(), "A");
    let old = router(&format!("{nodes}[Proxy Group]\nHop=select,DIRECT,A\n[Rule]\nFINAL,Hop"));
    r.inherit_state(&old);
    assert_eq!(r.resolve("Hop").unwrap(), "A");
}

#[tokio::test]
async fn ipv6_disabled_rejects_literal_targets() {
    let r = router("[General]\nipv6=false\n[Rule]\nFINAL,DIRECT");
    assert!(r.connect("DIRECT", &Target::new("::1", 80)).await.err().unwrap().to_string().contains("IPv6"));
}

#[tokio::test]
async fn unknown_outbound_returns_an_error_without_panicking() {
    let r = router("[Rule]\nFINAL,DIRECT");
    let error = r.connect("missing", &Target::new("example.test", 443)).await.err().unwrap();
    assert!(error.to_string().contains("unknown outbound"));
}

#[test]
fn background_probes_follow_routing_mode_rules_and_manual_selections() {
    let r = router("[Proxy Group]\nRoot = select, DIRECT, Auto\nWork = select, Auto, DIRECT\nAuto = url-test, DIRECT\nUnused = fallback, REJECT\n[Rule]\nDOMAIN,work.test,Work\nFINAL,Root\n");
    assert_eq!(r.required_groups(), ["Root", "Work", "Auto"].into_iter().map(String::from).collect());
    r.select("Work", "DIRECT").unwrap();
    assert!(!r.required_groups().contains("Auto"));
    r.select("Root", "Auto").unwrap();
    assert!(r.required_groups().contains("Auto"));
    assert!(!r.required_groups().contains("Unused"));
    r.set_mode(Mode::Global);
    assert_eq!(r.required_groups(), ["Root", "Auto"].into_iter().map(String::from).collect());
    r.set_mode(Mode::Direct);
    assert!(r.required_groups().is_empty());
}

#[tokio::test]
async fn newly_referenced_automatic_group_is_probed_without_waiting_its_long_interval() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let r = Arc::new(router(&format!(
        "[Proxy Group]\nRoot = select, DIRECT, Auto\nAuto = url-test, DIRECT, interval=600, url=http://{address}/\n[Rule]\nFINAL,Root\n"
    )));
    r.spawn_health_checks();
    assert!(tokio::time::timeout(Duration::from_millis(150), listener.accept()).await.is_err());
    r.select("Root", "Auto").unwrap();
    let (mut stream, _) = tokio::time::timeout(Duration::from_secs(3), listener.accept()).await.unwrap().unwrap();
    let mut buffer = [0; 1024];
    let count = stream.read(&mut buffer).await.unwrap();
    assert!(count > 0);
    stream.write_all(b"HTTP/1.1 204 No Content\r\n\r\n").await.unwrap();
}

#[tokio::test]
async fn group_and_node_probes_use_the_same_target_and_report_the_timeout_phase() {
    use tokio::net::TcpListener;
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        for _ in 0..2 {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut request = [0; 1024];
            let received = stream.read(&mut request).await.unwrap();
            assert!(received > 0);
            stream.write_all(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n").await.unwrap();
        }
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut request = [0; 1024];
        let received = stream.read(&mut request).await.unwrap();
        assert!(received > 0);
        tokio::time::sleep(Duration::from_secs(2)).await;
    });
    let config = format!("[Proxy Group]\nG = select, DIRECT, url=http://{address}/measured\n[Rule]\nFINAL,G\n");
    let router = Arc::new(router(&config));
    assert_eq!(router.test_url("DIRECT"), format!("http://{address}/measured"));
    let node = router.test_node("DIRECT", router.test_url("DIRECT"), PROBE_TIMEOUT, crate::stats::node_tests::Source::Api).await.unwrap();
    assert_eq!(node.status, 204);
    let results = router.check_group("G", crate::stats::node_tests::Source::Api).await.unwrap();
    assert!(results[0].1.passed());
    assert!(results[0].1.error.is_none());
    let error = router
        .test_node("DIRECT", router.test_url("DIRECT"), Duration::from_millis(100), crate::stats::node_tests::Source::Api)
        .await
        .err()
        .unwrap()
        .to_string();
    assert!(error.contains("waiting for HTTP response"), "{error}");
    server.abort();
}

#[tokio::test]
async fn probes_reject_http_errors_and_redirects_instead_of_recording_fast_success() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        for status in [302, 403, 407, 500, 204] {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = [0; 1024];
            assert!(socket.read(&mut request).await.unwrap() > 0);
            socket.write_all(format!("HTTP/1.1 {status} Test\r\nContent-Length: 0\r\n\r\n").as_bytes()).await.unwrap();
        }
    });
    let r = router("[Rule]\nFINAL,DIRECT\n");
    for status in [302, 403, 407, 500] {
        let error = r.test_node("DIRECT", &format!("http://{address}/"), PROBE_TIMEOUT, crate::stats::node_tests::Source::Api).await.err().unwrap();
        assert!(error.to_string().contains(&format!("HTTP {status}")));
        assert!(!r.latency.read()["DIRECT"].passed());
    }
    assert_eq!(r.test_node("DIRECT", &format!("http://{address}/"), PROBE_TIMEOUT, crate::stats::node_tests::Source::Api).await.unwrap().status, 204);
    server.await.unwrap();
}

#[tokio::test]
async fn manual_probe_pool_caps_at_sixteen_and_reports_before_slow_options_finish() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let (release, released) = tokio::sync::watch::channel(false);
    let active = Arc::new(AtomicUsize::new(0));
    let peak = Arc::new(AtomicUsize::new(0));
    let server_peak = peak.clone();
    let server = tokio::spawn(async move {
        for index in 0..17 {
            let (mut socket, _) = listener.accept().await.unwrap();
            let active = active.clone();
            let peak = server_peak.clone();
            let mut released = released.clone();
            tokio::spawn(async move {
                let mut request = [0; 1024];
                assert!(socket.read(&mut request).await.unwrap() > 0);
                let count = active.fetch_add(1, Ordering::SeqCst) + 1;
                peak.fetch_max(count, Ordering::SeqCst);
                if index != 15 {
                    while !*released.borrow_and_update() {
                        released.changed().await.unwrap();
                    }
                } else {
                    while peak.load(Ordering::SeqCst) < 16 {
                        tokio::task::yield_now().await;
                    }
                }
                active.fetch_sub(1, Ordering::SeqCst);
                socket.write_all(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n").await.unwrap();
            });
        }
    });
    let names = (0..17).map(|i| format!("N{i}")).collect::<Vec<_>>();
    let config = format!(
        "[Proxy Group]\nG = fallback, {}, url=http://{address}/check\n{}\n[Rule]\nFINAL,G\n",
        names.join(", "),
        names.iter().map(|n| format!("{n} = select, DIRECT")).collect::<Vec<_>>().join("\n")
    );
    let owner = Arc::new(router(&config));
    let (send, mut received) = tokio::sync::mpsc::unbounded_channel();
    let r = owner.clone();
    let check = tokio::spawn(async move {
        r.check_group_progress("G", usize::MAX, crate::stats::node_tests::Source::Api, |name, value, progress| {
            send.send((name.to_string(), value.clone(), progress)).unwrap();
        })
        .await
        .unwrap()
    });
    let first = tokio::time::timeout(Duration::from_secs(2), received.recv()).await.unwrap().unwrap();
    assert!(first.1.passed());
    assert_eq!(first.2, crate::router::GroupProgress { done: 1, total: 17 }, "The first finished option is 1 of the group's 17");
    assert!(!check.is_finished(), "A finished option must be reported while slow options are still pending");
    assert_eq!(peak.load(Ordering::SeqCst), 16, "The pool must fill sixteen slots but never exceed the limit");
    release.send(true).unwrap();
    let results = tokio::time::timeout(Duration::from_secs(2), check).await.unwrap().unwrap();
    let mut counts = vec![first.2.done];
    while let Ok((_, _, progress)) = received.try_recv() {
        assert_eq!(progress.total, 17);
        counts.push(progress.done);
    }
    assert_eq!(counts, (1..=17).collect::<Vec<_>>(), "Done counts every finished option once, in completion order");
    assert_eq!(results.iter().map(|(name, _)| name).collect::<Vec<_>>(), names.iter().collect::<Vec<_>>());
    assert!(results.iter().all(|(_, result)| result.passed()));
    assert_eq!(owner.groups().into_iter().find(|g| g.name == "G").unwrap().selected, "N0", "Fallback priority follows config order, not completion order");
    server.await.unwrap();
}

#[tokio::test]
async fn a_relay_group_test_is_one_of_one() {
    // A relay is tested as a whole, so its progress is 1/1, not one per hop.
    let r = Arc::new(router("[Proxy]\nA = ss,127.0.0.1,9,encrypt-method=aes-128-gcm,password=x\nB = ss,127.0.0.1,9,encrypt-method=aes-128-gcm,password=x\n[Proxy Group]\nChain = relay,A,B,url=http://test.invalid/\n[Rule]\nFINAL,Chain\n"));
    let mut seen = Vec::new();
    r.check_group_progress("Chain", 16, crate::stats::node_tests::Source::Api, |name, _, progress| seen.push((name.to_string(), progress))).await.unwrap();
    assert_eq!(seen, vec![("Chain".to_string(), crate::router::GroupProgress { done: 1, total: 1 })]);
}

#[tokio::test]
async fn health_errors_are_stored_exposed_and_inherited() {
    let conf = "[Proxy Group]\nG = select, REJECT, url=http://test.invalid/\n[Rule]\nFINAL,G\n";
    let r = Arc::new(router(conf));
    let result = r.check_group("G", crate::stats::node_tests::Source::Api).await.unwrap();
    assert_eq!(result[0].0, "REJECT");
    assert!(!result[0].1.passed());
    assert_eq!(result[0].1.error.as_deref(), Some("rejected"));
    let group = r.groups().pop().unwrap();
    assert!(group.options[0].result.as_ref().is_some_and(|r| !r.passed()));
    assert_eq!(group.options[0].result.as_ref().unwrap().error.as_deref(), Some("rejected"));
    let new = router(conf);
    new.inherit_state(&r);
    assert_eq!(new.groups()[0].options[0].result.as_ref().unwrap().error.as_deref(), Some("rejected"));
    let error = r.test_node("REJECT", "http://test.invalid/", Duration::from_secs(1), crate::stats::node_tests::Source::Api).await.err().unwrap();
    assert!(error.to_string().contains("rejected by REJECT"));
    assert_eq!(r.groups()[0].options[0].result.as_ref().unwrap().error.as_deref(), Some("rejected by REJECT"));
    assert!(r.check_group("missing", crate::stats::node_tests::Source::Api).await.is_none());
    let chained = HealthCheck::from_result(Err(anyhow!("bad signature").context("TLS handshake")));
    assert_eq!(chained.error.as_deref(), Some("TLS handshake: bad signature"));
    let readings = Readings { connect_ms: 4, first_response_ms: 12, rtt_ms: Some(3), rtt_unavailable: None };
    r.latency.write().insert("REJECT".into(), HealthCheck::from_result(Ok(readings.clone())));
    let status = &r.groups()[0].options[0];
    assert_eq!(status.result.as_ref().unwrap().readings, Some(readings));
    assert!(status.result.as_ref().unwrap().error.is_none());
    assert_eq!(short_health_error("TLS\nerror\r\n雪"), "TLS error  雪");
    assert_eq!(short_health_error(&"雪".repeat(200)).chars().count(), 160);
}

const CONF: &str = "
[Proxy]
A = ss, 127.0.0.1, 1, encrypt-method=aes-128-gcm, password=x
[Proxy Group]
Proxy = select, A, DIRECT
Outer = select, Proxy, REJECT
[Rule]
DOMAIN,exact.com,REJECT
DOMAIN-SUFFIX,google.com,Proxy
DOMAIN-KEYWORD,tracker,REJECT
IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
IP-CIDR,172.16.0.0/12,Outer,no-resolve
FINAL,DIRECT
";

async fn decide(r: &Router, host: &str) -> (String, String) {
    let d = r.decide(&Target::parse_authority(host, 443).unwrap()).await.unwrap();
    (d.rule, d.outbound)
}

#[tokio::test]
async fn routing() {
    let r = router(CONF);
    assert_eq!(decide(&r, "exact.com").await, ("DOMAIN,exact.com".into(), "REJECT".into()));
    assert_eq!(decide(&r, "www.google.com").await.1, "A");
    assert_eq!(decide(&r, "x.tracker.io").await.1, "REJECT");
    assert_eq!(decide(&r, "10.1.2.3").await.1, "DIRECT");
    assert_eq!(decide(&r, "172.20.0.1:80").await, ("IP-CIDR,172.16.0.0/12".into(), "A".into()));
    assert_eq!(decide(&r, "other.org").await.0, "FINAL");
}

#[tokio::test]
async fn selection() {
    let r = router(CONF);
    r.select("Proxy", "DIRECT").unwrap();
    assert_eq!(decide(&r, "google.com").await.1, "DIRECT");
    assert!(r.select("Proxy", "REJECT").is_err());
    assert!(r.select("Nope", "A").is_err());
}

/// A selection or mode change tells event listeners to read the policies again.
#[tokio::test]
async fn routing_changes_send_a_policies_event() {
    let r = router(CONF);
    let mut events = crate::live::subscribe();
    r.select("Proxy", "DIRECT").unwrap();
    r.set_mode(Mode::Global);
    tokio::time::timeout(std::time::Duration::from_secs(2), async { while events.recv().await.unwrap().kind != "policies" {} })
        .await
        .expect("a policies event");
}

#[tokio::test]
async fn modes() {
    let r = router(&CONF.replace("FINAL,DIRECT", "FINAL,Proxy"));
    r.set_mode(Mode::Direct);
    assert_eq!(decide(&r, "exact.com").await.1, "DIRECT");
    r.set_mode(Mode::Global);
    assert_eq!(decide(&r, "10.1.2.3").await, ("GLOBAL-MODE".into(), "A".into()));
    let new = router(CONF);
    new.inherit_state(&r);
    assert_eq!(new.mode(), Mode::Global);
    r.set_mode(Mode::Rule);
    assert_eq!(decide(&r, "exact.com").await.1, "REJECT");
}

#[tokio::test]
async fn global_choice_is_independent_of_rule_groups_and_survives_valid_reload() {
    let r = router(&CONF.replace("FINAL,DIRECT", "FINAL,Proxy"));
    assert_eq!(r.global_options(), vec!["A", "DIRECT", "Proxy"]);
    r.select_global("DIRECT").unwrap();
    r.set_mode(Mode::Global);
    assert_eq!(decide(&r, "google.com").await.1, "DIRECT");
    assert_eq!(r.groups().iter().find(|g| g.name == "Proxy").unwrap().selected, "A");
    let new = router(CONF);
    new.inherit_state(&r);
    assert_eq!(new.global_policy(), "DIRECT");
    r.set_mode(Mode::Rule);
    assert_eq!(decide(&r, "google.com").await.1, "A");
    assert!(r.select_global("Missing").is_err());
    assert!(r.select_global("REJECT").is_err());
    assert_eq!(r.global_policy(), "DIRECT");
}

#[test]
fn removed_global_node_falls_back_to_new_final_policy() {
    let old = router(CONF);
    old.select_global("A").unwrap();
    let new = router("[Rule]\nFINAL,DIRECT\n");
    new.inherit_state(&old);
    assert_eq!(new.global_policy(), "DIRECT");
    assert_eq!(new.global_options(), vec!["DIRECT"]);
}

#[test]
fn inheriting_global_mode_does_not_close_guarded_connections() {
    let old = router(CONF);
    old.set_mode(Mode::Global);
    let conn = crate::live::register(crate::live::ConnMeta {
        network: "TCP",
        target: "inherit-mode.chatgpt.com:443".into(),
        src: None,
        rule: "GUARD,chatgpt".into(),
        policy: "Proxy".into(),
        chain: vec![],
        outbound: "A".into(),
        process: None,
        client: Default::default(),
        traffic: Default::default(),
        guard: Some("chatgpt".into()),
        name: None,
        lookup: None,
    });
    let new = router(CONF);
    new.inherit_state(&old);
    assert_eq!(new.mode(), Mode::Global);
    assert!(!conn.is_closed(), "an unchanged reload must not reroute before installation");
    crate::live::unregister(conn.id);
}

#[test]
fn inherit_state_keeps_valid_choices() {
    let old = router(CONF);
    old.select("Proxy", "DIRECT").unwrap();
    let new = router(CONF);
    new.inherit_state(&old);
    assert_eq!(new.groups().iter().find(|g| g.name == "Proxy").unwrap().selected, "DIRECT");
    // An option that no longer exists is not carried over.
    let gone = router(&CONF.replace("Proxy = select, A, DIRECT", "Proxy = select, A"));
    gone.inherit_state(&old);
    assert_eq!(gone.groups().iter().find(|g| g.name == "Proxy").unwrap().selected, "A");
}

async fn decide_ctx(r: &Router, host: &str, ctx: ConnInfo) -> String {
    r.decide_with(&Target::parse_authority(host, 443).unwrap(), &ctx).await.unwrap().rule
}

#[tokio::test]
async fn extended_rules() {
    let r = router(
        "
[Rule]
AND,((DOMAIN-SUFFIX,a.com),(DST-PORT,443)),REJECT
OR,((PROCESS-NAME,Curl),(SRC-IP,192.168.9.0/24)),REJECT
NOT,((PROTOCOL,TCP)),DIRECT
IN-PORT,7000-7999,DIRECT
URL-REGEX,^http://ads\\.,REJECT
IP-CIDR6,2001:db8::/32,DIRECT
FINAL,DIRECT
",
    );
    let tcp = || ConnInfo::new(Proto::Https, Some("127.0.0.1:50000".parse().unwrap()), Some(6252), 6252);
    assert_eq!(decide_ctx(&r, "x.a.com", tcp()).await, "AND,((DOMAIN-SUFFIX,a.com),(DST-PORT,443))");
    assert_eq!(decide_ctx(&r, "x.a.com:80", tcp().with_process("other")).await, "FINAL");
    assert_eq!(decide_ctx(&r, "b.com", tcp().with_process("curl")).await, "OR,((PROCESS-NAME,Curl),(SRC-IP,192.168.9.0/24))");
    let lan = ConnInfo::new(Proto::Tcp, Some("192.168.9.4:1234".parse().unwrap()), Some(6252), 6252).with_process("x");
    assert_eq!(decide_ctx(&r, "b.com", lan).await.split(',').next(), Some("OR"));
    let quic = ConnInfo::new(Proto::Quic, None, None, 0).with_process("x");
    assert_eq!(decide_ctx(&r, "b.com", quic).await, "NOT,((PROTOCOL,TCP))");
    let inport = ConnInfo::new(Proto::Tcp, None, Some(7001), 0).with_process("x");
    assert_eq!(decide_ctx(&r, "b.com", inport).await, "IN-PORT,7000-7999");
    let http = || tcp().with_process("x");
    assert_eq!(decide_ctx(&r, "ads.b.com:80", http().with_url("http://ads.b.com/x".into())).await, "URL-REGEX,^http://ads\\.");
    assert_eq!(decide_ctx(&r, "[2001:db8::1]:80", http()).await, "IP-CIDR6,2001:db8::/32");
    let d = r.decide_with(&Target::parse_authority("b.com", 443).unwrap(), &tcp().with_process("curl")).await.unwrap();
    assert_eq!(d.process.as_deref(), Some("curl"));
}

/// The same refusal as REJECT for everything that reads a decision, with a wait before it.
#[tokio::test(start_paused = true)]
async fn reject_drop_waits_and_then_refuses_without_piling_up() {
    let r = router("[Proxy Group]\nAds = select, reject-drop, REJECT\n[Rule]\nDOMAIN,drop.test,REJECT-DROP\nDOMAIN,group.test,Ads\nDOMAIN,no.test,REJECT-NO-DROP\nFINAL,REJECT\n");
    let ctx = || ConnInfo::new(Proto::Tcp, None, None, 0).with_process("x");
    for (host, policy, drops) in
        [("drop.test", "REJECT-DROP", true), ("group.test", "Ads", true), ("no.test", "REJECT", false), ("other.test", "REJECT", false)]
    {
        let target = Target::new(host, 443);
        let d = r.decide_with(&target, &ctx()).await.unwrap();
        assert_eq!((d.policy.as_str(), d.outbound.as_str(), d.drops()), (policy, "REJECT", drops), "{host}");
        let started = tokio::time::Instant::now();
        assert!(r.dispatch_with(&target, &ctx()).await.unwrap().is_none(), "{host}");
        assert_eq!(started.elapsed() >= DROP_WAIT, drops, "{host}");
        // As a decrypted request opens its upstream.
        let started = tokio::time::Instant::now();
        assert!(r.connect_decided(&d, &target, &ctx()).await.unwrap().is_none(), "{host}");
        assert_eq!(started.elapsed() >= DROP_WAIT, drops, "{host}");
        assert_eq!(r.route_udp(&target, &ctx()).await.unwrap().err().unwrap().drops(), drops, "{host}");
    }
    assert!(!r.global_options().iter().any(|name| name == REJECT_DROP));
    // One place, two connections: the second is not left waiting.
    let places = tokio::sync::Semaphore::new(1);
    let started = tokio::time::Instant::now();
    let (first, second) = tokio::join!(
        async {
            hold_dropped(&places).await;
            started.elapsed()
        },
        async {
            hold_dropped(&places).await;
            started.elapsed()
        },
    );
    assert!(first >= DROP_WAIT && second.is_zero());
    assert_eq!(places.available_permits(), 1);
}

#[tokio::test]
async fn process_names_take_wildcards_paths_and_whole_apps() {
    let r = router(
        "[Rule]\nPROCESS-NAME,Google*,REJECT\nPROCESS-NAME,/usr/bin/ssh,REJECT\nPROCESS-NAME,/Applications/Dash.app/,REJECT\nPROCESS-NAME,/opt/*/bin/tool,REJECT\nFINAL,DIRECT\n",
    );
    for (name, path, rule) in [
        ("google chrome", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "PROCESS-NAME,Google*"),
        ("ssh", "/usr/bin/ssh", "PROCESS-NAME,/usr/bin/ssh"),
        ("ssh", "/opt/homebrew/bin/ssh", "FINAL"),
        ("helper", "/Applications/Dash.app/Contents/Helpers/helper", "PROCESS-NAME,/Applications/Dash.app/"),
        ("Dash", "/Applications/Dash.app.old/Dash", "FINAL"),
        ("tool", "/opt/x/bin/tool", "PROCESS-NAME,/opt/*/bin/tool"),
    ] {
        let owner = crate::process::Owner { pid: 9, name: name.into(), path: Some(path.into()) };
        assert_eq!(decide_ctx(&r, "a.test", ConnInfo::new(Proto::Tcp, None, None, 0).with_owner(owner)).await, rule, "{path}");
    }
}

#[tokio::test]
async fn rules_on_the_network_the_destinations_form_and_stun() {
    let r = router(
        "[Rule]\nPROTOCOL,STUN,REJECT\nHOSTNAME-TYPE,SIMPLE,REJECT\nHOSTNAME-TYPE,IPv6,REJECT\nAND,((SUBNET,SSID:Office-*),(DOMAIN-SUFFIX,corp.test)),REJECT\nFINAL,DIRECT\n",
    );
    assert!(r.watches_network(), "a rule on the network has it followed");
    let ctx = || ConnInfo::new(Proto::Udp, None, None, 0).with_process("x");
    let mut stun = ctx();
    stun.stun = true;
    assert_eq!(decide_ctx(&r, "a.test", stun).await, "PROTOCOL,STUN");
    assert_eq!(decide_ctx(&r, "nas", ctx()).await, "HOSTNAME-TYPE,SIMPLE");
    assert_eq!(decide_ctx(&r, "[2001:db8::1]:443", ctx()).await, "HOSTNAME-TYPE,IPv6");
    let on = |ssid: &str| crate::policy::NetworkEnvironment { interface: "en0".into(), ssid: Some(ssid.into()), ..Default::default() };
    r.set_network_environment(on("Home"));
    assert_eq!(decide_ctx(&r, "git.corp.test", ctx()).await, "FINAL");
    r.set_network_environment(on("Office-5G"));
    assert_eq!(decide_ctx(&r, "git.corp.test", ctx()).await, "AND,((SUBNET,SSID:Office-*),(DOMAIN-SUFFIX,corp.test))");
    assert!(!router("[Rule]\nFINAL,DIRECT\n").rules.iter().any(|rule| rule.matcher.needs_network()));
}

/// A name with addresses of both families was compared by whichever came first, so the same
/// name took different rules from one connection to the next.
#[tokio::test]
async fn a_range_is_compared_with_the_address_of_its_own_family() {
    let hosts = "[Host]\nsix-first.test = 2001:db8::7, 10.1.2.3\nfour-first.test = 10.1.2.3, 2001:db8::7\n";
    for (rule, set) in [("IP-CIDR,10.0.0.0/8", ""), ("IP-CIDR6,2001:db8::/32", ""), ("RULE-SET,x.list", "IP-CIDR,10.0.0.0/8\n")] {
        let r = router(&format!("{hosts}[Rule]\n{rule},REJECT\nFINAL,DIRECT\n"));
        for list in r.rule_sets() {
            *list.data.write() = crate::ruleset::SetData::parse(set, crate::ruleset::SetKind::Rules).0;
        }
        for name in ["six-first.test", "four-first.test"] {
            let decided = crate::dns::bootstrap_with(r.dns(), decide_ctx(&r, name, ConnInfo::new(Proto::Tcp, None, None, 0).with_process("x"))).await;
            assert_eq!(decided, rule, "{name}");
        }
    }
}

#[tokio::test]
async fn rule_set_with_extended_lines() {
    let r = router("[Rule]\nRULE-SET,inline.list,REJECT\nFINAL,DIRECT\n");
    let set = r.rule_sets().pop().unwrap();
    *set.data.write() = crate::ruleset::SetData::parse("PROCESS-NAME,curl\nDST-PORT,22\n", crate::ruleset::SetKind::Rules).0;
    let ctx = || ConnInfo::new(Proto::Tcp, None, None, 0).with_process("curl");
    assert_eq!(decide_ctx(&r, "x.org", ctx()).await, "RULE-SET,inline.list");
    let other = ConnInfo::new(Proto::Tcp, None, None, 0).with_process("wget");
    assert_eq!(decide_ctx(&r, "x.org:22", other).await, "RULE-SET,inline.list");
    let other = ConnInfo::new(Proto::Tcp, None, None, 0).with_process("wget");
    assert_eq!(decide_ctx(&r, "x.org", other).await, "FINAL");
}

#[tokio::test]
async fn webrtc_address_discovery_never_goes_direct_unless_turned_off() {
    let config = "[Proxy]\nHK = trojan, 203.0.113.9, 8443, password=x\n[Rule]\nDOMAIN-SUFFIX,stun.example,DIRECT\nFINAL,HK\n";
    let router = Router::new(&Config::parse(config).unwrap()).unwrap();
    assert!(router.guard_config().block_webrtc_leak && router.guard_config().block_ipv6_bypass, "both are on by default");
    let owner = crate::process::Owner { pid: 9, name: "Google Chrome Helper".into(),
        path: Some("/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper".into()) };
    let udp = |port: u16| ConnInfo::new(Proto::Udp, Some(format!("198.18.0.1:{port}").parse().unwrap()), None, 19302).with_owner(owner.clone());
    let d = router.decide_logged(&Target::new("stun.example", 19302), &udp(50010)).await.unwrap();
    assert_eq!((d.rule.as_str(), d.outbound.as_str()), ("WEBRTC", "REJECT"), "STUN sent DIRECT would reveal the real address");
    assert_eq!(router.decide_logged(&Target::new("turn.other", 3478), &udp(50011)).await.unwrap().outbound, "HK", "through the proxy it is the node's");
    assert_eq!(router.decide_logged(&Target::new("stun.example", 443), &udp(50012)).await.unwrap().outbound, "DIRECT", "other UDP follows the rules");
    let meeting =
        crate::process::Owner { pid: 11, name: "TencentMeeting".into(), path: Some("/Applications/TencentMeeting.app/Contents/MacOS/TencentMeeting".into()) };
    let native = ConnInfo::new(Proto::Udp, Some("198.18.0.1:50015".parse().unwrap()), None, 3478).with_owner(meeting);
    assert_eq!(
        router.decide_logged(&Target::new("stun.example", 3478), &native).await.unwrap().outbound,
        "REJECT",
        "native address discovery can expose the real IP too"
    );
    // A STUN request is recognised on any port, UDP to 443 (TURN, labelled QUIC) included, from
    // any Chromium- or Firefox-family browser; QUIC itself and native apps keep their rules.
    let stun = |proto: Proto, port: u16, client: u16, owner: &crate::process::Owner| {
        let mut ctx = ConnInfo::new(proto, Some(format!("198.18.0.1:{client}").parse().unwrap()), None, port).with_owner(owner.clone());
        ctx.stun = true;
        ctx
    };
    let beta = crate::process::Owner {
        pid: 12,
        name: "Dia Helper".into(),
        path: Some("/Applications/Dia.app/Contents/Frameworks/Dia Framework.framework/Versions/1/Helpers/Dia Helper.app/Contents/MacOS/Dia Helper".into()),
    };
    let d = router.decide_logged(&Target::new("stun.example", 10000), &stun(Proto::Udp, 10000, 50016, &beta)).await.unwrap();
    assert_eq!((d.rule.as_str(), d.outbound.as_str()), ("WEBRTC", "REJECT"), "STUN on a port of the site's own");
    let d = router.decide_logged(&Target::new("stun.example", 443), &stun(Proto::Quic, 443, 50017, &owner)).await.unwrap();
    assert_eq!(d.outbound, "REJECT", "TURN on UDP 443");
    let quic = ConnInfo::new(Proto::Quic, Some("198.18.0.1:50018".parse().unwrap()), None, 443).with_owner(owner.clone());
    assert_eq!(router.decide_logged(&Target::new("stun.example", 443), &quic).await.unwrap().outbound, "DIRECT", "QUIC is not address discovery");
    let electron = crate::process::Owner {
        pid: 13,
        name: "Slack Helper".into(),
        path: Some(
            "/Applications/Slack.app/Contents/Frameworks/Electron Framework.framework/Versions/A/Helpers/Slack Helper.app/Contents/MacOS/Slack Helper".into(),
        ),
    };
    assert_eq!(
        router.decide_logged(&Target::new("stun.example", 10000), &stun(Proto::Udp, 10000, 50019, &electron)).await.unwrap().outbound,
        "REJECT",
        "Electron address discovery is protected too"
    );

    let tcp = ConnInfo::new(Proto::Tcp, Some("198.18.0.1:50013".parse().unwrap()), None, 3478).with_owner(owner.clone());
    assert_eq!(router.decide_logged(&Target::new("stun.example", 3478), &tcp).await.unwrap().outbound, "REJECT", "TURN can discover the real address over TCP");
    for proto in [Proto::Tcp, Proto::Udp, Proto::Quic] {
        let mut unknown = ConnInfo::new(proto, Some("198.18.0.1:50020".parse().unwrap()), None, 10000);
        unknown.stun = true;
        assert_eq!(router.decide_logged(&Target::new("stun.example", 10000), &unknown).await.unwrap().outbound, "REJECT", "unknown process, {proto:?}");
    }

    let off = Router::new(&Config::parse(&format!("[Egress Guard]\nblock-webrtc-leak = false\nblock-ipv6-bypass = false\n{config}")).unwrap()).unwrap();
    let binding: Vec<u8> = [0, 1, 0, 0, 0x21, 0x12, 0xA4, 0x42].into_iter().chain([0; 12]).collect();
    assert!(!router.stun_datagram_would_leak("DIRECT", b"ordinary first packet"));
    assert!(router.stun_datagram_would_leak("DIRECT", &binding), "a later packet must not inherit the first packet's classification");
    assert!(!router.stun_datagram_would_leak("HK", &binding));
    assert!(!off.stun_datagram_would_leak("DIRECT", &binding));
    assert!(!off.guard_config().block_webrtc_leak && !off.guard_config().block_ipv6_bypass);
    assert_eq!(off.decide_logged(&Target::new("stun.example", 19302), &udp(50014)).await.unwrap().outbound, "DIRECT");
    assert!(Config::parse("[Egress Guard]\nblock-webrtc-leak = maybe\n").is_err());
}

#[tokio::test]
async fn tcp_address_discovery_is_rejected_before_an_upstream_socket_is_opened() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let router = Router::new(&Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap()).unwrap();
    let mut ctx = ConnInfo::new(Proto::Tcp, Some("127.0.0.1:32001".parse().unwrap()), None, addr.port());
    ctx.stun = true;
    let target = Target::from(addr);
    assert_eq!(router.decide_with(&target, &ctx).await.unwrap().outbound, "REJECT", "raw decisions protect too");
    assert!(router.dispatch_with(&target, &ctx).await.unwrap().is_none(), "the TCP dispatch path must enforce the decision");
    assert!(tokio::time::timeout(Duration::from_millis(30), listener.accept()).await.is_err(), "no SYN reaches the direct peer");
}

#[tokio::test]
async fn native_geosite_routes_domains_and_combinations() {
    let r = router(
        "[General]\ngeosite-db = local.dat\n[Rule]\nAND,((GEOSITE,category-ads-all),(DST-PORT,443)),REJECT\nGEOSITE,category-ads-all,REJECT\nFINAL,DIRECT\n",
    );
    let sets = r.rule_sets();
    assert_eq!(sets.len(), 1, "repeated categories share a loaded database view");
    assert_eq!(sets[0].source, "local.dat");
    *sets[0].data.write() = crate::geosite::parse(&crate::geosite::tests::fixture(), "category-ads-all").unwrap();
    for domain in ["x.ads.example", "exact.example", "ad12.example.org", "ad-keyword.test"] {
        let (rule, outbound) = decide(&r, domain).await;
        assert!(rule.starts_with("AND,((GEOSITE,category-ads-all)"));
        assert_eq!(outbound, "REJECT");
    }
    assert_eq!(decide(&r, "x.ads.example:80").await, ("GEOSITE,category-ads-all".into(), "REJECT".into()));
    assert_eq!(decide(&r, "badads.example").await, ("FINAL".into(), "DIRECT".into()));
    assert_eq!(decide(&r, "1.1.1.1").await.1, "DIRECT");
    let inverted = router("[Rule]\nGEOSITE,!category-ads-all,REJECT\nFINAL,DIRECT\n");
    assert_eq!(decide(&inverted, "normal.example").await.1, "DIRECT", "unloaded negated sets never match");
    *inverted.rule_sets()[0].data.write() = crate::geosite::parse(&crate::geosite::tests::fixture(), "!category-ads-all").unwrap();
    assert_eq!(decide(&inverted, "normal.example").await.1, "REJECT");
    assert_eq!(decide(&inverted, "ads.example").await.1, "DIRECT");
    assert_eq!(decide(&inverted, "1.1.1.1").await.1, "DIRECT");
}

#[test]
fn validation() {
    let bad = |t: &str| Router::new(&Config::parse(t).unwrap()).is_err();
    assert!(bad("[Rule]\nDOMAIN,a.com,DIRECT\n"));
    assert!(bad("[Rule]\nDOMAIN,a.com,Missing\nFINAL,DIRECT\n"));
    assert!(bad("[Proxy Group]\nG = select, Ghost\n[Rule]\nFINAL,G\n"));
    assert!(bad("[Proxy Group]\nX = select, Y\nY = select, X\n[Rule]\nFINAL,X\n"));
}

#[test]
fn global_nodes_follow_explicit_scope_and_empty_is_not_all() {
    let text = "[Proxy]\nA=http,127.0.0.1,1\nB=http,127.0.0.1,2\n[Rule]\nFINAL,DIRECT\n";
    let all = router(text);
    assert!(all.global_options().contains(&"B".to_string()));
    let limited = router(&format!("{text}\n[Node Scope]\nnode=A\n"));
    assert_eq!(limited.global_options(), vec!["A", "DIRECT"]);
    assert!(limited.select_global("B").is_err());
    let empty = router(&format!("{text}\n[Node Scope]\n"));
    assert_eq!(empty.global_options(), vec!["DIRECT"]);
    all.select_global("B").unwrap();
    empty.inherit_state(&all);
    assert_eq!(empty.global_policy(), "DIRECT");
    let final_node = router(&format!("{}\n[Node Scope]\n", text.replace("FINAL,DIRECT", "FINAL,B")));
    assert_eq!(final_node.global_options(), vec!["DIRECT", "REJECT"]);
    assert_eq!(final_node.global_policy(), "REJECT", "removing a proxy from scope must not silently turn its default into DIRECT");
}

#[tokio::test]
async fn retiring_a_router_cancels_inflight_rule_refresh_even_when_the_old_set_is_owned() {
    use tokio::io::AsyncWriteExt;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let text = format!("[Rule]\nRULE-SET,http://{}/rules,DIRECT\nFINAL,DIRECT\n", listener.local_addr().unwrap());
    let cfg = Config::parse(&text).unwrap();
    let router = Arc::new(Router::new(&cfg).unwrap());
    let set = router.rule_sets()[0].clone();
    let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-rule-retirement-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&root).unwrap();
    let path = root.join("profile.conf");
    std::fs::write(&path, &text).unwrap();
    router.maintenance.spawn(crate::ruleset::refresh_loop(router.rule_sets(), Duration::from_millis(10), path.to_string_lossy().into_owned(), || async {}));
    let (mut stream, _) = tokio::time::timeout(Duration::from_secs(2), listener.accept()).await.unwrap().unwrap();
    router.retire();
    let body = "DOMAIN,retired.invalid\n";
    let _ = stream.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).as_bytes()).await;
    drop(stream);
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(set.status.lock().entries, 0, "a reply after retirement must not publish into the retained old resource");
    assert!(tokio::time::timeout(Duration::from_millis(80), listener.accept()).await.is_err(), "retired jobs must not start another download");
}

/// A group or a rule naming a policy the profile lacks is the core's own code, with what names it
/// and the missing name, so the app can say which (not the generic `failed`).
#[test]
fn an_unknown_policy_says_what_names_it() {
    use crate::problem::{Code, Problem};
    let group = "[Proxy Group]\n手选 = select, DIRECT, Stream\n[Rule]\nFINAL,手选\n";
    let error = Router::new(&Config::parse(group).unwrap()).err().expect("a group naming nothing must fail");
    let problem = Problem::fatal(&error);
    assert_eq!(problem.code, Code::ConfigUnknownPolicy);
    assert_eq!(problem.subject.as_ref().map(|s| (s.kind.as_str(), s.name.as_str())), Some(("group", "手选")));
    assert_eq!(problem.other.as_deref(), Some("Stream"));

    let rule = "[Rule]\nDOMAIN,a.example,Stream\nFINAL,DIRECT\n";
    let problem = Problem::fatal(&Router::new(&Config::parse(rule).unwrap()).err().expect("a rule naming nothing must fail"));
    assert_eq!(problem.code, Code::ConfigUnknownPolicy);
    assert_eq!(problem.subject.as_ref().map(|s| s.kind.as_str()), Some("rule"));
    assert_eq!(problem.other.as_deref(), Some("Stream"));
}

/// Each rule counts the connections it decided (`GET /v1/rules`), as the rule sets count theirs:
/// a preview (route test, trace) does not count, and a reload carries a rule's count to the same
/// rule while a changed one starts again.
#[tokio::test]
async fn rules_count_the_connections_they_decide() {
    use crate::util::Target;
    let text = "[Rule]\nDOMAIN,a.example,REJECT\nDOMAIN-SUFFIX,b.example,DIRECT\nFINAL,DIRECT\n";
    let router = Router::new(&Config::parse(text).unwrap()).unwrap();
    router.decide(&Target::new("a.example", 443)).await.unwrap();
    router.decide(&Target::new("x.b.example", 443)).await.unwrap();
    router.decide(&Target::new("y.b.example", 443)).await.unwrap();
    router.decide(&Target::new("other.example", 443)).await.unwrap();
    crate::router::preview_route(router.decide(&Target::new("a.example", 443))).await.unwrap();
    router.trace(&Target::new("a.example", 443), &crate::rule::ConnInfo::default(), None).await.unwrap();
    let hits = |r: &Router| r.rule_hits().into_iter().map(|(_, _, _, h)| h).collect::<Vec<_>>();
    assert_eq!(hits(&router), [1, 2, 1], "previews do not count");
    // The second rule changes; the others keep their counts.
    let changed = "[Rule]\nDOMAIN,a.example,REJECT\nDOMAIN-SUFFIX,b.example,REJECT\nFINAL,DIRECT\n";
    let reloaded = Router::new(&Config::parse(changed).unwrap()).unwrap();
    reloaded.carry_rule_hits(&router);
    assert_eq!(hits(&reloaded), [1, 0, 1]);
}
