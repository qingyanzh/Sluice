//! K1 real routed attempts and the additive stats contract; only loopback sockets.
use super::*;
use tokio::net::TcpListener;

async fn stats(core: Arc<Reloader>) -> serde_json::Value {
    let (mut client, server) = tokio::io::duplex(65536);
    let serving = tokio::spawn(handle_stream(server, core, Arc::new("token".into()), 6170));
    client.write_all(b"GET /v1/stats HTTP/1.1\r\nHost: localhost:6170\r\nAuthorization: Bearer token\r\n\r\n").await.unwrap();
    let mut response = String::new();
    client.read_to_string(&mut response).await.unwrap();
    serving.await.unwrap().unwrap();
    assert!(response.starts_with("HTTP/1.1 200"), "{response}");
    serde_json::from_str(response.split_once("\r\n\r\n").unwrap().1).unwrap()
}

fn core(text: &str) -> Arc<Reloader> {
    let cfg = crate::config::Config::parse(text).unwrap();
    Reloader::start(
        crate::router::Router::new(&cfg).unwrap(),
        &cfg,
        "/tmp/sluice-k1-unused.conf",
    )
}

#[tokio::test]
async fn k1_stats_exposes_empty_quality_without_changing_old_fields() {
    let body = stats(core("[Proxy]\nA=direct\n[Rule]\nFINAL,A\n")).await;
    assert!(body["quality"].is_object(), "quality is absent: {body}");
    assert_eq!(body["quality"]["A"]["total"], 0);
    assert!(body["quality"]["A"].get("verdict").is_none());
    for field in ["up", "down", "active"] {
        assert!(body[field].is_number(), "{field}: {body}");
    }
    for field in ["policies", "nodes", "apps", "history"] {
        assert!(body[field].is_array(), "{field}: {body}");
    }
}

#[tokio::test]
async fn k1_memory_streams_cover_success_io_failure_and_selection() {
    let core = core("[Proxy]\nA=direct\nB=direct\n[Proxy Group]\nInner=select,A,B\nOuter=select,Inner,B\n[Rule]\nFINAL,Outer\n");
    let router = core.handle.current();
    let (stream, _peer) = tokio::io::duplex(64);
    *router.test_streams.lock() = Some(std::collections::VecDeque::from([(
        "A".into(),
        Box::new(stream) as crate::util::BoxStream,
    )]));
    let stream = router
        .dispatch_with(
            &Target::new("127.0.0.1", 443),
            &ConnInfo::default().with_process("k1-memory"),
        )
        .await
        .unwrap()
        .unwrap();
    let body = stats(core.clone()).await;
    assert_eq!(body["quality"]["A"]["success"], 1, "{body}");
    assert_eq!(body["quality"]["Outer"]["outbound"], "A");
    let record = crate::conns::recent()
        .into_iter()
        .find(|r| r.process.as_deref() == Some("k1-memory"))
        .unwrap();
    *record.traffic.failure_stage.lock() = crate::connection_failure::Stage::Node;
    record
        .traffic
        .fail_io(&std::io::Error::from(std::io::ErrorKind::TimedOut));
    let body = stats(core.clone()).await;
    assert_eq!(body["quality"]["A"]["total"], 1);
    assert_eq!(body["quality"]["A"]["success"], 0);
    assert_eq!(body["quality"]["A"]["node_failures"], 1);
    router.select("Inner", "B").unwrap();
    let body = stats(core).await;
    assert_eq!(body["quality"]["Outer"]["outbound"], "B");
    assert_eq!(body["quality"]["Outer"]["total"], 0);
    drop(stream);
}

