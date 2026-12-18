//! YAML subscriptions: the `proxies:` list, mapped onto Sluice's proxy types.

use base64::Engine as _;
use anyhow::{anyhow, bail, Result};
use serde_norway::Value;
use std::collections::{HashMap, HashSet};

use crate::config::ProxyDef;
use crate::transport::{Layer, WsOpts, XhttpMode, XhttpOpts};

/// Whether `text` looks like a Clash YAML config: a top-level `proxies:` key, or the
/// groups or providers of a profile whose nodes all come from providers.
pub fn looks_like(text: &str) -> bool {
    text.lines().any(|l| ["proxies:", "proxy-groups:", "proxy-providers:"].iter().any(|key| {
        l.strip_prefix(key).is_some_and(|rest| rest.is_empty() || rest.starts_with([' ', '\t', '#']))
    }))
}

/// Parses a YAML profile with `<<: *anchor` merge keys applied, as Clash does.
pub(crate) fn load(text: &str) -> Result<Value> {
    let mut doc: Value = serde_norway::from_str(text).map_err(|e| anyhow!("YAML: {e}"))?;
    doc.apply_merge().map_err(|e| anyhow!("YAML merge: {e}"))?;
    Ok(doc)
}

fn s(v: &Value, key: &str) -> Option<String> {
    match v.get(key)? {
        Value::String(x) => Some(x.clone()).filter(|x| !x.is_empty()),
        Value::Number(n) => Some(n.to_string()),
        Value::Bool(b) => Some(b.to_string()),
        _ => None,
    }
}

fn flag(v: &Value, key: &str) -> bool {
    matches!(v.get(key), Some(Value::Bool(true))) || s(v, key).is_some_and(|x| x == "true" || x == "1")
}

fn explicitly_disabled(v: &Value) -> bool {
    matches!(v, Value::Bool(false)) || v.as_u64() == Some(0) || matches!(v.as_str(), Some("false" | "0"))
}

/// Clash exporters may write inactive options explicitly on every node.
fn is_default_option(kind: &str, key: &str, value: &Value) -> bool {
    match key {
        "tfo" | "mptcp" => explicitly_disabled(value),
        "smux" => value.as_mapping().is_some()
            && value.get("enabled").is_none_or(explicitly_disabled),
        "interface-name" | "dialer-proxy" => value.as_str() == Some(""),
        // SO_MARK exists only on Linux; mihomo on macOS sets nothing for it either.
        "routing-mark" => true,
        "ip-version" => matches!(value.as_str(), Some("" | "dual")),
        "udp-over-tcp" if kind == "ss" => explicitly_disabled(value),
        "global-padding" | "authenticated-length" if kind == "vmess" => explicitly_disabled(value),
        "packet-encoding" if matches!(kind, "vmess" | "vless") => value.as_str() == Some("xudp"),
        "encryption" if kind == "vless" => matches!(value.as_str(), Some("" | "none")),
        "protocol" if kind == "hysteria" => matches!(value.as_str(), Some("" | "udp")),
        // mihomo reads it only for Snell v6, which Sluice does not speak; empty means unset.
        "userkey" if kind == "snell" => matches!(value.as_str(), Some("")),
        _ => false,
    }
}

/// Options that only tune performance. Leaving them out keeps the node's
/// encryption, TLS, transport and routing as written, so the node is kept and
/// the option is reported as degraded rather than dropping the node.
fn is_degradable_option(kind: &str, key: &str, value: &Value) -> bool {
    match key {
        "tfo" | "mptcp" | "fast-open" => true,
        "ip-version" => matches!(value.as_str(), Some("ipv4-prefer" | "ipv6-prefer")),
        "recv-window-conn" | "recv-window" | "disable_mtu_discovery" | "disable-mtu-discovery" => kind == "hysteria",
        "reduce-rtt" | "max-udp-relay-packet-size" | "max-open-streams" => kind == "tuic",
        _ => false,
    }
}

/// The keys Sluice reads inside each option map.
const NESTED: &[(&str, &[&str])] = &[
    ("ws-opts", &["path", "headers", "v2ray-http-upgrade", "max-early-data", "early-data-header-name"]),
    ("grpc-opts", &["grpc-service-name"]),
    ("h2-opts", &["path", "host"]),
    ("http-opts", &["method", "path", "headers"]),
    ("xhttp-opts", &["path", "host", "mode", "x-padding-bytes", "max-receive-buffer-per-stream"]),
    ("reality-opts", &["public-key", "short-id", "support-x25519mlkem768"]),
    ("obfs-opts", &["mode", "host"]),
    ("smux", &["enabled", "protocol", "padding", "only-tcp", "max-connections", "min-streams", "max-streams", "statistic", "brutal-opts"]),
];

/// Nested options in the same performance-only category, as `parent.key`: read, not used.
const DEGRADABLE_NESTED: &[(&str, &str)] = &[
    ("smux", "max-connections"), ("smux", "min-streams"), ("smux", "max-streams"), ("smux", "statistic"),
    ("ws-opts", "max-early-data"), ("ws-opts", "early-data-header-name"),
    ("reality-opts", "support-x25519mlkem768"),
    // HTTP/2 receive window per stream: buffer tuning only.
    ("xhttp-opts", "max-receive-buffer-per-stream"),
];

fn specific_options(kind: &str) -> Option<&'static [&'static str]> {
    Some(match kind {
        "ss" => &["cipher", "password", "plugin", "plugin-opts", "client-fingerprint", "smux"],
        "ssr" => &["cipher", "password", "protocol", "protocol-param", "obfs", "obfs-param"],
        "trojan" => &["password", "tls", "sni", "servername", "skip-cert-verify", "network", "ws-opts", "ws-path", "ws-headers", "grpc-opts", "xhttp-opts", "h2-opts", "alpn", "client-fingerprint", "smux"],
        "vmess" => &["uuid", "alterId", "cipher", "tls", "sni", "servername", "skip-cert-verify", "network", "ws-opts", "ws-path", "ws-headers", "grpc-opts", "xhttp-opts", "h2-opts", "http-opts", "alpn", "client-fingerprint", "smux"],
        "vless" => &["uuid", "flow", "tls", "sni", "servername", "skip-cert-verify", "reality-opts", "network", "ws-opts", "ws-path", "ws-headers", "grpc-opts", "xhttp-opts", "h2-opts", "alpn", "client-fingerprint", "smux"],
        "anytls" => &["password", "tls", "sni", "servername", "skip-cert-verify", "tfo", "alpn", "client-fingerprint", "padding-scheme"],
        "hysteria2" => &["password", "sni", "servername", "skip-cert-verify", "obfs", "obfs-password", "ports", "hop-interval", "up", "down"],
        "hysteria" => &["auth-str", "auth_str", "auth", "obfs", "alpn", "up", "down", "sni", "servername", "skip-cert-verify", "ports", "hop-interval"],
        // `multiplexing`, `handshake-mode` and `traffic-pattern` only shape how sessions are
        // shared and padded; the server accepts this client without them.
        "mieru" => &["username", "password", "transport", "port-range", "multiplexing", "handshake-mode", "traffic-pattern"],
        "juicity" => &["uuid", "password", "sni", "servername", "skip-cert-verify", "congestion-controller", "congestion-control", "congestion_control", "pinned-certchain-sha256", "pinned_certchain_sha256"],
        "tuic" => &["uuid", "password", "sni", "servername", "skip-cert-verify", "udp-relay-mode", "congestion-controller", "congestion-control", "alpn", "disable-sni", "heartbeat-interval", "request-timeout"],
        "wireguard" => &["private-key", "public-key", "pre-shared-key", "mtu", "keepalive", "persistent-keepalive", "ip", "ipv6", "reserved", "allowed-ips", "local-address"],
        "snell" => &["psk", "version", "reuse", "udp-port", "obfs-opts"],
        "ssh" => &["username", "password", "private-key", "host-key", "known-hosts"],
        "trusttunnel" | "trust-tunnel" => &["username", "password", "sni", "servername", "skip-cert-verify", "http-version"],
        "masque" => &["username", "password", "sni", "servername", "skip-cert-verify", "http-version", "path", "mtu", "local-address", "ip", "ipv6", "client-cert", "client-key", "ca-cert"],
        "socks5" | "http" | "https" | "http2" => &["username", "password", "tls", "sni", "servername", "skip-cert-verify", "alpn", "client-fingerprint"],
        "direct" => &["interface-name"],
        _ => return None,
    })
}

