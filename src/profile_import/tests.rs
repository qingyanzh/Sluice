use super::*;

const BASE: &str = "[General]\napi-listen = 127.0.0.1:6170\nenhanced-mode = false\n[Rule]\nFINAL,DIRECT\n";

#[tokio::test]
async fn cancelling_management_of_a_smart_profile_leaves_its_rules_on_every_node() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-detach-smart-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    std::fs::write(dir.join("a.yaml"), "proxies:\n  - {name: 香港 01, type: trojan, server: a.example, port: 443, password: x}\n  - {name: 美国 01, type: trojan, server: b.example, port: 443, password: x}\n").unwrap();
    std::fs::write(dir.join(crate::subscription::NODE_LIBRARY_FILE), "[Subscription]\nA = policy-path=a.yaml\n").unwrap();
    let smart = smart_profile(BASE, "smart-cn", &[]).unwrap();
    let sources = [(SMART_TEMPLATE_NAME.to_string(), crate::ruleset::builtin_template("sluice:template/smart-cn").unwrap().to_string())].into_iter().collect();
    let detached = detach_reserving(&smart, &sources, &HashSet::new()).unwrap().text;
    assert!(!detached.contains("template=true") && !detached.contains("SUBSCRIPTION-RULES"), "{detached}");
    let mut cfg = Config::parse(&detached).unwrap();
    crate::subscription::merge_node_library(&mut cfg, &dir).unwrap();
    crate::subscription::expand(&mut cfg, &dir, true).await.unwrap();
    let members = |name: &str| cfg.groups.iter().find(|g| g.name == name).map(|g| g.options.clone()).unwrap_or_default();
    assert_eq!(members("香港"), ["@A/香港%2001"]);
    assert_eq!(members("美国"), ["@A/美国%2001"]);
    crate::router::Router::new(&cfg).unwrap();
}

async fn smart(dir: &std::path::Path, variant: &str, subscriptions: &[(&str, &[&str])]) -> (Config, crate::router::Router) {
    smart_with_regions(dir, variant, subscriptions, &[]).await
}

/// `regions`: (subscription index, node index, confirmed exit region).
async fn smart_with_regions(
    dir: &std::path::Path,
    variant: &str,
    subscriptions: &[(&str, &[&str])],
    regions: &[(usize, usize, &str)],
) -> (Config, crate::router::Router) {
    let mut subs = Vec::new();
    for (index, (name, nodes)) in subscriptions.iter().enumerate() {
        let file = dir.join(format!("{name}.yaml"));
        let list: String = nodes
            .iter()
            .enumerate()
            .map(|(i, n)| format!("  - {{name: \"{n}\", type: trojan, server: n{i}.s{index}.example, port: 443, password: x}}\n"))
            .collect();
        std::fs::write(&file, if list.is_empty() { "proxies: []\n".to_string() } else { format!("proxies:\n{list}") }).unwrap();
        subs.push((name.to_string(), url::Url::from_file_path(&file).unwrap().to_string()));
    }
    let text = smart_profile(BASE, variant, &subs).unwrap();
    let mut cfg = Config::parse(&text).unwrap();
    cfg.node_regions = regions.iter().map(|(sub, node, region)| (format!("trojan|n{node}.s{sub}.example|443"), region.to_string())).collect();
    crate::subscription::expand(&mut cfg, dir, true).await.unwrap();
    let router = crate::router::Router::new(&cfg).unwrap();
    (cfg, router)
}

fn group_names(cfg: &Config) -> Vec<String> {
    let prefix = group_reference(SMART_TEMPLATE_NAME, "");
    cfg.groups.iter().filter_map(|g| g.name.strip_prefix(&prefix).map(unescape)).collect()
}

