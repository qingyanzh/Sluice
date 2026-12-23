use super::*;
use tokio::net::TcpListener;

#[tokio::test]
async fn missing_endpoint_identifiers_return_not_found_without_panicking() {
    let cfg = crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
    let core = Reloader::start(crate::router::Router::new(&cfg).unwrap(), &cfg, "/tmp/sluice-api-missing-id.conf");
    for (method, path) in [
        ("POST", "/v1/scripts/enabled?enabled=true"),
        ("POST", "/v1/scripts/run"),
        ("POST", "/v1/scripts//enabled?enabled=true"),
        ("POST", "/v1/scripts//run"),
        ("GET", "/v1/connections/http"),
        ("GET", "/v1/connections//http"),
    ] {
        let (mut client, server) = tokio::io::duplex(4096);
        let serving = tokio::spawn(handle_stream(server, core.clone(), Arc::new("token".into()), 6170));
        client.write_all(format!("{method} {path} HTTP/1.1\r\nHost: localhost:6170\r\nAuthorization: Bearer token\r\n\r\n").as_bytes()).await.unwrap();
        let mut response = String::new();
        client.read_to_string(&mut response).await.unwrap();
        serving.await.unwrap().unwrap();
        assert!(response.starts_with("HTTP/1.1 404"), "{path}: {response}");
    }
}

#[test]
fn shared_json_quoting_roundtrips_all_controls_and_unicode() {
    let value: String = (0..32).map(char::from).chain("\"\\雪🦀".chars()).collect();
    let decoded: String = serde_json::from_str(&json_str(&value)).unwrap();
    assert_eq!(decoded, value);
}

#[tokio::test]
async fn recent_and_active_connections_share_byte_counts() {
    let cfg = crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
    let router = crate::router::Router::new(&cfg).unwrap();
    let ctx = ConnInfo::default().with_process("api-byte-test");
    let target = Target::parse_authority("api-byte-test.example:443", 443).unwrap();
    let decision = router.decide_logged(&target, &ctx).await.unwrap();
    let meta = crate::live::ConnMeta { network: "tcp", target: target.to_string(), traffic: decision.traffic, ..Default::default() };
    let (a, mut peer) = tokio::io::duplex(64);
    let mut stream = crate::stats::counted_live(Box::new(a), meta);
    stream.write_all(b"request").await.unwrap();
    peer.write_all(b"response").await.unwrap();
    let mut buf = [0; 8];
    stream.read_exact(&mut buf).await.unwrap();
    let live = crate::live::active().into_iter().find(|c| c.meta.target == target.to_string()).unwrap();
    let active: serde_json::Value = serde_json::from_str(&crate::live::conn_json(&live)).unwrap();
    assert_eq!((active["up"].as_u64(), active["down"].as_u64()), (Some(7), Some(8)));
    let check_recent = || {
        let recent: serde_json::Value = serde_json::from_str(&recent_connections_json()).unwrap();
        let record = recent.as_array().unwrap().iter().find(|c| c["target"] == target.to_string()).unwrap();
        assert_eq!((record["up"].as_u64(), record["down"].as_u64()), (Some(7), Some(8)));
        assert_eq!(record["process"], "api-byte-test");
        assert_eq!(record["policy"], "DIRECT");
        assert!(record.get("time_ms").is_some());
    };
    check_recent();
    // The sampler's rates reach both lists while it is open, and neither once it ended.
    live.meta.traffic.rate_down.store(2_100_000, std::sync::atomic::Ordering::Relaxed);
    live.meta.traffic.rate_up.store(12_000, std::sync::atomic::Ordering::Relaxed);
    let rates = |json: &serde_json::Value| (json["rate_up"].as_u64(), json["rate_down"].as_u64());
    let record = || -> serde_json::Value {
        let recent: serde_json::Value = serde_json::from_str(&recent_connections_json()).unwrap();
        recent.as_array().unwrap().iter().find(|c| c["target"] == target.to_string()).unwrap().clone()
    };
    assert_eq!(rates(&record()), (Some(12_000), Some(2_100_000)));
    let active: serde_json::Value = serde_json::from_str(&crate::live::conn_json(&live)).unwrap();
    assert_eq!(rates(&active), (Some(12_000), Some(2_100_000)));
    drop(stream);
    assert!(!crate::live::active().iter().any(|c| c.id == live.id));
    check_recent();
    assert!(record()["rate_up"].is_null() && record()["rate_down"].is_null(), "an ended request has no speed");
}

