#[tokio::test]
async fn a_full_fin_queue_closes_the_parent_session() {
    let (wire, mut peer) = tokio::io::duplex(8);
    let session = SmuxSession::start(Box::new(wire));
    let stream = session.open().await.unwrap();
    let mut syn = [0; 8];
    peer.read_exact(&mut syn).await.unwrap();
    // Stop the transport writer, then fill every remaining queue slot.
    session.frames.send(vec![0; 32]).await.unwrap();
    tokio::task::yield_now().await;
    while session.frames.try_send(smux_frame(CMD_NOP, 0, &[])).is_ok() {}
    drop(stream);
    assert!(session.closed.load(Ordering::Relaxed));
    assert!(session.streams.lock().is_empty());
    let mut bytes = Vec::new();
    tokio::time::timeout(std::time::Duration::from_secs(1), peer.read_to_end(&mut bytes)).await.unwrap().unwrap();
    assert!(bytes.len() <= 8, "no live session remains after a lost FIN");
}

#[tokio::test]
async fn only_tcp_shadowsocks_uses_the_supplied_udp_prefix() {
    let node = crate::proxy::ss::SsServer::new("memory.invalid".into(), 8388, "aes-128-gcm", "secret", None).unwrap();
    let mux = Mux::new(Base::Shadowsocks(node), MuxOptions { protocol: Protocol::Smux, padding: false, only_tcp: true });
    assert!(mux.udp_requires_datagrams());
    let (network, mut peer) = crate::udp::pipe_pair();
    let mut pipe = crate::quic_pipe::through(network, mux.open_udp_unshared(&Target::new("1.1.1.1", 53))).await.unwrap();
    let echo = tokio::spawn(async move {
        let packet = peer.rx.recv().await.unwrap();
        assert_eq!(packet.addr.to_string(), "memory.invalid:8388");
        peer.tx.send(packet).await.unwrap();
    });
    pipe.tx.send(crate::udp::Packet { addr: Target::new("1.1.1.1", 53), data: b"query".to_vec() }).await.unwrap();
    let reply = tokio::time::timeout(std::time::Duration::from_secs(1), pipe.rx.recv()).await.unwrap().unwrap();
    assert_eq!(reply.data, b"query");
    assert_eq!(reply.addr.to_string(), "1.1.1.1:53");
    echo.await.unwrap();
}

use super::*;

#[tokio::test]
async fn dropping_a_smux_stream_removes_it_without_waiting_for_a_peer_fin() {
    let (wire, mut peer) = tokio::io::duplex(4096);
    let session = SmuxSession::start(Box::new(wire));
    let stream = session.open().await.unwrap();
    let mut frame = [0u8; 8];
    peer.read_exact(&mut frame).await.unwrap();
    assert_eq!(frame, smux_frame(CMD_SYN, 3, &[]).as_slice());
    assert_eq!(session.streams.lock().len(), 1);
    drop(stream);
    assert!(session.streams.lock().is_empty());
    tokio::time::timeout(std::time::Duration::from_secs(1), peer.read_exact(&mut frame)).await.unwrap().unwrap();
    assert_eq!(frame, smux_frame(CMD_FIN, 3, &[]).as_slice());
    session.close();
}

#[tokio::test]
async fn oversized_remote_errors_are_rejected_before_the_body_arrives() {
    let mut stream = StatusChecked::new(Box::new(std::io::Cursor::new(vec![1, 0xff, 0xff, 0xff, 0xff, 0x7f])));
    assert!(stream.read_u8().await.unwrap_err().to_string().contains("exceeds 4096"));
}

/// A sing-mux server for tests: reads the session header, serves smux or h2mux
/// streams, answers each stream request with success and echoes TCP data, or echoes
/// UDP packets in packet-addr mode with the address they were sent to.
async fn serve(wire: tokio::io::DuplexStream) -> Vec<(u16, Target)> {
    let mut wire: BoxStream = Box::new(wire);
    let version = wire.read_u8().await.unwrap();
    let protocol = wire.read_u8().await.unwrap();
    let padding = version == 1 && wire.read_u8().await.unwrap() == 1;
    if padding {
        let len = wire.read_u16().await.unwrap() as usize;
        let mut skip = vec![0u8; len];
        wire.read_exact(&mut skip).await.unwrap();
    }
    let wire: BoxStream = if padding { Box::new(Padded::new(wire)) } else { wire };
    let seen = Arc::new(StdMutex::new(Vec::new()));
    match protocol {
        0 => serve_smux(wire, seen.clone()).await,
        2 => {
            let mut connection = h2::server::handshake(wire).await.unwrap();
            while let Some(Ok((request, mut respond))) = connection.accept().await {
                assert_eq!(request.method(), "CONNECT");
                assert_eq!(request.uri().authority().unwrap().as_str(), "localhost");
                let send = respond.send_response(http::Response::new(()), false).unwrap();
                let (app, bridge) = tokio::io::duplex(64 * 1024);
                let mut body = request.into_body();
                let (mut bridge_rd, mut bridge_wr) = tokio::io::split(bridge);
                tokio::spawn(async move {
                    while let Some(Ok(data)) = body.data().await {
                        let _ = body.flow_control().release_capacity(data.len());
                        if bridge_wr.write_all(&data).await.is_err() {
                            break;
                        }
                    }
                    let _ = bridge_wr.shutdown().await;
                });
                let mut send = send;
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 16384];
                    while let Ok(n) = bridge_rd.read(&mut buf).await {
                        if n == 0 {
                            let _ = send.send_data(Bytes::new(), true);
                            break;
                        }
                        send.reserve_capacity(n);
                        let _ = std::future::poll_fn(|cx| send.poll_capacity(cx)).await;
                        if send.send_data(Bytes::copy_from_slice(&buf[..n]), false).is_err() {
                            break;
                        }
                    }
                });
                tokio::spawn(serve_stream(Box::new(app), seen.clone()));
            }
        }
        other => panic!("protocol {other}"),
    }
    let seen = seen.lock().clone();
    seen
}

