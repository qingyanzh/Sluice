//! sing-box JSON node subscriptions. Device, DNS and route settings are never
//! interpreted as node options; complete-profile imports use a separate path.
use anyhow::{anyhow, bail, Result};
use serde_json::{Map, Value};

pub fn looks_like(text: &str) -> bool {
    text.trim_start().starts_with('{')
        && (text.contains("\"outbounds\"") || text.contains("\"endpoints\""))
}

fn object<'a>(value: &'a Value, what: &str) -> Result<&'a Map<String, Value>> {
    value
        .as_object()
        .ok_or_else(|| anyhow!("sing-box {what} must be an object"))
}

fn keys(map: &Map<String, Value>, allowed: &[&str], what: &str) -> Result<()> {
    let unsupported = map.keys().filter(|key| !allowed.contains(&key.as_str()))
        .map(|key| format!("{key:?}")).collect::<Vec<_>>();
    if !unsupported.is_empty() {
        bail!("unsupported sing-box {what} option(s) {}", unsupported.join(", "));
    }
    Ok(())
}

fn inactive_dial_option(key: &str, value: &Value) -> bool {
    match key {
        "tcp_multi_path" | "udp_fragment" | "bind_address_no_port" => value == false,
        "bind_interface" | "inet4_bind_address" | "inet6_bind_address" | "detour" => value == "",
        "routing_mark" => value.as_u64() == Some(0),
        "domain_strategy" => matches!(value.as_str(), Some("" | "as_is")),
        "multiplex" => value.as_object().is_some()
            && value.get("enabled").is_none_or(|enabled| enabled == false),
        _ => false,
    }
}

/// A Go-style duration of whole seconds or more ("15s", "2m", "1h30m"), or bare seconds.
fn duration_seconds(text: &str) -> Option<u64> {
    let text = text.trim();
    if let Ok(seconds) = text.parse::<u64>() { return Some(seconds); }
    let (mut total, mut number) = (0u64, String::new());
    for c in text.chars() {
        if c.is_ascii_digit() { number.push(c); continue; }
        let value: u64 = number.parse().ok()?;
        number.clear();
        total = total.checked_add(value.checked_mul(match c { 's' => 1, 'm' => 60, 'h' => 3600, _ => return None })?)?;
    }
    number.is_empty().then_some(total)
}

fn copy(from: &Map<String, Value>, to: &mut Map<String, Value>, names: &[(&str, &str)]) {
    for (source, target) in names {
        if let Some(value) = from.get(*source) {
            to.insert((*target).into(), value.clone());
        }
    }
}

fn wireguard(map: &Map<String, Value>) -> Result<serde_norway::Value> {
    let endpoint = map.contains_key("peers");
    let mut out = Map::new();
    out.insert("type".into(), "wireguard".into());
    copy(
        map,
        &mut out,
        &[
            ("tag", "name"),
            ("private_key", "private-key"),
            ("mtu", "mtu"),
        ],
    );
    let addresses = if endpoint { "address" } else { "local_address" };
    let addresses = map
        .get(addresses)
        .ok_or_else(|| anyhow!("WireGuard requires local addresses"))?;
    let addresses = addresses
        .as_array()
        .map_or_else(|| std::slice::from_ref(addresses), Vec::as_slice);
    let addresses = addresses
        .iter()
        .map(|v| {
            v.as_str()
                .ok_or_else(|| anyhow!("WireGuard address must be text"))
        })
        .collect::<Result<Vec<_>>>()?;
    out.insert("local-address".into(), addresses.join("|").into());
    if endpoint {
        keys(
            map,
            &[
                "type",
                "tag",
                "address",
                "private_key",
                "mtu",
                "peers",
                "system",
                "listen_port",
            ],
            "WireGuard endpoint",
        )?;
        if map.get("system").is_some_and(|v| v != false)
            || map.get("listen_port").is_some_and(|v| v != 0)
        {
            bail!("WireGuard endpoint requires userspace and an ephemeral port");
        }
        let peers = map
            .get("peers")
            .and_then(Value::as_array)
            .ok_or_else(|| anyhow!("WireGuard endpoint requires peers"))?;
        if peers.len() != 1 {
            bail!("Sluice WireGuard supports one peer per node");
        }
        let peer = object(&peers[0], "WireGuard peer")?;
        keys(
            peer,
            &[
                "address",
                "port",
                "public_key",
                "pre_shared_key",
                "allowed_ips",
                "reserved",
                "persistent_keepalive_interval",
            ],
            "WireGuard peer",
        )?;
        copy(
            peer,
            &mut out,
            &[
                ("address", "server"),
                ("port", "port"),
                ("public_key", "public-key"),
                ("pre_shared_key", "pre-shared-key"),
                ("allowed_ips", "allowed-ips"),
                ("reserved", "reserved"),
                ("persistent_keepalive_interval", "keepalive"),
            ],
        );
    } else {
        keys(
            map,
            &[
                "type",
                "tag",
                "server",
                "server_port",
                "private_key",
                "peer_public_key",
                "pre_shared_key",
                "local_address",
                "mtu",
                "reserved",
            ],
            "WireGuard outbound",
        )?;
        copy(
            map,
            &mut out,
            &[
                ("server", "server"),
                ("server_port", "port"),
                ("peer_public_key", "public-key"),
                ("pre_shared_key", "pre-shared-key"),
                ("reserved", "reserved"),
            ],
        );
    }
    Ok(serde_norway::to_value(out)?)
}

