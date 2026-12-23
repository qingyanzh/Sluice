use super::*;

#[test]
fn confirmed_regions_normalize_codes_and_ignore_invalid_evidence() {
    let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-region-input-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&root).unwrap();
    let profile = root.join("profile.conf");
    std::fs::write(root.join("profile.conf.node-regions.json"), r#"{"valid":" hk ","bad":"Hong Kong","empty":"","other":"US"}"#).unwrap();
    let mut cfg = Config::parse("").unwrap();
    load_node_regions(&mut cfg, profile.to_str().unwrap());
    assert_eq!(cfg.node_regions.len(), 2);
    assert_eq!(cfg.node_regions["valid"], "HK");
    assert_eq!(cfg.node_regions["other"], "US");
}

#[test]
fn gateway_mode_needs_a_restart_like_the_other_startup_settings() {
    let plain = Config::parse("[General]\nallow-lan = true\n").unwrap();
    let gateway = Config::parse("[General]\nallow-lan = true\ngateway-mode = true\n").unwrap();
    assert!(Fixed::of(&plain.general) != Fixed::of(&gateway.general), "forwarding and the LAN DNS listener start with enhanced mode");
    assert!(Fixed::of(&plain.general) == Fixed::of(&Config::parse("[General]\nallow-lan = true\n").unwrap().general));
}

#[tokio::test]
async fn reload_retires_the_old_routers_audit_without_closing_its_connections() {
    let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-retired-audit-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&root).unwrap();
    let text = "[Proxy]\nNode = trojan, 203.0.113.1, 443, password=fixture\n\
            [Egress Guard]\nretired = domains=retired-audit.invalid, policy=Node, expect-ip=198.51.100.1\n\
            [Rule]\nFINAL,DIRECT\n";
    let path = write(&root, "test.conf", text);
    let cfg = Config::parse(text).unwrap();
    let mut router = Router::new(&cfg).unwrap();
    router.set_guard_probe(Arc::new(|node, _| Box::pin(async move { Ok(if node == "DIRECT" { "192.0.2.1" } else { "198.51.100.1" }.parse().unwrap()) })));
    let core = Reloader::start(router, &cfg, &path);
    let old = core.handle.current(); // A long-lived relay can retain this owner.
    let open = |guard: Option<&str>| {
        crate::live::register(crate::live::ConnMeta {
            network: "tcp",
            target: "retired-audit.invalid:443".into(),
            outbound: if guard.is_some() { "Node" } else { "DIRECT" }.into(),
            guard: guard.map(Into::into),
            ..Default::default()
        })
    };
    let before = open(None);
    let direct = |_: &str| false;
    assert_eq!(
        old.guard().audit(std::slice::from_ref(&before), &direct, Instant::now()).len(),
        1,
        "the old guard would close an unguarded connection to this domain"
    );
    crate::live::unregister(before.id);
    // No connection marked with the removed guard is registered: tests run in parallel
    // and share the live list, and another test's Router would audit (and close) it.
    let next = Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
    let replacement = Router::new(&next).unwrap();
    core.install(next, replacement, &path, "remove guard", false).unwrap();
    assert!(!Arc::ptr_eq(&old, &core.handle.current()));
    let after = open(None);
    let monitor = old.guard().status_json(&|_| Vec::new());
    // Cross the real audit/sweep tick while the retired Router remains strongly owned.
    tokio::time::sleep(Duration::from_millis(4250)).await;
    assert!(!after.is_closed(), "the retired audit must not enforce a removed guard on new connections");
    assert_eq!(old.guard().status_json(&|_| Vec::new()), monitor, "retired maintenance does not audit or sweep again");
    assert_eq!(old.decide(&crate::util::Target::new("unrelated.invalid", 443)).await.unwrap().outbound, "DIRECT");
    crate::live::unregister(after.id);
}

#[tokio::test]
async fn switching_to_cached_profile_does_not_wait_for_expired_resource_downloads() {
    let (_root, path, cache, listener) = expired_subscription_fixture().await;
    let initial = write(&_root, "initial.conf", "[Rule]\nFINAL,DIRECT\n");
    let (cfg, router) = build(read_config(&initial).unwrap(), &initial, true).await.unwrap();
    let core = Reloader::start(router, &cfg, &initial);
    tokio::time::timeout(Duration::from_millis(300), core.switch_profile(&path)).await.unwrap().unwrap();
    assert_eq!(core.path(), path);
    assert_eq!(core.subscriptions.read()[0].node_count, 1);
    assert!(tokio::time::timeout(Duration::from_millis(60), listener.accept()).await.is_err());
    std::fs::remove_file(cache).unwrap();
}