fn members(cfg: &Config, name: &str) -> Vec<String> {
    let reference = group_reference(SMART_TEMPLATE_NAME, name);
    cfg.groups
        .iter()
        .find(|g| g.name == reference)
        .unwrap()
        .options
        .iter()
        .map(|o| {
            o.strip_prefix('@').and_then(|r| r.split_once('/')).map_or_else(|| o.clone(), |(_, rest)| unescape(rest.strip_prefix("group/").unwrap_or(rest)))
        })
        .collect()
}

#[tokio::test]
async fn service_templates_offer_only_region_eligible_nodes_and_reject_unsafe_selections() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-service-regions-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    for variant in ["smart-cn", "smart-global"] {
        let (cfg, router) = smart(&dir, variant, &[("A", &["香港 01", "中国 回国", "美国 01", "日本 2x"])]).await;
        for service in ["AI", "TikTok"] {
            let automatic = format!("{service} 自动");
            assert_eq!(members(&cfg, &automatic), ["美国 01"]);
            assert_eq!(members(&cfg, service), [automatic.as_str(), "美国 01"]);
            let group = group_reference(SMART_TEMPLATE_NAME, service);
            assert!(router.select(&group, &group_reference(SMART_TEMPLATE_NAME, "默认出口")).is_err());
            assert!(router.select(&group, &group_reference(SMART_TEMPLATE_NAME, "全部节点")).is_err());
            assert!(router.select(&group, "@A/香港%2001").is_err());
            router.restore_selections(&[(group.clone(), "@A/香港%2001".to_string())].into());
            assert_ne!(router.resolve(&group).unwrap(), "@A/香港%2001");
            assert!(router.select(&group, "@A/美国%2001").is_ok());
        }
        assert!(members(&cfg, "流媒体").contains(&"香港".to_string()));
    }
}

#[tokio::test]
async fn service_region_exclusions_prefer_confirmed_exits_over_names() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-service-proof-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    for variant in ["smart-cn", "smart-global"] {
        let (cfg, _) = smart_with_regions(
            &dir,
            variant,
            &[("A", &["香港 01", "美国 01", "中国 回国", "日本 2x", "New Zealand"])],
            &[(0, 0, "US"), (0, 1, "HK"), (0, 2, "JP"), (0, 3, "US")],
        )
        .await;
        for service in ["AI", "TikTok"] {
            assert_eq!(members(&cfg, &format!("{service} 自动")), ["香港 01", "中国 回国", "New Zealand"]);
            let def = cfg.groups.iter().find(|g| g.name == group_reference(SMART_TEMPLATE_NAME, service)).unwrap();
            let line = group_line(def, &str::to_owned);
            let reparsed = crate::config::parse_group(&line).unwrap();
            assert_eq!(reparsed.node_exclude_regions, ["CN", "HK"]);
            assert_eq!(reparsed.node_exclude_region_filter, def.node_exclude_region_filter);
        }
    }
}

#[tokio::test]
async fn service_templates_with_no_eligible_nodes_do_not_fall_back_to_default_exit() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-service-empty-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    for variant in ["smart-cn", "smart-global"] {
        for nodes in [&["香港 01", "中国 回国"][..], &[][..]] {
            let (cfg, router) = smart(&dir, variant, &[("A", nodes)]).await;
            for service in ["AI", "TikTok"] {
                let group = group_reference(SMART_TEMPLATE_NAME, service);
                assert_eq!(members(&cfg, service), ["REJECT"]);
                assert!(router.select(&group, "DIRECT").is_err());
                assert!(router.select(&group, &group_reference(SMART_TEMPLATE_NAME, "默认出口")).is_err());
                assert_eq!(router.resolve(&group).unwrap(), "REJECT");
            }
        }
    }
}

