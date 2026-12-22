use super::*;
/// Expressions are cached and reused, a huge one is refused, and many distinct ones
/// (reload after reload) still compile and match: the cache starts over instead of growing.
#[test]
fn priority_expressions_are_cached_within_a_bound() {
    let a = priority_regex("^HK").unwrap();
    assert!(Arc::ptr_eq(&a, &priority_regex("^HK").unwrap()));
    assert!(priority_regex("(a{1000}){1000}").is_err(), "compiles past the size limit");
    for i in 0..500 {
        assert!(priority_regex(&format!("^node{i}$")).unwrap().is_match(&format!("node{i}")));
    }
    assert!(priority_regex("^HK").unwrap().is_match("HK 01"));
}
#[test]
fn roaming_and_ipv6_rotation_are_the_same_network() {
    let home = NetworkEnvironment {
        interface: "en0".into(),
        kind: "WIFI".into(),
        ssid: Some("Home".into()),
        bssid: Some("aa:bb".into()),
        router: Some("192.168.1.1".parse().unwrap()),
        addresses: vec!["192.168.1.5".parse().unwrap(), "2001:db8::1".parse().unwrap()],
    };
    let mut roamed = home.clone();
    roamed.bssid = Some("aa:cc".into());
    roamed.addresses = vec!["192.168.1.5".parse().unwrap(), "2001:db8::9".parse().unwrap()];
    assert_eq!(roamed.changes(&home), vec!["bssid", "ipv6"]);
    assert!(!roamed.moved_from(&home));
    let mut renumbered = home.clone();
    renumbered.addresses = vec!["192.168.1.77".parse().unwrap()];
    assert!(renumbered.moved_from(&home), "a new IPv4 address is another network");
    let mut other = home.clone();
    other.ssid = Some("Cafe".into());
    assert!(other.moved_from(&home));
    assert!(!home.moved_from(&home));
}

fn dict(fields: &[(&str, crate::sysconfig::Value)]) -> crate::sysconfig::Dict {
    fields.iter().map(|(k, v)| (k.to_string(), v.clone())).collect()
}
fn txt(value: &str) -> crate::sysconfig::Value {
    crate::sysconfig::Value::Text(value.into())
}
fn lst(items: &[&str]) -> crate::sysconfig::Value {
    crate::sysconfig::Value::List(items.iter().map(|s| s.to_string()).collect())
}

/// A store with Wi-Fi on en0 behind another proxy's tunnel (utun6) as primary service.
fn store_behind_a_tunnel() -> std::collections::HashMap<String, crate::sysconfig::Dict> {
    use crate::sysconfig::Value;
    [
        ("State:/Network/Global/IPv4", dict(&[("PrimaryInterface", txt("utun6")), ("PrimaryService", txt("VPN")), ("Router", txt("198.18.0.1"))])),
        ("Setup:/Network/Global/IPv4", dict(&[("ServiceOrder", lst(&["AAAA", "WIFI", "VPN"]))])),
        ("State:/Network/Service/VPN/IPv4", dict(&[("Addresses", lst(&["198.18.0.1"])), ("InterfaceName", txt("utun6")), ("Router", txt("198.18.0.1"))])),
        (
            "State:/Network/Service/WIFI/IPv4",
            dict(&[("Addresses", lst(&["10.152.68.39"])), ("InterfaceName", txt("en0")), ("Router", txt("10.152.0.1")), ("AdditionalRoutes", Value::Other)]),
        ),
        ("State:/Network/Service/WIFI/IPv6", dict(&[("Router", txt("fe80::1"))])),
        ("State:/Network/Service/WIFI/DNS", dict(&[("ServerAddresses", lst(&["10.152.0.1", "fe80::1%en0"]))])),
        (
            "State:/Network/Interface/en0/AirPort",
            dict(&[("SSID", Value::Data(b"Office".to_vec())), ("BSSID", Value::Data(vec![0xaa, 0xbb, 0xcc, 0, 0x11, 0x22])), ("CHANNEL", Value::Other)]),
        ),
    ]
    .into_iter()
    .map(|(k, v)| (k.to_string(), v))
    .collect()
}

