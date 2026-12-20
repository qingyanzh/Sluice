use std::net::SocketAddr;

#[test]
fn socks_udp_transport_limit_rejects_only_new_keys_without_evicting_live_entries() {
    let mut assocs = HashMap::new();
    for index in 0..MAX_UDP_FLOWS {
        assocs.insert(UdpAssociationKey::new("P", &format!("service-{index}:443"), true, Some(index % 2)), ());
    }
    let existing = assocs.keys().next().unwrap().clone();
    let new = UdpAssociationKey::new("P", "new-service:443", true, Some(0));
    assert!(udp_association_has_capacity(&assocs, &existing));
    assert!(!udp_association_has_capacity(&assocs, &new));
    assert_eq!(assocs.len(), MAX_UDP_FLOWS);
    assocs.remove(&existing);
    assert!(udp_association_has_capacity(&assocs, &new));
}

#[tokio::test]
async fn socks_udp_retirement_keeps_distinct_guard_and_alias_references() {
    let mut replies = tokio::task::JoinSet::new();
    let mut flows = HashMap::new();
    let mut assocs = HashMap::new();
    let mut routes = HashMap::new();
    let markers = Mutex::new(HashMap::new());
    let mut peers = Vec::new();
    let keys = [
        UdpAssociationKey::new("P", "same:443", false, Some(0)),
        UdpAssociationKey::new("P", "same:443", false, Some(1)),
        UdpAssociationKey::new("P", "same:443", true, None),
    ];
    for (index, key) in keys.iter().enumerate() {
        let target = format!("guard-reference-{index}:443");
        let live = crate::live::UdpLive::new(crate::live::ConnMeta { target: target.clone(), ..Default::default() });
        if index == 0 {
            live.0.close();
        }
        let last_sent = tokio::time::Instant::now() - if index == 2 { UDP_FLOW_IDLE } else { Duration::ZERO };
        let flow = SocksUdpFlow::new(live, key.clone());
        *flow.activity.lock() = last_sent;
        markers.lock().insert(target.clone(), flow.marker());
        flows.insert(target.clone(), flow);
        routes.insert(target, None);
        let (app, peer) = crate::udp::pipe_pair();
        let UdpPipe { tx, rx } = app;
        let reply = replies.spawn(async move {
            std::future::pending::<()>().await;
            drop(rx);
        });
        assocs.insert(key.clone(), SocksUdpAssociation { tx, reply, activity: Arc::new(Mutex::new(last_sent)) });
        peers.push(peer);
    }
    retire_socks_udp_associations(&mut flows, &mut assocs, &mut routes, &markers);
    assert_eq!(flows.len(), 1);
    assert_eq!(assocs.len(), 1);
    assert!(assocs.contains_key(&keys[1]), "the other guard is an independent owner");
    assert!(markers.lock().contains_key("guard-reference-0:443"), "guard-closed marker stays");
    assert!(!markers.lock().contains_key("guard-reference-2:443"), "idle marker retires");
    for index in [0, 2] {
        tokio::time::timeout(Duration::from_millis(100), peers[index].tx.closed()).await.unwrap();
        assert!(peers[index].rx.is_closed());
    }
    assert!(!peers[1].tx.is_closed());
    peers[1].rx.close();
    retire_socks_udp_associations(&mut flows, &mut assocs, &mut routes, &markers);
    assert!(assocs.is_empty(), "a closed transport entry is reclaimed even with a flow reference");
    tokio::time::timeout(Duration::from_millis(100), peers[1].tx.closed()).await.unwrap();
}

#[tokio::test]
async fn explicit_close_retires_only_the_final_active_shared_reference() {
    let key = UdpAssociationKey::new("P", "ignored", false, None);
    let mut flows = HashMap::new();
    let mut routes = HashMap::new();
    let markers = Mutex::new(HashMap::new());
    for index in 0..2 {
        let name = format!("shared-close-{index}:443");
        let live = crate::live::UdpLive::new(crate::live::ConnMeta { target: name.clone(), ..Default::default() });
        let flow = SocksUdpFlow::new(live, key.clone());
        markers.lock().insert(name.clone(), flow.marker());
        flows.insert(name, flow);
    }
    let (app, peer) = crate::udp::pipe_pair();
    let UdpPipe { tx, rx } = app;
    let mut replies = tokio::task::JoinSet::new();
    let reply = replies.spawn(async move {
        std::future::pending::<()>().await;
        drop(rx);
    });
    let mut assocs = HashMap::from([(key.clone(), SocksUdpAssociation { tx, reply, activity: Arc::new(Mutex::new(tokio::time::Instant::now())) })]);
    flows["shared-close-0:443"].live.0.close();
    retire_socks_udp_associations(&mut flows, &mut assocs, &mut routes, &markers);
    assert!(assocs.contains_key(&key));
    assert!(!peer.tx.is_closed(), "the other active target still owns the shared transport");
    flows["shared-close-1:443"].live.0.close();
    retire_socks_udp_associations(&mut flows, &mut assocs, &mut routes, &markers);
    assert!(assocs.is_empty(), "recent activity cannot override explicit last-owner closure");
    tokio::time::timeout(Duration::from_millis(100), peer.tx.closed()).await.unwrap();
}