#[tokio::test]
async fn detached_service_templates_keep_region_filters_on_dynamic_sources() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-service-detach-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    for variant in ["smart-cn", "smart-global"] {
        let (original, _) = smart_with_regions(&dir, variant, &[("A", &["香港 01", "美国 01", "日本 01"])], &[(0, 0, "US"), (0, 1, "HK")]).await;
        let sources = [(SMART_TEMPLATE_NAME.to_string(), crate::ruleset::builtin_template(&format!("sluice:template/{variant}")).unwrap().to_string())].into();
        let subs = [("A".to_string(), url::Url::from_file_path(dir.join("A.yaml")).unwrap().to_string())];
        let detached = detach_reserving(&smart_profile(BASE, variant, &subs).unwrap(), &sources, &HashSet::new()).unwrap();
        let mut cfg = Config::parse(&detached.text).unwrap();
        cfg.node_regions = original.node_regions;
        crate::subscription::expand(&mut cfg, &dir, true).await.unwrap();
        let router = crate::router::Router::new(&cfg).unwrap();
        for service in ["AI", "TikTok"] {
            let def = cfg.groups.iter().find(|g| g.name == service).unwrap();
            assert_eq!(def.node_exclude_regions, ["CN", "HK"]);
            assert!(def.options.contains(&"@A/香港%2001".to_string()));
            assert!(!def.options.contains(&"@A/美国%2001".to_string()));
            assert!(router.select(service, "@A/美国%2001").is_err());
        }
    }
}

#[tokio::test]
async fn smart_profiles_show_only_regions_that_have_nodes_and_leave_out_high_rates() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-smart-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    let (cfg, router) = smart(
        &dir,
        "smart-cn",
        &[
            ("机场A", &["🇭🇰 香港 01", "HK-02 x2", "香港 家宽 0.5x", "🇯🇵 日本 东京 01", "US-SJC 01", "Frankfurt 01"]),
            ("机场B", &["🇸🇬 新加坡 01", "美国 高倍率 10x"]),
        ],
    )
    .await;
    let groups = group_names(&cfg);
    assert!(!groups.contains(&"台湾".to_string()) && !groups.contains(&"韩国".to_string()), "{groups:?}");
    assert_eq!(members(&cfg, "香港"), ["🇭🇰 香港 01", "香港 家宽 0.5x"]);
    assert_eq!(members(&cfg, "美国"), ["US-SJC 01"]);
    assert_eq!(members(&cfg, "其他地区"), ["Frankfurt 01"]);
    assert_eq!(members(&cfg, "全部节点").len(), 8);
    assert!(!members(&cfg, "自动选择").iter().any(|n| n.contains("x2") || n.contains("10x")));
    assert_eq!(members(&cfg, "默认出口"), ["自动选择", "香港", "日本", "新加坡", "美国", "其他地区", "全部节点", "DIRECT"]);
    // AI never defaults to Hong Kong: its first choice keeps one non-HK, normal-rate exit per site.
    assert_eq!(members(&cfg, "AI")[0], "AI 自动");
    assert_eq!(members(&cfg, "AI 自动"), ["🇯🇵 日本 东京 01", "US-SJC 01", "Frankfurt 01", "🇸🇬 新加坡 01"]);
    // GeoSite data is not loaded in tests; the rules themselves are checked.
    let rules: Vec<String> = cfg.rules.iter().map(|r| format!("{},{}", r.matcher, r.policy)).collect();
    assert!(rules.contains(&"GEOSITE,cn,DIRECT".to_string()) && rules.contains(&"GEOIP,CN,DIRECT".to_string()));
    assert!(rules.contains(&format!("GEOSITE,openai,{}", group_reference(SMART_TEMPLATE_NAME, "AI"))));
    router.resolve(&group_reference(SMART_TEMPLATE_NAME, "AI")).unwrap();
    assert_eq!(cfg.rules.last().unwrap().policy, group_reference(SMART_TEMPLATE_NAME, "默认出口"));
}

