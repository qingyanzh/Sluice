/// Found by comparing share links with mihomo (`scripts/ci/node-compat-links.txt`): TUIC
/// parameters written with `_` were dropped, Trojan's `security` and gRPC's `mode=gun`
/// were reported though honoured, and an unusable transport had no report key.
#[test]
fn share_link_parameters_match_what_mihomo_reads() {
    let uuid = "b831381d-6324-4d53-ad4f-8cda48b30811";
    for key in ["udp_relay_mode", "udp-relay-mode"] {
        let (_, def, ignored) = parse_link_reporting(&format!("tuic://{uuid}:p@t.example:443?{key}=quic&congestion_control=bbr&allow_insecure=1#T")).unwrap();
        assert!(ignored.is_empty(), "{key}: {ignored:?}");
        let line = def.to_line("T");
        assert!(line.contains("udp-relay-mode=quic") && line.contains("skip-cert-verify=true"), "{key}: {line}");
    }
    let (_, _, ignored) = parse_link_reporting("trojan://p@t.example:443?security=tls&type=grpc&serviceName=s&mode=gun#T").unwrap();
    assert!(ignored.is_empty(), "{ignored:?}");
    let (_, _, ignored) = parse_link_reporting("trojan://p@t.example:443?type=grpc&serviceName=s&mode=multi#T").unwrap();
    assert_eq!(ignored, ["mode"], "multi mode is not used");
    let error = parse_link_reporting("trojan://p@t.example:443?security=reality&pbk=k#T").unwrap_err();
    assert_eq!(key_from_error(&format!("{error:#}")), "node-option:security");
    let vmess = format!(
        "vmess://{}",
        base64::Engine::encode(
            &base64::engine::general_purpose::STANDARD,
            format!(r#"{{"v":"2","ps":"H2","add":"v.example","port":"443","id":"{uuid}","net":"h2","tls":"tls"}}"#)
        )
    );
    let (_, def, ignored) = parse_link_reporting(&vmess).unwrap();
    assert!(ignored.is_empty() && format!("{def:?}").contains("H2(H2Opts"), "{def:?} {ignored:?}");
    let vmess = format!(
        "vmess://{}",
        base64::Engine::encode(
            &base64::engine::general_purpose::STANDARD,
            format!(r#"{{"v":"2","ps":"Q","add":"v.example","port":"443","id":"{uuid}","net":"quic","tls":"tls"}}"#)
        )
    );
    let error = parse_link_reporting(&vmess).unwrap_err();
    assert_eq!(key_from_error(&format!("{error:#}")), "node-option:network");
}

/// A template's groups as loading takes them (`expand` for a `template=true` source).
fn import_groups(cfg: &mut Config, source: &str, text: &str) -> Result<()> {
    let (groups, _) = parse_group_defs_report(source, text, &GroupSources::default())?;
    import_group_defs(cfg, source, groups)
}

#[test]
fn imports_smart_and_subnet_with_namespaced_mapping_targets_and_order() {
    let mut cfg = Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
    let nodes = parse("HK = trojan, hk.example, 443, password=p\nJP = trojan, jp.example, 443, password=p\n").0;
    register_nodes(&mut cfg, "Airport", &nodes).unwrap();
    import_groups(
        &mut cfg,
        "Airport",
        "[Proxy Group]\nSmart = smart,HK,JP,policy-priority=\"^HK$:0.8\"\nNetwork = subnet,SSID:Home=Smart,TYPE:WIFI=JP,default=DIRECT\n",
    )
    .unwrap();
    let crate::config::GroupKind::Subnet { default, entries } = &cfg.groups[1].kind else { panic!() };
    assert_eq!(default, "DIRECT");
    assert_eq!(entries, &[("SSID:Home".into(), "@Airport/group/Smart".into()), ("TYPE:WIFI".into(), "@Airport/JP".into())]);
    let router = crate::router::Router::new(&cfg).unwrap();
    router.set_network_environment(crate::policy::NetworkEnvironment { ssid: Some("Home".into()), ..Default::default() });
    assert_eq!(router.resolve("@Airport/group/Network").unwrap(), "@Airport/HK");
}

#[test]
fn imports_upstream_group_topology_without_overwriting_profile_rules_or_settings() {
    let mut cfg = Config::parse("[General]\nhttp-listen=127.0.0.1:12345\n[Rule]\nFINAL,DIRECT\n").unwrap();
    let nodes = parse("HK = trojan, hk.example, 443, password=p\nJP = trojan, jp.example, 443, password=p\n").0;
    register_nodes(&mut cfg, "Airport", &nodes).unwrap();
    let yaml = "proxies: []\nproxy-groups:\n  - {name: Auto, type: url-test, proxies: [HK, JP], url: 'https://example.test/check', interval: 120, tolerance: 25}\n  - {name: Main, type: select, proxies: [Auto, DIRECT]}\nrules: [MATCH,REJECT]\n";
    import_groups(&mut cfg, "Airport", yaml).unwrap();
    assert_eq!(cfg.groups[0].name, "@Airport/group/Auto");
    assert_eq!(cfg.groups[0].options, ["@Airport/HK", "@Airport/JP"]);
    assert_eq!(cfg.groups[0].interval_secs, 120);
    assert_eq!(cfg.groups[0].kind, crate::config::GroupKind::UrlTest { tolerance_ms: 25, metric: crate::config::LatencyMetric::FirstResponse });
    // A source that names its reading (Sluice's templates) keeps it; a bad one is refused.
    let mut named = Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
    register_nodes(&mut named, "Airport", &nodes).unwrap();
    import_groups(&mut named, "Airport", &yaml.replace("tolerance: 25}", "tolerance: 25, latency-metric: rtt}")).unwrap();
    assert_eq!(named.groups[0].kind, crate::config::GroupKind::UrlTest { tolerance_ms: 25, metric: crate::config::LatencyMetric::Rtt });
    let mut bad = Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
    register_nodes(&mut bad, "Airport", &nodes).unwrap();
    let _ = import_groups(&mut bad, "Airport", &yaml.replace("tolerance: 25}", "tolerance: 25, latency-metric: connect}"));
    assert!(!bad.groups.iter().any(|g| g.name == "@Airport/group/Auto"), "connect is not a reading to choose by");
    assert_eq!(cfg.groups[1].options, ["@Airport/group/Auto", "DIRECT"]);
    assert_eq!(cfg.general.http_listen.as_deref(), Some("127.0.0.1:12345"));
    assert_eq!(cfg.rules[0].policy, "DIRECT");
    crate::router::Router::new(&cfg).unwrap();
    let ini = "[General]\nhttp-listen=0.0.0.0:9999\n[Proxy Group]\nAuto = fallback, HK, JP, url=http://127.0.0.1/\nMain = select, Auto, DIRECT\n[Rule]\nFINAL,REJECT\n";
    register_nodes(&mut cfg, "Other", &nodes).unwrap();
    import_groups(&mut cfg, "Other", &STANDARD.encode(ini)).unwrap();
    assert_eq!(cfg.groups[3].name, "@Other/group/Main");
    assert_eq!(cfg.groups[3].options, ["@Other/group/Auto", "DIRECT"]);
    crate::router::Router::new(&cfg).unwrap();
}

#[test]
fn unknown_group_sources_are_skipped_instead_of_importing_an_empty_group() {
    let mut cfg = Config::default();
    let yaml = "proxy-groups:\n  - {name: Main, type: select, use: [External]}\n  - {name: Other, type: select, proxies: [DIRECT], icon: x}\n";
    import_groups(&mut cfg, "A", yaml).unwrap();
    assert_eq!(cfg.groups.iter().map(|g| g.name.as_str()).collect::<Vec<_>>(), [group_reference("A", "Other")]);
    let (_, issues) = parse_group_defs_report("A", yaml, &GroupSources::default()).unwrap();
    assert_eq!(issues, ["group-option:use"]);
    assert_ne!(node_reference("A", "group/Main"), group_reference("A", "Main"));
}

#[test]
fn imported_server_addresses_cannot_inject_config_lines_or_parameters() {
    for server in ["host\n[General]\nallow-lan = true", "host,password=changed", "host\r\n[Rule]", "", "bad host"] {
        let yaml =
            format!("proxies: [{{name: Test, type: ss, server: {}, port: 443, cipher: aes-128-gcm, password: p}}]", serde_json::to_string(server).unwrap());
        let imported = manual_nodes(&yaml);
        assert!(imported.nodes.is_empty(), "invalid server was exported: {:?}", imported.nodes);
        assert!(!imported.skipped.is_empty());
    }
}
use super::*;

#[tokio::test]
async fn one_subscription_refresh_covers_only_that_subscription() {
    let covers = |name: &'static str| async move { FORCE_REFRESH.try_with(|r| r.as_ref().is_some_and(|r| r.covers(name))).unwrap_or(false) };
    assert!(with_refresh_of("Delta", covers("Delta")).await);
    assert!(!with_refresh_of("Delta", covers("Gamma")).await);
    assert!(with_refresh(true, covers("Gamma")).await);
    assert!(!with_refresh(false, covers("Gamma")).await);
    assert!(!covers("Gamma").await, "no scope, no forced download");
}
use crate::config::parse_proxy;

fn library_dir(library: &str) -> crate::util::TestPath {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-nodelib-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    std::fs::write(dir.join("a.yaml"), "proxies:\n  - {name: 香港 01, type: trojan, server: a1.example, port: 443, password: x}\n  - {name: 日本 01, type: trojan, server: a2.example, port: 443, password: x}\n").unwrap();
    std::fs::write(dir.join("b.yaml"), "proxies:\n  - {name: 美国 01, type: trojan, server: b1.example, port: 443, password: x}\n").unwrap();
    std::fs::write(dir.join(NODE_LIBRARY_FILE), library).unwrap();
    dir
}

const LIBRARY: &str = "[Subscription]\nA = policy-path=a.yaml\nB = policy-path=b.yaml\n[Proxy]\n我的新加坡 = trojan, sg.example, 443, password=x\n[Proxy Group]\n经新加坡到美国 = relay, 我的新加坡, @B/美国%2001\n";

async fn load(dir: &Path, profile: &str) -> Result<Config> {
    let mut cfg = Config::parse(profile)?;
    merge_node_library(&mut cfg, dir)?;
    expand(&mut cfg, dir, true).await?;
    Ok(cfg)
}

fn options<'a>(cfg: &'a Config, group: &str) -> Vec<&'a str> {
    cfg.groups.iter().find(|g| g.name == group).unwrap().options.iter().map(String::as_str).collect()
}

/// Surge's `underlying-proxy` was left off, and the node dialed straight from this Mac.
#[tokio::test]
async fn surge_nodes_keep_the_node_they_are_reached_through() {
    let dir = library_dir("");
    let surge = "[Proxy]\n前置 = trojan, f.example, 443, password=x\n\
        落地 = ss, l.example, 443, encrypt-method=aes-128-gcm, password=x, underlying-proxy=前置 // exit\n\
        经组 = trojan, g.example, 443, password=x, underlying-proxy=自动选择\n[Proxy Group]\n自动选择 = url-test, 前置\n";
    std::fs::write(dir.join("c.conf"), surge).unwrap();
    let cfg = load(&dir, "[Subscription]\nC = policy-path=c.conf\n[Proxy Group]\nP = select, use=C\n[Rule]\nFINAL,P\n").await.unwrap();
    assert_eq!(options(&cfg, "P"), ["@C/前置", "@C/落地"]);
    let chain = cfg.groups.iter().find(|g| g.name == "@C/落地").expect("reached through the other node");
    assert_eq!((chain.kind.clone(), chain.options.clone()), (GroupKind::Relay, vec!["@C/前置".to_string(), "@C/落地#direct".to_string()]));
    let skipped: Vec<_> = cfg.subscriptions[0].skipped.iter().map(|n| (n.name.as_str(), n.key.as_str())).collect();
    assert_eq!(skipped, [("经组", "node-option:dialer-proxy")], "a policy group is not imported");
    crate::router::Router::new(&cfg).unwrap().resolve("@C/落地").unwrap();

    let pasted = manual_nodes(surge);
    assert_eq!(pasted.chains, ["落地 = relay, 前置, 落地 直连"]);
    assert_eq!(pasted.skipped.iter().map(|n| n.name.as_str()).collect::<Vec<_>>(), ["经组"]);
}

