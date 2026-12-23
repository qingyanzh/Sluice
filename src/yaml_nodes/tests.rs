#[test]
fn h2_options_are_typed_and_unknown_keys_are_reported() {
    for bad in ["garbage", "[]", "{path: 123}", "{host: 123}", "{host: [ok, 42]}"] {
        let value = super::load(&format!(
            "name: H2\ntype: vmess\nserver: h.example\nport: 443\nuuid: 00000000-0000-0000-0000-000000000001\nnetwork: h2\nh2-opts: {bad}\n"
        ))
        .unwrap();
        assert!(super::proxy(&value).is_err(), "{bad}");
    }
    let value = super::load("name: H2\ntype: vmess\nserver: h.example\nport: 443\nuuid: 00000000-0000-0000-0000-000000000001\nnetwork: h2\nh2-opts: {path: /rpc, host: [a.example, b.example], unknown: value}\n").unwrap();
    let (_, definition, ignored) = super::import(&value).unwrap();
    assert!(ignored.contains(&"h2-opts.unknown".to_string()));
    let line = definition.to_line("H2");
    assert!(line.contains("h2-path=/rpc"), "{line}");
    assert!(line.contains("a.example|b.example"), "{line}");
    let (_, roundtrip) = crate::config::parse_proxy(&line).unwrap();
    assert_eq!(format!("{roundtrip:?}"), format!("{definition:?}"));
}
use super::*;

fn assert_parses_and_roundtrips(yaml: &str, expected: ProxyDef) {
    let (nodes, skipped) = parse(yaml).unwrap();
    assert!(skipped.is_empty(), "{yaml}: {skipped:?}");
    assert_eq!(nodes.len(), 1, "{yaml}");
    let (name, actual) = &nodes[0];
    assert_eq!(name, "Test");
    // ProxyDef/Layer lack PartialEq; Debug includes all their fields.
    assert_eq!(format!("{actual:?}"), format!("{expected:?}"), "{yaml}");
    let line = actual.to_line(name);
    let (back_name, back) = crate::config::parse_proxy(&line).unwrap();
    assert_eq!(&back_name, name);
    assert_eq!(format!("{back:?}"), format!("{expected:?}"), "{line}");
}

#[test]
fn clash_legacy_websocket_fields_match_modern_options() {
    let base = "name: Test, type: vmess, server: proxy.test, port: 443, uuid: 11111111-1111-1111-1111-111111111111, network: ws";
    for options in [
        "ws-path: /socket, ws-headers: {Host: cover.test}",
        "ws-path: /socket, ws-headers: {Host: cover.test}, ws-opts: {path: /socket, headers: {Host: cover.test}}",
    ] {
        let yaml = format!("proxies: [{{{base}, {options}}}]");
        let (nodes, skipped) = parse(&yaml).unwrap();
        assert!(skipped.is_empty(), "{skipped:?}");
        assert!(matches!(&nodes[0].1, ProxyDef::Vmess { layer: Some(Layer::Ws(ws)), .. }
            if ws.path == "/socket" && ws.host.as_deref() == Some("cover.test")));
    }
    let conflicting = format!("proxies: [{{{base}, ws-path: /old, ws-opts: {{path: /new}}}}]");
    let (nodes, skipped) = parse(&conflicting).unwrap();
    assert!(nodes.is_empty());
    assert!(skipped[0].contains("conflicting WebSocket paths"));
}

#[test]
fn smux_rides_on_ss_vmess_vless_and_trojan_and_survives_the_node_line() {
    let uuid = "11111111-1111-1111-1111-111111111111";
    for node in [
        "type: ss, cipher: aes-128-gcm, password: x".to_string(),
        format!("type: vmess, uuid: {uuid}, alterId: 0, cipher: auto"),
        format!("type: vless, uuid: {uuid}"),
        "type: trojan, password: x".to_string(),
    ] {
        let yaml = format!("proxies: [{{name: M, server: proxy.test, port: 443, {node}, smux: {{enabled: true, protocol: smux, padding: true, max-connections: 4, min-streams: 4, statistic: false}}}}]");
        let (nodes, skipped) = parse(&yaml).unwrap();
        // Connection counts and statistics only tune sharing: read, left out, reported.
        assert_eq!(
            skipped.iter().map(|n| (n.kept, n.key.as_str())).collect::<Vec<_>>(),
            [(true, "node-ignored:smux.max-connections"), (true, "node-ignored:smux.min-streams")],
            "{node}"
        );
        let mux = nodes[0].1.mux_options().cloned().unwrap();
        assert_eq!((mux.protocol, mux.padding, mux.only_tcp), (crate::proxy::singmux::Protocol::Smux, true, false));
        let line = nodes[0].1.to_line("M");
        assert!(line.contains("smux=true, smux-protocol=smux, smux-padding=true"), "{line}");
        let (_, back) = crate::config::parse_proxy(&line).unwrap();
        assert_eq!(back.mux_options(), Some(&mux), "{line}");
        assert!(crate::router::build_outbound("M", &back).is_ok());
    }
    let (nodes, _) = parse("proxies: [{name: M, type: trojan, server: h, port: 443, password: x, smux: {enabled: true, only-tcp: true}}]").unwrap();
    let mux = nodes[0].1.mux_options().unwrap();
    assert_eq!((mux.protocol, mux.only_tcp), (crate::proxy::singmux::Protocol::H2Mux, true), "h2mux is the default");
    let (nodes, _) = parse("proxies: [{name: M, type: trojan, server: h, port: 443, password: x, smux: {enabled: false, protocol: smux}}]").unwrap();
    assert!(nodes[0].1.mux_options().is_none());
    // Where mux cannot ride, the node is not supported yet: mihomo would multiplex it.
    for refused in [format!("type: vless, uuid: {uuid}, flow: xtls-rprx-vision, tls: true"), "type: hysteria2, password: x".to_string()] {
        let (nodes, skipped) = parse(&format!("proxies: [{{name: M, server: h, port: 443, {refused}, smux: {{enabled: true}}}}]")).unwrap();
        assert!(nodes.is_empty() && skipped.len() == 1 && skipped[0].key == "node-option:smux", "{refused}: {skipped:?}");
    }
    assert!(crate::config::parse_proxy("M = hysteria2, h, 443, password=x, smux=true").is_err());
}

