#[allow(unused_imports)]
use tokio::io::{AsyncReadExt, AsyncWriteExt};
/// A replaced CA key is owner-only even when the old file was not, a link planted at
/// either name is replaced instead of written through, and the pair loads.
#[test]
fn a_new_ca_is_written_owner_only_without_following_links() {
    use std::os::unix::fs::PermissionsExt;
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-ca-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("ca.key"), "old").unwrap();
    std::fs::set_permissions(dir.join("ca.key"), std::fs::Permissions::from_mode(0o644)).unwrap();
    let outside = dir.join("outside.txt");
    std::fs::write(&outside, "untouched").unwrap();
    std::os::unix::fs::symlink(&outside, dir.join("ca.crt")).unwrap();
    assert!(key_exposure(&dir.join("ca.key")).is_some(), "a 644 key is reported");
    let (cert, key) = Ca::generate().unwrap();
    write_ca(&dir, &cert, &key).unwrap();
    assert_eq!(std::fs::metadata(dir.join("ca.key")).unwrap().permissions().mode() & 0o777, 0o600);
    assert!(key_exposure(&dir.join("ca.key")).is_none());
    assert!(!std::fs::symlink_metadata(dir.join("ca.crt")).unwrap().file_type().is_symlink());
    assert_eq!(std::fs::read_to_string(&outside).unwrap(), "untouched");
    Ca::from_pem(&std::fs::read_to_string(dir.join("ca.crt")).unwrap(), &std::fs::read_to_string(dir.join("ca.key")).unwrap()).unwrap();
    assert!(std::fs::read_dir(&dir).unwrap().all(|e| !e.unwrap().file_name().to_string_lossy().starts_with('.')), "no staging files left");
}

use super::*;

#[tokio::test]
async fn k4_mitm_origin_tls_failure_is_recorded_as_target_tls() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let peer = tokio::spawn(async move {
        let (mut wire, _) = listener.accept().await.unwrap();
        let mut hello = [0; 1024];
        let _ = wire.read(&mut hello).await;
        wire.write_all(b"HTTP/1.1 400 Plaintext\r\n\r\n").await.unwrap();
    });
    let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap()).unwrap());
    let target = Target::new("127.0.0.1", port);
    let context = ConnInfo::new(Proto::Https, None, None, 443).with_process("k4-mitm-tls");
    let decision = router.decide_logged(&target, &context).await.unwrap();
    let session = Session::new(router, ConnInfo::new(Proto::Https, None, None, 443), "https", target.clone());
    assert!(session.connect(&decision, &target, &context, true, false).await.is_err());
    assert_eq!(
        *decision.traffic.failure.lock(),
        Some(crate::connection_failure::Failure::new(crate::connection_failure::Code::Tls, crate::connection_failure::Stage::Target))
    );
    assert!(decision.traffic.ended_ms.load(std::sync::atomic::Ordering::Relaxed) > 0);
    peer.await.unwrap();
}

#[tokio::test]
async fn upstream_setup_deadline_closes_stalled_proxy_and_origin_tls() {
    use tokio::io::AsyncReadExt;
    for stalled_open in [false, true] {
        let (client, mut server) = tokio::io::duplex(4096);
        let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap()).unwrap());
        let target = Target::new("origin.test", 443);
        let session = Session::new(router, ConnInfo::new(Proto::Https, None, None, 443), "https", target.clone());
        let peer = tokio::spawn(async move {
            let mut bytes = Vec::new();
            server.read_to_end(&mut bytes).await.unwrap();
            assert_eq!(bytes.is_empty(), stalled_open, "origin TLS starts only after outbound setup");
        });
        let opening = async move {
            if stalled_open {
                std::future::pending::<()>().await;
            }
            Ok(Some(Box::new(client) as BoxStream))
        };
        let result = session.setup_upstream(opening, &target, true, false, Duration::from_millis(60)).await;
        assert!(matches!(result, Err(ref error) if error.to_string().contains("setup timed out")));
        let failure = crate::connection_failure::Failure::of(
            result.as_ref().err().unwrap(),
            crate::connection_failure::Stage::Node,
            crate::connection_failure::Code::Failed,
        );
        assert_eq!(failure.code, crate::connection_failure::Code::Timeout);
        assert_eq!(failure.stage, if stalled_open { crate::connection_failure::Stage::Node } else { crate::connection_failure::Stage::Target });
        tokio::time::timeout(Duration::from_secs(2), peer).await.expect("timing out drops the upstream socket").unwrap();
    }
}