/// Top-level option keys of a node that would change its behaviour if dropped.
fn unsupported_options(kind: &str, v: &Value) -> Result<Vec<String>> {
    let specific = specific_options(kind).ok_or_else(|| anyhow!("{kind} not supported"))?;
    let mut unsupported = Vec::new();
    for (key, value) in v.as_mapping().ok_or_else(|| anyhow!("node must be a mapping"))? {
        let key = key.as_str().ok_or_else(|| anyhow!("node option keys must be text"))?;
        // `dialer-proxy` becomes a relay chain around the node (see `dialer_chains`).
        if !matches!(key, "name" | "type" | "server" | "port" | "udp" | "dialer-proxy") && !specific.contains(&key)
            && !is_default_option(kind, key, value) && !is_degradable_option(kind, key, value) {
            unsupported.push(key.to_string());
        }
    }
    Ok(unsupported)
}

/// `(node, dialer)` for each `proxies:` entry with a `dialer-proxy`: the node is reached
/// through that policy first.
pub(crate) fn dialer_chains(doc: &Value) -> Vec<(String, String)> {
    doc.get("proxies").and_then(Value::as_sequence).map(|items| items.iter().filter_map(|item| {
        Some((s(item, "name")?, s(item, "dialer-proxy")?))
    }).collect()).unwrap_or_default()
}

fn need(v: &Value, key: &str) -> Result<String> {
    s(v, key).ok_or_else(|| anyhow!("missing {key}"))
}

/// `network: ws` (`ws-opts: {path, headers: {Host}}`) or `network: grpc`
/// (`grpc-opts: {grpc-service-name}`) or `network: xhttp` (`xhttp-opts: {path, host, mode}`).
fn transport(v: &Value) -> Result<Option<Layer>> {
    match s(v, "network").as_deref() {
        None | Some("tcp") => Ok(None),
        Some("ws") => {
            let opts = v.get("ws-opts");
            let modern_path = opts.and_then(|o| s(o, "path"));
            let legacy_path = s(v, "ws-path");
            if modern_path.is_some() && legacy_path.is_some() && modern_path != legacy_path {
                bail!("conflicting WebSocket paths in ws-opts and ws-path");
            }
            let path = modern_path.or(legacy_path).unwrap_or_else(|| "/".into());
            let modern_headers = opts.and_then(|o| o.get("headers"));
            let legacy_headers = v.get("ws-headers");
            if modern_headers.is_some() && legacy_headers.is_some() && modern_headers != legacy_headers {
                bail!("conflicting WebSocket headers in ws-opts and ws-headers");
            }
            let headers_value = modern_headers.or(legacy_headers);
            // Host in any spelling (`HOST` too): `Host` first, then `host`, then any other
            // spelling; empty values do not count.
            let mut host: Option<(u8, String)> = None;
            let mut headers = Vec::new();
            if let Some(map) = headers_value {
                for (key, value) in map.as_mapping().ok_or_else(|| anyhow!("WS headers must be a mapping"))? {
                    let key = key.as_str().ok_or_else(|| anyhow!("WS header name must be text"))?;
                    if key.eq_ignore_ascii_case("host") {
                        let value = value.as_str().ok_or_else(|| anyhow!("WS header value must be text"))?;
                        let rank = match key { "Host" => 0, "host" => 1, _ => 2 };
                        if !value.is_empty() && host.as_ref().is_none_or(|(r, _)| rank < *r) { host = Some((rank, value.to_string())); }
                        continue;
                    }
                    let value = value.as_str().ok_or_else(|| anyhow!("WS header value must be text"))?;
                    http::header::HeaderName::from_bytes(key.as_bytes()).map_err(|_| anyhow!("invalid WS header name"))?;
                    http::header::HeaderValue::from_str(value).map_err(|_| anyhow!("invalid WS header value"))?;
                    if value.contains('|') { bail!("WS header values containing | cannot be represented in ws-headers"); }
                    headers.push((key.into(), value.into()));
                }
            }
            let opts_ws = WsOpts { path, host: host.map(|(_, h)| h), headers };
            // YAML profiles mark Xray's httpupgrade as a ws variant.
            if opts.is_some_and(|o| flag(o, "v2ray-http-upgrade")) {
                return Ok(Some(Layer::HttpUpgrade(opts_ws)));
            }
            Ok(Some(Layer::Ws(opts_ws)))
        }
        // `network: http` is TCP with an HTTP/1.1 head in front (V2Ray's `http` header),
        // not HTTP/2. Paths and Host values are lists; the first of each is used.
        Some("http") => {
            let opts = v.get("http-opts");
            let first = |key: &str| -> Option<String> {
                let value = opts?.get(key)?;
                value.as_sequence().and_then(|l| l.first()).and_then(Value::as_str).or(value.as_str()).map(str::to_string)
            };
            if let Some(method) = opts.and_then(|o| s(o, "method")) {
                if !method.eq_ignore_ascii_case("GET") { bail!("http-opts method {method:?} not supported (only GET)"); }
            }
            let mut opts_http = WsOpts { path: first("path").unwrap_or_else(|| "/".into()), ..Default::default() };
            if let Some(headers) = opts.and_then(|o| o.get("headers")) {
                for (key, value) in headers.as_mapping().ok_or_else(|| anyhow!("http-opts headers must be a mapping"))? {
                    let key = key.as_str().ok_or_else(|| anyhow!("HTTP header name must be text"))?;
                    let value = value.as_sequence().and_then(|l| l.first()).and_then(Value::as_str).or(value.as_str())
                        .ok_or_else(|| anyhow!("HTTP header value must be text"))?;
                    if value.contains('|') { bail!("HTTP header values containing | cannot be represented"); }
                    http::header::HeaderName::from_bytes(key.as_bytes()).map_err(|_| anyhow!("invalid HTTP header name"))?;
                    http::header::HeaderValue::from_str(value).map_err(|_| anyhow!("invalid HTTP header value"))?;
                    if key.eq_ignore_ascii_case("host") { opts_http.host = Some(value.into()); } else { opts_http.headers.push((key.into(), value.into())); }
                }
            }
            Ok(Some(Layer::HttpHeader(opts_http)))
        }
        Some("h2") => {
            let opts = v.get("h2-opts");
            if opts.is_some_and(|o| !o.is_null() && !o.is_mapping()) { bail!("h2-opts must be a mapping"); }
            let path = match opts.and_then(|o| o.get("path")) {
                None => "/".to_string(),
                Some(value) => value.as_str().ok_or_else(|| anyhow!("h2-opts path must be text"))?.to_string(),
            };
            let hosts = match opts.and_then(|o| o.get("host")) {
                None => Vec::new(),
                Some(value) => match value.as_sequence() {
                    Some(list) => list.iter().map(|h| h.as_str().map(str::to_string).ok_or_else(|| anyhow!("h2-opts host must be text"))).collect::<Result<_>>()?,
                    None => vec![value.as_str().ok_or_else(|| anyhow!("h2-opts host must be text"))?.to_string()],
                },
            };
            if hosts.iter().any(|h| h.contains(['|', ',', '"'])) { bail!("h2-opts host contains | , or \""); }
            Ok(Some(Layer::H2(crate::transport::H2Opts { path, hosts })))
        }
        Some("grpc") => Ok(Some(Layer::Grpc {
            service: v.get("grpc-opts").and_then(|o| s(o, "grpc-service-name")).unwrap_or_default(),
        })),
        Some("xhttp") => {
            let opts = v.get("xhttp-opts");
            let get = |k: &str| opts.and_then(|o| s(o, k));
            let mut x = XhttpOpts { path: get("path").unwrap_or_else(|| "/".into()), host: get("host"), ..Default::default() };
            x.mode = XhttpMode::parse(&get("mode").unwrap_or_default())?;
            if let Some(p) = get("x-padding-bytes") {
                x.padding = XhttpOpts::parse_padding(&p)?;
            }
            Ok(Some(Layer::Xhttp(x)))
        }
        Some(other) => bail!("transport {other:?} not supported yet"),
    }
}

