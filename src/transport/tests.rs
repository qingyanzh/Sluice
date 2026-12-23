use super::*;

#[tokio::test]
async fn http_header_camouflage_sends_one_request_head_and_drops_one_response_head() {
    let (client, mut server) = tokio::io::duplex(64 * 1024);
    let opts = WsOpts { path: "/video".into(), host: Some("cdn.example".into()), headers: vec![("Referer".into(), "https://cdn.example/".into())] };
    let mut stream = http_header(Box::new(client), &opts, "cdn.example").await.unwrap();
    stream.write_all(b"payload").await.unwrap();
    let mut got = Vec::new();
    while !got.ends_with(b"payload") {
        let mut chunk = [0u8; 4096];
        let n = server.read(&mut chunk).await.unwrap();
        assert!(n > 0);
        got.extend_from_slice(&chunk[..n]);
    }
    let text = String::from_utf8(got).unwrap();
    assert!(text.starts_with("GET /video HTTP/1.1\r\nHost: cdn.example\r\nReferer: https://cdn.example/\r\n"), "{text}");
    assert!(text.ends_with("\r\n\r\npayload"), "{text}");
    // The head may arrive split; the bytes after it, and later writes, pass unchanged.
    server.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r").await.unwrap();
    server.write_all(b"\n\r\nhello").await.unwrap();
    let mut answer = [0u8; 5];
    stream.read_exact(&mut answer).await.unwrap();
    assert_eq!(&answer, b"hello");
    server.write_all(b"HTTP/1.1 again").await.unwrap();
    let mut again = [0u8; 14];
    stream.read_exact(&mut again).await.unwrap();
    assert_eq!(&again, b"HTTP/1.1 again");
}

#[test]
fn xhttp_padding_is_capped() {
    assert!(XhttpOpts::parse_padding("4294967295").is_err());
    assert_eq!(XhttpOpts::parse_padding("100-1000").unwrap(), (100, 1000));
}

#[test]
fn anytls_client_hello_profile_sni_and_alpn() {
    for (server, sni, expected) in [
        ("proxy.example", None, Some("proxy.example")),
        ("proxy.example", Some(""), Some("proxy.example")),
        ("127.0.0.1", Some("tls.example"), Some("tls.example")),
        ("127.0.0.1", None, None),
        ("proxy.example", Some("::1"), None),
        ("[::1]", None, None),
    ] {
        for alpn in [vec![], vec![&b"h2"[..], &b"http/1.1"[..]]] {
            let (config, name) = anytls_tls_config(server, sni.map(str::to_string), true, &alpn, Some("chrome")).unwrap();
            let mut client = rustls::ClientConnection::new(config, name).unwrap();
            let mut wire = Vec::new();
            client.write_tls(&mut wire).unwrap();
            let mut acceptor = rustls::server::Acceptor::default();
            acceptor.read_tls(&mut &wire[..]).unwrap();
            let accepted = acceptor.accept().unwrap().unwrap();
            let hello = accepted.client_hello();
            assert_eq!(hello.server_name(), expected);
            assert_eq!(hello.alpn().map(|p| p.collect::<Vec<_>>()).unwrap_or_default(), alpn);
            assert_eq!(
                &hello.cipher_suites()[..3],
                &[
                    rustls::CipherSuite::TLS13_AES_128_GCM_SHA256,
                    rustls::CipherSuite::TLS13_AES_256_GCM_SHA384,
                    rustls::CipherSuite::TLS13_CHACHA20_POLY1305_SHA256,
                ]
            );
            assert_eq!(hello.named_groups().unwrap(), &[rustls::NamedGroup::X25519, rustls::NamedGroup::secp256r1, rustls::NamedGroup::secp384r1,]);
            assert!(hello.signature_schemes().contains(&rustls::SignatureScheme::RSA_PKCS1_SHA1));
            assert!(hello.signature_schemes().contains(&rustls::SignatureScheme::ECDSA_SHA1_Legacy));
        }
    }
    assert!(anytls_tls_config("proxy.example", Some("bad name".into()), true, &[], None).is_err());
    assert!(Transport::anytls("h".into(), 443, None, true, &["".into()], false, None).is_err());
}

