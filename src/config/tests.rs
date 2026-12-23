#[test]
fn h2_switch_is_a_strict_boolean() {
    for bad in ["garbage", "yes", "2"] {
        assert!(super::parse_proxy(&format!("N = vmess, h.example, 443, uuid=00000000-0000-0000-0000-000000000001, h2={bad}")).is_err());
    }
    for good in ["true", "false", "1", "0"] {
        assert!(super::parse_proxy(&format!("N = vmess, h.example, 443, uuid=00000000-0000-0000-0000-000000000001, h2={good}")).is_ok());
    }
}
use super::*;

#[test]
fn mitm_switches_parse_and_default_to_decrypting_without_capture() {
    let cfg = Config::parse("[MITM]\nhostname = a.test\n").unwrap();
    assert!(!cfg.mitm.disabled && !cfg.mitm.http_capture);
    let cfg = Config::parse("[MITM]\nhostname = a.test\nenable = false\nhttp-capture = true\n").unwrap();
    assert!(cfg.mitm.disabled && cfg.mitm.http_capture);
    assert!(crate::mitm::Mitm::new(&cfg.mitm).unwrap().is_none(), "a disabled MITM decrypts nothing and needs no CA");
    assert_eq!(cfg.mitm.hostnames, ["a.test"], "the host list is kept");
}

#[test]
fn smart_and_subnet_round_trip_order_case_and_validation() {
    let smart = parse_group("Smart = smart, HK, JP, policy-priority=\"HK:0.9;JP:1.2\"").unwrap();
    assert_eq!(parse_group(&smart.to_line()).unwrap().kind, smart.kind);
    let group = parse_group("Network = subnet, SSID:Office-*=HK, TYPE:WIFI=JP, default=DIRECT, IP-CIDR:10.0.0.0/8=HK").unwrap();
    let GroupKind::Subnet { default, entries } = &group.kind else { panic!() };
    assert_eq!(default, "DIRECT");
    assert_eq!(entries[0].0, "SSID:Office-*");
    assert_eq!(entries[1].0, "TYPE:WIFI");
    assert_eq!(parse_group(&group.to_line()).unwrap().kind, group.kind);
    assert!(parse_group("N = ssid, default=DIRECT").is_err(), "only subnet");
    assert!(parse_group("N = subnet, Office=DIRECT, default=DIRECT").is_err(), "a condition names its type");
    for line in [
        "N = subnet, TYPE:WIFI=DIRECT",
        "N = subnet, default=DIRECT, TYPE:INVALID=DIRECT",
        "N = subnet, default=DIRECT, ROUTER:wrong=DIRECT",
        "N = subnet, default=DIRECT, IP-CIDR:no=DIRECT",
        "S = smart, HK, policy-priority=\"HK:0\"",
        "S = smart, HK, policy-priority=\"HK:NaN\"",
    ] {
        assert!(parse_group(line).is_err(), "{line}");
    }
}

#[test]
fn native_protocol_definitions_roundtrip_and_reject_unknown_options() {
    for line in [
        "H2=http2,h.example,443,username=user,password=pass",
        "SSH=ssh,h.example,22,username=user,password=pass,host-key=SHA256:test",
        "TUIC=tuic,h.example,443,uuid=11111111-1111-1111-1111-111111111111,password=pass,udp-relay-mode=quic",
        "WG=wireguard,h.example,51820,private-key=BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc=,public-key=CQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQk=,local-address=10.7.0.2/32|fd00::2/128,reserved=1|2|3",
        "Snell=snell,h.example,443,psk=secret,version=4,obfs=tls,obfs-host=www.example.com",
        "Trust=trust-tunnel,h.example,443,username=user,password=pass",
        "TrustH3=trust-tunnel,h.example,443,username=user,password=pass,http-version=h3",
        "Masque=masque,h.example,443,local-address=10.8.0.2/32,path=/connect-ip",
        "MasqueH3=masque,h.example,443,local-address=auto,path=/connect-ip,http-version=h3,client-cert=client.pem,client-key=client.key,ca-cert=ca.pem",
    ] {
        let (name,first)=parse_proxy(line).unwrap();let rendered=first.to_line(&name);let (_,second)=parse_proxy(&rendered).unwrap();assert_eq!(first.to_line(&name),second.to_line(&name));
        assert!(parse_proxy(&format!("{line},unknown-option=true")).is_err());
    }
}

