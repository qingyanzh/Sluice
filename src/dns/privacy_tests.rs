//! K2 tests own their Resolver, upstream and cache. No global history capacity load.
use super::*;
use privacy::{Cause, Route};

fn cfg(extra: &str) -> Config {
    Config::parse(&format!("[General]\nipv6=false\ndns-server=127.0.0.1:9\n{extra}\n[Rule]\nFINAL,DIRECT\n")).unwrap()
}
fn wire(name: &str) -> Vec<u8> {
    build_query(name, TYPE_A).unwrap().1
}
fn has_cause(r: &Resolver, kind: &str, name: &str) -> bool {
    r.privacy_json()["local_causes"].as_array().unwrap().iter().any(|c| c["kind"] == kind && c["name"] == name)
}
fn dot_echo(up: &Arc<Upstream>, route: Route, answer: bool) -> tokio::task::JoinHandle<()> {
    let (client, mut server) = tokio::io::duplex(4096);
    up.keep_dot(Box::new(client), route);
    tokio::spawn(async move {
        let len = server.read_u16().await.unwrap();
        let mut msg = vec![0; len as usize];
        server.read_exact(&mut msg).await.unwrap();
        if answer {
            let q = parse_question(&msg).unwrap();
            let reply = build_response(&msg, &q, &["127.0.0.1".parse().unwrap()], 60);
            server.write_u16(reply.len() as u16).await.unwrap();
            server.write_all(&reply).await.unwrap();
        }
    })
}

#[tokio::test]
async fn k2_static_disabled_aaaa_and_fake_answers_never_contact_upstream() {
    let config = cfg("[Host]\nstatic.k2.test=127.0.0.1");
    let r = Arc::new(Resolver::new(&config).unwrap());
    privacy::using(r.clone(), Cause::new("entry", "fixture"), async {
        r.query(&wire("static.k2.test")).await.unwrap();
        r.query(&build_query("aaaa.k2.test", TYPE_AAAA).unwrap().1).await.unwrap();
        let fake = FakeDns::new(Ipv4Addr::new(198, 18, 0, 0), 24, vec![]);
        fake.handle_guarded(&wire("fake.k2.test"), None).await.unwrap();
    })
    .await;
    let value = r.privacy_json();
    assert_eq!(value["verdict"], "proxied");
    assert_eq!(value["facts"]["fake_ip_answers"], 1);
    assert_eq!(value["facts"]["local_queries"], 0);
    assert_eq!(value["local_causes"], serde_json::json!([]));
}

#[tokio::test]
async fn k2_dot_actual_route_survives_reuse_and_direct_encryption_is_local() {
    for (route, verdict) in [(Route::local("127.0.0.1:853"), "local"), (Route::remote(), "proxied")] {
        let config = cfg("encrypted-dns-server=tls://127.0.0.1:853\nencrypted-dns-follow-outbound-mode=true");
        let r = Arc::new(Resolver::new(&config).unwrap());
        let up = &r.encrypted[0];
        let echo = dot_echo(up, route, true);
        // A cached transport's route is authoritative; no current Router or route lookup exists.
        privacy::using(
            r.clone(),
            Cause::new("rule", "FINAL,DIRECT"),
            PROXY_ENDPOINT.scope((), async {
                r.query(&wire("dot.k2.test")).await.unwrap();
                r.query(&wire("dot.k2.test")).await.unwrap();
            }),
        )
        .await;
        echo.await.unwrap();
        let value = r.privacy_json();
        assert_eq!(value["verdict"], verdict, "{value}");
        if verdict == "local" {
            assert_eq!(value["facts"]["local_target_queries"], 1);
        }
        assert_eq!(value["facts"][if verdict == "local" { "local_queries" } else { "remote_queries" }], 1, "cache must not send again");
        if verdict == "local" {
            assert!(has_cause(&r, "config", "encrypted-dns-server"));
            assert!(has_cause(&r, "rule", "FINAL,DIRECT"));
        } else {
            assert_eq!(value["local_causes"], serde_json::json!([]));
        }
    }
}

