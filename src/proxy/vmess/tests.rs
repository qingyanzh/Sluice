use super::*;

#[tokio::test]
async fn dropping_the_app_stream_releases_a_silent_peer_in_every_body_mode() {
    for method in ["aes-128-gcm", "chacha20-poly1305", "none", "zero"] {
        for alter_id in [0, 1] {
            let transport = Transport::new("must-not-dial.invalid".into(), 443, false, None, false, None).unwrap();
            let node = VmessServer::new(transport, "example", method, alter_id).unwrap();
            let (raw, mut peer) = tokio::io::duplex(65536);
            let (closed, released) = tokio::sync::oneshot::channel::<()>();
            let raw = crate::util::keep_stream(Box::new(raw), closed);
            let stream = crate::transport::through(raw, node.connect(&Target::new("example.test", 443))).await.unwrap();
            let mut header = [0; 1024];
            assert!(tokio::time::timeout(std::time::Duration::from_secs(1), peer.read(&mut header)).await.unwrap().unwrap() > 0);
            drop(stream);
            tokio::time::timeout(std::time::Duration::from_secs(1), released)
                .await
                .expect("dropping a VMess stream must release both halves of a silent peer")
                .unwrap_err();
        }
    }
}

#[test]
fn hmac_layer_matches_rfc4231() {
    // One layer over SHA-256 is plain HMAC-SHA256 (RFC 4231 test case 2).
    let mac = nested_hmac(&[b"Jefe"], &[b"what do ya want ", b"for nothing?"]);
    assert_eq!(hex::encode(mac), "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843");
}

#[test]
fn cfb_matches_nist() {
    // NIST SP 800-38A F.3.13, CFB128-AES128.Encrypt, first two blocks.
    let key: [u8; 16] = hex::decode("2b7e151628aed2a6abf7158809cf4f3c").unwrap().try_into().unwrap();
    let iv: [u8; 16] = hex::decode("000102030405060708090a0b0c0d0e0f").unwrap().try_into().unwrap();
    let plain = hex::decode("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51").unwrap();
    let mut data = plain.clone();
    let mut enc = Cfb::new(&key, &iv);
    enc.apply(&mut data[..5], false);
    enc.apply(&mut data[5..], false);
    assert_eq!(hex::encode(&data), "3b3fd92eb72dad20333449f8e83cfb4ac8a64537a0b3a93fcde3cdad9f1ce58b");
    Cfb::new(&key, &iv).apply(&mut data, true);
    assert_eq!(data, plain);
}

#[test]
fn fnv() {
    assert_eq!(fnv1a32(b""), 0x811c9dc5);
    assert_eq!(fnv1a32(b"a"), 0xe40c292c);
}

#[test]
fn none_and_zero_keep_their_wire_security_and_framing() {
    let target = Target::new("test.example", 443);
    for (security, options) in [(Security::None, 5), (Security::Zero, 0)] {
        let header = request_header(security, &[1; 16], &[2; 16], 3, 1, Some(&target)).unwrap();
        assert_eq!(header[34], options);
        assert_eq!(header[35] & 15, 5);
    }
}

#[tokio::test]
async fn zero_writes_raw_body_without_chunk_lengths_and_preserves_eof() {
    let (input, mut source) = tokio::io::duplex(64);
    let (output, mut reader) = tokio::io::duplex(64);
    let task = tokio::spawn(encrypt_loop(Security::Zero, [1; 16], [2; 16], b"header".to_vec(), input, output));
    source.write_all(b"raw body").await.unwrap();
    source.shutdown().await.unwrap();
    let mut body = Vec::new();
    reader.read_to_end(&mut body).await.unwrap();
    task.await.unwrap().unwrap();
    assert_eq!(body, b"headerraw body");
}