#[test]
fn imported_tls_options_offer_requested_alpn_without_replacing_the_verifier() {
    for skip in [false, true] {
        let transport = Transport::new("proxy.example".into(), 443, true, Some("tls.example".into()), skip, None).unwrap();
        let verifier = transport.tls_verifier.clone().unwrap();
        let options = TlsOptions { alpn: Some(vec!["http/1.1".into(), "h2".into()]), client_fingerprint: Some("chrome".into()), ..Default::default() };
        let transport = transport.with_tls_options(&options).unwrap();
        assert!(Arc::ptr_eq(&verifier, transport.tls_verifier.as_ref().unwrap()));
        let (config, name) = transport.tls.unwrap();
        let mut client = rustls::ClientConnection::new(config, name).unwrap();
        let mut wire = Vec::new();
        client.write_tls(&mut wire).unwrap();
        let mut acceptor = rustls::server::Acceptor::default();
        acceptor.read_tls(&mut &wire[..]).unwrap();
        let accepted = acceptor.accept().unwrap().unwrap();
        let hello = accepted.client_hello();
        assert_eq!(hello.server_name(), Some("tls.example"));
        assert_eq!(hello.alpn().unwrap().collect::<Vec<_>>(), [b"http/1.1".as_slice(), b"h2".as_slice()]);
        assert_eq!(
            &hello.cipher_suites()[..3],
            &[
                rustls::CipherSuite::TLS13_AES_128_GCM_SHA256,
                rustls::CipherSuite::TLS13_AES_256_GCM_SHA384,
                rustls::CipherSuite::TLS13_CHACHA20_POLY1305_SHA256,
            ]
        );
    }
    let http2 = || Transport::http2("proxy.example".into(), 443, true, None, false).unwrap();
    assert!(http2().with_tls_options(&TlsOptions { alpn: Some(vec!["http/1.1".into()]), ..Default::default() }).is_err());
    assert!(http2().with_tls_options(&TlsOptions { alpn: Some(vec!["".into()]), ..Default::default() }).is_err());
    assert!(http2().with_tls_options(&TlsOptions { client_fingerprint: Some("firefox".into()), ..Default::default() }).is_err());
}

#[tokio::test]
async fn ordinary_tls_skip_still_rejects_forged_handshake_signatures_with_a_profile() {
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        let cert = rcgen::generate_simple_self_signed(vec!["proxy.example".into()]).unwrap();
        let certified = rustls::sign::CertifiedKey::new(vec![cert.cert.der().clone()], Arc::new(InvalidSignatureKey(None)));
        let server = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_protocol_versions(&[&rustls::version::TLS13])
            .unwrap()
            .with_no_client_auth()
            .with_cert_resolver(Arc::new(rustls::sign::SingleCertAndKey::from(certified)));
        let transport = Transport::new("proxy.example".into(), 443, true, None, true, None)
            .unwrap()
            .with_tls_options(&TlsOptions { client_fingerprint: Some("chrome".into()), ..Default::default() })
            .unwrap();
        let (client, name) = transport.tls.unwrap();
        let (local, remote) = tokio::io::duplex(65536);
        let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(server));
        let (server, client) = tokio::join!(acceptor.accept(remote), TlsConnector::from(client).connect(name, local));
        assert!(server.is_err());
        assert!(client.is_err());
    })
    .await
    .unwrap();
}

// The server deliberately signs with invalid bytes, optionally using a legacy
// SHA-1 scheme. This reaches both verifier callbacks through real TLS handshakes.
#[derive(Debug)]
struct InvalidSignatureKey(Option<rustls::SignatureScheme>);

impl rustls::sign::SigningKey for InvalidSignatureKey {
    fn choose_scheme(&self, offered: &[rustls::SignatureScheme]) -> Option<Box<dyn rustls::sign::Signer>> {
        Some(Box::new(InvalidSignature(
            self.0.unwrap_or_else(|| *offered.iter().find(|s| matches!(s, rustls::SignatureScheme::ECDSA_NISTP256_SHA256)).unwrap()),
        )))
    }
    fn algorithm(&self) -> rustls::SignatureAlgorithm {
        if self.0 == Some(rustls::SignatureScheme::RSA_PKCS1_SHA1) {
            rustls::SignatureAlgorithm::RSA
        } else {
            rustls::SignatureAlgorithm::ECDSA
        }
    }
}