#[tokio::test]
async fn a_subscription_keeps_its_dialer_chains_and_never_drops_one_silently() {
    let dir = library_dir("");
    std::fs::write(
        dir.join("c.yaml"),
        concat!(
            "proxies:\n",
            "  - {name: 前置, type: trojan, server: f.example, port: 443, password: x}\n",
            "  - {name: 落地, type: trojan, server: l.example, port: 443, password: x, dialer-proxy: 前置}\n",
            "  - {name: 经组, type: trojan, server: g.example, port: 443, password: x, dialer-proxy: 自动选择}\n",
            "  - {name: 甲, type: trojan, server: a.example, port: 443, password: x, dialer-proxy: 乙}\n",
            "  - {name: 乙, type: trojan, server: b.example, port: 443, password: x, dialer-proxy: 甲}\n",
            "proxy-groups:\n  - {name: 自动选择, type: url-test, proxies: [前置]}\n",
        ),
    )
    .unwrap();
    let cfg = load(&dir, "[Subscription]\nC = policy-path=c.yaml\n[Proxy Group]\nP = select, use=C\n[Rule]\nFINAL,P\n").await.unwrap();
    assert_eq!(options(&cfg, "P"), ["@C/前置", "@C/落地"]);
    let chain = cfg.groups.iter().find(|g| g.name == "@C/落地").expect("the node is reached through its dialer");
    assert_eq!((chain.kind.clone(), chain.options.clone()), (GroupKind::Relay, vec!["@C/前置".to_string(), "@C/落地#direct".to_string()]));
    let info = &cfg.subscriptions[0];
    let skipped: Vec<_> = info.skipped.iter().map(|n| (n.name.as_str(), n.key.as_str())).collect();
    assert_eq!(skipped, [("经组", "node-option:dialer-proxy"), ("甲", "node-option:dialer-proxy"), ("乙", "node-option:dialer-proxy")]);
    assert!(info.skipped[0].reason.contains("policy group"));
    assert_eq!(info.node_count, 2);
    let router = crate::router::Router::new(&cfg).unwrap();
    router.resolve("@C/落地").unwrap();
}

#[tokio::test]
async fn provider_nodes_and_base64_configs_keep_their_dialer_chains() {
    use base64::Engine;
    let dir = library_dir("");
    std::fs::write(dir.join("p.yaml"), "proxies:\n  - {name: Entry, type: trojan, server: e.example, port: 443, password: x}\n  - {name: Exit, type: trojan, server: x.example, port: 443, password: x, dialer-proxy: Entry}\n").unwrap();
    std::fs::write(dir.join("full.yaml"), "proxy-providers:\n  P: {type: file, path: p.yaml}\nproxy-groups:\n  - {name: G, type: select, use: [P]}\n").unwrap();
    let cfg = load(&dir, "[Subscription]\nS = policy-path=full.yaml\n[Proxy Group]\nX = select, use=S\n[Rule]\nFINAL,X\n").await.unwrap();
    let exit = node_reference("S", "P/Exit");
    let chain = cfg.groups.iter().find(|g| g.name == exit).expect("the provider's Exit goes through its Entry");
    assert_eq!(chain.options[0], node_reference("S", "P/Entry"));
    crate::router::Router::new(&cfg).unwrap();
    let yaml = "proxies:\n  - {name: Entry, type: trojan, server: e.example, port: 443, password: x}\n  - {name: Exit, type: trojan, server: x.example, port: 443, password: x, dialer-proxy: Entry}\n";
    std::fs::write(dir.join("b64.txt"), base64::engine::general_purpose::STANDARD.encode(yaml)).unwrap();
    let cfg = load(&dir, "[Subscription]\nB = policy-path=b64.txt\n[Proxy Group]\nX = select, use=B\n[Rule]\nFINAL,X\n").await.unwrap();
    assert!(cfg.groups.iter().any(|g| g.name == "@B/Exit" && g.kind == GroupKind::Relay), "an encoded config keeps its chain");
}

#[tokio::test]
async fn dialer_chains_do_not_depend_on_node_order_and_hidden_hops_get_free_names() {
    let dir = library_dir("");
    std::fs::write(
        dir.join("c.yaml"),
        concat!(
            "proxies:\n",
            "  - {name: E, type: trojan, server: e.example, port: 443, password: x}\n",
            "  - {name: A, type: trojan, server: a.example, port: 443, password: x, dialer-proxy: E}\n",
            "  - {name: B, type: trojan, server: b.example, port: 443, password: x, dialer-proxy: A}\n",
            "  - {name: A#direct, type: trojan, server: d.example, port: 443, password: x}\n",
            "  - {name: X, type: trojan, server: x.example, port: 443, password: x, dialer-proxy: Y}\n",
            "  - {name: Y, type: trojan, server: y.example, port: 443, password: x, dialer-proxy: Missing}\n",
        ),
    )
    .unwrap();
    let cfg = load(&dir, "[Subscription]\nC = policy-path=c.yaml\n[Proxy Group]\nP = select, use=C\n[Rule]\nFINAL,P\n").await.unwrap();
    let chain = |name: &str| cfg.groups.iter().find(|g| g.name == name).map(|g| g.options.clone());
    assert_eq!(chain("@C/A").unwrap()[0], "@C/E");
    assert_eq!(chain("@C/B").unwrap()[0], "@C/A", "B goes through A's chain even though A was converted first");
    assert_ne!(chain("@C/A").unwrap()[1], "@C/A#direct", "the hidden hop does not take a real node's name");
    let skipped: Vec<_> = cfg.subscriptions[0].skipped.iter().map(|n| n.name.as_str()).collect();
    assert!(skipped.contains(&"X") && skipped.contains(&"Y"), "a node whose dialer is skipped is skipped too: {skipped:?}");
    crate::router::Router::new(&cfg).unwrap();
}

#[tokio::test]
async fn a_full_configs_providers_are_nodes_of_that_one_subscription() {
    let dir = library_dir("");
    std::fs::write(dir.join("hk.yaml"), "proxies:\n  - {name: 香港 01, type: trojan, server: h1.example, port: 443, password: x}\n  - {name: 香港 高倍 x3, type: trojan, server: h2.example, port: 443, password: x}\n").unwrap();
    std::fs::write(dir.join("jp.yaml"), "proxies:\n  - {name: 香港 01, type: trojan, server: j1.example, port: 443, password: x}\n").unwrap();
    std::fs::write(
        dir.join("full.yaml"),
        concat!(
            "proxies:\n  - {name: 自有, type: trojan, server: o.example, port: 443, password: x}\n",
            "proxy-providers:\n",
            "  香港: {type: file, path: hk.yaml, exclude-filter: 高倍}\n",
            "  日本: {type: file, path: jp.yaml, health-check: {enable: true, url: 'http://cp.example'}}\n",
            "  坏的: {type: inline, payload: []}\n",
            "proxy-groups:\n  - {name: 全部, type: select, use: [香港, 日本]}\n",
            "rules:\n  - MATCH,全部\n",
        ),
    )
    .unwrap();
    let cfg = load(&dir, "[Subscription]\n机场 = policy-path=full.yaml\n[Proxy Group]\nP = select, use=机场\n[Rule]\nFINAL,P\n").await.unwrap();
    assert_eq!(
        options(&cfg, "P"),
        ["@机场/自有", "@机场/香港%2F香港%2001", "@机场/日本%2F香港%2001"],
        "same names from two providers stay apart: {:?}",
        cfg.subscriptions[0].skipped
    );
    assert_eq!(cfg.subscriptions.len(), 1, "providers do not become subscriptions");
    let info = &cfg.subscriptions[0];
    assert_eq!(info.node_count, 3);
    assert!(info.skipped.iter().all(|n| n.name != "日本"), "a health check only tunes a provider: {:?}", info.skipped);
    assert!(info.skipped.iter().any(|n| n.name == "坏的" && n.key.starts_with("provider-")), "an unusable provider is reported by name: {:?}", info.skipped);
    let names: Vec<_> = cfg.subscription_nodes.iter().map(|n| n.name.as_str()).collect();
    assert_eq!(names, ["自有", "香港 01", "香港 01"], "nodes keep their own names for display");
    assert!(cfg.groups.iter().all(|g| !g.name.contains("全部")), "the source's groups and rules are not imported");
    let filtered =
        load(&dir, "[Subscription]\n机场 = policy-path=full.yaml, policy-regex-exclude=\"香港\"\n[Proxy Group]\nP = select, use=机场\n[Rule]\nFINAL,P\n")
            .await
            .unwrap();
    let names: Vec<_> = filtered.subscription_nodes.iter().map(|n| n.name.as_str()).collect();
    assert_eq!(names, ["自有"], "the subscription's own exclude also covers its providers' nodes");
}

#[test]
fn pasted_nodes_become_library_lines_with_their_chains() {
    let yaml = concat!(
        "proxies:\n",
        "  - {name: 前置, type: trojan, server: f.example, port: 443, password: x}\n",
        "  - {name: 落地, type: trojan, server: l.example, port: 443, password: x, dialer-proxy: 前置}\n",
        "  - {name: \"名,字=有\", type: trojan, server: n.example, port: 443, password: x}\n",
        "  - {name: 前置, type: trojan, server: g.example, port: 443, password: x}\n",
        "  - {name: 经组, type: trojan, server: o.example, port: 443, password: x, dialer-proxy: 某组}\n",
        "  - {name: 坏, type: vless, server: b.example, port: 443, uuid: not-a-uuid-and-longer-than-thirty-bytes}\n",
    );
    let out = manual_nodes(yaml);
    let names: Vec<_> = out.nodes.iter().map(|l| l.split_once(" =").unwrap().0.to_string()).collect();
    assert_eq!(names, ["前置", "落地 直连", "名 字 有", "前置 2"]);
    assert_eq!(out.chains, ["落地 = relay, 前置, 落地 直连"]);
    let skipped: Vec<_> = out.skipped.iter().map(|n| (n.name.as_str(), n.key.as_str())).collect();
    assert_eq!(skipped, [("经组", "node-option:dialer-proxy"), ("坏", "node:invalid")]);
    // What it prints is a valid node library.
    let library = format!("[Proxy]\n{}\n[Proxy Group]\n{}\n", out.nodes.join("\n"), out.chains.join("\n"));
    node_library(&library).unwrap();
    let links = manual_nodes("trojan://x@a.example:443#A\nnot a node\n");
    assert_eq!(links.nodes.len(), 1);
    assert_eq!(links.skipped.len(), 1);
}

#[tokio::test]
async fn the_node_library_is_every_profiles_nodes_and_all_nodes_means_all_of_them() {
    let dir = library_dir(LIBRARY);
    let cfg = load(&dir, "[Proxy Group]\n默认出口 = select, use=*\n只要 A = select, use=A\n[Rule]\nFINAL,默认出口\n").await.unwrap();
    assert_eq!(options(&cfg, "默认出口"), ["@A/香港%2001", "@A/日本%2001", "@B/美国%2001", "我的新加坡", "经新加坡到美国"]);
    assert_eq!(options(&cfg, "只要 A"), ["@A/香港%2001", "@A/日本%2001"]);
    assert_eq!(cfg.library_chains, ["经新加坡到美国"]);
    // A profile's own relay group is a policy, not a node; it is not offered as one.
    let cfg = load(&dir, "[Proxy Group]\n本地链 = relay, 我的新加坡, @A/日本%2001\n默认出口 = select, use=*\n[Rule]\nFINAL,默认出口\n").await.unwrap();
    assert!(!options(&cfg, "默认出口").contains(&"本地链"));
    // Filters and protocol exclusions apply to manual nodes and chains too.
    let cfg = load(&dir, "[Proxy Group]\n美国 = select, use=*, node-filter=\"美国\"\n[Rule]\nFINAL,美国\n").await.unwrap();
    assert_eq!(options(&cfg, "美国"), ["@B/美国%2001", "经新加坡到美国"], "a chain is placed by its last hop, its name aside");
}