#[tokio::test]
async fn socks_udp_failed_first_send_leaves_no_owner_and_closed_transport_can_reopen() {
    let client = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let target = Target::new("192.0.2.113", client.local_addr().unwrap().port());
    let (app, peer) = crate::udp::pipe_pair();
    drop(peer.rx);
    let failed = peer.tx;
    let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT").unwrap()).unwrap());
    *router.test_datagrams.lock() = Some(std::collections::VecDeque::from([("DIRECT".into(), app)]));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut control = TcpStream::connect(listener.local_addr().unwrap()).await.unwrap();
    let serving = router.clone();
    let task = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        socks5_udp_associate(socket, serving).await.unwrap();
    });
    let mut head = [0; 3];
    control.read_exact(&mut head).await.unwrap();
    let bound = crate::udp::read_socks_addr(&mut control).await.unwrap();
    let mut packet = vec![0, 0, 0];
    target.write_socks_addr(&mut packet).unwrap();
    packet.extend_from_slice(b"ping");
    client.send_to(&packet, bound.to_string()).await.unwrap();
    tokio::time::timeout(Duration::from_millis(100), failed.closed()).await.expect("a failed first send must drop its local reply receiver");
    assert!(!crate::live::active().iter().any(|flow| flow.meta.target == target.to_string()));
    let (app, mut first) = crate::udp::pipe_pair();
    router.test_datagrams.lock().as_mut().unwrap().push_back(("DIRECT".into(), app));
    client.send_to(&packet, bound.to_string()).await.unwrap();
    assert_eq!(tokio::time::timeout(Duration::from_secs(1), first.rx.recv()).await.unwrap().unwrap().data, b"ping");
    first.rx.close();
    let (app, mut next) = crate::udp::pipe_pair();
    router.test_datagrams.lock().as_mut().unwrap().push_back(("DIRECT".into(), app));
    client.send_to(&packet, bound.to_string()).await.unwrap();
    assert_eq!(tokio::time::timeout(Duration::from_secs(1), next.rx.recv()).await.unwrap().unwrap().data, b"ping");
    tokio::time::timeout(Duration::from_millis(100), first.tx.closed()).await.expect("replacing a closed transport must retire its previous reply task");
    assert!(!next.tx.is_closed());
    drop(control);
    tokio::time::timeout(Duration::from_secs(1), task).await.unwrap().unwrap();
    tokio::time::timeout(Duration::from_millis(100), next.tx.closed()).await.unwrap();
}