#[tokio::test]
async fn k1_dispatches_are_counted_in_the_quality_window() {
    // Stays far below the shared 500-record connection log: filling it here evicts the
    // records other API tests running in parallel have just written. That the window does
    // not depend on the log is shown on the window itself (`stats::quality` tests).
    let core = core("[Proxy]\nA=direct\n[Rule]\nFINAL,A\n");
    let router = core.handle.current();
    for _ in 0..12 {
        let (stream, _peer) = tokio::io::duplex(1);
        *router.test_streams.lock() = Some(std::collections::VecDeque::from([(
            "A".into(),
            Box::new(stream) as crate::util::BoxStream,
        )]));
        drop(
            router
                .dispatch_with(&Target::new("127.0.0.1", 443), &ConnInfo::default())
                .await
                .unwrap(),
        );
    }
    let body = stats(core).await;
    assert_eq!(body["quality"]["A"]["total"], 12);
    assert_eq!(body["quality"]["A"]["success"], 12);
    assert_eq!(body["quality"]["A"]["verdict"], "ok");
}

#[tokio::test]
async fn k1_decided_tcp_udp_reject_and_reload_keep_node_identity() {
    let cfg = crate::config::Config::parse("[Proxy]\nA=direct\n[Proxy Group]\nG=select,A,REJECT\nLB=load-balance,A,DIRECT\n[Rule]\nFINAL,G\n").unwrap();
    let router = Arc::new(crate::router::Router::new(&cfg).unwrap());
    let target = Target::new("127.0.0.1", 443);
    let ctx = ConnInfo::default();
    let d = router.decide_logged(&target, &ctx).await.unwrap();
    let (stream, _peer) = tokio::io::duplex(8);
    *router.test_streams.lock() = Some(std::collections::VecDeque::from([(
        "A".into(),
        Box::new(stream) as crate::util::BoxStream,
    )]));
    let connection = router.connect_decided(&d, &target, &ctx).await.unwrap();
    assert_eq!(router.connection_quality_json()["A"]["success"], 1);
    let (pipe, _peer) = crate::udp::pipe_pair();
    *router.test_datagrams.lock() = Some(std::collections::VecDeque::from([("A".into(), pipe)]));
    let udp_decision = router.decide_logged(&target, &ctx).await.unwrap();
    let udp = router
        .open_udp_decided(&udp_decision, &target)
        .await
        .unwrap();
    assert_eq!(router.connection_quality_json()["A"]["success"], 2);
    assert!(router.connection_quality_json().get("LB").is_none());
    *router.test_streams.lock() = None;
    *router.test_datagrams.lock() = None;
    router.select("G", "REJECT").unwrap();
    assert!(router.dispatch_with(&target, &ctx).await.unwrap().is_none());
    let reject = router.decide_logged(&target, &ctx).await.unwrap();
    assert!(router.open_udp_decided(&reject, &target).await.is_err());
    assert!(router.connection_quality_json().get("REJECT").is_none());
    let inherited = crate::router::Router::new(&cfg).unwrap();
    inherited.inherit_state(&router);
    assert_eq!(inherited.connection_quality_json()["A"]["success"], 2);
    *d.traffic.failure_stage.lock() = crate::connection_failure::Stage::Node;
    d.traffic
        .fail_io(&std::io::Error::from(std::io::ErrorKind::TimedOut));
    assert_eq!(inherited.connection_quality_json()["A"]["node_failures"], 1);
    // A completed attempt still using the old router joins the shared node window.
    router.select("G", "A").unwrap();
    let (stream, _peer) = tokio::io::duplex(8);
    *router.test_streams.lock() = Some(std::collections::VecDeque::from([(
        "A".into(),
        Box::new(stream) as crate::util::BoxStream,
    )]));
    drop(router.dispatch_with(&target, &ctx).await.unwrap());
    assert_eq!(inherited.connection_quality_json()["A"]["total"], 3);
    let changed_cfg =
        crate::config::Config::parse("[Proxy]\nA=socks5,127.0.0.1,9\n[Rule]\nFINAL,A\n").unwrap();
    let changed = crate::router::Router::new(&changed_cfg).unwrap();
    changed.inherit_state(&router);
    assert_eq!(changed.connection_quality_json()["A"]["total"], 0);
    drop((connection, udp));
}