fn node(value: &Value) -> Result<serde_norway::Value> {
    let map = object(value, "outbound")?;
    let kind = map
        .get("type")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("sing-box outbound requires type"))?;
    if kind == "wireguard" {
        let options = map.iter().filter(|(key, value)| !inactive_dial_option(key, value)
            && !(key.as_str() == "tcp_fast_open" && *value == false))
            .map(|(key, value)| (key.clone(), value.clone())).collect();
        return wireguard(&options);
    }
    let specific: &[&str] = match kind {
        "anytls" => &[
            "password",
            "padding_scheme",
            "idle_session_check_interval",
            "idle_session_timeout",
            "min_idle_session",
        ],
        "vless" => &["uuid", "flow", "packet_encoding"],
        "vmess" => &["uuid", "security", "alter_id", "packet_encoding"],
        "trojan" => &["password"],
        "shadowsocks" => &["method", "password", "plugin", "plugin_opts"],
        "shadowsocksr" => &[
            "method",
            "password",
            "protocol",
            "protocol_param",
            "obfs",
            "obfs_param",
        ],
        "socks" | "http" => &["username", "password", "version"],
        "hysteria2" => &["password", "obfs", "server_ports", "hop_interval", "up_mbps", "down_mbps"],
        "hysteria" => &["auth", "auth_str", "obfs", "up", "up_mbps", "down", "down_mbps", "recv_window_conn", "recv_window", "disable_mtu_discovery", "server_ports", "hop_interval"],
        "tuic" => &["uuid", "password", "congestion_control", "udp_relay_mode"],
        "ssh" => &["user", "password", "private_key_path", "host_key"],
        _ => bail!("sing-box outbound type {kind:?} is not supported"),
    };
    let common = [
        "type",
        "tag",
        "server",
        "server_port",
        "tls",
        "transport",
        "tcp_fast_open",
        "network",
    ];
    let unsupported = map.iter().filter(|(key, value)| !common.contains(&key.as_str())
        && !specific.contains(&key.as_str()) && !inactive_dial_option(key, value))
        .map(|(key, _)| format!("{key:?}")).collect::<Vec<_>>();
    if !unsupported.is_empty() {
        bail!("unsupported sing-box {kind} option(s) {}", unsupported.join(", "));
    }
    let mut out = Map::new();
    out.insert(
        "type".into(),
        Value::from(match kind {
            "shadowsocks" => "ss",
            "shadowsocksr" => "ssr",
            "socks" => "socks5",
            other => other,
        }),
    );
    if let Some(network) = map.get("network") {
        match network.as_str() {
            Some("tcp") => { out.insert("udp".into(), false.into()); }
            Some("udp") => bail!("sing-box UDP-only {kind} nodes require a TCP policy that cannot be represented"),
            _ => bail!("sing-box network must be tcp or udp"),
        }
    }
    copy(
        map,
        &mut out,
        &[
            ("tag", "name"),
            ("server", "server"),
            ("server_port", "port"),
            ("password", "password"),
            ("uuid", "uuid"),
            ("flow", "flow"),
            ("username", "username"),
            ("method", "cipher"),
            ("security", "cipher"),
            ("alter_id", "alterId"),
            ("plugin", "plugin"),
            ("protocol", "protocol"),
            ("protocol_param", "protocol-param"),
            ("obfs_param", "obfs-param"),
            ("congestion_control", "congestion-controller"),
            ("udp_relay_mode", "udp-relay-mode"),
            ("user", "username"),
            ("private_key_path", "private-key"),
            ("auth_str", "auth-str"),
            ("auth", "auth"),
            ("up_mbps", "up"),
            ("down_mbps", "down"),
            ("up", "up"),
            ("down", "down"),
        ],
    );
    // `server_ports`: a list of ports and `start:end` ranges, as Sluice's `ports` text.
    if let Some(ports) = map.get("server_ports") {
        let list: Vec<&str> = match ports {
            Value::String(text) => vec![text.as_str()],
            Value::Array(items) => items.iter().map(|v| v.as_str().ok_or_else(|| anyhow!("server_ports entries must be text"))).collect::<Result<_>>()?,
            _ => bail!("server_ports must be a list of ports or ranges"),
        };
        let spec = list.iter().map(|p| p.trim().replace(':', "-")).collect::<Vec<_>>().join(",");
        crate::proxy::udphop::parse_ports(&spec)?;
        out.insert("ports".into(), Value::from(spec));
    }
    // `hop_interval`: a duration ("15s", "1m", or seconds), as whole seconds.
    if let Some(interval) = map.get("hop_interval") {
        let seconds = match interval {
            Value::Number(n) => n.as_u64().ok_or_else(|| anyhow!("bad hop_interval {n}"))?,
            Value::String(text) => duration_seconds(text).ok_or_else(|| anyhow!("bad hop_interval {text:?}"))?,
            _ => bail!("hop_interval must be a duration"),
        };
        out.insert("hop-interval".into(), Value::from(seconds));
    }
    // `host_key`: OpenSSH public keys; Sluice pins one, by its SHA-256 fingerprint. A list
    // it cannot pin is refused rather than silently falling back to known_hosts.
    if let Some(keys) = map.get("host_key") {
        let keys: Vec<&str> = match keys {
            Value::String(key) => vec![key.as_str()],
            Value::Array(items) => items.iter().map(|v| v.as_str().ok_or_else(|| anyhow!("host_key entries must be text"))).collect::<Result<_>>()?,
            _ => bail!("host_key must be a list of OpenSSH public keys"),
        };
        let [key] = keys.as_slice() else { bail!("only one SSH host key can be pinned (got {})", keys.len()) };
        let key = russh::keys::ssh_key::PublicKey::from_openssh(key.trim()).map_err(|e| anyhow!("host_key is not an OpenSSH public key: {e}"))?;
        out.insert("host-key".into(), Value::from(key.fingerprint(russh::keys::ssh_key::HashAlg::Sha256).to_string()));
    }
    if kind == "socks" && map.get("version").is_some_and(|v| v != "5") {
        bail!("only sing-box SOCKS version 5 is supported");
    }
    if let Some(tfo) = map.get("tcp_fast_open") {
        if kind != "anytls" && tfo != false {
            bail!("TCP Fast Open is not implemented for {kind}");
        }
        if kind == "anytls" {
            out.insert("tfo".into(), tfo.clone());
        }
    }
    if let Some(padding) = map.get("padding_scheme") {
        let lines = padding
            .as_array()
            .ok_or_else(|| anyhow!("padding_scheme must be a string list"))?;
        let lines = lines
            .iter()
            .map(|v| {
                v.as_str()
                    .ok_or_else(|| anyhow!("padding_scheme entries must be text"))
            })
            .collect::<Result<Vec<_>>>()?;
        out.insert("padding-scheme".into(), Value::from(lines.join("\n")));
    }
    // These parameters control client resource usage, not the server protocol.
    // Refuse non-default values until the pool can honor them.
    for (key, default) in [
        ("idle_session_check_interval", Value::from("30s")),
        ("idle_session_timeout", Value::from("30s")),
        ("min_idle_session", Value::from(0)),
    ] {
        if map.get(key).is_some_and(|v| *v != default) {
            bail!("non-default sing-box {key} is not supported");
        }
    }
    if let Some(encoding) = map.get("packet_encoding") {
        if encoding != "xudp" && encoding != "packetaddr" {
            bail!("unsupported sing-box packet_encoding");
        }
        // VLESS uses XUDP (command Mux), including for Vision users. Other
        // explicitly requested encodings must not silently change framing.
        if !matches!(kind, "vless" | "vmess") || encoding != "xudp" {
            bail!("sing-box packet_encoding is not implemented for {kind}");
        }
        out.insert("packet-encoding".into(), encoding.clone());
    }
    if let Some(obfs) = map.get("obfs") {
        if kind == "hysteria2" {
            let obfs = object(obfs, "obfs")?;
            keys(obfs, &["type", "password"], "obfs")?;
            copy(
                obfs,
                &mut out,
                &[("type", "obfs"), ("password", "obfs-password")],
            );
        } else {
            out.insert("obfs".into(), obfs.clone());
        }
    }
    if let Some(opts) = map.get("plugin_opts") {
        let raw = opts
            .as_str()
            .ok_or_else(|| anyhow!("plugin_opts must be text"))?;
        let values: Map<String, Value> = raw
            .split(';')
            .filter(|p| !p.is_empty())
            .map(|part| {
                let (key, value) = part.split_once('=').unwrap_or((part, "true"));
                (key.to_string(), Value::from(value))
            })
            .collect();
        out.insert("plugin-opts".into(), Value::Object(values));
    }
    if let Some(tls) = map.get("tls") {
        let tls = object(tls, "tls")?;
        keys(
            tls,
            &[
                "enabled",
                "server_name",
                "insecure",
                "alpn",
                "utls",
                "reality",
            ],
            "TLS",
        )?;
        for key in ["enabled", "insecure"] {
            if tls.get(key).is_some_and(|value| !value.is_boolean()) {
                bail!("sing-box TLS {key} must be boolean");
            }
        }
        if matches!(kind, "anytls" | "trojan" | "hysteria" | "hysteria2" | "tuic")
            && tls.get("enabled") == Some(&Value::Bool(false))
        {
            bail!("{kind} requires TLS");
        }
        // Disabled TLS suboptions have no effect in the source configuration.
        if tls.get("enabled") == Some(&Value::Bool(false)) {
            out.insert("tls".into(), false.into());
        } else {
            copy(
                tls,
                &mut out,
                &[
                    ("enabled", "tls"),
                    ("server_name", "sni"),
                    ("insecure", "skip-cert-verify"),
                    ("alpn", "alpn"),
                ],
            );
            // QUIC protocols always use TLS; their Clash form has no `tls` switch.
            if matches!(kind, "hysteria" | "hysteria2" | "tuic") { out.remove("tls"); }
            if let Some(reality) = tls.get("reality") {
                let reality = object(reality, "reality")?;
                keys(reality, &["enabled", "public_key", "short_id"], "REALITY")?;
                if reality.get("enabled").is_some_and(|value| !value.is_boolean()) {
                    bail!("sing-box REALITY enabled must be boolean");
                }
                if reality.get("enabled") == Some(&Value::Bool(true)) {
                    if kind != "vless" {
                        bail!("REALITY is supported only for VLESS");
                    }
                    let mut opts = Map::new();
                    copy(
                        reality,
                        &mut opts,
                        &[("public_key", "public-key"), ("short_id", "short-id")],
                    );
                    out.insert("reality-opts".into(), Value::Object(opts));
                }
            }
            if let Some(utls) = tls.get("utls") {
                let utls = object(utls, "utls")?;
                keys(utls, &["enabled", "fingerprint"], "uTLS")?;
                if utls.get("enabled").is_some_and(|value| !value.is_boolean()) {
                    bail!("sing-box uTLS enabled must be boolean");
                }
                if utls.get("enabled") == Some(&Value::Bool(true)) {
                    let fingerprint = utls
                        .get("fingerprint")
                        .and_then(Value::as_str)
                        .unwrap_or("chrome");
                    if fingerprint != "chrome" {
                        bail!("only the Chrome-like TLS profile is supported");
                    }
                    if matches!(kind, "anytls" | "vless" | "vmess" | "trojan") {
                        out.insert("client-fingerprint".into(), fingerprint.into());
                    } else {
                        bail!("uTLS for {kind} is not implemented");
                    }
                }
            }
        }
    }
    if let Some(transport) = map.get("transport") {
        let transport = object(transport, "transport")?;
        let kind = transport
            .get("type")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow!("transport needs type"))?;
        let allowed: &[&str] = match kind {
            "ws" => &["type", "path", "headers", "max_early_data", "early_data_header_name"],
            "httpupgrade" => &["type", "path", "headers", "host"],
            "grpc" => &["type", "service_name"],
            _ => bail!("unsupported sing-box transport {kind:?}"),
        };
        keys(transport, allowed, "transport")?;
        if transport.get("max_early_data").is_some_and(|value| value.as_u64() != Some(0)) {
            bail!("sing-box WebSocket early data is not implemented");
        }
        if transport.get("early_data_header_name").is_some_and(|value| value.as_str().is_none()) {
            bail!("early_data_header_name must be text");
        }
        out.insert("network".into(), kind.into());
        let mut opts = Map::new();
        match kind {
            "ws" | "httpupgrade" => {
                copy(
                    transport,
                    &mut opts,
                    &[("path", "path"), ("headers", "headers")],
                );
                if let Some(host) = transport.get("host") {
                    let host = host.as_str().ok_or_else(|| anyhow!("HTTPUpgrade host must be text"))?;
                    let headers = opts.entry("headers").or_insert_with(|| Value::Object(Map::new()));
                    let headers = headers.as_object_mut().ok_or_else(|| anyhow!("transport headers must be an object"))?;
                    headers.retain(|key, _| !key.eq_ignore_ascii_case("host"));
                    headers.insert("Host".into(), host.into());
                }
                if kind == "httpupgrade" {
                    out.insert("network".into(), "ws".into());
                    opts.insert("v2ray-http-upgrade".into(), true.into());
                }
                out.insert("ws-opts".into(), Value::Object(opts));
            }
            "grpc" => {
                copy(
                    transport,
                    &mut opts,
                    &[("service_name", "grpc-service-name")],
                );
                out.insert("grpc-opts".into(), Value::Object(opts));
            }
            _ => bail!("unsupported sing-box transport {kind:?}"),
        }
    }
    Ok(serde_norway::to_value(out)?)
}