#[tokio::test]
async fn policy_test_results_include_errors() {
    let cfg = crate::config::Config::parse("[Proxy Group]\nG = select, REJECT\n[Rule]\nFINAL,G\n").unwrap();
    let router = Arc::new(crate::router::Router::new(&cfg).unwrap());
    let results = router.check_group("G", crate::stats::node_tests::Source::Api).await.unwrap();
    let body: serde_json::Value = serde_json::from_str(&health_result_json(&results[0].0, &results[0].1)).unwrap();
    assert_eq!(
        body,
        serde_json::json!({"name":"REJECT", "ok":false, "connect_ms":null, "first_response_ms":null, "rtt_ms":null,
        "rtt_unavailable":null, "latency_ms":null, "error":"rejected"})
    );
    let readings = crate::router::Readings { connect_ms: 1, first_response_ms: 3, rtt_ms: None, rtt_unavailable: Some("closed".into()) };
    let success = crate::router::HealthCheck { readings: Some(readings), error: None };
    let body: serde_json::Value = serde_json::from_str(&health_result_json("healthy", &success)).unwrap();
    assert_eq!(
        body,
        serde_json::json!({"name":"healthy", "ok":true, "connect_ms":1, "first_response_ms":3, "rtt_ms":null,
        "rtt_unavailable":"closed", "latency_ms":3, "error":null})
    );
    let failure = crate::router::HealthCheck { readings: None, error: Some("TLS: \"bad signature\"\n雪".into()) };
    let body: serde_json::Value = serde_json::from_str(&health_result_json("failed", &failure)).unwrap();
    assert_eq!(body["error"], "TLS: \"bad signature\"\n雪");
}

#[tokio::test]
async fn policy_stream_sends_fast_result_before_the_slow_probe_and_completion() {
    use tokio::io::{AsyncBufReadExt, BufReader};
    let target = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = target.local_addr().unwrap();
    let (release, wait) = tokio::sync::oneshot::channel();
    let responder = tokio::spawn(async move {
        let (mut socket, _) = target.accept().await.unwrap();
        let mut request = [0; 1024];
        assert!(socket.read(&mut request).await.unwrap() > 0);
        wait.await.unwrap();
        socket.write_all(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n").await.unwrap();
    });
    let cfg = crate::config::Config::parse(&format!("[Proxy Group]\nG = select, DIRECT, REJECT, url=http://{address}/check\n[Rule]\nFINAL,G\n")).unwrap();
    let reloader = Reloader::start(crate::router::Router::new(&cfg).unwrap(), &cfg, "unused.conf");
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        handle(socket, reloader, Arc::new("test-token".into())).await.unwrap();
    });
    let mut client = TcpStream::connect(address).await.unwrap();
    client.write_all(b"POST /v1/policies/G/test?stream=1 HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer test-token\r\n\r\n").await.unwrap();
    let mut reader = BufReader::new(client);
    loop {
        let mut line = String::new();
        tokio::time::timeout(std::time::Duration::from_secs(2), reader.read_line(&mut line)).await.unwrap().unwrap();
        if line == "\r\n" {
            break;
        }
    }
    let mut line = String::new();
    tokio::time::timeout(std::time::Duration::from_secs(2), reader.read_line(&mut line)).await.unwrap().unwrap();
    let first: serde_json::Value = serde_json::from_str(&line).unwrap();
    assert_eq!(first["kind"], "result");
    assert_eq!(first["name"], "REJECT");
    assert_eq!((first["done"].as_u64(), first["total"].as_u64()), (Some(1), Some(2)), "Each frame says how far the group is");
    assert_eq!(first["error"], "rejected");
    assert!(!server.is_finished(), "The response must stream before the group is complete");
    release.send(()).unwrap();
    let mut remaining = String::new();
    reader.read_to_string(&mut remaining).await.unwrap();
    let frames = remaining.lines().map(|line| serde_json::from_str::<serde_json::Value>(line).unwrap()).collect::<Vec<_>>();
    assert_eq!(frames[0]["name"], "DIRECT");
    assert_eq!((frames[0]["done"].as_u64(), frames[0]["total"].as_u64()), (Some(2), Some(2)));
    assert_eq!(frames[1]["kind"], "complete");
    assert_eq!(frames[1]["results"].as_array().unwrap().len(), 2);
    responder.await.unwrap();
    server.await.unwrap();
}