#[tokio::test]
async fn k1_node_failures_are_counted_and_group_follows_current_leaf() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    drop(listener);
    let core = core(&format!("[Proxy]\nA=socks5,127.0.0.1,{port}\nB=direct\n[Proxy Group]\nInner=select,A,B\nOuter=select,Inner,B\n[Rule]\nFINAL,Outer\n"));
    let router = core.handle.current();
    for _ in 0..10 {
        assert!(router
            .dispatch_with(&Target::new("127.0.0.1", 443), &ConnInfo::default())
            .await
            .is_err());
    }
    let body = stats(core.clone()).await;
    let q = &body["quality"];
    assert_eq!(q["A"]["total"], 10, "{body}");
    assert_eq!(q["A"]["success"], 0);
    assert_eq!(q["A"]["node_failures"], 10);
    assert_eq!(q["A"]["verdict"], "problem");
    assert_eq!(q["Outer"]["outbound"], "A");
    assert_eq!(q["Outer"]["total"], 10);
    router.select("Inner", "B").unwrap();
    let switched = stats(core).await;
    assert_eq!(switched["quality"]["Outer"]["outbound"], "B");
    assert_eq!(switched["quality"]["Outer"]["total"], 0);
    assert!(switched["quality"]["Outer"].get("verdict").is_none());
    for field in ["up", "down", "active", "policies", "nodes", "apps", "history"] {
        assert!(body.get(field).is_some());
    }
}

#[tokio::test]
async fn k1_target_failures_and_reject_do_not_blame_node() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = tokio::spawn(async move {
        for _ in 0..10 {
            let (mut wire, _) = listener.accept().await.unwrap();
            let mut greeting = [0; 3];
            wire.read_exact(&mut greeting).await.unwrap();
            wire.write_all(&[5, 0]).await.unwrap();
            wire.read_exact(&mut greeting).await.unwrap();
            crate::udp::read_socks_addr(&mut wire).await.unwrap();
            wire.write_all(&[5, 5, 0]).await.unwrap();
        }
    });
    let core = core(&format!(
        "[Proxy]\nA=socks5,127.0.0.1,{port}\n[Proxy Group]\nG=select,A,REJECT\n[Rule]\nFINAL,G\n"
    ));
    let router = core.handle.current();
    for _ in 0..10 {
        assert!(router
            .dispatch_with(&Target::new("127.0.0.1", 443), &ConnInfo::default())
            .await
            .is_err());
    }
    server.await.unwrap();
    router.select("G", "REJECT").unwrap();
    assert!(router
        .dispatch_with(&Target::new("127.0.0.1", 443), &ConnInfo::default())
        .await
        .unwrap()
        .is_none());
    let body = stats(core).await;
    let q = &body["quality"];
    assert_eq!(q["A"]["total"], 10, "{body}");
    assert_eq!(q["A"]["node_failures"], 0);
    assert!(q["A"]["success_rate"].is_null());
    assert!(q["A"].get("verdict").is_none());
    assert!(q.get("REJECT").is_none() && q.get("G").is_none());
}

#[tokio::test]
async fn k1_real_socket_successes_are_counted_and_timed() {
    // Far below the shared connection log's capacity, for the reason above.
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        for _ in 0..12 {
            let _ = listener.accept().await.unwrap();
        }
    });
    let core = core("[Proxy]\nA=direct\n[Rule]\nFINAL,A\n");
    let router = core.handle.current();
    for _ in 0..12 {
        drop(
            router
                .dispatch_with(
                    &Target::new("127.0.0.1", address.port()),
                    &ConnInfo::default(),
                )
                .await
                .unwrap()
                .unwrap(),
        );
    }
    server.await.unwrap();
    let body = stats(core).await;
    let q = &body["quality"]["A"];
    assert_eq!(q["total"], 12, "{body}");
    assert_eq!(q["success"], 12);
    assert_eq!(q["success_rate"], 1.0);
    assert_eq!(q["verdict"], "ok");
    assert!(q["connect_ms"].as_f64().unwrap() < 300.0);
}

