use super::*;
use std::sync::Arc;
#[tokio::test]
async fn http3_connect_uses_authority_only_and_relays_tcp_over_udp() {
    let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_no_client_auth()
    .with_single_cert(
        vec![cert.cert.der().clone()],
        rustls::pki_types::PrivateKeyDer::Pkcs8(cert.key_pair.serialize_der().into()),
    )
    .unwrap();
    tls.alpn_protocols = vec![b"h3".to_vec()];
    let endpoint = quinn::Endpoint::server(
        quinn::ServerConfig::with_crypto(Arc::new(
            quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap(),
        )),
        "127.0.0.1:0".parse().unwrap(),
    )
    .unwrap();
    let port = endpoint.local_addr().unwrap().port();
    let peer = tokio::spawn(async move {
        let connection = endpoint.accept().await.unwrap().await.unwrap();
        let mut h3 = h3::server::Connection::<_, bytes::Bytes>::new(h3_quinn::Connection::new(
            connection,
        ))
        .await
        .unwrap();
        let (request, mut stream) = h3
            .accept()
            .await
            .unwrap()
            .unwrap()
            .resolve_request()
            .await
            .unwrap();
        assert_eq!(request.method(), "CONNECT");
        assert_eq!(
            request.uri().authority().unwrap().as_str(),
            "[2001:db8::1]:443"
        );
        assert!(request.uri().scheme().is_none());
        assert!(request.uri().path_and_query().is_none());
        assert_eq!(
            request.headers()["proxy-authorization"],
            "Basic dXNlcjpwYXNz"
        );
        stream.send_response(http::Response::new(())).await.unwrap();
        let driver =
            tokio::spawn(async move { while h3.accept().await.ok().flatten().is_some() {} });
        use bytes::Buf;
        let mut received = Vec::new();
        while received.len() < 4 {
            let mut data = stream.recv_data().await.unwrap().unwrap();
            received.extend_from_slice(&data.copy_to_bytes(data.remaining()));
        }
        assert_eq!(received, b"ping");
        stream
            .send_data(bytes::Bytes::from_static(b"pong"))
            .await
            .unwrap();
        stream.finish().await.unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        driver.abort();
    });
    let config = Config::parse(
        "127.0.0.1".into(),
        port,
        &mut HashMap::from([
            ("username".into(), "user".into()),
            ("password".into(), "pass".into()),
            ("sni".into(), "localhost".into()),
            ("skip-cert-verify".into(), "true".into()),
            ("http-version".into(), "h3".into()),
        ]),
    )
    .unwrap();
    let node = TrustTunnel::new(config).unwrap();
    let mut wire = crate::quic_pipe::through(
        crate::udp::direct(),
        node.connect(&Target::new("2001:db8::1", 443)),
    )
    .await
    .unwrap();
    wire.write_all(b"ping").await.unwrap();
    let mut response = [0; 4];
    tokio::time::timeout(Duration::from_secs(3), wire.read_exact(&mut response))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&response, b"pong");
    peer.await.unwrap();
}