#[tokio::test]
async fn failed_source_without_cache_keeps_live_router_and_explicit_empty_can_replace_it() {
    let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-failed-reload-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&root).unwrap();
    let path = root.join("test.conf").to_string_lossy().into_owned();
    let source = root.join("nodes.txt");
    std::fs::write(&source, "HK = trojan, old.example, 443, password=fixture\n").unwrap();
    std::fs::write(&path, "[Subscription]\nAirport = policy-path=nodes.txt\n[Proxy Group]\nP = select, use=Airport\n[Rule]\nFINAL,P\n").unwrap();
    let (cfg, router) = build(read_config(&path).unwrap(), &path, true).await.unwrap();
    let core = Reloader::start(router, &cfg, &path);
    let before = core.handle.current();
    std::fs::remove_file(&source).unwrap();
    assert!(core.reload("test failure").await.unwrap_err().to_string().contains("keeping the current config"));
    assert!(Arc::ptr_eq(&before, &core.handle.current()));
    assert_eq!(core.subscriptions.read()[0].node_count, 1);
    assert!(core.refresh_startup_cache(None).await.is_err());
    assert!(Arc::ptr_eq(&before, &core.handle.current()));
    std::fs::write(&source, "proxies: []\n").unwrap();
    core.reload("explicit empty").await.unwrap();
    assert!(!Arc::ptr_eq(&before, &core.handle.current()));
    assert_eq!(core.subscriptions.read()[0].node_count, 0);
    assert!(core.subscriptions.read()[0].last_error.is_none());
}

/// A source that never yielded a node (a dead link) has nothing to lose: it must not hold
/// back every other source's update and status (one dead subscription made every
/// “更新全部订阅” keep the old config and the old statuses).
#[tokio::test]
async fn a_dead_source_without_nodes_does_not_block_other_updates() {
    let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-dead-source-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&root).unwrap();
    let path = root.join("test.conf").to_string_lossy().into_owned();
    let source = root.join("nodes.txt");
    std::fs::write(&source, "HK = trojan, old.example, 443, password=fixture\n").unwrap();
    std::fs::write(
        &path,
        "[Subscription]\nAirport = policy-path=nodes.txt\nDead = policy-path=missing.txt\n[Proxy Group]\nP = select, use=Airport\n[Rule]\nFINAL,P\n",
    )
    .unwrap();
    let (cfg, router) = build(read_config(&path).unwrap(), &path, false).await.unwrap();
    let core = Reloader::start(router, &cfg, &path);
    assert_eq!(core.subscriptions.read().iter().find(|s| s.group == "Dead").unwrap().node_count, 0);
    std::fs::write(&source, "HK = trojan, old.example, 443, password=fixture\nJP = trojan, jp.example, 443, password=fixture\n").unwrap();
    core.reload("update").await.unwrap();
    let list = core.subscriptions.read().clone();
    assert_eq!(list.iter().find(|s| s.group == "Airport").unwrap().node_count, 2);
    assert!(list.iter().find(|s| s.group == "Dead").unwrap().last_error.is_some());
}

#[tokio::test]
async fn expired_cache_serves_traffic_before_background_subscription_and_rule_refresh() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-startup-refresh-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&root).unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let sub = format!("{origin}/sub");
    let rules = format!("{origin}/rules");
    let sub_cache = ruleset::cache_path(&sub, None);
    let rules_cache = ruleset::cache_path(&rules, None);
    std::fs::create_dir_all(sub_cache.parent().unwrap()).unwrap();
    std::fs::write(&sub_cache, "Old = trojan, old.example, 443, password=fixture\n").unwrap();
    std::fs::write(&rules_cache, "cached.example\n").unwrap();
    for path in [&sub_cache, &rules_cache] {
        std::fs::File::open(path).unwrap().set_modified(SystemTime::UNIX_EPOCH).unwrap();
    }
    let path = write(
        &root,
        "start.conf",
        &format!(
            "[Subscription]\nAir = policy-path={sub}\n[Proxy Group]\nMain = select, DIRECT, REJECT, use=Air\n[Rule]\nDOMAIN-SET,{rules},REJECT\nFINAL,DIRECT\n"
        ),
    );
    let (request_tx, mut request_rx) = tokio::sync::oneshot::channel();
    let (release_tx, release_rx) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            request.push(socket.read_u8().await.unwrap());
        }
        assert!(request.starts_with(b"GET /sub "));
        request_tx.send(()).unwrap();
        release_rx.await.unwrap();
        let body = "Old = trojan, old.example, 443, password=fixture\nNew = trojan, new.example, 443, password=fixture\n";
        socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
        let (mut socket, _) = listener.accept().await.unwrap();
        request.clear();
        while !request.ends_with(b"\r\n\r\n") {
            request.push(socket.read_u8().await.unwrap());
        }
        assert!(request.starts_with(b"GET /rules "));
        let body = "updated.example\n";
        socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
    });
    let (cfg, router, refresh) =
        tokio::time::timeout(Duration::from_millis(500), build_for_startup(read_config(&path).unwrap(), &path)).await.unwrap().unwrap();
    assert!(refresh);
    assert_eq!(cfg.subscriptions[0].node_count, 1);
    assert!(cfg.subscriptions[0].last_error.is_none());
    let core = Reloader::start(router, &cfg, &path);
    core.select("Main", "REJECT").await.unwrap();
    core.spawn_startup_refresh();
    assert!(tokio::time::timeout(Duration::from_millis(80), &mut request_rx).await.is_err(), "Refresh must wait for readiness");
    core.mark_ready();
    tokio::time::timeout(Duration::from_secs(2), request_rx).await.unwrap().unwrap();
    assert!(core.ready());
    assert_eq!(core.subscriptions.read()[0].node_count, 1, "An in-flight refresh must leave cached nodes available");
    tokio::time::timeout(Duration::from_millis(200), core.select("Main", "DIRECT")).await.unwrap().unwrap();
    tokio::time::timeout(Duration::from_millis(200), core.select("Main", "REJECT")).await.unwrap().unwrap();
    let target = crate::util::Target::new("cached.example", 443);
    assert_eq!(core.handle.current().decide(&target).await.unwrap().policy, "REJECT");
    // The control API must stay responsive while a download is deliberately stalled.
    let api_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let api_address = api_listener.local_addr().unwrap();
    let api = tokio::spawn(crate::api::serve_listener(api_listener, core.clone()));
    let mut client = tokio::net::TcpStream::connect(api_address).await.unwrap();
    client.write_all(b"GET /v1/status HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n").await.unwrap();
    let mut response = String::new();
    tokio::time::timeout(Duration::from_millis(500), client.read_to_string(&mut response)).await.unwrap().unwrap();
    assert!(response.contains("\"ready\":true"), "{response}");
    release_tx.send(()).unwrap();
    server.await.unwrap();
    tokio::time::timeout(Duration::from_secs(2), async {
        while core.subscriptions.read()[0].node_count != 2 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(core.handle.current().resolve("Main").unwrap(), "REJECT", "Refresh must preserve the user's selection");
    assert_eq!(core.handle.current().decide(&crate::util::Target::new("updated.example", 443)).await.unwrap().policy, "REJECT");
    assert_eq!(core.handle.current().decide(&target).await.unwrap().policy, "DIRECT");
    api.abort();
    for path in [&sub_cache, &rules_cache] {
        let _ = std::fs::remove_file(path);
        let _ = std::fs::remove_file(path.with_extension("meta.json"));
    }
    std::fs::remove_dir_all(root).unwrap();
}

fn write(dir: &Path, name: &str, text: &str) -> String {
    let p = dir.join(name);
    std::fs::write(&p, text).unwrap();
    std::fs::canonicalize(p).unwrap().to_string_lossy().into_owned()
}

async fn expired_subscription_fixture() -> (crate::util::TestPath, String, std::path::PathBuf, tokio::net::TcpListener) {
    let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-refresh-failure-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&root).unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/sub", listener.local_addr().unwrap());
    let cache = ruleset::cache_path(&source, None);
    std::fs::create_dir_all(cache.parent().unwrap()).unwrap();
    std::fs::write(&cache, "Old = trojan, old.example, 443, password=fixture\n").unwrap();
    std::fs::File::open(&cache).unwrap().set_modified(SystemTime::UNIX_EPOCH).unwrap();
    let path =
        write(&root, "start.conf", &format!("[Subscription]\nAir=policy-path={source}\n[Proxy Group]\nMain=select,DIRECT,use=Air\n[Rule]\nFINAL,DIRECT\n"));
    (root, path, cache, listener)
}