async fn assert_socks_idle_associations_retire(alias: bool, close_active: bool) {
    let pool = Arc::new(crate::fakeip::Pool::new("198.18.0.0".parse().unwrap(), 15));
    let _installed = alias.then(|| crate::fakeip::install(pool.clone()));
    let client = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let port = client.local_addr().unwrap().port();
    let destinations: Vec<_> = if alias {
        ["one", "two"].map(|name| Target::from(SocketAddr::new(pool.alloc(&format!("socks-idle-{port}-{name}.test")).into(), port))).into()
    } else {
        ["192.0.2.111", "192.0.2.112"].map(|ip| Target::new(ip, port)).into()
    };
    let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT").unwrap()).unwrap());
    let mut peers = Vec::new();
    let mut pipes = std::collections::VecDeque::new();
    for _ in 0..if alias { 2 } else { 1 } {
        let (app, peer) = crate::udp::pipe_pair();
        pipes.push_back(("DIRECT".into(), app));
        peers.push(peer);
    }
    *router.test_datagrams.lock() = Some(pipes);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut control = TcpStream::connect(listener.local_addr().unwrap()).await.unwrap();
    let serving = router.clone();
    let task = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        socks5_udp_associate(socket, serving).await.unwrap();
    });
    let mut head = [0; 3];
    control.read_exact(&mut head).await.unwrap();
    let bound = crate::udp::read_socks_addr(&mut control).await.unwrap();
    let packets: Vec<_> = destinations
        .iter()
        .map(|target| {
            let mut bytes = vec![0, 0, 0];
            target.write_socks_addr(&mut bytes).unwrap();
            bytes.extend_from_slice(b"ping");
            bytes
        })
        .collect();
    for (index, bytes) in packets.iter().enumerate() {
        client.send_to(bytes, bound.to_string()).await.unwrap();
        let packet = tokio::time::timeout(Duration::from_secs(1), peers[if alias { index } else { 0 }].rx.recv()).await.unwrap().unwrap();
        assert_eq!(packet.data, b"ping");
    }
    async fn advance_clock(seconds: u64) {
        tokio::time::pause();
        tokio::time::advance(Duration::from_secs(seconds)).await;
        for _ in 0..4 {
            tokio::task::yield_now().await;
        }
        tokio::time::resume();
    }
    advance_clock(30).await;
    client.send_to(&packets[1], bound.to_string()).await.unwrap();
    let active = if alias { 1 } else { 0 };
    assert_eq!(tokio::time::timeout(Duration::from_secs(1), peers[active].rx.recv()).await.unwrap().unwrap().data, b"ping");
    // At t=61 only the first target has been idle for more than 60 seconds.
    advance_clock(31).await;
    let first_name = if alias { format!("socks-idle-{port}-one.test:{port}") } else { destinations[0].to_string() };
    tokio::time::timeout(Duration::from_secs(1), async {
        while crate::live::active().iter().any(|flow| flow.meta.target == first_name) {
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("the first destination must actually expire");
    if alias {
        tokio::time::timeout(Duration::from_millis(100), peers[0].tx.closed()).await.expect("the idle alias association must release its reply receiver");
        assert!(peers[0].rx.is_closed());
    }
    assert!(!peers[active].tx.is_closed(), "another live target keeps the shared association");
    peers[active].tx.send(Packet { addr: destinations[1].clone(), data: b"reply".to_vec() }).await.unwrap();
    let mut buf = [0; 128];
    let (n, _) = tokio::time::timeout(Duration::from_secs(1), client.recv_from(&mut buf)).await.unwrap().unwrap();
    let (source, offset) = parse_socks_addr(&buf[3..n]).unwrap();
    assert_eq!(source.to_string(), destinations[1].to_string());
    assert_eq!(&buf[3 + offset..n], b"reply");
    if close_active {
        let active_name = if alias { format!("socks-idle-{port}-two.test:{port}") } else { destinations[1].to_string() };
        let live = crate::live::active().into_iter().find(|flow| flow.meta.target == active_name).unwrap();
        let (app, mut reopened) = crate::udp::pipe_pair();
        router.test_datagrams.lock().as_mut().unwrap().push_back(("DIRECT".into(), app));
        // Keep the next cleanup tick in the future while exercising the
        // packet-entry closed-flow path, rather than the periodic path.
        tokio::time::pause();
        let frozen = tokio::time::Instant::now();
        live.close();
        client.send_to(&packets[1], bound.to_string()).await.unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(1);
        let packet = loop {
            if let Ok(packet) = reopened.rx.try_recv() {
                break packet;
            }
            assert!(std::time::Instant::now() < deadline, "closed flow must open a fresh transport");
            // A runnable test prevents automatic paused-clock advancement.
            tokio::task::yield_now().await;
        };
        assert_eq!(tokio::time::Instant::now(), frozen);
        tokio::time::resume();
        assert_eq!(packet.data, b"ping");
        tokio::time::timeout(Duration::from_millis(100), peers[active].tx.closed())
            .await
            .expect("explicit closure must retire the previous transport despite recent downstream activity");
        assert!(!reopened.tx.is_closed());
        drop(control);
        tokio::time::timeout(Duration::from_secs(1), task).await.unwrap().unwrap();
        tokio::time::timeout(Duration::from_millis(100), reopened.tx.closed()).await.unwrap();
        return;
    }
    advance_clock(31).await;
    assert!(!peers[active].tx.is_closed(), "recent downstream traffic must survive an upstream-only flow timeout");
    peers[active].tx.send(Packet { addr: destinations[1].clone(), data: b"downstream only".to_vec() }).await.unwrap();
    let (n, _) = tokio::time::timeout(Duration::from_secs(1), client.recv_from(&mut buf)).await.unwrap().unwrap();
    let (source, offset) = parse_socks_addr(&buf[3..n]).unwrap();
    assert_eq!(source.to_string(), destinations[1].to_string());
    assert_eq!(&buf[3 + offset..n], b"downstream only");
    // A flow that still receives must stay listed: the guard audit and the
    // API can close only listed flows, and closing it must stop its replies.
    let active_name = if alias { format!("socks-idle-{port}-two.test:{port}") } else { destinations[1].to_string() };
    let listed = crate::live::active()
        .into_iter()
        .find(|flow| flow.meta.target == active_name)
        .expect("a downstream-only flow must stay listed while its replies are delivered");
    advance_clock(30).await;
    peers[active].tx.send(Packet { addr: destinations[1].clone(), data: b"still flowing".to_vec() }).await.unwrap();
    let (n, _) = tokio::time::timeout(Duration::from_secs(1), client.recv_from(&mut buf)).await.unwrap().unwrap();
    assert_eq!(&buf[3 + parse_socks_addr(&buf[3..n]).unwrap().1..n], b"still flowing");
    advance_clock(31).await;
    assert!(crate::live::active().iter().any(|flow| flow.id == listed.id), "downstream delivered 31 seconds ago keeps the flow listed");
    listed.close();
    peers[active].tx.send(Packet { addr: destinations[1].clone(), data: b"after close".to_vec() }).await.unwrap();
    assert!(tokio::time::timeout(Duration::from_millis(200), client.recv_from(&mut buf)).await.is_err(), "a closed flow must not deliver further replies");
    advance_clock(61).await;
    tokio::time::timeout(Duration::from_millis(100), peers[active].tx.closed())
        .await
        .expect("the final idle reference must retire the association while TCP stays open");
    assert!(peers[active].rx.is_closed());
    let (app, mut reopened) = crate::udp::pipe_pair();
    router.test_datagrams.lock().as_mut().unwrap().push_back(("DIRECT".into(), app));
    client.send_to(&packets[0], bound.to_string()).await.unwrap();
    assert_eq!(tokio::time::timeout(Duration::from_secs(1), reopened.rx.recv()).await.unwrap().unwrap().data, b"ping");
    drop(control);
    tokio::time::timeout(Duration::from_secs(1), task).await.unwrap().unwrap();
    tokio::time::timeout(Duration::from_millis(100), reopened.tx.closed()).await.unwrap();
}

#[tokio::test]
async fn idle_socks_alias_associations_retire_separately_and_can_reopen() {
    assert_socks_idle_associations_retire(true, false).await;
}

#[tokio::test]
async fn shared_socks_association_survives_until_its_final_target_is_idle() {
    assert_socks_idle_associations_retire(false, false).await;
}

#[tokio::test]
async fn explicitly_closed_socks_flow_retires_recently_active_transport_before_next_packet() {
    for alias in [false, true] {
        assert_socks_idle_associations_retire(alias, true).await;
    }
}

#[test]
fn udp_associations_keep_guard_ownership_while_plain_flows_share() {
    let first = super::UdpAssociationKey::new("P", "service:443", false, Some(0));
    let second = super::UdpAssociationKey::new("P", "service:443", false, Some(1));
    let mut associations = std::collections::HashMap::new();
    associations.insert(first.clone(), "guard zero");
    associations.insert(second.clone(), "guard one");
    assert_eq!(associations.len(), 2);
    assert_eq!(associations[&first], "guard zero");
    assert_eq!(associations[&second], "guard one");
    assert_ne!(first, super::UdpAssociationKey::new("P", "service:443", true, None));
    assert_eq!(super::UdpAssociationKey::new("P", "a:443", false, None), super::UdpAssociationKey::new("P", "b:53", false, None));
    assert_ne!(super::UdpAssociationKey::new("P", "a:443", true, None), super::UdpAssociationKey::new("P", "b:443", true, None));
}
#[tokio::test]
async fn socks5_rejects_invalid_request_version_and_reserved_byte() {
    for (version, reserved) in [(4, 0), (5, 1)] {
        let (mut client, mut server) = tokio::io::duplex(128);
        client.write_all(&[5, 1, 0, version, 1, reserved, 1, 127, 0, 0, 1, 0, 80]).await.unwrap();
        assert!(socks5_request(&mut server, None).await.unwrap_err().to_string().contains("request version"));
    }
}

#[tokio::test]
async fn a_pipelined_connect_hello_is_inspected_before_opening_any_outbound() {
    let cfg = crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n[Egress Guard]\nchatgpt = domains=chatgpt.com, expect-ip=203.0.113.0/28\n").unwrap();
    let router = Arc::new(Router::new(&cfg).unwrap());
    router.set_network_environment(Default::default());
    let (_peer, outbound) = tokio::io::duplex(1024);
    *router.test_streams.lock() = Some([(String::from("DIRECT"), Box::new(outbound) as BoxStream)].into());
    let (_client, server) = tokio::io::duplex(65536);
    tokio::time::timeout(
        Duration::from_secs(1),
        open_after_name(
            server,
            &router,
            &Target::new("192.0.2.1", 443),
            ConnInfo::default(),
            b"HTTP/1.1 200 Connection Established\r\n\r\n",
            tls_hello("chatgpt.com"),
        ),
    )
    .await
    .unwrap()
    .unwrap();
    let status = router.guard().status_json(&|_| Vec::new());
    assert!(status.contains("sends it directly"), "the pipelined name must be guarded: {status}");
}
#[tokio::test]
async fn lan_clients_are_limited_to_private_addresses_and_may_have_to_authenticate() {
    let cfg = crate::config::Config::parse(
        "[General]\nallow-lan = true\nhttp-listen = 127.0.0.1:6252\nsocks5-listen = 6253\nlan-auth = me:secret\n[Rule]\nFINAL,DIRECT\n",
    )
    .unwrap();
    assert_eq!(cfg.general.http_listen.as_deref(), Some("0.0.0.0:6252"));
    assert_eq!(cfg.general.socks5_listen.as_deref(), Some("0.0.0.0:6253"));
    let lan = LanPolicy::new(&cfg.general).unwrap();
    for (ip, admitted, auth) in [
        ("127.0.0.1", true, false),
        ("::1", true, false),
        ("192.168.1.20", true, true),
        ("10.1.2.3", true, true),
        ("fe80::1", true, true),
        ("203.0.113.9", false, true),
        ("8.8.8.8", false, true),
    ] {
        let ip: std::net::IpAddr = ip.parse().unwrap();
        assert_eq!(lan.admits(ip), admitted, "{ip}");
        if admitted {
            assert_eq!(lan.credentials_for(ip).is_some(), auth, "{ip}");
        }
    }
    let narrow = crate::config::Config::parse("[General]\nlan-allowed-ips = 192.168.8.0/24\n[Rule]\nFINAL,DIRECT\n").unwrap();
    let narrow = LanPolicy::new(&narrow.general).unwrap();
    assert!(narrow.admits("192.168.8.7".parse().unwrap()) && !narrow.admits("192.168.9.7".parse().unwrap()));
    assert!(
        crate::config::Config::parse("[General]\ngateway-mode = true\n[Rule]\nFINAL,DIRECT\n").unwrap().general.gateway_mode,
        "kept, and inactive until enhanced mode runs"
    );
    assert!(crate::config::Config::parse("[General]\nlan-auth = nopassword\n[Rule]\nFINAL,DIRECT\n").is_err());

    let head = format!(
        "CONNECT a.example:443 HTTP/1.1\r\nHost: a.example\r\nProxy-Authorization: Basic {}\r\n\r\n",
        base64::Engine::encode(&base64::engine::general_purpose::STANDARD, "me:secret")
    );
    assert!(http_authorized(&head, "me", "secret"));
    assert!(!http_authorized(&head, "me", "other"));
    assert!(!http_authorized("CONNECT a.example:443 HTTP/1.1\r\n\r\n", "me", "secret"));

    // SOCKS5 username/password (RFC 1929), right and wrong.
    let credentials = ("me".to_string(), "secret".to_string());
    for (password, accepted) in [("secret", true), ("wrong", false)] {
        let (mut client, mut server) = tokio::io::duplex(1024);
        let credentials = credentials.clone();
        let task = tokio::spawn(async move { socks5_request(&mut server, Some(&credentials)).await });
        client.write_all(&[5, 2, 0, 2]).await.unwrap();
        let mut choice = [0u8; 2];
        client.read_exact(&mut choice).await.unwrap();
        assert_eq!(choice, [5, 2], "the server picks username/password");
        let mut auth = vec![1, 2];
        auth.extend_from_slice(b"me");
        auth.push(password.len() as u8);
        auth.extend_from_slice(password.as_bytes());
        client.write_all(&auth).await.unwrap();
        let mut status = [0u8; 2];
        client.read_exact(&mut status).await.unwrap();
        assert_eq!(status, if accepted { [1, 0] } else { [1, 1] });
        if accepted {
            client.write_all(&[5, 1, 0, 3, 9]).await.unwrap();
            client.write_all(b"a.example").await.unwrap();
            client.write_all(&443u16.to_be_bytes()).await.unwrap();
        }
        let result = task.await.unwrap();
        assert_eq!(result.is_ok(), accepted);
    }
    // A client that offers only "no authentication" is turned away when credentials are set.
    let (mut client, mut server) = tokio::io::duplex(1024);
    let task = tokio::spawn(async move { socks5_request(&mut server, Some(&credentials)).await });
    client.write_all(&[5, 1, 0]).await.unwrap();
    let mut choice = [0u8; 2];
    client.read_exact(&mut choice).await.unwrap();
    assert_eq!(choice, [5, 0xff]);
    assert!(task.await.unwrap().is_err());
}

use super::*;

fn short_handshake(slots: &Arc<Semaphore>) -> Handshake {
    let mut handshake = Handshake::admit(slots).unwrap();
    handshake.deadline = tokio::time::Instant::now() + Duration::from_millis(60);
    handshake
}

#[tokio::test]
async fn handshake_admission_is_bounded_and_released_before_relay() {
    let slots = Arc::new(Semaphore::new(2));
    let first = Handshake::admit(&slots).unwrap();
    let second = Handshake::admit(&slots).unwrap();
    assert!(Handshake::admit(&slots).is_err());
    let (mut client, mut server) = tokio::io::duplex(1024);
    client.write_all(b"CONNECT example.com:443 HTTP/1.1\r\n\r\n").await.unwrap();
    let (head, _) = first.run(http_head(&mut server)).await.unwrap().unwrap();
    assert!(head.starts_with(b"CONNECT"));
    let next = Handshake::admit(&slots).expect("negotiated connection no longer consumes a slot");
    // The negotiated socket remains usable, independently of admission.
    client.write_all(b"relay").await.unwrap();
    let mut data = [0; 5];
    server.read_exact(&mut data).await.unwrap();
    assert_eq!(&data, b"relay");
    drop((second, next));
    assert_eq!(slots.available_permits(), 2);
}

#[tokio::test]
async fn http_idle_and_trickling_headers_hit_the_absolute_deadline() {
    let slots = Arc::new(Semaphore::new(1));
    for trickle in [false, true] {
        let (mut client, mut server) = tokio::io::duplex(1024);
        let writer = tokio::spawn(async move {
            loop {
                if trickle && client.write_all(b"a").await.is_err() {
                    return;
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        });
        let result = short_handshake(&slots).run(http_head(&mut server)).await;
        assert!(result.unwrap_err().to_string().contains("timed out"));
        assert_eq!(slots.available_permits(), 1);
        writer.abort();
    }
}

#[tokio::test]
async fn socks_deadline_covers_greeting_methods_request_address_and_port() {
    let slots = Arc::new(Semaphore::new(1));
    for partial in [
        &b""[..],
        &b"\x05"[..],
        &b"\x05\x02\x00"[..],
        &b"\x05\x01\x00"[..],
        &b"\x05\x01\x00\x05\x01"[..],
        &b"\x05\x01\x00\x05\x01\x00\x03\x04ab"[..],
        &b"\x05\x01\x00\x05\x01\x00\x01\x7f\x00\x00\x01\x00"[..],
    ] {
        let (mut client, mut server) = tokio::io::duplex(1024);
        client.write_all(partial).await.unwrap();
        let result = short_handshake(&slots).run(socks5_request(&mut server, None)).await;
        assert!(result.unwrap_err().to_string().contains("timed out"), "{partial:?}");
        assert_eq!(slots.available_permits(), 1);
    }
    let (mut client, mut server) = tokio::io::duplex(1024);
    client.write_all(b"\x05\x01\x00\x05\x01\x00\x03\x04test\x01\xbb").await.unwrap();
    let (command, target) = short_handshake(&slots).run(socks5_request(&mut server, None)).await.unwrap();
    assert_eq!(command, 1);
    assert_eq!(target.to_string(), "test:443");
    assert_eq!(slots.available_permits(), 1);
}

#[tokio::test]
async fn accept_errors_are_retried_instead_of_stopping_the_listener() {
    let mut attempts = 0;
    let result = accept_with_backoff("test", || {
        attempts += 1;
        std::future::ready(if attempts < 3 { Err(std::io::Error::from_raw_os_error(libc::EMFILE)) } else { Ok(42) })
    })
    .await;
    assert_eq!(result, 42);
    assert_eq!(attempts, 3);
}

fn tls_hello(name: &str) -> Vec<u8> {
    let tls = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_root_certificates(rustls::RootCertStore::empty())
        .with_no_client_auth();
    let mut client = rustls::ClientConnection::new(Arc::new(tls), name.to_string().try_into().unwrap()).unwrap();
    let mut records = Vec::new();
    client.write_tls(&mut records).unwrap();
    records
}

/// A client that only checks it can get through (WPS's pings): it closes the moment it
/// hears "200", before sending anything. It is named all the same.
#[cfg(target_os = "macos")] // names the client from macOS's socket owner
#[tokio::test]
async fn a_client_that_closes_on_the_first_reply_is_still_named() {
    let cfg = crate::config::Config::parse("[Rule]\nFINAL,REJECT\n[Egress Guard]\nchatgpt = domains=chatgpt.com, expect-ip=203.0.113.0/28\n").unwrap();
    let router = Arc::new(Router::new(&cfg).unwrap());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (sock, _) = listener.accept().await.unwrap();
        http_conn(sock, router).await
    });
    let mut client = TcpStream::connect(addr).await.unwrap();
    let local = client.local_addr().unwrap();
    client.write_all(b"CONNECT closes-at-once.example:443 HTTP/1.1\r\nHost: closes-at-once.example:443\r\n\r\n").await.unwrap();
    let mut reply = [0u8; 64];
    let n = client.read(&mut reply).await.unwrap();
    assert!(String::from_utf8_lossy(&reply[..n]).starts_with("HTTP/1.1 200"));
    drop(client);
    let _ = tokio::time::timeout(Duration::from_secs(5), server).await;
    let me = std::env::current_exe().unwrap().file_name().unwrap().to_string_lossy().into_owned();
    let record = crate::conns::recent().into_iter().rev().find(|c| c.src.as_deref() == Some(&local.to_string()));
    assert_eq!(record.and_then(|c| c.process), Some(me), "identified before it was told to go on");
}

#[tokio::test]
async fn a_proxy_request_for_a_bare_address_is_guarded_by_the_name_it_sends() {
    // The rules send everything directly; the guard refuses that for chatgpt.com. The
    // client asks for an address only, then names chatgpt.com in its TLS hello.
    let cfg = crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n[Egress Guard]\nchatgpt = domains=chatgpt.com, expect-ip=203.0.113.0/28\n").unwrap();
    let router = Arc::new(Router::new(&cfg).unwrap());
    for socks in [false, true] {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let r = router.clone();
        let server = tokio::spawn(async move {
            let (sock, _) = listener.accept().await.unwrap();
            if socks {
                socks5_conn(sock, r).await
            } else {
                http_conn(sock, r).await
            }
        });
        let mut client = TcpStream::connect(addr).await.unwrap();
        let mut reply = vec![0u8; 64];
        if socks {
            client.write_all(&[5, 1, 0]).await.unwrap();
            client.read_exact(&mut reply[..2]).await.unwrap();
            client.write_all(&[5, 1, 0, 1, 203, 0, 113, 9, 1, 187]).await.unwrap();
            client.read_exact(&mut reply[..10]).await.unwrap();
            assert_eq!(reply[1], 0, "told to go on");
        } else {
            client.write_all(b"CONNECT 203.0.113.9:443 HTTP/1.1\r\nHost: 203.0.113.9:443\r\n\r\n").await.unwrap();
            let n = client.read(&mut reply).await.unwrap();
            assert!(String::from_utf8_lossy(&reply[..n]).starts_with("HTTP/1.1 200"));
        }
        client.write_all(&tls_hello("chatgpt.com")).await.unwrap();
        let closed = tokio::time::timeout(Duration::from_secs(2), client.read(&mut reply)).await;
        assert!(matches!(closed, Ok(Ok(0)) | Ok(Err(_))), "refused at once, not sent directly to the address");
        server.await.unwrap().unwrap();
    }
    // Like the tunnel: an address whose hello names a guarded service goes to that name.
    assert!(crate::conns::recent().iter().any(|c| c.target == "chatgpt.com:443" && c.rule == "GUARD,chatgpt"), "the guard judged it by the name");
}

/// A router whose rules send `name` DIRECT and everything else to REJECT: a connection
/// that is not routed by `name` fails. Its DIRECT connections go to `peer`.
fn fake_ip_router(name: &str, guard: &str) -> (Arc<Router>, tokio::io::DuplexStream) {
    let cfg = crate::config::Config::parse(&format!("[Rule]\nDOMAIN,{name},DIRECT\nFINAL,REJECT\n{guard}")).unwrap();
    let router = Arc::new(Router::new(&cfg).unwrap());
    router.set_network_environment(Default::default());
    let (peer, outbound) = tokio::io::duplex(65536);
    *router.test_streams.lock() = Some([(String::from("DIRECT"), Box::new(outbound) as BoxStream)].into());
    (router, peer)
}

async fn serve_one(router: Arc<Router>, socks: bool) -> (TcpStream, tokio::task::JoinHandle<Result<()>>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (sock, _) = listener.accept().await.unwrap();
        if socks {
            socks5_conn(sock, router).await
        } else {
            http_conn(sock, router).await
        }
    });
    (TcpStream::connect(addr).await.unwrap(), server)
}

