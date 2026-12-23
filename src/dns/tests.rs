#[test]
fn wildcard_matching_handles_pathological_patterns_without_recursion() {
    assert!(!glob(b"*a*a*a*a*a*a*a*ab", &[b'a'; 20]));
    let pattern = format!("{}b", "*a".repeat(120));
    let name = "a".repeat(253);
    assert!(!glob(pattern.as_bytes(), name.as_bytes()));
    assert!(glob(pattern.as_bytes(), format!("{name}b").as_bytes()));
    assert!(glob("*".repeat(100_000).as_bytes(), b"example.com"));
    assert!(!glob(format!("{}b", "*".repeat(100_000)).as_bytes(), b"example.com"));
}

#[test]
fn iterative_wildcards_preserve_existing_match_semantics() {
    fn reference(p: &[u8], s: &[u8]) -> bool {
        match (p.first(), s.first()) {
            (None, None) => true,
            (Some(b'*'), _) => reference(&p[1..], s) || (!s.is_empty() && reference(p, &s[1..])),
            (Some(b'?'), Some(_)) => reference(&p[1..], &s[1..]),
            (Some(a), Some(b)) if a == b => reference(&p[1..], &s[1..]),
            _ => false,
        }
    }
    fn words(alphabet: &[u8], depth: usize) -> Vec<Vec<u8>> {
        let mut all = vec![Vec::new()];
        let mut level = vec![Vec::new()];
        for _ in 0..depth {
            level = level
                .iter()
                .flat_map(|prefix| {
                    alphabet.iter().map(move |c| {
                        let mut next = prefix.clone();
                        next.push(*c);
                        next
                    })
                })
                .collect();
            all.extend(level.clone());
        }
        all
    }
    for p in words(b"ab*?", 5) {
        for s in words(b"ab", 4) {
            assert_eq!(glob(&p, &s), reference(&p, &s), "pattern {p:?}, name {s:?}");
        }
    }
}

#[test]
fn a_proxys_own_name_is_never_resolved_through_a_proxy() {
    assert!(super::follows_rules(false, true, false), "ordinary lookups follow the rules when asked to");
    assert!(!super::follows_rules(false, true, true), "a proxy's server name goes straight out, never through the rules");
    assert!(!super::follows_rules(true, true, false), "a DNS rule's own outbound decides instead");
    assert!(!super::follows_rules(false, false, false));
}

/// A pooled DoT connection answers the next query without a new handshake (the host
/// here cannot be dialled), and one that no longer answers is dropped, not kept.
#[tokio::test]
async fn dot_reuses_an_idle_connection_and_drops_a_dead_one() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let up = super::Upstream::new(super::Server::Tls { host: "dot.invalid".into(), port: 853 });
    let (client, mut server) = tokio::io::duplex(4096);
    tokio::spawn(async move {
        // Echoes each length-prefixed query back as its answer.
        loop {
            let Ok(len) = server.read_u16().await else { return };
            let mut msg = vec![0; len as usize];
            if server.read_exact(&mut msg).await.is_err() {
                return;
            }
            let mut out = len.to_be_bytes().to_vec();
            out.extend(msg);
            if server.write_all(&out).await.is_err() {
                return;
            }
        }
    });
    up.keep_dot(Box::new(client), privacy::Route::local("fixture"));
    for query in [b"first".as_slice(), b"second"] {
        assert_eq!(super::dot_exchange(&up, "dot.invalid", 853, query, false).await.unwrap(), query);
    }
    assert_eq!(up.dot.lock().len(), 1, "the same connection went back to the pool");

    let (dead, _quiet) = tokio::io::duplex(64);
    *up.dot.lock() = vec![(Box::new(dead) as super::BoxStream, std::time::Instant::now(), privacy::Route::local("fixture"))];
    // After the dead one it dials anew, which cannot succeed here: only the pool matters.
    let attempt = tokio::time::timeout(std::time::Duration::from_secs(3), super::dot_exchange(&up, "dot.invalid", 853, b"q", false)).await;
    assert!(!matches!(attempt, Ok(Ok(_))));
    assert!(up.dot.lock().is_empty(), "a connection that did not answer is not kept");
}

#[test]
fn a_dns_server_the_rules_refuse_is_not_asked_again_for_a_while() {
    let t0 = std::time::Instant::now();
    assert!(!refused_recently("refused.test:443", t0));
    note_refused("refused.test:443", t0);
    assert!(refused_recently("refused.test:443", t0 + std::time::Duration::from_secs(5)), "fails fast, without a new request");
    assert!(!refused_recently("other.test:443", t0));
    assert!(!refused_recently("refused.test:443", t0 + RULE_REFUSAL), "and tries again later");
}

use super::*;