#[tokio::test]
async fn k2_dns_send_counts_even_without_an_answer_but_failed_writes_do_not() {
    let r = Arc::new(Resolver::new(&cfg("")).unwrap());
    privacy::using(r.clone(), Cause::new("config", "test"), async {
        let (client, mut server) = tokio::io::duplex(4096);
        let mut client = Box::new(client) as BoxStream;
        let query = wire("no-answer.k2.test");
        let receiver = tokio::spawn(async move {
            let len = server.read_u16().await.unwrap();
            let mut message = vec![0; len as usize];
            server.read_exact(&mut message).await.unwrap();
            assert_eq!(parse_question(&message).unwrap().name, "no-answer.k2.test");
        });
        assert!(framed_exchange(&mut client, &query, &Route::local("loopback fixture")).await.is_err());
        receiver.await.unwrap();
        assert_eq!(r.privacy_json()["facts"]["local_queries"], 1);
        let (client, server) = tokio::io::duplex(64);
        drop(server);
        let mut client = Box::new(client) as BoxStream;
        assert!(framed_exchange(&mut client, &query, &Route::local("never sent")).await.is_err());
        assert_eq!(r.privacy_json()["facts"]["local_queries"], 1);
        assert!(!has_cause(&r, "upstream", "never sent"));
    })
    .await;
}

#[tokio::test]
async fn k2_fake_then_local_is_mixed_and_instances_and_capacity_are_isolated() {
    let r = Arc::new(Resolver::new(&cfg("")).unwrap());
    privacy::using(r.clone(), Cause::new("rule", "FINAL,DIRECT"), async {
        privacy::fake_answer();
        for n in 0..300 {
            privacy::because(Cause::new("rule_match", format!("IP-CIDR,fixture-{n},DIRECT")), async {
                privacy::sent(&Route::local("127.0.0.1:53"));
            })
            .await;
        }
    })
    .await;
    let value = r.privacy_json();
    assert_eq!(value["verdict"], "mixed");
    assert_eq!(value["facts"]["local_queries"], 300);
    assert_eq!(value["facts"]["causes_truncated"], true);
    assert_eq!(value["local_causes"].as_array().unwrap().len(), 256);
    let next = Resolver::new(&cfg("")).unwrap();
    assert_eq!(next.privacy_json()["facts"]["observed"], false);
}

#[tokio::test]
async fn k2_udp_loopback_sends_before_response_and_records_configuration() {
    let socket = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let addr = socket.local_addr().unwrap();
    let receiver = tokio::spawn(async move {
        let mut data = [0; 4096];
        let (n, peer) = socket.recv_from(&mut data).await.unwrap();
        let q = parse_question(&data[..n]).unwrap();
        assert_eq!(q.name, "udp.k2.test");
        let reply = build_response(&data[..n], &q, &["127.0.0.1".parse().unwrap()], 60);
        socket.send_to(&reply, peer).await.unwrap();
    });
    let mut config = cfg("");
    config.general.dns_server = vec![addr.to_string()];
    let r = Arc::new(Resolver::new(&config).unwrap());
    privacy::using(
        r.clone(),
        Cause::new("rule", "DOMAIN,udp.k2.test,DIRECT"),
        PROXY_ENDPOINT.scope((), async {
            r.query(&wire("udp.k2.test")).await.unwrap();
        }),
    )
    .await;
    receiver.await.unwrap();
    assert_eq!(r.privacy_json()["verdict"], "local");
    assert!(has_cause(&r, "config", "dns-server"));
    assert!(has_cause(&r, "rule", "DOMAIN,udp.k2.test,DIRECT"));
}

#[tokio::test]
async fn k2_ip_rule_no_resolve_and_short_circuit_do_not_send() {
    for rules in ["IP-CIDR,127.0.0.0/8,DIRECT,no-resolve\nFINAL,REJECT", "DOMAIN,match.k2.test,REJECT\nIP-CIDR,127.0.0.0/8,DIRECT\nFINAL,REJECT"] {
        let config = Config::parse(&format!("[General]\nipv6=false\ndns-server=127.0.0.1:9\n[Rule]\n{rules}")).unwrap();
        let r = crate::router::Router::new(&config).unwrap();
        assert_eq!(r.decide(&Target::new("match.k2.test", 443)).await.unwrap().outbound, "REJECT");
        assert_eq!(r.dns().privacy_json()["facts"]["local_queries"], 0);
    }
}

