//! K4 exercises the real router and the JSON consumer contract, without external traffic.
use super::*;
use tokio::net::TcpListener;

fn record_for(process: &str) -> serde_json::Value {
    let records: serde_json::Value = serde_json::from_str(&recent_connections_json()).unwrap();
    records
        .as_array()
        .unwrap()
        .iter()
        .rev()
        .find(|c| c["process"] == process)
        .unwrap()
        .clone()
}

fn router(proxy: &str) -> crate::router::Router {
    let config =
        crate::config::Config::parse(&format!("[Proxy]\nNode={proxy}\n[Rule]\nFINAL,Node\n"))
            .unwrap();
    crate::router::Router::new(&config).unwrap()
}

async fn fails(router: &crate::router::Router, process: &str, code: &str, stage: &str) {
    let target = Target::new("127.0.0.1", 443);
    assert!(router
        .dispatch_with(&target, &ConnInfo::default().with_process(process))
        .await
        .is_err());
    let record = record_for(process);
    assert_eq!(record["failure"], code, "{record}");
    assert_eq!(record["failure_stage"], stage, "{record}");
    assert!(record["end_ms"].as_u64().is_some());
    assert!(!record["notes"].as_array().unwrap().is_empty());
}

#[tokio::test]
async fn k4_closed_node_port_is_node_refused() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    drop(listener);
    fails(
        &router(&format!("socks5,127.0.0.1,{port}")),
        "k4-node-port",
        "connection.refused",
        "node",
    )
    .await;
}

#[tokio::test]
async fn k4_closed_handshake_is_node_handshake() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = tokio::spawn(async move {
        let (mut wire, _) = listener.accept().await.unwrap();
        let mut greeting = [0; 3];
        wire.read_exact(&mut greeting).await.unwrap();
    });
    fails(
        &router(&format!("socks5,127.0.0.1,{port}")),
        "k4-handshake",
        "connection.handshake",
        "node",
    )
    .await;
    server.await.unwrap();
}

#[tokio::test]
async fn k4_socks_target_statuses_and_auth_are_typed() {
    for (status, code) in [
        (1, "failed"),
        (2, "denied"),
        (3, "unreachable"),
        (4, "unreachable"),
        (5, "refused"),
        (6, "timeout"),
    ] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let server = tokio::spawn(async move {
            let (mut wire, _) = listener.accept().await.unwrap();
            let mut greeting = [0; 3];
            wire.read_exact(&mut greeting).await.unwrap();
            wire.write_all(&[5, 0]).await.unwrap();
            wire.read_exact(&mut greeting).await.unwrap();
            crate::udp::read_socks_addr(&mut wire).await.unwrap();
            wire.write_all(&[5, status, 0]).await.unwrap();
        });
        fails(
            &router(&format!("socks5,127.0.0.1,{port}")),
            &format!("k4-socks-{status}"),
            &format!("connection.{code}"),
            "target",
        )
        .await;
        server.await.unwrap();
    }
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = tokio::spawn(async move {
        let (mut wire, _) = listener.accept().await.unwrap();
        let mut greeting = [0; 3];
        wire.read_exact(&mut greeting).await.unwrap();
        wire.write_all(&[5, 255]).await.unwrap();
    });
    fails(
        &router(&format!("socks5,127.0.0.1,{port}")),
        "k4-auth",
        "connection.authentication",
        "node",
    )
    .await;
    server.await.unwrap();
}

#[tokio::test]
async fn k4_http_target_failure_and_proxy_auth_are_distinct() {
    for (status, code, stage) in [
        (407, "authentication", "node"),
        (403, "denied", "target"),
        (502, "failed", "target"),
        (504, "timeout", "target"),
    ] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let server = tokio::spawn(async move {
            let (wire, _) = listener.accept().await.unwrap();
            let mut wire = tokio::io::BufReader::new(wire);
            use tokio::io::AsyncBufReadExt;
            loop {
                let mut line = String::new();
                wire.read_line(&mut line).await.unwrap();
                if line == "\r\n" {
                    break;
                }
            }
            wire.write_all(format!("HTTP/1.1 {status} Failure\r\n\r\n").as_bytes())
                .await
                .unwrap();
        });
        fails(
            &router(&format!("http,127.0.0.1,{port}")),
            &format!("k4-http-{status}"),
            &format!("connection.{code}"),
            stage,
        )
        .await;
        server.await.unwrap();
    }
}