#[tokio::test]
async fn node_history_lists_every_test_with_who_asked() {
    let cfg = crate::config::Config::parse("[Proxy Group]\nG = select, REJECT\n[Rule]\nFINAL,G\n").unwrap();
    let reloader = Reloader::start(crate::router::Router::new(&cfg).unwrap(), &cfg, "unused.conf");
    let ask = |request: &'static str| {
        let reloader = reloader.clone();
        async move {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = listener.local_addr().unwrap();
            let server = tokio::spawn(async move {
                let (socket, _) = listener.accept().await.unwrap();
                handle(socket, reloader, Arc::new("t".into())).await.unwrap();
            });
            let mut client = TcpStream::connect(address).await.unwrap();
            client.write_all(format!("{request} HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer t\r\n\r\n").as_bytes()).await.unwrap();
            let mut response = String::new();
            client.read_to_string(&mut response).await.unwrap();
            server.await.unwrap();
            serde_json::from_str::<serde_json::Value>(response.split_once("\r\n\r\n").unwrap().1).unwrap()
        }
    };
    let test = ask("POST /v1/nodes/REJECT/test?source=manual").await;
    assert_eq!(
        (test["ok"].clone(), test["rtt_ms"].clone(), test["first_response_ms"].clone()),
        (false.into(), serde_json::Value::Null, serde_json::Value::Null)
    );
    ask("POST /v1/policies/G/test").await;
    let policies = ask("GET /v1/policies").await;
    assert_eq!(policies[0]["options"][0]["latency_ms"], -1, "a failure keeps its old -1");
    assert_eq!(policies[0]["latency_metric"], serde_json::Value::Null);
    let history = ask("GET /v1/nodes/history?node=REJECT").await;
    let records = history["records"].as_array().unwrap();
    assert_eq!(records.iter().map(|r| r["source"].as_str().unwrap()).collect::<Vec<_>>(), ["manual", "api"]);
    assert!(records.iter().all(|r| r["ok"] == false && r["error"].as_str().is_some_and(|e| e.contains("rejected"))));
    assert_eq!(history["retention_ms"], crate::stats::node_tests::RETENTION_MS);
    // By the hour: the same two tests, counted. (Two hours only if the clock turned between them.)
    let folded = ask("GET /v1/nodes/history?by=hour").await;
    let hours = folded["hours"].as_array().unwrap();
    assert!(folded["records"].as_array().unwrap().is_empty());
    assert!(hours.iter().all(|h| h["node"] == "REJECT" && h["hour_ms"].as_u64().unwrap() % 3_600_000 == 0));
    let sum = |key: &str| hours.iter().map(|h| h[key].as_u64().unwrap()).sum::<u64>();
    assert_eq!((sum("tests"), sum("failures"), sum("rtt_count")), (2, 2, 0));
    assert!(ask("GET /v1/nodes/history?node=other").await["records"].as_array().unwrap().is_empty());
}