#[tokio::test]
async fn k2_ip_rule_pre_resolution_has_the_unmatched_rule_as_cause() {
    let socket = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let addr = socket.local_addr().unwrap();
    let receiver = tokio::spawn(async move {
        let mut data = [0; 4096];
        let (n, peer) = socket.recv_from(&mut data).await.unwrap();
        let q = parse_question(&data[..n]).unwrap();
        let reply = build_response(&data[..n], &q, &["127.0.0.1".parse().unwrap()], 60);
        socket.send_to(&reply, peer).await.unwrap();
    });
    let config = Config::parse(&format!("[General]\nipv6=false\ndns-server={addr}\n[Rule]\nIP-CIDR,10.0.0.0/8,DIRECT\nFINAL,REJECT")).unwrap();
    let r = crate::router::Router::new(&config).unwrap();
    assert_eq!(r.decide(&Target::new("ip-rule.k2.test", 443)).await.unwrap().outbound, "REJECT");
    receiver.await.unwrap();
    assert_eq!(r.dns().privacy_json()["verdict"], "local");
    assert!(has_cause(&r.dns(), "rule_match", "IP-CIDR,10.0.0.0/8,DIRECT"));
}

#[tokio::test]
async fn k2_h2_queued_body_is_not_yet_a_local_disclosure() {
    // The driver's writer accepts handshake/settings but never accepts DATA.
    struct StopData {
        io: tokio::io::DuplexStream,
        written: usize,
    }
    impl tokio::io::AsyncRead for StopData {
        fn poll_read(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
            buf: &mut tokio::io::ReadBuf<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.io).poll_read(cx, buf)
        }
    }
    impl tokio::io::AsyncWrite for StopData {
        fn poll_write(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>, data: &[u8]) -> std::task::Poll<std::io::Result<usize>> {
            // The client preface (24 bytes) and SETTINGS (9 bytes with zero payload).
            if self.written >= 33 {
                return std::task::Poll::Pending;
            }
            let n = data.len().min(33 - self.written);
            let result = std::pin::Pin::new(&mut self.io).poll_write(cx, &data[..n]);
            if let std::task::Poll::Ready(Ok(n)) = result {
                self.written += n;
            }
            result
        }
        fn poll_flush(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.io).poll_flush(cx)
        }
        fn poll_shutdown(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.io).poll_shutdown(cx)
        }
    }
    let config = cfg("encrypted-dns-server=https://127.0.0.1/dns-query");
    let r = Arc::new(Resolver::new(&config).unwrap());
    let (client, server) = tokio::io::duplex(4096);
    let witness = Arc::new(Mutex::new(privacy::H2Witness::new()));
    let (send, connection) =
        h2::client::handshake(privacy::H2Writer { io: Box::new(StopData { io: client, written: 0 }), witness: witness.clone() }).await.unwrap();
    let driver = tokio::spawn(async move {
        let _ = connection.await;
    });
    let peer = tokio::spawn(async move {
        let _ = h2::server::handshake(server).await;
        std::future::pending::<()>().await;
    });
    *r.encrypted[0].h2.lock().await = Some((send, Route::local("127.0.0.1:443"), witness));
    privacy::using(r.clone(), Cause::new("entry", "fixture"), async {
        let _ = tokio::time::timeout(Duration::from_millis(30), r.query(&wire("queued.k2.test"))).await;
    })
    .await;
    driver.abort();
    peer.abort();
    assert_eq!(r.privacy_json()["facts"]["local_queries"], 0, "a queued body never reached its transport");
}