#[test]
fn truncated_responses_are_rejected_instead_of_indexing_past_the_end() {
    // Two bytes that happen to match the query ID used to reach `p[2]`.
    assert_eq!(parse_a_records(&[0x12, 0x34], 0x1234), None);
    assert_eq!(parse_a_records(&[], 0x1234), None);
    assert!(answer_ips(&[0x12, 0x34, 0x81]).is_empty());
    assert_eq!(cache_ttl(&[0x12, 0x34, 0x81, 0x80]), None);
}

#[test]
fn always_real_patterns_normalize_names_and_keep_other_domains_fake() {
    let config = Config::parse("[General]\nalways-real-ip=*.LAN, Exact.Example.\n[Rule]\nFINAL,DIRECT").unwrap();
    let resolver = Resolver::new(&config).unwrap();
    assert!(resolver.always_real_pattern("Router.Lan.").is_some());
    assert!(resolver.always_real_pattern("exact.example").is_some());
    assert!(resolver.always_real_pattern("other.example").is_none());
    assert!(resolver.always_real_pattern("notlan").is_none());
}

fn query(name: &str, qtype: u16) -> Vec<u8> {
    let mut q = vec![0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0];
    for l in name.split('.') {
        q.push(l.len() as u8);
        q.extend_from_slice(l.as_bytes());
    }
    q.push(0);
    q.extend_from_slice(&qtype.to_be_bytes());
    q.extend_from_slice(&[0, 1]);
    q
}

#[tokio::test]
async fn fake_answers() {
    let f = FakeDns::new(Ipv4Addr::new(198, 18, 0, 0), 15, vec![]);
    let resp = f.handle(&query("WWW.Google.com", TYPE_A)).await.unwrap();
    let ips = parse_a_records(&resp, 0x1234).unwrap();
    assert_eq!(ips, vec![IpAddr::V4(Ipv4Addr::new(198, 18, 0, 3))]);
    assert_eq!(f.lookup(Ipv4Addr::new(198, 18, 0, 3)).as_deref(), Some("www.google.com"));
    assert_eq!(f.alloc("www.google.com"), Ipv4Addr::new(198, 18, 0, 3));
    assert!(f.contains(Ipv4Addr::new(198, 19, 255, 1)));
    assert!(!f.contains(Ipv4Addr::new(198, 20, 0, 1)));
    // An SVCB or HTTPS record names the real addresses: with one, an app went round its fake one.
    for kind in [TYPE_AAAA, TYPE_SVCB, TYPE_HTTPS] {
        let resp = f.handle(&query("a.com", kind)).await.unwrap();
        assert_eq!((be16(&resp, 6), resp[3] & 0x0f), (Some(0), 0), "type {kind}: no record, and the name exists");
    }
}

#[tokio::test]
async fn guarded_names_are_answered_here_for_every_type_and_never_asked_upstream() {
    let mut config = crate::guard::GuardConfig::default();
    config.set("c = domains=chatgpt.com, policy=P, expect-ip=203.0.113.7").unwrap();
    let guard = crate::guard::Guard::new(config);
    // No upstream at all: anything forwarded would come back as None.
    let f = FakeDns::new(Ipv4Addr::new(198, 18, 0, 0), 15, vec![]);
    let a = f.handle_guarded(&query("api.chatgpt.com", TYPE_A), Some(&guard)).await.unwrap();
    assert_eq!(parse_a_records(&a, 0x1234).unwrap().len(), 1, "a fake address");
    for qtype in [TYPE_AAAA, 65, 64, 16] {
        let r = f.handle_guarded(&query("api.chatgpt.com", qtype), Some(&guard)).await.expect("answered here");
        assert_eq!(be16(&r, 6), Some(0), "type {qtype}: no records, so no ECH keys and no IPv6");
    }
}

#[test]
fn pool_wraps_and_evicts() {
    let f = FakeDns::new(Ipv4Addr::new(10, 0, 0, 0), 29, vec![]);
    let first = f.alloc("a0");
    for i in 1..10 {
        f.alloc(&format!("a{i}"));
    }
    assert_eq!(f.lookup(first).as_deref(), Some("a8"));
    assert!(f.alloc("a0") != Ipv4Addr::new(10, 0, 0, 7));
}