/// mihomo's `smux: {enabled, protocol, padding, only-tcp, …}`. The connection-count and
/// statistics options only tune how sessions are shared and are left out; Brutal needs a
/// Linux kernel module on both ends and is refused.
fn smux(v: &Value) -> Result<Option<crate::proxy::singmux::MuxOptions>> {
    let Some(value) = v.get("smux") else { return Ok(None) };
    if value.as_mapping().is_none() { bail!("smux must be a mapping") }
    if !flag(value, "enabled") { return Ok(None); }
    if value.get("brutal-opts").is_some_and(|b| flag(b, "enabled")) { bail!("smux brutal-opts not supported"); }
    Ok(Some(crate::proxy::singmux::MuxOptions {
        protocol: crate::proxy::singmux::Protocol::parse(&s(value, "protocol").unwrap_or_default())?,
        padding: flag(value, "padding"),
        only_tcp: flag(value, "only-tcp"),
    }))
}

/// `plugin-opts: {mode: tls, host: x, tls: true}` as SIP003 `mode=tls;host=x;tls`.
fn plugin_opts(v: &Value) -> String {
    let Some(map) = v.get("plugin-opts").and_then(Value::as_mapping) else { return String::new() };
    let opts = map.iter().filter_map(|(k, val)| {
        let k = k.as_str()?;
        match val {
            Value::Bool(true) => Some(k.to_string()),
            // Explicit, so options that default on (v2ray-plugin `mux`) can be turned off.
            Value::Bool(false) => Some(format!("{k}=false")),
            Value::String(x) => Some(format!("{k}={x}")),
            Value::Number(n) => Some(format!("{k}={n}")),
            _ => None,
        }
    });
    opts.collect::<Vec<_>>().join(";")
}

/// One protocol option policy for subscriptions and complete-profile imports.
/// Never accept an encryption, TLS, routing or transport setting then drop it.
pub(crate) fn validate_options(v: &Value) -> Result<()> {
    let kind = need(v, "type")?;
    let unsupported: Vec<String> = unsupported_options(&kind, v)?.iter().map(|key| format!("{key:?}")).collect();
    match unsupported.as_slice() {
        [] => {}
        [key] => bail!("unsupported YAML {kind} node option {key}"),
        _ => bail!("unsupported YAML {kind} node options {}", unsupported.join(", ")),
    }
    if kind == "ss" {
        // An unsupported plugin is the reason, not the fingerprint that comes with it.
        if let Some(name) = s(v, "plugin").filter(|p| !p.trim().is_empty()) {
            if let Err(error) = crate::proxy::obfs::SsPlugin::parse(&name, &plugin_opts(v)) {
                let text = format!("{error:#}");
                // Name the plugin, so the report says what the node needs.
                if crate::subscription::names_word(&text, &name) { return Err(error); }
                bail!("ss plugin {name}: {text}");
            }
        }
        if let Some(fingerprint) = v.get("client-fingerprint").filter(|value| !value.is_null()) {
            let fingerprint = fingerprint.as_str().ok_or_else(|| anyhow!("ss client-fingerprint must be text"))?;
            // Mihomo does not use this field for plain SS, simple-obfs, or v2ray-plugin.
            if !fingerprint.is_empty() && !matches!(s(v, "plugin").as_deref().map(str::trim),
                None | Some("" | "obfs" | "obfs-local" | "simple-obfs" | "v2ray-plugin")) {
                bail!("ss client-fingerprint is not supported with this plugin");
            }
        }
    }
    for key in ["tls", "skip-cert-verify", "tfo", "udp"] {
        if let Some(value) = v.get(key) {
            if !matches!(s(v, key).as_deref(), Some("true" | "false" | "1" | "0")) || value.is_null() {
                bail!("{key} must be true or false");
            }
        }
    }
    if matches!(kind.as_str(), "anytls" | "trojan") && v.get("tls").is_some() && !flag(v, "tls") { bail!("{kind} requires TLS"); }
    if flag(v, "udp") && matches!(kind.as_str(), "http" | "https" | "http2" | "ssh") {
        bail!("{kind} does not support UDP");
    }
    if kind == "vless" && v.get("reality-opts").is_some() {
        if let Some(fp) = s(v, "client-fingerprint").filter(|s| !s.is_empty() && s != "none") {
            if fp != "chrome" || v.get("reality-opts").is_none() { bail!("VLESS client-fingerprint is only supported by the Chrome-like REALITY handshake"); }
        }
    }
    for (name, allowed) in NESTED {
        if let Some(options) = v.get(*name).filter(|o| !o.is_null()) {
            for key in options.as_mapping().ok_or_else(|| anyhow!("{name} must be a mapping"))?.keys() {
                let key = key.as_str().unwrap_or_default();
                if !allowed.contains(&key) { bail!("unsupported YAML node option {name}.{key}"); }
            }
        }
    }
    Ok(())
}