/// Asks the proxy to CONNECT to `addr` (HTTP or SOCKS5) and returns whether it said yes.
async fn connect_to(client: &mut TcpStream, socks: bool, addr: SocketAddr) -> bool {
    let mut reply = vec![0u8; 64];
    if socks {
        client.write_all(&[5, 1, 0]).await.unwrap();
        client.read_exact(&mut reply[..2]).await.unwrap();
        let mut request = vec![5, 1, 0];
        Target::from(addr).write_socks_addr(&mut request).unwrap();
        client.write_all(&request).await.unwrap();
        client.read_exact(&mut reply[..10]).await.is_ok() && reply[1] == 0
    } else {
        client.write_all(format!("CONNECT {addr} HTTP/1.1\r\nHost: {addr}\r\n\r\n").as_bytes()).await.unwrap();
        let n = client.read(&mut reply).await.unwrap_or(0);
        String::from_utf8_lossy(&reply[..n]).starts_with("HTTP/1.1 200")
    }
}

/// 2026-11-26: the Gemini app resolved its names through the system DNS (Sluice's, in
/// enhanced mode), then asked the system proxy to CONNECT to the fake address it got. The
/// proxy sent that address to the node, which never answered. Now the proxy listeners go
/// by the name the address stands for, exactly as the tunnel does.
#[tokio::test]
async fn a_proxy_client_that_resolved_a_fake_address_reaches_the_name_it_meant() {
    let pool = Arc::new(crate::fakeip::Pool::new("198.18.0.0".parse().unwrap(), 15));
    let _installed = crate::fakeip::install(pool.clone());
    for (socks, name) in [(false, "fake-connect.example"), (true, "fake-socks.example")] {
        let fake = SocketAddr::new(pool.alloc(name).into(), 443);
        let (router, mut peer) = fake_ip_router(name, "");
        let (mut client, server) = serve_one(router, socks).await;
        assert!(connect_to(&mut client, socks, fake).await, "{name}: told to go on");
        client.write_all(b"hello").await.unwrap();
        let mut got = [0u8; 5];
        tokio::time::timeout(Duration::from_secs(2), peer.read_exact(&mut got)).await.unwrap().unwrap();
        assert_eq!(&got, b"hello", "{name}: carried to the destination");
        drop(client);
        drop(peer);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let record = crate::conns::recent().into_iter().rev().find(|c| c.target.starts_with(name)).expect("recorded");
        assert_eq!((record.target.as_str(), record.rule.as_str()), (format!("{name}:443").as_str(), format!("DOMAIN,{name}").as_str()));
    }
    // A plain request whose URI holds the fake address: sent to the name, with that name as
    // its Host (not the address, which a virtual host would not know).
    let name = "fake-plain.example";
    let fake = pool.alloc(name);
    let (router, mut peer) = fake_ip_router(name, "");
    let (mut client, server) = serve_one(router, false).await;
    client.write_all(format!("GET http://{fake}/page HTTP/1.1\r\nHost: {fake}\r\n\r\n").as_bytes()).await.unwrap();
    let mut head = vec![0u8; 256];
    let n = tokio::time::timeout(Duration::from_secs(2), peer.read(&mut head)).await.unwrap().unwrap();
    let head = String::from_utf8_lossy(&head[..n]).to_string();
    assert!(head.starts_with("GET /page HTTP/1.1\r\nHost: fake-plain.example\r\n"), "{head}");
    drop((client, peer));
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
}