async fn serve_smux(wire: BoxStream, seen: Arc<StdMutex<Vec<(u16, Target)>>>) {
    let (mut rd, wr) = tokio::io::split(wire);
    let wr = Arc::new(tokio::sync::Mutex::new(wr));
    let mut streams: HashMap<u32, tokio::io::WriteHalf<tokio::io::DuplexStream>> = HashMap::new();
    loop {
        let mut head = [0u8; 8];
        if rd.read_exact(&mut head).await.is_err() {
            break;
        }
        assert_eq!(head[0], 1);
        let len = u16::from_le_bytes([head[2], head[3]]) as usize;
        let sid = u32::from_le_bytes(head[4..8].try_into().unwrap());
        let mut payload = vec![0u8; len];
        rd.read_exact(&mut payload).await.unwrap();
        match head[1] {
            CMD_SYN => {
                assert_eq!(sid % 2, 1, "client streams are odd");
                let (app, bridge) = tokio::io::duplex(64 * 1024);
                let (mut bridge_rd, bridge_wr) = tokio::io::split(bridge);
                streams.insert(sid, bridge_wr);
                let out = wr.clone();
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 4096];
                    loop {
                        let n = bridge_rd.read(&mut buf).await.unwrap_or(0);
                        let frame = if n == 0 { smux_frame(CMD_FIN, sid, &[]) } else { smux_frame(CMD_PSH, sid, &buf[..n]) };
                        if out.lock().await.write_all(&frame).await.is_err() || n == 0 {
                            break;
                        }
                    }
                });
                tokio::spawn(serve_stream(Box::new(app), seen.clone()));
            }
            CMD_PSH => {
                let _ = streams.get_mut(&sid).unwrap().write_all(&payload).await;
            }
            CMD_FIN => {
                if let Some(mut s) = streams.remove(&sid) {
                    let _ = s.shutdown().await;
                }
            }
            _ => {}
        }
    }
}

async fn serve_stream(mut stream: BoxStream, seen: Arc<StdMutex<Vec<(u16, Target)>>>) {
    let flags = stream.read_u16().await.unwrap();
    let target = crate::udp::read_socks_addr(&mut stream).await.unwrap();
    seen.lock().push((flags, target.clone()));
    if target.host_str() == "refused.example" {
        let mut answer = vec![1u8, 7];
        answer.extend_from_slice(b"refused");
        stream.write_all(&answer).await.unwrap();
        return;
    }
    stream.write_all(&[0]).await.unwrap();
    if flags & FLAG_UDP != 0 {
        loop {
            let Ok(addr) = crate::udp::read_socks_addr(&mut stream).await else { break };
            let len = stream.read_u16().await.unwrap() as usize;
            let mut data = vec![0u8; len];
            stream.read_exact(&mut data).await.unwrap();
            let mut reply = Vec::new();
            addr.write_socks_addr(&mut reply).unwrap();
            reply.extend_from_slice(&(data.len() as u16).to_be_bytes());
            reply.extend_from_slice(&data);
            stream.write_all(&reply).await.unwrap();
        }
    } else {
        let (mut rd, mut wr) = tokio::io::split(stream);
        let _ = tokio::io::copy(&mut rd, &mut wr).await;
        let _ = wr.shutdown().await;
    }
}

async fn session_over_test_server(options: MuxOptions) -> (Arc<Session>, tokio::task::JoinHandle<Vec<(u16, Target)>>) {
    let (client, server) = tokio::io::duplex(256 * 1024);
    let server = tokio::spawn(serve(server));
    (Arc::new(Session::start(Box::new(client), &options).await.unwrap()), server)
}

