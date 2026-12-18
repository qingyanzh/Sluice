use super::*;
#[tokio::test]
async fn http3_mtls_assigns_addresses_dynamically_and_relays_quic_datagrams() {
    use bytes::Buf;
    let root =
        std::env::temp_dir().join(format!("sluice-masque-mtls-{}", rand::random::<u64>()));
    std::fs::create_dir_all(&root).unwrap();
    let server_cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let client_cert = rcgen::generate_simple_self_signed(vec!["sluice-client".into()]).unwrap();
    std::fs::write(root.join("ca.pem"), server_cert.cert.pem()).unwrap();
    std::fs::write(root.join("client.pem"), client_cert.cert.pem()).unwrap();
    std::fs::write(
        root.join("client.key"),
        client_cert.key_pair.serialize_pem(),
    )
    .unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(client_cert.cert.der().clone()).unwrap();
    let verifier = rustls::server::WebPkiClientVerifier::builder_with_provider(
        Arc::new(roots),
        Arc::new(rustls::crypto::ring::default_provider()),
    )
    .build()
    .unwrap();
    let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_client_cert_verifier(verifier)
    .with_single_cert(
        vec![server_cert.cert.der().clone()],
        rustls::pki_types::PrivateKeyDer::Pkcs8(server_cert.key_pair.serialize_der().into()),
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
        assert!(
            connection.peer_identity().is_some(),
            "MASQUE connection must supply a client certificate"
        );
        let mut builder = h3::server::builder();
        builder.enable_datagram(true).enable_extended_connect(true);
        let mut h3 = builder
            .build::<_, bytes::Bytes>(h3_quinn::Connection::new(connection.clone()))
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
        assert_eq!(
            request.extensions().get::<h3::ext::Protocol>().unwrap(),
            &h3::ext::Protocol::CONNECT_IP
        );
        assert_eq!(request.headers()["capsule-protocol"], "?1");
        assert_eq!(request.uri().path(), "/connect-ip");
        let stream_id = stream.id().index();
        stream
            .send_response(
                http::Response::builder()
                    .header("capsule-protocol", "?1")
                    .body(())
                    .unwrap(),
            )
            .await
            .unwrap();
        let driver =
            tokio::spawn(async move { while h3.accept().await.ok().flatten().is_some() {} });
        let mut request = Vec::new();
        while request.len() < 28 {
            let mut data = stream.recv_data().await.unwrap().unwrap();
            request.extend_from_slice(&data.copy_to_bytes(data.remaining()));
        }
        let mut request = request.as_slice();
        assert_eq!(read_varint(&mut request).await.unwrap(), 2);
        let length = read_varint(&mut request).await.unwrap() as usize;
        assert_eq!(length, request.len());
        assert_eq!(&request[..7], &[1, 4, 0, 0, 0, 0, 0]);
        assert_eq!(&request[7..10], &[2, 6, 0]);
        stream
            .send_data(bytes::Bytes::from(capsule(1, &[1, 4, 10, 88, 0, 2, 32])))
            .await
            .unwrap();
        let data = connection.read_datagram().await.unwrap();
        let mut data = data.as_ref();
        assert_eq!(read_varint(&mut data).await.unwrap(), stream_id);
        assert_eq!(read_varint(&mut data).await.unwrap(), 0);
        let mut packet = data.to_vec();
        assert_eq!(packet[9], 17);
        assert_eq!(&packet[12..16], &[10, 88, 0, 2]);
        assert_eq!(&packet[28..], b"dynamic-mtls");
        for offset in 0..4 {
            packet.swap(12 + offset, 16 + offset);
        }
        for offset in 0..2 {
            packet.swap(20 + offset, 22 + offset);
        }
        packet[26..28].fill(0);
        packet[10..12].fill(0);
        let checksum = crate::icmp::checksum(&packet[..20]);
        packet[10..12].copy_from_slice(&checksum.to_be_bytes());
        let mut datagram = Vec::new();
        varint(stream_id, &mut datagram);
        varint(0, &mut datagram);
        datagram.extend_from_slice(&packet);
        connection
            .send_datagram(bytes::Bytes::from(datagram))
            .unwrap();
        let data = connection.read_datagram().await.unwrap();
        let mut data = data.as_ref();
        assert_eq!(read_varint(&mut data).await.unwrap(), stream_id);
        assert_eq!(read_varint(&mut data).await.unwrap(), 0);
        let mut packet = data.to_vec();
        assert_eq!(packet[9], 1, "ICMP must be carried as a real IP packet");
        assert_eq!(packet[20], 8);
        assert_eq!(&packet[24..], &[0x12, 0x34, 0, 2, 1, 2, 3, 4]);
        for offset in 0..4 {
            packet.swap(12 + offset, 16 + offset);
        }
        packet[20] = 0;
        packet[22..24].fill(0);
        let checksum = crate::icmp::checksum(&packet[20..]);
        packet[22..24].copy_from_slice(&checksum.to_be_bytes());
        packet[10..12].fill(0);
        let checksum = crate::icmp::checksum(&packet[..20]);
        packet[10..12].copy_from_slice(&checksum.to_be_bytes());
        let mut datagram = Vec::new();
        varint(stream_id, &mut datagram);
        varint(0, &mut datagram);
        datagram.extend_from_slice(&packet);
        connection
            .send_datagram(bytes::Bytes::from(datagram))
            .unwrap();
        tokio::time::sleep(Duration::from_millis(150)).await;
        driver.abort();
    });
    let mut config = Config::parse(
        "127.0.0.1".into(),
        port,
        &mut HashMap::from([
            ("http-version".into(), "h3".into()),
            ("sni".into(), "localhost".into()),
            ("path".into(), "/connect-ip".into()),
            ("client-cert".into(), "client.pem".into()),
            ("client-key".into(), "client.key".into()),
            ("ca-cert".into(), "ca.pem".into()),
        ]),
    )
    .unwrap();
    assert!(config.addresses.is_empty());
    config.resolve_paths(&root);
    let node = Masque::new(config).unwrap();
    let mut pipe = node.open_udp().await.unwrap();
    pipe.tx
        .send(Packet {
            addr: Target::new("10.88.0.1", 5353),
            data: b"dynamic-mtls".to_vec(),
        })
        .await
        .unwrap();
    let packet = tokio::time::timeout(Duration::from_secs(5), pipe.rx.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(packet.addr.to_string(), "10.88.0.1:5353");
    assert_eq!(packet.data, b"dynamic-mtls");
    let reply = node
        .echo(
            "10.88.0.1".parse().unwrap(),
            &[8, 0, 0, 0, 0x12, 0x34, 0, 2, 1, 2, 3, 4],
        )
        .await
        .unwrap();
    assert_eq!(reply[0], 0);
    assert_eq!(&reply[4..], &[0x12, 0x34, 0, 2, 1, 2, 3, 4]);
    peer.await.unwrap();
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn dynamic_assignment_rejects_unusable_and_duplicate_family_addresses() {
    assert!(parse_assignment(&[1, 4, 0, 0, 0, 0, 0], &[]).await.is_err());
    assert!(parse_assignment(&[1, 4, 224, 0, 0, 1, 32], &[])
        .await
        .is_err());
    let assigned = parse_assignment(&[1, 4, 10, 88, 0, 2, 32, 2, 4, 10, 88, 0, 3, 32], &[])
        .await
        .unwrap();
    assert_eq!(assigned.len(), 1);
    assert_eq!(assigned[0].to_string(), "10.88.0.2/32");
    assert!(Config::parse(
        "host".into(),
        443,
        &mut HashMap::from([("client-cert".into(), "only-cert.pem".into())])
    )
    .is_err());
}

#[test]
fn http3_and_client_identity_survive_yaml_import_and_native_roundtrip() {
    let yaml = "proxies:\n - name: Masque\n   type: masque\n   server: example.test\n   port: 443\n   http-version: h3\n   local-address: auto\n   client-cert: client.pem\n   client-key: client.key\n   ca-cert: ca.pem\n";
    let (nodes, skipped) = crate::yaml_nodes::parse(yaml).unwrap();
    assert!(skipped.is_empty());
    let line = nodes[0].1.to_line(&nodes[0].0);
    for field in ["http-version=h3", "local-address=auto", "client-cert=client.pem", "client-key=client.key", "ca-cert=ca.pem"] {
        assert!(line.contains(field), "{field}: {line}");
    }
    let (_, node) = crate::config::parse_proxy(&line).unwrap();
    assert_eq!(node.to_line("Masque"), line);
    assert!(crate::config::parse_proxy("T=trust-tunnel,h.example,443,username=u,password=p,http-version=invalid").is_err());
}
#[tokio::test]
async fn local_http2_peer_negotiates_addresses_and_relays_real_udp_packets() {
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
        let server = acceptor.accept(server).await.unwrap();
        let mut builder = h2::server::Builder::new();
        builder.enable_connect_protocol();
        let mut connection = builder.handshake::<_, bytes::Bytes>(server).await.unwrap();
        let (request, mut response) = connection.accept().await.unwrap().unwrap();
        assert_eq!(
            request
                .extensions()
                .get::<h2::ext::Protocol>()
                .unwrap()
                .as_str(),
            "connect-ip"
        );
        assert_eq!(request.headers()["capsule-protocol"], "?1");
        let mut send = response
            .send_response(
                http::Response::builder()
                    .header("capsule-protocol", "?1")
                    .body(())
                    .unwrap(),
                false,
            )
            .unwrap();
        let driver = tokio::spawn(async move { while connection.accept().await.is_some() {} });
        let mut receive = request.into_body();
        let (mut input, mut source) = tokio::io::duplex(65536);
        let pump = tokio::spawn(async move {
            while let Some(data) = receive.data().await {
                let data = data.unwrap();
                input.write_all(&data).await.unwrap();
                receive.flow_control().release_capacity(data.len()).unwrap();
            }
        });
        assert_eq!(read_varint(&mut source).await.unwrap(), 2);
        let length = read_varint(&mut source).await.unwrap() as usize;
        let mut assignment = vec![0; length];
        source.read_exact(&mut assignment).await.unwrap();
        assert_eq!(assignment, vec![1, 4, 10, 88, 0, 2, 32]);
        send.send_data(bytes::Bytes::from(capsule(1, &assignment)), false)
            .unwrap();
        assert_eq!(read_varint(&mut source).await.unwrap(), 0);
        let length = read_varint(&mut source).await.unwrap() as usize;
        let mut data = vec![0; length];
        source.read_exact(&mut data).await.unwrap();
        assert_eq!(data[0], 0);
        let packet = &mut data[1..];
        assert_eq!(packet[9], 17);
        assert_eq!(&packet[28..], b"udp-test");
        for offset in 0..4 {
            packet.swap(12 + offset, 16 + offset);
        }
        for offset in 0..2 {
            packet.swap(20 + offset, 22 + offset);
        }
        packet[26..28].fill(0);
        packet[10..12].fill(0);
        let checksum = crate::icmp::checksum(&packet[..20]);
        packet[10..12].copy_from_slice(&checksum.to_be_bytes());
        send.send_data(bytes::Bytes::from(capsule(0, &data)), false)
            .unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        driver.abort();
        pump.abort();
    });
    let config = Config::parse(
        "localhost".into(),
        443,
        &mut HashMap::from([
            ("local-address".into(), "10.88.0.2/32".into()),
            ("skip-cert-verify".into(), "true".into()),
        ]),
    )
    .unwrap();
    let node = Masque::new(config).unwrap();
    let mut pipe = crate::transport::through(Box::new(wire), node.open_udp())
        .await
        .unwrap();
    pipe.tx
        .send(Packet {
            addr: Target::new("10.88.0.1", 5353),
            data: b"udp-test".to_vec(),
        })
        .await
        .unwrap();
    let reply = tokio::time::timeout(Duration::from_secs(3), pipe.rx.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(reply.data, b"udp-test");
    assert_eq!(reply.addr.to_string(), "10.88.0.1:5353");
    peer.await.unwrap();
}
#[tokio::test]
async fn capsule_varints_and_address_assignment_validation() {
    for value in [
        0,
        63,
        64,
        16383,
        16384,
        (1 << 30) - 1,
        1 << 30,
        (1 << 62) - 1,
    ] {
        let mut bytes = Vec::new();
        varint(value, &mut bytes);
        assert_eq!(read_varint(&mut bytes.as_slice()).await.unwrap(), value);
    }
    let address: IpCidr = "10.55.0.2/32".parse().unwrap();
    assert!(validate_assignment(&[1, 4, 10, 55, 0, 2, 32], &[address])
        .await
        .is_ok());
    assert!(validate_assignment(&[1, 4, 10, 55, 0, 3, 32], &[address])
        .await
        .is_err());
    assert!(validate_assignment(&[1, 4, 10, 55], &[address])
        .await
        .is_err());
    assert_eq!(capsule(0, &[0, 1, 2, 3]), vec![0, 4, 0, 1, 2, 3]);
}