/// 更新此订阅 downloads the named subscription and only it: the other one, cached and
/// fresh, is not fetched; an unknown or empty name is refused.
#[tokio::test]
async fn a_named_update_downloads_only_that_subscription() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-named-update-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&root).unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let (a, b) = (format!("http://{address}/a"), format!("http://{address}/b"));
    for (source, node) in [(&a, "OldA"), (&b, "OldB")] {
        let cache = ruleset::cache_path(source, None);
        std::fs::create_dir_all(cache.parent().unwrap()).unwrap();
        std::fs::write(&cache, format!("{node} = trojan, {node}.example, 443, password=fixture\n")).unwrap();
    }
    let counts = Arc::new([AtomicUsize::new(0), AtomicUsize::new(0)]);
    let seen = counts.clone();
    let server = tokio::spawn(async move {
        loop {
            let Ok((mut socket, _)) = listener.accept().await else { return };
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") {
                request.push(socket.read_u8().await.unwrap());
            }
            let path = String::from_utf8_lossy(&request).split_whitespace().nth(1).unwrap_or("").to_string();
            seen[usize::from(path == "/b")].fetch_add(1, Ordering::SeqCst);
            let body = if path == "/b" { "NewB = trojan, b.example, 443, password=fixture\n" } else { "NewA = trojan, a.example, 443, password=fixture\n" };
            socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
        }
    });
    let path = write(
        &root,
        "two.conf",
        &format!("[Subscription]\nA=policy-path={a}\nB=policy-path={b}\n[Proxy Group]\nMain=select,DIRECT,use=A,use=B\n[Rule]\nFINAL,DIRECT\n"),
    );
    let (cfg, _) = tokio::time::timeout(Duration::from_secs(5), subscription::with_refresh_of("A", build(read_config(&path).unwrap(), &path, true)))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(counts[0].load(Ordering::SeqCst), 1, "the named subscription is downloaded");
    assert_eq!(counts[1].load(Ordering::SeqCst), 0, "the other, fresh in its cache, is not");
    let nodes = |name: &str| cfg.subscriptions.iter().find(|s| s.group == name).unwrap().nodes.clone();
    assert_eq!(nodes("A"), ["NewA"]);
    assert_eq!(nodes("B"), ["OldB"]);
    let config = read_config(&path).unwrap();
    assert!(subscription::require_named(&config, "A").is_ok());
    for name in ["", "Nope"] {
        let error = subscription::require_named(&config, name).unwrap_err();
        assert!(crate::connection_failure::chain_text(&error).starts_with("unknown subscription"), "{error:#}");
    }
    server.abort();
}

