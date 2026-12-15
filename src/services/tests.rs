use super::*;
use crate::{config::Config, router::Router};

fn router(text: &str) -> Router {
    Router::new(&Config::parse(text).unwrap()).unwrap()
}
fn input(value: &str) -> Probe {
    parse_request(&serde_json::json!({"target":value}).to_string())
        .unwrap()
        .remove(0)
}

#[test]
fn k3_known_names_and_urls_are_normalized_and_validated() {
    assert_eq!(input("ChatGPT").url.as_str(), "https://chatgpt.com/");
    assert_eq!(
        input("EXAMPLE.com:443/path?a=1#fragment").key,
        "example.com:443"
    );
    for target in [
        "http://example.com",
        "https://u:p@example.com",
        "https://example.com:0",
        "https://",
        "https://a.com/\r\nInjected:x",
    ] {
        assert!(
            parse_request(&serde_json::json!({"target":target}).to_string()).is_err(),
            "{target}"
        );
    }
    assert!(parse_request(r#"{"services":[]}"#).is_err());
    assert!(
        parse_request(&serde_json::json!({"services":vec!["example.com";33]}).to_string()).is_err()
    );
}

#[test]
fn k3_only_explicit_service_features_are_region_restricted() {
    for status in [403, 451, 429, 500] {
        let mut evidence = Evidence {
            http_status: Some(status),
            ..Default::default()
        };
        assert_eq!(
            classify(&input("claude.ai"), &mut evidence, b"Access denied"),
            Status::Unavailable
        );
    }
    let mut evidence = Evidence {
        http_status: Some(302),
        redirect_target: Some("https://claude.ai/unavailable?from=probe".into()),
        ..Default::default()
    };
    assert_eq!(
        classify(&input("claude.ai"), &mut evidence, b""),
        Status::RegionRestricted
    );
    assert_eq!(
        evidence.feature.as_deref(),
        Some("claude.unavailable_redirect")
    );
    let mut evidence = Evidence {
        http_status: Some(403),
        ..Default::default()
    };
    assert_eq!(
        classify(
            &input("claude.ai"),
            &mut evidence,
            b"App unavailable in region"
        ),
        Status::RegionRestricted
    );
    let mut evidence = Evidence {
        http_status: Some(403),
        ..Default::default()
    };
    assert_eq!(
        classify(
            &input("example.com"),
            &mut evidence,
            b"App unavailable in region"
        ),
        Status::Unavailable
    );
    let mut evidence = Evidence {
        http_status: Some(302),
        redirect_target: Some("https://evil.test/unavailable".into()),
        ..Default::default()
    };
    assert_eq!(
        classify(&input("claude.ai"), &mut evidence, b""),
        Status::Available
    );
    for (host, marker) in [
        (
            "ios.chat.openai.com",
            "unsupported_country_region_territory",
        ),
        (
            "www.netflix.com",
            "This title is not available in your current region.",
        ),
        (
            "www.youtube.com",
            r#"{"playabilityStatus":{"errorScreen":{"playerErrorMessageRenderer":{"subreason":{"simpleText":"The uploader has not made this video available in your country"}}}}}"#,
        ),
    ] {
        let mut evidence = Evidence {
            http_status: Some(403),
            ..Default::default()
        };
        assert_eq!(
            classify(&input(host), &mut evidence, marker.as_bytes()),
            Status::RegionRestricted
        );
    }
}

#[test]
fn k3_data_has_sources_unique_features_and_explicit_reachability_only_services() {
    let mut ids = std::collections::HashSet::new();
    assert_eq!(catalog().version, 1);
    for service in catalog().presets.values() {
        assert!(url::Url::parse(&service.url).is_ok());
        for feature in &service.features {
            assert!(ids.insert(&feature.name));
            assert!(!feature.sources.is_empty());
            assert!(feature.sources.iter().all(|s| s.starts_with("https://")));
            assert!(!feature.statuses.is_empty());
            assert!(feature.body_contains.is_some() || feature.redirect_path.is_some());
        }
    }
    assert!(catalog().presets["gemini"].features.is_empty());
}

#[test]
fn k3_youtube_requires_an_actual_player_error_not_a_translation_dictionary() {
    let message = "The uploader has not made this video available in your country";
    for body in [
        serde_json::json!({
            "playabilityStatus": {"status": "OK"},
            "translations": {"playerErrorMessageRenderer": {"subreason": message}}
        })
        .to_string(),
        format!(
            r#"{{"playabilityStatus":{{}},"playerErrorMessageRenderer":{{}},"subreason":"{message}"}}"#
        ),
    ] {
        let mut evidence = Evidence {
            http_status: Some(200),
            ..Default::default()
        };
        assert_eq!(
            classify(&input("YouTube"), &mut evidence, body.as_bytes()),
            Status::Available
        );
        assert!(evidence.feature.is_none());
    }
    // A complete player error may be JSON or embedded in a web response. A bounded,
    // incomplete object is insufficient evidence even if it contains all the words.
    let json = serde_json::json!({"playabilityStatus": {"errorScreen": {
        "playerErrorMessageRenderer": {"subreason": {"simpleText": message}}
    }}})
    .to_string();
    for body in [
        json.clone(),
        format!("<script>var ytInitialPlayerResponse = {json};</script>"),
    ] {
        let mut evidence = Evidence {
            http_status: Some(200),
            ..Default::default()
        };
        assert_eq!(
            classify(&input("YouTube"), &mut evidence, body.as_bytes()),
            Status::RegionRestricted
        );
    }
    let mut evidence = Evidence {
        http_status: Some(200),
        ..Default::default()
    };
    assert_eq!(
        classify(
            &input("YouTube"),
            &mut evidence,
            &json.as_bytes()[..json.len() - 1]
        ),
        Status::Available
    );
}

#[tokio::test]
async fn k3_offline_skips_without_reserving_or_opening_a_connection() {
    let checker = Checker::default();
    let router = router("[Rule]\nFINAL,REJECT\n");
    let result =
        crate::netstate::with_network_down(checker.check(&router, input("127.0.0.1"), None)).await;
    assert_eq!(result.skipped, Some("network_not_ready"));
    assert!(result.checked_at.is_none());
    assert!(checker.entries.lock().is_empty());
}

#[tokio::test]
async fn k3_local_rate_cache_handles_aliases_capacity_expiry_and_cancellation() {
    let checker = Checker::default();
    let now = Instant::now();
    let probe = input("https://EXAMPLE.com/a");
    let Reservation::Fresh(mut guard) = checker.reserve(&probe, now).unwrap() else {
        panic!()
    };
    guard.status = Status::Available;
    let time = guard.checked_at;
    drop(guard);
    let Reservation::Cached(entry) = checker
        .reserve(&input("https://example.com/b?q=x"), now)
        .unwrap()
    else {
        panic!()
    };
    assert_eq!(entry.lock().await.checked_at, time);
    for i in 1..MAX_TARGETS {
        drop(
            checker
                .reserve(&input(&format!("host{i}.test")), now)
                .unwrap(),
        );
    }
    assert!(checker.reserve(&input("overflow.test"), now).is_none());
    assert!(matches!(
        checker.reserve(&probe, now),
        Some(Reservation::Cached(_))
    ));
    assert!(matches!(
        checker.reserve(&probe, now + INTERVAL),
        Some(Reservation::Fresh(_))
    ));
    let isolated = Checker::default();
    drop(isolated.reserve(&probe, now).unwrap());
    let Reservation::Cached(entry) = isolated.reserve(&probe, now).unwrap() else {
        panic!()
    };
    assert_eq!(entry.lock().await.skipped, Some("cancelled"));
}

#[tokio::test]
async fn k3_reject_and_preview_share_route_and_do_not_count_real_quality() {
    let router = router("[Proxy Group]\nInner=select,REJECT,DIRECT\nOuter=select,Inner,DIRECT\n[Rule]\nFINAL,Outer\n");
    let probe = input("127.0.0.1");
    let expected = crate::router::preview_route(
        router.decide_with(&probe.target(), &crate::rule::ConnInfo::default()),
    )
    .await
    .unwrap();
    let result = Checker::default().probe(&router, &probe).await;
    assert_eq!(result.status, Status::Unavailable);
    let route = result.route.unwrap();
    assert_eq!(route.outbound, expected.outbound);
    assert_eq!(route.policy, expected.policy);
    assert_eq!(route.rule, expected.rule);
    assert_eq!(route.path, ["Outer", "Inner", "REJECT"]);
    assert_eq!(result.evidence.failure_code, Some(Code::Denied));
    assert!(router.connection_quality_json().get("REJECT").is_none());
}

struct Fixture {
    port: u16,
    tls: Arc<rustls::ClientConfig>,
    task: tokio::task::JoinHandle<()>,
}
impl Drop for Fixture {
    fn drop(&mut self) {
        self.task.abort();
    }
}
async fn fixture(response: &str, delay: Duration) -> Fixture {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let cert =
        rcgen::generate_simple_self_signed(vec!["127.0.0.1".into(), "claude.ai".into()]).unwrap();
    let key = rustls::pki_types::PrivatePkcs8KeyDer::from(cert.key_pair.serialize_der());
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let config = rustls::ServerConfig::builder_with_provider(provider.clone())
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![cert.cert.der().clone()], key.into())
        .unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(cert.cert.der().clone()).unwrap();
    let tls = Arc::new(
        rustls::ClientConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_root_certificates(roots)
            .with_no_client_auth(),
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("K3 fixture requires loopback bind permission");
    let port = listener.local_addr().unwrap().port();
    let response = response.to_string();
    let task = tokio::spawn(async move {
        let (wire, _) = listener.accept().await.unwrap();
        let Ok(mut wire) = tokio_rustls::TlsAcceptor::from(Arc::new(config))
            .accept(wire)
            .await
        else {
            return;
        };
        let mut request = Vec::new();
        loop {
            let mut byte = [0];
            if wire.read_exact(&mut byte).await.is_err() {
                return;
            }
            request.push(byte[0]);
            if request.ends_with(b"\r\n\r\n") {
                break;
            }
            assert!(request.len() < 8192);
        }
        let request = String::from_utf8(request).unwrap();
        assert!(request.starts_with("GET "), "{request}");
        assert!(
            request
                .to_ascii_lowercase()
                .contains("range: bytes=0-16383"),
            "{request}"
        );
        tokio::time::sleep(delay).await;
        let _ = wire.write_all(response.as_bytes()).await;
        let _ = wire.shutdown().await;
        // Keep listening to prove redirects are never followed.
        assert!(
            tokio::time::timeout(Duration::from_millis(100), listener.accept())
                .await
                .is_err()
        );
    });
    Fixture { port, tls, task }
}
fn fixture_checker(fixture: &Fixture) -> Checker {
    Checker {
        tls: Some(fixture.tls.clone()),
        timeout: Some(Duration::from_millis(500)),
        ..Default::default()
    }
}

#[tokio::test]
async fn k3_loopback_https_available_and_unfollowed_redirect() {
    for response in ["HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", "HTTP/1.1 302 Found\r\nLocation: https://127.0.0.1:1/never-follow\r\nContent-Length: 0\r\n\r\n"] {
        let mut f=fixture(response,Duration::ZERO).await;
        let checker=fixture_checker(&f);
        let result=checker.probe(&router("[Rule]\nFINAL,DIRECT"),&input(&format!("https://127.0.0.1:{}/",f.port))).await;
        assert_eq!(result.status,Status::Available);
        assert!(result.evidence.failure_code.is_none());
        assert_eq!(result.route.unwrap().outbound,"DIRECT");
        if response.contains("302") { assert_eq!(result.evidence.redirect_target.as_deref(),Some("https://127.0.0.1:1/never-follow")); }
        tokio::time::sleep(Duration::from_millis(120)).await;
        assert!(f.task.is_finished());
        let task=std::mem::replace(&mut f.task,tokio::spawn(async {}));
        task.await.unwrap();

    }
}

#[tokio::test]
async fn k3_loopback_https_restricted_redirect_and_403_feature_page() {
    for response in [
        "HTTP/1.1 302 Found\r\nLocation: /unavailable\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 403 Forbidden\r\nContent-Length: 25\r\n\r\nApp unavailable in region",
        "HTTP/1.1 403 Forbidden\r\nContent-Length: 6\r\n\r\nDenied",
    ] {
        let f = fixture(response, Duration::ZERO).await;
        let checker = fixture_checker(&f);
        let r = router("[Host]\nclaude.ai=127.0.0.1\n[Rule]\nFINAL,DIRECT");
        let result = checker
            .probe(&r, &input(&format!("https://claude.ai:{}/", f.port)))
            .await;
        if response.contains("Denied") {
            assert_eq!(result.status, Status::Unavailable);
            assert!(result.evidence.feature.is_none());
        } else {
            assert_eq!(
                result.status,
                Status::RegionRestricted,
                "{}",
                serde_json::to_string(&result).unwrap()
            );
            assert!(result.evidence.feature.is_some());
        }
    }
}

#[tokio::test]
async fn k3_loopback_https_timeout_and_untrusted_tls_are_not_region_restrictions() {
    let f = fixture(
        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n",
        Duration::from_secs(2),
    )
    .await;
    let r = router("[Rule]\nFINAL,DIRECT");
    let probe = input(&format!("https://127.0.0.1:{}/", f.port));
    let result = fixture_checker(&f).probe(&r, &probe).await;
    assert_eq!(result.status, Status::Timeout);
    assert_eq!(result.evidence.failure_code, Some(Code::Timeout));
    assert_eq!(result.evidence.failure_stage, Some(Stage::Target));
    assert!(result.evidence.feature.is_none());
    let f = fixture(
        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n",
        Duration::ZERO,
    )
    .await;
    let result = Checker::default()
        .probe(&r, &input(&format!("https://127.0.0.1:{}/", f.port)))
        .await;
    assert_eq!(result.status, Status::Unavailable);
    assert_eq!(result.evidence.failure_code, Some(Code::Tls));
    assert!(result.evidence.feature.is_none());
}

#[tokio::test]
async fn k3_loopback_failed_node_and_socks_target_failure_keep_k4_stages() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    // Fake SOCKS server rejects authentication; it never dials a target.
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = tokio::spawn(async move {
        let (mut wire, _) = listener.accept().await.unwrap();
        let mut greeting = [0; 3];
        wire.read_exact(&mut greeting).await.unwrap();
        wire.write_all(&[5, 255]).await.unwrap();
    });
    let r = router(&format!(
        "[Proxy]\nBad=socks5,127.0.0.1,{port}\n[Proxy Group]\nG=select,Bad\n[Rule]\nFINAL,G"
    ));
    let result = Checker::default().probe(&r, &input("127.0.0.1")).await;
    assert_eq!(result.status, Status::Unavailable);
    assert_eq!(result.route.unwrap().outbound, "Bad");
    assert_eq!(result.evidence.failure_code, Some(Code::Authentication));
    assert_eq!(result.evidence.failure_stage, Some(Stage::Node));
    assert!(result.evidence.feature.is_none());
    assert_eq!(r.connection_quality_json()["Bad"]["total"], 0);
    server.await.unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = tokio::spawn(async move {
        let (mut wire, _) = listener.accept().await.unwrap();
        let mut greeting = [0; 3];
        wire.read_exact(&mut greeting).await.unwrap();
        wire.write_all(&[5, 0]).await.unwrap();
        wire.read_exact(&mut greeting).await.unwrap();
        crate::udp::read_socks_addr(&mut wire).await.unwrap();
        wire.write_all(&[5, 5, 0]).await.unwrap();
    });
    let r = router(&format!(
        "[Proxy]\nBad=socks5,127.0.0.1,{port}\n[Rule]\nFINAL,Bad"
    ));
    let result = Checker::default().probe(&r, &input("127.0.0.1")).await;
    assert_eq!(result.status, Status::Unavailable);
    assert_eq!(result.evidence.failure_code, Some(Code::Refused));
    assert_eq!(result.evidence.failure_stage, Some(Stage::Target));
    assert!(result.evidence.feature.is_none());
    server.await.unwrap();
}

#[tokio::test]
async fn k3_cached_results_survive_context_changes_and_concurrent_waiters() {
    let checker = Checker::default();
    let probe = input("https://example.com/original");
    let Reservation::Fresh(mut guard) = checker.reserve(&probe, Instant::now()).unwrap() else {
        panic!()
    };
    guard.status = Status::Available;
    guard.skipped = None;
    guard.network_generation = 17;
    guard.route = Some(Route {
        rule: "FINAL,Old".into(),
        policy: "Old".into(),
        outbound: "OldNode".into(),
        path: vec!["Old".into(), "OldNode".into()],
    });
    let original_time = guard.checked_at;
    let router = router("[Rule]\nFINAL,REJECT");
    // An in-flight duplicate waits; it never creates another reservation or needs
    // permission to probe. Network readiness comes only from the existing owner.
    let wait = crate::netstate::with_network_down(
        checker.check(&router, input("https://example.com/new"), None),
    );
    tokio::pin!(wait);
    assert!(tokio::time::timeout(Duration::from_millis(10), &mut wait)
        .await
        .is_err());
    drop(guard);
    let result = wait.await;
    assert!(result.cached);
    assert_eq!(result.checked_at, original_time);
    assert_eq!(result.network_generation, 17);
    assert_eq!(result.url, "https://example.com/original");
    assert_eq!(result.route.unwrap().outbound, "OldNode");
    assert_eq!(checker.entries.lock().len(), 1);
}

#[test]
fn k3_typed_failures_never_imply_region_restriction() {
    for stage in [Stage::Node, Stage::Target] {
        for code in Code::ALL {
            let mut result = CheckResult::empty(&input("claude.ai"));
            result.fail(
                &Failure::new(*code, stage).error("not parsed"),
                Stage::Target,
                Code::Failed,
            );
            assert_eq!(
                result.status,
                if *code == Code::Timeout {
                    Status::Timeout
                } else {
                    Status::Unavailable
                }
            );
            assert_eq!(result.evidence.failure_code, Some(*code));
            assert_eq!(result.evidence.failure_stage, Some(stage));
            assert!(result.evidence.feature.is_none());
        }
    }
}

#[test]
fn k3_rate_identity_canonicalizes_ipv6_and_trailing_dots() {
    assert_eq!(
        input("https://EXAMPLE.com.:443/a").key,
        input("example.com").key
    );
    let probe = input("https://[::1]:9443/");
    assert_eq!(probe.key, "[::1]:9443");
    assert_eq!(probe.target().host_str(), "::1");
    // A caller cannot attach a known name to another host and borrow its features.
    let probe = parse_request(r#"{"name":"Claude","target":"example.com"}"#)
        .unwrap()
        .remove(0);
    assert!(preset_for(&probe).is_none());
}

#[tokio::test]
async fn k3_load_balance_preview_does_not_consume_connection_choices() {
    let r =
        router("[Proxy Group]\nG=load-balance,REJECT,DIRECT,strategy=round-robin\n[Rule]\nFINAL,G");
    let target = Target::new("127.0.0.1", 443);
    let a = crate::router::preview_route(r.decide(&target))
        .await
        .unwrap();
    let b = crate::router::preview_route(r.decide(&target))
        .await
        .unwrap();
    assert_eq!(a.outbound, b.outbound);
    let actual = r.decide(&target).await.unwrap();
    assert_eq!(a.outbound, actual.outbound);
    let next = r.decide(&target).await.unwrap();
    assert_ne!(actual.outbound, next.outbound);
}

#[tokio::test]
async fn k3_loopback_https_uses_previewed_nested_node_and_bounds_body() {
    let response = format!(
        "HTTP/1.1 200 OK\r\nContent-Length: 65536\r\n\r\n{}",
        "x".repeat(BODY_LIMIT + 1024)
    );
    let f = fixture(&response, Duration::ZERO).await;
    let r=router("[Proxy]\nA=direct\nB=direct\n[Proxy Group]\nInner=select,A,B\nOuter=select,Inner,B\n[Rule]\nFINAL,Outer");
    let probe = input(&format!("https://127.0.0.1:{}/", f.port));
    let expected = crate::router::preview_route(r.decide(&probe.target()))
        .await
        .unwrap();
    let result = fixture_checker(&f).probe(&r, &probe).await;
    assert_eq!(result.status, Status::Available);
    assert!(result.evidence.body_truncated);
    assert_eq!(result.evidence.http_status, Some(200));
    let route = result.route.unwrap();
    assert_eq!(route.outbound, expected.outbound);
    assert_eq!(route.rule, expected.rule);
    assert_eq!(route.path, ["Outer", "Inner", "A"]);
    assert_eq!(r.connection_quality_json()["A"]["total"], 0);
}

/// The exit layer's on-demand check goes through the fallback node itself, never the rules,
/// and only an answer or a node failure is evidence (`netstate`).
#[tokio::test]
async fn exit_check_goes_through_the_node_and_reads_only_node_failures() {
    use crate::stats::quality::ExitOutcome;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    drop(listener);
    // The rules would send the check's host DIRECT; the check must use node A anyway.
    let router = router(&format!("[Proxy]\nA=socks5,127.0.0.1,{port}\n[Rule]\nDOMAIN,www.gstatic.com,DIRECT\nFINAL,A\n"));
    let checker = Checker::default();
    let reading = checker.exit(&router, "A").await;
    assert_eq!(reading.node.as_deref(), Some("A"));
    assert!(reading.checked);
    assert!(matches!(reading.outcome, ExitOutcome::Failing(_)), "{reading:?}");
    let again = checker.exit(&router, "A").await;
    assert_eq!(again.outcome, reading.outcome, "limited like any target: the cached answer");

    let mut result = CheckResult::empty(&input("example.com"));
    assert_eq!(exit_outcome(&result), ExitOutcome::Unknown, "skipped or not run: nothing");
    result.evidence.http_status = Some(204);
    assert_eq!(exit_outcome(&result), ExitOutcome::Forwarding);
    let mut past = CheckResult::empty(&input("example.com"));
    past.fail(&Failure::new(Code::Tls, Stage::Target).error("handshake"), Stage::Target, Code::Failed);
    assert_eq!(exit_outcome(&past), ExitOutcome::Unknown, "a failure past the node says nothing about it");
    let mut node = CheckResult::empty(&input("example.com"));
    node.fail(&Failure::new(Code::Timeout, Stage::Node).error("silent"), Stage::Node, Code::Failed);
    assert_eq!(exit_outcome(&node), ExitOutcome::Failing(Code::Timeout));
}

/// The app's side of this endpoint is tested against the same file
/// (`apps/macos/Tests/SluiceAppTests/Fixtures/service-checks-contract.json`, `ServiceChecksTests`):
/// what `parse_request` accepts, its limits, and how a `CheckResult` is serialised. A change here
/// that the file does not follow fails this test, so the app's checks cannot drift from the core.
#[test]
fn k3_contract_file_matches_the_core() {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("apps/macos/Tests/SluiceAppTests/Fixtures/service-checks-contract.json");
    let contract: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let limits = &contract["limits"];
    assert_eq!(limits["batch"], MAX_BATCH);
    let target_bytes = limits["target_bytes"].as_u64().unwrap() as usize;
    let name_bytes = limits["name_bytes"].as_u64().unwrap() as usize;
    let accepts = |body: serde_json::Value| parse_request(&body.to_string()).is_ok();
    for case in contract["targets"].as_array().unwrap() {
        let target = case["target"].as_str().unwrap();
        assert_eq!(accepts(serde_json::json!({ "target": target })), case["accepted"].as_bool().unwrap(), "{target:?}");
    }
    let long = |n: usize| format!("https://example.com/{}", "a".repeat(n - "https://example.com/".len()));
    assert!(accepts(serde_json::json!({ "target": long(target_bytes) })));
    assert!(!accepts(serde_json::json!({ "target": long(target_bytes + 1) })));
    assert!(accepts(serde_json::json!({ "name": "n".repeat(name_bytes), "target": "example.com" })));
    assert!(!accepts(serde_json::json!({ "name": "n".repeat(name_bytes + 1), "target": "example.com" })));
    let batch = |n: usize| serde_json::json!({ "services": vec![serde_json::json!({ "target": "example.com" }); n] });
    assert!(accepts(batch(MAX_BATCH)) && !accepts(batch(MAX_BATCH + 1)));

    let expected = &contract["result"];
    let mut result = CheckResult::empty(&input("ChatGPT"));
    result.status = Status::RegionRestricted;
    result.route = Some(Route { rule: "GUARD,chatgpt".into(), policy: "AI".into(), outbound: "US 02".into(), path: vec!["AI".into(), "US 02".into()] });
    result.evidence = Evidence {
        http_status: Some(403),
        redirect_target: None,
        feature: Some("chatgpt.unsupported_country".into()),
        feature_sources: vec!["https://github.com/1-stream/RegionRestrictionCheck/blob/main/check.sh".into()],
        failure_code: Some(Code::Tls),
        failure_stage: Some(Stage::Target),
        phase: Some("connect"),
        body_truncated: false,
        guard_reason: None,
    };
    result.checked_at = Some(1_800_000_000_000);
    result.network_generation = 3;
    result.cached = true;
    result.retry_after_ms = 60_000;
    result.feature_version = 1;
    assert_eq!(&serde_json::to_value(&result).unwrap(), expected);
}

/// VM round 21: a check the egress guard refuses is skipped with the guard's reason, never sent
/// to REJECT (it read “无法访问 · 节点拒绝转发 · 经 REJECT”); a check whose decided node is the
/// failed exit is skipped too, by the route the core decided (the guard's included).
#[tokio::test]
async fn k3_guard_refusal_and_failed_exit_skip_the_check() {
    let mut router = router("[Proxy]\nBad = trojan, 203.0.113.3, 443, password=x\n[Proxy Group]\nAI = select, Bad\n\
        [Egress Guard]\nchatgpt = domains=chatgpt.com, expect-ip=198.51.100.0/28\n[Rule]\nDOMAIN-SUFFIX,chatgpt.com,AI\nFINAL,DIRECT\n");
    router.set_guard_probe(std::sync::Arc::new(|_, _| Box::pin(async { Ok("203.0.113.200".parse().unwrap()) })));
    let result = Checker::default().probe(&router, &input("ChatGPT")).await;
    let json = serde_json::to_value(&result).unwrap();
    assert_eq!(json["skipped"], "guard_refused", "{json}");
    assert!(json["checked_at"].is_null());
    assert!(json["evidence"]["guard_reason"].as_str().is_some_and(|r| r.contains("Bad")), "{json}");
    assert!(json["evidence"]["failure_code"].is_null(), "no failure is made up: {json}");

    let decision = crate::router::preview_route(router.decide_with(&Target::new("example.com", 443), &crate::rule::ConnInfo::default())).await.unwrap();
    assert_eq!(decision.outbound, "DIRECT");
    assert_eq!(skip_reason(Some(&decision), "DIRECT", None, Some("Bad")), None, "another node than the failed one");
    assert_eq!(skip_reason(Some(&decision), "Bad", None, Some("Bad")), Some(("exit_failed", None)));
    assert_eq!(skip_reason(Some(&decision), "Bad", None, None), None, "exit checks pass no failed exit");
    // VM round 22: the failed exit comes before the guard's refusal of the same node.
    let refused = crate::router::preview_route(router.decide_with(&Target::new("chatgpt.com", 443), &crate::rule::ConnInfo::default())).await.unwrap();
    assert_eq!(refused.outbound, "REJECT");
    assert_eq!(skip_reason(Some(&refused), "REJECT", router.preview_leaf(&refused.policy).as_deref(), Some("Bad")), Some(("exit_failed", None)));
    assert_eq!(skip_reason(Some(&refused), "REJECT", router.preview_leaf(&refused.policy).as_deref(), Some("Other")).map(|s| s.0), Some("guard_refused"));
}

/// VM round 22: the skips come before the cache. A cached timeout through the node that is now
/// the failed exit is not served as current, a guard's refusal is reported even with an older
/// answer cached, and offline nothing cached is served.
#[tokio::test]
async fn k3_skips_come_before_a_cached_answer() {
    let mut router = router("[Proxy]\nBad = trojan, 203.0.113.3, 443, password=x\n[Proxy Group]\nAI = select, Bad\n\
        [Egress Guard]\nchatgpt = domains=chatgpt.com, expect-ip=198.51.100.0/28\n[Rule]\nDOMAIN-SUFFIX,chatgpt.com,AI\nFINAL,AI\n");
    router.set_guard_probe(std::sync::Arc::new(|_, _| Box::pin(async { Ok("203.0.113.200".parse().unwrap()) })));
    let checker = Checker::default();
    let cache = |probe: &Probe| {
        let mut old = CheckResult::empty(probe);
        old.status = Status::Timeout;
        old.checked_at = Some(1);
        old.route = Some(Route { rule: "FINAL".into(), policy: "AI".into(), outbound: "Bad".into(), path: vec![] });
        old.evidence.failure_code = Some(Code::Timeout);
        checker.entries.lock().insert(probe.key.clone(), Entry { started: Instant::now(), result: Arc::new(tokio::sync::Mutex::new(old)) });
    };
    // Guarded: the refusal, not the cached timeout.
    let chatgpt = input("ChatGPT");
    cache(&chatgpt);
    let json = serde_json::to_value(checker.check(&router, input("ChatGPT"), None).await).unwrap();
    assert_eq!(json["skipped"], "guard_refused", "{json}");
    // Unguarded, cached through the node that has since failed: skipped, the old timeout not served.
    let other = input("example.com");
    cache(&other);
    let cached = checker.entries.lock().get(&other.key).unwrap().result.clone();
    let cached = cached.lock().await.clone();
    let served = stale_through_failed_exit(&cached, Some("Bad")).expect("not served as current");
    let json = serde_json::to_value(&served).unwrap();
    assert_eq!((json["skipped"].as_str(), json["status"].as_str()), (Some("exit_failed"), Some("unavailable")), "{json}");
    assert!(json["evidence"]["failure_code"].is_null() && json["checked_at"].is_null(), "{json}");
    assert!(stale_through_failed_exit(&cached, Some("Other")).is_none());
    assert!(stale_through_failed_exit(&cached, None).is_none());
    // Offline: skipped before the cache.
    let json = serde_json::to_value(crate::netstate::with_network_down(checker.check(&router, input("example.com"), None)).await).unwrap();
    assert_eq!(json["skipped"], "network_not_ready", "{json}");
}
