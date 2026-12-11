//! The three readings of a node test, what happens when the connection cannot be reused, the
//! group parameter that picks a reading, and the record every test leaves. Fixtures are in-memory
//! streams on tokio's paused clock, so every boundary is exact.
use super::*;
use crate::config::LatencyMetric;
use crate::stats::node_tests::Source;
use tokio::io::DuplexStream;

const URL: &str = "http://fixture.test/check";

fn router(text: &str) -> Router { Router::new(&Config::parse(text).unwrap()).unwrap() }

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
        if server.read(&mut byte).await.ok()? == 0 { return None; }
        head.push(byte[0]);
    }
    Some(String::from_utf8(head).unwrap())
}

/// A server that answers the first request after `first` and the second after `second`.
fn answering(mut server: DuplexStream, first: Duration, first_reply: &'static str, second: Option<(Duration, &'static str)>) -> tokio::task::JoinHandle<Vec<String>> {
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
    let fixture = answering(server, Duration::from_millis(30), "HTTP/1.1 204 No Content\r\n\r\n",
        Some((Duration::from_millis(7), "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")));
    let test = r.test_node("DIRECT", URL, PROBE_TIMEOUT, Source::Manual).await.unwrap();
    assert_eq!(test.readings, Readings { connect_ms: 20, first_response_ms: 50, rtt_ms: Some(7), rtt_unavailable: None });
    assert_eq!(test.status, 204);
    let requests = fixture.await.unwrap();
    assert_eq!(requests.len(), 2, "the round trip is a second request on the same connection");
    assert!(!requests[0].to_ascii_lowercase().contains("connection: close"), "the first request keeps the connection: {}", requests[0]);
    assert!(requests[1].contains("HEAD /check HTTP/1.1"));
    // What groups keep and what the history holds are the same three readings.
    assert_eq!(r.latency.read()["DIRECT"].readings, Some(test.readings.clone()));
    let records = r.test_history().query(&[], 0);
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
        ("second never answered", ok, Some((Duration::from_secs(60), ok)), "no answer to the second request within the test's 10000ms"),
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
        } else { answering(server, Duration::from_millis(10), first_reply, second) };
        let test = r.test_node("DIRECT", URL, PROBE_TIMEOUT, Source::Background).await.unwrap_or_else(|e| panic!("{case}: {e:#}"));
        assert_eq!((test.readings.connect_ms, test.readings.first_response_ms, test.readings.rtt_ms), (5, 15, None), "{case}");
        let why = test.readings.rtt_unavailable.clone().unwrap_or_default();
        assert!(why.contains(reason), "{case}: {why}");
        let record = r.test_history().query(&[], 0).pop().unwrap();
        assert!(record.ok && record.rtt_ms.is_none() && record.rtt_unavailable.as_deref() == Some(why.as_str()), "{case}");
        fixture.abort();
    }
}

#[tokio::test(start_paused = true)]
async fn failures_and_timeouts_rest_on_the_first_request_and_each_is_recorded() {
    // Never answered: a timeout in the phase it stopped in, as before.
    let (r, mut server) = with_stream(Duration::ZERO);
    let silent = tokio::spawn(async move { request(&mut server).await; tokio::time::sleep(Duration::from_secs(3600)).await; drop(server); });
    let error = r.test_node("DIRECT", URL, Duration::from_millis(500), Source::Api).await.err().unwrap().to_string();
    assert!(error.contains("timed out after 500ms while waiting for HTTP response"), "{error}");
    silent.abort();
    // An error status fails the test whatever a second request would say.
    *r.test_streams.lock() = Some(std::iter::repeat_with(|| {
        let (client, mut server) = tokio::io::duplex(4096);
        tokio::spawn(async move { request(&mut server).await; server.write_all(b"HTTP/1.1 502 Bad Gateway\r\n\r\n").await.unwrap(); let _ = server.read_to_end(&mut Vec::new()).await; });
        ("DIRECT".to_string(), Box::new(client) as BoxStream)
    }).take(2).collect());
    for _ in 0..2 {
        let error = r.test_node("DIRECT", URL, PROBE_TIMEOUT, Source::Api).await.err().unwrap().to_string();
        assert!(error.contains("HTTP 502"), "{error}");
    }
    assert!(!r.latency.read()["DIRECT"].passed());
    let records = r.test_history().query(&["DIRECT".into()], 0);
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
    for source in sources { r.test_node("DIRECT", URL, PROBE_TIMEOUT, source).await.unwrap(); }
    let records = r.test_history().query(&[], 0);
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
    HealthCheck { readings: Some(Readings { connect_ms: connect, first_response_ms: first, rtt_ms: rtt, rtt_unavailable: rtt.is_none().then(|| "closed".into()) }), error: None }
}

fn failed() -> HealthCheck { HealthCheck { readings: None, error: Some("refused".into()) } }