/// Every rule of both templates converts (none dropped as unsupported), the loaded template
/// reports its version and source, and a choice saved for a group the template folded into
/// another (Telegram → 社交) carries over.
#[tokio::test]
async fn both_templates_load_every_rule_report_their_version_and_carry_renamed_choices() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-smart-all-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    for variant in ["smart-cn", "smart-global"] {
        let (cfg, router) = smart(&dir, variant, &[("机场", &["🇭🇰 香港 01", "🇺🇸 美国 01", "🇯🇵 日本 01"])]).await;
        let text = crate::ruleset::builtin_template(&format!("sluice:template/{variant}")).unwrap();
        let written = text.lines().skip_while(|l| *l != "rules:").filter(|l| l.starts_with("  - ")).count();
        let info = cfg.subscriptions.iter().find(|s| s.group == SMART_TEMPLATE_NAME).unwrap();
        assert_eq!(info.rules, Some(written), "{variant}: every template rule converts");
        assert_eq!(
            info.template,
            Some(crate::subscription::TemplateStatus {
                version: crate::ruleset::template_version(text),
                from: "builtin".into(),
                renamed_overrides: Vec::new()
            })
        );
        let social = group_reference(SMART_TEMPLATE_NAME, "社交");
        let hong_kong = group_reference(SMART_TEMPLATE_NAME, "香港");
        router.restore_selections(&[(group_reference(SMART_TEMPLATE_NAME, "Telegram"), hong_kong.clone())].into());
        let selected = |name: &str| router.groups().into_iter().find(|g| g.name == name).unwrap().selected;
        assert_eq!(selected(&social), hong_kong, "{variant}");
        // A choice of 社交 itself wins over the folded group's.
        router.restore_selections(
            &[(group_reference(SMART_TEMPLATE_NAME, "Telegram"), hong_kong.clone()), (social.clone(), group_reference(SMART_TEMPLATE_NAME, "默认出口"))].into(),
        );
        assert_eq!(selected(&social), group_reference(SMART_TEMPLATE_NAME, "默认出口"));
    }
}

/// A local version of a group the template renamed (Telegram → 社交) overrides nothing any
/// more; the template reports it so the app can rename it. A local 社交 of its own, or a
/// local Telegram while the template still has Telegram, is not reported.
#[tokio::test]
async fn a_local_override_of_a_renamed_template_group_is_reported() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-smart-override-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    let file = dir.join("机场.yaml");
    std::fs::write(&file, "proxies:\n  - {name: \"🇭🇰 香港 01\", type: trojan, server: a.example, port: 443, password: x}\n").unwrap();
    let subs = vec![("机场".to_string(), url::Url::from_file_path(&file).unwrap().to_string())];
    let base = smart_profile(BASE, "smart-global", &subs).unwrap();
    let telegram = group_reference(SMART_TEMPLATE_NAME, "Telegram");
    let social = group_reference(SMART_TEMPLATE_NAME, "社交");
    let with_groups = |groups: &[&str]| {
        let lines: String = groups.iter().map(|g| format!("{g} = select, DIRECT\n")).collect();
        if base.contains("[Proxy Group]\n") {
            base.replacen("[Proxy Group]\n", &format!("[Proxy Group]\n{lines}"), 1)
        } else {
            format!("{base}\n[Proxy Group]\n{lines}")
        }
    };
    let load = |text: String| {
        let dir = dir.to_path_buf();
        async move {
            let mut cfg = Config::parse(&text).unwrap();
            crate::subscription::expand(&mut cfg, &dir, true).await.unwrap();
            cfg.subscriptions.iter().find(|s| s.group == SMART_TEMPLATE_NAME).unwrap().template.clone().unwrap().renamed_overrides
        }
    };
    assert_eq!(load(with_groups(&[&telegram])).await, [crate::subscription::RenamedOverride { from: telegram.clone(), to: social.clone() }]);
    assert!(load(with_groups(&[&telegram, &social])).await.is_empty(), "社交 already has a local version");
    assert!(load(base.clone()).await.is_empty());
}