#[tokio::test]
async fn k2_ip_rule_and_direct_are_attributed_only_after_a_real_dns_write() {
    for (rules, name, kind, cause) in [
        ("IP-CIDR,10.0.0.0/8,DIRECT\nFINAL,REJECT", "unmatched.k2.test", "rule_match", "IP-CIDR,10.0.0.0/8,DIRECT"),
        ("DOMAIN,direct.k2.test,DIRECT\nFINAL,REJECT", "direct.k2.test", "rule", "DOMAIN,direct.k2.test,DIRECT"),
    ] {
        let config = Config::parse(&format!("[General]\nipv6=false\nencrypted-dns-server=tls://127.0.0.1:853\n[Rule]\n{rules}")).unwrap();
        let router = crate::router::Router::new(&config).unwrap();
        let r = router.dns();
        let echo = dot_echo(&r.encrypted[0], Route::local("127.0.0.1:853"), true);
        let target = Target::new(name, 9);
        let decision = router.decide(&target).await.unwrap();
        if kind == "rule" {
            assert_eq!(r.privacy_json()["facts"]["local_queries"], 0, "DIRECT selection alone does not resolve");
            // DNS succeeds in memory; the subsequent loopback connect may fail in the sandbox.
            let _ = router.connect_decided(&decision, &target, &crate::rule::ConnInfo::default()).await;
        }
        echo.await.unwrap();
        assert_eq!(r.privacy_json()["verdict"], "local");
        assert!(has_cause(&r, kind, cause), "{}", r.privacy_json());
    }
}

#[tokio::test]
async fn k2_local_source_names_cover_dns_rule_host_network_fallback_and_bootstrap() {
    for (extra, name, kind, cause) in [
        (
            "[DNS Rule]\n{\"match\":\"DOMAIN,dns-rule.k2.test\",\"servers\":[\"tls://127.0.0.1:853\"],\"outbound\":\"DIRECT\"}",
            "dns-rule.k2.test",
            "dns_rule",
            "DOMAIN,dns-rule.k2.test",
        ),
        ("[Host]\n*.host.k2.test=server:tls://127.0.0.1:853", "one.host.k2.test", "host", "*.host.k2.test"),
        ("[Network DNS]\nTYPE:WIRED=tls://127.0.0.1:853", "network.k2.test", "network_dns", "TYPE:WIRED"),
        (
            "[DNS Fallback]\n{\"servers\":[\"tls://127.0.0.1:853\"],\"geoip\":false,\"domains\":[\"fallback.k2.test\"]}",
            "fallback.k2.test",
            "config",
            "DNS Fallback",
        ),
    ] {
        let r = Arc::new(Resolver::new(&cfg(extra)).unwrap());
        r.apply_network(&crate::policy::NetworkEnvironment { kind: "WIRED".into(), ..Default::default() });
        let up = if let Some(rule) = r.rules.first() {
            rule.servers[0].clone()
        } else if let Some(up) = r.per_domain.values().next() {
            up.clone()
        } else if let Some(network) = r.networks.first() {
            network.encrypted[0].clone()
        } else {
            r.fallback.as_ref().unwrap().servers[0].clone()
        };
        let echo = dot_echo(&up, Route::local("127.0.0.1:853"), true);
        privacy::using(r.clone(), Cause::new("entry", "fixture"), PROXY_ENDPOINT.scope((), r.query(&wire(name)))).await.unwrap();
        echo.await.unwrap();
        assert!(has_cause(&r, kind, cause), "{}", r.privacy_json());
    }
    let r = Arc::new(Resolver::new(&cfg("dns-bootstrap-server=tls://127.0.0.1:853")).unwrap());
    let echo = dot_echo(&r.bootstrap[0], Route::local("127.0.0.1:853"), true);
    privacy::using(r.clone(), Cause::new("purpose", "proxy_endpoint"), BOOTSTRAP.scope((), r.query(&wire("bootstrap.k2.test")))).await.unwrap();
    echo.await.unwrap();
    assert!(has_cause(&r, "config", "dns-bootstrap-server"));
    assert_eq!(r.privacy_json()["facts"]["local_bootstrap_queries"], 1);
    assert_eq!(r.privacy_json()["facts"]["local_target_queries"], 0);
}