#[tokio::test]
async fn a_broken_library_subscription_is_its_own_error_not_every_profiles() {
    let dir = library_dir("[Subscription]\nA = policy-path=a.yaml\n坏的 = policy-path=missing.yaml\n");
    let cfg = load(&dir, "[Proxy Group]\n默认出口 = select, use=*\n[Rule]\nFINAL,默认出口\n").await.expect("a strict load still succeeds");
    let broken = cfg.subscriptions.iter().find(|s| s.group == "坏的").unwrap();
    assert!(broken.last_error.is_some());
    assert_eq!(options(&cfg, "默认出口"), ["@A/香港%2001", "@A/日本%2001"]);
    // A profile's own subscription stays strict.
    assert!(load(&dir, "[Subscription]\n自己的 = policy-path=missing.yaml\n[Proxy Group]\nP = select, use=自己的, DIRECT\n[Rule]\nFINAL,P\n").await.is_err());
}

#[tokio::test]
async fn a_smart_profile_lists_one_default_exit_once_its_template_loads() {
    let dir = library_dir(LIBRARY);
    let text = crate::profile_import::smart_profile("", "smart-cn", &[]).unwrap();
    let cfg = load(&dir, &text).await.unwrap();
    let named: Vec<_> = cfg.groups.iter().filter(|g| g.name == "默认出口" || g.name.ends_with("/group/默认出口")).map(|g| g.name.clone()).collect();
    assert_eq!(named.len(), 1, "{named:?}");
    assert!(named[0].starts_with('@'), "the template's group stays: {named:?}");
    // A profile that routes something else through its own group keeps it.
    let kept = text.replace("[Rule]\n", "[Rule]\nDOMAIN,example.org,默认出口\n");
    let cfg = load(&dir, &kept).await.unwrap();
    assert!(cfg.groups.iter().any(|g| g.name == "默认出口"));
}

#[tokio::test]
async fn library_names_never_shadow_a_profiles_own() {
    let dir = library_dir(LIBRARY);
    for (profile, kind) in [
        ("[Proxy Group]\nA = select, DIRECT\n", "策略组"),
        ("[Proxy]\n我的新加坡 = trojan, x.example, 443, password=y\n", "节点"),
        ("[Subscription]\n经新加坡到美国 = policy-path=b.yaml\n", "订阅"),
    ] {
        let error = load(&dir, profile).await.unwrap_err().to_string();
        assert!(error.contains("同名") && error.contains(kind), "{error}");
    }
    for bad in [
        "[Rule]\nFINAL,DIRECT\n",
        "[Proxy Group]\nP = select, DIRECT\n",
        "[Proxy Group]\nC = relay, 自动选择, @A/香港%2001\n",
        "[Subscription]\nT = policy-path=sluice:template/smart-cn, template=true, import-groups=true, import-rules=true\n",
        "[General]\nhttp-listen = 127.0.0.1:1\n",
    ] {
        assert!(node_library(bad).is_err(), "{bad}");
    }
    let mut cfg = Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
    merge_node_library(&mut cfg, &dir.join("no-such-dir")).unwrap();
    assert!(cfg.providers.is_empty(), "no library is an empty library");
}

#[tokio::test]
async fn a_node_scope_narrows_all_nodes_by_subscription_server_and_name() {
    let dir = library_dir(LIBRARY);
    let profile = "[Node Scope]\nsubscription = B\nnode = trojan|A2.example|443\nnode = 经新加坡到美国\nnode = trojan|gone.example|443\n[Proxy Group]\n默认出口 = select, use=*\n[Rule]\nFINAL,默认出口\n";
    let cfg = load(&dir, profile).await.unwrap();
    assert_eq!(options(&cfg, "默认出口"), ["@A/日本%2001", "@B/美国%2001", "经新加坡到美国"], "the identity matches whatever the node is called");
    assert_eq!(cfg.node_scope_missing, 1);
    let router = crate::router::Router::new(&cfg).unwrap();
    assert_eq!(router.global_options(), vec!["@A/日本%2001", "@B/美国%2001", "DIRECT", "经新加坡到美国", "默认出口"]);
    assert!(router.select_global("@A/香港%2001").is_err());
    assert!(router.select_global("经新加坡到美国").is_ok());
    let empty = load(&dir, "[Node Scope]\n[Proxy Group]\nP=select,use=*\n[Rule]\nFINAL,P\n").await.unwrap();
    assert!(empty.node_scope.is_some());
    assert_eq!(options(&empty, "P"), vec!["REJECT"]);
    let router = crate::router::Router::new(&empty).unwrap();
    assert_eq!(router.global_options(), vec!["DIRECT", "P"]);
    assert!(Config::parse("[Node Scope]\nsomething = A\n").is_err());
    let scope = crate::config::NodeScope { subscriptions: vec![], nodes: vec!["HK".into(), "trojan|A2.example|443".into()] };
    assert!(scope.takes_node("HK") && !scope.takes_node("hk"), "manual nodes and chains named apart by case stay apart");
    assert!(scope.takes_server("trojan|a2.example|443"), "server names are case-insensitive");
}

#[tokio::test]
async fn smart_templates_take_manual_nodes_and_chains_into_their_region_groups() {
    let dir = library_dir(&LIBRARY.replace("我的新加坡 = trojan", "新加坡 自建 = trojan").replace("relay, 我的新加坡", "relay, 新加坡 自建"));
    let text = crate::profile_import::smart_profile("[General]\napi-listen = 127.0.0.1:0\n", "smart-cn", &[("A".into(), "a.yaml".into())])
        .unwrap()
        .replace("A = policy-path=\"a.yaml\"\n", "");
    let cfg = load(&dir, &text).await.unwrap();
    let group =
        |name: &str| options(&cfg, &group_reference(crate::profile_import::SMART_TEMPLATE_NAME, name)).into_iter().map(str::to_string).collect::<Vec<_>>();
    assert_eq!(group("新加坡"), ["新加坡 自建"], "a manual node joins its region by name");
    assert_eq!(group("美国"), ["@B/美国%2001", "经新加坡到美国"], "a chain joins the region it leaves from");
    assert!(group("全部节点").contains(&"@A/香港%2001".to_string()));
    for service in ["AI", "TikTok"] {
        let allowed = group(&format!("{service} 自动"));
        assert!(allowed.contains(&"新加坡 自建".to_string()));
        assert!(allowed.contains(&"经新加坡到美国".to_string()));
        assert!(!allowed.contains(&"@A/香港%2001".to_string()));
    }
}

#[tokio::test]
async fn service_filters_apply_to_confirmed_relay_exits_and_empty_node_scopes() {
    let dir = library_dir(LIBRARY);
    let text = crate::profile_import::smart_profile("", "smart-cn", &[]).unwrap();
    let mut cfg = Config::parse(&text).unwrap();
    cfg.node_regions.insert("trojan|b1.example|443".into(), "HK".into());
    cfg.node_regions.insert("trojan|sg.example|443".into(), "HK".into());
    merge_node_library(&mut cfg, &dir).unwrap();
    expand(&mut cfg, &dir, true).await.unwrap();
    for service in ["AI", "TikTok"] {
        let key = group_reference(crate::profile_import::SMART_TEMPLATE_NAME, &format!("{service} 自动"));
        assert_eq!(options(&cfg, &key), ["@A/日本%2001"]);
    }
    let mut cfg = Config::parse(&format!("{text}\n[Node Scope]\n")).unwrap();
    merge_node_library(&mut cfg, &dir).unwrap();
    expand(&mut cfg, &dir, true).await.unwrap();
    let router = crate::router::Router::new(&cfg).unwrap();
    for service in ["AI", "TikTok"] {
        let key = group_reference(crate::profile_import::SMART_TEMPLATE_NAME, service);
        assert_eq!(router.resolve(&key).unwrap(), "REJECT");
    }
}

#[test]
fn yaml_region_exclusions_reject_malformed_or_unpaired_metadata() {
    let sources = GroupSources::default();
    for extra in [
        "sluice-exclude-regions: HK",
        "sluice-exclude-regions: [HKG], sluice-exclude-region-filter: HK",
        "sluice-exclude-region-filter: HK",
        "sluice-exclude-regions: [HK], sluice-exclude-region-filter: 42",
        "sluice-exclude-regions: [HK], sluice-exclude-region-filter: '['",
    ] {
        let doc = crate::yaml_nodes::load(&format!("{{name: Service, type: select, proxies: [REJECT], {extra}}}")).unwrap();
        assert!(parse_yaml_group(&doc, &sources).is_err(), "{extra}");
    }
}

use base64::engine::general_purpose::STANDARD;

const NOTICES: &[&str] = &[
    "剩余流量：254.46 GB",
    "套餐到期：长期有效",
    "9.2 GB | 150 GB",
    "Expire Date：2026-12-22",
    "官网",
    "重置",
    "Traffic: 254 GB",
    "Expire: never",
    "Placeholder",
    "Zero",
    "DNS",
    "Port one",
    "Port zero",
];

fn pseudo_nodes() -> Vec<(&'static str, &'static str, u16)> {
    NOTICES
        .iter()
        .enumerate()
        .map(|(i, name)| {
            (
                *name,
                match i {
                    8 => "127.0.0.1",
                    9 => "0.0.0.0",
                    10 => "1.1.1.1",
                    _ => "node.example.com",
                },
                match i {
                    11 => 1,
                    12 => 0,
                    _ => 443,
                },
            )
        })
        .collect()
}

#[test]
fn standard_proxy_links_roundtrip_credentials_tls_and_default_ports() {
    for (link, kind, port) in [
        ("socks5://user:p%40ss%3Aword@[2001:db8::1]:1080#Socks", "socks5", 1080),
        ("socks://dXNlcjpwYXNz@localhost:1081#Socks", "socks5", 1081),
        ("http://user:pass@localhost#Http", "http", 80),
        ("https://user:pass@localhost?sni=proxy.example#Tls", "https", 443),
        ("socks5-tls://user:pass@localhost:443#SocksTls", "socks5", 443),
    ] {
        let (name, proxy) = parse_link(link).unwrap();
        assert_eq!(proxy.endpoint().port, port);
        let line = proxy.to_line(name.as_deref().unwrap());
        assert!(line.split_once('=').unwrap().1.trim_start().starts_with(kind));
        let (_, again) = crate::config::parse_proxy(&line).unwrap();
        assert_eq!(again.to_line("node"), proxy.to_line("node"));
        crate::router::Router::new(&crate::config::Config::parse(&format!("[Proxy]\n{line}\n[Rule]\nFINAL,{}", name.unwrap())).unwrap()).unwrap();
    }
    assert!(parse_link("https://provider.example/subscription/token").is_err());
    let (_, proxy) = parse_link("socks5://u:p%2540@localhost:1080").unwrap();
    assert!(proxy.to_line("P").contains("p%40"), "Percent escapes must be decoded exactly once");
}