#[tokio::test]
async fn confirmed_exit_regions_place_nodes_whatever_their_names_say() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-smart-regions-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    // "香港 01" actually exits in Japan; "Node X" in Germany; "HK-02 x2" really is in Hong Kong.
    let (cfg, _) =
        smart_with_regions(&dir, "smart-cn", &[("机场", &["香港 01", "Node X", "HK-02 x2", "香港 03"])], &[(0, 0, "JP"), (0, 1, "DE"), (0, 2, "HK")]).await;
    assert_eq!(members(&cfg, "日本"), ["香港 01"]);
    assert_eq!(members(&cfg, "香港"), ["香港 03"], "a high-rate node stays out even when its exit is confirmed");
    assert_eq!(members(&cfg, "其他地区"), ["Node X"]);
    assert!(members(&cfg, "默认出口").contains(&"日本".to_string()));
}

#[tokio::test]
async fn smart_profiles_list_the_subscription_entries_they_cannot_use() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-smart-skip-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    let yaml = dir.join("机场.yaml");
    std::fs::write(
        &yaml,
        concat!(
        "proxies:\n",
        "  - {name: 🇭🇰 香港 01, type: trojan, server: a.example, port: 443, password: x}\n",
        "  - {name: 🇭🇰 香港 Sudoku, type: sudoku, server: b.example, port: 443, key: secret-auth}\n",
        "  - {name: 🇯🇵 日本 smux, type: ss, server: c.example, port: 443, cipher: aes-128-gcm, password: secret-pw, smux: {enabled: true, protocol: yamux}}\n",
        "  - {name: 🇺🇸 美国 mieru, type: mieru, server: d.example, port: 2999, transport: UDP, username: u, password: secret-pw}\n",
        "  - {name: 🇸🇬 新加坡 坏, type: vless, server: e.example, port: 443, uuid: not-a-uuid-and-longer-than-thirty-bytes}\n",
        "  - {name: 🇯🇵 排除, type: juicity, server: f.example, port: 443, uuid: x, password: x}\n",
    ),
    )
    .unwrap();
    let links = dir.join("links.txt");
    std::fs::write(&links, "trojan://x@g.example:443#%E6%97%A5%E6%9C%AC%2002\nsudoku://h.example:443?key=secret#%E9%A6%99%E6%B8%AF%20Ju\nss://bad#坏链接\n")
        .unwrap();
    let subs = vec![
        ("机场".to_string(), url::Url::from_file_path(&yaml).unwrap().to_string()),
        ("链接".to_string(), url::Url::from_file_path(&links).unwrap().to_string()),
    ];
    let text = smart_profile(BASE, "smart-cn", &subs)
        .unwrap()
        .replace(&format!("机场 = policy-path=\"{}\"", subs[0].1), &format!("机场 = policy-path=\"{}\", policy-regex-exclude=\"排除\"", subs[0].1));
    let mut cfg = Config::parse(&text).unwrap();
    crate::subscription::expand(&mut cfg, &dir, true).await.unwrap();
    let info = |name: &str| cfg.subscriptions.iter().find(|s| s.group == name).unwrap().clone();
    let airport = info("机场");
    assert_eq!(airport.node_count, 1);
    let mut entries: Vec<_> = airport.skipped.iter().map(|n| (n.name.as_str(), n.key.as_str(), n.kept)).collect();
    entries.sort();
    assert_eq!(
        entries,
        [
            ("🇭🇰 香港 Sudoku", "node-type:sudoku", false),
            ("🇯🇵 日本 smux", "node-option:smux.protocol", false),
            ("🇸🇬 新加坡 坏", "node:invalid", false),
            ("🇺🇸 美国 mieru", "node-option:transport", false)
        ],
        "a filtered-out entry is not listed"
    );
    let links = info("链接");
    assert_eq!(links.node_count, 1);
    let entries: Vec<_> = links.skipped.iter().map(|n| (n.name.as_str(), n.key.as_str())).collect();
    assert_eq!(entries, [("香港 Ju", "node-type:sudoku"), ("坏链接", "node:invalid")]);
    // The API shows names and reasons locally; report keys never carry values.
    let json = serde_json::to_string(&airport).unwrap();
    assert!(json.contains("\"skipped\":[{\"name\":\"🇭🇰 香港 Sudoku\""), "{json}");
    assert!(cfg.subscriptions.iter().flat_map(|s| &s.skipped).all(|n| !n.key.contains("secret") && !n.key.contains("example")));
}