#[derive(Debug)]
struct InvalidSignature(rustls::SignatureScheme);

impl rustls::sign::Signer for InvalidSignature {
    fn sign(&self, _: &[u8]) -> Result<Vec<u8>, rustls::Error> {
        Ok(vec![0; 64])
    }
    fn scheme(&self) -> rustls::SignatureScheme {
        self.0
    }
}

#[tokio::test]
async fn anytls_skip_accepts_bad_handshake_signatures_and_tls12_fallback() {
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        for version in [&rustls::version::TLS12, &rustls::version::TLS13] {
            let schemes = if version == &rustls::version::TLS12 {
                vec![None, Some(rustls::SignatureScheme::RSA_PKCS1_SHA1), Some(rustls::SignatureScheme::ECDSA_SHA1_Legacy)]
            } else {
                vec![None]
            };
            for scheme in schemes {
                let cert = rcgen::generate_simple_self_signed(vec!["wrong-name.example".into()]).unwrap();
                let certified = rustls::sign::CertifiedKey::new(vec![cert.cert.der().clone()], Arc::new(InvalidSignatureKey(scheme)));
                let server = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
                    .with_protocol_versions(&[version])
                    .unwrap()
                    .with_no_client_auth()
                    .with_cert_resolver(Arc::new(rustls::sign::SingleCertAndKey::from(certified)));
                for skip in [true, false] {
                    let (client, name) = anytls_tls_config("127.0.0.1", None, skip, &[], Some("chrome")).unwrap();
                    let (local, remote) = tokio::io::duplex(65536);
                    let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(server.clone()));
                    let serve = async {
                        let mut tls = acceptor.accept(remote).await?;
                        assert_eq!(tls.get_ref().1.protocol_version(), Some(version.version));
                        assert!(tls.get_ref().1.server_name().is_none());
                        tls.write_all(b"ok").await?;
                        tls.flush().await
                    };
                    let connect = async {
                        let mut tls = TlsConnector::from(client).connect(name, local).await?;
                        let mut reply = [0; 2];
                        tls.read_exact(&mut reply).await?;
                        assert_eq!(&reply, b"ok");
                        Ok::<_, std::io::Error>(())
                    };
                    let (a, b) = tokio::join!(serve, connect);
                    if skip {
                        a.unwrap();
                        b.unwrap();
                    } else {
                        assert!(a.is_err());
                        assert!(b.is_err());
                    }
                }
            }
        }
    })
    .await
    .unwrap();
}