#[test]
fn updates_record_added_and_removed_nodes_and_keep_the_last_change() {
    let info = |nodes: &[&str], error: Option<&str>| SubscriptionInfo {
        skipped: Vec::new(),
        group: "A".into(),
        url: "u".into(),
        metadata: Default::default(),
        last_error: error.map(|e| crate::problem::Failure::new(crate::problem::Code::Failed, e)),
        node_count: nodes.len(),
        notices: vec![],
        nodes: nodes.iter().map(|n| n.to_string()).collect(),
        groups: vec![],
        rules: None,
        change: None,
        template: None,
    };
    let first = vec![info(&["HK", "JP"], None)];
    let mut same = vec![info(&["JP", "HK"], None)];
    mark_changes(&first, &mut same);
    assert_eq!(same[0].change, None);
    let mut changed = vec![info(&["HK", "SG"], None)];
    mark_changes(&same, &mut changed);
    let change = changed[0].change.clone().unwrap();
    assert_eq!((change.added, change.removed), (vec!["SG".to_string()], vec!["JP".to_string()]));
    let mut failed = vec![info(&[], Some("timeout"))];
    mark_changes(&changed, &mut failed);
    assert_eq!(failed[0].change, changed[0].change);
    let mut other_url = vec![SubscriptionInfo { url: "v".into(), ..info(&["X"], None) }];
    mark_changes(&changed, &mut other_url);
    assert_eq!(other_url[0].change, None);
    // A managed source also reports its groups and rule count.
    let managed =
        |groups: &[&str], rules| SubscriptionInfo { groups: groups.iter().map(|g| g.to_string()).collect(), rules: Some(rules), ..info(&["HK", "SG"], None) };
    let mut later = vec![managed(&["Main", "Video"], 120)];
    mark_changes(&[managed(&["Main", "AI"], 118)], &mut later);
    let change = later[0].change.clone().unwrap();
    assert_eq!((change.groups_added, change.groups_removed, change.rules), (vec!["Video".to_string()], vec!["AI".to_string()], Some((118, 120))));
    assert!(change.added.is_empty());
}

#[test]
fn remote_empty_or_notice_only_responses_are_not_valid_replacements() {
    for body in [
        "",
        "   \n",
        "# temporarily unavailable\n",
        "剩余流量：0 GB = trojan, notice.example, 443, password=p\n",
        "[Proxy]\n剩余流量：0 GB = trojan, notice.example, 443, password=p\n",
    ] {
        assert!(validate_download(body, "https://subscription.example/sub").is_err(), "{body:?}");
    }
    for body in ["proxies: []\n", "[Proxy]\n"] {
        assert!(validate_download(body, "https://subscription.example/sub").is_ok(), "{body:?}");
    }
    assert!(validate_download("", "local-source.txt").is_ok());
}

#[tokio::test]
async fn independent_sources_import_only_nodes_unless_groups_are_requested() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-import-groups-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("source"), "[Proxy]\nHK = trojan, hk.example, 443, password=p\n[Proxy Group]\nMain = select, HK, DIRECT\n").unwrap();
    for (flag, count) in [("", 1), (", import-groups=false", 1)] {
        let mut cfg =
            Config::parse(&format!("[Subscription]\nA = policy-path=source{flag}\n[Proxy Group]\nProxy = select, use=A\n[Rule]\nFINAL,Proxy\n")).unwrap();
        expand(&mut cfg, &dir, true).await.unwrap();
        assert_eq!(cfg.groups.len(), count);
        assert_eq!(cfg.subscription_nodes[0].kind, "trojan");
        assert_eq!(cfg.subscription_nodes[0].server, "hk.example");
        crate::router::Router::new(&cfg).unwrap();
    }
    // Groups and rules come only from a Sluice template.
    let error = Config::parse("[Subscription]\nA = policy-path=source, import-groups=true\n").unwrap_err();
    assert!(format!("{error:#}").contains("go together"), "{error:#}");
    let mut cfg = Config::parse("[Subscription]\nA = policy-path=source, template=true, import-groups=true, import-rules=true\n").unwrap();
    assert!(expand(&mut cfg, &dir, true).await.unwrap_err().to_string().contains("Sluice template"));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn subscription_exclusions_leave_matching_nodes_out() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-exclude-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    std::fs::write(
        dir.join("source"),
        "HK 01 = trojan, hk.example, 443, password=p\nHK 过期 = trojan, old.example, 443, password=p\nJP 01 = trojan, jp.example, 443, password=p\n",
    )
    .unwrap();
    let mut cfg = Config::parse("[Subscription]\nA = policy-path=source, policy-regex-filter=HK, policy-regex-exclude=\"过期\"\n[Proxy Group]\nProxy = select, use=A\n[Rule]\nFINAL,Proxy\n").unwrap();
    expand(&mut cfg, &dir, true).await.unwrap();
    assert_eq!(cfg.subscription_nodes.iter().map(|n| n.name.as_str()).collect::<Vec<_>>(), ["HK 01"]);
    assert!(Config::parse("[Subscription]\nA = policy-path=source, policy-regex-exclude=\"[\"\n[Rule]\nFINAL,DIRECT\n").is_err());
}

#[test]
fn source_reference_escapes_delimiters_without_losing_unicode() {
    assert_eq!(node_reference("机场 A", "香港/01,=|%@\n"), "@机场%20A/香港%2F01%2C%3D%7C%25%40%0A");
    assert_ne!(node_reference("A/B", "C"), node_reference("A", "B/C"));
}

#[tokio::test]
async fn multiple_sources_flatten_and_keep_selections_after_other_sources_change() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-source-union-{}", std::process::id())));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("a"), "HK = trojan, a.example, 24431, password=p\nJP = trojan, jp.example, 24433, password=p\n").unwrap();
    std::fs::write(dir.join("b"), "HK = trojan, b.example, 24432, password=p\n").unwrap();
    let text = "[Subscription]\nA = policy-path=a\nB = policy-path=b\n[Proxy Group]\nAuto = url-test, use=A|B, node-filter=^HK$, url=http://127.0.0.1/\nManual = select, @B/HK, use=A|B\n[Rule]\nFINAL,Manual\n";
    let mut first = Config::parse(text).unwrap();
    expand(&mut first, &dir, true).await.unwrap();
    assert_eq!(first.groups[0].options, ["@A/HK", "@B/HK"]);
    assert_eq!(first.groups[1].options, ["@B/HK", "@A/HK", "@A/JP"]); // deduplicated
    assert_eq!(first.subscription_nodes.len(), 3);
    assert!(first.proxies.iter().find(|(id, _)| id == "@B/HK").unwrap().1.to_line("").contains("b.example, 24432"));
    let old = crate::router::Router::new(&first).unwrap();
    old.select("Manual", "@B/HK").unwrap();
    std::fs::write(dir.join("a"), "JP = trojan, jp.example, 24433, password=p\n").unwrap();
    let mut next = Config::parse(text).unwrap();
    next.providers.reverse();
    expand(&mut next, &dir, true).await.unwrap();
    assert_eq!(next.groups[0].options, ["@B/HK"]);
    let router = crate::router::Router::new(&next).unwrap();
    router.inherit_state(&old);
    assert_eq!(router.resolve("Manual").unwrap(), "@B/HK");
    assert!(!serde_json::to_string(&next.subscription_nodes).unwrap().contains("password"));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn removed_explicit_nodes_are_skipped_and_empty_groups_reject() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-source-missing-{}", std::process::id())));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("nodes"), "JP = trojan, jp.example, 443, password=p\n").unwrap();
    let text = "[Subscription]\nA = policy-path=nodes\n[Proxy Group]\nOnlyGone = select, @A/HK\nHasFallback = select, @A/HK, DIRECT\nFiltered = select, use=A, node-filter=^HK$\n[Rule]\nFINAL,HasFallback\n";
    let mut cfg = Config::parse(text).unwrap();
    expand(&mut cfg, &dir, true).await.unwrap();
    assert_eq!(cfg.groups[0].options, ["REJECT"]);
    assert_eq!(cfg.groups[1].options, ["DIRECT"]);
    assert_eq!(cfg.groups[2].options, ["REJECT"]);
    crate::router::Router::new(&cfg).unwrap();
    for member in ["use=Unknown", "@Unknown/HK"] {
        let mut cfg = Config::parse(&format!("[Subscription]\nA = policy-path=nodes\n[Proxy Group]\nG = select, {member}\n")).unwrap();
        assert!(expand(&mut cfg, &dir, true).await.unwrap_err().to_string().contains("unknown subscription"));
    }
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn duplicate_names_inside_a_new_source_are_rejected_instead_of_silently_retargeted() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-source-duplicate-{}", std::process::id())));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("nodes"), "HK = trojan, a.example, 443, password=p\nHK = trojan, b.example, 443, password=p\n").unwrap();
    let mut cfg = Config::parse("[Subscription]\nA = policy-path=nodes\n").unwrap();
    assert!(expand(&mut cfg, &dir, true).await.unwrap_err().to_string().contains("duplicate node name"));
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn notices_are_metadata_in_every_subscription_format() {
    let mut ini = String::from("[Proxy]\n");
    let mut yaml = String::from("proxies:\n");
    let mut links = String::new();
    let mut vmess = String::new();
    for (name, server, port) in pseudo_nodes().into_iter().chain([("🇭🇰 Hong Kong丨01", "hk.example.com", 443)]) {
        ini.push_str(&format!("{name} = trojan, {server}, {port}, password=p\n"));
        yaml.push_str(&format!("- {{name: '{name}', type: trojan, server: {server}, port: {port}, password: p}}\n"));
        links.push_str(&format!("trojan://p@{server}:{port}#{name}\n"));
        let json = serde_json::json!({"ps":name, "add":server, "port":port, "id":"test"});
        vmess.push_str(&format!("vmess://{}\n", STANDARD.encode(json.to_string())));
    }
    for body in [ini, yaml, links, vmess] {
        for body in [body.clone(), STANDARD.encode(&body)] {
            let (nodes, skipped, notices) = parse_with_metadata(&body, "https://airport.example/sub");
            assert!(skipped.is_empty(), "{skipped:?}");
            assert_eq!(nodes.iter().map(|n| n.0.as_str()).collect::<Vec<_>>(), ["🇭🇰 Hong Kong丨01"]);
            assert_eq!(notices, NOTICES);
        }
    }
}

#[test]
fn local_subscriptions_keep_loopback_nodes() {
    let mut ini = String::from("[Proxy]\n");
    let mut yaml = String::from("proxies:\n");
    let mut links = String::new();
    let real = ["AnyTLS-A", "AnyTLS-B", "IPv4", "IPv6", "Localhost"];
    for (name, server, port) in pseudo_nodes().into_iter().filter(|(name, _, _)| *name != "Placeholder").chain([
        (real[0], "127.0.0.1", 19460),
        (real[1], "127.0.0.1", 19461),
        (real[2], "127.42.0.2", 19460),
        (real[3], "::1", 19460),
        (real[4], "localhost", 19460),
    ]) {
        ini.push_str(&format!("{name} = anytls, {server}, {port}, password=p\n"));
        yaml.push_str(&format!("- {{name: '{name}', type: anytls, server: '{server}', port: {port}, password: p}}\n"));
        let host = if server.contains(':') { format!("[{server}]") } else { server.into() };
        links.push_str(&format!("anytls://p@{host}:{port}#{name}\n"));
    }
    let expected: Vec<_> = NOTICES.iter().copied().filter(|n| *n != "Placeholder").collect();
    let lines = ini.strip_prefix("[Proxy]\n").unwrap().to_string();
    for body in [yaml, links, ini, lines] {
        for body in [body.clone(), STANDARD.encode(body)] {
            for source in [
                "http://127.0.0.1:16580/yaml",
                "http://127.42.0.2/sub",
                "http://[::1]/sub",
                "http://LOCALHOST./sub",
                "/tmp/nodes",
                "./nodes.yaml",
                "file:///tmp/nodes",
            ] {
                let (nodes, skipped, notices) = parse_with_metadata(&body, source);
                assert!(skipped.is_empty(), "{source}: {skipped:?}");
                assert_eq!(nodes.iter().map(|n| n.0.as_str()).collect::<Vec<_>>(), real, "{source}");
                assert_eq!(notices, expected, "{source}");
            }
            for source in ["", "https://airport.example/sub", "http://localhost.example/sub", "http://192.168.1.1/sub"] {
                let (nodes, skipped, notices) = parse_with_metadata(&body, source);
                assert!(nodes.is_empty() && skipped.is_empty(), "{source}");
                assert_eq!(notices, [expected.clone(), real.to_vec()].concat(), "{source}");
            }
            assert!(parse(&body).0.is_empty());
        }
    }
}

