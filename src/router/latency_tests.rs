//! The three readings of a node test, what happens when the connection cannot be reused, the
//! group parameter that picks a reading, and the record every test leaves. Fixtures are in-memory
//! streams on tokio's paused clock, so every boundary is exact.
use super::*;
use crate::config::LatencyMetric;
use crate::stats::node_tests::Source;
use tokio::io::DuplexStream;

const URL: &str = "http://fixture.test/check";

fn router(text: &str) -> Router {
    Router::new(&Config::parse(text).unwrap()).unwrap()
}

/// A router whose next DIRECT stream is the client side of a pipe, opened after `open`.
fn with_stream(open: Duration) -> (Router, DuplexStream) {
    let r = router("[Rule]\nFINAL,DIRECT\n");
    let (client, server) = tokio::io::duplex(64 * 1024);
    *r.test_streams.lock() = Some([("DIRECT".to_string(), Box::new(client) as BoxStream)].into());
    r.test_open_delays.lock().push_back(open);
    (r, server)
}

/// Reads one request head from the fixture's side.
async fn request(server: &mut DuplexStream) -> Option<String> {
    let mut head = Vec::new();
    let mut byte = [0u8; 1];
    while !head.ends_with(b"\r\n\r\n") {
        if server.read(&mut byte).await.ok()? == 0 {
            return None;
        }
        head.push(byte[0]);
    }
    Some(String::from_utf8(head).unwrap())
}