/// Server-side AEAD request reader, including authentication and the addressless
/// Mux command. Tests use the public open_udp path, not a pre-negotiated stream.
async fn mock_mux_session(wire: &mut BoxStream, cmd_key: &[u8; 16], sec: Security) -> Session {
    let mut prefix = [0u8; 42]; // AuthID, sealed length, nonce
    wire.read_exact(&mut prefix).await.unwrap();
    let (id, nonce) = (&prefix[..16], &prefix[34..]);
    let open = |label_key: &'static [u8], label_iv: &'static [u8], data: &[u8]| {
        let key = kdf16(cmd_key, &[label_key, id, nonce]);
        let iv = kdf(cmd_key, &[label_iv, id, nonce]);
        Aes128Gcm::new((&key).into()).decrypt(GenericArray::from_slice(&iv[..12]), Payload { msg: data, aad: id }).unwrap()
    };
    let len = open(b"VMess Header AEAD Key_Length", b"VMess Header AEAD Nonce_Length", &prefix[16..34]);
    let mut enc = vec![0; u16::from_be_bytes(len.try_into().unwrap()) as usize + TAG];
    wire.read_exact(&mut enc).await.unwrap();
    let head = open(b"VMess Header AEAD Key", b"VMess Header AEAD Nonce", &enc);
    assert_eq!(head[0], 1);
    assert_eq!(&head[34..38], &[5, (head[35] & 0xf0) | sec.id(), 0, 3]);
    assert_eq!(head.len(), 38 + (head[35] >> 4) as usize + 4, "Mux request must have no target address");
    let end = head.len() - 4;
    assert_eq!(&head[end..], &fnv1a32(&head[..end]).to_be_bytes());
    let key: [u8; 16] = head[17..33].try_into().unwrap();
    let iv: [u8; 16] = head[1..17].try_into().unwrap();
    let sess = Session {
        sec,
        key,
        iv,
        resp_v: head[33],
        legacy: false,
        resp_key: sha256(&[&key])[..16].try_into().unwrap(),
        resp_iv: sha256(&[&iv])[..16].try_into().unwrap(),
    };
    let response = [sess.resp_v, 0, 0, 0];
    let mut sealed = gcm_seal(
        &kdf16(&sess.resp_key, &[b"AEAD Resp Header Len Key"]),
        &kdf(&sess.resp_iv, &[b"AEAD Resp Header Len IV"]),
        &(response.len() as u16).to_be_bytes(),
        b"",
    );
    sealed.extend(gcm_seal(&kdf16(&sess.resp_key, &[b"AEAD Resp Header Key"]), &kdf(&sess.resp_iv, &[b"AEAD Resp Header IV"]), &response, b""));
    wire.write_all(&sealed).await.unwrap();
    sess
}

async fn mock_xudp_packet(wire: &mut BoxStream, state: &mut BodyState, pending: &mut Vec<u8>, first: bool) -> crate::udp::Packet {
    // A datagram may span VMess chunks; chunk boundaries are not UDP boundaries.
    let mut needed = 2;
    while pending.len() < needed {
        pending.extend(read_chunk(state, wire).await.unwrap().expect("UDP stream closed before reply"));
    }
    let meta_len = u16::from_be_bytes(pending[..2].try_into().unwrap()) as usize;
    needed = 2 + meta_len + 2;
    while pending.len() < needed {
        pending.extend(read_chunk(state, wire).await.unwrap().unwrap());
    }
    assert_eq!(&pending[2..7], &[0, 0, if first { 1 } else { 2 }, 1, 2]);
    let (addr, used) = crate::udp::parse_port_addr(&pending[7..2 + meta_len]).unwrap();
    assert_eq!(meta_len, 5 + used + if first { 8 } else { 0 });
    if first {
        assert_eq!(&pending[7 + used..2 + meta_len], &[0; 8]);
    }
    let size = u16::from_be_bytes(pending[needed - 2..needed].try_into().unwrap()) as usize;
    let start = needed;
    needed += size;
    while pending.len() < needed {
        pending.extend(read_chunk(state, wire).await.unwrap().unwrap());
    }
    let data = pending[start..needed].to_vec();
    pending.drain(..needed);
    crate::udp::Packet { addr, data }
}