#[test]
fn vmess_http_camouflage_keeps_its_path_host_and_headers_through_the_node_line() {
    let yaml = "proxies: [{name: H, type: vmess, server: proxy.test, port: 80, uuid: 11111111-1111-1111-1111-111111111111, alterId: 0, cipher: auto, network: http, http-opts: {method: GET, path: [/video, /x], headers: {Host: [cdn.test, b.test], Referer: [https://cdn.test/]}}}]";
    let (nodes, skipped) = parse(yaml).unwrap();
    assert!(skipped.is_empty(), "{skipped:?}");
    let line = nodes[0].1.to_line("H");
    assert!(
        line.contains("http-header=true") && line.contains("ws-path=/video") && line.contains("ws-headers=Host:cdn.test|Referer:https://cdn.test/"),
        "{line}"
    );
    let (_, back) = crate::config::parse_proxy(&line).unwrap();
    assert!(matches!(back.underlying(), ProxyDef::Vmess { layer: Some(Layer::HttpHeader(o)), .. }
        if o.path == "/video" && o.host.as_deref() == Some("cdn.test") && o.headers == vec![("Referer".to_string(), "https://cdn.test/".to_string())]));
    let post = yaml.replace("method: GET", "method: POST");
    let (nodes, skipped) = parse(&post).unwrap();
    assert!(nodes.is_empty() && skipped[0].contains("only GET"), "{skipped:?}");
}

#[test]
fn stream_tls_options_and_udp_policy_survive_every_supported_layer() {
    let uuid = "11111111-1111-1111-1111-111111111111";
    let transports = [
        ("network: tcp", "None"),
        ("network: ws, ws-opts: {path: /socket, headers: {Host: cover.test}}", "Ws("),
        ("network: ws, ws-opts: {path: /upgrade, v2ray-http-upgrade: true}", "HttpUpgrade("),
        ("network: grpc, grpc-opts: {grpc-service-name: tunnel}", "Grpc {"),
        ("network: xhttp, xhttp-opts: {path: /upload, mode: stream-one}", "Xhttp("),
    ];
    for (kind, credentials) in [
        ("trojan", "password: fixture".to_owned()),
        ("vmess", format!("uuid: {uuid}, alterId: 0, cipher: auto")),
        ("vless", format!("uuid: {uuid}, packet-encoding: xudp")),
    ] {
        for (transport, layer_name) in transports {
            for udp in [false, true] {
                let yaml = format!("proxies: [{{name: Test, type: {kind}, server: proxy.test, port: 443, {credentials}, tls: true, servername: tls.test, skip-cert-verify: true, alpn: [h2, http/1.1], client-fingerprint: chrome, udp: {udp}, {transport}}}]");
                let (nodes, skipped) = parse(&yaml).unwrap();
                assert!(skipped.is_empty(), "{kind} {transport}: {skipped:?}");
                assert_eq!(nodes.len(), 1);
                let proxy = &nodes[0].1;
                assert_eq!(proxy.udp_enabled(), udp, "{kind} {transport}");
                assert_eq!(
                    proxy.tls_options(),
                    crate::transport::TlsOptions {
                        alpn: Some(vec!["h2".into(), "http/1.1".into()]),
                        client_fingerprint: Some("chrome".into()),
                        ..Default::default()
                    }
                );
                let layer = match proxy.underlying() {
                    ProxyDef::Trojan { layer, .. } | ProxyDef::Vmess { layer, .. } | ProxyDef::Vless { layer, .. } => layer,
                    other => panic!("unexpected underlying protocol: {other:?}"),
                };
                assert!(format!("{layer:?}").contains(layer_name), "{kind} {transport}: {layer:?}");
                let line = proxy.to_line("Test");
                let (_, restored) = crate::config::parse_proxy(&line).unwrap();
                assert_eq!(restored.tls_options(), proxy.tls_options(), "{line}");
                assert_eq!(restored.udp_enabled(), udp, "{line}");
                assert_eq!(format!("{:?}", restored.underlying()), format!("{:?}", proxy.underlying()), "{line}");
                let cfg = crate::config::Config::parse(&format!("[Proxy]\n{line}\n[Rule]\nFINAL,Test\n")).unwrap();
                crate::router::Router::new(&cfg).unwrap();
            }
        }
    }
}

#[test]
fn standard_tls_proxies_preserve_alpn_fingerprint_and_credentials() {
    for kind in ["socks5", "http", "https", "http2"] {
        let yaml = format!("proxies: [{{name: Test, type: {kind}, server: proxy.test, port: 443, tls: true, username: user, password: 'p,a=1', servername: tls.test, skip-cert-verify: true, udp: false, alpn: [h2, http/1.1], client-fingerprint: chrome}}]");
        let (nodes, skipped) = parse(&yaml).unwrap();
        assert!(skipped.is_empty(), "{kind}: {skipped:?}");
        let proxy = &nodes[0].1;
        assert!(!proxy.udp_enabled());
        assert_eq!(proxy.tls_options().client_fingerprint.as_deref(), Some("chrome"));
        assert_eq!(proxy.tls_options().alpn, Some(vec!["h2".into(), "http/1.1".into()]));
        match proxy.underlying() {
            ProxyDef::Socks5 { username, password, tls, sni, .. }
            | ProxyDef::HttpConnect { username, password, tls, sni, .. }
            | ProxyDef::H2Connect { username, password, tls, sni, .. } => {
                assert!(*tls);
                assert_eq!(username.as_deref(), Some("user"));
                assert_eq!(password.as_deref(), Some("p,a=1"));
                assert_eq!(sni.as_deref(), Some("tls.test"));
            }
            other => panic!("unexpected underlying protocol: {other:?}"),
        }
        let line = proxy.to_line("Test");
        let (_, restored) = crate::config::parse_proxy(&line).unwrap();
        assert_eq!(restored.to_line("Test"), line);
        let cfg = crate::config::Config::parse(&format!("[Proxy]\n{line}\n[Rule]\nFINAL,Test\n")).unwrap();
        crate::router::Router::new(&cfg).unwrap();
    }
}

