use super::*;

#[test]
fn socks_udp_transport_limit_rejects_only_new_keys_without_evicting_live_entries() {
    let mut assocs = HashMap::new();
    for index in 0..MAX_FLOWS {
        assocs.insert(AssociationKey::new("P", &format!("service-{index}:443"), true, Some(index % 2)), ());
    }
    let existing = assocs.keys().next().unwrap().clone();
    let new = AssociationKey::new("P", "new-service:443", true, Some(0));
    assert!(has_capacity(&assocs, &existing));
    assert!(!has_capacity(&assocs, &new));
    assert_eq!(assocs.len(), MAX_FLOWS);
    assocs.remove(&existing);
    assert!(has_capacity(&assocs, &new));
}

#[test]
fn udp_associations_keep_guard_ownership_while_plain_flows_share() {
    let first = AssociationKey::new("P", "service:443", false, Some(0));
    let second = AssociationKey::new("P", "service:443", false, Some(1));
    let mut associations = std::collections::HashMap::new();
    associations.insert(first.clone(), "guard zero");
    associations.insert(second.clone(), "guard one");
    assert_eq!(associations.len(), 2);
    assert_eq!(associations[&first], "guard zero");
    assert_eq!(associations[&second], "guard one");
    assert_ne!(first, AssociationKey::new("P", "service:443", true, None));
    assert_eq!(AssociationKey::new("P", "a:443", false, None), AssociationKey::new("P", "b:53", false, None));
    assert_ne!(AssociationKey::new("P", "a:443", true, None), AssociationKey::new("P", "b:443", true, None));
}

#[tokio::test]
async fn socks_udp_retirement_keeps_distinct_guard_and_alias_references() {
    let mut replies = tokio::task::JoinSet::new();
    let mut table = Table::default();
    let mut peers = Vec::new();
    let keys = [
        AssociationKey::new("P", "same:443", false, Some(0)),
        AssociationKey::new("P", "same:443", false, Some(1)),
        AssociationKey::new("P", "same:443", true, None),
    ];
    for (index, key) in keys.iter().enumerate() {
        let target = format!("guard-reference-{index}:443");
        let live = crate::live::UdpLive::new(crate::live::ConnMeta { target: target.clone(), ..Default::default() });
        if index == 0 {
            live.0.close();
        }
        let last_sent = tokio::time::Instant::now() - if index == 2 { IDLE } else { Duration::ZERO };
        let flow = Flow::new(live, key.clone());
        *flow.activity.lock() = last_sent;
        table.markers.lock().insert(target.clone(), flow.marker());
        table.flows.insert(target, flow);
        let (app, peer) = crate::udp::pipe_pair();
        let UdpPipe { tx, rx } = app;
        let reply = replies.spawn(async move {
            std::future::pending::<()>().await;
            drop(rx);
        });
        table.associations.insert(key.clone(), Association { tx, reply, activity: Arc::new(Mutex::new(last_sent)) });
        peers.push(peer);
    }
    table.retire();
    assert_eq!(table.flows.len(), 1);
    assert_eq!(table.associations.len(), 1);
    assert!(table.associations.contains_key(&keys[1]), "the other guard is an independent owner");
    assert!(table.markers.lock().contains_key("guard-reference-0:443"), "guard-closed marker stays");
    assert!(!table.markers.lock().contains_key("guard-reference-2:443"), "idle marker retires");
    for index in [0, 2] {
        tokio::time::timeout(Duration::from_millis(100), peers[index].tx.closed()).await.unwrap();
        assert!(peers[index].rx.is_closed());
    }
    assert!(!peers[1].tx.is_closed());
    peers[1].rx.close();
    table.retire();
    assert!(table.associations.is_empty(), "a closed transport entry is reclaimed even with a flow reference");
    tokio::time::timeout(Duration::from_millis(100), peers[1].tx.closed()).await.unwrap();
}