async fn echo(session: &Session, target: &Target, payload: &[u8]) -> std::io::Result<Vec<u8>> {
    let mut stream = session.open().await.unwrap();
    stream.write_all(&stream_request(0, target).unwrap()).await.unwrap();
    let mut stream = StatusChecked::new(stream);
    stream.write_all(payload).await?;
    stream.shutdown().await?;
    let mut back = Vec::new();
    stream.read_to_end(&mut back).await?;
    Ok(back)
}

#[tokio::test]
async fn streams_share_one_session_over_smux_and_h2mux_with_and_without_padding() {
    for protocol in [Protocol::Smux, Protocol::H2Mux] {
        for padding in [false, true] {
            let (session, server) = session_over_test_server(MuxOptions { protocol, padding, only_tcp: false }).await;
            let big: Vec<u8> = (0..200_000u32).map(|i| (i % 251) as u8).collect();
            let targets = [Target::new("a.example", 443), Target::new("192.0.2.1", 80), Target::new("2001:db8::1", 8443)];
            let (a, b, c) = tokio::join!(echo(&session, &targets[0], b"hello"), echo(&session, &targets[1], &big), echo(&session, &targets[2], b"three"),);
            assert_eq!(a.unwrap(), b"hello", "{protocol:?} padding={padding}");
            assert_eq!(b.unwrap(), big, "{protocol:?} padding={padding}");
            assert_eq!(c.unwrap(), b"three");
            let refused = echo(&session, &Target::new("refused.example", 1), b"x").await.unwrap_err();
            assert!(refused.to_string().contains("remote error: refused"), "{refused}");
            session.close();
            drop(session);
            let seen = tokio::time::timeout(std::time::Duration::from_secs(5), server).await.unwrap().unwrap_or_default();
            let mut hosts: Vec<String> = seen.iter().map(|(_, t)| t.to_string()).collect();
            hosts.sort();
            if !hosts.is_empty() {
                assert!(hosts.contains(&"a.example:443".to_string()) && hosts.contains(&"[2001:db8::1]:8443".to_string()), "{hosts:?}");
            }
        }
    }
}

#[tokio::test]
async fn udp_rides_a_stream_in_packet_addr_mode() {
    let (session, _server) = session_over_test_server(MuxOptions { protocol: Protocol::Smux, padding: false, only_tcp: false }).await;
    let mut stream = session.open().await.unwrap();
    let first = Target::new("1.1.1.1", 53);
    stream.write_all(&stream_request(FLAG_UDP | FLAG_ADDR, &first).unwrap()).await.unwrap();
    let (app, side) = crate::udp::pipe_pair();
    let UdpPipe { tx, rx } = side;
    crate::udp::over_stream(Box::new(StatusChecked::new(stream)), crate::udp::Framing::SingMux, rx, tx, false);
    let UdpPipe { tx, mut rx } = app;
    for (addr, data) in [(first.clone(), b"q1".to_vec()), (Target::new("8.8.8.8", 53), b"q2".to_vec())] {
        tx.send(crate::udp::Packet { addr: addr.clone(), data: data.clone() }).await.unwrap();
        let reply = tokio::time::timeout(std::time::Duration::from_secs(5), rx.recv()).await.unwrap().unwrap();
        assert_eq!((reply.addr.to_string(), reply.data), (addr.to_string(), data), "each packet keeps its own address");
    }
}

#[test]
fn options_round_trip_through_node_line_parameters() {
    let mut params: HashMap<String, String> =
        [("smux", "true"), ("smux-protocol", "smux"), ("smux-padding", "true")].iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
    let options = MuxOptions::take(&mut params).unwrap().unwrap();
    assert!(params.is_empty());
    assert_eq!(options.parts(), ["smux=true", "smux-protocol=smux", "smux-padding=true"]);
    let mut plain: HashMap<String, String> = [("smux".to_string(), "true".to_string())].into();
    assert_eq!(MuxOptions::take(&mut plain).unwrap().unwrap().protocol, Protocol::H2Mux, "h2mux is the default");
    let mut yamux: HashMap<String, String> = [("smux".to_string(), "true".to_string()), ("smux-protocol".to_string(), "yamux".to_string())].into();
    assert!(MuxOptions::take(&mut yamux).unwrap_err().to_string().contains("yamux"));
    let mut stray: HashMap<String, String> = [("smux-padding".to_string(), "true".to_string())].into();
    assert!(MuxOptions::take(&mut stray).is_err());
    let header = session_header(&MuxOptions { protocol: Protocol::Smux, padding: true, only_tcp: false });
    assert_eq!(&header[..3], &[1, 0, 1]);
    let len = u16::from_be_bytes([header[3], header[4]]) as usize;
    assert!((256..768).contains(&len) && header.len() == 5 + len);
    assert_eq!(session_header(&MuxOptions { protocol: Protocol::H2Mux, padding: false, only_tcp: false }), [0, 2]);
    assert_eq!(error_message(&[1, 3, b'a', b'b', b'c']).as_deref(), Some("abc"));
    assert_eq!(error_message(&[1, 3, b'a']), None, "waits for the whole message");
}