/// A VPN (here another proxy's Network Extension) is the primary service: the physical
/// Wi-Fi service later in the service order describes the real network.
#[test]
fn tunnels_in_front_of_the_real_network_are_skipped() {
    let store = store_behind_a_tunnel();
    let physical = physical_from(&store);
    assert_eq!(
        physical,
        PhysicalNetwork {
            interface: "en0".into(),
            router: Some("10.152.0.1".parse().unwrap()),
            router6: Some("fe80::1%en0".into()),
            dns: vec!["10.152.0.1".parse().unwrap(), "fe80::1".parse().unwrap()]
        }
    );
    let ipv4 = |id: &str| crate::sysconfig::Source::get(&store, &format!("State:/Network/Service/{id}/IPv4"));
    // A configured but inactive service (AAAA) has no state; only tunnels up: nothing physical.
    assert_eq!(physical_service(&["AAAA".to_string(), "WIFI".to_string()], ipv4), Some(("WIFI".into(), "en0".into())));
    assert_eq!(physical_service(&["VPN".to_string()], ipv4), None);
    assert_eq!(interface_dns_from(&store, "en0"), physical.dns);
    assert!(interface_dns_from(&store, "utun6").is_empty());
    for name in ["utun6", "ipsec0", "ppp0"] {
        assert!(is_tunnel(name), "{name}");
    }
    for name in ["en0", "en7", "pdp_ip0", "bridge100"] {
        assert!(!is_tunnel(name), "{name}");
    }
}

#[test]
fn manual_dns_overrides_dhcp_and_removal_restores_it() {
    let mut store = store_behind_a_tunnel();
    let dhcp = physical_from(&store).dns;
    store.insert("Setup:/Network/Service/WIFI/DNS".into(), dict(&[("ServerAddresses", lst(&["192.0.2.53"]))]));
    assert_eq!(physical_from(&store).dns, vec!["192.0.2.53".parse::<IpAddr>().unwrap()]);
    assert_eq!(interface_dns_from(&store, "en0"), physical_from(&store).dns);
    assert_eq!(
        service_dns_allowed(&store, "WIFI", |ip| ip.to_string() != "192.0.2.53"),
        dhcp,
        "our manual fake DNS must not replace the physical DHCP upstream"
    );
    store.remove("Setup:/Network/Service/WIFI/DNS");
    assert_eq!(physical_from(&store).dns, dhcp);
}

/// Where the IPv6 router is recorded: under the service for router advertisements, only in
/// the global IPv6 state for a manual configuration (seen in the test VM), and nowhere for a
/// router that advertises a default route but no prefix.
#[test]
fn the_ipv6_router_of_a_manual_service_comes_from_the_global_state() {
    let mut store = store_behind_a_tunnel();
    store.remove("State:/Network/Service/WIFI/IPv6");
    assert_eq!(physical_from(&store).router6, None, "no IPv6 state: no router");
    store.insert("State:/Network/Global/IPv6".into(), dict(&[("PrimaryService", txt("WIFI")), ("Router", txt("fd00:64::1"))]));
    assert_eq!(physical_from(&store).router6.as_deref(), Some("fd00:64::1"));
    store.insert("State:/Network/Global/IPv6".into(), dict(&[("PrimaryService", txt("VPN")), ("Router", txt("fd00:64::1"))]));
    assert_eq!(physical_from(&store).router6, None, "another service's router");
}

/// The reading that closed every guarded connection under load: a command
/// killed at its deadline gave empty output, taken for "no network". Now a part that
/// cannot be read makes the whole reading unknown (None), while a store that really has
/// no primary service is a real "no network".
#[test]
fn an_unreadable_network_is_unknown_not_absent() {
    let store = store_behind_a_tunnel();
    let addresses = |_: &str| Some(vec!["10.152.68.39".parse().unwrap()]);
    let named = |_: &str| -> Option<Option<String>> { panic!("the store has the name") };
    let env = NetworkEnvironment::read(&store, addresses, named).unwrap();
    assert_eq!(
        env,
        NetworkEnvironment {
            interface: "en0".into(),
            kind: "WIFI".into(),
            ssid: Some("Office".into()),
            bssid: Some("aa:bb:cc:00:11:22".into()),
            router: Some("10.152.0.1".parse().unwrap()),
            addresses: vec!["10.152.68.39".parse().unwrap()]
        }
    );
    // Addresses that cannot be read: unknown, never "no addresses".
    assert_eq!(NetworkEnvironment::read(&store, |_| None, named), None);
    // A Wi-Fi name the store withholds and networksetup does not answer: unknown.
    let mut hidden = store.clone();
    hidden.insert("State:/Network/Interface/en0/AirPort".into(), dict(&[("CHANNEL", crate::sysconfig::Value::Other)]));
    assert_eq!(NetworkEnvironment::read(&hidden, addresses, |_| None), None);
    assert_eq!(NetworkEnvironment::read(&hidden, addresses, |_| Some(None)).unwrap().ssid, None, "not associated is an answer");
    // No AirPort state: wired.
    let mut wired = store.clone();
    wired.remove("State:/Network/Interface/en0/AirPort");
    assert_eq!(NetworkEnvironment::read(&wired, addresses, named).unwrap().kind, "WIRED");
    // Really no network: an empty store reads as no interface, without asking for more.
    let empty = std::collections::HashMap::new();
    assert_eq!(NetworkEnvironment::read(&empty, |_| panic!(), named), Some(NetworkEnvironment::default()));
}

