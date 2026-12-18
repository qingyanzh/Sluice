#[tokio::test]
async fn exhausted_uni_credit_cannot_retain_a_udp_worker() {
    // Keep the authentication stream unread; no second stream can open.
    for (upload, dispose) in [(false, true), (true, true), (true, false)] {
        let mut config = server_config();
        let mut transport = quinn::TransportConfig::default();
        transport.max_concurrent_uni_streams(1u32.into());
        config.transport_config(Arc::new(transport));
        let (path, endpoint) = crate::quic_pipe::test_server(config).unwrap();
        let (ready, waiting) = tokio::sync::oneshot::channel();
        let peer = tokio::spawn(async move {
            let connection = endpoint.accept().await.unwrap().await.unwrap();
            let _auth = connection.accept_uni().await.unwrap();
            ready.send(()).unwrap();
            tokio::time::timeout(Duration::from_secs(2), connection.closed()).await.expect("UDP worker never closed its QUIC connection");
        });
        let (_, crate::config::ProxyDef::Tuic(mut node)) = crate::config::parse_proxy(
            "T=tuic,127.0.0.1,443,uuid=01010101-0101-0101-0101-010101010101,password=secret,sni=localhost,skip-cert-verify=true,alpn=tuic-test,udp-relay-mode=quic"
        ).unwrap() else { panic!() };
        node.request_timeout = Duration::from_millis(50);
        let mut pipe = crate::quic_pipe::through(path, node.open_udp()).await.unwrap();
        waiting.await.unwrap();
        if upload {
            pipe.tx.send(Packet { addr: Target::new("1.1.1.1", 53), data: b"query".to_vec() }).await.unwrap();
            tokio::task::yield_now().await;
        }
        if dispose {
            drop(pipe);
        } else {
            // A live pipe must also stop once a send misses its deadline.
            assert!(tokio::time::timeout(Duration::from_secs(2), pipe.rx.recv()).await.unwrap().is_none());
        }
        peer.await.unwrap();
    }
}

use super::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

fn server_config() -> quinn::ServerConfig {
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
    tls.alpn_protocols = vec![b"tuic-test".to_vec()];
    quinn::ServerConfig::with_crypto(Arc::new(
        quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap(),
    ))
}