#[tokio::test]
async fn subscriptions_endpoint_exposes_metadata_additively() {
    let cfg = crate::config::Config {
        subscriptions: vec![crate::subscription::SubscriptionInfo {
            skipped: Vec::new(),
            group: "Airport".into(),
            url: "http://127.0.0.1/sub".into(),
            metadata: crate::ruleset::FetchMetadata {
                upload: Some(10),
                download: Some(20),
                total: Some(100),
                expire: Some(1800000000),
                update_interval_hours: Some(6),
                last_fetch: Some(1700000000),
            },
            last_error: Some(crate::problem::Failure::new(crate::problem::Code::FetchDenied, "HTTP 403: 禁止访问")),
            node_count: 2,
            notices: vec![],
            nodes: vec![],
            groups: vec![],
            rules: None,
            change: None,
            template: None,
        }],
        ..crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap()
    };
    let reloader = Reloader::start(crate::router::Router::new(&cfg).unwrap(), &cfg, "unused.conf");
    for path in ["/v1/subscriptions", "/v1/policies"] {
        let (mut client, socket) = tokio::io::duplex(64 * 1024);
        let reloader = reloader.clone();
        let server = tokio::spawn(async move {
            handle_stream(socket, reloader, Arc::new("test-token".into()), 6170).await.unwrap();
        });
        client.write_all(format!("GET {path} HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer test-token\r\n\r\n").as_bytes()).await.unwrap();
        let mut raw = String::new();
        client.read_to_string(&mut raw).await.unwrap();
        server.await.unwrap();
        assert!(raw.starts_with("HTTP/1.1 200 OK"));
        let body: serde_json::Value = serde_json::from_str(raw.split_once("\r\n\r\n").unwrap().1).unwrap();
        if path == "/v1/subscriptions" {
            assert_eq!(
                body,
                serde_json::json!([{"group":"Airport", "url":"http://127.0.0.1/sub", "upload":10, "download":20, "total":100, "expire":1800000000, "update_interval_hours":6, "last_fetch":1700000000, "last_error":"HTTP 403: 禁止访问", "node_count":2, "notices":[], "change":null}])
            );
        } else {
            assert_eq!(body, serde_json::json!([]));
        }
    }
    // Without the token nothing is read.
    let (mut client, socket) = tokio::io::duplex(64 * 1024);
    let server = tokio::spawn(async move {
        handle_stream(socket, reloader, Arc::new("test-token".into()), 6170).await.unwrap();
    });
    client.write_all(b"GET /v1/subscriptions HTTP/1.1\r\nHost: localhost\r\n\r\n").await.unwrap();
    let mut raw = String::new();
    client.read_to_string(&mut raw).await.unwrap();
    server.await.unwrap();
    assert!(raw.starts_with("HTTP/1.1 401") && !raw.contains("/sub"), "{raw}");
}

#[test]
fn decode() {
    assert_eq!(percent_decode("%E9%A6%99%E6%B8%AF+SS"), "香港 SS");
    assert_eq!(percent_decode("a%2"), "a%2");
    assert_eq!(query_param("x=1&select=JP%20Node", "select").as_deref(), Some("JP Node"));
    assert!(!authorized("POST /v1/shutdown HTTP/1.1\r\n\r\n", "secret"));
    assert!(!authorized("POST /v1/shutdown HTTP/1.1\r\nAuthorization: Bearer wrong\r\n\r\n", "secret"));
    assert!(authorized("POST /v1/shutdown HTTP/1.1\r\naUtHoRiZaTiOn: Bearer secret\r\n\r\n", "secret"));
}