/// A server that answers the first request after `first` and the second after `second`.
fn answering(
    mut server: DuplexStream,
    first: Duration,
    first_reply: &'static str,
    second: Option<(Duration, &'static str)>,
) -> tokio::task::JoinHandle<Vec<String>> {
    tokio::spawn(async move {
        let mut seen = Vec::new();
        seen.push(request(&mut server).await.unwrap());
        tokio::time::sleep(first).await;
        server.write_all(first_reply.as_bytes()).await.unwrap();
        if let Some((delay, reply)) = second {
            if let Some(head) = request(&mut server).await {
                seen.push(head);
                tokio::time::sleep(delay).await;
                server.write_all(reply.as_bytes()).await.unwrap();
            }
        }
        // Holds the pipe open until the client is done.
        let mut rest = Vec::new();
        let _ = server.read_to_end(&mut rest).await;
        seen
    })
}

#[tokio::test(start_paused = true)]
async fn each_reading_ends_at_its_own_boundary() {
    let (r, server) = with_stream(Duration::from_millis(20));
    let fixture = answering(
        server,
        Duration::from_millis(30),
        "HTTP/1.1 204 No Content\r\n\r\n",
        Some((Duration::from_millis(7), "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")),
    );
    let test = r.test_node("DIRECT", URL, PROBE_TIMEOUT, Source::Manual).await.unwrap();
    assert_eq!(test.readings, Readings { connect_ms: 20, first_response_ms: 50, rtt_ms: Some(7), rtt_unavailable: None });
    assert_eq!(test.status, 204);
    let requests = fixture.await.unwrap();
    assert_eq!(requests.len(), 2, "the round trip is a second request on the same connection");
    assert!(!requests[0].to_ascii_lowercase().contains("connection: close"), "the first request keeps the connection: {}", requests[0]);
    assert!(requests[1].contains("HEAD /check HTTP/1.1"));
    // What groups keep and what the history holds are the same three readings.
    assert_eq!(r.latency.read()["DIRECT"].readings, Some(test.readings.clone()));
    let records = r.test_history().query(&[], 0).records;
    assert_eq!(records.len(), 1);
    let record = &records[0];
    assert_eq!((record.source, record.ok, record.connect_ms, record.first_response_ms, record.rtt_ms), (Source::Manual, true, Some(20), Some(50), Some(7)));
    assert_eq!(record.test_url, URL);
    assert_eq!(record.outbound.as_deref(), Some("DIRECT"));
}

/// Name, first reply, second reply (after a delay), the reason given.
type Case = (&'static str, &'static str, Option<(Duration, &'static str)>, &'static str);

#[tokio::test(start_paused = true)]
async fn a_connection_that_cannot_be_reused_has_no_round_trip_and_says_why() {
    let ok = "HTTP/1.1 204 No Content\r\n\r\n";
    let cases: [Case; 6] = [
        ("Connection: close", "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n", None, "Connection: close"),
        ("HTTP/1.0", "HTTP/1.0 204 No Content\r\n\r\n", None, "HTTP/1.0 without keep-alive"),
        ("closed after the first", ok, None, "closed the connection"),
        ("second refused", ok, Some((Duration::ZERO, "HTTP/1.1 503 Busy\r\n\r\n")), "answered HTTP 503"),
        // Budget: twice the 15 ms first response, at least 500 ms; never the 10 s timeout.
        ("second never answered", ok, Some((Duration::from_secs(60), ok)), "took longer than 500ms"),
        ("body after a HEAD response", "HTTP/1.1 204 No Content\r\n\r\nstray", None, "more than the response head"),
    ];
    for (case, first_reply, second, reason) in cases {
        let (r, mut server) = with_stream(Duration::from_millis(5));
        let fixture = if case == "closed after the first" {
            tokio::spawn(async move {
                request(&mut server).await.unwrap();
                tokio::time::sleep(Duration::from_millis(10)).await;
                server.write_all(first_reply.as_bytes()).await.unwrap();
                drop(server);
                Vec::new()
            })
        } else {
            answering(server, Duration::from_millis(10), first_reply, second)
        };
        let test = r.test_node("DIRECT", URL, PROBE_TIMEOUT, Source::Background).await.unwrap_or_else(|e| panic!("{case}: {e:#}"));
        assert_eq!((test.readings.connect_ms, test.readings.first_response_ms, test.readings.rtt_ms), (5, 15, None), "{case}");
        let why = test.readings.rtt_unavailable.clone().unwrap_or_default();
        assert!(why.contains(reason), "{case}: {why}");
        let record = r.test_history().query(&[], 0).records.pop().unwrap();
        assert!(record.ok && record.rtt_ms.is_none() && record.rtt_unavailable.as_deref() == Some(why.as_str()), "{case}");
        fixture.abort();
    }
}

#[tokio::test(start_paused = true)]
async fn failures_and_timeouts_rest_on_the_first_request_and_each_is_recorded() {
    // Never answered: a timeout in the phase it stopped in, as before.
    let (r, mut server) = with_stream(Duration::ZERO);
    let silent = tokio::spawn(async move {
        request(&mut server).await;
        tokio::time::sleep(Duration::from_secs(3600)).await;
        drop(server);
    });
    let error = r.test_node("DIRECT", URL, Duration::from_millis(500), Source::Api).await.err().unwrap().to_string();
    assert!(error.contains("timed out after 500ms while waiting for HTTP response"), "{error}");
    silent.abort();
    // An error status fails the test whatever a second request would say.
    *r.test_streams.lock() = Some(
        std::iter::repeat_with(|| {
            let (client, mut server) = tokio::io::duplex(4096);
            tokio::spawn(async move {
                request(&mut server).await;
                server.write_all(b"HTTP/1.1 502 Bad Gateway\r\n\r\n").await.unwrap();
                let _ = server.read_to_end(&mut Vec::new()).await;
            });
            ("DIRECT".to_string(), Box::new(client) as BoxStream)
        })
        .take(2)
        .collect(),
    );
    for _ in 0..2 {
        let error = r.test_node("DIRECT", URL, PROBE_TIMEOUT, Source::Api).await.err().unwrap().to_string();
        assert!(error.contains("HTTP 502"), "{error}");
    }
    assert!(!r.latency.read()["DIRECT"].passed());
    let records = r.test_history().query(&["DIRECT".into()], 0).records;
    assert_eq!(records.len(), 3, "a timeout and two equal failures in a row are three records");
    assert!(records.iter().all(|r| !r.ok && r.connect_ms.is_none() && r.first_response_ms.is_none() && r.rtt_ms.is_none()));
    assert!(records[0].error.as_deref().unwrap().contains("timed out"));
    assert_eq!(records[1].error, records[2].error);
}

#[tokio::test(start_paused = true)]
async fn equal_readings_in_a_row_are_each_recorded_whoever_asked() {
    let r = router("[Rule]\nFINAL,DIRECT\n");
    let sources = [Source::Manual, Source::Background, Source::Script, Source::Api, Source::Cli];
    let mut queue = std::collections::VecDeque::new();
    for _ in sources {
        let (client, server) = tokio::io::duplex(4096);
        answering(server, Duration::from_millis(40), "HTTP/1.1 204 No Content\r\n\r\n", Some((Duration::from_millis(9), "HTTP/1.1 204 No Content\r\n\r\n")));
        queue.push_back(("DIRECT".to_string(), Box::new(client) as BoxStream));
    }
    *r.test_streams.lock() = Some(queue);
    for source in sources {
        r.test_node("DIRECT", URL, PROBE_TIMEOUT, source).await.unwrap();
    }
    let records = r.test_history().query(&[], 0).records;
    assert_eq!(records.iter().map(|r| r.source).collect::<Vec<_>>(), sources);
    assert!(records.iter().all(|r| (r.connect_ms, r.first_response_ms, r.rtt_ms) == (Some(0), Some(40), Some(9))));
}

#[test]
fn reuse_follows_the_response_head() {
    assert_eq!(health::reuse_refusal("HTTP/1.1 204 No Content\r\nServer: x"), None);
    assert!(health::reuse_refusal("HTTP/1.1 204 No Content\r\nconnection: Upgrade, Close").is_some());
    assert_eq!(health::reuse_refusal("HTTP/1.0 204 No Content\r\nConnection: keep-alive"), None);
    assert!(health::reuse_refusal("HTTP/1.0 204 No Content").is_some());
}

fn passed(connect: u64, first: u64, rtt: Option<u64>) -> HealthCheck {
    HealthCheck {
        readings: Some(Readings { connect_ms: connect, first_response_ms: first, rtt_ms: rtt, rtt_unavailable: rtt.is_none().then(|| "closed".into()) }),
        error: None,
    }
}

fn failed() -> HealthCheck {
    HealthCheck { readings: None, error: Some("refused".into()) }
}

#[test]
fn url_test_compares_the_chosen_reading_with_tolerance_in_that_reading() {
    use health::{url_test_metric, url_test_pick};
    let options = ["A", "B", "C"].map(String::from);
    // A: near but slow to set up; B: quick to set up, far; C: down.
    let results = [passed(300, 420, Some(50)), passed(60, 200, Some(90)), failed()];
    let pick = |current: &str, tolerance, metric| url_test_pick(&options, &results, current, tolerance, url_test_metric(metric, &results));
    assert_eq!(pick("C", 0, LatencyMetric::Rtt).as_deref(), Some("A"));
    assert_eq!(pick("C", 0, LatencyMetric::FirstResponse).as_deref(), Some("B"));
    // From B, A is 40 ms better in round trips: enough only when the tolerance is less.
    assert_eq!(pick("B", 39, LatencyMetric::Rtt).as_deref(), Some("A"));
    assert_eq!(pick("B", 40, LatencyMetric::Rtt), None);
    // The same tolerance in first responses keeps B.
    assert_eq!(pick("B", 39, LatencyMetric::FirstResponse), None);
}

#[test]
fn a_current_option_without_a_round_trip_stays_and_few_round_trips_mean_first_responses() {
    use health::{url_test_metric, url_test_pick};
    let options = ["A", "B", "C"].map(String::from);
    // A, the current one, passed but got no round trip this round: it stays, whatever B's.
    let results = [passed(10, 100, None), passed(50, 300, Some(20)), passed(40, 250, Some(80))];
    assert_eq!(url_test_metric(LatencyMetric::Rtt, &results), LatencyMetric::Rtt, "two of three passed options have one");
    assert_eq!(url_test_pick(&options, &results, "A", 0, LatencyMetric::Rtt), None);
    // A current option that failed gives way to the best compared one.
    let down = [failed(), passed(50, 300, Some(20)), passed(40, 250, Some(80))];
    assert_eq!(url_test_pick(&options, &down, "A", 0, LatencyMetric::Rtt).as_deref(), Some("B"));
    // Fewer than half of the passed options have a round trip: the whole group compares first
    // responses, so the quick ones without a round trip are not left out.
    let few = [passed(10, 100, None), passed(50, 300, Some(20)), passed(40, 250, None)];
    let metric = url_test_metric(LatencyMetric::Rtt, &few);
    assert_eq!(metric, LatencyMetric::FirstResponse);
    assert_eq!(url_test_pick(&options, &few, "B", 50, metric).as_deref(), Some("A"));
    let none = [passed(10, 100, None), passed(50, 300, None), failed()];
    assert_eq!(url_test_metric(LatencyMetric::Rtt, &none), LatencyMetric::FirstResponse, "none at all: never a mix");
    assert_eq!(url_test_metric(LatencyMetric::Rtt, &[failed(), failed()]), LatencyMetric::FirstResponse);
}

#[tokio::test(start_paused = true)]
async fn a_url_test_group_selects_by_its_parameter() {
    // Quick opens its tunnel and answers first sooner; Near has the shorter round trip.
    // A tolerance written without a reading is in first responses (`LEGACY_TOLERANCE_METRIC`).
    for (metric, expected) in [(", latency-metric=rtt", "Near"), ("", "Quick"), (", latency-metric=first-response", "Quick")] {
        let r = Arc::new(router(&format!(
            "[Proxy Group]\nNear = select, DIRECT\nQuick = select, DIRECT\nAuto = url-test, Quick, Near, url={URL}, tolerance=0{metric}\n[Rule]\nFINAL,Auto\n"
        )));
        // Starts from the other option, so the expected one is a switch.
        r.selected.write().insert("Auto".into(), if expected == "Near" { "Quick" } else { "Near" }.into());
        // One option at a time (concurrency 1), so each takes its own fixture: Quick, then Near.
        let mut queue = std::collections::VecDeque::new();
        for (open, first, rtt) in [(10, 100, 90), (200, 400, 30)] {
            let (client, mut server) = tokio::io::duplex(4096);
            r.test_open_delays.lock().push_back(Duration::from_millis(open));
            tokio::spawn(async move {
                let reply = "HTTP/1.1 204 No Content\r\n\r\n";
                request(&mut server).await.unwrap();
                tokio::time::sleep(Duration::from_millis(first - open)).await;
                server.write_all(reply.as_bytes()).await.unwrap();
                request(&mut server).await.unwrap();
                tokio::time::sleep(Duration::from_millis(rtt)).await;
                server.write_all(reply.as_bytes()).await.unwrap();
                let _ = server.read_to_end(&mut Vec::new()).await;
            });
            queue.push_back(("DIRECT".to_string(), Box::new(client) as BoxStream));
        }
        *r.test_streams.lock() = Some(queue);
        let results = r.check_group_progress("Auto", 1, Source::Manual, |_, _, _| {}).await.unwrap();
        let quick = results[0].1.readings.clone().unwrap();
        assert_eq!((quick.connect_ms, quick.first_response_ms, quick.rtt_ms), (10, 100, Some(90)));
        let group = r.groups().into_iter().find(|g| g.name == "Auto").unwrap();
        assert_eq!(group.selected, expected, "{metric:?}");
        let expected_metric =
            if metric.is_empty() { crate::config::LEGACY_TOLERANCE_METRIC } else { LatencyMetric::parse(metric.rsplit('=').next().unwrap()).unwrap() };
        assert_eq!(group.latency_metric, Some(expected_metric));
    }
}

#[test]
fn the_parameter_parses_defaults_and_belongs_to_url_test_only() {
    let parse = |line: &str| crate::config::parse_group(line);
    let auto = parse("Auto = url-test, A, B").unwrap();
    assert_eq!(auto.kind, GroupKind::UrlTest { tolerance_ms: 100, metric: LatencyMetric::Rtt });
    let first = parse("Auto = url-test, A, B, latency-metric=first-response, tolerance=30").unwrap();
    assert_eq!(first.kind, GroupKind::UrlTest { tolerance_ms: 30, metric: LatencyMetric::FirstResponse });
    assert_eq!(parse(&first.to_line()).unwrap().kind, first.kind);
    assert_eq!(
        parse("Auto = url-test, A, latency-metric=FIRST-RESPONSE").unwrap().kind,
        GroupKind::UrlTest { tolerance_ms: 100, metric: LatencyMetric::FirstResponse }
    );
    assert!(parse("Auto = url-test, A, latency-metric=median").unwrap_err().to_string().contains("rtt or first-response"));
    // Connect time stops at different points for different protocols: never a basis for choosing.
    assert!(parse("Auto = url-test, A, latency-metric=connect").unwrap_err().to_string().contains("not supported"));
    // A tolerance written without a reading was written for first responses (old lines, mihomo).
    let legacy = parse("Auto = url-test, A, tolerance=150").unwrap();
    assert_eq!(legacy.kind, GroupKind::UrlTest { tolerance_ms: 150, metric: crate::config::LEGACY_TOLERANCE_METRIC });
    assert_eq!(crate::config::LEGACY_TOLERANCE_METRIC, LatencyMetric::FirstResponse);
    // Written back, both are named, so the line means the same when read again.
    assert!(auto.to_line().contains("tolerance=100, latency-metric=rtt"), "{}", auto.to_line());
    assert_eq!(parse(&auto.to_line()).unwrap().kind, auto.kind);
    assert_eq!(parse(&legacy.to_line()).unwrap().kind, legacy.kind);
    for kind in ["fallback", "load-balance", "smart", "select"] {
        let error = parse(&format!("G = {kind}, A, latency-metric=rtt")).unwrap_err().to_string();
        assert!(error.contains("requires a url-test group"), "{kind}: {error}");
    }
}

#[tokio::test(start_paused = true)]
async fn a_head_that_stalls_after_the_status_line_passes_without_a_round_trip_quickly() {
    let (r, mut server) = with_stream(Duration::from_millis(5));
    let fixture = tokio::spawn(async move {
        request(&mut server).await.unwrap();
        tokio::time::sleep(Duration::from_millis(20)).await;
        server.write_all(b"HTTP/1.1 204 No Content\r\nServer: slow").await.unwrap();
        tokio::time::sleep(Duration::from_secs(3600)).await;
        drop(server);
    });
    let started = tokio::time::Instant::now();
    let test = r.test_node("DIRECT", URL, PROBE_TIMEOUT, Source::Background).await.unwrap();
    assert_eq!((test.readings.first_response_ms, test.readings.rtt_ms), (25, None));
    assert!(test.readings.rtt_unavailable.unwrap().contains("took longer than 500ms"));
    assert_eq!(started.elapsed(), Duration::from_millis(525), "first response plus the 500 ms floor, not the 10 s timeout");
    fixture.abort();
}

#[tokio::test(start_paused = true)]
async fn a_head_in_pieces_still_gives_a_round_trip_and_late_stray_bytes_only_lose_it() {
    // The head comes in three writes.
    let (r, mut server) = with_stream(Duration::ZERO);
    tokio::spawn(async move {
        request(&mut server).await.unwrap();
        for piece in ["HTTP/1.1 20", "4 No Content\r\nServer: x\r", "\n\r\n"] {
            tokio::time::sleep(Duration::from_millis(10)).await;
            server.write_all(piece.as_bytes()).await.unwrap();
        }
        request(&mut server).await.unwrap();
        tokio::time::sleep(Duration::from_millis(6)).await;
        server.write_all(b"HTTP/1.1 204 No Content\r\n\r\n").await.unwrap();
        let _ = server.read_to_end(&mut Vec::new()).await;
    });
    let test = r.test_node("DIRECT", URL, PROBE_TIMEOUT, Source::Api).await.unwrap();
    // The status line is whole only with the second piece.
    assert_eq!((test.readings.first_response_ms, test.readings.rtt_ms), (20, Some(6)));
    // A body after a HEAD response, arriving only after the head: the second answer is garbage.
    let (r, mut server) = with_stream(Duration::ZERO);
    tokio::spawn(async move {
        request(&mut server).await.unwrap();
        server.write_all(b"HTTP/1.1 204 No Content\r\n\r\n").await.unwrap();
        request(&mut server).await.unwrap();
        server.write_all(b"<html>stray body</html>").await.unwrap();
        let _ = server.read_to_end(&mut Vec::new()).await;
    });
    let test = r.test_node("DIRECT", URL, PROBE_TIMEOUT, Source::Api).await.unwrap();
    assert!(test.readings.rtt_ms.is_none());
    assert!(test.readings.rtt_unavailable.unwrap().contains("second request failed"), "a lost round trip, not a failed test");
}

#[tokio::test(start_paused = true)]
async fn a_group_whose_servers_hold_the_second_request_finishes_in_the_short_budget() {
    let r = Arc::new(router(&format!(
        "[Proxy Group]\nA = select, DIRECT\nB = select, DIRECT\nC = select, DIRECT\nAuto = url-test, A, B, C, url={URL}\n[Rule]\nFINAL,Auto\n"
    )));
    let mut queue = std::collections::VecDeque::new();
    for _ in 0..3 {
        let (client, server) = tokio::io::duplex(4096);
        answering(server, Duration::from_millis(100), "HTTP/1.1 204 No Content\r\n\r\n", Some((Duration::from_secs(3600), "")));
        queue.push_back(("DIRECT".to_string(), Box::new(client) as BoxStream));
    }
    *r.test_streams.lock() = Some(queue);
    let started = tokio::time::Instant::now();
    let results = r.check_group("Auto", Source::Background).await.unwrap();
    assert!(results.iter().all(|(_, h)| h.passed() && h.readings.as_ref().unwrap().rtt_ms.is_none()));
    assert!(started.elapsed() < Duration::from_secs(1), "{:?}, not the 10 s timeout", started.elapsed());
}

#[tokio::test(start_paused = true)]
async fn over_https_connect_time_stops_before_the_target_tls_and_both_requests_share_one_session() {
    let (r, server) = with_stream(Duration::from_millis(10));
    r.test_trust_probe_certificates.store(true, std::sync::atomic::Ordering::Relaxed);
    let fixture = tokio::spawn(async move {
        let cert = rcgen::generate_simple_self_signed(vec!["fixture.test".into()]).unwrap();
        let config = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![cert.cert.der().clone()], rustls::pki_types::PrivateKeyDer::Pkcs8(cert.key_pair.serialize_der().into()))
            .unwrap();
        // The target answers TLS only at 25 ms, after the tunnel opened at 10: that wait belongs
        // to the first response, not to connect time.
        tokio::time::sleep(Duration::from_millis(25)).await;
        let mut tls = tokio_rustls::TlsAcceptor::from(Arc::new(config)).accept(server).await.unwrap();
        let mut heads = Vec::new();
        for (delay, reply) in [(30, "HTTP/1.1 204 No Content\r\n\r\n"), (7, "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")] {
            let mut head = Vec::new();
            let mut byte = [0u8; 1];
            while !head.ends_with(b"\r\n\r\n") {
                tls.read_exact(&mut byte).await.unwrap();
                head.push(byte[0]);
            }
            heads.push(String::from_utf8(head).unwrap());
            tokio::time::sleep(Duration::from_millis(delay)).await;
            tls.write_all(reply.as_bytes()).await.unwrap();
        }
        heads
    });
    let test = r.test_node("DIRECT", "https://fixture.test/check", PROBE_TIMEOUT, Source::Manual).await.unwrap();
    assert_eq!(test.readings.connect_ms, 10, "the tunnel, not the target's TLS");
    assert_eq!(test.readings.first_response_ms, 55, "TLS done at 25, answer 30 later");
    assert_eq!(test.readings.rtt_ms, Some(7));
    // Only one stream was queued: the second request could only have used the same TLS session.
    assert_eq!(fixture.await.unwrap().len(), 2);
}

/// One HTTP exchange as a test target: two HEAD requests on one connection.
async fn serve_target<S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin>(stream: &mut S) {
    for reply in ["HTTP/1.1 204 No Content\r\n\r\n", "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"] {
        let mut head = Vec::new();
        let mut byte = [0u8; 1];
        while !head.ends_with(b"\r\n\r\n") {
            if stream.read(&mut byte).await.unwrap() == 0 {
                return;
            }
            head.push(byte[0]);
        }
        stream.write_all(reply.as_bytes()).await.unwrap();
    }
}

/// How long a fixture node takes to reach the target.
const NODE_TO_TARGET: Duration = Duration::from_millis(300);

#[tokio::test]
async fn a_socks5_node_reports_reaching_the_target_so_its_connect_time_includes_it() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut greeting = [0u8; 3];
        socket.read_exact(&mut greeting).await.unwrap();
        socket.write_all(&[5, 0]).await.unwrap();
        let mut request = [0u8; 10]; // VER CMD RSV ATYP=1 addr(4) port(2)
        socket.read_exact(&mut request).await.unwrap();
        tokio::time::sleep(NODE_TO_TARGET).await;
        socket.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).await.unwrap();
        serve_target(&mut socket).await;
    });
    let r = router(&format!("[Proxy]\nNode = socks5, 127.0.0.1, {port}\n[Rule]\nFINAL,Node\n"));
    let test = r.test_node("Node", "http://127.0.0.1:9/check", PROBE_TIMEOUT, Source::Api).await.unwrap();
    assert!(test.readings.connect_ms >= NODE_TO_TARGET.as_millis() as u64, "{:?}", test.readings);
    assert!(test.readings.rtt_ms.is_some());
}