pub(crate) fn validate_wireguard_routes(value: &Value) -> Result<()> {
    let list = value.as_sequence().ok_or_else(|| anyhow!("WireGuard allowed IPs must be a list"))?;
    if !list.is_empty() && list.iter().any(|entry| !matches!(entry.as_str(), Some("0.0.0.0/0" | "::/0"))) {
        bail!("WireGuard selective allowed IPs require a separate destination rule");
    }
    Ok(())
}

pub(crate) fn proxy(v: &Value) -> Result<(String, ProxyDef)> {
    let name = need(v, "name")?;
    if s(v, "type").as_deref() == Some("direct") {
        // A named direct exit, optionally bound to one interface.
        validate_options(v)?;
        let mut params = std::collections::HashMap::new();
        if let Some(interface) = s(v, "interface-name") { params.insert("interface".to_string(), interface); }
        let def = ProxyDef::Direct(crate::direct::Config::parse(&mut params)?);
        return Ok((name, if v.get("udp").is_some_and(explicitly_disabled) { ProxyDef::UdpDisabled(Box::new(def)) } else { def }));
    }
    let server = need(v, "server")?;
    // mieru may name only a `port-range`.
    let port: u16 = match s(v, "port") {
        None if s(v, "type").as_deref() == Some("mieru") && s(v, "port-range").is_some() => 0,
        _ => need(v, "port")?.parse().map_err(|_| anyhow!("bad port"))?,
    };
    validate_options(v)?;
    let sni = s(v, "servername").or_else(|| s(v, "sni"));
    let skip = flag(v, "skip-cert-verify");
    let def = match need(v, "type")?.as_str() {
        kind @ ("tuic" | "juicity" | "mieru" | "wireguard" | "snell" | "ssh" | "trusttunnel" | "trust-tunnel" | "masque") => {
            let mut params = std::collections::HashMap::new();
            let keys: &[&str] = match kind {
                "tuic" => &["uuid", "password", "sni", "skip-cert-verify", "udp-relay-mode", "congestion-controller", "congestion-control", "disable-sni", "heartbeat-interval", "request-timeout"],
                "juicity" => &["uuid", "password", "skip-cert-verify", "congestion-controller", "pinned-certchain-sha256"],
                "mieru" => &["username", "password", "transport", "port-range"],
                "wireguard" => &["private-key", "public-key", "pre-shared-key", "mtu", "keepalive", "local-address"],
                "snell" => &["psk", "version", "reuse", "udp-port"],
                "ssh" => &["username", "password", "private-key", "host-key", "known-hosts"],
                _ => &["username", "password", "sni", "skip-cert-verify", "path", "mtu", "http-version", "local-address", "client-cert", "client-key", "ca-cert"],
            };
            for key in keys { if let Some(value) = s(v, key) { params.insert(if *key == "pre-shared-key" { "preshared-key".into() } else { key.to_string() }, value); } }
            if kind == "tuic" {
                if let Some(value) = v.get("alpn") {
                    let values = value.as_sequence().map_or_else(|| vec![value], |values| values.iter().collect());
                    let values = values.iter().map(|value| value.as_str().ok_or_else(|| anyhow!("TUIC alpn must contain text")))
                        .collect::<Result<Vec<_>>>()?;
                    if values.iter().any(|value| value.is_empty() || value.len() > 255 || value.contains('|')) {
                        bail!("invalid TUIC ALPN protocol");
                    }
                    params.insert("alpn".into(), values.join("|"));
                }
            }
            if let Some(sni) = sni { params.insert("sni".into(), sni); }
            if kind == "wireguard" {
                if let Some(keepalive) = s(v, "persistent-keepalive") {
                    if params.insert("keepalive".into(), keepalive).is_some() { bail!("duplicate WireGuard keepalive option"); }
                }
                if let Some(allowed) = v.get("allowed-ips") {
                    validate_wireguard_routes(allowed)?;
                }
            }
            if kind == "wireguard" || kind == "masque" {
                let mut addresses = Vec::new();
                if let Some(ip) = s(v, "ip") { addresses.push(if ip.contains('/') { ip } else { format!("{ip}/32") }); }
                if let Some(ip) = s(v, "ipv6") { addresses.push(if ip.contains('/') { ip } else { format!("{ip}/128") }); }
                if !addresses.is_empty() { params.insert("local-address".into(), addresses.join("|")); }
                if let Some(values) = v.get("reserved").and_then(Value::as_sequence) { params.insert("reserved".into(), values.iter().map(|v| v.as_u64().unwrap_or(256).to_string()).collect::<Vec<_>>().join("|")); }
            }
            if let Some(obfs) = v.get("obfs-opts") {
                if kind != "snell" && !obfs.is_null() {bail!("unexpected obfs-opts");}
                if let Some(mode)=s(obfs,"mode") {params.insert("obfs".into(),mode);}
                if let Some(host)=s(obfs,"host") {params.insert("obfs-host".into(),host);}
            }
            match kind {
                "tuic" => ProxyDef::Tuic(crate::proxy::tuic::Tuic::parse(server,port,&mut params)?),
                "mieru" => ProxyDef::Mieru(crate::proxy::mieru::Mieru::parse(server,port,&mut params)?),
                "juicity" => {
                    for alias in ["congestion-control", "congestion_control"] {
                        if let Some(value) = s(v, alias) { params.insert("congestion-controller".into(), value); }
                    }
                    if let Some(value) = s(v, "pinned_certchain_sha256") { params.insert("pinned-certchain-sha256".into(), value); }
                    ProxyDef::Juicity(crate::proxy::juicity::Juicity::parse(server,port,&mut params)?)
                }
                "wireguard" => ProxyDef::WireGuard(crate::proxy::wireguard::Config::parse(server,port,&mut params)?),
                "snell" => ProxyDef::Snell(crate::proxy::snell::Config::parse(server,port,&mut params)?),
                "ssh" => ProxyDef::Ssh(crate::proxy::ssh::SshConfig::parse(server,port,&mut params)?),
                "masque" => ProxyDef::Masque(crate::proxy::masque::Config::parse(server,port,&mut params)?),
                _ => ProxyDef::TrustTunnel(crate::proxy::trust_tunnel::Config::parse(server,port,&mut params)?),
            }
        }
        kind @ ("socks5" | "http" | "https" | "http2") => {
            let username = s(v, "username"); let password = s(v, "password");
            let tls = kind == "https" || flag(v, "tls") || (kind == "http2" && v.get("tls").is_none());
            if kind == "socks5" { ProxyDef::Socks5 { server, port, username, password, tls, sni, skip_cert_verify: skip } }
            else if kind == "http2" { ProxyDef::H2Connect { server, port, username, password, tls, sni, skip_cert_verify: skip } }
            else { ProxyDef::HttpConnect { server, port, username, password, tls, sni, skip_cert_verify: skip } }
        }
        "ss" => {
            let plugin = match s(v, "plugin") {
                Some(name) => Some(crate::proxy::obfs::SsPlugin::parse(&name, &plugin_opts(v))?),
                None => None,
            };
            ProxyDef::Shadowsocks { server, port, method: need(v, "cipher")?, password: need(v, "password")?, plugin }
        }
        "ssr" => ProxyDef::Ssr(crate::proxy::ssr::Config::new(
            server, port, &need(v, "cipher")?, &need(v, "password")?,
            &s(v, "protocol").unwrap_or_default(), &s(v, "protocol-param").unwrap_or_default(),
            &s(v, "obfs").unwrap_or_default(), &s(v, "obfs-param").unwrap_or_default(),
        )?),
        "vmess" => {
            let method = s(v, "cipher").unwrap_or_else(|| "auto".into());
            crate::proxy::vmess::Security::parse(&method)?;
            ProxyDef::Vmess {
                server,
                port,
                uuid: need(v, "uuid")?,
                method,
                tls: flag(v, "tls"),
                sni,
                skip_cert_verify: skip,
                layer: transport(v)?,
                alter_id: s(v, "alterId").map(|a| a.parse().map_err(|_| anyhow!("invalid VMess alterId"))).transpose()?.unwrap_or(0),
            }
        }
        "vless" => {
            let flow = s(v, "flow").filter(|f| !f.is_empty());
            if let Some(f) = flow.as_deref().filter(|f| !crate::proxy::vision::is_vision(f)) {
                bail!("VLESS flow {f:?} not supported");
            }
            let reality = match v.get("reality-opts") {
                Some(o) => {
                    let def = crate::config::RealityDef {
                        public_key: need(o, "public-key")?,
                        short_id: s(o, "short-id").unwrap_or_default(),
                    };
                    crate::proxy::reality::RealityOpts::parse(&def.public_key, &def.short_id, sni.as_deref().unwrap_or_default())?;
                    Some(def)
                }
                None => None,
            };
            ProxyDef::Vless {
                server,
                port,
                uuid: need(v, "uuid")?,
                tls: flag(v, "tls"),
                sni,
                skip_cert_verify: skip,
                layer: transport(v)?,
                reality,
                flow,
            }
        }
        "anytls" => {
            let alpn = match v.get("alpn") {
                None => Vec::new(),
                Some(Value::Sequence(items)) => items.iter().map(|v| {
                    v.as_str().map(str::to_string).ok_or_else(|| anyhow!("bad anytls alpn"))
                }).collect::<Result<Vec<_>>>()?,
                Some(Value::String(s)) => s.split([',', '|']).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string).collect(),
                _ => bail!("bad anytls alpn"),
            };
            ProxyDef::AnyTls {
                server, port, password: need(v, "password")?, sni, skip_cert_verify: skip,
                tfo: flag(v, "tfo"), alpn,
                client_fingerprint: s(v, "client-fingerprint"),
                padding_scheme: s(v, "padding-scheme").map(|s| crate::proxy::anytls::normalize_padding_scheme(&s)).transpose()?,
                udp: v.get("udp").is_none() || flag(v, "udp"),
            }
        }
        "trojan" => ProxyDef::Trojan { server, port, password: need(v, "password")?, sni, skip_cert_verify: skip, layer: transport(v)? },
        "hysteria2" => {
            let obfs = match s(v, "obfs").as_deref() {
                None | Some("none") => None,
                Some("salamander") => Some(need(v, "obfs-password")?),
                Some(other) => bail!("hysteria2 obfs {other:?} not supported"),
            };
            let ports = s(v, "ports");
            if let Some(p) = &ports {
                crate::proxy::udphop::parse_ports(p)?;
            }
            let hop_interval = match s(v, "hop-interval") {
                Some(i) => Some(i.parse().map_err(|_| anyhow!("bad hop-interval {i:?}"))?),
                None => None,
            };
            let rate = |key: &str| s(v, key).map(|r| crate::proxy::hysteria::parse_rate_mbps(&r)).transpose().map(|r| r.filter(|r| *r > 0));
            ProxyDef::Hysteria2 { server, port, password: need(v, "password")?, sni, skip_cert_verify: skip, obfs, ports, hop_interval, up_mbps: rate("up")?, down_mbps: rate("down")? }
        }
        "hysteria" => {
            let auth = match (s(v, "auth-str").or_else(|| s(v, "auth_str")), s(v, "auth")) {
                (Some(text), _) => text,
                (None, Some(encoded)) => {
                    let bytes = base64::engine::general_purpose::STANDARD.decode(encoded.trim()).map_err(|_| anyhow!("hysteria auth is not base64"))?;
                    String::from_utf8(bytes).map_err(|_| anyhow!("hysteria auth is not text"))?
                }
                (None, None) => String::new(),
            };
            let ports = s(v, "ports");
            if let Some(p) = &ports { crate::proxy::udphop::parse_ports(p)?; }
            let alpn = match v.get("alpn") {
                Some(Value::Sequence(list)) => list.first().and_then(Value::as_str).map(str::to_string),
                _ => s(v, "alpn"),
            };
            ProxyDef::Hysteria {
                server, port, auth, sni, skip_cert_verify: skip, obfs: s(v, "obfs"), alpn,
                up_mbps: crate::proxy::hysteria::parse_rate_mbps(&need(v, "up")?)?,
                down_mbps: crate::proxy::hysteria::parse_rate_mbps(&need(v, "down")?)?,
                ports,
                hop_interval: s(v, "hop-interval").map(|i| i.parse().map_err(|_| anyhow!("bad hop-interval {i:?}"))).transpose()?,
            }
        }
        other => bail!("{other} not supported"),
    };
    let kind = need(v, "type")?;
    let def = match smux(v)? {
        Some(mux) => {
            if matches!(&def, ProxyDef::Vless { flow: Some(_), .. }) { bail!("smux cannot be used with a VLESS flow"); }
            ProxyDef::Muxed { inner: Box::new(def), mux }
        }
        None => def,
    };
    let def = if matches!(kind.as_str(), "trojan" | "vmess" | "vless" | "socks5" | "http" | "https" | "http2")
        && (v.get("alpn").is_some() || v.get("client-fingerprint").is_some()) {
        let alpn = v.get("alpn").map(|value| -> Result<Vec<String>> {
            let values = value.as_sequence().map_or_else(|| vec![value], |values| values.iter().collect());
            values.into_iter().map(|value| {
                let value = value.as_str().ok_or_else(|| anyhow!("TLS alpn must contain text"))?;
                if value.is_empty() || value.len() > 255 || value.contains('|') { bail!("invalid TLS ALPN protocol"); }
                Ok(value.to_string())
            }).collect()
        }).transpose()?;
        let fingerprint = v.get("client-fingerprint").filter(|value| !value.is_null()).map(|value| {
            value.as_str().map(String::from).ok_or_else(|| anyhow!("client-fingerprint must be text"))
        }).transpose()?;
        ProxyDef::TlsConfigured { inner: Box::new(def), options: crate::transport::TlsOptions { alpn, client_fingerprint: fingerprint } }
    } else { def };
    let def = if v.get("udp").is_some() && !flag(v, "udp") && kind != "anytls" { ProxyDef::UdpDisabled(Box::new(def)) } else { def };
    Ok((name, def))
}

