use crate::config::{parse_proxy, ProxyDef};

fn line(def: &ProxyDef) -> String {
    def.to_line("HY")
}

fn expected() -> ProxyDef {
    ProxyDef::Hysteria {
        server: "hy.example".into(),
        port: 443,
        auth: "secret auth".into(),
        sni: Some("cdn.example".into()),
        skip_cert_verify: true,
        obfs: Some("mask".into()),
        alpn: Some("h3".into()),
        up_mbps: 20,
        down_mbps: 100,
        ports: None,
        hop_interval: None,
    }
}

#[test]
fn every_syntax_reads_the_same_node_and_the_line_round_trips() {
    let yaml = "proxies:\n  - {name: HY, type: hysteria, server: hy.example, port: 443, auth-str: secret auth, obfs: mask, alpn: [h3], protocol: udp, up: 20, down: 100, sni: cdn.example, skip-cert-verify: true, recv-window-conn: 12582912, fast-open: true}\n";
    let (nodes, skipped) = crate::yaml_nodes::parse(yaml).unwrap();
    // Tuning options Sluice does not use are reported; the node is the same.
    assert_eq!(
        skipped.iter().map(|n| (n.kept, n.key.as_str())).collect::<Vec<_>>(),
        [(true, "node-ignored:recv-window-conn"), (true, "node-ignored:fast-open")]
    );
    assert_eq!(line(&nodes[0].1), line(&expected()));
    // `auth` is base64 in mihomo; up/down as rate text.
    let base64 = yaml
        .replace("auth-str: secret auth", "auth: c2VjcmV0IGF1dGg=")
        .replace("up: 20", "up: '20'")
        .replace("down: 100", "down: 100 Mbps")
        .replace("100 Mbps", "100");
    assert_eq!(line(&crate::yaml_nodes::parse(&base64).unwrap().0[0].1), line(&expected()));
    let link =
        "hysteria://hy.example:443?protocol=udp&auth=secret%20auth&peer=cdn.example&insecure=1&upmbps=20&downmbps=100&alpn=h3&obfs=xplus&obfsParam=mask#HY";
    let (nodes, skipped) = crate::subscription::parse(link);
    assert!(skipped.is_empty(), "{skipped:?}");
    assert_eq!((nodes[0].0.as_str(), line(&nodes[0].1)), ("HY", line(&expected())));
    let singbox = r#"{"outbounds":[{"type":"hysteria","tag":"HY","server":"hy.example","server_port":443,"auth_str":"secret auth","obfs":"mask","up_mbps":20,"down_mbps":100,"tls":{"enabled":true,"server_name":"cdn.example","insecure":true,"alpn":["h3"]}}]}"#;
    let (nodes, skipped, _) = crate::singbox_nodes::parse_with_metadata(singbox, false).unwrap();
    assert!(skipped.is_empty(), "{skipped:?}");
    assert_eq!(line(&nodes[0].1), line(&expected()));
    let text = line(&expected());
    let (name, def) = parse_proxy(&text).unwrap();
    assert_eq!((name.as_str(), line(&def)), ("HY", text.clone()), "{text}");
    assert!(matches!(def, ProxyDef::Hysteria { up_mbps: 20, down_mbps: 100, skip_cert_verify: true, .. }));
    crate::router::build_outbound("HY", &expected()).unwrap();
}

#[test]
fn port_hopping_and_what_is_refused() {
    let (nodes, _) = crate::subscription::parse("hysteria://hy.example:20000-20010?auth=a&upmbps=10&downmbps=50#H");
    assert!(matches!(&nodes[0].1, ProxyDef::Hysteria { port: 20000, ports: Some(p), .. } if p == "20000-20010"));
    let (_, skipped) =
        crate::subscription::parse("hysteria://hy.example:443?auth=a&upmbps=10&downmbps=50&protocol=wechat-video#W\nhysteria://hy.example:443?auth=a#NoRate");
    assert_eq!(skipped.iter().map(|n| n.key.as_str()).collect::<Vec<_>>(), ["node-option:protocol", "node:invalid"]);
    let (_, skipped) =
        crate::yaml_nodes::parse("proxies:\n  - {name: F, type: hysteria, server: hy.example, port: 443, auth-str: a, up: 1, down: 1, protocol: faketcp}\n")
            .unwrap();
    assert_eq!(skipped[0].key, "node-option:protocol");
    assert!(parse_proxy("H = hysteria, h, 1, auth=a, up=1").is_err(), "down is required");
}