pub fn parse_with_metadata(
    text: &str,
    local_source: bool,
) -> Result<(crate::yaml_nodes::Nodes, Vec<crate::subscription::SkippedNode>, Vec<String>)> {
    let doc: Value = serde_json::from_str(text)?;
    let items = |key: &str| {
        doc.get(key).map_or(Ok(&[][..]), |item| {
            item.as_array()
                .map(Vec::as_slice)
                .ok_or_else(|| anyhow!("sing-box {key} must be a list"))
        })
    };
    let outbounds = items("outbounds")?;
    let endpoints = items("endpoints")?;
    let (mut nodes, mut skipped, mut notices) = (Vec::new(), Vec::new(), Vec::new());
    for item in outbounds.iter().chain(endpoints) {
        if matches!(
            item.get("type").and_then(Value::as_str),
            Some("selector" | "urltest" | "direct" | "block" | "dns")
        ) {
            continue;
        }
        match node(item).and_then(|yaml| crate::yaml_nodes::proxy(&yaml)) {
            Ok((name, proxy)) => {
                let endpoint = proxy.endpoint();
                if crate::subscription::is_metadata(
                    &name,
                    &endpoint.host_str(),
                    endpoint.port,
                    local_source,
                ) {
                    notices.push(name);
                } else {
                    nodes.push((name, proxy));
                }
            }
            Err(error) => {
                let name = item.get("tag").and_then(Value::as_str).map_or_else(|| format!("node {}", nodes.len() + skipped.len() + 1), str::to_string);
                skipped.push(crate::subscription::SkippedNode::from_error(name, &error));
            }
        }
    }
    Ok((nodes, skipped, notices))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn anytls_padding_and_tls_survive_native_roundtrip() {
        let doc = serde_json::json!({"outbounds": [
            {"type":"selector","tag":"Proxy","outbounds":["Test"]},
            {"type":"anytls","tag":"Test","server":"test.example","server_port":443,"password":"secret",
             "padding_scheme":["stop=2","0=12-12","1=100-200"],"tls":{"enabled":true,"server_name":"tls.example","utls":{"enabled":true,"fingerprint":"chrome"}}},
            {"type":"direct","tag":"direct"}
        ]});
        let (nodes, skipped, _) = parse_with_metadata(&doc.to_string(), false).unwrap();
        assert!(skipped.is_empty(), "{skipped:?}");
        assert_eq!(nodes.len(), 1);
        let (name, proxy) = &nodes[0];
        let (_, roundtrip) = crate::config::parse_proxy(&proxy.to_line(name)).unwrap();
        assert_eq!(format!("{proxy:?}"), format!("{roundtrip:?}"));
    }

    #[test]
    fn hysteria_port_hopping_and_ssh_host_keys_are_translated() {
        use russh::keys::ssh_key::{public::{Ed25519PublicKey, KeyData}, HashAlg, PublicKey};
        let key = PublicKey::new(KeyData::Ed25519(Ed25519PublicKey([7; 32])), "");
        let doc = serde_json::json!({"outbounds": [
            {"type":"hysteria2","tag":"Hop","server":"h.example","server_port":443,"password":"p",
             "server_ports":["20000:20002","30000"],"hop_interval":"1m15s","tls":{"enabled":true}},
            {"type":"ssh","tag":"Pinned","server":"s.example","server_port":22,"user":"u","password":"p","host_key":[key.to_openssh().unwrap()]},
            {"type":"ssh","tag":"Two","server":"s.example","server_port":22,"user":"u","password":"p","host_key":[key.to_openssh().unwrap(), key.to_openssh().unwrap()]}
        ]});
        let (nodes, skipped, _) = parse_with_metadata(&doc.to_string(), false).unwrap();
        let line = |name: &str| nodes.iter().find(|(n, _)| n == name).map(|(n, p)| p.to_line(n)).unwrap();
        assert!(line("Hop").contains("20000-20002") && line("Hop").contains("30000"), "{}", line("Hop"));
        assert!(matches!(&nodes.iter().find(|(n, _)| n == "Hop").unwrap().1, crate::config::ProxyDef::Hysteria2 { hop_interval: Some(75), .. }));
        assert!(line("Pinned").contains(&key.fingerprint(HashAlg::Sha256).to_string()), "the pin survives: {}", line("Pinned"));
        assert!(skipped.iter().any(|s| s.name == "Two"), "a key list that cannot be pinned is refused: {skipped:?}");
    }

    #[test]
    fn unsupported_tls_and_node_options_are_reported_without_credentials() {
        for extra in [
            serde_json::json!({"multiplex":{"enabled":true}}),
            serde_json::json!({"tls":{"enabled":true,"ech":{"enabled":true}}}),
        ] {
            let mut node = serde_json::json!({"type":"anytls","tag":"Test","server":"test.example","server_port":443,"password":"do-not-print"});
            node.as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            let (nodes, skipped, _) =
                parse_with_metadata(&serde_json::json!({"outbounds":[node]}).to_string(), false)
                    .unwrap();
            assert!(nodes.is_empty());
            assert_eq!(skipped.len(), 1);
            assert!(!skipped[0].contains("do-not-print"));
        }
    }

    #[test]
    fn http_upgrade_keeps_authentication_headers_when_host_is_separate() {
        let source = serde_json::json!({"outbounds": [{
            "type": "trojan", "tag": "Upgrade", "server": "proxy.example", "server_port": 443,
            "password": "fixture", "tls": {"enabled": true},
            "transport": {"type": "httpupgrade", "path": "/upgrade", "host": "cdn.example",
                "headers": {"Authorization": "Bearer fixture", "X-Client": "import", "host": "old.example"}}
        }]});
        let (nodes, skipped, _) = parse_with_metadata(&source.to_string(), false).unwrap();
        assert!(skipped.is_empty(), "{skipped:?}");
        let (_, roundtrip) = crate::config::parse_proxy(&nodes[0].1.to_line("Upgrade")).unwrap();
        let crate::config::ProxyDef::Trojan { layer: Some(crate::transport::Layer::HttpUpgrade(ws)), .. } = roundtrip else { panic!() };
        assert_eq!(ws.host.as_deref(), Some("cdn.example"));
        assert_eq!(ws.headers, [("Authorization".into(), "Bearer fixture".into()), ("X-Client".into(), "import".into())]);
    }

    #[test]
    fn inactive_common_options_and_tcp_only_policy_roundtrip_across_protocols() {
        for protocol in ["shadowsocks", "trojan", "vmess", "vless", "anytls", "hysteria2", "tuic"] {
            let mut outbound = serde_json::json!({"type": protocol, "tag": "Node", "server": "proxy.example",
                "server_port": 443, "tcp_fast_open": false, "tcp_multi_path": false, "routing_mark": 0,
                "domain_strategy": "as_is", "bind_interface": "", "detour": "", "udp_fragment": false,
                "multiplex": {"enabled": false, "protocol": "h2mux"}});
            let fields = outbound.as_object_mut().unwrap();
            match protocol {
                "shadowsocks" => { fields.insert("method".into(), "aes-256-gcm".into()); fields.insert("password".into(), "fixture".into()); }
                "vmess" | "vless" | "tuic" => {
                    fields.insert("uuid".into(), "11111111-1111-1111-1111-111111111111".into());
                    if protocol == "tuic" { fields.insert("password".into(), "fixture".into()); }
                    else { fields.insert("packet_encoding".into(), "xudp".into()); }
                }
                _ => { fields.insert("password".into(), "fixture".into()); }
            }
            if matches!(protocol, "shadowsocks" | "trojan" | "vmess" | "vless" | "anytls") {
                fields.insert("network".into(), "tcp".into());
            }
            let (nodes, skipped, _) = parse_with_metadata(&serde_json::json!({"outbounds": [outbound]}).to_string(), false).unwrap();
            assert!(skipped.is_empty(), "{protocol}: {skipped:?}");
            assert_eq!(nodes.len(), 1);
            let (name, proxy) = &nodes[0];
            let (_, roundtrip) = crate::config::parse_proxy(&proxy.to_line(name)).unwrap();
            assert_eq!(proxy.udp_enabled(), roundtrip.udp_enabled());
            if matches!(protocol, "shadowsocks" | "trojan" | "vmess" | "vless" | "anytls") {
                assert!(!roundtrip.udp_enabled(), "{protocol}");
            }
        }
    }

    #[test]
    fn active_dial_settings_and_wrong_transport_fields_are_rejected() {
        for extra in [
            serde_json::json!({"tcp_multi_path": true}),
            serde_json::json!({"routing_mark": 42}),
            serde_json::json!({"multiplex": {"enabled": true}}),
            serde_json::json!({"multiplex": false}),
            serde_json::json!({"transport": {"type": "grpc", "path": "/ignored"}}),
            serde_json::json!({"transport": {"type": "ws", "max_early_data": 2048}}),
            serde_json::json!({"tls": {"enabled": true, "utls": {"enabled": "true"}}}),
        ] {
            let mut outbound = serde_json::json!({"type": "trojan", "tag": "Node", "server": "proxy.example",
                "server_port": 443, "password": "do-not-print"});
            outbound.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
            let (nodes, errors, _) = parse_with_metadata(&serde_json::json!({"outbounds": [outbound]}).to_string(), false).unwrap();
            assert!(nodes.is_empty());
            assert_eq!(errors.len(), 1);
            assert!(!errors[0].contains("do-not-print"));
        }
    }
}