#[test]
fn network_conditions_match_the_outgoing_environment_and_preserve_case() {
    let env = NetworkEnvironment {
        interface: "en0".into(),
        kind: "WIFI".into(),
        ssid: Some("Office-East".into()),
        bssid: Some("AA:BB:CC:00:11:22".into()),
        router: Some("192.168.7.1".parse().unwrap()),
        addresses: vec!["192.168.7.10".parse().unwrap(), "fd00::8".parse().unwrap()],
    };
    for condition in ["SSID:Office-*", "BSSID:aa:bb:cc:*", "ROUTER:192.168.7.1", "TYPE:wifi", "IP-CIDR:192.168.7.0/24", "IP-CIDR:fd00::/64"] {
        assert!(env.matches(condition), "{condition}");
    }
    for condition in ["SSID:office-*", "ROUTER:192.168.8.1", "TYPE:WIRED", "IP-CIDR:10.0.0.0/8"] {
        assert!(!env.matches(condition), "{condition}");
    }
    assert!(!NetworkEnvironment::default().matches("SSID:*"));
    for value in ["<redacted>", "", "(null)", "unknown"] {
        assert!(!visible_wifi(value));
    }
}
#[test]
fn retained_history_removes_deleted_nodes_and_their_site_memory() {
    let mut history = QualityHistory::default();
    history.record("Keep", Some("keep.test"), Some(20));
    history.record("Removed", Some("removed.test"), None);
    history.record("Changed", Some("changed.test"), Some(10));
    let retained = history.retained(&["Keep".to_string()].into_iter().collect());
    assert_eq!(retained.nodes.len(), 1);
    assert_eq!(retained.sites.len(), 1);
    assert!(retained.nodes.contains_key("Keep"));
    assert!(retained.sites.contains_key(&("keep.test".into(), "Keep".into())));
    assert_eq!(history.nodes.len(), 3, "the active old router's history is unaffected");
}