#[test]
fn servers() {
    for text in ["https://[2001:db8::1]:8443/dns-query", "tls://[2001:db8::1]:853", "quic://[2001:db8::1]:784"] {
        let server = Server::parse(text).unwrap();
        assert_eq!(Server::parse(&server.to_string()).unwrap(), server);
    }
    assert_eq!(Server::parse("8.8.8.8").unwrap(), Server::Udp("8.8.8.8:53".parse().unwrap()));
    assert_eq!(Server::parse("1.1.1.1:5353").unwrap(), Server::Udp("1.1.1.1:5353".parse().unwrap()));
    assert_eq!(Server::parse("[2001:db8::1]").unwrap(), Server::Udp("[2001:db8::1]:53".parse().unwrap()));
    assert_eq!(Server::parse("https://1.1.1.1/dns-query").unwrap(), Server::Https { host: "1.1.1.1".into(), port: 443, path: "/dns-query".into() });
    assert_eq!(Server::parse("https://dns.example:8443").unwrap(), Server::Https { host: "dns.example".into(), port: 8443, path: "/dns-query".into() });
    assert_eq!(Server::parse("tls://8.8.8.8").unwrap(), Server::Tls { host: "8.8.8.8".into(), port: 853 });
    assert_eq!(Server::parse("quic://dns.adguard.com:784").unwrap(), Server::Quic { host: "dns.adguard.com".into(), port: 784 });
    assert_eq!(Server::parse("h3://dns.google/dns-query").unwrap(), Server::Https3 { host: "dns.google".into(), port: 443, path: "/dns-query".into() });
    assert_eq!(Server::parse("h3://[2001:db8::1]:8443").unwrap(), Server::Https3 { host: "2001:db8::1".into(), port: 8443, path: "/dns-query".into() });
    assert_eq!(Server::parse("h3://dns.google/q").unwrap().to_string(), "h3://dns.google:443/q");
    assert!(Server::parse("h3://dns.google").unwrap().is_encrypted());
    assert_eq!(Server::parse("syslib").unwrap(), Server::System);
    assert!(Server::parse("dns.google").is_err());
}

/// A DoH3 query is POSTed as application/dns-message over HTTP/3 and the answer read back.
#[tokio::test]
async fn doh3_posts_the_query_and_reads_the_answer() {
    use bytes::Buf;
    let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![cert.cert.der().clone()], rustls::pki_types::PrivateKeyDer::Pkcs8(cert.key_pair.serialize_der().into()))
        .unwrap();
    tls.alpn_protocols = vec![b"h3".to_vec()];
    let config = quinn::ServerConfig::with_crypto(Arc::new(quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap()));
    let endpoint = quinn::Endpoint::server(config, "127.0.0.1:0".parse().unwrap()).unwrap();
    let port = endpoint.local_addr().unwrap().port();
    let server = tokio::spawn(async move {
        let conn = endpoint.accept().await.unwrap().await.unwrap();
        let mut http = h3::server::Connection::<_, Bytes>::new(h3_quinn::Connection::new(conn)).await.unwrap();
        let resolver = http.accept().await.unwrap().unwrap();
        let (request, mut stream) = resolver.resolve_request().await.unwrap();
        assert_eq!((request.method().as_str(), request.uri().path()), ("POST", "/q"));
        assert_eq!(request.headers()["content-type"], "application/dns-message");
        let mut body = Vec::new();
        while let Some(mut chunk) = stream.recv_data().await.unwrap() {
            body.extend_from_slice(&chunk.copy_to_bytes(chunk.remaining()));
        }
        let mut answer = body.clone();
        answer.extend_from_slice(b"-answer");
        stream.send_response(http::Response::builder().status(200).body(()).unwrap()).await.unwrap();
        stream.send_data(Bytes::from(answer)).await.unwrap();
        stream.finish().await.unwrap();
        let _ = http.accept().await;
    });
    let reply =
        tokio::time::timeout(Duration::from_secs(5), DOH3_TEST_INSECURE.scope((), doh3_exchange("127.0.0.1", port, "/q", b"query"))).await.unwrap().unwrap();
    assert_eq!(reply, b"query-answer");
    server.abort();
}