#[tokio::test]
async fn k2_invalid_tls_and_system_cache_uncertainty_are_not_local_sends() {
    let r = Arc::new(Resolver::new(&cfg("")).unwrap());
    privacy::using(r.clone(), Cause::new("entry", "fixture"), async {
        // Bad TLS names fail before socket creation; no application query can be written.
        assert!(tls_stream("bad name", 853, false, &[]).await.is_err());
        privacy::system_call(); // The OS may answer from its cache: never assert it sent a query.
    })
    .await;
    let value = r.privacy_json();
    assert_eq!(value["facts"]["local_queries"], 0);
    assert_eq!(value["facts"]["complete"], false);
    assert_eq!(value["facts"]["system_resolver_calls"], 1);
}

#[tokio::test]
async fn k2_h2_written_body_counts_even_when_the_answer_never_arrives() {
    for route in [Route::local("127.0.0.1:443"), Route::remote()] {
        let r = Arc::new(Resolver::new(&cfg("encrypted-dns-server=https://127.0.0.1/dns-query")).unwrap());
        let (client, server) = tokio::io::duplex(65536);
        let witness = Arc::new(Mutex::new(privacy::H2Witness::new()));
        let (send, connection) = h2::client::handshake(privacy::H2Writer { io: Box::new(client), witness: witness.clone() }).await.unwrap();
        let driver = tokio::spawn(async move {
            let _ = connection.await;
        });
        let (seen_tx, seen_rx) = tokio::sync::oneshot::channel();
        let peer = tokio::spawn(async move {
            let mut conn = h2::server::handshake(server).await.unwrap();
            let (request, _response) = conn.accept().await.unwrap().unwrap();
            let mut body = request.into_body();
            let read = async {
                let bytes = body.data().await.unwrap().unwrap();
                assert_eq!(parse_question(&bytes).unwrap().name, "h2-written.k2.test");
                let _ = seen_tx.send(());
                std::future::pending::<()>().await;
            };
            tokio::pin!(read);
            tokio::select! { _ = &mut read => {}, _ = conn.accept() => {} }
        });
        let proxied = route.proxied;
        *r.encrypted[0].h2.lock().await = Some((send, route, witness));
        privacy::using(r.clone(), Cause::new("rule", "FINAL,DIRECT"), async {
            let query = wire("h2-written.k2.test");
            let request = r.query(&query);
            tokio::pin!(request);
            tokio::select! {
                _ = &mut request => panic!("fixture must not answer"),
                result = tokio::time::timeout(Duration::from_secs(1),seen_rx) => { result.unwrap().unwrap(); }
            }
        })
        .await;
        driver.abort();
        peer.abort();
        let value = r.privacy_json();
        assert_eq!(value["facts"][if proxied { "remote_queries" } else { "local_queries" }], 1, "{value}");
    }
}

#[tokio::test]
async fn k2_udp_worker_retains_the_triggering_rule_and_resolver() {
    let config = cfg("encrypted-dns-server=tls://127.0.0.1:853");
    let router = Arc::new(crate::router::Router::new(&config).unwrap());
    let r = router.dns();
    let echo = dot_echo(&r.encrypted[0], Route::local("127.0.0.1:853"), true);
    let target = Target::new("udp-worker.k2.test", 9);
    let decision = router.decide(&target).await.unwrap();
    let pipe = router.open_udp_decided(&decision, &target).await.unwrap();
    pipe.tx.send(crate::udp::Packet { addr: target, data: vec![1] }).await.unwrap();
    tokio::time::timeout(Duration::from_secs(1), echo).await.unwrap().unwrap();
    assert!(has_cause(&r, "rule", "FINAL,DIRECT"), "{}", r.privacy_json());
    assert_eq!(r.privacy_json()["facts"]["local_target_queries"], 1);
    drop(pipe);
}