#[tokio::test]
async fn global_endpoint_validates_and_selects_without_changing_rule_groups() {
    let cfg = crate::config::Config::parse("[Proxy]\nHK Node = ss, 127.0.0.1, 9, encrypt-method=aes-256-gcm, password=fixture\n[Proxy Group]\nProxy = select, HK Node, DIRECT\n[Rule]\nFINAL,Proxy\n").unwrap();
    let reloader = Reloader::start(crate::router::Router::new(&cfg).unwrap(), &cfg, "unused.conf");
    for (method, path, expected_status, expected_selected) in [
        ("GET", "/v1/global", "200 OK", Some("Proxy")),
        ("POST", "/v1/global?select=HK%20Node", "200 OK", Some("HK Node")),
        ("POST", "/v1/global?select=DIRECT", "200 OK", Some("DIRECT")),
        ("POST", "/v1/global?select=Missing", "400 Bad Request", None),
        ("POST", "/v1/global", "400 Bad Request", None),
        ("GET", "/v1/global", "200 OK", Some("DIRECT")),
    ] {
        let (mut client, socket) = tokio::io::duplex(64 * 1024);
        let owner = reloader.clone();
        let server = tokio::spawn(async move {
            handle_stream(socket, owner, Arc::new("test-token".into()), 6170).await.unwrap();
        });
        client.write_all(format!("{method} {path} HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer test-token\r\n\r\n").as_bytes()).await.unwrap();
        let mut raw = String::new();
        client.read_to_string(&mut raw).await.unwrap();
        server.await.unwrap();
        assert!(raw.starts_with(&format!("HTTP/1.1 {expected_status}")), "{raw}");
        let body: serde_json::Value = serde_json::from_str(raw.split_once("\r\n\r\n").unwrap().1).unwrap();
        if let Some(selected) = expected_selected {
            assert_eq!(body["selected"], selected);
        } else {
            assert!(body["error"].is_string());
        }
    }
    assert_eq!(reloader.handle.current().groups()[0].selected, "HK Node");
}

#[test]
fn body_previews_are_decompressed_when_possible_and_say_what_they_are() {
    use base64::Engine;
    use std::io::Write;
    let text = |json: &str| {
        let value: serde_json::Value = serde_json::from_str(json).unwrap();
        let bytes = base64::engine::general_purpose::STANDARD.decode(value["base64"].as_str().unwrap()).unwrap();
        (value.clone(), bytes)
    };
    let plain = crate::conns::BodyPreview { bytes: b"{\"ok\":true}".to_vec(), total: 11, ..Default::default() };
    let (value, bytes) = text(&body_preview_json(&plain, &[("content-type".into(), "application/json".into())]));
    assert_eq!(bytes, b"{\"ok\":true}");
    assert_eq!((value["size"].as_u64(), value["truncated"].as_bool(), value["decoded"].as_bool()), (Some(11), Some(false), Some(false)));
    assert!(value["encoding"].is_null());

    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    // Varied enough that half of the compressed stream still holds whole blocks.
    let original = (0..6000).map(|i| format!("你好 {}", i * 7919 % 10007)).collect::<Vec<_>>().join(",");
    encoder.write_all(original.as_bytes()).unwrap();
    let gz = encoder.finish().unwrap();
    let headers = [("Content-Encoding".to_string(), "gzip".to_string())];
    let whole = crate::conns::BodyPreview { total: gz.len() as u64, bytes: gz.clone(), ..Default::default() };
    let (value, bytes) = text(&body_preview_json(&whole, &headers));
    assert_eq!(String::from_utf8(bytes).unwrap(), original);
    assert_eq!((value["decoded"].as_bool(), value["encoding"].as_str()), (Some(true), Some("gzip")));
    // Cut off mid-stream: what decodes is shown and the preview is marked as partial.
    let cut = crate::conns::BodyPreview { total: gz.len() as u64, bytes: gz[..gz.len() / 2].to_vec(), ..Default::default() };
    let (value, bytes) = text(&body_preview_json(&cut, &headers));
    assert!(!bytes.is_empty() && bytes.len() < original.len() && original.as_bytes().starts_with(&bytes));
    assert_eq!(value["truncated"].as_bool(), Some(true));
    // Fully captured, but decoding to more than the preview limit: also partial.
    let mut big = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    big.write_all(&vec![b'a'; MAX_DECODED_PREVIEW + 4096]).unwrap();
    let big = big.finish().unwrap();
    let (value, bytes) = text(&body_preview_json(&crate::conns::BodyPreview { total: big.len() as u64, bytes: big, ..Default::default() }, &headers));
    assert_eq!((bytes.len(), value["truncated"].as_bool()), (MAX_DECODED_PREVIEW, Some(true)));
    // br and zstd, as most sites answer now.
    let br = crate::conns::BodyPreview { bytes: b"\x0b\x02\x80hello\x03".to_vec(), total: 9, ..Default::default() };
    let (value, bytes) = text(&body_preview_json(&br, &[("content-encoding".into(), "br".into())]));
    assert_eq!((bytes, value["decoded"].as_bool()), (b"hello".to_vec(), Some(true)));
    let zstd = ruzstd::encoding::compress_to_vec(&b"hello zstd"[..], ruzstd::encoding::CompressionLevel::Fastest);
    let zstd = crate::conns::BodyPreview { total: zstd.len() as u64, bytes: zstd, ..Default::default() };
    let (value, bytes) = text(&body_preview_json(&zstd, &[("content-encoding".into(), "zstd".into())]));
    assert_eq!((bytes, value["decoded"].as_bool()), (b"hello zstd".to_vec(), Some(true)));
    // An encoding the core does not decode is passed through and named.
    let other = crate::conns::BodyPreview { bytes: vec![0x1b, 0x02, 0x00], total: 3, ..Default::default() };
    let (value, bytes) = text(&body_preview_json(&other, &[("content-encoding".into(), "compress".into())]));
    assert_eq!((bytes, value["decoded"].as_bool(), value["encoding"].as_str()), (vec![0x1b, 0x02, 0x00], Some(false), Some("compress")));
    // Kept, then given up for newer requests: the size stays and the reason is said.
    let gone = crate::conns::BodyPreview { total: 900, dropped: true, ..Default::default() };
    let (value, _) = text(&body_preview_json(&gone, &[]));
    assert_eq!((value["size"].as_u64(), value["dropped"].as_bool()), (Some(900), Some(true)));
}