#[tokio::test]
async fn udp_roundtrip_keeps_one_vmess_connection() {
    use crate::udp::Packet;
    use tokio::sync::mpsc;

    for method in ["aes-128-gcm", "chacha20-poly1305"] {
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            let (listener, mut incoming) = mpsc::unbounded_channel();
            let transport = Transport::new("mock".into(), 1, false, None, false, None).unwrap().with_test_wire(listener);
            let vmess = VmessServer::new(transport, "b831381d-6324-4d53-ad4f-8cda48b30811", method, 0).unwrap();
            let targets = [Target::new("stun.example", 19302), Target::new("1.2.3.4", 3478), Target::new("2001:db8::1", 53)];
            let payloads = [vec![1; 20], vec![2; MAX_PAYLOAD + 100], b"third request".to_vec()];
            let source = Target::new("2001:db8::2", 19302);
            let mut pipe = vmess.open_udp(&targets[0]);
            let (cmd_key, sec) = (vmess.cmd_key, vmess.sec);
            let server_targets = targets.clone();
            let server_payloads = payloads.clone();
            let server_source = source.clone();
            let server = tokio::spawn(async move {
                let mut wire = incoming.recv().await.unwrap();
                let sess = mock_mux_session(&mut wire, &cmd_key, sec).await;
                let mut up = BodyState::new(sec, &sess.key, &sess.iv);
                let mut down = BodyState::new(sec, &sess.resp_key, &sess.resp_iv);
                let mut pending = Vec::new();
                for i in 0..3 {
                    let packet = mock_xudp_packet(&mut wire, &mut up, &mut pending, i == 0).await;
                    assert_eq!(packet.addr.to_string(), server_targets[i].to_string());
                    assert_eq!(packet.data, server_payloads[i]);
                    // Xray sends Keep frames, optionally with a source address.
                    let mut meta = vec![0, 0, 2, 1];
                    if i != 2 {
                        meta.push(2);
                        write_port_addr(&server_source, &mut meta).unwrap();
                    }
                    let mut reply = (meta.len() as u16).to_be_bytes().to_vec();
                    reply.extend(meta);
                    reply.extend_from_slice(&(packet.data.len() as u16).to_be_bytes());
                    reply.extend_from_slice(&packet.data);
                    // KeepAlive before a reply, and metadata split over body chunks.
                    let mut frames = vec![0, 4, 0, 0, 4, 0];
                    frames.extend(reply);
                    for part in frames.chunks(7) {
                        let mut encrypted = Vec::new();
                        down.seal_chunk(part, &mut encrypted);
                        wire.write_all(&encrypted).await.unwrap();
                    }
                    assert!(incoming.try_recv().is_err(), "one connection per association");
                }
                // Remote End closes the association after all replies.
                let mut end = Vec::new();
                down.seal_chunk(&[0, 4, 0, 0, 3, 0], &mut end);
                wire.write_all(&end).await.unwrap();
            });
            for i in 0..3 {
                pipe.tx.send(Packet { addr: targets[i].clone(), data: payloads[i].clone() }).await.unwrap();
                // Wait for each reply before sending again: a request must be flushed
                // and the connection must stay open while the peer is silent.
                let reply = pipe.rx.recv().await.expect("UDP association closed early");
                assert_eq!(reply.data, payloads[i]);
                assert_eq!(reply.addr.to_string(), if i == 2 { &targets[0] } else { &source }.to_string());
            }
            assert!(pipe.rx.recv().await.is_none());
            server.await.unwrap();
        })
        .await
        .expect("VMess UDP round trip timed out");
    }
}