#[test]
fn reality_chrome_tls_wrapper_preserves_vision_and_udp_policy() {
    let yaml = "proxies: [{name: Test, type: vless, server: proxy.test, port: 443, uuid: 11111111-1111-1111-1111-111111111111, tls: true, servername: www.example.com, flow: xtls-rprx-vision, client-fingerprint: chrome, alpn: [h2, http/1.1], udp: false, reality-opts: {public-key: 9I6Pn-IkB7bhN8WjQWdKJhwFS7VS9qGcApt5SmR43G4, short-id: abcd}}]";
    let (nodes, skipped) = parse(yaml).unwrap();
    assert!(skipped.is_empty(), "{skipped:?}");
    let proxy = &nodes[0].1;
    assert!(!proxy.udp_enabled());
    assert_eq!(proxy.tls_options().client_fingerprint.as_deref(), Some("chrome"));
    assert!(matches!(proxy.underlying(), ProxyDef::Vless { reality: Some(reality), flow: Some(flow), .. }
        if reality.short_id == "abcd" && flow == "xtls-rprx-vision"));
    let line = proxy.to_line("Test");
    let (_, restored) = crate::config::parse_proxy(&line).unwrap();
    assert_eq!(restored.to_line("Test"), line);
    let cfg = crate::config::Config::parse(&format!("[Proxy]\n{line}\n[Rule]\nFINAL,Test\n")).unwrap();
    crate::router::Router::new(&cfg).unwrap();
}

#[test]
fn mixed_mainstream_nodes_report_every_invalid_entry_and_keep_valid_order() {
    let yaml = r#"proxies:
  - {name: SS, type: ss, server: proxy.test, port: 443, cipher: aes-256-gcm, password: private-fixture}
  - {name: MissingUUID, type: vmess, server: proxy.test, port: 443}
  - {name: Trojan, type: trojan, server: proxy.test, port: 443, password: private-fixture}
  - {name: BadTransport, type: vless, server: proxy.test, port: 443, uuid: 11111111-1111-1111-1111-111111111111, network: kcp}
  - {name: Hysteria2, type: hysteria2, server: proxy.test, port: 443, password: private-fixture}
  - {name: InvalidObfs, type: hysteria2, server: proxy.test, port: 443, password: private-fixture, obfs: salamander}
  - {name: AnyTLS, type: anytls, server: proxy.test, port: 443, password: private-fixture}
  - {name: UnknownActiveOption, type: socks5, server: proxy.test, port: 1080, ip-version: ipv6}
"#;
    let (nodes, skipped) = parse(yaml).unwrap();
    assert_eq!(nodes.iter().map(|(name, _)| name.as_str()).collect::<Vec<_>>(), ["SS", "Trojan", "Hysteria2", "AnyTLS"]);
    assert_eq!(skipped.len(), 4, "{skipped:?}");
    for reason in ["missing uuid", "transport", "missing obfs-password", "ip-version"] {
        assert!(skipped.iter().any(|error| error.contains(reason)), "{reason}: {skipped:?}");
    }
    assert!(!skipped.iter().any(|n| n.contains("private-fixture")));
}

#[tokio::test]
async fn udp_disabled_survives_roundtrip_and_cannot_bypass_a_relay() {
    for options in [
        "type: vless, uuid: 00000000-0000-0000-0000-000000000001",
        "type: vless, uuid: 00000000-0000-0000-0000-000000000001, tls: true, alpn: [h2, http/1.1], client-fingerprint: chrome",
        "type: trojan, password: fixture, alpn: [h2, http/1.1], client-fingerprint: chrome",
        "type: socks5, tls: true, alpn: [h2, http/1.1], client-fingerprint: chrome",
        "type: anytls, password: fixture, alpn: [h2, http/1.1], client-fingerprint: chrome",
    ] {
        let (nodes, skipped) = parse(&format!("proxies: [{{name: Test, server: proxy.example, port: 443, udp: false, {options}}}]")).unwrap();
        assert!(skipped.is_empty(), "{options}: {skipped:?}");
        let line = nodes[0].1.to_line("Test");
        let (_, def) = crate::config::parse_proxy(&line).unwrap();
        assert!(!def.udp_enabled());
        let cfg = crate::config::Config::parse(&format!(
            "[Proxy]\n{line}\nOther = direct\n[Proxy Group]\nChain = relay, Test, Other\nLast = relay, Other, Test\n[Rule]\nFINAL,Test\n"
        ))
        .unwrap();
        let router = crate::router::Router::new(&cfg).unwrap();
        let target = crate::util::Target::new("127.0.0.1", 53);
        for outbound in ["Test", "Chain", "Last"] {
            assert!(router.open_udp(outbound, &target).await.err().unwrap().to_string().contains("UDP disabled"), "{options}: {outbound}");
        }
    }
}