/// A fake address the table no longer has (an answer cached before a restart): the name
/// the client then sends routes it; with no name it is refused, never sent anywhere.
#[tokio::test]
async fn a_lost_fake_address_goes_by_the_name_it_sends_or_nowhere() {
    let pool = Arc::new(crate::fakeip::Pool::new("198.18.0.0".parse().unwrap(), 15));
    let _installed = crate::fakeip::install(pool.clone());
    let name = "lost-fake.example";
    for socks in [false, true] {
        let (router, mut peer) = fake_ip_router(name, "");
        let (mut client, server) = serve_one(router, socks).await;
        assert!(connect_to(&mut client, socks, "198.18.0.250:443".parse().unwrap()).await);
        let hello = tls_hello(name);
        client.write_all(&hello).await.unwrap();
        let mut got = vec![0u8; hello.len()];
        tokio::time::timeout(Duration::from_secs(2), peer.read_exact(&mut got)).await.unwrap().unwrap();
        assert_eq!(got, hello, "the hello itself reaches {name}");
        drop((client, peer));
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    }
    let (router, _peer) = fake_ip_router(name, "");
    let (mut client, server) = serve_one(router.clone(), false).await;
    assert!(connect_to(&mut client, false, "198.18.0.251:443".parse().unwrap()).await);
    client.write_all(b"\x16\x03\x01\x00\x02\x01\x00").await.unwrap(); // a hello with no name in it
    let mut buf = [0u8; 8];
    let closed = tokio::time::timeout(Duration::from_secs(5), client.read(&mut buf)).await;
    assert!(matches!(closed, Ok(Ok(0)) | Ok(Err(_))), "closed: the app asks DNS again");
    server.await.unwrap().unwrap();
    assert!(router.test_streams.lock().as_ref().is_some_and(|q| q.len() == 1), "nothing was opened");
    assert!(pool.stats().stale_refused.load(std::sync::atomic::Ordering::Relaxed) >= 1);
    assert_eq!(pool.stats().dial_refused.load(std::sync::atomic::Ordering::Relaxed), 0, "refused at the gate, not at the last check");
}