#[test]
fn host_matching() {
    let entries: Vec<(String, String)> = [
        ("example.com", "1.2.3.4"),
        ("*.lan", "server:192.168.1.1"),
        ("*.example.com", "5.6.7.8, ::1"),
        ("corp.internal", "server:syslib"),
        ("Printer.LAN", "10.0.0.9"),
    ]
    .iter()
    .map(|(a, b)| (a.to_string(), b.to_string()))
    .collect();
    let h = Hosts::parse(&entries).unwrap();
    let v4 = |s: &str| s.parse::<IpAddr>().unwrap();
    assert_eq!(h.lookup("example.com"), Some(&HostValue::Static(vec![v4("1.2.3.4")])));
    assert_eq!(h.lookup("www.example.com"), Some(&HostValue::Static(vec![v4("5.6.7.8"), v4("::1")])));
    assert_eq!(h.lookup("nas.lan"), Some(&HostValue::Server(vec![Server::Udp("192.168.1.1:53".parse().unwrap())])));
    // Exact names win over patterns, whatever the order.
    assert_eq!(h.lookup("printer.lan"), Some(&HostValue::Static(vec![v4("10.0.0.9")])));
    assert_eq!(h.lookup("corp.internal"), Some(&HostValue::Server(vec![Server::System])));
    assert_eq!(h.lookup("lan"), None);
    assert_eq!(h.lookup("example.org"), None);
    for (name, value) in [("a.com", "1.2.3.4x"), ("a.com", "1.2.3"), ("a.com", "b.com, c.com"), ("a.com", "")] {
        assert!(Hosts::parse(&[(name.into(), value.into())]).is_err(), "{name} = {value}");
    }
    for name in ["DOMAIN-SET:https://x.test/a", "example.com:443", "a.com/x"] {
        assert!(Hosts::parse(&[(name.into(), "1.2.3.4".into())]).unwrap().is_empty(), "{name} is left out, with a notice");
    }
    let mut big = build_response(&query("big.example", TYPE_A), &parse_question(&query("big.example", TYPE_A)).unwrap(), &["192.0.2.1".parse().unwrap()], 60);
    big.extend(std::iter::repeat_n(0, 2000));
    let mut cache = Cache::default();
    let before = cache.generation;
    cache.flush();
    assert_ne!(cache.generation, before, "a flush starts a new generation that older queries cannot write into");
    let cut = truncated(&big);
    assert_eq!(cut[2] & 0x02, 0x02, "TC set");
    assert_eq!(&cut[6..12], &[0; 6], "no records");
    assert_eq!(question_end(&cut), Some(cut.len()), "header and question only");
    let first = Hosts::parse(&[("Dup.Example.".into(), "192.0.2.1".into()), ("dup.example".into(), "192.0.2.2".into())]).unwrap();
    assert!(
        matches!(first.lookup("dup.example"), Some(HostValue::Static(ips)) if ips == &["192.0.2.1".parse::<IpAddr>().unwrap()]),
        "the first definition wins"
    );
}

#[test]
fn static_answers_by_family() {
    let q4 = query("x.test", TYPE_A);
    let q = parse_question(&q4).unwrap();
    let ips = [v("10.1.2.3"), v("fe80::1")];
    let resp = build_response(&q4, &q, &ips, STATIC_TTL);
    assert_eq!(answer_ips(&resp), vec![v("10.1.2.3")]);
    let q6 = query("x.test", TYPE_AAAA);
    let resp = build_response(&q6, &parse_question(&q6).unwrap(), &ips, STATIC_TTL);
    assert_eq!(answer_ips(&resp), vec![v("fe80::1")]);
}

fn v(s: &str) -> IpAddr {
    s.parse().unwrap()
}

#[test]
fn cache_respects_ttl() {
    let q = query("cache.test", TYPE_A);
    let parsed = parse_question(&q).unwrap();
    let resp = build_response(&q, &parsed, &[v("1.2.3.4")], 10);
    assert_eq!(cache_ttl(&resp), Some(10));
    let mut c = Cache::default();
    let t0 = Instant::now();
    c.put("cache.test", TYPE_A, &resp, t0);
    let hit = c.get("cache.test", TYPE_A, 0xBEEF, t0 + Duration::from_secs(4)).unwrap();
    assert_eq!(be16(&hit, 0), Some(0xBEEF));
    let (_, recs) = records(&hit).unwrap();
    assert_eq!(be32(&hit, recs[0].ttl_at), Some(6));
    assert_eq!(answer_ips(&hit), vec![v("1.2.3.4")]);
    assert_eq!(c.list(t0 + Duration::from_secs(4))[0].ttl_left, 6);
    assert!(c.get("cache.test", TYPE_A, 1, t0 + Duration::from_secs(10)).is_none());
    assert!(c.list(t0).is_empty());

    // TTL 0 is never cached; empty answers are cached briefly.
    c.put("zero.test", TYPE_A, &build_response(&q, &parsed, &[v("1.2.3.4")], 0), t0);
    assert!(c.get("zero.test", TYPE_A, 1, t0).is_none());
    let empty = build_response(&q, &parsed, &[], 0);
    assert_eq!(cache_ttl(&empty), Some(NEGATIVE_TTL));
    let mut servfail = empty.clone();
    servfail[3] = 0x82;
    assert_eq!(cache_ttl(&servfail), None);
    c.put("cache.test", TYPE_A, &resp, t0);
    assert_eq!(c.flush(), 1);
}