/// A pasted node on this Mac is taken, as a profile's own line is; a notice is told apart from
/// text that holds nothing.
#[test]
fn pasted_loopback_nodes_are_taken_and_notices_named() {
    for (text, line) in [
        ("Local = socks5, 127.0.0.1, 1080\n", "Local = socks5, 127.0.0.1, 1080"),
        ("trojan://p@localhost:8443#Relay\n", "Relay = trojan, localhost, 8443"),
        ("proxies:\n- {name: V6, type: socks5, server: '::1', port: 1080}\n", "V6 = socks5, ::1, 1080"),
    ] {
        let out = manual_nodes(text);
        assert!(out.nodes.len() == 1 && out.nodes[0].starts_with(line), "{:?}", out.nodes);
        assert!(out.skipped.is_empty() && out.notices.is_empty());
        let own = Config::parse(&format!("[Proxy]\n{}\n[Rule]\nFINAL,DIRECT\n", out.nodes[0])).unwrap();
        assert_eq!(own.proxies.len(), 1);
    }
    let out = manual_nodes("剩余流量 10 GB = trojan, 127.0.0.1, 443, password=p\n");
    assert!(out.nodes.is_empty() && out.skipped.is_empty());
    assert_eq!(out.notices, ["剩余流量 10 GB"]);
}

#[tokio::test]
async fn file_subscription_expansion_counts_loopback_nodes() {
    let path = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-loopback-sub-{}", std::process::id())));
    let source = url::Url::from_file_path(&path).unwrap();
    std::fs::write(&path, "proxies:\n- {name: AnyTLS-A, type: anytls, server: 127.0.0.1, port: 19460, password: p}\n").unwrap();
    let mut cfg = Config::parse(&format!("[Subscription]\nLocal = policy-path={source}\n")).unwrap();
    expand(&mut cfg, Path::new("/unused"), true).await.unwrap();
    std::fs::remove_file(path).unwrap();
    assert_eq!(cfg.subscription_nodes.iter().map(|n| n.name.as_str()).collect::<Vec<_>>(), ["AnyTLS-A"]);
    assert_eq!(cfg.subscriptions[0].node_count, 1);
    assert!(cfg.subscriptions[0].notices.is_empty());
}

#[tokio::test]
async fn notices_never_become_selections_or_health_check_options() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-notices-{}", std::process::id())));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("nodes"), "剩余流量：254.46 GB = trojan, node.example.com, 443, password=p\nHK = trojan, hk.example.com, 443, password=p\n")
        .unwrap();
    let mut cfg = Config::parse("[Subscription]\nN = policy-path=nodes\n[Proxy Group]\nS = select, use=N\nT = url-test, use=N\n[Rule]\nFINAL,S\n").unwrap();
    expand(&mut cfg, &dir, true).await.unwrap();
    let router = crate::router::Router::new(&cfg).unwrap();
    for group in router.groups() {
        assert_eq!(group.options.iter().map(|o| o.name.as_str()).collect::<Vec<_>>(), ["@N/HK"]);
        assert_eq!(group.selected, "@N/HK");
    }
    for info in cfg.subscriptions {
        assert_eq!(info.notices, [NOTICES[0]]);
    }
    std::fs::write(dir.join("nodes"), "套餐到期：长期有效 = trojan, node.example.com, 443, password=p\n").unwrap();
    let mut cfg = Config::parse("[Subscription]\nN = policy-path=nodes\n[Proxy Group]\nS = select, use=N\n").unwrap();
    expand(&mut cfg, &dir, true).await.unwrap();
    assert!(cfg.proxies.is_empty());
    assert_eq!(cfg.groups[0].options, ["REJECT"]);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn expansion_log_redacts_subscription_secrets() {
    let message = expansion_summary("Subscription", 30, "https://user:secret@host/api/v1/client/subscribe?token=private-token&format=yaml", "");
    let failure = subscription_failure(
        "Subscription",
        "download https://user:secret@host/api/v1/client/subscribe?token=private-token&format=yaml: TLS handshake timed out",
    );
    assert!(failure.contains("subscription \"Subscription\": download failed:"));
    assert!(failure.contains("TLS handshake timed out"));
    for secret in ["user", "secret", "private-token", "format=yaml"] {
        assert!(!failure.contains(secret), "{failure}");
    }
    assert!(message.starts_with("group Subscription: 30 nodes from https://"));
    assert!(message.contains("/api/v1/client/subscribe?[REDACTED]"));
    for secret in ["user", "secret", "private-token", "format=yaml"] {
        assert!(!message.contains(secret), "{message}");
    }
}

#[tokio::test]
async fn file_url_subscriptions_parse_all_fixture_formats() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-file-sub-{}", std::process::id())));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("节点 # % ?.txt");
    let source = url::Url::from_file_path(&path).unwrap();
    // The local-check fixtures deliberately use placeholder servers; give this
    // format/import test real-looking endpoints without changing those fixtures.
    let links = include_str!("../../tests/fixtures/local-check/links.txt")
        .lines()
        .map(|line| {
            if let Some(body) = line.strip_prefix("vmess://") {
                format!("vmess://{}", STANDARD.encode(b64_str(body).unwrap().replace("127.0.0.1", "node.example.com")))
            } else {
                line.replace("127.0.0.1", "node.example.com")
            }
        })
        .collect::<Vec<_>>()
        .join("\n");
    for (body, count) in [
        (links.to_string(), 8),
        (STANDARD.encode(&links), 8),
        (include_str!("../../tests/fixtures/local-check/clash.yaml").replace("127.0.0.1", "node.example.com"), 2),
        (include_str!("../../tests/fixtures/local-check/surge.conf").replace("127.0.0.1", "node.example.com"), 2),
    ] {
        std::fs::write(&path, &body).unwrap();
        let expected: Vec<String> = parse(&body).0.into_iter().map(|(name, _)| name).collect();
        assert_eq!(expected.len(), count);
        let mut cfg = Config::parse(&format!("[Subscription]\nLocal = policy-path={source}\n")).unwrap();
        expand(&mut cfg, Path::new("/unused"), true).await.unwrap();
        assert_eq!(cfg.subscription_nodes.iter().map(|n| n.name.clone()).collect::<Vec<_>>(), expected);
        assert_eq!(cfg.subscriptions[0].node_count, count);
        assert!(cfg.subscriptions[0].last_error.is_none());
    }
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn ini_managed_profile_extracts_only_proxies() {
    let body = "[General]\nhttp-listen = 8080\n[Proxy]\n# comment\n; comment\n// comment\n\nDIRECT = direct\nREJECT = reject\nBad = future-protocol, h, 443\nHK = trojan, h, 443, password=p\nJP = ss, h, 8388, encrypt-method=aes-128-gcm, password=p\n[Proxy Group]\nAuto = select, HK, JP\n[Rule]\nFINAL,Auto\n";
    for prefix in ["", "#!MANAGED-CONFIG https://example.invalid/sub interval=86400\n"] {
        let text = format!("{prefix}{body}");
        for text in [text.clone(), STANDARD.encode(text)] {
            let (nodes, skipped) = parse(&text);
            assert_eq!(nodes.iter().map(|(n, _)| n.as_str()).collect::<Vec<_>>(), ["HK", "JP"]);
            assert_eq!(skipped.len(), 1);
            assert!(skipped[0].contains("unsupported proxy type"));
        }
    }
    let (nodes, skipped) = parse("#!MANAGED-CONFIG https://example.invalid\n[Rule]\nFINAL,DIRECT\n");
    assert!(nodes.is_empty() && skipped.is_empty());
}

#[tokio::test]
async fn expansion_tracks_each_group_and_failed_subscription() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-sub-expand-{}", std::process::id())));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("nodes.txt"), "[Proxy]\nHK = trojan, h, 443, password=p\nJP = trojan, h, 443, password=p\n[Rule]\nFINAL,DIRECT\n").unwrap();
    let mut cfg = Config::parse(
        "[Subscription]\nAll = policy-path=nodes.txt\nHKOnly = policy-path=nodes.txt, policy-regex-filter=HK\nMissing = policy-path=missing.txt\n",
    )
    .unwrap();
    expand(&mut cfg, &dir, false).await.unwrap();
    assert_eq!(cfg.subscription_nodes.len(), 3); // All has HK/JP; HKOnly exposes HK.
    assert_eq!(cfg.subscriptions.iter().map(|s| (s.group.as_str(), s.node_count)).collect::<Vec<_>>(), [("All", 2), ("HKOnly", 1), ("Missing", 0)]);
    assert_eq!(cfg.subscriptions[0].url, "nodes.txt");
    assert!(cfg.subscriptions[0].last_error.is_none());
    assert!(cfg.subscriptions[2].last_error.as_ref().unwrap().raw.contains("missing.txt"));
    std::fs::remove_dir_all(dir).unwrap();
}

fn assert_link_roundtrip(link: &str, expected: ProxyDef) {
    let (name, actual) = parse_link(link).unwrap_or_else(|e| panic!("{link}: {e:#}"));
    assert_eq!(name.as_deref(), Some("Test node"), "{link}");
    // ProxyDef/Layer lack PartialEq; Debug includes all their fields.
    assert_eq!(format!("{actual:?}"), format!("{expected:?}"), "{link}");
    let line = actual.to_line(name.as_deref().unwrap());
    let (back_name, back) = parse_proxy(&line).unwrap();
    assert_eq!(back_name, "Test node");
    assert_eq!(format!("{back:?}"), format!("{expected:?}"), "{line}");
}

/// A share link parses to exactly what the equivalent profile line does, and back.
fn assert_link_matches_line(link: &str, line: &str) {
    let (_, expected) = parse_proxy(line).unwrap_or_else(|e| panic!("{line}: {e:#}"));
    assert_link_roundtrip(link, expected);
}

const WG_PRIVATE: &str = "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=";
const WG_PUBLIC: &str = "HIgo9xNzJMWLKASShiTqIybxZ0U3wGLiUeJ1PKf8ykw=";

#[test]
fn wireguard_share_links_match_profile_lines() {
    let enc = |k: &str| k.replace('+', "%2B").replace('/', "%2F").replace('=', "%3D");
    let line = format!("Test node = wireguard, wg.example, 51820, private-key={WG_PRIVATE}, public-key={WG_PUBLIC}, local-address=10.7.0.2/32|fd00:7::2/128, mtu=1280, keepalive=15, reserved=1|2|3");
    assert_link_matches_line(
        &format!(
            "wireguard://{}@wg.example:51820?publickey={}&address=10.7.0.2%2F32%2Cfd00%3A7%3A%3A2%2F128&mtu=1280&keepalive=15&reserved=1%2C2%2C3#Test%20node",
            enc(WG_PRIVATE),
            enc(WG_PUBLIC)
        ),
        &line,
    );
    // wg://, bare addresses, base64 reserved, key in the query, unencoded base64 and a full tunnel.
    assert_link_matches_line(&format!("wg://wg.example:51820?private_key={WG_PRIVATE}&peer_public_key={WG_PUBLIC}&ip=10.7.0.2,fd00:7::2&mtu=1280&persistent_keepalive=15&reserved=AQID&allowedips=0.0.0.0/0,::/0&flag=JP#Test%20node"), &line);
    let base = format!("wireguard://{}@wg.example:51820?publickey={}&address=10.7.0.2", enc(WG_PRIVATE), enc(WG_PUBLIC));
    for (extra, why) in [("&allowedips=10.0.0.0/8", "narrow allowedips"), ("&reserved=1,2", "two reserved bytes")] {
        assert!(parse_link(&format!("{base}{extra}")).is_err(), "{why}");
    }
    // A parameter the parser does not read is left off and reported.
    assert_eq!(parse_link_reporting(&format!("{base}&dns=1.1.1.1")).unwrap().2, ["dns"]);
    assert!(parse_link(&format!("wireguard://{}@wg.example:51820?address=10.7.0.2", enc(WG_PRIVATE))).is_err(), "no public key");
    assert!(parse_link(&format!("wireguard://{}@wg.example:51820?publickey={}", enc(WG_PRIVATE), enc(WG_PUBLIC))).is_err(), "no address");
}