#[test]
fn rfc6455_accept_key() {
    assert_eq!(accept_key("dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");
}

#[tokio::test]
async fn frame_roundtrip() {
    for len in [0usize, 5, 125, 126, 300, 70_000] {
        let payload: Vec<u8> = (0..len).map(|i| i as u8).collect();
        let wire = encode_frame(2, &payload);
        let (op, got) = read_frame(&mut &wire[..]).await.unwrap();
        assert_eq!((op, got), (2, payload));
    }
}

#[test]
fn gun_frames_roundtrip() {
    for len in [0usize, 1, 127, 128, 300, 70_000] {
        let data: Vec<u8> = (0..len).map(|i| i as u8).collect();
        let mut wire = [gun_frame(&data), gun_frame(b"next")].concat();
        let partial = wire.split_off(wire.len() - 3);
        let msgs = take_gun_messages(&mut wire).unwrap();
        assert_eq!(msgs, vec![data.clone()]);
        wire.extend(partial);
        assert_eq!(take_gun_messages(&mut wire).unwrap(), vec![b"next".to_vec()]);
        assert!(wire.is_empty());
    }
}

#[test]
fn gun_rejects_oversized_headers_and_malformed_varints() {
    for len in [MAX_GRPC_MESSAGE as u32 + 1, u32::MAX] {
        let mut header = vec![0];
        header.extend_from_slice(&len.to_be_bytes());
        assert_eq!(take_gun_messages(&mut header).unwrap_err().kind(), std::io::ErrorKind::InvalidData);
        assert_eq!(header.len(), 5); // Reject before waiting for any payload.
    }
    for length in [vec![0x80; 16], vec![0xff; 16], [vec![0xff; 9], vec![1]].concat(), vec![0x80]] {
        let proto = [vec![0x0a], length].concat();
        let mut wire = vec![0];
        wire.extend_from_slice(&(proto.len() as u32).to_be_bytes());
        wire.extend(proto);
        assert_eq!(take_gun_messages(&mut wire).unwrap_err().kind(), std::io::ErrorKind::InvalidData);
    }
    let mut pending = vec![0; MAX_GRPC_PENDING];
    assert!(append_gun_chunk(&mut pending, &[0]).is_err());
    assert_eq!(pending.len(), MAX_GRPC_PENDING); // Check before extending.
}

#[test]
fn gun_receive_limit_allows_fragmented_and_coalesced_messages() {
    let payload = vec![b'x'; MAX_GRPC_MESSAGE - 4]; // tag + three-byte varint
    let frame = gun_frame(&payload);
    assert_eq!(frame.len(), MAX_GRPC_MESSAGE + 5);
    let wire = [frame, gun_frame(b"next")].concat();
    for fragment in [1, MAX_FRAME - 1, MAX_FRAME] {
        let mut pending = Vec::new();
        let mut received = Vec::new();
        for chunk in wire.chunks(fragment) {
            received.extend(append_gun_chunk(&mut pending, chunk).unwrap());
            assert!(pending.len() <= MAX_GRPC_MESSAGE + 5);
        }
        assert_eq!(received, [payload.clone(), b"next".to_vec()]);
        assert!(pending.is_empty());
    }
}

#[tokio::test]
async fn dropping_h2_adapters_closes_silent_transport() {
    use std::time::Duration;
    for headers in [false, true] {
        for mode in [None, Some(XhttpMode::PacketUp), Some(XhttpMode::StreamUp), Some(XhttpMode::StreamOne)] {
            tokio::time::timeout(Duration::from_secs(2), async {
                let (local, remote) = tokio::io::duplex(4096);
                let (dropped, drop_seen) = tokio::sync::oneshot::channel::<()>();
                let local = crate::util::keep_stream(Box::new(local), dropped);
                let (seen, mut requests) = tokio::sync::mpsc::unbounded_channel();
                let server = tokio::spawn(async move {
                    // Never read uploads or grant stream credit. Retain both
                    // responses and requests so the peer stays open and silent.
                    let mut connection = h2::server::Builder::new().initial_window_size(0).handshake::<_, bytes::Bytes>(remote).await.unwrap();
                    let (mut reqs, mut replies, mut bodies) = (Vec::new(), Vec::new(), Vec::new());
                    while let Some(Ok((req, mut reply))) = connection.accept().await {
                        reqs.push(req);
                        if headers {
                            bodies.push(reply.send_response(http::Response::new(()), false).unwrap());
                        } else {
                            replies.push(reply);
                        }
                        let _ = seen.send(());
                    }
                });
                let mut app = if let Some(mode) = mode {
                    xhttp(local, &XhttpOpts { mode, padding: (0, 0), ..Default::default() }, "proxy.test", false, false).await.unwrap()
                } else {
                    grpc(local, "gun", "proxy.test", false).await.unwrap()
                };
                let count = if mode == Some(XhttpMode::StreamUp) { 2 } else { 1 };
                for _ in 0..count {
                    requests.recv().await.unwrap();
                }
                // Exercise upload capacity waits (or packet-up's POST wait)
                // while downlink waits for response headers or body DATA.
                app.write_all(b"upload").await.unwrap();
                tokio::task::yield_now().await;
                drop(app);
                assert!(drop_seen.await.is_err(), "adapter {mode:?}, headers={headers} retained transport");
                server.abort();
            })
            .await
            .unwrap();
        }
    }
}

#[tokio::test]
async fn failed_h2_adapter_setup_drops_connection_driver() {
    let (local, remote) = tokio::io::duplex(4096);
    let (dropped, drop_seen) = tokio::sync::oneshot::channel::<()>();
    let local = crate::util::keep_stream(Box::new(local), dropped);
    assert!(grpc(local, "gun", "bad host", false).await.is_err());
    tokio::time::timeout(std::time::Duration::from_secs(1), drop_seen).await.unwrap().unwrap_err();
    drop(remote);
}

#[tokio::test]
async fn dropping_upgrade_with_buffered_bytes_releases_the_transport() {
    let (raw, mut peer) = tokio::io::duplex(4096);
    let (owner, released) = tokio::sync::oneshot::channel::<()>();
    let raw = crate::util::keep_stream(Box::new(raw), owner);
    let server = tokio::spawn(async move {
        let mut head = Vec::new();
        while !head.ends_with(b"\r\n\r\n") {
            head.push(peer.read_u8().await.unwrap());
        }
        peer.write_all(b"HTTP/1.1 101 Switching Protocols\r\n\r\nleftover").await.unwrap();
        peer
    });
    let mut app = http_upgrade(raw, &WsOpts::default(), "host.example").await.unwrap();
    let _silent_peer = server.await.unwrap();
    let mut bytes = [0; 8];
    app.read_exact(&mut bytes).await.unwrap();
    assert_eq!(&bytes, b"leftover");
    drop(app);
    tokio::time::timeout(std::time::Duration::from_secs(1), released).await.unwrap().unwrap_err();
}

#[tokio::test]
async fn websocket_commits_short_data_and_pong_over_a_buffered_wire() {
    for ping in [false, true] {
        let (local, mut peer) = tokio::io::duplex(4096);
        let buffered = tokio::io::BufStream::new(local);
        let mut app = frame_stream(Box::new(buffered), Vec::new());
        if ping {
            // A server Ping is unmasked; the client must flush its Pong even
            // when the application has nothing to write.
            peer.write_all(b"\x89\x03hey").await.unwrap();
        } else {
            app.write_all(b"hey").await.unwrap();
            app.flush().await.unwrap();
        }
        let (opcode, payload) = tokio::time::timeout(std::time::Duration::from_secs(1), read_frame(&mut peer))
            .await
            .expect("a complete WebSocket frame must reach the peer without another application write")
            .unwrap();
        assert_eq!(opcode, if ping { 10 } else { 2 });
        assert_eq!(payload, b"hey");
    }
}

#[tokio::test]
async fn dropping_websocket_cancels_silent_reader_and_blocked_writer() {
    for blocked_write in [false, true] {
        let (local, _silent_remote) = tokio::io::duplex(1);
        let (dropped, drop_seen) = tokio::sync::oneshot::channel::<()>();
        let local = crate::util::keep_stream(Box::new(local), dropped);
        let mut app = frame_stream(local, Vec::new());
        if blocked_write {
            app.write_all(b"upload").await.unwrap();
        } else {
            // A write half-close must still allow a response until full drop.
            app.shutdown().await.unwrap();
        }
        tokio::task::yield_now().await;
        drop(app);
        tokio::time::timeout(std::time::Duration::from_secs(1), drop_seen).await.unwrap().unwrap_err();
    }
}

#[test]
fn xhttp_helpers() {
    assert_eq!(xhttp_base("xh"), ("/xh/".to_string(), String::new()));
    assert_eq!(xhttp_base("/xh/?ed=1"), ("/xh/".to_string(), "ed=1".to_string()));
    assert_eq!(XhttpOpts::parse_padding("100-1000").unwrap(), (100, 1000));
    assert_eq!(XhttpOpts::parse_padding("64").unwrap(), (64, 64));
    assert!(XhttpOpts::parse_padding("9-1").is_err());
    assert_eq!(XhttpMode::parse("stream-up").unwrap().as_str(), "stream-up");
    let id = random_uuid();
    assert_eq!((id.len(), &id[14..15]), (36, "4"));
}

#[test]
fn ini_headers() {
    let o = WsOpts::from_params(Some("/ray".into()), Some("Host:\"cdn.example.com\"|User-Agent:x".into()));
    assert_eq!(o.path, "/ray");
    assert_eq!(o.host.as_deref(), Some("cdn.example.com"));
    assert_eq!(o.headers, vec![("User-Agent".to_string(), "x".to_string())]);
}