/// The egress guard sees the name behind a fake address on the proxy listeners as on the
/// tunnel: the rules send everything DIRECT, the guard refuses that for its domain.
#[tokio::test]
async fn a_fake_address_of_a_guarded_name_is_guarded_on_the_proxy_listeners() {
    let pool = Arc::new(crate::fakeip::Pool::new("198.18.0.0".parse().unwrap(), 15));
    let _installed = crate::fakeip::install(pool.clone());
    let name = "fake-guarded.chatgpt.com";
    let fake = SocketAddr::new(pool.alloc(name).into(), 443);
    let cfg = crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n[Egress Guard]\nchatgpt = domains=chatgpt.com, expect-ip=203.0.113.0/28\n").unwrap();
    let router = Arc::new(Router::new(&cfg).unwrap());
    for socks in [false, true] {
        let (mut client, server) = serve_one(router.clone(), socks).await;
        assert!(connect_to(&mut client, socks, fake).await);
        client.write_all(&tls_hello(name)).await.unwrap();
        let mut buf = [0u8; 8];
        let closed = tokio::time::timeout(Duration::from_secs(5), client.read(&mut buf)).await;
        assert!(matches!(closed, Ok(Ok(0)) | Ok(Err(_))), "refused, not sent directly");
        server.await.unwrap().unwrap();
    }
    assert!(crate::conns::recent().iter().any(|c| c.target == format!("{name}:443") && c.rule == "GUARD,chatgpt"), "judged by the guard under its name");
}