#[test]
fn independent_subscriptions_and_group_sources_parse_and_roundtrip() {
    let cfg = Config::parse("[Subscription]\nA = policy-path=nodes.txt, user-agent=Test, policy-regex-filter=HK, update-interval=100\n[Proxy Group]\nMixed = select, @A/HK, use=A|B, node-filter=\"^(HK|JP)$\"\n").unwrap();
    assert_eq!(cfg.providers[0].name, "A");
    assert_eq!(cfg.providers[0].path, "nodes.txt");
    assert_eq!(cfg.providers[0].update_interval_secs, 100);
    assert_eq!(cfg.groups[0].sources, ["A", "B"]);
    let back = parse_group(&cfg.groups[0].to_line()).unwrap();
    assert_eq!(back.sources, cfg.groups[0].sources);
    assert_eq!(back.node_filter, cfg.groups[0].node_filter);
    for line in ["A = policy-path=", "A = user-agent=Test", "A = policy-path=x, DIRECT", "A|B = policy-path=x"] {
        assert!(Config::parse(&format!("[Subscription]\n{line}\n")).is_err(), "{line}");
    }
    assert!(Config::parse("[Proxy Group]\nG = select, use=A, node-filter=[\n").is_err());
}

#[test]
fn source_region_exclusions_roundtrip_and_require_valid_paired_inputs() {
    let group = parse_group("Service = select, use=*, node-exclude-regions=hk|cn, node-exclude-region-filter=\"(?i)hk|中国\", node-exclude-filter=2x").unwrap();
    let back = parse_group(&group.to_line()).unwrap();
    assert_eq!(back.node_exclude_regions, ["HK", "CN"]);
    assert_eq!(back.node_exclude_region_filter, group.node_exclude_region_filter);
    assert_eq!(back.node_exclude_filter, group.node_exclude_filter);
    for options in [
        "node-exclude-regions=HKG, node-exclude-region-filter=HK",
        "node-exclude-regions=HK",
        "node-exclude-region-filter=HK",
        "node-exclude-regions=HK, node-exclude-region-filter=[",
    ] {
        assert!(parse_group(&format!("Service = select, use=*, {options}")).is_err(), "{options}");
    }
}

#[test]
fn anytls_roundtrip_and_defaults() {
    for options in ["", ", sni=tls.example, skip-cert-verify=true, tfo=true, alpn=h2|http/1.1, udp=false, client-fingerprint=chrome"] {
        let (name, def) = parse_proxy(&format!("Test = anytls, ::1, 443, password=p@ss:word{options}")).unwrap();
        let (_, back) = parse_proxy(&def.to_line(&name)).unwrap();
        assert_proxy_eq(&def, &back);
        assert!(matches!(def, ProxyDef::AnyTls { udp, .. } if udp == options.is_empty()));
    }
    assert!(parse_proxy("Test = anytls, h, 443").unwrap_err().to_string().contains("password"));
}

#[test]
fn protocol_passwords_keep_commas_quotes_backslashes_and_whitespace() {
    for kind in ["anytls", "trojan", "ss", "ssr", "ssh", "socks5", "http", "http2"] {
        let credentials = " p,a\"ss\\word=1 ";
        let extra = match kind {
            "ss" | "ssr" => ", encrypt-method=aes-256-cfb",
            "ssh" | "socks5" | "http" | "http2" => ", username=test",
            _ => "",
        };
        let line = format!("Test = {kind}, host.example, 443, password={}{extra}", serde_json::to_string(credentials).unwrap());
        let (_, proxy) = parse_proxy(&line).unwrap();
        let (_, back) = parse_proxy(&proxy.to_line("Test")).unwrap();
        assert_proxy_eq(&proxy, &back);
        assert!(format!("{back:?}").contains("p,a"));
    }
}