#[tokio::test]
async fn memory_peer_verifies_v5_exporter_and_relays_tcp_and_both_udp_modes() {
    for stream_udp in [false, true] {
        for udp in [false, true] {
            let (path, endpoint) = crate::quic_pipe::test_server(server_config()).unwrap();
            let peer = tokio::spawn(async move {
                let connection = endpoint.accept().await.unwrap().await.unwrap();
                let negotiated = connection
                    .handshake_data()
                    .unwrap()
                    .downcast::<quinn::crypto::rustls::HandshakeData>()
                    .unwrap();
                assert_eq!(
                    negotiated.protocol.as_deref(),
                    Some(b"tuic-test".as_slice())
                );
                assert!(
                    negotiated.server_name.is_none(),
                    "disable-sni must reach TLS"
                );
                let mut auth = connection.accept_uni().await.unwrap();
                let bytes = auth.read_to_end(50).await.unwrap();
                assert_eq!(bytes.len(), 50);
                assert_eq!(&bytes[..2], &[5, 0]);
                assert_eq!(&bytes[2..18], &[1; 16]);
                let mut expected = [0; 32];
                connection
                    .export_keying_material(&mut expected, &[1; 16], b"secret")
                    .unwrap();
                assert_eq!(&bytes[18..], &expected);
                if udp {
                    for expected in [b"ping".to_vec(), (0..5000).map(|i| i as u8).collect()] {
                        let mut frames = Vec::new();
                        let mut payloads = Vec::new();
                        let mut association = None;
                        let mut packet_id = None;
                        loop {
                            let raw = if stream_udp {
                                connection
                                    .accept_uni()
                                    .await
                                    .unwrap()
                                    .read_to_end(65535 + 300)
                                    .await
                                    .unwrap()
                            } else {
                                let raw = connection.read_datagram().await.unwrap();
                                if raw.as_ref() == [5, 4] {
                                    continue;
                                }
                                raw.to_vec()
                            };
                            // This peer parses the wire directly rather than using our codecs.
                            assert_eq!(&raw[..2], &[5, 2]);
                            let this_association =
                                u16::from_be_bytes(raw[2..4].try_into().unwrap());
                            assert_eq!(
                                *association.get_or_insert(this_association),
                                this_association
                            );
                            let this_id = u16::from_be_bytes(raw[4..6].try_into().unwrap());
                            assert_eq!(*packet_id.get_or_insert(this_id), this_id);
                            let total = usize::from(raw[6]);
                            let index = usize::from(raw[7]);
                            assert!(total > 0 && index < total);
                            if payloads.is_empty() {
                                payloads.resize(total, None);
                            }
                            assert_eq!(payloads.len(), total);
                            assert!(payloads[index].is_none());
                            let start = if index == 0 {
                                assert_eq!(&raw[10..12], &[0, 11]);
                                assert_eq!(&raw[12..23], b"example.com");
                                assert_eq!(&raw[23..25], &5353u16.to_be_bytes());
                                25
                            } else {
                                assert_eq!(raw[10], 0xff);
                                11
                            };
                            assert_eq!(
                                usize::from(u16::from_be_bytes(raw[8..10].try_into().unwrap())),
                                raw.len() - start
                            );
                            payloads[index] = Some(raw[start..].to_vec());
                            frames.push(raw);
                            if payloads.iter().all(Option::is_some) {
                                break;
                            }
                        }
                        assert_eq!(
                            payloads
                                .into_iter()
                                .flat_map(Option::unwrap)
                                .collect::<Vec<_>>(),
                            expected
                        );
                        if expected.len() == 5000 && !stream_udp {
                            assert!(frames.len() > 1);
                        }
                        // Reverse the fragments to exercise the client's network receive path.
                        for frame in frames.into_iter().rev() {
                            if stream_udp {
                                let mut stream = connection.open_uni().await.unwrap();
                                stream.write_all(&frame).await.unwrap();
                                stream.finish().unwrap();
                            } else {
                                connection.send_datagram(Bytes::from(frame)).unwrap();
                            }
                        }
                    }
                } else {
                    let (mut send, mut recv) = connection.accept_bi().await.unwrap();
                    let mut request = [0; 21];
                    recv.read_exact(&mut request).await.unwrap();
                    assert_eq!(&request[..4], &[5, 1, 0, 11]);
                    assert_eq!(&request[4..15], b"example.com");
                    assert_eq!(&request[15..17], &443u16.to_be_bytes());
                    assert_eq!(&request[17..], b"ping");
                    send.write_all(b"pong").await.unwrap();
                    send.finish().unwrap();
                }
                connection.closed().await;
            });
            let mode = if stream_udp { "quic" } else { "native" };
            let (_, crate::config::ProxyDef::Tuic(node)) = crate::config::parse_proxy(&format!(
                "T=tuic,127.0.0.1,443,uuid=01010101-0101-0101-0101-010101010101,password=secret,sni=localhost,skip-cert-verify=true,alpn=tuic-test,disable-sni=true,udp-relay-mode={mode}"
            )).unwrap() else { panic!() };
            let exchange = async {
                if udp {
                    let mut pipe = crate::quic_pipe::through(path, node.open_udp())
                        .await
                        .unwrap();
                    for payload in [b"ping".to_vec(), (0..5000).map(|i| i as u8).collect()] {
                        pipe.tx
                            .send(Packet {
                                addr: Target::new("example.com", 5353),
                                data: payload.clone(),
                            })
                            .await
                            .unwrap();
                        let response = pipe.rx.recv().await.unwrap();
                        assert_eq!(response.addr.to_string(), "example.com:5353");
                        assert_eq!(response.data, payload);
                    }
                } else {
                    let mut wire = crate::quic_pipe::through(
                        path,
                        node.connect(&Target::new("example.com", 443)),
                    )
                    .await
                    .unwrap();
                    wire.write_all(b"ping").await.unwrap();
                    let mut response = [0; 4];
                    wire.read_exact(&mut response).await.unwrap();
                    assert_eq!(&response, b"pong");
                }
            };
            let result = tokio::time::timeout(Duration::from_secs(4), exchange).await;
            peer.abort();
            if let Err(error) = peer.await {
                assert!(error.is_cancelled(), "peer failed: {error}");
            }
            result.unwrap();
        }
    }
}

#[tokio::test]
async fn request_timeout_bounds_an_unresponsive_handshake() {
    let (path, _blackhole) = pipe_pair();
    let (_, crate::config::ProxyDef::Tuic(node)) = crate::config::parse_proxy(
        "T=tuic,127.0.0.1,443,uuid=01010101-0101-0101-0101-010101010101,password=p,request-timeout=20"
    ).unwrap() else { panic!() };
    let result = tokio::time::timeout(
        Duration::from_secs(1),
        crate::quic_pipe::through(path, node.open_udp()),
    )
    .await;
    let Err(error) = result.unwrap() else { panic!("unresponsive QUIC handshake succeeded") };
    assert!(error.to_string().contains("TUIC QUIC handshake timed out"), "{error:#}");
}