async fn test_sender(h2: bool, stream: tokio::io::DuplexStream) -> Sender {
    let io = TokioIo::new(stream);
    if h2 {
        let (sender, connection) = hyper::client::conn::http2::handshake(TokioExecutor::new(), io).await.unwrap();
        tokio::spawn(connection);
        Sender::H2(sender)
    } else {
        let (sender, connection) = hyper::client::conn::http1::handshake(io).await.unwrap();
        tokio::spawn(connection);
        Sender::H1(sender)
    }
}

async fn test_send(sender: &mut Sender, body: Body, timeout: Duration) -> Result<Response<Incoming>> {
    let (body, uploaded) = upload_body(body);
    let request = Request::post("http://test/upload").header(header::HOST, "test").body(body).unwrap();
    response_headers(
        async {
            match sender {
                Sender::H1(sender) => sender.send_request(request).await,
                Sender::H2(sender) => sender.send_request(request).await,
            }
        },
        uploaded,
        timeout,
    )
    .await
}

#[tokio::test]
async fn silent_response_headers_time_out_for_http1_and_http2() {
    for h2 in [false, true] {
        let (client, server) = tokio::io::duplex(4096);
        let service = hyper::service::service_fn(|request: Request<Incoming>| async {
            request.into_body().collect().await.unwrap();
            std::future::pending::<Result<Response<Body>, Infallible>>().await
        });
        let peer = tokio::spawn(async move {
            if h2 {
                let _ = hyper::server::conn::http2::Builder::new(TokioExecutor::new()).serve_connection(TokioIo::new(server), service).await;
            } else {
                let _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(server), service).await;
            }
        });
        let mut sender = test_sender(h2, client).await;
        let result = test_send(&mut sender, full(b"uploaded".to_vec()), Duration::from_millis(60)).await;
        assert!(matches!(result, Err(ref error) if error.to_string().contains("response headers timed out")));
        drop(sender);
        peer.abort();
    }
}

#[tokio::test]
async fn response_deadline_excludes_slow_uploads_and_streaming_responses() {
    for h2 in [false, true] {
        let (client, server) = tokio::io::duplex(4096);
        let service = hyper::service::service_fn(|request: Request<Incoming>| async {
            let body = request.into_body().collect().await.unwrap().to_bytes();
            assert_eq!(body, "slow upload");
            // Headers arrive immediately, but the response body takes longer
            // than the header budget and must still be delivered completely.
            let stream = futures_util::stream::once(async {
                tokio::time::sleep(Duration::from_millis(120)).await;
                Ok::<_, hyper::Error>(hyper::body::Frame::data(Bytes::from_static(b"slow response")))
            });
            Ok::<_, Infallible>(Response::new(http_body_util::StreamBody::new(stream).boxed()))
        });
        let peer = tokio::spawn(async move {
            if h2 {
                let _ = hyper::server::conn::http2::Builder::new(TokioExecutor::new()).serve_connection(TokioIo::new(server), service).await;
            } else {
                let _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(server), service).await;
            }
        });
        let mut sender = test_sender(h2, client).await;
        let stream = futures_util::stream::once(async {
            tokio::time::sleep(Duration::from_millis(120)).await;
            Ok::<_, hyper::Error>(hyper::body::Frame::data(Bytes::from_static(b"slow upload")))
        });
        let upload = http_body_util::StreamBody::new(stream).boxed();
        let response = test_send(&mut sender, upload, Duration::from_millis(60)).await.unwrap();
        assert_eq!(response.into_body().collect().await.unwrap().to_bytes(), "slow response");
        drop(sender);
        peer.abort();
    }
}