#[tokio::test]
async fn manual_refresh_policy_cannot_be_consumed_by_a_concurrent_cached_build() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (root, path, cache, listener) = expired_subscription_fixture().await;
    std::fs::File::open(&cache).unwrap().set_modified(SystemTime::now()).unwrap();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            request.push(socket.read_u8().await.unwrap());
        }
        let body = "New = trojan, new.example, 443, password=fixture\n";
        socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
    });
    subscription::with_refresh(true, async {
        let background_path = path.clone();
        let (cached, _) = tokio::time::timeout(
            Duration::from_secs(2),
            tokio::spawn(async move { build(read_config(&background_path).unwrap(), &background_path, true).await.unwrap() }),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(cached.subscriptions[0].nodes, ["Old"]);
        let (updated, _) = tokio::time::timeout(Duration::from_secs(2), build(read_config(&path).unwrap(), &path, true)).await.unwrap().unwrap();
        assert_eq!(updated.subscriptions[0].nodes, ["New"]);
    })
    .await;
    server.await.unwrap();
    let _ = std::fs::remove_file(cache.with_extension("meta.json"));
    std::fs::remove_file(cache).unwrap();
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn failed_background_update_keeps_cached_nodes_and_exposes_the_failure() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (root, path, cache, listener) = expired_subscription_fixture().await;
    let original = std::fs::read(&cache).unwrap();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            request.push(socket.read_u8().await.unwrap());
        }
        socket.write_all(b"HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\n\r\n").await.unwrap();
    });
    let (cfg, router, refresh) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
    assert!(refresh);
    let core = Reloader::start(router, &cfg, &path);
    core.mark_ready();
    core.refresh_startup_cache(None).await.unwrap();
    server.await.unwrap();
    let sources = core.subscriptions.read();
    assert_eq!(sources[0].node_count, 1);
    assert!(sources[0].last_error.as_ref().unwrap().raw.contains("503"));
    assert!(core.ready());
    assert_eq!(std::fs::read(&cache).unwrap(), original);
    std::fs::remove_file(cache).unwrap();
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn background_refresh_retries_stale_fallback_and_recovers_without_waiting_for_daily_update() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (root, path, cache, listener) = expired_subscription_fixture().await;
    let server = tokio::spawn(async move {
        for success in [false, true] {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") {
                request.push(socket.read_u8().await.unwrap());
            }
            if success {
                let body = "New = trojan, new.example, 443, password=fixture\n";
                socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
            } else {
                socket.write_all(b"HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\n\r\n").await.unwrap();
            }
        }
    });
    let (cfg, router, _) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
    let core = Reloader::start(router, &cfg, &path);
    core.mark_ready();
    core.spawn_startup_refresh_with_delays(&[Duration::from_millis(30)]);
    tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            let sources = core.subscriptions.read().clone();
            if sources[0].last_error.is_none() && sources[0].nodes == ["New"] {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    server.await.unwrap();
    assert!(core.ready());
    assert!(std::fs::read_to_string(&cache).unwrap().starts_with("New ="));
    let _ = std::fs::remove_file(cache.with_extension("meta.json"));
    std::fs::remove_file(cache).unwrap();
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn profile_switch_cancels_pending_startup_retry() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (root, path, cache, listener) = expired_subscription_fixture().await;
    let (cfg, router, _) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
    let core = Reloader::start(router, &cfg, &path);
    core.mark_ready();
    core.spawn_startup_refresh_with_delays(&[Duration::from_millis(200)]);
    let (mut socket, _) =
        tokio::time::timeout(Duration::from_secs(2), listener.accept()).await.expect("startup refresh did not reach the isolated listener").unwrap();
    let mut request = Vec::new();
    while !request.ends_with(b"\r\n\r\n") {
        request.push(socket.read_u8().await.unwrap());
    }
    socket.write_all(b"HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\n\r\n").await.unwrap();
    tokio::time::timeout(Duration::from_secs(2), async {
        while core.subscriptions.read()[0].last_error.is_none() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    let next = write(&root, "next.conf", "[Rule]\nFINAL,REJECT\n");
    core.switch_profile(&next).await.unwrap();
    assert!(tokio::time::timeout(Duration::from_millis(400), listener.accept()).await.is_err());
    assert_eq!(core.path(), next);
    std::fs::remove_file(cache).unwrap();
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn profile_switch_before_readiness_cancels_the_original_startup_refresh() {
    let (root, path, cache, listener) = expired_subscription_fixture().await;
    let (cfg, router, _) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
    let core = Reloader::start(router, &cfg, &path);
    core.spawn_startup_refresh_with_delays(&[Duration::from_millis(20)]);
    let next = write(&root, "next.conf", "[Rule]\nFINAL,REJECT\n");
    core.switch_profile(&next).await.unwrap();
    let installed = core.handle.current();
    core.mark_ready();
    assert!(tokio::time::timeout(Duration::from_millis(150), listener.accept()).await.is_err());
    assert!(Arc::ptr_eq(&installed, &core.handle.current()), "Old startup work must not rebuild the newly selected profile");
    std::fs::remove_file(cache).unwrap();
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn rule_only_refresh_retries_stale_fallback_and_stops_at_limit() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-rule-retry-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&root).unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/rules", listener.local_addr().unwrap());
    let cache = ruleset::cache_path(&source, None);
    std::fs::create_dir_all(cache.parent().unwrap()).unwrap();
    std::fs::write(&cache, "cached.example\n").unwrap();
    std::fs::File::open(&cache).unwrap().set_modified(SystemTime::UNIX_EPOCH).unwrap();
    let path = write(&root, "rules.conf", &format!("[Rule]\nDOMAIN-SET,{source},REJECT\nFINAL,DIRECT\n"));
    let (cfg, router, refresh) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
    assert!(refresh);
    assert!(cfg.subscriptions.is_empty());
    let core = Reloader::start(router, &cfg, &path);
    core.mark_ready();
    core.spawn_startup_refresh_with_delays(&[Duration::from_millis(20)]);
    for _ in 0..2 {
        let (mut socket, _) = tokio::time::timeout(Duration::from_secs(2), listener.accept()).await.unwrap().unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            request.push(socket.read_u8().await.unwrap());
        }
        socket.write_all(b"HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\n\r\n").await.unwrap();
    }
    assert!(tokio::time::timeout(Duration::from_millis(150), listener.accept()).await.is_err());
    let decision = core.handle.current().decide(&crate::util::Target::new("cached.example", 443)).await.unwrap();
    assert_eq!(decision.policy, "REJECT");
    assert_eq!(std::fs::read_to_string(&cache).unwrap(), "cached.example\n");
    std::fs::remove_file(cache).unwrap();
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn downloaded_nodes_do_not_replace_cache_until_router_validation_succeeds() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (_root, path, cache, listener) = expired_subscription_fixture().await;
    let original = std::fs::read(&cache).unwrap();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            request.push(socket.read_u8().await.unwrap());
        }
        let body = "New = trojan, new.example, 443, password=fixture\n";
        socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
    });
    let mut cfg = read_config(&path).unwrap();
    cfg.groups[0].options.push("Missing".into());
    assert!(build(cfg, &path, true).await.is_err());
    server.await.unwrap();
    assert_eq!(std::fs::read(&cache).unwrap(), original);
    assert!(!cache.with_extension("meta.json").exists());
    std::fs::remove_file(cache).unwrap();
}