#[tokio::test]
async fn k2_dispatch_records_actual_proxy_direct_and_reject_routes() {
    for (definition, node, proxied) in [("A=socks5,127.0.0.1,9", "A", true), ("A=direct", "A", false), ("A=direct", "REJECT", false)] {
        let config = Config::parse(&format!("[Proxy]\n{definition}\n[Rule]\nFINAL,{node}")).unwrap();
        let router = crate::router::Router::new(&config).unwrap();
        if node != "REJECT" {
            let (client, _server) = tokio::io::duplex(64);
            *router.test_streams.lock() = Some(std::collections::VecDeque::from([(node.into(), Box::new(client) as BoxStream)]));
        }
        let target = Target::new("127.0.0.1", 853);
        let (stream, route) = privacy::probe(&target, router.dispatch_with(&target, &crate::rule::ConnInfo::default())).await;
        assert_eq!(stream.unwrap().is_some(), node != "REJECT");
        assert_eq!(route.proxied, proxied);
        assert_eq!(router.dns().privacy_json()["facts"]["local_queries"], 0, "opening a stream is not sending DNS");
    }
}

#[tokio::test]
async fn k2_guarded_fake_dns_and_always_real_names_use_distinct_paths() {
    let config = cfg("always-real-ip=*.real.k2.test\nencrypted-dns-server=tls://127.0.0.1:853\n[Host]\nblocked.k2.test=server:tls://127.0.0.1:853");
    let r = Arc::new(Resolver::new(&config).unwrap());
    let mut guard_config = crate::guard::GuardConfig::default();
    guard_config.set("fixture = domains=blocked.k2.test, policy=P, expect-ip=127.0.0.1").unwrap();
    let guard = crate::guard::Guard::new(guard_config);
    privacy::using(r.clone(), Cause::new("entry", "fixture"), async {
        let fake = FakeDns::new(Ipv4Addr::new(198, 18, 0, 0), 24, vec![]);
        for kind in [TYPE_A, TYPE_AAAA, 65, 16] {
            fake.handle_guarded(&build_query("blocked.k2.test", kind).unwrap().1, Some(&guard)).await.unwrap();
        }
        assert_eq!(r.privacy_json()["facts"]["local_queries"], 0);
        let echo = dot_echo(&r.encrypted[0], Route::local("127.0.0.1:853"), true);
        fake.handle_guarded(&wire("one.real.k2.test"), None).await.unwrap();
        echo.await.unwrap();
        assert!(has_cause(&r, "always_real_ip", "*.real.k2.test"));
    })
    .await;
    assert_eq!(r.privacy_json()["verdict"], "mixed");
}

#[tokio::test]
async fn k2_h2_split_frames_and_resets_preserve_the_original_query_context() {
    fn frame(kind: u8, id: u32, payload: &[u8]) -> Vec<u8> {
        let mut out = vec![0, 0, payload.len() as u8, kind, 0];
        out.extend_from_slice(&id.to_be_bytes());
        out.extend_from_slice(payload);
        out
    }
    let r = Arc::new(Resolver::new(&cfg("")).unwrap());
    let witness = Arc::new(Mutex::new(privacy::H2Witness::new()));
    privacy::using(r.clone(), Cause::new("rule", "first-query"), async {
        witness.lock().register(1, Route::local("127.0.0.1:443"), 4);
        witness.lock().register(3, Route::local("reset"), 4);
    })
    .await;
    let (client, _peer) = tokio::io::duplex(4096);
    let mut writer = privacy::H2Writer { io: Box::new(client), witness };
    writer.write_all(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n").await.unwrap();
    for byte in frame(4, 0, &[]).into_iter().chain(frame(0, 1, b"ab")) {
        writer.write_all(&[byte]).await.unwrap();
    }
    assert_eq!(r.privacy_json()["facts"]["local_queries"], 0);
    writer.write_all(&frame(3, 3, &[0, 0, 0, 8])).await.unwrap();
    writer.write_all(&frame(0, 3, b"noop")).await.unwrap();
    writer.write_all(&frame(0, 1, b"cd")).await.unwrap();
    assert_eq!(r.privacy_json()["facts"]["local_queries"], 1);
    assert!(has_cause(&r, "rule", "first-query"));
    assert!(!has_cause(&r, "upstream", "reset"));
}