#[test]
fn ssh_share_links_match_profile_lines() {
    assert_link_matches_line(
        "ssh://root:p%40ss@ssh.example:2222?hk=SHA256:abc#Test%20node",
        "Test node = ssh, ssh.example, 2222, username=root, password=p@ss, host-key=SHA256:abc",
    );
    // A raw OpenSSH host key becomes its SHA256 pin.
    let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";
    let pin = russh::keys::ssh_key::PublicKey::from_openssh(key).unwrap().fingerprint(russh::keys::ssh_key::HashAlg::Sha256).to_string();
    assert_link_matches_line(
        &format!("ssh://root:pw@ssh.example:22?hk={}#Test%20node", key.replace(' ', "%20")),
        &format!("Test node = ssh, ssh.example, 22, username=root, password=pw, host-key={pin}"),
    );
    assert!(parse_link("ssh://root@ssh.example:22").is_err(), "no password or key");
    assert!(parse_link("ssh://root:pw@ssh.example:22?pk=-----BEGIN").is_err(), "inline private key");
    assert!(parse_link("ssh://root:pw@ssh.example:22?hk=not-a-key").is_err(), "bad host key");
}

#[test]
fn base64_subscriptions_carry_the_new_link_kinds() {
    use base64::engine::general_purpose::STANDARD;
    let enc = |k: &str| k.replace('+', "%2B").replace('/', "%2F").replace('=', "%3D");
    let links = format!("wireguard://{}@wg.example:51820?publickey={}&address=10.7.0.2#WG\nssh://u:p@ssh.example:22#SSH\nsnell://k@snell.example:443?version=4#Snell\nwireguard://broken@h:1#Bad\n",
        enc(WG_PRIVATE), enc(WG_PUBLIC));
    let (nodes, skipped) = parse(&STANDARD.encode(links));
    assert_eq!(nodes.iter().map(|(name, _)| name.as_str()).collect::<Vec<_>>(), ["WG", "SSH", "Snell"]);
    assert_eq!(skipped.len(), 1, "the broken link is reported, not dropped silently: {skipped:?}");
}

#[test]
fn snell_share_links_match_profile_lines() {
    assert_link_matches_line(
        "snell://secret@snell.example:443?version=4&obfs=http&obfs-host=www.bing.com&reuse=true#Test%20node",
        "Test node = snell, snell.example, 443, psk=secret, version=4, obfs=http, obfs-host=www.bing.com, reuse=true",
    );
    assert_link_matches_line(
        "snell://snell.example:443?psk=secret&v=5&udp-port=8443#Test%20node",
        "Test node = snell, snell.example, 443, psk=secret, version=5, udp-port=8443",
    );
    assert!(parse_link("snell://snell.example:443").is_err(), "no psk");
    assert!(parse_link("snell://s@snell.example:443?version=9").is_err(), "bad version");
    assert_eq!(parse_link_reporting("snell://s@snell.example:443?cipher=x").unwrap().2, ["cipher"], "an unknown option is left off and reported");
}

#[test]
fn anytls_share_links_roundtrip() {
    assert_link_roundtrip(
        "anytls://p%40ss%3Aword%25@[::1]:443?sni=tls%2Eexample&insecure=1&alpn=h2%2Chttp%2F1.1&udp=0&tfo=1#Test%20node",
        ProxyDef::AnyTls {
            client_fingerprint: None,
            padding_scheme: None,
            server: "::1".into(),
            port: 443,
            password: "p@ss:word%".into(),
            sni: Some("tls.example".into()),
            skip_cert_verify: true,
            tfo: true,
            alpn: vec!["h2".into(), "http/1.1".into()],
            udp: false,
        },
    );
    assert_link_roundtrip(
        "anytls://secret@h:8443#Test%20node",
        ProxyDef::AnyTls {
            client_fingerprint: None,
            padding_scheme: None,
            server: "h".into(),
            port: 8443,
            password: "secret".into(),
            sni: None,
            skip_cert_verify: false,
            tfo: false,
            alpn: vec![],
            udp: true,
        },
    );
    assert!(parse_link("anytls://h:443").is_err());
    assert!(parse_link("anytls://p@:443").is_err());
    let (_, def) = parse_link("anytls://a+b%2Bc@h:443").unwrap();
    assert!(matches!(def, ProxyDef::AnyTls { password, .. } if password == "a+b+c"));
    let (_, def) = parse_link("trojan://a+b@proxy.example:443").unwrap();
    assert!(matches!(def, ProxyDef::Trojan { password, .. } if password == "a+b"), "a literal + in userinfo is a password byte");
    let out = manual_nodes("proxies:\n  - {name: '#HK', type: trojan, server: h.example, port: 443, password: x}\n");
    assert!(out.nodes[0].starts_with("HK = "), "{:?}", out.nodes);
}

#[test]
fn all_stream_proxy_transports_roundtrip() {
    let mut transports = vec![
        ("".to_string(), "tcp", "", None),
        ("&type=tcp".into(), "tcp", "", None),
        ("&type=ws".into(), "ws", "", Some(Layer::Ws(WsOpts { path: "/".into(), host: None, headers: vec![] }))),
        (
            "&type=ws&path=%2Fsocket&host=cdn.example".into(),
            "ws",
            "/socket",
            Some(Layer::Ws(WsOpts { path: "/socket".into(), host: Some("cdn.example".into()), headers: vec![] })),
        ),
        ("&type=grpc".into(), "grpc", "", Some(Layer::Grpc { service: String::new() })),
        ("&type=grpc&serviceName=tunnel".into(), "grpc", "tunnel", Some(Layer::Grpc { service: "tunnel".into() })),
        ("&type=xhttp".into(), "xhttp", "", Some(Layer::Xhttp(XhttpOpts::default()))),
    ];
    for net in ["xhttp", "splithttp"] {
        for mode in [XhttpMode::Auto, XhttpMode::PacketUp, XhttpMode::StreamUp, XhttpMode::StreamOne] {
            transports.push((
                format!("&type={net}&path=%2Fupload&host=cdn.example&mode={}", mode.as_str()),
                net,
                "/upload",
                Some(Layer::Xhttp(XhttpOpts { path: "/upload".into(), host: Some("cdn.example".into()), mode, ..Default::default() })),
            ));
        }
    }
    for (query, net, path, layer) in transports {
        for tls in [false, true] {
            let security = if tls { "tls" } else { "none" };
            let suffix = format!("?security={security}&sni=tls.example&allowInsecure=1{query}#Test%20node");
            assert_link_roundtrip(
                &format!("vless://test-uuid@proxy.example:443{suffix}"),
                ProxyDef::Vless {
                    server: "proxy.example".into(),
                    port: 443,
                    uuid: "test-uuid".into(),
                    tls,
                    sni: Some("tls.example".into()),
                    skip_cert_verify: true,
                    layer: layer.clone(),
                    reality: None,
                    flow: None,
                },
            );
            assert_link_roundtrip(
                &format!("trojan://p%40ss%3Aword@proxy.example:443{suffix}"),
                ProxyDef::Trojan {
                    server: "proxy.example".into(),
                    port: 443,
                    password: "p@ss:word".into(),
                    sni: Some("tls.example".into()),
                    skip_cert_verify: true,
                    layer: layer.clone(),
                },
            );
            let (host, mode) = match &layer {
                Some(Layer::Ws(w)) => (w.host.as_deref(), "none"),
                Some(Layer::Xhttp(x)) => (x.host.as_deref(), x.mode.as_str()),
                _ => (None, "none"),
            };
            let json = serde_json::json!({
                "ps": "Test node", "add": "proxy.example", "port": 443, "id": "test-uuid", "aid": 0,
                "scy": "aes-128-gcm", "tls": if tls { "tls" } else { "" }, "sni": "tls.example",
                "allowInsecure": "true", "net": net, "path": path, "host": host, "type": mode,
            });
            assert_link_roundtrip(
                &format!("vmess://{}", STANDARD.encode(json.to_string())),
                ProxyDef::Vmess {
                    server: "proxy.example".into(),
                    port: 443,
                    uuid: "test-uuid".into(),
                    method: "aes-128-gcm".into(),
                    tls,
                    sni: Some("tls.example".into()),
                    skip_cert_verify: true,
                    layer: layer.clone(),
                    alter_id: 0,
                },
            );
        }
    }
}

#[test]
fn shadowsocks_encodings_and_ipv6_roundtrip() {
    use base64::engine::general_purpose::{STANDARD_NO_PAD, URL_SAFE_NO_PAD};
    let expected = ProxyDef::Shadowsocks { server: "::1".into(), port: 8388, method: "aes-256-gcm".into(), password: "p@ss:word".into(), plugin: None };
    for creds in [
        STANDARD.encode("aes-256-gcm:p@ss:word"),
        STANDARD_NO_PAD.encode("aes-256-gcm:p@ss:word"),
        URL_SAFE_NO_PAD.encode("aes-256-gcm:p@ss:word"),
        "aes-256-gcm:p%40ss%3Aword".into(),
    ] {
        assert_link_roundtrip(&format!("ss://{creds}@[::1]:8388#Test%20node"), expected.clone());
    }
    let legacy = STANDARD.encode("aes-256-gcm:p@ss:word@[::1]:8388");
    assert_link_roundtrip(&format!("SS://{legacy}#Test%20node"), expected);
}

#[test]
fn hysteria2_aliases_and_options_roundtrip() {
    for scheme in ["hy2", "hysteria2"] {
        for (query, obfs, ports) in [
            ("", None, None),
            ("&obfs=none", None, None),
            ("&obfs=salamander&obfs-password=mask&mport=443%2C5000-5002", Some("mask".into()), Some("443,5000-5002".into())),
        ] {
            assert_link_roundtrip(
                &format!("{scheme}://p%40ss@[::1]:8443/?sni=tls.example&insecure=true{query}#Test%20node"),
                ProxyDef::Hysteria2 {
                    server: "::1".into(),
                    port: 8443,
                    password: "p@ss".into(),
                    sni: Some("tls.example".into()),
                    skip_cert_verify: true,
                    obfs,
                    ports,
                    hop_interval: None,
                    up_mbps: None,
                    down_mbps: None,
                },
            );
        }
    }
}

#[test]
fn vmess_defaults_numeric_fields_and_security_aliases() {
    for cipher in [None, Some("auto"), Some("none"), Some("zero")] {
        for insecure in [serde_json::json!({"allowInsecure": 1}), serde_json::json!({"verify_cert": "false"})] {
            let mut json = serde_json::json!({"ps": "Test node", "add": "h", "port": "80", "id": "u", "host": "cdn.example"});
            if let Some(cipher) = cipher {
                json["scy"] = cipher.into();
            }
            for (key, value) in insecure.as_object().unwrap() {
                json[key] = value.clone();
            }
            assert_link_roundtrip(
                &format!("vmess://{}", STANDARD.encode(json.to_string())),
                ProxyDef::Vmess {
                    server: "h".into(),
                    port: 80,
                    uuid: "u".into(),
                    method: cipher.unwrap_or("auto").into(),
                    tls: false,
                    sni: Some("cdn.example".into()),
                    skip_cert_verify: true,
                    layer: None,
                    alter_id: 0,
                },
            );
        }
    }
}