#[tokio::test]
async fn invalid_http_200_subscription_does_not_replace_cached_nodes_or_bytes() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (root, path, cache, listener) = expired_subscription_fixture().await;
    let original = std::fs::read(&cache).unwrap();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            request.push(socket.read_u8().await.unwrap());
        }
        let body = "<html>Captive portal login</html>";
        socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
    });
    let (cfg, router, refresh) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
    assert!(refresh);
    let core = Reloader::start(router, &cfg, &path);
    core.mark_ready();
    core.refresh_startup_cache(None).await.unwrap();
    server.await.unwrap();
    assert_eq!(core.subscriptions.read()[0].node_count, 1);
    assert!(core.subscriptions.read()[0].last_error.as_ref().unwrap().raw.contains("invalid"));
    assert_eq!(std::fs::read(&cache).unwrap(), original);
    assert!(core.ready());
    std::fs::remove_file(cache).unwrap();
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn startup_refresh_rejects_changed_listener_or_tun_settings_before_downloading() {
    let (root, path, cache, listener) = expired_subscription_fixture().await;
    let original = std::fs::read_to_string(&path).unwrap();
    let (cfg, router, _) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
    let core = Reloader::start(router, &cfg, &path);
    let previous = core.handle.current();
    core.mark_ready();
    for setting in ["api-listen=127.0.0.1:44001", "enhanced-mode=true"] {
        std::fs::write(&path, format!("[General]\n{setting}\n{original}")).unwrap();
        let error = tokio::time::timeout(Duration::from_millis(200), core.refresh_startup_cache(None)).await.unwrap().unwrap_err();
        assert!(error.to_string().contains("restart required"));
        assert!(Arc::ptr_eq(&core.handle.current(), &previous));
    }
    assert!(tokio::time::timeout(Duration::from_millis(30), listener.accept()).await.is_err());
    std::fs::remove_file(cache).unwrap();
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn background_refresh_cannot_overwrite_a_profile_selected_during_download() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (root, path, cache, listener) = expired_subscription_fixture().await;
    let (request_tx, request_rx) = tokio::sync::oneshot::channel();
    let (release_tx, release_rx) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            request.push(socket.read_u8().await.unwrap());
        }
        request_tx.send(()).unwrap();
        release_rx.await.unwrap();
        let body = "New = trojan, new.example, 443, password=fixture\n";
        socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
    });
    let (cfg, router, _) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
    let core = Reloader::start(router, &cfg, &path);
    core.mark_ready();
    let worker = {
        let core = core.clone();
        tokio::spawn(async move { core.refresh_startup_cache(None).await })
    };
    tokio::time::timeout(Duration::from_secs(2), request_rx).await.unwrap().unwrap();
    let next = write(&root, "next.conf", "[Rule]\nFINAL,REJECT\n");
    tokio::time::timeout(Duration::from_millis(500), core.switch_profile(&next)).await.unwrap().unwrap();
    let selected = core.handle.current();
    release_tx.send(()).unwrap();
    worker.await.unwrap().unwrap();
    server.await.unwrap();
    assert_eq!(core.path(), next);
    assert!(Arc::ptr_eq(&core.handle.current(), &selected));
    assert!(core.subscriptions.read().is_empty());
    assert!(std::fs::read_to_string(&cache).unwrap().starts_with("Old ="));
    assert!(!cache.with_extension("meta.json").exists(), "Superseded downloads must not publish metadata either");
    std::fs::remove_file(cache).unwrap();
    std::fs::remove_dir_all(root).unwrap();
}