#[tokio::test]
async fn smart_profiles_hold_up_with_one_node_unknown_names_and_many_nodes() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-smart-edge-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    let (cfg, _) = smart(&dir, "smart-cn", &[("单个", &["节点 1"])]).await;
    assert_eq!(group_names(&cfg).iter().filter(|g| ["香港", "日本", "美国"].contains(&g.as_str())).count(), 0);
    assert_eq!(members(&cfg, "其他地区"), ["节点 1"]);
    assert_eq!(members(&cfg, "AI"), ["AI 自动", "节点 1"]);
    let note = |cfg: &Config, name: &str| cfg.groups.iter().find(|g| g.name == group_reference(SMART_TEMPLATE_NAME, name)).unwrap().note;
    assert_eq!(note(&cfg, "AI"), None, "an unknown region still leaves AI a region to pick");
    // Without eligible nodes the service rejects; general groups still offer HK.
    let (cfg, router) = smart(&dir, "smart-cn", &[("香港机场", &["🇭🇰 香港 01", "HK 02", "香港 03 x2"])]).await;
    assert_eq!(members(&cfg, "AI"), ["REJECT"]);
    assert_eq!(note(&cfg, "AI"), None);
    assert!(cfg.groups.iter().filter(|g| !g.name.ends_with("/AI")).all(|g| g.note.is_none()));
    let ai = router.groups().into_iter().find(|g| g.name == group_reference(SMART_TEMPLATE_NAME, "AI")).unwrap();
    assert_eq!(ai.note, None);
    let many: Vec<String> = (0..1000).map(|i| format!("{} {i:03}", ["香港", "日本", "美国", "Node"][i % 4])).collect();
    let many: Vec<&str> = many.iter().map(String::as_str).collect();
    let (cfg, router) = smart(&dir, "smart-global", &[("大机场", &many)]).await;
    assert_eq!(members(&cfg, "全部节点").len(), 1000);
    assert_eq!(members(&cfg, "香港").len(), 250);
    // Abroad, mainland sites go to 回国 (direct by default, or a mainland node), never DIRECT outright.
    let mainland: Vec<_> =
        cfg.rules.iter().filter(|r| ["GEOIP,CN", "GEOSITE,cn"].contains(&r.matcher.to_string().as_str())).map(|r| r.policy.clone()).collect();
    assert_eq!(mainland, [group_reference(SMART_TEMPLATE_NAME, "回国"), group_reference(SMART_TEMPLATE_NAME, "回国")]);
    assert_eq!(members(&cfg, "回国"), ["DIRECT"], "no mainland nodes: the 中国 group is left out");
    router.resolve(&group_reference(SMART_TEMPLATE_NAME, "默认出口")).unwrap();
    assert!(smart_profile(BASE, "smart-moon", &[("A".into(), "https://a.example".into())]).is_err());
    assert!(smart_profile(BASE, "smart-cn", &[]).is_ok(), "nodes can all come from the node library");
}