#[test]
fn url_test_compares_the_chosen_reading_with_tolerance_in_that_reading() {
    use health::{url_test_metric, url_test_pick};
    let options = ["A", "B", "C"].map(String::from);
    // A: near but slow to set up; B: quick to set up, far; C: down.
    let results = [passed(300, 420, Some(50)), passed(60, 200, Some(90)), failed()];
    let pick = |current: &str, tolerance, metric| url_test_pick(&options, &results, current, tolerance, url_test_metric(metric, &results));
    assert_eq!(pick("C", 0, LatencyMetric::Rtt).as_deref(), Some("A"));
    assert_eq!(pick("C", 0, LatencyMetric::FirstResponse).as_deref(), Some("B"));
    assert_eq!(pick("C", 0, LatencyMetric::Connect).as_deref(), Some("B"));
    // From B, A is 40 ms better in round trips: enough only when the tolerance is less.
    assert_eq!(pick("B", 39, LatencyMetric::Rtt).as_deref(), Some("A"));
    assert_eq!(pick("B", 40, LatencyMetric::Rtt), None);
    // The same tolerance in first responses keeps B.
    assert_eq!(pick("B", 39, LatencyMetric::FirstResponse), None);
}

#[test]
fn an_option_without_a_round_trip_is_not_compared_and_none_falls_back_to_first_responses() {
    use health::{url_test_metric, url_test_pick};
    let options = ["A", "B"].map(String::from);
    let results = [passed(10, 100, None), passed(50, 300, Some(80))];
    assert_eq!(url_test_metric(LatencyMetric::Rtt, &results), LatencyMetric::Rtt);
    assert_eq!(url_test_pick(&options, &results, "A", 0, LatencyMetric::Rtt).as_deref(), Some("B"), "A cannot be compared");
    let none = [passed(10, 100, None), passed(50, 300, None)];
    let metric = url_test_metric(LatencyMetric::Rtt, &none);
    assert_eq!(metric, LatencyMetric::FirstResponse, "no round trips anywhere: first responses, never a mix");
    assert_eq!(url_test_pick(&options, &none, "B", 100, metric).as_deref(), Some("A"));
}

#[tokio::test(start_paused = true)]
async fn a_url_test_group_selects_by_its_parameter() {
    // Quick opens its tunnel and answers first sooner; Near has the shorter round trip.
    for (metric, expected) in [("", "Near"), (", latency-metric=first-response", "Quick"), (", latency-metric=connect", "Quick")] {
        let r = Arc::new(router(&format!("[Proxy Group]\nNear = select, DIRECT\nQuick = select, DIRECT\nAuto = url-test, Quick, Near, url={URL}, tolerance=0{metric}\n[Rule]\nFINAL,Auto\n")));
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
        let results = r.check_group_progress("Auto", 1, Source::Manual, |_, _| {}).await.unwrap();
        let quick = results[0].1.readings.clone().unwrap();
        assert_eq!((quick.connect_ms, quick.first_response_ms, quick.rtt_ms), (10, 100, Some(90)));
        let group = r.groups().into_iter().find(|g| g.name == "Auto").unwrap();
        assert_eq!(group.selected, expected, "{metric:?}");
        let expected_metric = if metric.is_empty() { crate::config::DEFAULT_LATENCY_METRIC } else { LatencyMetric::parse(metric.rsplit('=').next().unwrap()).unwrap() };
        assert_eq!(group.latency_metric, Some(expected_metric));
    }
}

#[test]
fn the_parameter_parses_defaults_and_belongs_to_url_test_only() {
    let parse = |line: &str| crate::config::parse_group(line);
    let auto = parse("Auto = url-test, A, B").unwrap();
    assert_eq!(auto.kind, GroupKind::UrlTest { tolerance_ms: 100, metric: LatencyMetric::Rtt });
    assert!(!auto.to_line().contains("latency-metric"), "the default is not written");
    let first = parse("Auto = url-test, A, B, latency-metric=first-response, tolerance=30").unwrap();
    assert_eq!(first.kind, GroupKind::UrlTest { tolerance_ms: 30, metric: LatencyMetric::FirstResponse });
    assert_eq!(parse(&first.to_line()).unwrap().kind, first.kind);
    assert_eq!(parse("Auto = url-test, A, latency-metric=CONNECT").unwrap().kind, GroupKind::UrlTest { tolerance_ms: 100, metric: LatencyMetric::Connect });
    assert!(parse("Auto = url-test, A, latency-metric=median").unwrap_err().to_string().contains("rtt, first-response or connect"));
    for kind in ["fallback", "load-balance", "smart", "select"] {
        let error = parse(&format!("G = {kind}, A, latency-metric=rtt")).unwrap_err().to_string();
        assert!(error.contains("requires a url-test group"), "{kind}: {error}");
    }
}