/// A subscription update holds only the build lock while it downloads, so a node
/// switch is acknowledged at once and the choice survives into the rebuilt router.
#[tokio::test]
async fn selection_is_not_delayed_by_a_subscription_download_and_survives_it() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (root, path, cache, listener) = expired_subscription_fixture().await;
    let (request_tx, request_rx) = tokio::sync::oneshot::channel();
    let (release_tx, release_rx) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            request.push(socket.read_u8().await.unwrap());
        }
        request_tx.send(()).unwrap();
        release_rx.await.unwrap();
        let body = "Old = trojan, old.example, 443, password=fixture\nNew = trojan, new.example, 443, password=fixture\n";
        socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
    });
    let (cfg, router, _) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
    let core = Reloader::start(router, &cfg, &path);
    core.mark_ready();
    let main = core.handle.current().groups().into_iter().find(|g| g.name == "Main").unwrap();
    assert_eq!(main.selected, "DIRECT");
    // Subscription nodes carry their source in the option name.
    let old = main.options.iter().map(|o| o.name.clone()).find(|n| n.contains("Old")).expect("cached node");
    let update = {
        let core = core.clone();
        tokio::spawn(async move { core.update_subscriptions(None).await })
    };
    tokio::time::timeout(Duration::from_secs(2), request_rx).await.unwrap().unwrap();
    // The download is in flight and will not finish until released.
    tokio::time::timeout(Duration::from_millis(500), core.select("Main", &old)).await.expect("a selection must not wait for the download").unwrap();
    assert_eq!(core.handle.current().groups().into_iter().find(|g| g.name == "Main").unwrap().selected, old);
    release_tx.send(()).unwrap();
    update.await.unwrap().unwrap();
    server.await.unwrap();
    let main = core.handle.current().groups().into_iter().find(|g| g.name == "Main").unwrap();
    assert!(main.options.iter().any(|o| o.name.contains("New")), "the update must have installed the new nodes");
    assert_eq!(main.selected, old, "the choice made during the download is carried into the new router");
    let _ = std::fs::remove_file(&cache);
    let _ = std::fs::remove_file(cache.with_extension("meta.json"));
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn starter_config_has_working_private_and_cn_rules() {
    let swift = include_str!("../../apps/macos/Sources/SluiceApp/Core/Core.swift");
    let text = swift.split("static let starterConfig = \"\"\"").nth(1).unwrap().split("\"\"\"").next().unwrap();
    let cfg = Config::parse(text).unwrap();
    let router = Router::new(&cfg).unwrap();
    for ip in [
        "10.1.2.3:80",
        "172.16.1.1:80",
        "192.168.1.1:80",
        "127.0.0.1:80",
        "169.254.1.1:80",
        "[fc00::1]:80",
        "[fe80::1]:80",
        "114.114.114.114:80",
        "[240e::1]:80",
    ] {
        let d = router.decide(&crate::util::Target::parse_authority(ip, 80).unwrap()).await.unwrap();
        assert_eq!(d.policy, "DIRECT", "{ip}");
        assert_ne!(d.rule, "FINAL", "{ip}");
    }
    let d = router.decide(&crate::util::Target::parse_authority("8.8.8.8:80", 80).unwrap()).await.unwrap();
    assert_eq!(d.rule, "FINAL");
    assert_eq!(d.policy, "Proxy");
    assert!(text.contains("# RULE-SET,"));
}

#[test]
fn restores_saved_selection_graph_atomically() {
    let cfg = Config::parse("[Proxy Group]\nA = select, DIRECT, B\nB = select, A, DIRECT\n[Rule]\nFINAL,A\n").unwrap();
    let router = Router::new(&cfg).unwrap();
    let saved = [("A".into(), "B".into()), ("B".into(), "DIRECT".into())].into_iter().collect();
    router.restore_selections(&saved);
    assert_eq!(selections(&router), saved);
    let cycle = [("A".into(), "B".into()), ("B".into(), "A".into())].into_iter().collect();
    router.restore_selections(&cycle);
    assert_eq!(selections(&router), saved);
}

#[test]
fn a_renamed_node_stays_chosen_by_its_server() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-identity-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    let config = dir.join("p.conf");
    // A root core gives the saved files the profile's owner, so the profile must exist.
    std::fs::write(&config, "").unwrap();
    let config = config.to_str().unwrap();
    let profile = |hk: &str| {
        Config::parse(&format!("[Proxy]\n{hk} = trojan, hk.example, 443, password=x\nJP 01 = trojan, jp.example, 443, password=x\nSG 01 = trojan, jp.example, 8443, password=x\n[Proxy Group]\nMain = select, JP 01, {hk}, SG 01\n[Rule]\nFINAL,Main\n")).unwrap()
    };
    let first = Router::new(&profile("HK 01")).unwrap();
    first.select("Main", "HK 01").unwrap();
    save_selections(&first, config).unwrap();
    // The provider renames the node but keeps the server.
    let renamed = Router::new(&profile("🇭🇰 香港 01")).unwrap();
    restore_selections(&renamed, config);
    assert_eq!(selections(&renamed)["Main"], "🇭🇰 香港 01");
    // Another server is never taken for it.
    let moved = Router::new(&Config::parse("[Proxy]\nHK 02 = trojan, hk2.example, 443, password=x\nJP 01 = trojan, jp.example, 443, password=x\n[Proxy Group]\nMain = select, JP 01, HK 02\n[Rule]\nFINAL,Main\n").unwrap()).unwrap();
    restore_selections(&moved, config);
    assert_eq!(selections(&moved)["Main"], "JP 01");
}