#[tokio::test]
async fn explicit_close_retires_only_the_final_active_shared_reference() {
    let key = AssociationKey::new("P", "ignored", false, None);
    let mut table = Table::default();
    for index in 0..2 {
        let name = format!("shared-close-{index}:443");
        let live = crate::live::UdpLive::new(crate::live::ConnMeta { target: name.clone(), ..Default::default() });
        let flow = Flow::new(live, key.clone());
        table.markers.lock().insert(name.clone(), flow.marker());
        table.flows.insert(name, flow);
    }
    let (app, peer) = crate::udp::pipe_pair();
    let UdpPipe { tx, rx } = app;
    let mut replies = tokio::task::JoinSet::new();
    let reply = replies.spawn(async move {
        std::future::pending::<()>().await;
        drop(rx);
    });
    table.associations.insert(key.clone(), Association { tx, reply, activity: now() });
    table.flows["shared-close-0:443"].live.0.close();
    table.retire();
    assert!(table.associations.contains_key(&key));
    assert!(!peer.tx.is_closed(), "the other active target still owns the shared transport");
    table.flows["shared-close-1:443"].live.0.close();
    table.retire();
    assert!(table.associations.is_empty(), "recent activity cannot override explicit last-owner closure");
    tokio::time::timeout(Duration::from_millis(100), peer.tx.closed()).await.unwrap();
}

/// A SOCKS5 UDP association served by `router`: its control connection, and the relay's address.
async fn udp_association(router: Arc<Router>) -> (TcpStream, String) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut control = TcpStream::connect(listener.local_addr().unwrap()).await.unwrap();
    tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let _ = associate(socket, router).await;
    });
    let mut head = [0; 3];
    control.read_exact(&mut head).await.unwrap();
    let bound = crate::udp::read_socks_addr(&mut control).await.unwrap();
    (control, bound.to_string())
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
        associate(socket, serving).await.unwrap();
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
        associate(socket, serving).await.unwrap();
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
        associate(socket, router).await.unwrap();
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
        associate(socket, router).await.unwrap();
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
        associate(socket, router).await.unwrap();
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

/// QUIC to a bare address: held until the name in it is whole, then routed by that name and
/// sent whole, in order. A name the rules reject is not sent at all.
#[tokio::test]
async fn quic_to_an_address_waits_for_its_name_and_is_routed_by_it() {
    use crate::mitm::quic_sni::tests::initials;
    let rules = "[General]\nsniff-quic = 8443\n[Rule]\nDOMAIN,allowed.example,DIRECT\nFINAL,REJECT\n";
    let router = Arc::new(Router::new(&crate::config::Config::parse(rules).unwrap()).unwrap());
    let (app, mut origin) = crate::udp::pipe_pair();
    *router.test_datagrams.lock() = Some(std::collections::VecDeque::from([("DIRECT".into(), app)]));
    let (_control, bound) = udp_association(router).await;
    let client = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let send = async |address: &str, data: &[u8]| {
        let mut packet = vec![0, 0, 0];
        Target::new(address, 8443).write_socks_addr(&mut packet).unwrap();
        packet.extend_from_slice(data);
        client.send_to(&packet, &bound).await.unwrap();
    };
    let packets = initials("allowed.example", 2);
    send("192.0.2.120", &packets[0]).await;
    assert!(tokio::time::timeout(Duration::from_millis(100), origin.rx.recv()).await.is_err(), "half a name is not routed yet");
    send("192.0.2.120", &packets[1]).await;
    for sent in &packets {
        assert_eq!(&tokio::time::timeout(Duration::from_secs(1), origin.rx.recv()).await.unwrap().unwrap().data, sent);
    }
    send("192.0.2.121", &initials("other.example", 1)[0]).await;
    send("192.0.2.122", b"not QUIC").await;
    assert!(tokio::time::timeout(Duration::from_millis(100), origin.rx.recv()).await.is_err(), "neither name nor address is allowed");
}