#[tokio::test]
async fn a_shadowsocks_node_sends_without_waiting_so_reaching_the_target_is_in_the_first_response() {
    use crate::proxy::ss::{decrypt_loop, encrypt_loop, evp_bytes_to_key, Method};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let key = evp_bytes_to_key(b"secret", 16);
        let (rd, wr) = socket.into_split();
        let (mut plain, plain_in) = tokio::io::duplex(4096);
        let (reply_out, reply) = tokio::io::duplex(4096);
        let (k1, k2) = (key.clone(), key);
        tokio::spawn(async move {
            let _ = decrypt_loop(Method::Aes128Gcm, &k1, rd, plain_in).await;
        });
        tokio::spawn(async move {
            let _ = encrypt_loop(Method::Aes128Gcm, &k2, Vec::new(), reply, wr).await;
        });
        let mut address = [0u8; 7]; // ATYP=1 addr(4) port(2)
        plain.read_exact(&mut address).await.unwrap();
        tokio::time::sleep(NODE_TO_TARGET).await;
        let mut target = tokio::io::join(plain, reply_out);
        serve_target(&mut target).await;
    });
    let r = router(&format!("[Proxy]\nNode = ss, 127.0.0.1, {port}, encrypt-method=aes-128-gcm, password=secret\n[Rule]\nFINAL,Node\n"));
    let test = r.test_node("Node", "http://127.0.0.1:9/check", PROBE_TIMEOUT, Source::Api).await.unwrap();
    assert!(test.readings.connect_ms < NODE_TO_TARGET.as_millis() as u64, "{:?}", test.readings);
    assert!(test.readings.first_response_ms >= NODE_TO_TARGET.as_millis() as u64, "{:?}", test.readings);
    assert!(test.readings.rtt_ms.is_some_and(|ms| ms < NODE_TO_TARGET.as_millis() as u64), "{:?}", test.readings);
}