/// mihomo's node options per type (`resources/mihomo-node-options.json`, generated from its
/// source by `scripts/ci/mihomo_options.py`; the weekly node check fails when mihomo changes).
struct Contract {
    options: HashSet<String>,
    maps: HashMap<String, HashSet<String>>,
}

fn contract(kind: &str) -> Option<&'static Contract> {
    static TABLE: std::sync::OnceLock<HashMap<String, Contract>> = std::sync::OnceLock::new();
    TABLE.get_or_init(|| {
        let doc: serde_json::Value = serde_json::from_str(include_str!("../resources/mihomo-node-options.json")).expect("mihomo node options");
        let list = |v: &serde_json::Value| v.as_array().into_iter().flatten().filter_map(|k| k.as_str().map(str::to_string)).collect();
        doc["nodes"].as_object().expect("nodes").iter().map(|(kind, node)| (kind.clone(), Contract {
            options: list(&node["options"]),
            maps: node["maps"].as_object().into_iter().flatten().map(|(name, keys)| (name.clone(), list(keys))).collect(),
        })).collect()
    }).get(match kind { "trust-tunnel" => "trusttunnel", other => other })
}

/// What a key outside Sluice's reading of the type is, by the one rule for every node:
/// a key mihomo does not read for the type is irrelevant there too (left off, reported);
/// one it reads that Sluice cannot honour means the node is not supported yet.
fn mihomo_reads(kind: &str, map: Option<&str>, key: &str) -> bool {
    // mihomo's decoder turns `_` into `-` before matching.
    let key = key.replace('_', "-");
    contract(kind).is_some_and(|c| match map {
        None => c.options.contains(&key),
        Some(map) => c.maps.get(map).is_some_and(|keys| keys.contains(&key)),
    })
}