#[tokio::test]
async fn a_rewrite_test_needs_the_token_and_a_whole_body() {
    let cfg = crate::config::Config::parse("[URL Rewrite]\n^http://a\\.test/ _ reject\n[Rule]\nFINAL,DIRECT\n").unwrap();
    let reloader = Reloader::start(crate::router::Router::new(&cfg).unwrap(), &cfg, "unused.conf");
    let good = r#"{"url":"http://a.test/x"}"#;
    for (token, length, body, expected) in [
        ("wrong", good.len(), good, "401 Unauthorized"),
        ("test-token", good.len(), good, "200 OK"),
        ("test-token", 9, "{\"url\":1}", "400 Bad Request"),
        ("test-token", 17 << 20, good, "413 Payload Too Large"),
    ] {
        let (mut client, socket) = tokio::io::duplex(64 * 1024);
        let owner = reloader.clone();
        let server = tokio::spawn(async move { handle_stream(socket, owner, Arc::new("test-token".into()), 6170).await });
        let head = format!("POST /v1/rewrite/test HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Length: {length}\r\n\r\n");
        client.write_all((head + body).as_bytes()).await.unwrap();
        let mut raw = String::new();
        client.read_to_string(&mut raw).await.unwrap();
        server.await.unwrap().unwrap();
        assert!(raw.starts_with(&format!("HTTP/1.1 {expected}")), "{raw}");
        if expected == "200 OK" {
            let result: serde_json::Value = serde_json::from_str(raw.split_once("\r\n\r\n").unwrap().1).unwrap();
            assert_eq!((&result["answer"]["kind"], &result["steps"][0]["entry"]), (&"reject".into(), &r"^http://a\.test/ _ reject".into()));
        }
    }
}