#[test]
fn quic_options_roundtrip_and_reject_invalid_values() {
    let base = "T=tuic,tuic.example,443,uuid=01010101-0101-0101-0101-010101010101,password=secret";
    let line = format!("{base},alpn=h3|tuic,heartbeat-interval=12000,request-timeout=7000,disable-sni=true,skip-cert-verify=1");
    let (_, proxy) = crate::config::parse_proxy(&line).unwrap();
    let exported = proxy.to_line("T");
    let (_, imported) = crate::config::parse_proxy(&exported).unwrap();
    assert_eq!(exported, imported.to_line("T"));
    let yaml = "proxies:\n- name: T\n  type: tuic\n  server: tuic.example\n  port: 443\n  uuid: 01010101-0101-0101-0101-010101010101\n  password: secret\n  alpn: [h3, tuic]\n  heartbeat-interval: 12000\n  request-timeout: 7000\n  disable-sni: true\n  skip-cert-verify: true\n";
    let (nodes, skipped) = crate::yaml_nodes::parse(yaml).unwrap();
    assert!(skipped.is_empty(), "{skipped:?}");
    assert_eq!(nodes[0].1.to_line("T"), exported);
    let (_, linked) = crate::subscription::parse_link("tuic://01010101-0101-0101-0101-010101010101:secret@tuic.example:443?alpn=h3%2Ctuic&heartbeat-interval=12000&request-timeout=7000&disable-sni=true&insecure=1").unwrap();
    assert_eq!(linked.to_line("T"), exported);
    for option in [
        "alpn=",
        "alpn=h3||tuic",
        "alpn=|h3",
        "alpn=h3|",
        "heartbeat-interval=0",
        "request-timeout=0",
        "heartbeat-interval=18446744073709551615",
        "skip-cert-verify=perhaps",
        "disable-sni=perhaps",
    ] {
        assert!(
            crate::config::parse_proxy(&format!("{base},{option}")).is_err(),
            "{option}"
        );
    }
    assert!(crate::config::parse_proxy(&format!("{base},alpn={}", "a".repeat(256))).is_err());
    assert!(crate::config::parse_proxy(&format!("{base},alpn={}", "a".repeat(255))).is_ok());
}
#[test]
fn congestion_controllers_are_real_quinn_factories_and_roundtrip_all_import_formats() {
    for name in ["cubic", "new_reno", "bbr"] {
        let line = format!("T=tuic,localhost,443,uuid=01010101-0101-0101-0101-010101010101,password=secret,congestion-controller={name}");
        let (_, proxy) = crate::config::parse_proxy(&line).unwrap();
        let crate::config::ProxyDef::Tuic(node) = proxy else {
            panic!()
        };
        let factory = node.congestion.factory();
        let controller = factory.build(std::time::Instant::now(), 1200);
        assert!(controller.initial_window() > 0);
        let controller = controller.into_any();
        assert!(match name {
            "cubic" => controller.is::<quinn::congestion::Cubic>(),
            "new_reno" => controller.is::<quinn::congestion::NewReno>(),
            _ => controller.is::<quinn::congestion::Bbr>(),
        });
        assert!(node
            .parts()
            .contains(&format!("congestion-controller={name}")));
        let link = format!("tuic://01010101-0101-0101-0101-010101010101:secret@localhost:443?congestion_control={name}");
        let (_, crate::config::ProxyDef::Tuic(imported)) =
            crate::subscription::parse_link(&link).unwrap()
        else {
            panic!()
        };
        assert_eq!(imported.congestion, node.congestion);
        let yaml = format!("proxies:\n - name: T\n   type: tuic\n   server: tuic.example\n   port: 443\n   uuid: 01010101-0101-0101-0101-010101010101\n   password: secret\n   congestion-controller: {name}\n");
        let (nodes, skipped) = crate::yaml_nodes::parse(&yaml).unwrap();
        assert!(skipped.is_empty());
        let crate::config::ProxyDef::Tuic(imported) = &nodes[0].1 else {
            panic!()
        };
        assert_eq!(imported.congestion, node.congestion);
    }
    assert!(crate::config::parse_proxy("T=tuic,localhost,443,uuid=01010101-0101-0101-0101-010101010101,password=p,congestion-controller=unknown").is_err());
    assert!(crate::config::parse_proxy("T=tuic,localhost,443,uuid=01010101-0101-0101-0101-010101010101,password=p,congestion-controller=bbr,congestion-control=cubic").is_err());
}
#[test]
fn fragmented_datagrams_reassemble_out_of_order_and_validate_sessions() {
    let packet = Packet {
        addr: Target::new("example.com", 5353),
        data: (0..5000).map(|i| i as u8).collect(),
    };
    let frames = fragment(7, 9, &packet, 1200).unwrap();
    assert!(frames.len() > 1);
    assert!(frames.iter().all(|v| v.len() <= 1200));
    let mut partial = HashMap::new();
    assert!(reassemble(&frames[0], 8, &mut partial).is_none());
    for frame in frames.iter().skip(1).rev() {
        assert!(reassemble(frame, 7, &mut partial).is_none());
    }
    assert!(reassemble(&frames[1], 7, &mut partial).is_none());
    let reply = reassemble(&frames[0], 7, &mut partial).unwrap();
    assert_eq!(reply.data, packet.data);
    assert_eq!(reply.addr.to_string(), packet.addr.to_string());
    assert!(partial.is_empty());
    let mut bad = frames[0].clone();
    bad[6] = 0;
    assert!(reassemble(&bad, 7, &mut partial).is_none());
}