#[tokio::test]
async fn early_response_does_not_wait_for_upload_completion() {
    for h2 in [false, true] {
        let (client, server) = tokio::io::duplex(4096);
        let service = hyper::service::service_fn(|_request: Request<Incoming>| async { Ok::<_, Infallible>(simple(StatusCode::PAYLOAD_TOO_LARGE, None)) });
        let peer = tokio::spawn(async move {
            if h2 {
                let _ = hyper::server::conn::http2::Builder::new(TokioExecutor::new()).serve_connection(TokioIo::new(server), service).await;
            } else {
                let _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(server), service).await;
            }
        });
        let mut sender = test_sender(h2, client).await;
        let stream = futures_util::stream::pending::<Result<hyper::body::Frame<Bytes>, hyper::Error>>();
        let response =
            tokio::time::timeout(Duration::from_secs(1), test_send(&mut sender, http_body_util::StreamBody::new(stream).boxed(), Duration::from_millis(60)))
                .await
                .expect("an early reply does not wait for the upload")
                .unwrap();
        assert_eq!(response.status(), StatusCode::PAYLOAD_TOO_LARGE);
        drop(sender);
        peer.abort();
    }
}

fn cfg(hosts: &str) -> MitmConfig {
    let mut c = MitmConfig::new();
    c.set("hostname", hosts);
    c
}

fn test_ca() -> Ca {
    let (c, k) = Ca::generate().unwrap();
    Ca::from_pem(&c, &k).unwrap()
}

#[test]
fn hostname_patterns() {
    let m = Mitm::with_ca(&cfg("*.example.com, example.org, -skip.example.com, alt.test:8443"), test_ca()).unwrap();
    assert!(m.matches("www.example.com", 443));
    assert!(m.matches("WWW.Example.com", 443));
    assert!(!m.matches("example.com", 443));
    assert!(!m.matches("www.example.com", 8443));
    assert!(m.matches("example.org", 443));
    assert!(!m.matches("skip.example.com", 443));
    assert!(m.matches("alt.test", 8443));
    assert!(!m.matches("alt.test", 443));
    assert!(glob("a*b?c", "aXXbYc") && !glob("a*b", "ac") && glob("*", ""));
}

#[test]
fn leaf_chains_to_ca() {
    let m = Mitm::with_ca(&cfg("*"), test_ca()).unwrap();
    let a = m.server_config("a.test").unwrap();
    assert!(Arc::ptr_eq(&a, &m.server_config("a.test").unwrap()));
    assert_eq!(a.alpn_protocols[0], b"h2");
    m.ca.leaf("127.0.0.1", &m.leaf_key).unwrap();
}

#[test]
fn p12_ca() {
    // A PKCS#12 bundle of a freshly generated CA, written by p12-keystore itself.
    let (c, k) = Ca::generate().unwrap();
    let key = KeyPair::from_pem(&k).unwrap();
    let cert = p12_keystore::Certificate::from_der(&pem_block(&c, "CERTIFICATE").unwrap()).unwrap();
    let mut ks = p12_keystore::KeyStore::new();
    ks.add_entry("ca", p12_keystore::KeyStoreEntry::PrivateKeyChain(p12_keystore::PrivateKeyChain::new(key.serialize_der(), [1u8; 20], [cert])));
    let der = ks.writer("pw").write().unwrap();
    let b64 = base64::engine::general_purpose::STANDARD.encode(&der);
    let mut mc = cfg("*");
    mc.ca_p12 = Some(b64);
    mc.ca_passphrase = Some("pw".into());
    let ca = Ca::load(&mc).unwrap();
    ca.leaf("x.test", &key).unwrap();
    mc.ca_passphrase = Some("wrong".into());
    assert!(Ca::load(&mc).is_err());
}