/// A full cache drops its oldest answers, not all of them (it was cleared at once when full,
/// and the panel's DNS list with it).
#[test]
fn a_full_cache_drops_its_oldest_answers_not_all() {
    let mut c = Cache::default();
    let t0 = Instant::now();
    let answer = |name: &str| {
        let q = query(name, TYPE_A);
        let parsed = parse_question(&q).unwrap();
        build_response(&q, &parsed, &[v("1.2.3.4")], 3600)
    };
    for i in 0..MAX_CACHE {
        c.put(&format!("n{i}.test"), TYPE_A, &answer(&format!("n{i}.test")), t0 + Duration::from_millis(i as u64));
    }
    assert_eq!(c.list(t0).len(), MAX_CACHE);
    let later = t0 + Duration::from_secs(10);
    c.put("new.test", TYPE_A, &answer("new.test"), later);
    let left = c.list(later).len();
    assert!(left > MAX_CACHE * 3 / 4 && left < MAX_CACHE, "kept {left}");
    assert!(c.get("new.test", TYPE_A, 1, later).is_some(), "the newest is kept");
    assert!(c.get("n0.test", TYPE_A, 1, later).is_none(), "the oldest went");
    assert!(c.get(&format!("n{}.test", MAX_CACHE - 1), TYPE_A, 1, later).is_some(), "recent ones stay");
    // Refreshing a name already cached evicts nothing.
    let before = c.list(later).len();
    c.put("new.test", TYPE_A, &answer("new.test"), later);
    assert_eq!(c.list(later).len(), before);
}

#[test]
fn hijack_entries() {
    assert_eq!(parse_hijack("8.8.8.8:53").unwrap(), (Some(v("8.8.8.8")), 53));
    assert_eq!(parse_hijack("*:53").unwrap(), (None, 53));
    assert_eq!(parse_hijack("1.1.1.1").unwrap(), (Some(v("1.1.1.1")), 53));
    assert!(parse_hijack("dns.google:53").is_err());
}

#[tokio::test]
async fn ipv6_switch_controls_aaaa_without_disabling_ipv4() {
    let cfg = Config::parse("[General]\nipv6=false\n[Host]\nstatic.test=10.9.8.7,2001:db8::1\n[Rule]\nFINAL,DIRECT").unwrap();
    let r = Resolver::new(&cfg).unwrap();
    assert!(!r.ipv6_enabled());
    assert_eq!(r.lookup_ips("static.test").await.unwrap(), vec![v("10.9.8.7")]);
    let reply = r.query(&query("static.test", TYPE_AAAA)).await.unwrap();
    assert!(parse_a_records(&reply, 0x1234).unwrap().is_empty());
    let cfg = Config::parse("[General]\nipv6=true\n[Host]\nstatic.test=10.9.8.7,2001:db8::1\n[Rule]\nFINAL,DIRECT").unwrap();
    let r = Resolver::new(&cfg).unwrap();
    let ips = r.lookup_ips("static.test").await.unwrap();
    assert!(ips.contains(&v("10.9.8.7")) && ips.contains(&v("2001:db8::1")));
    assert!(Config::parse("[General]\nipv6=maybe").is_err());
}

#[tokio::test]
async fn resolver_static_hosts_win() {
    let cfg = Config { hosts: vec![("static.test".into(), "10.9.8.7".into())], ..Config::default() };
    let r = Resolver::new(&cfg).unwrap();
    assert_eq!(r.lookup_v4("Static.Test").await.unwrap(), vec![v("10.9.8.7")]);
    assert!(r.is_configured());
}

#[test]
fn network_dns_follows_the_current_network() {
    use crate::policy::NetworkEnvironment;
    let cfg = Config::parse("[General]\ndns-server = 223.5.5.5\n[Network DNS]\nSSID:Home-* = 192.168.1.1, https://1.1.1.1/dns-query\nTYPE:WIRED = 10.0.0.53\nIP-CIDR:10.20.0.0/16 = tls://8.8.8.8\n").unwrap();
    let r = Resolver::new(&cfg).unwrap();
    assert!(r.follows_network() && r.is_configured());
    let names = |r: &Resolver| r.upstreams_for("example.com").iter().map(|u| u.server.to_string()).collect::<Vec<_>>();
    let general = names(&r);

    // First match wins; encrypted servers are preferred, as in [General].
    let home = NetworkEnvironment { kind: "WIFI".into(), ssid: Some("Home-5G".into()), ..Default::default() };
    assert!(r.apply_network(&home));
    assert_eq!(r.network_condition().as_deref(), Some("SSID:Home-*"));
    assert_eq!(names(&r).len(), 1);
    assert!(names(&r)[0].contains("1.1.1.1"));
    // While an encrypted server's own name is looked up, its network's plain servers answer.
    let boot = BOOTSTRAP.sync_scope((), || names(&r));
    assert!(boot.len() == 1 && boot[0].contains("192.168.1.1"), "{boot:?}");
    assert!(!r.apply_network(&home), "same network, no change");

    let wired = NetworkEnvironment { kind: "WIRED".into(), addresses: vec!["10.20.1.2".parse().unwrap()], ..Default::default() };
    assert!(r.apply_network(&wired));
    assert_eq!(r.network_condition().as_deref(), Some("TYPE:WIRED"));
    assert!(names(&r)[0].contains("10.0.0.53"));

    // No match: back to [General].
    assert!(r.apply_network(&NetworkEnvironment { kind: "WIFI".into(), ssid: Some("Cafe".into()), ..Default::default() }));
    assert_eq!(r.network_condition(), None);
    assert_eq!(names(&r), general);
    // [Host] servers still win over the network's.
    let cfg = Config::parse("[Network DNS]\nTYPE:WIRED = 10.0.0.53\n[Host]\n*.lan = server:192.168.1.1\n").unwrap();
    let r = Resolver::new(&cfg).unwrap();
    r.apply_network(&wired);
    assert!(r.upstreams_for("nas.lan")[0].server.to_string().contains("192.168.1.1"));
}