#[tokio::test]
async fn k4_stalled_handshake_is_node_timeout() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = tokio::spawn(async move {
        let (_wire, _) = listener.accept().await.unwrap();
        std::future::pending::<()>().await;
    });
    fails(
        &router(&format!("socks5,127.0.0.1,{port}")),
        "k4-timeout",
        "connection.timeout",
        "node",
    )
    .await;
    server.abort();
}

#[tokio::test]
async fn k4_success_and_reject_report_null_failure_fields() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target = Target::new("127.0.0.1", listener.local_addr().unwrap().port());
    for policy in ["DIRECT", "REJECT"] {
        let config = crate::config::Config::parse(&format!("[Rule]\nFINAL,{policy}\n")).unwrap();
        let router = crate::router::Router::new(&config).unwrap();
        let process = format!("k4-success-{policy}");
        drop(
            router
                .dispatch_with(&target, &ConnInfo::default().with_process(&process))
                .await
                .unwrap(),
        );
        let record = record_for(&process);
        // Present and null: the keys say the core classifies failures; the value says none.
        assert!(
            record.get("failure").is_some_and(serde_json::Value::is_null)
                && record.get("failure_stage").is_some_and(serde_json::Value::is_null),
            "{record}"
        );
    }
}

#[tokio::test]
async fn k4_direct_refusal_is_target_and_dns_is_not_a_connect_error() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    drop(listener);
    let config = crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
    let router = crate::router::Router::new(&config).unwrap();
    let context = ConnInfo::default().with_process("k4-direct-refused");
    assert!(router
        .dispatch_with(&Target::new("127.0.0.1", port), &context)
        .await
        .is_err());
    let record = record_for("k4-direct-refused");
    assert_eq!(record["failure"], "connection.refused");
    assert_eq!(record["failure_stage"], "target");
    // A NUL is rejected locally by getaddrinfo; no DNS packet leaves the machine.
    let context = ConnInfo::default().with_process("k4-direct-dns");
    assert!(router
        .dispatch_with(&Target::new("invalid\0name", 443), &context)
        .await
        .is_err());
    let record = record_for("k4-direct-dns");
    assert_eq!(record["failure"], "connection.dns");
    assert_eq!(record["failure_stage"], "target");
}

#[tokio::test]
async fn k4_logged_tcp_and_udp_open_failures_survive_without_live_streams() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    drop(listener);
    let router = Arc::new(router(&format!("socks5,127.0.0.1,{port}")));
    let target = Target::new("127.0.0.1", 443);
    for udp in [false, true] {
        let process = format!("k4-decided-{udp}");
        let context = ConnInfo::new(
            if udp {
                crate::rule::Proto::Udp
            } else {
                crate::rule::Proto::Tcp
            },
            None,
            None,
            0,
        )
        .with_process(&process);
        let decision = router.decide_logged(&target, &context).await.unwrap();
        if udp {
            assert!(router.open_udp_decided(&decision, &target).await.is_err());
        } else {
            assert!(router
                .connect_decided(&decision, &target, &context)
                .await
                .is_err());
        }
        let record = record_for(&process);
        assert_eq!(record["failure"], "connection.refused");
        assert_eq!(record["failure_stage"], "node");
        assert!(record["end_ms"].as_u64().is_some());
    }
}

#[tokio::test]
async fn k4_relay_prefix_target_is_another_node() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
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
    let config = crate::config::Config::parse(&format!("[Proxy]\nEntry=socks5,127.0.0.1,{port}\nExit=socks5,127.0.0.1,9\n[Proxy Group]\nChain=relay,Entry,Exit\n[Rule]\nFINAL,Chain\n")).unwrap();
    let router = crate::router::Router::new(&config).unwrap();
    fails(&router, "k4-relay-prefix", "connection.refused", "node").await;
    server.await.unwrap();
}

#[tokio::test]
async fn k4_proxy_certificate_failure_is_node_tls() {
    let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let key = rustls::pki_types::PrivateKeyDer::Pkcs8(rustls::pki_types::PrivatePkcs8KeyDer::from(
        cert.key_pair.serialize_der(),
    ));
    let config = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_no_client_auth()
    .with_single_cert(vec![cert.cert.der().clone()], key)
    .unwrap();
    let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(config));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = tokio::spawn(async move {
        let (wire, _) = listener.accept().await.unwrap();
        let _ = acceptor.accept(wire).await;
    });
    fails(
        &router(&format!("https,127.0.0.1,{port},sni=localhost")),
        "k4-proxy-tls",
        "connection.tls",
        "node",
    )
    .await;
    server.await.unwrap();
}