#[tokio::test]
async fn selections_survive_new_cores_and_ignore_stale_entries() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-selection-test-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&dir).unwrap();
    let path = write(&dir, "a.conf", "[Proxy Group]\nProxy = select, DIRECT, REJECT\n[Rule]\nFINAL,Proxy\n");
    let cfg = read_config(&path).unwrap();
    let first = Reloader::start(Router::new(&cfg).unwrap(), &cfg, &path);
    first.select("Proxy", "REJECT").await.unwrap();
    let second = Reloader::start(Router::new(&cfg).unwrap(), &cfg, &path);
    assert_eq!(second.handle.current().groups()[0].selected, "REJECT");
    // A root/user mode switch uses exactly the same sibling state file.
    let mut enabled = read_config(&path).unwrap();
    enabled.general.enhanced_mode = true;
    let third = Reloader::start(Router::new(&enabled).unwrap(), &enabled, &path);
    assert_eq!(third.handle.current().groups()[0].selected, "REJECT");
    std::fs::write(selection_path(&path), br#"{"Proxy":"removed", "OldGroup":"DIRECT"}"#).unwrap();
    let stale = Reloader::start(Router::new(&cfg).unwrap(), &cfg, &path);
    assert_eq!(stale.handle.current().groups()[0].selected, "DIRECT");
    std::fs::write(&path, "[General]\nenhanced-mode = true\n[Rule]\nFINAL,DIRECT\n").unwrap();
    assert!(first.reload("test").await.unwrap_err().to_string().contains("restart required"));
    assert!(!first.enhanced_mode());
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn switching_profiles_restores_the_target_choices_without_inheriting_same_named_groups() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-profile-choices-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&dir).unwrap();
    let text = "[Proxy Group]\nProxy = select, DIRECT, REJECT\n[Rule]\nFINAL,Proxy\n";
    let a = write(&dir, "a.conf", text);
    let b = write(&dir, "b.conf", text);
    let cfg = read_config(&a).unwrap();
    let core = Reloader::start(Router::new(&cfg).unwrap(), &cfg, &a);
    core.select("Proxy", "REJECT").await.unwrap();
    core.switch_profile(&b).await.unwrap();
    assert_eq!(core.handle.current().resolve("Proxy").unwrap(), "DIRECT");
    core.select("Proxy", "DIRECT").await.unwrap();
    core.switch_profile(&a).await.unwrap();
    assert_eq!(core.handle.current().resolve("Proxy").unwrap(), "REJECT");
    core.reload("same profile").await.unwrap();
    assert_eq!(core.handle.current().resolve("Proxy").unwrap(), "REJECT");
    core.switch_profile(&b).await.unwrap();
    assert_eq!(core.handle.current().resolve("Proxy").unwrap(), "DIRECT");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn profile_switch_validates_and_keeps_old_on_error() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-profile-test-{}", std::process::id())));
    std::fs::create_dir_all(&dir).unwrap();
    let a = write(&dir, "a.conf", "[Rule]\nFINAL,DIRECT\n");
    let b = write(&dir, "b.conf", "[Proxy Group]\nG = select, DIRECT, REJECT\n[Rule]\nFINAL,G\n");
    let bad = write(&dir, "bad.conf", "[Rule]\nFINAL,NoSuchPolicy\n");
    let garbage = write(&dir, "garbage.conf", "[Proxy]\nA = vless, h, 1\n");
    assert_eq!(sibling_profiles(&a), vec![a.clone(), b.clone(), bad.clone(), garbage.clone()]);

    let cfg = read_config(&a).unwrap();
    let r = Reloader::start(Router::new(&cfg).unwrap(), &cfg, &a);
    for path in [&bad, &garbage, &dir.join("missing.conf").to_string_lossy().into_owned()] {
        let previous = r.handle.current();
        assert!(r.switch_profile(path).await.is_err());
        assert_eq!(r.path(), a);
        assert!(Arc::ptr_eq(&r.handle.current(), &previous));
    }
    r.switch_profile(&b).await.unwrap();
    assert_eq!(r.path(), b);
    assert_eq!(r.handle.current().groups()[0].name, "G");
    // A group of an empty subscription is validated after expansion.
    write(&dir, "empty.txt", "");
    let sub = write(&dir, "sub.conf", "[Subscription]\nE = policy-path=empty.txt\n[Proxy Group]\nS = select, use=E\n[Rule]\nFINAL,S\n");
    r.switch_profile(&sub).await.unwrap();
    assert_eq!(r.handle.current().resolve("S").unwrap(), "REJECT");
    std::fs::remove_dir_all(&dir).ok();
}