#[test]
fn smart_quality_penalizes_failures_has_hysteresis_and_expires_site_memory() {
    let mut history = QualityHistory::default();
    let options = vec!["Fast".into(), "Stable".into()];
    for _ in 0..12 {
        history.record("Fast", None, Some(100));
        history.record("Stable", None, Some(110));
    }
    assert_eq!(history.candidates(&options, "Stable", None, &[])[0], "Stable", "similar scores keep current choice");
    history.record("Fast", Some("working.test"), Some(100));
    assert_eq!(history.candidates(&options, "Stable", Some("working.test"), &[])[0], "Fast", "a recent working site route wins among similarly healthy nodes");
    history.record("Stable", Some("site.test"), None);
    assert_eq!(history.candidates(&options, "Stable", Some("site.test"), &[])[0], "Fast");
    for _ in 0..15 {
        history.record("Stable", None, Some(1));
    }
    assert_eq!(history.candidates(&options, "Stable", Some("site.test"), &[])[0], "Fast", "site failure is remembered after global recovery");
    history.sites.get_mut(&("site.test".into(), "Stable".into())).unwrap().updated = Instant::now() - Duration::from_secs(3601);
    assert_eq!(history.candidates(&options, "Stable", Some("site.test"), &[])[0], "Stable");
    assert_eq!(history.candidates(&options, "Stable", None, &[("Stable".into(), 100.0)])[0], "Fast", "priority scales observed scores");
}
#[tokio::test]
async fn stream_observation_distinguishes_first_response_eof_and_cancellation() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let history = Arc::new(Mutex::new(QualityHistory::default()));
    let target = Target::new("first.test", 443);
    let (client, mut server) = tokio::io::duplex(64);
    let mut stream = observed_stream(Box::new(client), history.clone(), "Good", &target, Instant::now());
    stream.write_all(b"hello").await.unwrap();
    let mut data = [0; 5];
    server.read_exact(&mut data).await.unwrap();
    server.write_all(b"ok").await.unwrap();
    let mut reply = [0; 2];
    stream.read_exact(&mut reply).await.unwrap();
    assert!(history.lock().sites[&("first.test".into(), "Good".into())].success);
    let (client, server) = tokio::io::duplex(64);
    let mut stream = observed_stream(Box::new(client), history.clone(), "Bad", &target, Instant::now());
    stream.write_all(b"hello").await.unwrap();
    drop(server);
    assert_eq!(stream.read(&mut reply).await.unwrap(), 0);
    assert!(!history.lock().sites[&("first.test".into(), "Bad".into())].success);
    let (client, _server) = tokio::io::duplex(64);
    let mut stream = observed_stream(Box::new(client), history.clone(), "Cancelled", &target, Instant::now());
    stream.write_all(b"hello").await.unwrap();
    drop(stream);
    assert!(!history.lock().nodes.contains_key("Cancelled"), "client cancellation is not evidence of proxy failure");
}
#[tokio::test]
async fn udp_observer_keeps_each_direction_moving_when_the_other_is_saturated() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    for congested_download in [true, false] {
        let history = Arc::new(Mutex::new(QualityHistory::default()));
        let (inner, mut remote) = crate::udp::pipe_pair();
        let mut client = observed_udp(inner, history, "UDP");
        let count = Arc::new(AtomicUsize::new(0));
        let sending = if congested_download { remote.tx.clone() } else { client.tx.clone() };
        let progress = count.clone();
        let producer = tokio::spawn(async move {
            for _ in 0..600 {
                sending.send(crate::udp::Packet { addr: Target::new("busy.test", 443), data: vec![1] }).await.unwrap();
                progress.fetch_add(1, Ordering::SeqCst);
            }
        });
        tokio::time::timeout(Duration::from_secs(2), async {
            while count.load(Ordering::SeqCst) < 512 {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        let packet = crate::udp::Packet { addr: Target::new("independent.test", 443), data: vec![9] };
        let received = if congested_download {
            client.tx.send(packet).await.unwrap();
            tokio::time::timeout(Duration::from_secs(1), remote.rx.recv()).await.unwrap().unwrap()
        } else {
            remote.tx.send(packet).await.unwrap();
            tokio::time::timeout(Duration::from_secs(1), client.rx.recv()).await.unwrap().unwrap()
        };
        assert_eq!(received.data, vec![9]);
        producer.abort();
    }
    // Keep the outbound channel full before the observer sees this packet.
    // No response timer should start for payload that has not been enqueued.
    let history = Arc::new(Mutex::new(QualityHistory::default()));
    let (inner, _remote) = crate::udp::pipe_pair();
    for _ in 0..256 {
        inner.tx.send(crate::udp::Packet { addr: Target::new("queued.test", 443), data: vec![1] }).await.unwrap();
    }
    let observed = observed_udp(inner, history.clone(), "Blocked");
    observed.tx.send(crate::udp::Packet { addr: Target::new("not-sent.test", 443), data: vec![2] }).await.unwrap();
    tokio::time::sleep(Duration::from_millis(4100)).await;
    assert!(!history.lock().nodes.contains_key("Blocked"), "outbound queue backpressure must not count as missing remote replies");
}

#[tokio::test]
async fn udp_observation_tracks_real_channel_response_and_silent_failure() {
    let history = Arc::new(Mutex::new(QualityHistory::default()));
    let (inner, mut remote) = crate::udp::pipe_pair();
    let mut observed = observed_udp(inner, history.clone(), "UDP");
    observed.tx.send(crate::udp::Packet { addr: Target::new("one.test", 53), data: vec![1] }).await.unwrap();
    let packet = remote.rx.recv().await.unwrap();
    remote.tx.send(packet).await.unwrap();
    assert_eq!(observed.rx.recv().await.unwrap().data, vec![1]);
    assert!(history.lock().sites[&("one.test".into(), "UDP".into())].success);
    observed.tx.send(crate::udp::Packet { addr: Target::new("silent.test", 53), data: vec![2] }).await.unwrap();
    remote.rx.recv().await.unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if history.lock().sites.get(&("silent.test".into(), "UDP".into())).is_some_and(|site| !site.success) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    })
    .await
    .unwrap();
}