#[test]
fn imports_standard_proxy_credentials_and_tls_without_dropping_nodes() {
    let yaml = "proxies:\n- {name: Socks, type: socks5, server: proxy.example, port: 1080, username: user, password: pass}\n- {name: Http, type: http, server: proxy.example, port: 8080}\n- {name: Https, type: http, server: proxy.example, port: 443, tls: true, sni: proxy.example}\n";
    let (nodes, warnings) = parse(yaml).unwrap();
    assert_eq!(nodes.len(), 3);
    assert!(warnings.is_empty());
    assert!(matches!(&nodes[0].1, ProxyDef::Socks5 { username: Some(user), .. } if user == "user"));
    assert!(matches!(&nodes[2].1, ProxyDef::HttpConnect { tls: true, sni: Some(name), .. } if name == "proxy.example"));
    for (name, proxy) in nodes {
        let (_, again) = crate::config::parse_proxy(&proxy.to_line(&name)).unwrap();
        assert_eq!(again.to_line(&name), proxy.to_line(&name));
    }
}

#[test]
fn anytls_yaml_roundtrip() {
    for port in ["443", "'443'"] {
        assert_parses_and_roundtrips(&format!("proxies:\n- {{name: Test, type: anytls, server: h, port: {port}, password: secret, sni: tls.example, skip-cert-verify: true, udp: false, tfo: true, alpn: [h2, http/1.1], client-fingerprint: chrome}}"), ProxyDef::AnyTls {
            server: "h".into(), port: 443, password: "secret".into(), sni: Some("tls.example".into()),
            skip_cert_verify: true, tfo: true, udp: false, alpn: vec!["h2".into(), "http/1.1".into()],
            client_fingerprint: Some("chrome".into()),
            padding_scheme: None,
        });
    }
    assert_parses_and_roundtrips(
        "proxies:\n- {name: Test, type: anytls, server: h, port: 443, password: secret}",
        ProxyDef::AnyTls {
            server: "h".into(),
            port: 443,
            password: "secret".into(),
            sni: None,
            skip_cert_verify: false,
            tfo: false,
            udp: true,
            alpn: vec![],
            client_fingerprint: None,
            padding_scheme: None,
        },
    );
}

#[test]
fn provider_anytls_padding_is_validated_and_survives_export() {
    let yaml = r#"proxies:
  - {name: Test, type: anytls, server: test.example, port: 443, password: secret, padding-scheme: 'stop=3\n0=18-18\n1=100-200\n2=300-400,c,500-600'}
"#;
    let (nodes, skipped) = parse(yaml).unwrap();
    assert!(skipped.is_empty(), "{skipped:?}");
    let (_, back) = crate::config::parse_proxy(&nodes[0].1.to_line("Test")).unwrap();
    assert!(matches!(back, ProxyDef::AnyTls { padding_scheme: Some(scheme), .. } if scheme.contains("2=300-400,c,500-600") && scheme.lines().count() == 4));
    let (nodes, skipped) = parse(&yaml.replace("0=18-18", "0=0-0")).unwrap();
    assert!(nodes.is_empty());
    assert_eq!(skipped.len(), 1);
}

/// One rule for every node, with mihomo (`resources/mihomo-node-options.json`) as the
/// reference: a key mihomo does not read for the type is left off and reported; a tuning
/// option is left out and reported; an option mihomo reads that Sluice cannot honour, or an
/// invalid value, leaves the node out under that option's name. Reports carry no values.
#[test]
fn keys_are_ignored_reported_or_refused_by_what_mihomo_reads() {
    let uuid = "11111111-1111-1111-1111-111111111111";
    for (extra, reported) in [
        ("alterId: 0, cipher: auto", &["alterId", "cipher"][..]),
        ("multiplex: true", &["multiplex"]),
        ("password: x, plugin: obfs", &["password", "plugin"]),
        ("tfo: true", &["tfo"]),
        ("mptcp: true", &["mptcp"]),
        ("ip-version: ipv4-prefer", &["ip-version"]),
        ("network: ws, ws-opts: {path: /a, max-early-data: 2048, future-key: 1}", &["ws-opts.max-early-data", "ws-opts.future-key"]),
        ("encryption: none", &[]),
        ("tfo: false", &[]),
        ("smux: {enabled: false, protocol: yamux}", &[]),
        ("tls: true, network: xhttp, xhttp-opts: {path: /x, max-receive-buffer-per-stream: 4194304}", &["xhttp-opts.max-receive-buffer-per-stream"]),
    ] {
        let (nodes, skipped) = parse(&format!("proxies:\n- {{name: Test, type: vless, server: h, port: 443, uuid: {uuid}, {extra}}}")).unwrap();
        assert_eq!(nodes.len(), 1, "{extra}: {skipped:?}");
        let mut keys: Vec<&str> = skipped
            .iter()
            .map(|n| {
                assert!(n.kept, "{extra}");
                n.key.strip_prefix("node-ignored:").unwrap()
            })
            .collect();
        keys.sort();
        let mut expected = reported.to_vec();
        expected.sort();
        assert_eq!(keys, expected, "{extra}");
    }
    for (extra, key) in [
        ("encryption: custom", "encryption"),
        ("packet-addr: true", "packet-addr"),
        ("ip-version: ipv6", "ip-version"),
        ("ech-opts: {enable: true}", "ech-opts"),
        ("smux: {enabled: true, protocol: yamux}", "smux.protocol"),
        ("smux: {enabled: true, brutal-opts: {enabled: true}}", "smux.brutal-opts"),
        ("network: grpc, grpc-opts: {grpc-service-name: s, ping-interval: 5}", "grpc-opts.ping-interval"),
        ("network: kcp", "network"),
        ("tls: null", "tls"),
        ("skip_cert_verify: maybe", "skip-cert-verify"),
    ] {
        let (nodes, skipped) = parse(&format!("proxies:\n- {{name: Test, type: vless, server: h, port: 443, uuid: {uuid}, {extra}}}")).unwrap();
        assert!(nodes.is_empty(), "{extra}");
        assert_eq!((skipped.len(), skipped[0].kept, skipped[0].key.clone()), (1, false, format!("node-option:{key}")), "{extra}: {skipped:?}");
    }
    for (node, key) in [
        ("type: hysteria, auth-str: a, up: 1, down: 1, protocol: faketcp", "node-option:protocol"),
        ("type: ss, cipher: aes-128-gcm, password: p, plugin: jls, client-fingerprint: chrome, plugin-opts: {host: h}", "node-option:plugin"),
        (
            "type: ss, cipher: aes-128-gcm, password: p, plugin: shadow-tls, client-fingerprint: chrome, plugin-opts: {host: h, password: x, version: 2}",
            "node-option:plugin",
        ),
        ("type: anytls, password: p, shadow-tls-opts: {password: x}", "node-option:shadow-tls-opts"),
        ("type: snell, psk: p, version: 4, userkey: k", "node-option:userkey"),
        ("type: shadowquic, password: p", "node-type:shadowquic"),
    ] {
        let (nodes, skipped) = parse(&format!("proxies:\n- {{name: Test, server: h, port: 443, {node}}}")).unwrap();
        assert!(nodes.is_empty() && skipped[0].key == key, "{node}: {skipped:?}");
    }
    let (nodes, skipped) = parse("proxies:\n- {name: S, type: snell, server: h, port: 443, psk: p, version: 4, userkey: ''}").unwrap();
    assert!(nodes.len() == 1 && skipped.is_empty(), "{skipped:?}");
    // Written with `_`, as mihomo also reads them: used exactly like the `-` spelling.
    let (nodes, skipped) = parse(
        "proxies:\n- {name: U, type: trojan, server: h, port: 443, password: p, skip_cert_verify: true, network: ws, ws_opts: {path: /a, max_early_data: 0}}",
    )
    .unwrap();
    assert!(skipped.is_empty(), "{skipped:?}");
    let line = nodes[0].1.to_line("U");
    assert!(line.contains("skip-cert-verify=true") && line.contains("ws-path=/a"), "{line}");
    assert!(mihomo_reads("vless", None, "skip_cert_verify") && !mihomo_reads("vless", None, "alterId"));
    assert!(mihomo_reads("trojan", Some("ws-opts"), "v2ray-http-upgrade-fast-open") && !mihomo_reads("juicity", None, "uuid"));
}