#[test]
fn ignored_stream_transports_and_conflicting_ss_plugins_are_rejected() {
    for node in [
        "anytls, h, 443, password=p, ws=true",
        "ss, h, 443, password=p, encrypt-method=aes-128-gcm, grpc=true, grpc-service-name=x",
        "ss, h, 443, password=p, encrypt-method=aes-128-gcm, obfs=http, plugin=v2ray-plugin",
    ] {
        assert!(parse_proxy(&format!("Test = {node}")).is_err(), "{node}");
    }
}

// ProxyDef and Layer do not implement PartialEq; compare every field via Debug.
fn assert_proxy_eq(actual: &ProxyDef, expected: &ProxyDef) {
    assert_eq!(format!("{actual:?}"), format!("{expected:?}"));
}

#[test]
fn every_proxy_and_transport_parses_and_roundtrips() {
    let mut cases = vec![
        (
            "ss, ss.example, 8388, encrypt-method=chacha20-ietf-poly1305, password=secret:with=punctuation".to_string(),
            ProxyDef::Shadowsocks {
                server: "ss.example".into(),
                port: 8388,
                method: "chacha20-ietf-poly1305".into(),
                password: "secret:with=punctuation".into(),
                plugin: None,
            },
        ),
        (
            "hy2, ::1, 8443, password=secret, sni=tls.example, skip-cert-verify=1, obfs=salamander, obfs-password=mask, ports=443;5000-5002, hop-interval=15s"
                .to_string(),
            ProxyDef::Hysteria2 {
                server: "::1".into(),
                port: 8443,
                password: "secret".into(),
                sni: Some("tls.example".into()),
                skip_cert_verify: true,
                obfs: Some("mask".into()),
                ports: Some("443,5000-5002".into()),
                hop_interval: Some(15),
                up_mbps: None,
                down_mbps: None,
            },
        ),
        (
            "hysteria2, h.example, 443, password=secret, obfs=none".to_string(),
            ProxyDef::Hysteria2 {
                server: "h.example".into(),
                port: 443,
                password: "secret".into(),
                sni: None,
                skip_cert_verify: false,
                obfs: None,
                ports: None,
                hop_interval: None,
                up_mbps: None,
                down_mbps: None,
            },
        ),
    ];
    let mut transports = vec![
        (String::new(), None),
        (
            ", ws=1, ws-path=/socket, ws-headers=host:cdn.example|User-Agent:sluice|X-Test:a:b".into(),
            Some(Layer::Ws(WsOpts {
                path: "/socket".into(),
                host: Some("cdn.example".into()),
                headers: vec![("User-Agent".into(), "sluice".into()), ("X-Test".into(), "a:b".into())],
            })),
        ),
        (", grpc=true, grpc-service-name=tunnel".into(), Some(Layer::Grpc { service: "tunnel".into() })),
    ];
    for mode in [XhttpMode::Auto, XhttpMode::PacketUp, XhttpMode::StreamUp, XhttpMode::StreamOne] {
        transports.push((
            format!(", xhttp=1, xhttp-path=/upload, xhttp-host=cdn.example, xhttp-mode={}, xhttp-padding-bytes=12-24", mode.as_str()),
            Some(Layer::Xhttp(XhttpOpts { path: "/upload".into(), host: Some("cdn.example".into()), mode, padding: (12, 24) })),
        ));
    }
    for (transport, layer) in transports {
        for tls in [false, true] {
            let opts = format!("sni=tls.example, skip-cert-verify=true, tls={tls}{transport}");
            cases.extend([
                (
                    format!("trojan, proxy.example, 443, password=secret, {}", opts.replace("tls=false", "tls=true")),
                    ProxyDef::Trojan {
                        server: "proxy.example".into(),
                        port: 443,
                        password: "secret".into(),
                        sni: Some("tls.example".into()),
                        skip_cert_verify: true,
                        layer: layer.clone(),
                    },
                ),
                (
                    format!("vmess, proxy.example, 443, username=test-uuid, encrypt-method=aes-128-gcm, {opts}"),
                    ProxyDef::Vmess {
                        server: "proxy.example".into(),
                        port: 443,
                        uuid: "test-uuid".into(),
                        method: "aes-128-gcm".into(),
                        tls,
                        sni: Some("tls.example".into()),
                        skip_cert_verify: true,
                        layer: layer.clone(),
                        alter_id: 0,
                    },
                ),
                (
                    format!("vless, proxy.example, 443, uuid=test-uuid, {opts}"),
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
            ]);
        }
    }
    // Exercise the section parser as well as individual proxy lines.
    let text = cases.iter().enumerate().map(|(i, (line, _))| format!("Node {i} = {line}\n")).collect::<String>();
    let cfg = Config::parse(&format!("[Proxy]\n{text}")).unwrap();
    assert_eq!(cfg.proxies.len(), cases.len());
    for (i, ((name, actual), (_, expected))) in cfg.proxies.iter().zip(&cases).enumerate() {
        assert_eq!(name, &format!("Node {i}"));
        assert_proxy_eq(actual, expected);
        let rendered = actual.to_line(name);
        let (back_name, back) = parse_proxy(&rendered).unwrap();
        assert_eq!(&back_name, name, "{rendered}");
        assert_proxy_eq(&back, expected);
    }
}

#[test]
fn proxy_defaults_and_aliases() {
    for (line, expected) in [
        (
            "V = VMESS, h, 1, UUID=u",
            ProxyDef::Vmess {
                server: "h".into(),
                port: 1,
                uuid: "u".into(),
                method: "auto".into(),
                tls: false,
                sni: None,
                skip_cert_verify: false,
                layer: None,
                alter_id: 0,
            },
        ),
        (
            "V = VLESS, h, 1, USERNAME=\"u\"",
            ProxyDef::Vless {
                server: "h".into(),
                port: 1,
                uuid: "u".into(),
                tls: false,
                sni: None,
                skip_cert_verify: false,
                layer: None,
                reality: None,
                flow: None,
            },
        ),
        (
            "T = trojan, h, 1, password=p, ws=true",
            ProxyDef::Trojan {
                server: "h".into(),
                port: 1,
                password: "p".into(),
                sni: None,
                skip_cert_verify: false,
                layer: Some(Layer::Ws(WsOpts { path: "/".into(), host: None, headers: vec![] })),
            },
        ),
        (
            "T = trojan, h, 1, password=p, xhttp=true",
            ProxyDef::Trojan {
                server: "h".into(),
                port: 1,
                password: "p".into(),
                sni: None,
                skip_cert_verify: false,
                layer: Some(Layer::Xhttp(XhttpOpts::default())),
            },
        ),
    ] {
        let (name, actual) = parse_proxy(line).unwrap();
        assert_proxy_eq(&actual, &expected);
        assert_proxy_eq(&parse_proxy(&actual.to_line(&name)).unwrap().1, &expected);
    }
}

#[test]
fn reality_and_vision_roundtrip() {
    for flow in ["xtls-rprx-vision", "xtls-rprx-vision-udp443"] {
        for short_id in ["", "abcd"] {
            let expected = ProxyDef::Vless {
                server: "r.example".into(),
                port: 443,
                uuid: "u".into(),
                tls: false,
                sni: Some("www.example.com".into()),
                skip_cert_verify: false,
                layer: None,
                reality: Some(RealityDef { public_key: "9I6Pn-IkB7bhN8WjQWdKJhwFS7VS9qGcApt5SmR43G4".into(), short_id: short_id.into() }),
                flow: Some(flow.into()),
            };
            let line = expected.to_line("Reality");
            let (name, actual) = parse_proxy(&line).unwrap();
            assert_eq!(name, "Reality");
            assert_proxy_eq(&actual, &expected);
        }
    }
}

#[test]
fn malformed_proxies_are_rejected_with_line_context() {
    for (proxy, reason) in [
        ("ss, h, 1, password=p", "ss needs encrypt-method"),
        ("ss, h, 1, encrypt-method=aes-128-gcm", "ss needs password"),
        ("trojan, h, 1", "trojan needs password"),
        ("vless, h, 1", "vless needs uuid"),
        ("vmess, h, 1", "vmess needs username"),
        ("hysteria2, h, 1", "hysteria2 needs password"),
        ("unsupported-protocol, h, 1", "unsupported proxy type"),
        ("ss, h", "proxy needs"),
        ("trojan, h, 65536, password=p", "bad port"),
        ("trojan, h, 1, password", "expected `key = value`"),
        ("trojan, h, 1, password=p, grpc=true", "grpc=true needs grpc-service-name"),
        ("trojan, h, 1, password=p, xhttp=true, xhttp-mode=invalid", "unknown xhttp mode"),
        ("trojan, h, 1, password=p, xhttp=true, xhttp-padding-bytes=20-10", "bad xhttp padding range"),
        ("hy2, h, 1, password=p, obfs=unknown", "unsupported hysteria2 obfs"),
        ("hy2, h, 1, password=p, obfs=salamander", "obfs=salamander needs obfs-password"),
        ("hy2, h, 1, password=p, ports=5-3", "bad port range"),
        ("hy2, h, 1, password=p, hop-interval=abc", "bad port-hopping-interval"),
    ] {
        let err = Config::parse(&format!("[Proxy]\nBad = {proxy}\n")).unwrap_err();
        let message = format!("{err:#}");
        assert!(message.contains("line 2"), "{message}");
        assert!(message.contains(reason), "{proxy}: {message}");
    }
}

#[test]
fn stream_flags_defaults_and_disabled_transports() {
    assert!(parse_proxy("Test = vmess, h, 443, username=u, http-header=invalid").is_err());
    for (value, enabled) in [("true", true), ("1", true), ("false", false), ("0", false)] {
        for (kind, credentials) in [("vmess", "username=u"), ("vless", "uuid=u")] {
            let line = format!("Test = {kind}, h, 443, {credentials}, tls={value}, skip-cert-verify={value}");
            let (_, def) = parse_proxy(&line).unwrap();
            match def {
                ProxyDef::Vmess { tls, skip_cert_verify, layer: None, .. } | ProxyDef::Vless { tls, skip_cert_verify, layer: None, .. } => {
                    assert_eq!((tls, skip_cert_verify), (enabled, enabled), "{line}");
                }
                other => panic!("{line}: {other:?}"),
            }
        }
    }
    for flags in ["ws=false, grpc=false, xhttp=false", "ws=0, grpc=0, xhttp=0"] {
        let (_, def) = parse_proxy(&format!("Test = trojan, h, 443, password=p, {flags}")).unwrap();
        assert!(matches!(def, ProxyDef::Trojan { layer: None, .. }));
    }
    let (_, def) = parse_proxy("Test = trojan, h, 443, password=p, grpc=1, grpc-service-name=\"\"").unwrap();
    assert!(matches!(def, ProxyDef::Trojan { layer: Some(Layer::Grpc { service }), .. } if service.is_empty()));
}

#[test]
fn credential_alias_precedence_and_duplicate_parameters() {
    let (_, def) = parse_proxy("Test = vless, h, 443, username=fallback, uuid=preferred, tls=false, TLS=1").unwrap();
    assert!(matches!(def, ProxyDef::Vless { uuid, tls: true, .. } if uuid == "preferred"));
    let (_, def) = parse_proxy("Test = vmess, h, 443, uuid=fallback, username=preferred").unwrap();
    assert!(matches!(def, ProxyDef::Vmess { uuid, .. } if uuid == "preferred"));
    let (_, def) = parse_proxy("Test = hy2, h, 443, password=p, ports=9000, port-hopping=443;8443, hop-interval=20, port-hopping-interval=5s").unwrap();
    assert!(matches!(def, ProxyDef::Hysteria2 { ports: Some(p), hop_interval: Some(5), .. } if p == "443,8443"));
}

#[test]
fn all_group_kinds_defaults_subscription_options_and_limits() {
    for (kind, expected) in [
        ("SELECT", GroupKind::Select),
        ("url-test", GroupKind::UrlTest { tolerance_ms: 100, metric: crate::config::LatencyMetric::Rtt }),
        ("fallback", GroupKind::Fallback),
        ("load-balance", GroupKind::LoadBalance),
    ] {
        let cfg = Config::parse(&format!("[Proxy Group]\nTest = {kind}, A, DIRECT, , REJECT\n")).unwrap();
        let g = &cfg.groups[0];
        assert_eq!(g.name, "Test");
        assert_eq!(g.kind, expected);
        assert_eq!(g.options, ["A", "DIRECT", "REJECT"]);
        assert_eq!(g.url, DEFAULT_TEST_URL);
        assert_eq!((g.interval_secs, g.update_interval_secs), (600, 86400));
        assert!(g.policy_path.is_none() && g.policy_filter.is_none());
    }
    let g = &parse_group("Auto = url-test, tolerance=25, url=\"https://test.example/check?a=b\", interval=1, policy-path=\"nodes.txt\", policy-regex-filter=\"^(JP|US)\", update-interval=2").unwrap();
    assert!(Config::parse("[Proxy Group]\nG = select, policy-path=nodes.txt\n").is_err(), "subscriptions belong in [Subscription]");
    assert_eq!(g.kind, GroupKind::UrlTest { tolerance_ms: 25, metric: crate::config::LatencyMetric::FirstResponse });
    assert!(g.options.is_empty());
    assert_eq!(g.url, "https://test.example/check?a=b");
    assert_eq!((g.interval_secs, g.update_interval_secs), (10, 60));
    assert_eq!(g.policy_path.as_deref(), Some("nodes.txt"));
    assert_eq!(g.policy_filter.as_deref(), Some("^(JP|US)"));
}

#[test]
fn malformed_groups_report_line_and_reason() {
    for (body, reason) in [
        ("", "empty group"),
        ("unsupported, DIRECT", "unsupported group type"),
        ("select", "has no options"),
        ("url-test, DIRECT, tolerance=bad", "bad tolerance"),
        ("select, DIRECT, interval=-1", "bad interval"),
        ("select, DIRECT, update-interval=bad", "bad update-interval"),
        ("select, policy-path=nodes.txt, policy-regex-filter=[", "bad policy-regex-filter"),
    ] {
        let err = Config::parse(&format!("# comment\n[Proxy Group]\nBad = {body}\n")).unwrap_err();
        let message = format!("{err:#}");
        assert!(message.contains("line 3"), "{message}");
        assert!(message.contains(reason), "{body}: {message}");
    }
}

#[test]
fn subscription_user_agent_roundtrip() {
    for agent in [None, Some("Other/5.0"), Some("Custom agent/1.0 (a, b) token=123")] {
        let mut line = "Sub = url-test, DIRECT, policy-path=https://example.invalid/sub, policy-regex-filter=HK|JP, tolerance=50".to_string();
        if let Some(agent) = agent {
            line.push_str(&format!(", user-agent=\"{agent}\""));
        }
        let original = parse_group(&line).unwrap();
        assert_eq!(original.user_agent.as_deref(), agent);
        let back = parse_group(&original.to_line()).unwrap();
        assert_eq!(format!("{original:?}"), format!("{back:?}"));
    }
    assert!(parse_group("Sub = select, policy-path=nodes.txt, user-agent=bad\rvalue").is_err());
}

#[test]
fn general_settings_comments_and_hosts() {
    let cfg = Config::parse(
        r#"
# comment
; comment
// comment
[ General ]
http-listen = 8080
socks5-listen = [::1]:1080
api-listen = 127.0.0.2:9090
geoip-db = geoip.mmdb
asn-db = asn.mmdb
loglevel = debug
enhanced-mode = 1
tun-mtu = 1500
fake-ip-range = 198.18.0.0/15
rule-set-update-interval = 3600
dns-server = system, 1.1.1.1, , 8.8.8.8
encrypted-dns-server = https://dns.example/query, , tls://dns.example
encrypted-dns-follow-outbound-mode = 1
hijack-dns = *:53, , 8.8.8.8:53
[Host]
example.com = 1.2.3.4, ::1
*.lan = server:192.168.1.1
"#,
    )
    .unwrap();
    let expected = General {
        scripting: None,
        allow_lan: false,
        lan_allowed_ips: Vec::new(),
        lan_auth: None,
        gateway_mode: false,
        ipv6: None,
        dns_ipv6: None,
        dns_bootstrap: Vec::new(),
        dns_bootstrap_system_fallback: false,
        sniff_tls: Vec::new(),
        sniff_http: Vec::new(),
        sniff_quic: Vec::new(),
        http_listen: Some("127.0.0.1:8080".into()),
        socks5_listen: Some("[::1]:1080".into()),
        api_listen: Some("127.0.0.2:9090".into()),
        geoip_db: Some("geoip.mmdb".into()),
        geosite_db: None,
        asn_db: Some("asn.mmdb".into()),
        loglevel: Some("debug".into()),
        enhanced_mode: true,
        enhanced_backend: None,
        tun_mtu: Some(1500),
        fake_ip_range: Some("198.18.0.0/15".into()),
        dns_server: vec!["1.1.1.1".into(), "8.8.8.8".into()],
        encrypted_dns_server: vec!["https://dns.example/query".into(), "tls://dns.example".into()],
        encrypted_dns_follow_outbound_mode: true,
        hijack_dns: vec!["*:53".into(), "8.8.8.8:53".into()],
        always_real_ip: Vec::new(),
        tun_included_routes: Vec::new(),
        tun_excluded_routes: Vec::new(),
        rule_set_update_interval: Some(3600),
    };
    assert_eq!(format!("{:?}", cfg.general), format!("{expected:?}"));
    assert_eq!(cfg.hosts, [("example.com".into(), "1.2.3.4, ::1".into()), ("*.lan".into(), "server:192.168.1.1".into())]);
    assert!(cfg.proxies.is_empty() && cfg.groups.is_empty() && cfg.rules.is_empty());
    let empty = Config::parse("").unwrap();
    assert_eq!(format!("{:?}", empty.general), format!("{:?}", General::default()));
}

#[test]
fn malformed_general_and_host_settings_report_line_context() {
    for (section, line, reason) in [
        ("General", "http-listen", "expected `key = value`"),
        ("General", "tun-mtu = bad", "bad tun-mtu"),
        ("General", "tun-mtu = 65536", "bad tun-mtu"),
        ("General", "rule-set-update-interval = -1", "bad rule-set-update-interval"),
        ("Host", "example.com", "expected `key = value`"),
    ] {
        let err = Config::parse(&format!("[{section}]\n{line}\n")).unwrap_err();
        let message = format!("{err:#}");
        assert!(message.contains("line 2"), "{message}");
        assert!(message.contains(reason), "{message}");
    }
}

#[test]
fn unsupported_ini_settings_are_rejected_instead_of_silently_ignored() {
    for (text, reason) in [
        ("[General]\nunknown-dns-option = *.example.com\n", "line 2: unsupported [General] option"),
        ("[Proxy]\nP = trojan, host, 443, password=x, unsupported=secret\n", "unsupported proxy parameter(s): unsupported"),
        ("[Proxy Group]\nG = select, DIRECT, icon-url=https://example.com/icon\n", "unsupported group parameter(s): icon-url"),
        ("outside = section\n", "line 1: entry outside a section"),
    ] {
        let error = format!("{:#}", Config::parse(text).unwrap_err());
        assert!(error.contains(reason), "{error}");
        assert!(!error.contains("secret"), "configuration errors must not print credentials");
    }
}

#[test]
fn parse_sample() {
    let cfg = Config::parse(include_str!("../../examples/sluice.conf")).unwrap();
    assert_eq!(cfg.general.http_listen.as_deref(), Some("127.0.0.1:6252"));
    assert_eq!(cfg.proxies.len(), 6);
    assert!(matches!(&cfg.proxies[2].1, ProxyDef::Vmess { tls: true, layer: None, .. }));
    match &cfg.proxies[4].1 {
        ProxyDef::Vmess { layer: Some(Layer::Ws(ws)), .. } => {
            assert_eq!((ws.path.as_str(), ws.host.as_deref()), ("/ray", Some("cdn.example.com")))
        }
        other => panic!("expected VMess over WebSocket, got {other:?}"),
    }
    assert!(matches!(&cfg.proxies[5].1, ProxyDef::Vless { tls: true, .. }));
    assert!(matches!(&cfg.proxies[1].1, ProxyDef::Trojan { skip_cert_verify: false, .. }));
    assert_eq!(cfg.groups[0].options, vec!["Auto", "Adaptive", "Network", "HK-SS", "JP-Trojan", "US-VLESS", "DIRECT"]);
    assert_eq!(cfg.groups[1].kind, GroupKind::UrlTest { tolerance_ms: 50, metric: crate::config::LatencyMetric::FirstResponse });
    assert_eq!(cfg.groups[1].interval_secs, 300);
    assert!(cfg.rules.len() >= 5);
}

#[test]
fn xhttp_roundtrip() {
    let line =
        "X = vless, v.example, 443, uuid=u, tls=true, xhttp=true, xhttp-path=/xh, xhttp-host=cdn.example, xhttp-mode=stream-up, xhttp-padding-bytes=10-20";
    let (name, def) = parse_proxy(line).unwrap();
    let expected = XhttpOpts { path: "/xh".into(), host: Some("cdn.example".into()), mode: XhttpMode::StreamUp, padding: (10, 20) };
    assert!(matches!(&def, ProxyDef::Vless { layer: Some(Layer::Xhttp(x)), .. } if *x == expected));
    let again = parse_proxy(&def.to_line(&name)).unwrap().1;
    assert!(matches!(&again, ProxyDef::Vless { layer: Some(Layer::Xhttp(x)), .. } if *x == expected));
}

#[test]
fn dns_settings() {
    let cfg = Config::parse(
        "[General]\ndns-server = system, 223.5.5.5\nencrypted-dns-server = https://1.1.1.1/dns-query, tls://8.8.8.8\n\
             encrypted-dns-follow-outbound-mode = true\nhijack-dns = 8.8.8.8:53, *:53\n\
             [Host]\nexample.com = 1.2.3.4\n*.lan = server:192.168.1.1\n",
    )
    .unwrap();
    let g = &cfg.general;
    assert_eq!(g.dns_server, vec!["223.5.5.5"]);
    assert_eq!(g.encrypted_dns_server, vec!["https://1.1.1.1/dns-query", "tls://8.8.8.8"]);
    assert!(g.encrypted_dns_follow_outbound_mode);
    assert_eq!(g.hijack_dns, vec!["8.8.8.8:53", "*:53"]);
    assert_eq!(cfg.hosts[1], ("*.lan".to_string(), "server:192.168.1.1".to_string()));
    crate::dns::Resolver::new(&cfg).unwrap();
}

#[test]
fn errors_name_the_line() {
    let err = Config::parse("[Proxy]\nA = vless, h, 1\n").unwrap_err();
    assert!(format!("{err:#}").contains("line 2"));
}

#[test]
fn a_switched_off_rewrite_takes_no_part_and_leaves_no_file_to_read() {
    let text =
        "[URL Rewrite]\nenabled=false . _ reject\n[Header Rewrite]\nenabled=false . header-del Cookie\n[Body Rewrite]\nenabled=false http-response . a b\n\
        [Map Local]\n. data-type=file, data=/nowhere/gone.txt, enabled=false\n[Rule]\nFINAL,DIRECT\n";
    let cfg = Config::parse(text).unwrap();
    assert!(cfg.rewrites.is_empty());
    assert!(Config::parse("[URL Rewrite]\nenabled=false ( _ reject\n").is_err());
}