/// SOCKS5 UDP to a fake address: sent to the name it stands for, and every reply comes
/// back as from the fake address the client used (a QUIC client drops anything else).
#[tokio::test]
async fn socks_udp_to_a_fake_address_is_sent_to_its_name_and_answered_from_that_address() {
    let pool = Arc::new(crate::fakeip::Pool::new("198.18.0.0".parse().unwrap(), 15));
    let _installed = crate::fakeip::install(pool.clone());
    let echo = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let fake = SocketAddr::new(pool.alloc("localhost").into(), echo.local_addr().unwrap().port());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nDOMAIN,localhost,DIRECT\nFINAL,REJECT").unwrap()).unwrap());
    let mut control = TcpStream::connect(listener.local_addr().unwrap()).await.unwrap();
    let task = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        socks5_udp_associate(socket, router).await.unwrap();
    });
    let mut head = [0u8; 3];
    control.read_exact(&mut head).await.unwrap();
    let bound = crate::udp::read_socks_addr(&mut control).await.unwrap();
    let client = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let mut packet = vec![0, 0, 0];
    Target::from(fake).write_socks_addr(&mut packet).unwrap();
    packet.extend_from_slice(b"ping");
    client.send_to(&packet, bound.to_string()).await.unwrap();
    let mut buf = [0u8; 128];
    let (n, from) = tokio::time::timeout(Duration::from_secs(2), echo.recv_from(&mut buf)).await.unwrap().unwrap();
    assert_eq!(&buf[..n], b"ping", "reached the name's real address");
    echo.send_to(b"pong", from).await.unwrap();
    let (n, _) = tokio::time::timeout(Duration::from_secs(2), client.recv_from(&mut buf)).await.unwrap().unwrap();
    let (source, offset) = parse_socks_addr(&buf[3..n]).unwrap();
    assert_eq!(source.to_string(), fake.to_string(), "answered as from the fake address it asked for");
    assert_eq!(&buf[3 + offset..n], b"pong");
    let live = crate::live::active().into_iter().find(|c| c.meta.target == format!("localhost:{}", fake.port())).expect("listed by its name");
    assert_eq!(live.down.load(std::sync::atomic::Ordering::Relaxed), 4);
    drop(control);
    tokio::time::timeout(Duration::from_secs(2), task).await.unwrap().unwrap();
}