/// Decrypted headers hold cookies and tokens, so this one GET needs the API token.
#[tokio::test]
async fn http_details_need_the_token_and_report_headers_in_order() {
    let cfg = crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
    let reloader = Reloader::start(crate::router::Router::new(&cfg).unwrap(), &cfg, "unused.conf");
    let id = 8_000_000_123u64;
    crate::conns::attach_http(
        id,
        crate::conns::HttpExchange {
            method: "POST".into(),
            url: "https://api.example.com/v1/items?x=1".into(),
            request_headers: vec![("authorization".into(), "Bearer \"quoted\"".into()), ("accept".into(), "*/*".into())],
            status: Some(201),
            response_headers: vec![("content-type".into(), "application/json".into())],
            duration_ms: Some(42),
            error: None,
            ..Default::default()
        },
    );
    for (path, token, expected) in [
        (format!("/v1/connections/{id}/http"), None, "401 Unauthorized"),
        (format!("/v1/connections/{id}/http"), Some("wrong"), "401 Unauthorized"),
        (format!("/v1/connections/{id}/http"), Some("test-token"), "200 OK"),
        // An id the process-wide counter never issues: id 1 may be another test's MITM
        // connection with an exchange recorded (this failed at random in full runs).
        (format!("/v1/connections/{}/http", u64::MAX - 7), Some("test-token"), "404 Not Found"),
        ("/v1/connections/abc/http".to_string(), Some("test-token"), "404 Not Found"),
    ] {
        let (mut client, socket) = tokio::io::duplex(64 * 1024);
        let owner = reloader.clone();
        let server = tokio::spawn(async move {
            handle_stream(socket, owner, Arc::new("test-token".into()), 6170).await.unwrap();
        });
        let auth = token.map_or(String::new(), |t| format!("Authorization: Bearer {t}\r\n"));
        client.write_all(format!("GET {path} HTTP/1.1\r\nHost: localhost\r\n{auth}\r\n").as_bytes()).await.unwrap();
        let mut raw = String::new();
        client.read_to_string(&mut raw).await.unwrap();
        server.await.unwrap();
        assert!(raw.starts_with(&format!("HTTP/1.1 {expected}")), "{path}: {raw}");
        if expected == "200 OK" {
            let body: serde_json::Value = serde_json::from_str(raw.split_once("\r\n\r\n").unwrap().1).unwrap();
            assert_eq!(body["method"], "POST");
            assert_eq!(body["status"], 201);
            assert_eq!(body["duration_ms"], 42);
            assert_eq!(body["request_headers"][0][0], "authorization");
            assert_eq!(body["request_headers"][0][1], "Bearer \"quoted\"");
            assert_eq!(body["response_headers"][0][1], "application/json");
            assert!(body["error"].is_null());
        }
    }
}

/// The totals name a client without a process by the same fields as a connection's record.
#[test]
fn app_totals_say_whose_nameless_bytes_are() {
    use crate::stats::{app_key, bucket, AppClient, Kind};
    for (client, up) in
        [(AppClient::App("A \"b\""), 1), (AppClient::Internal, 2), (AppClient::Hidden, 3), (AppClient::Device("192.0.2.7"), 4), (AppClient::Unknown, 5)]
    {
        bucket(Kind::App, &app_key(&client, "AppJson", "P")).add(up, 0);
    }
    let all: Vec<serde_json::Value> = serde_json::from_str(&app_totals_json()).unwrap();
    let mut mine: Vec<_> = all.into_iter().filter(|a| a["outbound"] == "AppJson").collect();
    mine.sort_by_key(|a| a["up"].as_u64());
    let told: Vec<_> = mine.iter().map(|a| serde_json::json!([a["process"], a["internal"], a["hidden_owner"], a["src"]])).collect();
    assert_eq!(
        serde_json::json!(told),
        serde_json::json!([
            ["A \"b\"", false, false, null],
            [null, true, false, null],
            [null, false, true, null],
            [null, false, false, "192.0.2.7"],
            [null, false, false, null]
        ])
    );
}