#[tokio::test]
async fn direct_sites_race_and_the_first_to_pass_counts_even_without_a_round_trip() {
    use tokio::net::TcpListener;
    // `near` answers first but closes; `far` answers 300 ms later and keeps the connection.
    let (near, far) = (TcpListener::bind("127.0.0.1:0").await.unwrap(), TcpListener::bind("127.0.0.1:0").await.unwrap());
    let (near_url, far_url) = (format!("http://{}/a", near.local_addr().unwrap()), format!("http://{}/b", far.local_addr().unwrap()));
    tokio::spawn(async move {
        let (mut s, _) = near.accept().await.unwrap();
        let mut buf = [0u8; 1024];
        let _ = s.read(&mut buf).await;
        s.write_all(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n").await.unwrap();
    });
    tokio::spawn(async move {
        let (mut s, _) = far.accept().await.unwrap();
        tokio::time::sleep(Duration::from_millis(300)).await;
        serve_target(&mut s).await;
    });
    let r = router("[Rule]\nFINAL,DIRECT\n");
    let test = r.measure_direct_sites("DIRECT", &[near_url.as_str(), far_url.as_str()], PROBE_TIMEOUT).await.unwrap();
    // Waiting for the far site's round trip would report the far site, not this network.
    assert_eq!(test.url, near_url, "the nearer site counts");
    assert!(test.readings.rtt_ms.is_none() && test.readings.rtt_unavailable.is_some());
    // All failing: a failure.
    let r = router("[Rule]\nFINAL,DIRECT\n");
    let dead = "http://127.0.0.1:9/x";
    assert!(r.measure_direct_sites("DIRECT", &[dead, dead], Duration::from_secs(2)).await.is_err());
}

#[tokio::test(start_paused = true)]
async fn records_take_the_injected_clock_the_node_identity_and_the_site_tested() {
    let r = router("[Proxy]\nHK = trojan, hk.example, 443, password=x\n[Rule]\nFINAL,HK\n");
    r.set_clock(Arc::new(|| 1_700_000_000_000));
    let (client, server) = tokio::io::duplex(4096);
    answering(server, Duration::from_millis(10), "HTTP/1.1 204 No Content\r\n\r\n", None);
    *r.test_streams.lock() = Some([("HK".to_string(), Box::new(client) as BoxStream)].into());
    r.test_node("HK", URL, PROBE_TIMEOUT, Source::Manual).await.unwrap();
    let record = r.test_history().query(&[], 0).records.pop().unwrap();
    assert_eq!(record.time_ms, 1_700_000_000_000);
    assert_eq!(record.identity.as_deref(), Some("trojan|hk.example|443"));
    assert_eq!(record.test_url, URL);
}