#[test]
fn websocket_authentication_headers_survive_native_export() {
    let yaml = "proxies:\n- {name: Test, type: trojan, server: h, port: 443, password: p, network: ws, ws-opts: {path: /ws, headers: {Host: cdn.example, Authorization: 'Bearer p,a=1'}}}";
    let (nodes, skipped) = parse(yaml).unwrap();
    assert!(skipped.is_empty(), "{skipped:?}");
    let (_, back) = crate::config::parse_proxy(&nodes[0].1.to_line("Test")).unwrap();
    assert!(matches!(back, ProxyDef::Trojan { layer: Some(Layer::Ws(w)), .. } if w.headers == [("Authorization".into(), "Bearer p,a=1".into())]));
}

#[test]
fn every_stream_proxy_and_transport() {
    let mut transports = vec![
        (String::new(), None),
        ("network: tcp".into(), None),
        ("network: ws".into(), Some(Layer::Ws(WsOpts { path: "/".into(), host: None, headers: vec![] }))),
        (
            "network: ws, ws-opts: {path: /socket, headers: {host: cdn.example}}".into(),
            Some(Layer::Ws(WsOpts { path: "/socket".into(), host: Some("cdn.example".into()), headers: vec![] })),
        ),
        (
            "network: ws, ws-opts: {path: /socket, headers: {HOST: cover.example}}".into(),
            Some(Layer::Ws(WsOpts { path: "/socket".into(), host: Some("cover.example".into()), headers: vec![] })),
        ),
        ("network: grpc".into(), Some(Layer::Grpc { service: String::new() })),
        ("network: grpc, grpc-opts: {grpc-service-name: tunnel}".into(), Some(Layer::Grpc { service: "tunnel".into() })),
        ("network: xhttp".into(), Some(Layer::Xhttp(XhttpOpts::default()))),
    ];
    for mode in [XhttpMode::Auto, XhttpMode::PacketUp, XhttpMode::StreamUp, XhttpMode::StreamOne] {
        transports.push((
            format!("network: xhttp, xhttp-opts: {{path: /upload, host: cdn.example, mode: {}, x-padding-bytes: 12-24}}", mode.as_str()),
            Some(Layer::Xhttp(XhttpOpts { path: "/upload".into(), host: Some("cdn.example".into()), mode, padding: (12, 24) })),
        ));
    }
    for (transport, layer) in transports {
        for tls in [false, true] {
            let common = format!("name: Test, server: proxy.example, port: '443', tls: {tls}, servername: tls.example, skip-cert-verify: '1'");
            for (kind, credentials, expected) in [
                (
                    "vmess",
                    "uuid: test-uuid, alterId: '0', cipher: chacha20-poly1305",
                    ProxyDef::Vmess {
                        server: "proxy.example".into(),
                        port: 443,
                        uuid: "test-uuid".into(),
                        method: "chacha20-poly1305".into(),
                        tls,
                        sni: Some("tls.example".into()),
                        skip_cert_verify: true,
                        layer: layer.clone(),
                        alter_id: 0,
                    },
                ),
                (
                    "vless",
                    "uuid: test-uuid",
                    ProxyDef::Vless {
                        server: "proxy.example".into(),
                        port: 443,
                        uuid: "test-uuid".into(),
                        tls,
                        sni: Some("tls.example".into()),
                        skip_cert_verify: true,
                        layer: layer.clone(),
                        reality: None,
                        flow: None,
                    },
                ),
                (
                    "trojan",
                    "password: secret",
                    ProxyDef::Trojan {
                        server: "proxy.example".into(),
                        port: 443,
                        password: "secret".into(),
                        sni: Some("tls.example".into()),
                        skip_cert_verify: true,
                        layer: layer.clone(),
                    },
                ),
            ] {
                let suffix = if transport.is_empty() { String::new() } else { format!(", {transport}") };
                let common = if kind == "trojan" { common.replace("tls: false", "tls: true") } else { common.clone() };
                assert_parses_and_roundtrips(&format!("proxies:\n  - {{{common}, type: {kind}, {credentials}{suffix}}}"), expected);
            }
        }
    }
}