#[test]
fn xhttp_padding_forms_and_trojan_peer_alias() {
    for (extra, padding) in [
        ("%7B%22xPaddingBytes%22%3A%2210-20%22%7D", (10, 20)),
        ("%7B%22xPaddingBytes%22%3A16%7D", (16, 16)),
        ("%7B%22xPaddingBytes%22%3A%7B%22from%22%3A10%2C%22to%22%3A20%7D%7D", (10, 20)),
    ] {
        assert_link_roundtrip(
            &format!("trojan://p@h:443?peer=tls.example&type=splithttp&extra={extra}#Test%20node"),
            ProxyDef::Trojan {
                server: "h".into(),
                port: 443,
                password: "p".into(),
                sni: Some("tls.example".into()),
                skip_cert_verify: false,
                layer: Some(Layer::Xhttp(XhttpOpts { padding, ..Default::default() })),
            },
        );
    }
}

#[test]
fn subscription_formats_preserve_nodes_and_skip_errors() {
    use base64::engine::general_purpose::URL_SAFE_NO_PAD;
    let text = "# comment\n\ntrojan://pw@h:443\nunsupported://h:1\nSS = ss, h, 8388, encrypt-method=aes-128-gcm, password=p\nvless://u@h:80#\n";
    let expected = parse(text);
    assert_eq!(expected.0.iter().map(|(name, _)| name.as_str()).collect::<Vec<_>>(), ["node 1", "SS", "node 3"]);
    assert_eq!(expected.1, ["unsupported:// not supported"]);
    for encoded in [STANDARD.encode(text), URL_SAFE_NO_PAD.encode(text)] {
        let wrapped = format!(" {}\n{} \n", &encoded[..20], &encoded[20..]);
        let actual = parse(&wrapped);
        assert_eq!(format!("{actual:?}"), format!("{expected:?}"));
    }
    let yaml = "proxies:\n  - {name: YAML, type: trojan, server: h, port: 443, password: p}\n";
    assert_eq!(format!("{:?}", parse(yaml)), format!("{:?}", crate::yaml_nodes::parse(yaml).unwrap()));
    let (nodes, skipped) = parse("proxies: [");
    assert!(nodes.is_empty());
    assert_eq!(skipped.len(), 1);
    assert!(skipped[0].contains("YAML"));
    assert!(parse("").0.is_empty());
}