#[test]
fn dns_rule_negation_requires_external_set_data() {
    let config = Config::parse(concat!("[DNS Rule]\n", r#"{"match":"NOT,((SRS-SET,fixture.srs))","servers":["1.1.1.1"]}"#,)).unwrap();
    let resolver = Resolver::new(&config).unwrap();
    let condition = &resolver.rules[0].matcher;
    assert_eq!(domain_rule_matches(condition, "example.test"), None);
    let sets = resolver.rule_sets();
    let mut data = sets[0].data.write();
    data.loaded = true;
    data.exact.insert("example.test".into());
    drop(data);
    assert_eq!(domain_rule_matches(condition, "example.test"), Some(false));
    assert_eq!(domain_rule_matches(condition, "outside.test"), Some(true));
}

fn fallback_test_config() -> Config {
    let mut config = Config::parse("[DNS Rule]\n{\"match\":\"DOMAIN,policy.fallback.test\",\"servers\":[\"1.1.1.1\"]}\n{\"match\":\"FINAL\",\"servers\":[\"1.1.1.1\"]}\n[Host]\nhost.fallback.test=server:1.1.1.1\n").unwrap();
    config.dns_fallback = Some(
        serde_json::from_value(serde_json::json!({
            "servers": ["8.8.8.8"], "geoip": false, "ipcidr": ["240.0.0.0/4"],
            "domains": ["+.forced.fallback.test"]
        }))
        .unwrap(),
    );
    config
}

fn test_upstream(handler: impl Fn(&[u8]) -> Result<Vec<u8>> + Send + Sync + 'static) -> Arc<Upstream> {
    let mut upstream = Upstream::new(Server::parse("1.1.1.1").unwrap());
    Arc::get_mut(&mut upstream).unwrap().test_exchange = Some(Arc::new(handler));
    upstream
}

#[tokio::test]
async fn fallback_query_filters_final_answers_and_preserves_policy_host_and_cache() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let primary_count = Arc::new(AtomicUsize::new(0));
    let backup_count = Arc::new(AtomicUsize::new(0));
    let primary = {
        let count = primary_count.clone();
        test_upstream(move |wire| {
            count.fetch_add(1, Ordering::SeqCst);
            let question = parse_question(wire).unwrap();
            if question.name.starts_with("error.") {
                bail!("fixture upstream failure");
            }
            let ips = if question.name.starts_with("empty.") {
                vec![]
            } else if question.name.starts_with("clean.") {
                vec![v("1.2.3.4")]
            } else {
                vec![v("240.0.0.7")]
            };
            Ok(build_response(wire, &question, &ips, 60))
        })
    };
    let backup = {
        let count = backup_count.clone();
        test_upstream(move |wire| {
            count.fetch_add(1, Ordering::SeqCst);
            let question = parse_question(wire).unwrap();
            Ok(build_response(wire, &question, &[v("8.8.4.4")], 60))
        })
    };
    let mut resolver = Resolver::new(&fallback_test_config()).unwrap();
    for rule in &mut resolver.rules {
        rule.servers = vec![primary.clone()];
    }
    for server in resolver.per_domain.values_mut() {
        *server = primary.clone();
    }
    resolver.fallback.as_mut().unwrap().servers = vec![backup];
    // Use the endpoint-local cache to keep these tests independent of the installed resolver.
    PROXY_ENDPOINT
        .scope((), async {
            for (name, expected) in [
                ("clean.fallback.test", "1.2.3.4"),
                ("polluted.fallback.test", "8.8.4.4"),
                ("empty.fallback.test", "8.8.4.4"),
                ("error.fallback.test", "8.8.4.4"),
                ("policy.fallback.test", "240.0.0.7"),
                ("host.fallback.test", "240.0.0.7"),
            ] {
                let reply = resolver.query(&query(name, TYPE_A)).await.unwrap();
                assert_eq!(answer_ips(&reply), [v(expected)], "{name}");
                assert_eq!(be16(&reply, 0), Some(0x1234));
            }
            let before = primary_count.load(Ordering::SeqCst);
            let reply = resolver.query(&query("nested.forced.fallback.test", TYPE_A)).await.unwrap();
            assert_eq!(answer_ips(&reply), [v("8.8.4.4")]);
            assert_eq!(primary_count.load(Ordering::SeqCst), before, "forced fallback must not contact primary");
            let backups = backup_count.load(Ordering::SeqCst);
            resolver.query(&query("polluted.fallback.test", TYPE_A)).await.unwrap();
            assert_eq!(backup_count.load(Ordering::SeqCst), backups, "chosen backup response is cached");
        })
        .await;
}

#[tokio::test]
async fn fallback_fast_backup_never_outpaces_a_clean_primary() {
    let filter = Fallback::new(fallback_test_config().dns_fallback.as_ref().unwrap(), &Config::default()).unwrap();
    let wire = query("timing.fallback.test", TYPE_A);
    let q = parse_question(&wire).unwrap();
    let primary = build_response(&wire, &q, &[v("1.2.3.4")], 60);
    let backup = build_response(&wire, &q, &[v("8.8.4.4")], 60);
    let response = select_fallback(
        &filter,
        false,
        async {
            tokio::task::yield_now().await;
            Ok(primary)
        },
        async { Ok(backup) },
    )
    .await
    .unwrap();
    assert_eq!(answer_ips(&response), [v("1.2.3.4")]);
}

#[test]
fn fallback_geoip_domains_and_structure_are_checked_offline() {
    let mut config = fallback_test_config();
    let fallback = config.dns_fallback.as_mut().unwrap();
    fallback.geoip = true;
    let filter = Fallback::new(fallback, &Config::default()).unwrap();
    let wire = query("geo.fallback.test", TYPE_A);
    let q = parse_question(&wire).unwrap();
    assert!(filter.accepts(&build_response(&wire, &q, &[v("223.5.5.5")], 60)));
    assert!(!filter.accepts(&build_response(&wire, &q, &[v("8.8.8.8")], 60)));
    assert!(!filter.accepts(&build_response(&wire, &q, &[v("223.5.5.5"), v("8.8.8.8")], 60)));
    for (pattern, matches, misses) in [
        ("*.example.test", "a.example.test", "deep.a.example.test"),
        ("+.example.test", "example.test", "other.test"),
        (".example.test", "deep.a.example.test", "example.test"),
    ] {
        let rule = crate::rule::Rule::parse(&format!("{},DIRECT", clash_domain_rule(pattern).unwrap())).unwrap();
        assert!(rule.matcher.match_domain(matches));
        assert!(!rule.matcher.match_domain(misses));
    }
    for invalid in ["a*b.test", "a..test", "+", "a.test."] {
        assert!(clash_domain_rule(invalid).is_err());
    }
    fallback.geosite = vec!["fixture".into()];
    let filter = Fallback::new(fallback, &Config::default()).unwrap();
    assert!(filter.only_fallback("unloaded.test").is_err());
    let mut sets = Vec::new();
    for rule in &filter.domains {
        rule.collect_rule_sets(&mut sets);
    }
    assert_eq!(sets.len(), 1);
    let mut data = sets[0].data.write();
    data.geosite_loaded = true;
    data.exact.insert("listed.test".into());
    drop(data);
    assert!(filter.only_fallback("listed.test").unwrap());
    assert!(!filter.only_fallback("unlisted.test").unwrap());
    fallback.geoip_code = "US".into();
    validate_fallback_config(fallback).unwrap(); // Import validation does not open the database.
    assert!(Fallback::new(fallback, &Config::default()).is_err());
    fallback.ipcidr = vec!["invalid".into()];
    assert!(validate_fallback_config(fallback).is_err());
}

#[test]
fn network_dns_rejects_bad_lines() {
    for (text, reason) in [
        ("[Network DNS]\nHome = 1.1.1.1\n", "needs a condition"),
        ("[Network DNS]\nCARRIER:46000 = 1.1.1.1\n", "unsupported subnet condition"),
        ("[Network DNS]\nROUTER:home = 1.1.1.1\n", "ROUTER requires an IP address"),
        ("[Network DNS]\nTYPE:WIRED = , \n", "lists no DNS server"),
        ("[Network DNS]\nTYPE:WIRED\n", "expected `key = value`"),
    ] {
        let err = format!("{:#}", Config::parse(text).unwrap_err());
        assert!(err.contains(reason), "{text:?}: {err}");
    }
    let cfg = Config::parse("[Network DNS]\nTYPE:WIRED = not a server!\n").unwrap();
    assert!(Resolver::new(&cfg).is_err());
}

/// `[Host] a = b`, which profiles and modules for Surge use, was refused.
#[tokio::test]
async fn a_host_can_stand_for_another_name() {
    let cfg = Config::parse(
        "[Host]\napi.alias.test = Real.alias.test, server:9.9.9.9\n*.loop.alias.test = www.loop.alias.test\nbroken.alias.test = refused.alias.test\n[Rule]\nFINAL,DIRECT\n",
    )
    .unwrap();
    let mut resolver = Resolver::new(&cfg).unwrap();
    let answering = |own: &'static str| {
        test_upstream(move |wire| {
            let question = parse_question(wire).unwrap();
            let mut reply = build_response(wire, &question, &[v(if question.name == "real.alias.test" { "192.0.2.7" } else { own })], 60);
            if question.name.starts_with("refused.") {
                reply[3] |= 5;
            }
            Ok(reply)
        })
    };
    assert_eq!(resolver.per_domain.keys().collect::<Vec<_>>(), ["9.9.9.9:53"]);
    resolver.per_domain.insert("9.9.9.9:53".into(), answering("192.0.2.1"));
    resolver.plain = vec![answering("192.0.2.2")];
    let ask = |name: &'static str, kind: u16| {
        let resolver = &resolver;
        async move { resolver.query(&query(name, kind)).await }
    };
    let reply = ask("api.alias.test", TYPE_A).await.unwrap();
    assert_eq!(answer_ips(&reply), [v("192.0.2.7")]);
    assert!(same_question(&query("api.alias.test", TYPE_A), &reply), "answered under the name that was asked");
    assert_eq!(answer_ips(&ask("a.loop.alias.test", TYPE_A).await.unwrap()), [v("192.0.2.2")], "the target matches the pattern itself");
    assert!(answer_ips(&ask("api.alias.test", 65).await.unwrap()).is_empty(), "no HTTPS record with the other name's hints");
    assert!(ask("broken.alias.test", TYPE_A).await.is_err());
}