/// A TLS origin on loopback echoing the `x-sluice` request header in its body.
async fn origin() -> u16 {
    let ca = test_ca();
    let key = KeyPair::generate_for(&rcgen::PKCS_ECDSA_P256_SHA256).unwrap();
    let leaf = ca.leaf("127.0.0.1", &key).unwrap();
    let mut sc = ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![leaf], PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key.serialize_der())))
        .unwrap();
    sc.alpn_protocols = vec![b"http/1.1".to_vec()];
    let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(sc));
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    tokio::spawn(async move {
        loop {
            let (s, _) = l.accept().await.unwrap();
            let acceptor = acceptor.clone();
            tokio::spawn(async move {
                let tls = acceptor.accept(s).await.unwrap();
                let svc = hyper::service::service_fn(|req: Request<Incoming>| async move {
                    let echo = req.headers().get("x-sluice").map_or("none".to_string(), |v| v.to_str().unwrap().to_string());
                    let mut r = Response::new(Full::new(Bytes::from(format!("Example {echo} {}", req.uri().path()))));
                    r.headers_mut().insert("server", HeaderValue::from_static("origin"));
                    Ok::<_, Infallible>(r)
                });
                let _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(tls), svc).await;
            });
        }
    });
    port
}

#[tokio::test]
async fn sni_sniff_preserves_client_hello_and_plaintext() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mitm = Mitm::with_ca(&cfg("matched.test"), test_ca()).unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(mitm.ca.cert_der.clone()).unwrap();
    let cc = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_root_certificates(roots)
        .with_no_client_auth();
    let (client, mut server) = tokio::io::duplex(65536);
    let client = tokio::spawn(async move {
        let mut tls = tokio_rustls::TlsConnector::from(Arc::new(cc)).connect("matched.test".try_into().unwrap(), client).await.unwrap();
        tls.write_all(b"hello").await.unwrap();
        let mut ack = [0];
        tls.read_exact(&mut ack).await.unwrap();
    });
    let (prefix, name) = sniff_tls(&mut server).await;
    assert_eq!(name.as_deref(), Some("matched.test"));
    let mut tls = tokio_rustls::TlsAcceptor::from(mitm.server_config("matched.test").unwrap()).accept(Prefixed::new(prefix, server)).await.unwrap();
    let mut text = [0; 5];
    tls.read_exact(&mut text).await.unwrap();
    assert_eq!(&text, b"hello");
    tls.write_all(b"!").await.unwrap();
    client.await.unwrap();
    let (mut sender, mut receiver) = tokio::io::duplex(64);
    sender.write_all(b"not tls").await.unwrap();
    let (prefix, name) = sniff_tls(&mut receiver).await;
    assert!(name.is_none());
    assert_eq!(prefix, b"not tls");
}

#[tokio::test]
async fn tcp_stun_sniff_preserves_fragmented_headers_before_routing() {
    use tokio::io::AsyncWriteExt;
    let request: Vec<u8> = [0, 1, 0, 0, 0x21, 0x12, 0xA4, 0x42].into_iter().chain([0; 12]).collect();
    let (mut sender, mut receiver) = tokio::io::duplex(64);
    let expected = request.clone();
    let send = tokio::spawn(async move {
        for chunk in [0..1, 1..7, 7..20] {
            sender.write_all(&request[chunk]).await.unwrap();
            tokio::task::yield_now().await;
        }
    });
    let (prefix, name) = sniff_tcp_name(&mut receiver, true, false).await;
    send.await.unwrap();
    assert!(name.is_none());
    assert_eq!(prefix, expected);
    assert!(crate::guard::is_stun_request_prefix(&prefix));
    let mut coalesced = prefix.clone();
    coalesced.extend_from_slice(&prefix);
    assert!(crate::guard::is_stun_request_prefix(&coalesced));
    assert!(!crate::guard::is_stun_request(&coalesced));
}