#[test]
fn shadowsocks_and_hysteria2_roundtrip() {
    assert_parses_and_roundtrips(
        "proxies:\n  - {name: Test, type: ss, server: '2001:db8::1', port: 8388, cipher: aes-256-gcm, password: 'p@ss:word=1'}",
        ProxyDef::Shadowsocks { server: "2001:db8::1".into(), port: 8388, method: "aes-256-gcm".into(), password: "p@ss:word=1".into(), plugin: None },
    );
    for (opts, obfs, ports, hop_interval) in [
        ("", None, None, None),
        (", obfs: none", None, None, None),
        (", obfs: salamander, obfs-password: mask, ports: '443,5000-5002', hop-interval: '15'", Some("mask".into()), Some("443,5000-5002".into()), Some(15)),
    ] {
        assert_parses_and_roundtrips(
            &format!("proxies:\n  - {{name: Test, type: hysteria2, server: h.example, port: 8443, password: secret, sni: tls.example, skip-cert-verify: true{opts}}}"),
            ProxyDef::Hysteria2 {
                server: "h.example".into(), port: 8443, password: "secret".into(), sni: Some("tls.example".into()),
                skip_cert_verify: true, obfs, ports, hop_interval, up_mbps: None, down_mbps: None,
            },
        );
    }
}

#[test]
fn vmess_defaults_and_cipher_aliases() {
    for (cipher, method) in [("", "auto"), (", cipher: auto", "auto"), (", cipher: none", "none"), (", cipher: zero", "zero")] {
        assert_parses_and_roundtrips(
            &format!("proxies:\n  - {{name: Test, type: vmess, server: h, port: 80, uuid: u{cipher}}}"),
            ProxyDef::Vmess {
                server: "h".into(),
                port: 80,
                uuid: "u".into(),
                method: method.into(),
                tls: false,
                sni: None,
                skip_cert_verify: false,
                layer: None,
                alter_id: 0,
            },
        );
    }
}

#[test]
fn reality_and_both_vision_flows() {
    let public_key = "9I6Pn-IkB7bhN8WjQWdKJhwFS7VS9qGcApt5SmR43G4";
    for flow in ["xtls-rprx-vision", "xtls-rprx-vision-udp443"] {
        for short_id in ["", ", short-id: abcd"] {
            assert_parses_and_roundtrips(
                &format!("proxies:\n  - {{name: Test, type: vless, server: r.example, port: 443, uuid: u, sni: www.example.com, flow: {flow}, reality-opts: {{public-key: {public_key}{short_id}}}}}"),
                ProxyDef::Vless {
                    server: "r.example".into(), port: 443, uuid: "u".into(), tls: false,
                    sni: Some("www.example.com".into()), skip_cert_verify: false, layer: None,
                    reality: Some(crate::config::RealityDef { public_key: public_key.into(), short_id: if short_id.is_empty() { "" } else { "abcd" }.into() }),
                    flow: Some(flow.into()),
                },
            );
        }
    }
}

#[test]
fn bad_nodes_are_skipped_without_losing_good_nodes() {
    for (bad, reason) in [
        ("type: ss, cipher: aes-128-gcm", "missing password"),
        ("type: vmess", "missing uuid"),
        ("type: vless", "missing uuid"),
        ("type: trojan", "missing password"),
        ("type: hysteria2", "missing password"),
        ("type: unsupported-protocol", "not supported"),
        ("type: ss, cipher: aes-128-gcm, password: p, plugin: kcptun", "ss plugin \"kcptun\" not supported"),
        ("type: vmess, alterId: 1", "missing uuid"),
        ("type: trojan, password: p, network: kcp", "transport"),
        ("type: trojan, password: p, network: xhttp, xhttp-opts: {mode: invalid}", "unknown xhttp mode"),
        ("type: trojan, password: p, network: xhttp, xhttp-opts: {x-padding-bytes: 20-10}", "bad xhttp padding range"),
        ("type: vless, uuid: u, flow: unsupported", "VLESS flow"),
        ("type: vless, uuid: u, reality-opts: {public-key: bad}", "bad REALITY public key"),
        ("type: hysteria2, password: p, obfs: salamander", "missing obfs-password"),
        ("type: hysteria2, password: p, obfs: unknown", "hysteria2 obfs"),
        ("type: hysteria2, password: p, ports: 5-3", "bad port range"),
        ("type: hysteria2, password: p, hop-interval: bad", "bad hop-interval"),
    ] {
        let yaml = format!(
            "proxies:\n  - {{name: Bad, server: h, port: 443, {bad}}}\n  - {{name: Good, type: ss, server: h, port: 443, cipher: aes-128-gcm, password: p}}"
        );
        let (nodes, skipped) = parse(&yaml).unwrap();
        assert_eq!(nodes.len(), 1, "{bad}: {nodes:?}");
        assert_eq!(nodes[0].0, "Good");
        assert_eq!(skipped.len(), 1, "{bad}: {skipped:?}");
        assert!(skipped[0].contains(reason), "{bad}: {skipped:?}");
    }
}