fn local_core(name: &str) -> (crate::util::TestPath, String, Arc<Reloader>) {
    let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-{name}-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&root).unwrap();
    let text = "[Proxy]\nA = trojan, a.example, 443, password=x\nB = trojan, b.example, 443, password=x\n[Proxy Group]\nP = select, A, B\n[Rule]\nFINAL,P\n";
    let path = write(&root, "test.conf", text);
    let cfg = Config::parse(text).unwrap();
    let core = Reloader::start(Router::new(&cfg).unwrap(), &cfg, &path);
    (root, path, core)
}

/// Joining another Wi-Fi while awake kept the old network's pooled sessions, DNS answers and
/// open connections; only a wake renewed them.
#[tokio::test]
async fn joining_another_network_renews_sessions_and_closes_only_what_lost_its_address() {
    let (_root, _path, core) = local_core("joined");
    core.select("P", "B").await.unwrap();
    let address = |ip: &str| vec!["fe80::1".parse::<IpAddr>().unwrap(), ip.parse().unwrap()];
    let open = || crate::live::register(crate::live::ConnMeta { network: "tcp", target: "x.example:443".into(), ..Default::default() });
    *core.own_addresses.lock() = ("en0".into(), address("192.168.1.5"));

    // Back on the same network, or a cable plugged in beside Wi-Fi: the address is still held.
    let kept = open();
    let before = core.handle.current();
    core.renew_on_network(("en7".into(), address("192.168.1.9")), 0, |interface| {
        assert_eq!(interface, "en0", "the interface the connections left from");
        Some(address("192.168.1.5"))
    })
    .await;
    assert!(!Arc::ptr_eq(&before, &core.handle.current()), "new sessions");
    assert!(!kept.is_closed());
    assert_eq!(core.handle.current().groups()[0].selected, "B", "the choice is kept");

    core.renew_on_network(("en7".into(), address("10.0.0.9")), 0, |_| Some(address("10.0.0.9"))).await;
    assert!(kept.is_closed(), "it left from an address this Mac no longer has");
    crate::live::unregister(kept.id);

    // Unknown (nothing read yet, or not readable) is not gone.
    let kept = open();
    core.renew_on_network(Default::default(), 0, |_| None).await;
    core.renew_on_network(Default::default(), 0, |_| Some(Vec::new())).await;
    assert!(!kept.is_closed());
    crate::live::unregister(kept.id);
}

/// An app reconnects as soon as it is cut off: were that before the new sessions, it would be back
/// on one from the old address.
#[tokio::test]
async fn connections_from_a_lost_address_close_once_the_new_sessions_are_in_place() {
    let (_root, _path, core) = local_core("moved");
    let address = |ip: &str| vec![ip.parse::<IpAddr>().unwrap()];
    *core.own_addresses.lock() = ("en0".into(), address("192.168.1.5"));
    let open = |outbound: &str| crate::live::register(crate::live::ConnMeta { network: "tcp", outbound: outbound.into(), ..Default::default() });
    let old = [open("A"), open("DIRECT")];
    tokio::time::sleep(Duration::from_millis(5)).await;
    let joined = crate::live::now_ms();
    let direct = open("DIRECT");
    let before = core.handle.current();
    // Holds the renewal, as a build in progress does.
    let build = core.builds.lock().await;
    let renewing = tokio::spawn({
        let core = core.clone();
        async move { core.renew_on_network(("en0".into(), address("10.0.0.9")), joined, |_| Some(vec!["10.0.0.9".parse().unwrap()])).await }
    });
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert!(old.iter().all(|conn| !conn.is_closed()), "not yet: there is nothing better to reconnect to");
    let meanwhile = open("A");
    drop(build);
    renewing.await.unwrap();
    assert!(!Arc::ptr_eq(&before, &core.handle.current()));
    assert!(old.iter().chain([&meanwhile]).all(|conn| conn.is_closed()), "the old address, or perhaps an old session");
    assert!(!direct.is_closed(), "opened from the new address");
    old.iter().chain([&meanwhile, &direct]).for_each(|conn| crate::live::unregister(conn.id));
}

/// A scheduled update that failed stayed due and ran again on every two-second tick.
#[tokio::test]
async fn a_failed_scheduled_update_waits_before_the_next_try() {
    let (_root, path, core) = local_core("update-retry");
    let good = std::fs::read_to_string(&path).unwrap();
    *core.subscription_every.lock() = Some(Duration::from_secs(60));
    assert!(!core.update_when_due().await, "not due yet");
    *core.last.lock() = Instant::now().checked_sub(Duration::from_secs(61)).unwrap();
    std::fs::write(&path, "[Rule]\nFINAL,Missing\n").unwrap();
    let before = core.handle.current();
    assert!(core.update_when_due().await);
    assert!(Arc::ptr_eq(&before, &core.handle.current()), "the running config stays");
    assert!(!core.update_when_due().await, "not on the next tick");
    std::fs::write(&path, good).unwrap();
    *core.update_failed.lock() = Instant::now().checked_sub(UPDATE_RETRY);
    assert!(core.update_when_due().await);
    assert!(core.update_failed.lock().is_none() && !Arc::ptr_eq(&before, &core.handle.current()));
}