/// The exit layer reads only the fallback route's node: another group's broken node is that
/// group's evidence, never the path's (`netstate`, "非兜底分组的节点坏").
#[tokio::test]
async fn exit_layer_reads_only_the_fallback_node() {
    use crate::stats::quality::ExitOutcome;
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    drop(listener);
    let core = core(&format!("[Proxy]\nA=socks5,127.0.0.1,{port}\nB=socks5,127.0.0.1,{port}\nC=direct\n[Proxy Group]\nMain=select,A,C\nOther=select,B\n[Rule]\nIP-CIDR,127.0.0.2/32,Other,no-resolve\nFINAL,Main\n"));
    let router = core.handle.current();
    let since = crate::stats::quality::now();
    for _ in 0..3 {
        assert!(router.dispatch_with(&Target::new("127.0.0.2", 443), &ConnInfo::default()).await.is_err());
    }
    let reading = router.exit_reading(since);
    assert_eq!((reading.node.as_deref(), reading.outcome), (Some("A"), ExitOutcome::Unknown), "B's failures are Other's, not the path's");
    for _ in 0..2 {
        assert!(router.dispatch_with(&Target::new("127.0.0.1", 443), &ConnInfo::default()).await.is_err());
    }
    let reading = router.exit_reading(since);
    assert_eq!(reading.node.as_deref(), Some("A"));
    assert!(matches!(reading.outcome, ExitOutcome::Failing(_)), "{reading:?}");
    assert_eq!(router.exit_reading(crate::stats::quality::now()).outcome, ExitOutcome::Unknown, "a new network voids the old evidence");
    // Switching the node: the new node's own evidence, none yet; DIRECT is the internet layer's.
    router.select("Main", "C").unwrap();
    assert_eq!(router.exit_reading(since).outcome, ExitOutcome::Forwarding);
    assert!(!router.checks_exit("C"));
    router.select("Main", "A").unwrap();
    router.set_mode(crate::router::Mode::Direct);
    assert_eq!(router.exit_reading(since).node.as_deref(), Some("DIRECT"));
}

/// The activity page's exit check has its own path: it answers the path as `/v1/network/check`
/// does. An older core answers 404 there (the app then asks for nothing), never a full recheck.
#[tokio::test]
async fn exit_check_answers_the_path_on_its_own_route() {
    let core = core("[Proxy]\nA=direct\n[Rule]\nFINAL,A\n");
    let (rechecked, retest, _) = crate::netstate::recheck_state();
    let (mut client, server) = tokio::io::duplex(65536);
    let serving = tokio::spawn(handle_stream(server, core, Arc::new("token".into()), 6170));
    client
        .write_all(b"POST /v1/network/exit-check HTTP/1.1\r\nHost: localhost:6170\r\nAuthorization: Bearer token\r\nContent-Length: 0\r\n\r\n")
        .await
        .unwrap();
    let mut response = String::new();
    client.read_to_string(&mut response).await.unwrap();
    serving.await.unwrap().unwrap();
    assert!(response.starts_with("HTTP/1.1 200"), "{response}");
    let body: serde_json::Value = serde_json::from_str(response.split_once("\r\n\r\n").unwrap().1).unwrap();
    assert!(body["layers"].is_array() && body["verdict"].is_object(), "{body}");
    // Only the exit check is wanted: no full recheck ran, so neither the web-login check nor the
    // internet probe was made due (`Machine::recheck` is what sets them).
    let (after, retest_after, wanted) = crate::netstate::recheck_state();
    assert_eq!(after, rechecked, "no full recheck");
    assert_eq!(retest_after, retest, "the web-login check was not asked for again");
    assert!(wanted.is_some_and(|until| until > std::time::Instant::now()), "the exit check is wanted");
}