#[tokio::test]
async fn only_tcp_mux_udp_over_supplied_relay_stream_preserves_xudp_reply() {
    let transport = Transport::new("must-not-dial.invalid".into(), 1, false, None, false, None).unwrap();
    let vmess = VmessServer::new(transport, "b831381d-6324-4d53-ad4f-8cda48b30811", "aes-128-gcm", 0).unwrap();
    let target = Target::new("stun.example", 19302);
    let (client, server) = tokio::io::duplex(64 * 1024);
    let (cmd_key, sec) = (vmess.cmd_key, vmess.sec);
    let task = tokio::spawn(async move {
        let mut wire: BoxStream = Box::new(server);
        let sess = mock_mux_session(&mut wire, &cmd_key, sec).await;
        let mut up = BodyState::new(sec, &sess.key, &sess.iv);
        let packet = mock_xudp_packet(&mut wire, &mut up, &mut Vec::new(), true).await;
        assert_eq!(packet.addr.to_string(), "stun.example:19302");
        assert_eq!(packet.data, b"probe");
        let mut down = BodyState::new(sec, &sess.resp_key, &sess.resp_iv);
        let frame = crate::udp::xudp_frame(true, &packet.addr, b"reply").unwrap();
        let mut encrypted = Vec::new();
        down.seal_chunk(&frame, &mut encrypted);
        wire.write_all(&encrypted).await.unwrap();
    });
    let mux = crate::proxy::singmux::Mux::new(
        crate::proxy::singmux::Base::Vmess(vmess),
        crate::proxy::singmux::MuxOptions { protocol: crate::proxy::singmux::Protocol::Smux, padding: false, only_tcp: true },
    );
    let mut pipe = crate::transport::through(Box::new(client), mux.open_udp_unshared(&target)).await.unwrap();
    pipe.tx.send(crate::udp::Packet { addr: target.clone(), data: b"probe".to_vec() }).await.unwrap();
    let reply = tokio::time::timeout(std::time::Duration::from_secs(2), pipe.rx.recv()).await.unwrap().unwrap();
    assert_eq!(reply.addr.to_string(), target.to_string());
    assert_eq!(reply.data, b"reply");
    task.await.unwrap();
}

#[tokio::test]
async fn udp_chunk_is_flushed_before_next_request_or_eof() {
    let (mut app, input) = tokio::io::duplex(4096);
    let (wire, mut server) = tokio::io::duplex(4096);
    let key = [7; 16];
    let iv = [9; 16];
    let task = tokio::spawn(encrypt_loop(Security::Aes128Gcm, key, iv, Vec::new(), input, tokio::io::BufWriter::new(wire)));
    let frame = crate::udp::xudp_frame(true, &Target::new("stun.example", 19302), b"stun request").unwrap();
    app.write_all(&frame).await.unwrap();
    let mut state = BodyState::new(Security::Aes128Gcm, &key, &iv);
    let got = tokio::time::timeout(std::time::Duration::from_secs(1), read_chunk(&mut state, &mut server)).await.unwrap().unwrap().unwrap();
    assert_eq!(got, frame);
    task.abort();
}

#[tokio::test]
async fn body_roundtrip() {
    for sec in [Security::Aes128Gcm, Security::Chacha20Poly1305, Security::None] {
        let (key, iv) = ([7u8; 16], [9u8; 16]);
        let payload: Vec<u8> = (0..50_000u32).map(|i| (i * 7) as u8).collect();
        let (mut a, b) = tokio::io::duplex(1 << 20);
        let (c, mut d) = tokio::io::duplex(1 << 20);
        a.write_all(&payload).await.unwrap();
        drop(a);
        encrypt_loop(sec, key, iv, Vec::new(), b, c).await.unwrap();
        let mut wire = Vec::new();
        d.read_to_end(&mut wire).await.unwrap();
        let mut st = BodyState::new(sec, &key, &iv);
        let (mut pos, mut plain) = (0, Vec::new());
        loop {
            let len = (u16::from_be_bytes([wire[pos], wire[pos + 1]]) ^ st.next_mask()) as usize;
            let data = st.open_chunk(&wire[pos + 2..pos + 2 + len]).unwrap();
            pos += 2 + len;
            if data.is_empty() {
                break;
            }
            plain.extend(data);
        }
        assert_eq!(plain, payload);
        assert_eq!(pos, wire.len());
    }
}