#[test]
fn invalid_documents_and_required_fields() {
    for yaml in ["proxies: [", "proxies: {}", "rules: []"] {
        assert!(parse(yaml).is_err(), "{yaml}");
    }
    let (nodes, skipped) = parse("proxies: []").unwrap();
    assert!(nodes.is_empty() && skipped.is_empty());
    for (fields, reason) in [
        ("type: trojan, server: h, port: 443, password: p", "missing name"),
        ("name: Bad, type: trojan, port: 443, password: p", "missing server"),
        ("name: Bad, type: trojan, server: h, password: p", "missing port"),
        ("name: Bad, type: trojan, server: h, port: 65536, password: p", "bad port"),
    ] {
        let (nodes, skipped) = parse(&format!("proxies:\n  - {{{fields}}}")).unwrap();
        assert!(nodes.is_empty());
        assert_eq!(skipped, [reason]);
    }
}

#[test]
fn detects_top_level_proxy_lists() {
    for yaml in ["proxies:\n", "# comment\nproxies: []\n", "proxies:   \n", "---\nproxies: [{name: Test}]\n"] {
        assert!(looks_like(yaml), "{yaml:?}");
    }
    // A profile whose nodes all come from providers has groups or providers instead.
    for yaml in ["proxy-groups: []\n", "proxy-providers:\n  air: {type: http}\n"] {
        assert!(looks_like(yaml), "{yaml:?}");
    }
    for yaml in ["", "# proxies:\n", "nested:\n  proxies:\n", "proxies-other: []\n", "proxy-groups-x: []\n"] {
        assert!(!looks_like(yaml), "{yaml:?}");
    }
}

#[test]
fn flags_accept_yaml_booleans_numbers_and_strings() {
    for (value, expected) in [("true", true), ("1", true), ("'true'", true), ("'1'", true), ("false", false), ("0", false), ("'false'", false)] {
        let yaml = format!("proxies:\n  - {{name: Test, type: vmess, server: h, port: 443, uuid: u, tls: {value}, skip-cert-verify: {value}}}");
        assert_parses_and_roundtrips(
            &yaml,
            ProxyDef::Vmess {
                server: "h".into(),
                port: 443,
                uuid: "u".into(),
                method: "auto".into(),
                tls: expected,
                sni: None,
                skip_cert_verify: expected,
                layer: None,
                alter_id: 0,
            },
        );
    }
}

#[test]
fn sni_alias_precedence_and_empty_optional_fields() {
    for (fields, sni) in [
        ("", None),
        (", sni: fallback.example", Some("fallback.example")),
        (", servername: preferred.example, sni: fallback.example", Some("preferred.example")),
        (", servername: '', sni: fallback.example", Some("fallback.example")),
        (", servername: '', sni: null, flow: ''", None),
    ] {
        assert_parses_and_roundtrips(
            &format!("proxies:\n  - {{name: Test, type: vless, server: h, port: 443, uuid: u{fields}}}"),
            ProxyDef::Vless {
                server: "h".into(),
                port: 443,
                uuid: "u".into(),
                tls: false,
                sni: sni.map(String::from),
                skip_cert_verify: false,
                layer: None,
                reality: None,
                flow: None,
            },
        );
    }
}

#[test]
fn websocket_host_header_precedence_and_xhttp_scalar_padding() {
    for (opts, host) in [
        ("path: '', headers: {Host: preferred.example, host: fallback.example}", Some("preferred.example")),
        ("headers: {Host: '', host: fallback.example}", Some("fallback.example")),
        ("headers: {}", None),
    ] {
        assert_parses_and_roundtrips(
            &format!("proxies:\n  - {{name: Test, type: trojan, server: h, port: 443, password: p, network: ws, ws-opts: {{{opts}}}}}"),
            ProxyDef::Trojan {
                server: "h".into(),
                port: 443,
                password: "p".into(),
                sni: None,
                skip_cert_verify: false,
                layer: Some(Layer::Ws(WsOpts { path: "/".into(), host: host.map(String::from), headers: vec![] })),
            },
        );
    }
    for padding in ["16", "'16'", "'16-16'"] {
        assert_parses_and_roundtrips(
            &format!(
                "proxies:\n  - {{name: Test, type: trojan, server: h, port: 443, password: p, network: xhttp, xhttp-opts: {{x-padding-bytes: {padding}}}}}"
            ),
            ProxyDef::Trojan {
                server: "h".into(),
                port: 443,
                password: "p".into(),
                sni: None,
                skip_cert_verify: false,
                layer: Some(Layer::Xhttp(XhttpOpts { padding: (16, 16), ..Default::default() })),
            },
        );
    }
}

#[test]
fn malformed_nodes_and_required_scalar_fields_are_skipped_in_order() {
    let yaml = r#"proxies:
  - null
  - []
  - {name: '', server: h, port: 443, type: trojan, password: p}
  - {name: NoType, server: h, port: 443, password: p}
  - {name: NoCipher, server: h, port: 443, type: ss, password: p}
  - {name: BadPassword, server: h, port: 443, type: trojan, password: []}
  - {name: BadPort, server: h, port: -1, type: trojan, password: p}
  - {name: First, server: h, port: 443, type: trojan, password: p}
  - {name: Second, server: h, port: 65535, type: trojan, password: p}
"#;
    let (nodes, skipped) = parse(yaml).unwrap();
    assert_eq!(nodes.iter().map(|(n, _)| n.as_str()).collect::<Vec<_>>(), ["First", "Second"]);
    assert_eq!(skipped, ["missing name", "missing name", "missing name", "missing type", "missing cipher", "missing password", "bad port"]);
}