/// A node from a `proxies:` entry, and the options it is used without: keys mihomo would not
/// read for the type, and tuning options Sluice leaves out. An option mihomo reads that
/// Sluice cannot honour (or an invalid value) leaves the node out, naming the option.
pub(crate) fn import(v: &Value) -> Result<(String, ProxyDef, Vec<String>)> {
    need(v, "name")?;
    let kind = need(v, "type")?;
    let Some(specific) = specific_options(&kind) else { bail!("{kind} not supported") };
    let mut doc = v.clone();
    let mut ignored = Vec::new();
    let map = doc.as_mapping_mut().ok_or_else(|| anyhow!("node must be a mapping"))?;
    // mihomo's decoder reads `skip_cert_verify` as `skip-cert-verify` (and inside option maps
    // too), so the same node must mean the same here.
    dash_keys(map);
    for (_, inner) in map.iter_mut() {
        if let Some(inner) = inner.as_mapping_mut() { dash_keys(inner); }
    }
    let keys: Vec<(String, Value)> = map.iter().filter_map(|(k, v)| Some((k.as_str()?.to_string(), v.clone()))).collect();
    for (key, value) in &keys {
        if matches!(key.as_str(), "name" | "type" | "server" | "port" | "udp" | "dialer-proxy") || specific.contains(&key.as_str())
            || is_default_option(&kind, key, value) {
            continue;
        }
        if is_degradable_option(&kind, key, value) {
            ignored.push(key.clone());
        } else if mihomo_reads(&kind, None, key) {
            bail!("unsupported YAML {kind} node option {key:?}");
        } else {
            map.remove(key.as_str());
            ignored.push(key.clone());
        }
    }
    for (name, allowed) in NESTED {
        let Some(inner) = map.get_mut(*name).and_then(Value::as_mapping_mut) else { continue };
        let inner_keys: Vec<(String, Value)> = inner.iter().filter_map(|(k, v)| Some((k.as_str()?.to_string(), v.clone()))).collect();
        for (key, value) in inner_keys {
            let path = format!("{name}.{key}");
            if allowed.contains(&key.as_str()) {
                if DEGRADABLE_NESTED.contains(&(*name, key.as_str())) && !explicitly_disabled(&value) && !value.is_null() { ignored.push(path); }
            } else if mihomo_reads(&kind, Some(name), &key) {
                bail!("unsupported YAML {kind} node option {path:?}");
            } else {
                inner.remove(key.as_str());
                ignored.push(path);
            }
        }
    }
    let (name, def) = proxy(&doc)?;
    Ok((name, def, ignored))
}

/// Spells `_` in keys as `-`, as mihomo's decoder does, unless the `-` spelling is also there.
fn dash_keys(map: &mut serde_norway::Mapping) {
    let renamed: Vec<(String, String)> = map.keys().filter_map(Value::as_str).filter(|k| k.contains('_'))
        .map(|k| (k.to_string(), k.replace('_', "-"))).collect();
    for (from, to) in renamed {
        if map.contains_key(to.as_str()) { continue; }
        if let Some(value) = map.remove(from.as_str()) { map.insert(Value::String(to), value); }
    }
}

/// The report key for an entry that could not be used: an unknown type, the option the
/// error names (or whose value it names, as in `transport "kcp"`; only the key is
/// reported), or `node:invalid`.
fn failure_key(v: &Value, error: &anyhow::Error) -> String {
    let Some(kind) = s(v, "type") else { return "node:invalid".into() };
    if specific_options(&kind).is_none() { return crate::subscription::issue_key("node-type", &kind); }
    let text = format!("{error:#}");
    let mut paths: Vec<String> = Vec::new();
    for (key, value) in v.as_mapping().into_iter().flatten() {
        let Some(key) = key.as_str().filter(|k| !matches!(*k, "name" | "type" | "server" | "port")) else { continue };
        // Reported in the `-` spelling, which is how the node was read (`dash_keys`).
        let key = key.replace('_', "-");
        paths.extend(value.as_mapping().into_iter().flatten().filter_map(|(k, _)| k.as_str()).map(|k| format!("{key}.{}", k.replace('_', "-"))));
        paths.push(key);
    }
    // Where the error names an option (both parts, for an entry of an option map), the one it
    // names first is what it is about; the narrower path wins a tie.
    let position = |word: &str| text.split(|c: char| !(c.is_ascii_alphanumeric() || matches!(c, '-' | '_')))
        .position(|w| w.eq_ignore_ascii_case(word));
    let named = paths.iter().filter_map(|path| {
        let at = path.split('.').map(position).collect::<Option<Vec<_>>>()?;
        Some((at.into_iter().min()?, std::cmp::Reverse(path.matches('.').count()), path))
    }).min().map(|(_, _, path)| path)
        .or_else(|| paths.iter().filter(|p| !p.contains('.')).find(|key| s(v, key).or_else(|| s(v, &key.replace('-', "_"))).is_some_and(|value| crate::subscription::names_word(&text, &value))));
    named.map_or_else(|| "node:invalid".into(), |key| crate::subscription::issue_key("node-option", key))
}