/// Written this way the line was kept as a host name no lookup has.
#[test]
fn a_rule_set_can_name_its_dns_servers_in_host() {
    let cfg = Config::parse(
        "[Host]\nDOMAIN-SET:https://x.test/a?k=1 = server:https://1.1.1.1/dns-query, 8.8.8.8\nrule-set:lists/b.list = server:9.9.9.9\nc.test = server:1.1.1.1\n[Rule]\nFINAL,DIRECT\n",
    )
    .unwrap();
    let rules: Vec<_> = cfg.dns_rules.iter().map(|rule| (rule.matcher.as_str(), rule.servers.len())).collect();
    assert_eq!(rules, [("DOMAIN-SET,https://x.test/a?k=1", 2), ("RULE-SET,lists/b.list", 1)]);
    assert_eq!(cfg.hosts.len(), 1);
    let resolver = Resolver::new(&cfg).unwrap();
    let list = &resolver.rule_sets()[1];
    *list.data.write() = crate::ruleset::SetData::parse("DOMAIN-SUFFIX,b.test\nIP-CIDR,10.0.0.0/8\n", crate::ruleset::SetKind::Rules).0;
    list.data.write().loaded = true;
    assert_eq!(domain_rule_matches(&resolver.rules[1].matcher, "x.b.test"), Some(true));
    assert_eq!(domain_rule_matches(&resolver.rules[1].matcher, "x.c.test"), Some(false));
}