#[test]
fn reality_rejects_invalid_short_ids_and_missing_sni() {
    let key = "9I6Pn-IkB7bhN8WjQWdKJhwFS7VS9qGcApt5SmR43G4";
    for (fields, reason) in [
        ("reality-opts: {}".into(), "missing public-key"),
        ("sni: www.example.com, reality-opts: {public-key: YQ}".into(), "must be 32 bytes"),
        (format!("reality-opts: {{public-key: {key}}}"), "needs sni"),
        (format!("sni: www.example.com, reality-opts: {{public-key: {key}, short-id: a}}"), "even length"),
        (format!("sni: www.example.com, reality-opts: {{public-key: {key}, short-id: zz}}"), "bad REALITY short id"),
    ] {
        let (nodes, skipped) = parse(&format!("proxies:\n  - {{name: Bad, type: vless, server: h, port: 443, uuid: u, {fields}}}")).unwrap();
        assert!(nodes.is_empty(), "{fields}");
        assert_eq!(skipped.len(), 1);
        assert!(skipped[0].contains(reason), "{fields}: {skipped:?}");
    }
}

const SAMPLE: &str = r#"
port: 7890
proxies:
  - {name: "HK 01", type: ss, server: hk.example.com, port: 8388, cipher: aes-256-gcm, password: "p@ss", udp: true}
  - name: JP WS
    type: vmess
    server: jp.example.com
    port: 443
    uuid: b831381d-6324-4d53-ad4f-8cda48b30811
    alterId: 0
    cipher: auto
    tls: true
    servername: cdn.example.com
    network: ws
    ws-opts:
      path: /ray
      headers:
        Host: cdn.example.com
  - {name: US VLESS, type: vless, server: us.example.com, port: 443, uuid: b831381d-6324-4d53-ad4f-8cda48b30811, tls: true, servername: us.example.com}
  - {name: SG Trojan, type: trojan, server: sg.example.com, port: 443, password: pw, sni: sg.example.com, skip-cert-verify: true}
  - {name: KR HY2, type: hysteria2, server: kr.example.com, port: 8443, password: pw, ports: "443,20000-20010", hop-interval: 15}
  - {name: Reality, type: vless, server: r.example.com, port: 443, uuid: b831381d-6324-4d53-ad4f-8cda48b30811, tls: true, servername: www.microsoft.com, flow: xtls-rprx-vision, reality-opts: {public-key: 9I6Pn-IkB7bhN8WjQWdKJhwFS7VS9qGcApt5SmR43G4, short-id: ab}}
  - {name: Splice, type: vless, server: s.example.com, port: 443, uuid: b831381d-6324-4d53-ad4f-8cda48b30811, tls: true, flow: xtls-rprx-splice}
  - {name: Plugin SS, type: ss, server: p.example.com, port: 443, cipher: aes-128-gcm, password: x, plugin: obfs, plugin-opts: {mode: tls, host: bing.com}}
  - {name: V2 SS, type: ss, server: p.example.com, port: 443, cipher: aes-128-gcm, password: x, plugin: v2ray-plugin, plugin-opts: {mode: websocket, tls: true, host: a.com, path: /ws, mux: false}}
  - {name: KCP SS, type: ss, server: p.example.com, port: 443, cipher: aes-128-gcm, password: x, plugin: kcptun}
proxy-groups:
  - {name: Proxy, type: select, proxies: [HK 01]}
"#;

#[test]
fn parses_supported_and_reports_the_rest() {
    assert!(looks_like(SAMPLE));
    let (nodes, skipped) = parse(SAMPLE).unwrap();
    let names: Vec<&str> = nodes.iter().map(|(n, _)| n.as_str()).collect();
    assert_eq!(names, ["HK 01", "JP WS", "US VLESS", "SG Trojan", "KR HY2", "Reality", "Plugin SS", "V2 SS"]);
    assert_eq!(skipped, ["VLESS flow \"xtls-rprx-splice\" not supported", "ss plugin \"kcptun\" not supported"]);
    use crate::proxy::obfs::SsPlugin;
    assert!(matches!(&nodes[6].1, ProxyDef::Shadowsocks { plugin: Some(SsPlugin::Obfs { tls: true, host, .. }), .. } if host == "bing.com"));
    assert!(matches!(&nodes[7].1, ProxyDef::Shadowsocks { plugin: Some(SsPlugin::V2ray { tls: true, path, mux: false, .. }), .. } if path == "/ws"));
    assert!(matches!(&nodes[5].1, ProxyDef::Vless { flow: Some(f), reality: Some(_), .. } if f == "xtls-rprx-vision"));
    assert!(matches!(&nodes[0].1, ProxyDef::Shadowsocks { password, .. } if password == "p@ss"));
    match &nodes[1].1 {
        ProxyDef::Vmess { tls: true, layer: Some(Layer::Ws(ws)), sni: Some(sni), .. } => {
            assert_eq!((ws.path.as_str(), ws.host.as_deref(), sni.as_str()), ("/ray", Some("cdn.example.com"), "cdn.example.com"));
        }
        other => panic!("{other:?}"),
    }
    assert!(matches!(&nodes[3].1, ProxyDef::Trojan { skip_cert_verify: true, .. }));
    assert!(matches!(&nodes[4].1, ProxyDef::Hysteria2 { port: 8443, ports: Some(p), hop_interval: Some(15), .. } if p == "443,20000-20010"));
}

#[test]
fn xhttp() {
    let yaml = "proxies:\n  - {name: XH, type: vless, server: x.example, port: 443, uuid: b831381d-6324-4d53-ad4f-8cda48b30811, tls: true, network: xhttp, xhttp-opts: {path: /xh, host: cdn.example, mode: packet-up}}\n";
    let (nodes, skipped) = parse(yaml).unwrap();
    assert!(skipped.is_empty(), "{skipped:?}");
    assert!(matches!(&nodes[0].1, ProxyDef::Vless { layer: Some(Layer::Xhttp(x)), .. }
        if x.path == "/xh" && x.host.as_deref() == Some("cdn.example") && x.mode == XhttpMode::PacketUp));
}