/// Named nodes, in file order.
pub type Nodes = Vec<(String, ProxyDef)>;

/// Parses the `proxies:` list; returns nodes and per-node skip reasons.
#[cfg(test)]
pub fn parse(text: &str) -> Result<(Nodes, Vec<crate::subscription::SkippedNode>)> {
    let (nodes, skipped, _) = parse_with_metadata(text, false)?;
    Ok((nodes, skipped))
}

pub fn parse_with_metadata(text: &str, local_source: bool) -> Result<(Nodes, Vec<crate::subscription::SkippedNode>, Vec<String>)> {
    let doc = load(text)?;
    // `proxies:` followed only by comments is an empty list.
    let list = match doc.get("proxies") {
        Some(Value::Null) => return Ok((Vec::new(), Vec::new(), Vec::new())),
        None if doc.get("proxy-groups").is_some() || doc.get("proxy-providers").is_some() => return Ok((Vec::new(), Vec::new(), Vec::new())),
        other => other.and_then(Value::as_sequence).ok_or_else(|| anyhow!("YAML has no proxies list"))?,
    };
    let (mut nodes, mut skipped, mut notices) = (Vec::new(), Vec::new(), Vec::new());
    for item in list {
        if let (Some(name), Some(server), Some(port)) = (s(item, "name"), s(item, "server"), s(item, "port").and_then(|p| p.parse().ok())) {
            if crate::subscription::is_metadata(&name, &server, port, local_source) {
                notices.push(name);
                continue;
            }
        }
        match import(item) {
            Ok((name, def, ignored)) => {
                skipped.extend(crate::subscription::SkippedNode::ignored_all(&name, &ignored));
                nodes.push((name, def));
            }
            Err(e) => {
                let name = s(item, "name").unwrap_or_else(|| format!("node {}", nodes.len() + skipped.len() + 1));
                skipped.push(crate::subscription::SkippedNode::new(name, failure_key(item, &e), &e));
            }
        }
    }
    Ok((nodes, skipped, notices))
}