#[tokio::test]
async fn closing_socks_control_cancels_a_blocked_udp_worker_and_its_reply_task() {
    let (network, mut remote) = crate::udp::pipe_pair();
    let capacity = network.tx.max_capacity();
    for _ in 0..capacity {
        network.tx.send(Packet { addr: Target::new("127.0.0.1", 9), data: vec![0] }).await.unwrap();
    }
    let ss = crate::proxy::ss2022::Ss2022::new(crate::proxy::ss2022::Kind::Aes256, "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=").unwrap();
    let app = ss.open_udp(network, Target::new("127.0.0.1", 12345));
    let observed = app.tx.clone();
    let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT").unwrap()).unwrap());
    *router.test_datagrams.lock() = Some(std::collections::VecDeque::from([("DIRECT".into(), app)]));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut control = TcpStream::connect(listener.local_addr().unwrap()).await.unwrap();
    let task = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        socks5_udp_associate(socket, router).await.unwrap();
    });
    let mut head = [0; 3];
    control.read_exact(&mut head).await.unwrap();
    assert_eq!(head, [5, 0, 0]);
    let bound = crate::udp::read_socks_addr(&mut control).await.unwrap();
    let client = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let destination = Target::from(client.local_addr().unwrap());
    let mut packet = vec![0, 0, 0];
    destination.write_socks_addr(&mut packet).unwrap();
    packet.extend_from_slice(b"queued payload");
    client.send_to(&packet, bound.to_string()).await.unwrap();
    tokio::time::timeout(Duration::from_secs(1), async {
        // The live flow is installed only after sending to the protocol pipe;
        // restored input capacity then proves its worker consumed the packet.
        while !crate::live::active().iter().any(|flow| flow.meta.target == destination.to_string()) || observed.capacity() != observed.max_capacity() {
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("SOCKS packet must reach the blocked protocol worker");
    drop(observed);
    drop(control);
    tokio::time::timeout(Duration::from_secs(1), task).await.unwrap().unwrap();
    tokio::time::timeout(Duration::from_millis(100), remote.tx.closed())
        .await
        .expect("closing control must retire the reply task and release the blocked worker");
    assert!(remote.rx.is_closed());
    let mut received = 0;
    while let Some(packet) = remote.rx.recv().await {
        assert_eq!(packet.data, [0], "old SOCKS payload must not escape after closure");
        received += 1;
    }
    assert_eq!(received, capacity);
}

#[tokio::test]
async fn socks_udp_flow_is_listed_and_removed_with_control_connection() {
    let echo = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let destination = echo.local_addr().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT").unwrap()).unwrap());
    let mut control = TcpStream::connect(listener.local_addr().unwrap()).await.unwrap();
    let task = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        socks5_udp_associate(socket, router).await.unwrap();
    });
    let mut head = [0u8; 3];
    control.read_exact(&mut head).await.unwrap();
    assert_eq!(head, [5, 0, 0]);
    let bound = crate::udp::read_socks_addr(&mut control).await.unwrap();
    let client = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let mut packet = vec![0, 0, 0];
    Target::from(destination).write_socks_addr(&mut packet).unwrap();
    packet.extend_from_slice(b"ping");
    client.send_to(&packet, bound.to_string()).await.unwrap();
    let mut buf = [0u8; 128];
    let (n, from) = tokio::time::timeout(Duration::from_secs(2), echo.recv_from(&mut buf)).await.unwrap().unwrap();
    assert_eq!(&buf[..n], b"ping");
    echo.send_to(b"pong", from).await.unwrap();
    let (n, _) = tokio::time::timeout(Duration::from_secs(2), client.recv_from(&mut buf)).await.unwrap().unwrap();
    assert_eq!(&buf[n - 4..n], b"pong");
    let unrelated = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    unrelated.send_to(&packet, bound.to_string()).await.unwrap();
    assert!(tokio::time::timeout(Duration::from_millis(200), echo.recv_from(&mut buf)).await.is_err());
    let live = crate::live::active().into_iter().find(|c| c.meta.target == destination.to_string()).unwrap();
    assert_eq!(live.meta.network, "UDP");
    assert_eq!(live.up.load(std::sync::atomic::Ordering::Relaxed), 4);
    assert_eq!(live.down.load(std::sync::atomic::Ordering::Relaxed), 4);
    drop(control);
    tokio::time::timeout(Duration::from_secs(2), task).await.unwrap().unwrap();
    assert!(!crate::live::active().iter().any(|c| c.id == live.id));
}