#[test]
fn malformed_links_are_rejected() {
    for (link, reason) in [
        ("not a link", "not a link"),
        ("unsupported-protocol://h:1", "not supported"),
        ("ss://not-base64", "bad ss link"),
        ("ss://method@h:1", "bad ss credentials"),
        ("ss://aes-128-gcm:p@h:1?plugin=kcptun", "ss plugin \"kcptun\" not supported"),
        ("vless://h:443", "vless link without uuid"),
        ("trojan://h:443", "trojan link without password"),
        ("hy2://h:443", "hysteria2 link without password"),
        ("trojan://p@h", "missing port"),
        ("trojan://p@[::1:443", "bad host"),
        ("trojan://p@h:65536", "bad port"),
        ("vless://u@h:443?type=kcp", "transport"),
        ("trojan://p@h:443?type=xhttp&mode=unknown", "unknown xhttp mode"),
        ("vless://u@h:443?flow=unsupported", "VLESS flow"),
        ("vless://u@h:443?security=reality", "REALITY link without pbk"),
        ("hy2://p@h:443?obfs=salamander", "salamander without obfs-password"),
        ("hy2://p@h:443?obfs=unknown", "hysteria2 obfs"),
        ("hy2://p@h:443?mport=5-3", "bad port range"),
        ("vmess://!", "bad vmess base64"),
    ] {
        let err = parse_link(link).unwrap_err();
        assert!(format!("{err:#}").contains(reason), "{link}: {err:#}");
    }
    for (json, reason) in [
        (r#"{"add":"h","port":443,"aid":1}"#, "vmess link without id"),
        (r#"{"port":443,"id":"u"}"#, "without address"),
        (r#"{"add":"h","id":"u"}"#, "without port"),
        (r#"{"add":"h","port":443}"#, "without id"),
        (r#"{"add":"h","port":443,"id":"u","net":"kcp"}"#, "transport"),
    ] {
        let err = parse_link(&format!("vmess://{}", STANDARD.encode(json))).unwrap_err();
        assert!(format!("{err:#}").contains(reason), "{json}: {err:#}");
    }
}

#[test]
fn base64_alphabets_padding_whitespace_and_invalid_data() {
    use base64::engine::general_purpose::{STANDARD_NO_PAD, URL_SAFE, URL_SAFE_NO_PAD};
    // These bytes exercise both alphabet-specific characters (+/ and -_).
    let bytes = [0xfb, 0xff];
    for encoded in [STANDARD.encode(bytes), STANDARD_NO_PAD.encode(bytes), URL_SAFE.encode(bytes), URL_SAFE_NO_PAD.encode(bytes)] {
        let wrapped = format!(" \t{}\n{}\r\n", &encoded[..1], &encoded[1..]);
        assert_eq!(b64(&wrapped), Some(bytes.to_vec()));
        assert_eq!(b64_str(&wrapped), None, "decoded bytes are not UTF-8");
    }
    assert_eq!(b64_str(&STANDARD.encode("節點")), Some("節點".into()));
    for invalid in ["!", "a", "a=b", "%%%%"] {
        assert_eq!(b64(invalid), None, "{invalid}");
    }
    for text in ["", " \n\t", "not base64!"] {
        let (nodes, skipped) = parse(text);
        assert!(nodes.is_empty() && skipped.is_empty(), "{text:?}");
    }
}

#[test]
fn link_components_decode_ipv6_credentials_names_and_queries() {
    let link = split_link("p%40ss%3Aword@[2001:db8::1]:65535/?SNI=old&SnI=tls.example&path=%2Fa%3Fb%3Dc&ignored#Test%20node").unwrap();
    assert_eq!(link.user.as_deref(), Some("p@ss:word"));
    assert_eq!((link.host.as_str(), link.port), ("2001:db8::1", 65535));
    assert_eq!(link.name.as_deref(), Some("Test node"));
    assert_eq!(link.query.map.len(), 2);
    assert_eq!(link.query.map["sni"], "tls.example");
    assert_eq!(link.query.map["path"], "/a?b=c");
    for suffix in ["", "#"] {
        let link = split_link(&format!("h:1{suffix}")).unwrap();
        assert!(link.user.is_none() && link.name.is_none() && link.query.map.is_empty());
    }
}

#[test]
fn security_flags_and_empty_optional_values() {
    for (flag, expected) in [("1", true), ("true", true), ("0", false), ("false", false), ("", false)] {
        let (_, def) = parse_link(&format!("VLESS://u@h:443?security=tls&allowInsecure={flag}&sni=&flow=&type=ws&host=")).unwrap();
        assert!(
            matches!(def, ProxyDef::Vless {
            tls: true, skip_cert_verify, sni: None, flow: None,
            layer: Some(Layer::Ws(WsOpts { host: None, .. })), ..
        } if skip_cert_verify == expected),
            "{flag}"
        );
        let (_, def) = parse_link(&format!("TROJAN://p@h:443?allowInsecure={flag}")).unwrap();
        assert!(matches!(def, ProxyDef::Trojan { skip_cert_verify, sni: None, layer: None, .. } if skip_cert_verify == expected));
        let (_, def) = parse_link(&format!("HY2://p@h:443?insecure={flag}&sni=&mport=&obfs=")).unwrap();
        assert!(matches!(def, ProxyDef::Hysteria2 {
            skip_cert_verify, sni: None, obfs: None, ports: None, hop_interval: None, ..
        } if skip_cert_verify == expected));
    }
}

#[test]
fn malformed_vmess_fields_and_json_are_rejected() {
    for json in [
        "not JSON",
        "null",
        "[]",
        "{}",
        r#"{"add":"h","port":-1,"id":"u"}"#,
        r#"{"add":"h","port":65536,"id":"u"}"#,
        r#"{"add":"h","port":"bad","id":"u"}"#,
        r#"{"add":"","port":443,"id":"u"}"#,
        r#"{"add":"h","port":443,"id":""}"#,
        r#"{"add":"h","port":443,"id":"u","net":"xhttp","type":"bad"}"#,
    ] {
        assert!(parse_link(&format!("vmess://{}", STANDARD.encode(json))).is_err(), "{json}");
    }
}

#[test]
fn reality_requires_valid_key_short_id_and_sni() {
    let key = "9I6Pn-IkB7bhN8WjQWdKJhwFS7VS9qGcApt5SmR43G4";
    for (query, reason) in [
        ("pbk=YQ&sni=www.example.com".into(), "must be 32 bytes"),
        (format!("pbk={key}"), "needs sni"),
        (format!("pbk={key}&sni=www.example.com&sid=a"), "even length"),
        (format!("pbk={key}&sni=www.example.com&sid=001122334455667788"), "even length"),
        (format!("pbk={key}&sni=www.example.com&sid=zz"), "bad REALITY short id"),
    ] {
        let err = parse_link(&format!("vless://u@h:443?security=reality&{query}")).unwrap_err();
        assert!(format!("{err:#}").contains(reason), "{query}: {err:#}");
    }
    assert_link_roundtrip(
        &format!("vless://u@h:443?security=reality&pbk={key}&sni=www.example.com#Test%20node"),
        ProxyDef::Vless {
            server: "h".into(),
            port: 443,
            uuid: "u".into(),
            tls: false,
            sni: Some("www.example.com".into()),
            skip_cert_verify: false,
            layer: None,
            flow: None,
            reality: Some(crate::config::RealityDef { public_key: key.into(), short_id: String::new() }),
        },
    );
}

#[test]
fn xhttp_padding_defaults_and_invalid_scalar_ranges() {
    for extra in ["not-json", "{}", r#"{"xPaddingBytes":null}"#] {
        let (_, def) = parse_link(&format!("trojan://p@h:443?type=xhttp&extra={extra}")).unwrap();
        assert!(matches!(def, ProxyDef::Trojan { layer: Some(Layer::Xhttp(x)), .. } if x == XhttpOpts::default()));
    }
    for extra in [r#"{"xPaddingBytes":"20-10"}"#, r#"{"xPaddingBytes":-1}"#, r#"{"xPaddingBytes":4294967296}"#] {
        assert!(parse_link(&format!("vless://u@h:443?type=xhttp&extra={extra}")).is_err(), "{extra}");
    }
}

/// Every link parameter the parser does not read is reported, by name only; an empty or
/// `none` value says nothing and is not. The node is used either way.
#[test]
fn link_parameters_that_are_not_read_are_reported() {
    let (_, def, ignored) = parse_link_reporting(
        "vless://11111111-1111-1111-1111-111111111111@h:443?security=tls&sni=a.example&fp=chrome&spx=%2F&headerType=none&encryption=none&type=tcp#N",
    )
    .unwrap();
    assert!(matches!(def, ProxyDef::Vless { tls: true, .. }));
    assert_eq!(ignored, ["fp", "spx"]);
    let json = serde_json::json!({"v": "2", "ps": "N", "add": "h", "port": "443", "id": "11111111-1111-1111-1111-111111111111",
        "aid": "auto", "net": "tcp", "type": "none", "tls": "", "fp": "chrome", "alpn": "h2"});
    let (_, _, ignored) = parse_link_reporting(&format!("vmess://{}", STANDARD.encode(json.to_string()))).unwrap();
    assert_eq!(ignored, ["aid", "alpn", "fp"], "a non-numeric alterId is left at 0 and reported");
    let (_, _, ignored) = parse_link_reporting("trojan://p@h:443?sni=a.example&allowInsecure=0&ed=2048#N").unwrap();
    assert_eq!(ignored, ["ed"]);
    let (_, _, ignored) = crate::config::parse_subscription_proxy("N = trojan, h, 443, password=p, sni=a.example, future-option=1").unwrap();
    assert_eq!(ignored, ["future-option"], "a [Proxy] line's unknown parameter is left off and reported");
}

#[test]
fn invalid_nodes_do_not_hide_neighbors_or_consume_generated_names() {
    let text = "trojan://p@first:443\nss://!\nvless://h:443\nvmess://!\nhy2://p@h:443?mport=0\nBad = trojan, h, 443\ntrojan://p@last:443";
    let (nodes, skipped) = parse(text);
    assert_eq!(nodes.iter().map(|(name, _)| name.as_str()).collect::<Vec<_>>(), ["node 1", "node 2"]);
    assert_eq!(skipped.len(), 5);
    assert!(matches!(&nodes[0].1, ProxyDef::Trojan { server, .. } if server == "first"));
    assert!(matches!(&nodes[1].1, ProxyDef::Trojan { server, .. } if server == "last"));
}

#[test]
fn legacy_shadowsocks_base64_can_contain_slashes() {
    let encoded = STANDARD.encode("aes-128-gcm:pa?@h:8388");
    assert!(encoded.contains('/'));
    assert_link_roundtrip(
        &format!("ss://{encoded}#Test%20node"),
        ProxyDef::Shadowsocks { server: "h".into(), port: 8388, method: "aes-128-gcm".into(), password: "pa?".into(), plugin: None },
    );
}

#[test]
fn xhttp_object_padding_rejects_reversed_and_overflowing_ranges() {
    for extra in [r#"{"xPaddingBytes":{"from":20,"to":10}}"#, r#"{"xPaddingBytes":{"from":4294967296,"to":4294967297}}"#] {
        assert!(parse_link(&format!("vless://u@h:443?type=xhttp&extra={extra}")).is_err(), "invalid padding accepted: {extra}");
    }
}

#[test]
fn to_line_roundtrips() {
    let text = format!(
        "ss://{}@1.2.3.4:8388#A\nvmess://{}\ntrojan://pw@t.example:443?sni=t.example&type=ws&path=%2Fws&host=cdn.example#T\n\
             ss://{ss}@1.2.3.4:8388/?plugin=obfs-local%3Bobfs%3Dtls%3Bobfs-host%3Dbing.com#O\n\
             ss://{ss}@1.2.3.4:443?plugin=v2ray-plugin%3Btls%3Bhost%3Dv.example%3Bpath%3D%2Fws#P\n\
             vless://b831381d-6324-4d53-ad4f-8cda48b30811@u.example:80?type=httpupgrade&path=%2Fup&host=h.example#U\n",
        STANDARD.encode("aes-256-gcm:pw"),
        STANDARD.encode(r#"{"ps":"V","add":"v.example","port":443,"id":"b831381d-6324-4d53-ad4f-8cda48b30811","aid":64,"net":"ws","path":"/r","tls":"tls"}"#),
        ss = STANDARD.encode("aes-256-gcm:pw"),
    );
    let (nodes, skipped) = parse(&text);
    assert!(skipped.is_empty(), "{skipped:?}");
    assert_eq!(nodes.len(), 6);
    assert!(matches!(&nodes[1].1, ProxyDef::Vmess { alter_id: 64, .. }));
    assert!(matches!(&nodes[3].1, ProxyDef::Shadowsocks { plugin: Some(crate::proxy::obfs::SsPlugin::Obfs { tls: true, .. }), .. }));
    assert!(matches!(&nodes[4].1, ProxyDef::Shadowsocks { plugin: Some(crate::proxy::obfs::SsPlugin::V2ray { tls: true, .. }), .. }));
    assert!(matches!(&nodes[5].1, ProxyDef::Vless { layer: Some(Layer::HttpUpgrade(w)), .. } if w.path == "/up"));
    // TCP with HTTP camouflage, as v2rayN writes it in vmess and vless links.
    let vmess = format!("vmess://{}", base64::engine::general_purpose::STANDARD.encode(r#"{"v":"2","ps":"H","add":"proxy.test","port":"80","id":"11111111-1111-1111-1111-111111111111","aid":"0","net":"tcp","type":"http","host":"cdn.test","path":"/video"}"#));
    let (_, def) = parse_link(&vmess).unwrap();
    assert!(
        matches!(def.underlying(), ProxyDef::Vmess { layer: Some(Layer::HttpHeader(o)), .. } if o.path == "/video" && o.host.as_deref() == Some("cdn.test"))
    );
    let (_, def) = parse_link("vless://11111111-1111-1111-1111-111111111111@proxy.test:80?type=tcp&headerType=http&host=cdn.test&path=%2Fv#V").unwrap();
    assert!(matches!(def.underlying(), ProxyDef::Vless { layer: Some(Layer::HttpHeader(o)), .. } if o.path == "/v"));
    for (name, def) in nodes {
        let line = def.to_line(&name);
        let (back_name, back) = parse_proxy(&line).unwrap();
        assert_eq!((back_name, format!("{back:?}")), (name, format!("{def:?}")), "{line}");
    }
}

#[test]
fn hy2_port_hopping() {
    for (link, spec) in [
        ("hy2://pw@h.example:20000-50000/?sni=h.example#A", "20000-50000"),
        ("hysteria2://pw@[2001:db8::1]:443,8443,20000-30000?obfs=salamander&obfs-password=o#B", "443,8443,20000-30000"),
        ("hy2://pw@h.example:443/?mport=1000-2000#C", "1000-2000"),
    ] {
        let (nodes, skipped) = parse(link);
        assert!(skipped.is_empty(), "{skipped:?}");
        let def = &nodes[0].1;
        assert!(matches!(def, ProxyDef::Hysteria2 { ports: Some(p), .. } if p == spec), "{def:?}");
        let back = parse_proxy(&def.to_line("X")).unwrap().1;
        assert_eq!(format!("{back:?}"), format!("{def:?}"));
    }
    assert!(matches!(&parse("hy2://pw@h.example:8443#D").0[0].1, ProxyDef::Hysteria2 { ports: None, .. }));
    assert!(!parse("hy2://pw@h.example:5-3#E").1.is_empty());
    let (_, def) = parse_proxy("H = hysteria2, h.example, 443, password=x, port-hopping=\"443;5000-6000\", port-hopping-interval=10").unwrap();
    assert!(matches!(def, ProxyDef::Hysteria2 { ports: Some(p), hop_interval: Some(10), .. } if p == "443,5000-6000"));
}

#[test]
fn links() {
    let ss = format!("ss://{}@1.2.3.4:8388#HK%201", STANDARD.encode("aes-256-gcm:pw"));
    let legacy = format!("ss://{}#Legacy", STANDARD.encode("chacha20-ietf-poly1305:p@ss@5.6.7.8:443"));
    let vmess_json = r#"{"v":"2","ps":"JP","add":"jp.example","port":"443","id":"b831381d-6324-4d53-ad4f-8cda48b30811","aid":"0","net":"ws","path":"/ray","host":"cdn.example","tls":"tls"}"#;
    let vmess = format!("vmess://{}", STANDARD.encode(vmess_json));
    let text = format!(
        "{ss}\n{legacy}\n{vmess}\n\
             vless://b831381d-6324-4d53-ad4f-8cda48b30811@v.example:443?security=tls&sni=v.example&type=ws&path=%2Fws#US\n\
             trojan://secret@t.example:443?sni=t.example&allowInsecure=1#TJ\n\
             hy2://hpw@h.example:8443/?sni=h.example&insecure=1#HY\n\
             vless://b831381d-6324-4d53-ad4f-8cda48b30811@r.example:443?security=reality&pbk=x#Reality\n\
             SG = ss, sg.example, 8388, encrypt-method=aes-128-gcm, password=x\n"
    );
    let (nodes, skipped) = parse(&STANDARD.encode(&text));
    let names: Vec<&str> = nodes.iter().map(|(n, _)| n.as_str()).collect();
    assert_eq!(names, ["HK 1", "Legacy", "JP", "US", "TJ", "HY", "SG"]);
    assert_eq!(skipped, ["bad REALITY public key"]);
    let good = "vless://b831381d-6324-4d53-ad4f-8cda48b30811@r.example:443?security=reality&pbk=3iNj5NZvYtWSt7Wf18PGYraEqvZ_tiA6Z3hD92XCOnE&sid=0123abcd&sni=www.microsoft.com#R";
    let (reality_nodes, reality_skipped) = parse(good);
    assert!(reality_skipped.is_empty(), "{reality_skipped:?}");
    match &reality_nodes[0].1 {
        ProxyDef::Vless { reality: Some(r), sni: Some(sni), tls: false, .. } => {
            assert_eq!((r.short_id.as_str(), sni.as_str()), ("0123abcd", "www.microsoft.com"));
            let line = reality_nodes[0].1.to_line("R");
            let back = crate::config::parse_proxy(&line).unwrap().1;
            assert_eq!(format!("{back:?}"), format!("{:?}", reality_nodes[0].1), "{line}");
        }
        other => panic!("{other:?}"),
    }
    for flow in ["xtls-rprx-vision", "xtls-rprx-vision-udp443"] {
        let (n, skipped) = parse(&format!("{}&flow={flow}", good.replace("#R", "")));
        assert!(skipped.is_empty(), "{skipped:?}");
        assert!(matches!(&n[0].1, ProxyDef::Vless { flow: Some(f), .. } if f == flow));
        let back = crate::config::parse_proxy(&n[0].1.to_line("V")).unwrap().1;
        assert_eq!(format!("{back:?}"), format!("{:?}", n[0].1));
    }
    let (_, splice) = parse(&format!("{}&flow=xtls-rprx-splice", good.replace("#R", "")));
    assert_eq!(splice, ["VLESS flow \"xtls-rprx-splice\" not supported"]);
    let (_, bad_skipped) = parse("vless://b831381d-6324-4d53-ad4f-8cda48b30811@r.example:443?security=reality&pbk=x&sni=a.com#Bad");
    assert_eq!(bad_skipped, ["bad REALITY public key"]);
    assert!(matches!(&nodes[1].1, ProxyDef::Shadowsocks { password, port: 443, .. } if password == "p@ss"));
    match &nodes[2].1 {
        ProxyDef::Vmess { tls: true, layer: Some(Layer::Ws(ws)), sni: Some(sni), .. } => {
            assert_eq!((ws.path.as_str(), ws.host.as_deref(), sni.as_str()), ("/ray", Some("cdn.example"), "cdn.example"))
        }
        other => panic!("{other:?}"),
    }
    assert!(matches!(&nodes[3].1, ProxyDef::Vless { tls: true, layer: Some(Layer::Ws(w)), .. } if w.path == "/ws"));
    assert!(matches!(&nodes[4].1, ProxyDef::Trojan { skip_cert_verify: true, .. }));
    assert!(matches!(&nodes[5].1, ProxyDef::Hysteria2 { port: 8443, skip_cert_verify: true, .. }));
}

#[test]
fn xhttp_link() {
    let link = "vless://b831381d-6324-4d53-ad4f-8cda48b30811@x.example:443?security=tls&sni=x.example&type=xhttp&path=%2Fxh&host=cdn.example&mode=stream-up&extra=%7B%22xPaddingBytes%22%3A%2210-20%22%7D#XH";
    let (nodes, skipped) = parse(link);
    assert!(skipped.is_empty(), "{skipped:?}");
    match &nodes[0].1 {
        ProxyDef::Vless { layer: Some(Layer::Xhttp(x)), .. } => {
            assert_eq!((x.path.as_str(), x.host.as_deref(), x.mode, x.padding), ("/xh", Some("cdn.example"), XhttpMode::StreamUp, (10, 20)))
        }
        other => panic!("{other:?}"),
    }
}
