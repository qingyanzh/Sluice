use super::*;
use tokio::io::AsyncWriteExt;

fn server_config() -> quinn::ServerConfig {
    let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let key = rustls::pki_types::PrivateKeyDer::Pkcs8(rustls::pki_types::PrivatePkcs8KeyDer::from(cert.key_pair.serialize_der()));
    let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![cert.cert.der().clone()], key)
        .unwrap();
    tls.alpn_protocols = vec![b"hysteria".to_vec()];
    quinn::ServerConfig::with_crypto(Arc::new(quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap()))
}

/// The client's end of an in-memory path to a server whose packets are xplus-obfuscated
/// with `obfs` when set.
fn server(obfs: Option<&str>) -> (UdpPipe, quinn::Endpoint) {
    let (client, server) = pipe_pair();
    let peer: std::net::SocketAddr = "127.0.0.1:4444".parse().unwrap();
    let mut socket: Arc<dyn quinn::AsyncUdpSocket> = crate::quic_pipe::DatagramSocket::new(server, peer, Target::from(peer));
    if let Some(password) = obfs {
        socket = Arc::new(Salamander::with_scheme(socket, password, Scheme::XPlus));
    }
    let endpoint =
        quinn::Endpoint::new_with_abstract_socket(quinn::EndpointConfig::default(), Some(server_config()), socket, Arc::new(quinn::TokioRuntime)).unwrap();
    (client, endpoint)
}

async fn read_str(r: &mut quinn::RecvStream) -> String {
    let len = r.read_u16().await.unwrap() as usize;
    let mut b = vec![0; len];
    r.read_exact(&mut b).await.unwrap();
    String::from_utf8(b).unwrap()
}

fn response(ok: bool, session: u32, msg: &str) -> Vec<u8> {
    [&[ok as u8][..], &session.to_be_bytes(), &(msg.len() as u16).to_be_bytes(), msg.as_bytes()].concat()
}

/// Accepts one client, checks its hello and answers `ok` for `auth`, then serves one
/// TCP stream (echoes `ping` as `pong`) and one UDP session (echoes every packet back
/// from its destination, fragmenting replies the way the server does).
async fn serve(endpoint: quinn::Endpoint, auth: &'static str) {
    let conn = endpoint.accept().await.unwrap().await.unwrap();
    let alpn = conn.handshake_data().unwrap().downcast::<quinn::crypto::rustls::HandshakeData>().unwrap().protocol;
    assert_eq!(alpn.as_deref(), Some(b"hysteria".as_slice()));
    let (mut control, mut hello) = conn.accept_bi().await.unwrap();
    assert_eq!(hello.read_u8().await.unwrap(), 3, "protocol version");
    assert_eq!(hello.read_u64().await.unwrap(), 20 * 125_000, "client send rate");
    assert_eq!(hello.read_u64().await.unwrap(), 100 * 125_000, "client receive rate");
    let ok = read_str(&mut hello).await == auth;
    let message = if ok { "" } else { "wrong password" };
    let mut answer = vec![ok as u8];
    answer.extend_from_slice(&(100 * 125_000u64).to_be_bytes());
    answer.extend_from_slice(&(20 * 125_000u64).to_be_bytes());
    answer.extend_from_slice(&(message.len() as u16).to_be_bytes());
    answer.extend_from_slice(message.as_bytes());
    control.write_all(&answer).await.unwrap();
    if !ok {
        conn.close(2u32.into(), b"auth error");
        return;
    }
    loop {
        let Ok((mut send, mut recv)) = conn.accept_bi().await else { return };
        let udp = recv.read_u8().await.unwrap() != 0;
        let host = read_str(&mut recv).await;
        let port = recv.read_u16().await.unwrap();
        if !udp {
            assert_eq!((host.as_str(), port), ("example.com", 443));
            send.write_all(&response(true, 0, "")).await.unwrap();
            let mut ping = [0; 4];
            recv.read_exact(&mut ping).await.unwrap();
            assert_eq!(&ping, b"ping");
            send.write_all(b"pong").await.unwrap();
            send.finish().unwrap();
            continue;
        }
        assert_eq!((host.as_str(), port), ("", 0), "a UDP request names no destination");
        send.write_all(&response(true, 77, "")).await.unwrap();
        let conn = conn.clone();
        tokio::spawn(async move {
            let _hold = (send, recv);
            let mut partial: Vec<Option<Vec<u8>>> = Vec::new();
            while let Ok(raw) = conn.read_datagram().await {
                let b = raw.as_ref();
                assert_eq!(u32::from_be_bytes(b[..4].try_into().unwrap()), 77);
                let hl = u16::from_be_bytes(b[4..6].try_into().unwrap()) as usize;
                let host = std::str::from_utf8(&b[6..6 + hl]).unwrap().to_string();
                let at = 6 + hl;
                let port = u16::from_be_bytes(b[at..at + 2].try_into().unwrap());
                let msg_id = u16::from_be_bytes(b[at + 2..at + 4].try_into().unwrap());
                let (frag_id, frag_count) = (b[at + 4] as usize, b[at + 5] as usize);
                let dl = u16::from_be_bytes(b[at + 6..at + 8].try_into().unwrap()) as usize;
                let data = b[at + 8..at + 8 + dl].to_vec();
                assert_eq!(at + 8 + dl, b.len(), "data_len covers the rest");
                let whole = if frag_count == 1 {
                    data
                } else {
                    assert_ne!(msg_id, 0, "fragments carry a message id");
                    if partial.len() != frag_count {
                        partial = vec![None; frag_count];
                    }
                    partial[frag_id] = Some(data);
                    if partial.iter().any(Option::is_none) {
                        continue;
                    }
                    std::mem::take(&mut partial).into_iter().flatten().flatten().collect()
                };
                let max = conn.max_datagram_size().unwrap();
                let head = 4 + 2 + host.len() + 2 + 2 + 1 + 1 + 2;
                let room = max - head;
                let chunks: Vec<&[u8]> = whole.chunks(room).collect();
                let id: u16 = if chunks.len() > 1 { 9 } else { 0 };
                for (i, c) in chunks.iter().enumerate() {
                    let mut out = 77u32.to_be_bytes().to_vec();
                    out.extend_from_slice(&(host.len() as u16).to_be_bytes());
                    out.extend_from_slice(host.as_bytes());
                    out.extend_from_slice(&port.to_be_bytes());
                    out.extend_from_slice(&id.to_be_bytes());
                    out.extend_from_slice(&[i as u8, chunks.len() as u8]);
                    out.extend_from_slice(&(c.len() as u16).to_be_bytes());
                    out.extend_from_slice(c);
                    conn.send_datagram(Bytes::from(out)).unwrap();
                }
            }
        });
    }
}