#[tokio::test]
async fn icmp_stream_checks_real_reply_and_does_not_report_failure_as_success() {
    for success in [true, false] {
        let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(
            vec![cert.cert.der().clone()],
            rustls::pki_types::PrivateKeyDer::Pkcs8(cert.key_pair.serialize_der().into()),
        )
        .unwrap();
        tls.alpn_protocols = vec![b"h2".to_vec()];
        let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(tls));
        let (wire, server) = tokio::io::duplex(65536);
        let peer = tokio::spawn(async move {
            let mut connection = h2::server::handshake(acceptor.accept(server).await.unwrap())
                .await
                .unwrap();
            let (request, mut response) = connection.accept().await.unwrap().unwrap();
            assert_eq!(request.uri().authority().unwrap().as_str(), "_icmp");
            assert_eq!(request.headers()["user-agent"], "macos _icmp");
            let mut send = response
                .send_response(http::Response::new(()), false)
                .unwrap();
            let driver =
                tokio::spawn(async move { while connection.accept().await.is_some() {} });
            let mut receive = request.into_body();
            let mut bytes = Vec::new();
            while bytes.len() < 23 {
                let data = receive.data().await.unwrap().unwrap();
                bytes.extend_from_slice(&data);
                receive.flow_control().release_capacity(data.len()).unwrap();
            }
            assert_eq!(&bytes[..2], &[0x12, 0x34]);
            assert_eq!(
                parse_ip(bytes[2..18].try_into().unwrap()),
                "192.0.2.1".parse::<IpAddr>().unwrap()
            );
            assert_eq!(&bytes[18..], &[0, 2, 64, 0, 4]);
            let mut reply = bytes[..20].to_vec();
            reply[18..20].copy_from_slice(if success { &[0, 0] } else { &[3, 1] });
            reply.extend_from_slice(&[0, 2]);
            send.send_data(bytes::Bytes::from(reply), true).unwrap();
            tokio::time::sleep(Duration::from_millis(100)).await;
            driver.abort();
        });
        let config = Config::parse(
            "localhost".into(),
            443,
            &mut HashMap::from([
                ("username".into(), "user".into()),
                ("password".into(), "pass".into()),
                ("skip-cert-verify".into(), "true".into()),
            ]),
        )
        .unwrap();
        let node = TrustTunnel::new(config).unwrap();
        let payload = [8, 0, 0, 0, 0x12, 0x34, 0, 2, 1, 2, 3, 4];
        let reply = crate::transport::through(
            Box::new(wire),
            node.echo("192.0.2.1".parse().unwrap(), &payload),
        )
        .await;
        if success {
            let reply = reply.unwrap();
            assert_eq!(reply[0], 0);
            assert_eq!(reply[4..], payload[4..]);
        } else {
            assert!(reply.unwrap_err().to_string().contains("type 3 code 1"));
        }
        peer.await.unwrap();
    }
}
#[tokio::test]
async fn authenticated_h2_udp_frames_preserve_ipv6_sources() {
    let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let key = rustls::pki_types::PrivateKeyDer::Pkcs8(
        rustls::pki_types::PrivatePkcs8KeyDer::from(cert.key_pair.serialize_der()),
    );
    let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_no_client_auth()
    .with_single_cert(vec![cert.cert.der().clone()], key)
    .unwrap();
    tls.alpn_protocols = vec![b"h2".to_vec()];
    let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(tls));
    let (wire, server) = tokio::io::duplex(65536);
    let peer = tokio::spawn(async move {
        let mut connection = h2::server::handshake(acceptor.accept(server).await.unwrap())
            .await
            .unwrap();
        let (request, mut response) = connection.accept().await.unwrap().unwrap();
        assert_eq!(request.uri().authority().unwrap().as_str(), "_udp2");
        assert_eq!(request.headers()["user-agent"], "macos _udp2");
        assert_eq!(
            request.headers()["proxy-authorization"],
            "Basic dXNlcjpwYXNz"
        );
        let mut send = response
            .send_response(http::Response::new(()), false)
            .unwrap();
        let driver = tokio::spawn(async move { while connection.accept().await.is_some() {} });
        let mut receive = request.into_body();
        let mut bytes = Vec::new();
        while bytes.len() < 4
            || bytes.len() < 4 + u32::from_be_bytes(bytes[..4].try_into().unwrap()) as usize
        {
            let data = receive.data().await.unwrap().unwrap();
            bytes.extend_from_slice(&data);
            receive.flow_control().release_capacity(data.len()).unwrap();
        }
        assert_eq!(&bytes[4..22], &[0; 18]);
        assert_eq!(
            parse_ip(bytes[22..38].try_into().unwrap()),
            "2001:db8::8".parse::<IpAddr>().unwrap()
        );
        assert_eq!(&bytes[40..47], b"\x06Sluice");
        assert_eq!(&bytes[47..], b"ping");
        let mut reply = Vec::new();
        reply.extend_from_slice(&40u32.to_be_bytes());
        reply.extend_from_slice(&bytes[22..40]);
        reply.extend_from_slice(&[0; 18]);
        reply.extend_from_slice(b"pong");
        send.send_data(bytes::Bytes::from(reply), false).unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        driver.abort();
    });
    let config = Config::parse(
        "localhost".into(),
        443,
        &mut HashMap::from([
            ("username".into(), "user".into()),
            ("password".into(), "pass".into()),
            ("skip-cert-verify".into(), "true".into()),
        ]),
    )
    .unwrap();
    let node = TrustTunnel::new(config).unwrap();
    let mut pipe = crate::transport::through(Box::new(wire), node.open_udp())
        .await
        .unwrap();
    pipe.tx
        .send(Packet {
            addr: Target::new("2001:db8::8", 5353),
            data: b"ping".to_vec(),
        })
        .await
        .unwrap();
    let reply = tokio::time::timeout(Duration::from_secs(3), pipe.rx.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(reply.addr.to_string(), "[2001:db8::8]:5353");
    assert_eq!(reply.data, b"pong");
    peer.await.unwrap();
}