/// Enhanced mode read `dns-server` by itself and refused to start with what the resolver takes.
#[test]
fn enhanced_mode_takes_every_dns_server_the_profile_may_name() {
    let servers = |line: &str| plain_servers(&Config::parse(&format!("[General]\ndns-server = {line}\n")).unwrap().general.dns_server).unwrap();
    let at = |text: &str| text.parse::<SocketAddr>().unwrap();
    assert!(servers("system").is_empty());
    assert_eq!(servers("192.0.2.53:5353, 1.1.1.1"), [at("192.0.2.53:5353"), at("1.1.1.1:53")]);
    assert_eq!(servers("https://1.1.1.1/dns-query, 8.8.8.8"), [at("8.8.8.8:53")]);
}

/// A `[Ruleset]` section, and what it names, chooses DNS servers by its domains.
#[test]
fn a_section_of_rules_can_name_its_dns_servers() {
    let cfg = Config::parse(
        "[Host]\nRULE-SET:Work = server:9.9.9.9\n[Ruleset Work]\nDOMAIN-SUFFIX,work.test\nRULE-SET,More\nDEST-PORT,22\n[Ruleset More]\nDOMAIN,more.test\n[Rule]\nFINAL,DIRECT\n",
    )
    .unwrap();
    let resolver = Resolver::new(&cfg).unwrap();
    for (name, chosen) in [("a.work.test", true), ("more.test", true), ("other.test", false)] {
        assert_eq!(domain_rule_matches(&resolver.rules[0].matcher, name), Some(chosen), "{name}");
    }
}