#[cfg(test)]
mod tests {
    #[test]
    fn h2_options_are_typed_and_unknown_keys_are_reported() {
        for bad in ["garbage", "[]", "{path: 123}", "{host: 123}", "{host: [ok, 42]}"] {
            let value = super::load(&format!("name: H2\ntype: vmess\nserver: h.example\nport: 443\nuuid: 00000000-0000-0000-0000-000000000001\nnetwork: h2\nh2-opts: {bad}\n")).unwrap();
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
            assert_eq!(skipped.iter().map(|n| (n.kept, n.key.as_str())).collect::<Vec<_>>(),
                [(true, "node-ignored:smux.max-connections"), (true, "node-ignored:smux.min-streams")], "{node}");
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
        assert!(line.contains("http-header=true") && line.contains("ws-path=/video") && line.contains("ws-headers=Host:cdn.test|Referer:https://cdn.test/"), "{line}");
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
                    assert_eq!(proxy.tls_options(), crate::transport::TlsOptions {
                        alpn: Some(vec!["h2".into(), "http/1.1".into()]),
                        client_fingerprint: Some("chrome".into()),
                    });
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
            let cfg = crate::config::Config::parse(&format!("[Proxy]\n{line}\nOther = direct\n[Proxy Group]\nChain = relay, Test, Other\nLast = relay, Other, Test\n[Rule]\nFINAL,Test\n")).unwrap();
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
        assert_eq!(nodes.len(), 3); assert!(warnings.is_empty());
        assert!(matches!(&nodes[0].1, ProxyDef::Socks5 { username: Some(user), .. } if user == "user"));
        assert!(matches!(&nodes[2].1, ProxyDef::HttpConnect { tls: true, sni: Some(name), .. } if name == "proxy.example"));
        for (name, proxy) in nodes { let (_, again) = crate::config::parse_proxy(&proxy.to_line(&name)).unwrap(); assert_eq!(again.to_line(&name), proxy.to_line(&name)); }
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
        assert_parses_and_roundtrips("proxies:\n- {name: Test, type: anytls, server: h, port: 443, password: secret}", ProxyDef::AnyTls {
            server: "h".into(), port: 443, password: "secret".into(), sni: None,
            skip_cert_verify: false, tfo: false, udp: true, alpn: vec![],
            client_fingerprint: None,
            padding_scheme: None,
        });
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
        assert!(nodes.is_empty()); assert_eq!(skipped.len(), 1);
    }

    /// One rule for every node, with mihomo (`resources/mihomo-node-options.json`) as the
    /// reference: a key mihomo does not read for the type is left off and reported; a tuning
    /// option is left out and reported; an option mihomo reads that Sluice cannot honour, or an
    /// invalid value, leaves the node out under that option's name. Reports carry no values.
    #[test]
    fn keys_are_ignored_reported_or_refused_by_what_mihomo_reads() {
        let uuid = "11111111-1111-1111-1111-111111111111";
        for (extra, reported) in [
            ("alterId: 0, cipher: auto", &["alterId", "cipher"][..]), ("multiplex: true", &["multiplex"]),
            ("password: x, plugin: obfs", &["password", "plugin"]),
            ("tfo: true", &["tfo"]), ("mptcp: true", &["mptcp"]), ("ip-version: ipv4-prefer", &["ip-version"]),
            ("network: ws, ws-opts: {path: /a, max-early-data: 2048, future-key: 1}", &["ws-opts.max-early-data", "ws-opts.future-key"]),
            ("encryption: none", &[]), ("tfo: false", &[]), ("smux: {enabled: false, protocol: yamux}", &[]),
            ("tls: true, network: xhttp, xhttp-opts: {path: /x, max-receive-buffer-per-stream: 4194304}", &["xhttp-opts.max-receive-buffer-per-stream"]),
        ] {
            let (nodes, skipped) = parse(&format!("proxies:\n- {{name: Test, type: vless, server: h, port: 443, uuid: {uuid}, {extra}}}")).unwrap();
            assert_eq!(nodes.len(), 1, "{extra}: {skipped:?}");
            let mut keys: Vec<&str> = skipped.iter().map(|n| { assert!(n.kept, "{extra}"); n.key.strip_prefix("node-ignored:").unwrap() }).collect();
            keys.sort();
            let mut expected = reported.to_vec(); expected.sort();
            assert_eq!(keys, expected, "{extra}");
        }
        for (extra, key) in [
            ("encryption: custom", "encryption"), ("packet-addr: true", "packet-addr"),
            ("ip-version: ipv6", "ip-version"), ("ech-opts: {enable: true}", "ech-opts"), ("smux: {enabled: true, protocol: yamux}", "smux.protocol"),
            ("smux: {enabled: true, brutal-opts: {enabled: true}}", "smux.brutal-opts"), ("network: grpc, grpc-opts: {grpc-service-name: s, ping-interval: 5}", "grpc-opts.ping-interval"),
            ("network: kcp", "network"), ("tls: null", "tls"), ("skip_cert_verify: maybe", "skip-cert-verify"),
        ] {
            let (nodes, skipped) = parse(&format!("proxies:\n- {{name: Test, type: vless, server: h, port: 443, uuid: {uuid}, {extra}}}")).unwrap();
            assert!(nodes.is_empty(), "{extra}");
            assert_eq!((skipped.len(), skipped[0].kept, skipped[0].key.clone()), (1, false, format!("node-option:{key}")), "{extra}: {skipped:?}");
        }
        for (node, key) in [("type: hysteria, auth-str: a, up: 1, down: 1, protocol: faketcp", "node-option:protocol"),
            ("type: ss, cipher: aes-128-gcm, password: p, plugin: jls, client-fingerprint: chrome, plugin-opts: {host: h}", "node-option:plugin"),
            ("type: ss, cipher: aes-128-gcm, password: p, plugin: shadow-tls, client-fingerprint: chrome, plugin-opts: {host: h, password: x, version: 2}", "node-option:plugin"),
            ("type: anytls, password: p, shadow-tls-opts: {password: x}", "node-option:shadow-tls-opts"),
            ("type: snell, psk: p, version: 4, userkey: k", "node-option:userkey"),
            ("type: shadowquic, password: p", "node-type:shadowquic")] {
            let (nodes, skipped) = parse(&format!("proxies:\n- {{name: Test, server: h, port: 443, {node}}}")).unwrap();
            assert!(nodes.is_empty() && skipped[0].key == key, "{node}: {skipped:?}");
        }
        let (nodes, skipped) = parse("proxies:\n- {name: S, type: snell, server: h, port: 443, psk: p, version: 4, userkey: ''}").unwrap();
        assert!(nodes.len() == 1 && skipped.is_empty(), "{skipped:?}");
        // Written with `_`, as mihomo also reads them: used exactly like the `-` spelling.
        let (nodes, skipped) = parse("proxies:\n- {name: U, type: trojan, server: h, port: 443, password: p, skip_cert_verify: true, network: ws, ws_opts: {path: /a, max_early_data: 0}}").unwrap();
        assert!(skipped.is_empty(), "{skipped:?}");
        let line = nodes[0].1.to_line("U");
        assert!(line.contains("skip-cert-verify=true") && line.contains("ws-path=/a"), "{line}");
        assert!(mihomo_reads("vless", None, "skip_cert_verify") && !mihomo_reads("vless", None, "alterId"));
        assert!(mihomo_reads("trojan", Some("ws-opts"), "v2ray-http-upgrade-fast-open") && !mihomo_reads("juicity", None, "uuid"));
    }

    #[test]
    fn websocket_authentication_headers_survive_native_export() {
        let yaml = "proxies:\n- {name: Test, type: trojan, server: h, port: 443, password: p, network: ws, ws-opts: {path: /ws, headers: {Host: cdn.example, Authorization: 'Bearer p,a=1'}}}";
        let (nodes, skipped) = parse(yaml).unwrap(); assert!(skipped.is_empty(), "{skipped:?}");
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
                    ("vmess", "uuid: test-uuid, alterId: '0', cipher: chacha20-poly1305", ProxyDef::Vmess {
                        server: "proxy.example".into(), port: 443, uuid: "test-uuid".into(), method: "chacha20-poly1305".into(),
                        tls, sni: Some("tls.example".into()), skip_cert_verify: true, layer: layer.clone(), alter_id: 0,
                    }),
                    ("vless", "uuid: test-uuid", ProxyDef::Vless {
                        server: "proxy.example".into(), port: 443, uuid: "test-uuid".into(), tls,
                        sni: Some("tls.example".into()), skip_cert_verify: true, layer: layer.clone(), reality: None, flow: None,
                    }),
                    ("trojan", "password: secret", ProxyDef::Trojan {
                        server: "proxy.example".into(), port: 443, password: "secret".into(),
                        sni: Some("tls.example".into()), skip_cert_verify: true, layer: layer.clone(),
                    }),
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
                    server: "h".into(), port: 80, uuid: "u".into(), method: method.into(),
                    tls: false, sni: None, skip_cert_verify: false, layer: None, alter_id: 0,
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
            let yaml = format!("proxies:\n  - {{name: Bad, server: h, port: 443, {bad}}}\n  - {{name: Good, type: ss, server: h, port: 443, cipher: aes-128-gcm, password: p}}");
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
        for yaml in ["proxy-groups: []\n", "proxy-providers:\n  air: {type: http}\n"] { assert!(looks_like(yaml), "{yaml:?}"); }
        for yaml in ["", "# proxies:\n", "nested:\n  proxies:\n", "proxies-other: []\n", "proxy-groups-x: []\n"] {
            assert!(!looks_like(yaml), "{yaml:?}");
        }
    }

    #[test]
    fn flags_accept_yaml_booleans_numbers_and_strings() {
        for (value, expected) in [("true", true), ("1", true), ("'true'", true), ("'1'", true), ("false", false), ("0", false), ("'false'", false)] {
            let yaml = format!("proxies:\n  - {{name: Test, type: vmess, server: h, port: 443, uuid: u, tls: {value}, skip-cert-verify: {value}}}");
            assert_parses_and_roundtrips(&yaml, ProxyDef::Vmess {
                server: "h".into(), port: 443, uuid: "u".into(), method: "auto".into(), tls: expected,
                sni: None, skip_cert_verify: expected, layer: None, alter_id: 0,
            });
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
                    server: "h".into(), port: 443, uuid: "u".into(), tls: false, sni: sni.map(String::from),
                    skip_cert_verify: false, layer: None, reality: None, flow: None,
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
                    server: "h".into(), port: 443, password: "p".into(), sni: None, skip_cert_verify: false,
                    layer: Some(Layer::Ws(WsOpts { path: "/".into(), host: host.map(String::from), headers: vec![] })),
                },
            );
        }
        for padding in ["16", "'16'", "'16-16'"] {
            assert_parses_and_roundtrips(
                &format!("proxies:\n  - {{name: Test, type: trojan, server: h, port: 443, password: p, network: xhttp, xhttp-opts: {{x-padding-bytes: {padding}}}}}"),
                ProxyDef::Trojan {
                    server: "h".into(), port: 443, password: "p".into(), sni: None, skip_cert_verify: false,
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

}