#[tokio::test]
async fn http3_decrypts_verified_quic_and_applies_rewrites_and_url_rules() {
    use bytes::Buf;
    let port = origin().await;
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-h3-mitm-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&dir).unwrap();
    let (cert, key) = Ca::generate().unwrap();
    std::fs::write(dir.join("ca.crt"), &cert).unwrap();
    std::fs::write(dir.join("ca.key"), &key).unwrap();
    let config = crate::config::Config::parse(&format!(
        "[MITM]\nhostname=127.0.0.1:{port}\nca-cert={d}/ca.crt\nca-key={d}/ca.key\nskip-server-cert-verify=true\n\
             [Header Rewrite]\nhttp-request ^https://127\\.0\\.0\\.1 header-add X-Sluice yes\nhttp-response ^https://127\\.0\\.0\\.1 header-del Server\n\
             [Body Rewrite]\nhttp-response ^https://127\\.0\\.0\\.1 Example Sluice\n\
             [Rule]\nURL-REGEX,^https://127\\.0\\.0\\.1:\\d+/blocked,REJECT\nFINAL,DIRECT\n",
        d = dir.display()
    ))
    .unwrap();
    let router = Arc::new(Router::new(&config).unwrap());
    let (client_pipe, server_pipe) = crate::udp::pipe_pair();
    let client_addr: std::net::SocketAddr = "127.0.0.1:32001".parse().unwrap();
    let server_addr: std::net::SocketAddr = "127.0.0.1:443".parse().unwrap();
    let service = tokio::spawn(serve_quic(
        server_pipe,
        client_addr,
        router.clone(),
        Target::new("127.0.0.1", port),
        ConnInfo::new(Proto::Quic, Some(client_addr), None, port),
    ));
    let socket = crate::quic_pipe::DatagramSocket::new(client_pipe, server_addr, server_addr.into());
    let mut endpoint = quinn::Endpoint::new_with_abstract_socket(quinn::EndpointConfig::default(), None, socket, Arc::new(quinn::TokioRuntime)).unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(CertificateDer::from(pem_block(&cert, "CERTIFICATE").unwrap())).unwrap();
    let mut tls = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_root_certificates(roots)
        .with_no_client_auth();
    tls.alpn_protocols = vec![b"h3".to_vec()];
    endpoint.set_default_client_config(quinn::ClientConfig::new(Arc::new(quinn::crypto::rustls::QuicClientConfig::try_from(tls).unwrap())));
    let connection = tokio::time::timeout(std::time::Duration::from_secs(5), endpoint.connect(server_addr, "127.0.0.1").unwrap()).await.unwrap().unwrap();
    let (mut driver, mut sender) = h3::client::new(h3_quinn::Connection::new(connection)).await.unwrap();
    let driver = tokio::spawn(async move { driver.wait_idle().await });
    for (path, status, expected) in [("/new", StatusCode::OK, Some("Sluice yes /new")), ("/blocked", StatusCode::FORBIDDEN, None)] {
        let mut request = sender.send_request(Request::get(format!("https://127.0.0.1:{port}{path}")).body(()).unwrap()).await.unwrap();
        request.finish().await.unwrap();
        let response = tokio::time::timeout(std::time::Duration::from_secs(5), request.recv_response()).await.unwrap().unwrap();
        assert_eq!(response.status(), status);
        assert!(!response.headers().contains_key("server"));
        let mut body = Vec::new();
        while let Some(mut data) = request.recv_data().await.unwrap() {
            body.extend_from_slice(&data.copy_to_bytes(data.remaining()));
        }
        if let Some(expected) = expected {
            assert_eq!(body, expected.as_bytes());
        }
    }
    drop(sender);
    endpoint.close(0u32.into(), b"done");
    driver.abort();
    service.abort();
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn http3_early_response_survives_a_streaming_post_and_receive_backpressure() {
    use bytes::Buf;
    use std::time::Duration;
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-h3-early-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&dir).unwrap();
    let (cert, key) = Ca::generate().unwrap();
    std::fs::write(dir.join("ca.crt"), &cert).unwrap();
    std::fs::write(dir.join("ca.key"), key).unwrap();
    let response_body = "x".repeat(512 * 1024);
    let config = crate::config::Config::parse(&format!(
        "[MITM]\nhostname=early.test\nca-cert={d}/ca.crt\nca-key={d}/ca.key\n\
             [Map Local]\n^https://early.test/early data-type=text, data={response_body}\n\
             [Rule]\nFINAL,DIRECT\n",
        d = dir.display()
    ))
    .unwrap();
    let router = Arc::new(Router::new(&config).unwrap());
    let (client_pipe, server_pipe) = crate::udp::pipe_pair();
    let client_addr = "127.0.0.1:32002".parse().unwrap();
    let server_addr = "127.0.0.1:443".parse().unwrap();
    let service =
        tokio::spawn(serve_quic(server_pipe, client_addr, router, Target::new("early.test", 443), ConnInfo::new(Proto::Quic, Some(client_addr), None, 443)));
    let socket = crate::quic_pipe::DatagramSocket::new(client_pipe, server_addr, server_addr.into());
    let mut endpoint = quinn::Endpoint::new_with_abstract_socket(quinn::EndpointConfig::default(), None, socket, Arc::new(quinn::TokioRuntime)).unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(CertificateDer::from(pem_block(&cert, "CERTIFICATE").unwrap())).unwrap();
    let mut tls = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_root_certificates(roots)
        .with_no_client_auth();
    tls.alpn_protocols = vec![b"h3".to_vec()];
    let mut client = quinn::ClientConfig::new(Arc::new(quinn::crypto::rustls::QuicClientConfig::try_from(tls).unwrap()));
    let mut transport = quinn::TransportConfig::default();
    transport.stream_receive_window(65536u32.into());
    client.transport_config(Arc::new(transport));
    endpoint.set_default_client_config(client);
    let connection = endpoint.connect(server_addr, "early.test").unwrap().await.unwrap();
    let (mut driver, mut sender) = h3::client::new(h3_quinn::Connection::new(connection)).await.unwrap();
    let driver = tokio::spawn(async move { driver.wait_idle().await });
    let mut request = sender.send_request(Request::post("https://early.test/early").body(()).unwrap()).await.unwrap();
    // An early local response must not depend on the client finishing its
    // upload. Its body exceeds the receive window so sending remains pending.
    let response = tokio::time::timeout(Duration::from_secs(2), request.recv_response()).await.unwrap().unwrap();
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(response.headers()[header::CONTENT_LENGTH], response_body.len().to_string());
    // The peer may stop this unneeded upload; either outcome is valid.
    let _ = request.send_data(Bytes::from(vec![b'p'; 32000])).await;
    let _ = request.finish().await;
    let body = tokio::time::timeout(Duration::from_secs(2), async {
        let mut body = Vec::new();
        while let Some(mut data) = request.recv_data().await.unwrap() {
            body.extend_from_slice(&data.copy_to_bytes(data.remaining()));
        }
        body
    })
    .await
    .unwrap();
    assert_eq!(body, response_body.as_bytes(), "Closing an unused upload must not truncate the response");
    endpoint.close(0u32.into(), b"done");
    driver.abort();
    service.abort();
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn tls_round_trip() {
    let port = origin().await;
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-mitm-test-{}", std::process::id())));
    std::fs::create_dir_all(&dir).unwrap();
    let (c, k) = Ca::generate().unwrap();
    std::fs::write(dir.join("ca.crt"), &c).unwrap();
    std::fs::write(dir.join("ca.key"), &k).unwrap();
    let conf = format!(
        "[MITM]\nhostname = 127.0.0.1:{port}\nca-cert = {d}/ca.crt\nca-key = {d}/ca.key\nskip-server-cert-verify = true\n\
             [URL Rewrite]\n^https://127\\.0\\.0\\.1:{port}/old(.*) https://new.test/$1 302\n\
             [Header Rewrite]\nhttp-request ^https://127\\.0\\.0\\.1 header-add X-Sluice yes\n\
             http-response ^https://127\\.0\\.0\\.1 header-del Server\n\
             [Body Rewrite]\nhttp-response ^https://127\\.0\\.0\\.1 Example Sluice\n\
             [Rule]\nURL-REGEX,^https://127\\.0\\.0\\.1:\\d+/blocked,REJECT\nFINAL,DIRECT\n",
        d = dir.display()
    );
    let router = Arc::new(Router::new(&crate::config::Config::parse(&conf).unwrap()).unwrap());
    let target = Target::new("127.0.0.1", port);
    assert!(matches!(intercept_for(&router, &target), Some(Intercept::Tls)));

    let mut roots = rustls::RootCertStore::empty();
    roots.add(CertificateDer::from(pem_block(&c, "CERTIFICATE").unwrap())).unwrap();
    for h2 in [false, true] {
        let (client, server) = tokio::io::duplex(64 * 1024);
        let ctx = ConnInfo::new(Proto::Https, None, None, port);
        tokio::spawn(serve_tls(server, router.clone(), target.clone(), ctx));
        let mut cc = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_root_certificates(roots.clone())
            .with_no_client_auth();
        cc.alpn_protocols = vec![if h2 { b"h2".to_vec() } else { b"http/1.1".to_vec() }];
        let name = rustls::pki_types::ServerName::try_from("127.0.0.1").unwrap();
        let tls = tokio_rustls::TlsConnector::from(Arc::new(cc)).connect(name, client).await.expect("client trusts the leaf");
        assert_eq!(tls.get_ref().1.alpn_protocol() == Some(b"h2"), h2);
        let io = TokioIo::new(tls);
        let base = format!("https://127.0.0.1:{port}");
        let get = |path: &str| {
            let mut b = Request::get(format!("{base}{path}"));
            if !h2 {
                b = Request::get(path).header("host", format!("127.0.0.1:{port}"));
            }
            b.body(Empty::<Bytes>::new()).unwrap()
        };
        let (status, headers, body) = if h2 {
            let (mut s, conn) = hyper::client::conn::http2::handshake(TokioExecutor::new(), io).await.unwrap();
            tokio::spawn(conn);
            let mut out = Vec::new();
            for p in ["/hello", "/oldx", "/blocked"] {
                let r = s.send_request(get(p)).await.unwrap();
                let (parts, b) = r.into_parts();
                out.push((parts.status, parts.headers, b.collect().await.unwrap().to_bytes()));
            }
            (
                out.iter().map(|o| o.0).collect::<Vec<_>>(),
                out.iter().map(|o| o.1.clone()).collect::<Vec<_>>(),
                out.iter().map(|o| o.2.clone()).collect::<Vec<_>>(),
            )
        } else {
            let (mut s, conn) = hyper::client::conn::http1::handshake(io).await.unwrap();
            tokio::spawn(conn);
            let mut out = Vec::new();
            for p in ["/hello", "/oldx", "/blocked"] {
                let r = s.send_request(get(p)).await.unwrap();
                let (parts, b) = r.into_parts();
                out.push((parts.status, parts.headers, b.collect().await.unwrap().to_bytes()));
            }
            (
                out.iter().map(|o| o.0).collect::<Vec<_>>(),
                out.iter().map(|o| o.1.clone()).collect::<Vec<_>>(),
                out.iter().map(|o| o.2.clone()).collect::<Vec<_>>(),
            )
        };
        assert_eq!(status[0], StatusCode::OK, "h2={h2}");
        assert_eq!(&body[0][..], b"Sluice yes /hello", "h2={h2}");
        assert!(headers[0].get("server").is_none());
        assert_eq!(status[1], StatusCode::FOUND);
        assert_eq!(headers[1]["location"], "https://new.test/x");
        assert_eq!(status[2], StatusCode::FORBIDDEN);
    }
    let recs = crate::conns::recent();
    let hit = recs.iter().rev().find(|r| r.url.as_deref() == Some(&format!("https://127.0.0.1:{port}/hello"))).unwrap();
    assert!(hit.mitm && hit.network == "HTTPS");
    // The inspector's view of that request: what was sent and what came back.
    let exchange = crate::conns::http(hit.id).expect("decrypted requests keep their HTTP details");
    assert_eq!(exchange.method, "GET");
    assert_eq!(exchange.url, format!("https://127.0.0.1:{port}/hello"));
    assert_eq!(exchange.status, Some(200));
    assert!(exchange.duration_ms.is_some() && exchange.error.is_none());
    assert!(
        exchange.request_headers.contains(&("x-sluice".to_string(), "yes".to_string())),
        "headers as sent upstream, after rewrites: {:?}",
        exchange.request_headers
    );
    assert!(!exchange.response_headers.is_empty());
    let delivered = exchange.response_body.snapshot();
    assert_eq!(delivered.bytes, b"Sluice yes /hello", "the preview is the body as the client received it, after rewrites");
    assert_eq!(delivered.total, 17);
    assert!(!delivered.truncated() && exchange.request_body.snapshot().bytes.is_empty());
    assert_eq!(crate::conns::http(u64::MAX), None);
    let _ = std::fs::remove_dir_all(&dir);
}