fn node(auth: &str, obfs: Option<&str>) -> HysteriaServer {
    let obfs = obfs.map_or(String::new(), |o| format!(", obfs={o}"));
    let (_, def) =
        crate::config::parse_proxy(&format!("H = hysteria, 127.0.0.1, 4444, auth={auth}, up=20, down=100, sni=localhost, skip-cert-verify=true{obfs}"))
            .unwrap();
    let crate::config::ProxyDef::Hysteria { server, port, auth, sni, skip_cert_verify, obfs, alpn, up_mbps, down_mbps, ports, hop_interval } = def else {
        panic!()
    };
    HysteriaServer::new(Settings { server, port, auth, sni, skip_cert_verify, check: Default::default(), obfs, alpn, up_mbps, down_mbps, ports, hop_interval })
        .unwrap()
}

#[tokio::test]
async fn relays_tcp_and_fragmented_udp_with_and_without_xplus() {
    for obfs in [None, Some("mask-secret")] {
        let (path, endpoint) = server(obfs);
        let peer = tokio::spawn(serve(endpoint, "hy1-auth"));
        let client = node("hy1-auth", obfs);
        let exchange = crate::quic_pipe::through(path, async {
            let mut wire = client.connect(&Target::new("example.com", 443)).await.unwrap();
            wire.write_all(b"ping").await.unwrap();
            let mut pong = [0; 4];
            wire.read_exact(&mut pong).await.unwrap();
            assert_eq!(&pong, b"pong");
            let mut pipe = client.open_udp().await.unwrap();
            for payload in [b"query".to_vec(), (0..5000u32).map(|i| i as u8).collect()] {
                pipe.tx.send(Packet { addr: Target::new("203.0.113.5", 5353), data: payload.clone() }).await.unwrap();
                let reply = pipe.rx.recv().await.unwrap();
                assert_eq!((reply.addr.to_string(), reply.data), ("203.0.113.5:5353".to_string(), payload));
            }
        });
        tokio::time::timeout(Duration::from_secs(5), exchange).await.expect("exchange timed out");
        peer.abort();
    }
}

#[tokio::test]
async fn closing_the_application_receiver_removes_its_udp_session() {
    let (path, endpoint) = server(None);
    let peer = tokio::spawn(serve(endpoint, "hy1-auth"));
    let client = node("hy1-auth", None);
    let pipe = crate::quic_pipe::through(path, client.open_udp()).await.unwrap();
    let (_, demux) = client.current().await.unwrap();
    let UdpPipe { tx, rx } = pipe;
    drop(rx);
    tokio::time::timeout(Duration::from_secs(2), async {
        while !demux.sessions.lock().is_empty() {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    drop(tx);
    peer.abort();
}

#[tokio::test]
async fn wrong_auth_and_wrong_obfs_fail() {
    let (path, endpoint) = server(None);
    let peer = tokio::spawn(serve(endpoint, "hy1-auth"));
    let error = crate::quic_pipe::through(path, node("wrong", None).connect(&Target::new("example.com", 443))).await.err().unwrap();
    assert!(error.to_string().contains("hysteria auth rejected"), "{error:#}");
    peer.abort();
    let (path, endpoint) = server(Some("right"));
    let peer = tokio::spawn(serve(endpoint, "hy1-auth"));
    let result = tokio::time::timeout(
        Duration::from_secs(12),
        crate::quic_pipe::through(path, node("hy1-auth", Some("other")).connect(&Target::new("example.com", 443))),
    )
    .await;
    assert!(matches!(result, Ok(Err(_)) | Err(_)), "a mismatched xplus key never completes QUIC");
    peer.abort();
}