/// A custom profile started from Sluice's rules before any node exists: its `AI 自动`
/// smart group has no nodes yet and holds the REJECT placeholder like the other groups,
/// which must still load (a written `smart, REJECT` stays an error, see router tests).
#[tokio::test]
async fn rules_copied_from_a_template_load_before_any_node_exists() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-smart-empty-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    for variant in ["smart-cn", "smart-global"] {
        let sources = [(SMART_TEMPLATE_NAME.to_string(), crate::ruleset::builtin_template(&format!("sluice:template/{variant}")).unwrap().to_string())]
            .into_iter()
            .collect();
        let detached = detach_reserving(&smart_profile(BASE, variant, &[]).unwrap(), &sources, &HashSet::new()).unwrap();
        let mut cfg = Config::parse(&detached.text).unwrap();
        crate::subscription::expand(&mut cfg, &dir, true).await.unwrap();
        let smart = cfg.groups.iter().find(|g| g.name == "AI 自动").unwrap();
        assert!(smart.empty && smart.options == ["REJECT"], "{variant}: {:?}", smart.options);
        crate::router::Router::new(&cfg).unwrap();
    }
}

#[test]
fn references_are_renamed_only_where_they_stand_alone() {
    assert_eq!(
        replace_reference("A = select, @S/group/X, @S/group/XY\nOR,((DOMAIN,a)),@S/group/X", "@S/group/X", "X"),
        "A = select, X, @S/group/XY\nOR,((DOMAIN,a)),X"
    );
}

#[test]
fn template_rules_expand_sub_rules_inline_providers_and_mrs_sets() {
    let source = r#"proxies:
  - {name: HK, type: trojan, server: hk.example, port: 443, password: fixture}
proxy-groups:
  - {name: Main, type: select, proxies: [HK, DIRECT]}
rule-providers:
  ads: {type: inline, behavior: domain, payload: ['+.ads.example', 'exact.example', '*.one.example']}
  lan: {type: inline, behavior: ipcidr, payload: ['10.0.0.0/8', '192.168.0.0/16']}
  apps: {type: inline, behavior: classical, payload: ['PROCESS-NAME,curl', 'DOMAIN-KEYWORD,tracker']}
  cn: {type: http, behavior: domain, format: mrs, url: 'https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/cn.mrs'}
  jp: {type: http, behavior: ipcidr, format: mrs, url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geoip/jp.mrs'}
  own: {type: http, behavior: domain, format: mrs, url: 'https://rules.example/own.mrs'}
sub-rules:
  web:
    - DOMAIN-SUFFIX,google.com,Main
    - MATCH,DIRECT
rules:
  - RULE-SET,ads,REJECT
  - RULE-SET,lan,DIRECT,no-resolve
  - RULE-SET,apps,Main
  - RULE-SET,cn,DIRECT
  - RULE-SET,jp,Main,no-resolve
  - RULE-SET,own,Main
  - SUB-RULE,(NETWORK,tcp),web
  - MATCH,Main
"#;
    let yaml = crate::yaml_nodes::load(source).unwrap();
    let mut issues = Vec::new();
    let rules: Vec<String> = convert_rules_with_ids(source, Some(&yaml), "https://example.test/profile", &|p| Some(p.to_string()), &mut issues)
        .unwrap()
        .into_iter()
        .map(|(_, line)| line)
        .collect();
    assert_eq!(
        rules,
        [
            "DOMAIN-SUFFIX,ads.example,REJECT",
            "DOMAIN,exact.example,REJECT",
            r"DOMAIN-REGEX,^[^.]+\.one\.example$,REJECT",
            "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
            "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
            "PROCESS-NAME,curl,Main",
            "DOMAIN-KEYWORD,tracker,Main",
            "MRS-SET,https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/cn.mrs,DIRECT",
            "MRS-SET,https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geoip/jp.mrs,Main,no-resolve",
            "MRS-SET,https://rules.example/own.mrs,Main",
            "AND,((NETWORK,tcp),(DOMAIN-SUFFIX,google.com)),Main",
            "AND,((NETWORK,tcp)),DIRECT",
            "FINAL,Main",
        ]
    );
    assert!(issues.is_empty(), "{issues:?}");
    for line in &rules {
        crate::rule::Rule::parse(line).unwrap_or_else(|e| panic!("{line}: {e:#}"));
    }
}
