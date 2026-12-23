//! YAML subscriptions: the `proxies:` list, mapped onto Sluice's proxy types.

use anyhow::{anyhow, bail, Result};
use base64::Engine as _;
use serde_norway::Value;
use std::collections::{HashMap, HashSet};

use crate::config::ProxyDef;
use crate::transport::{Layer, WsOpts, XhttpMode, XhttpOpts};

/// Whether `text` looks like a Clash YAML config: a top-level `proxies:` key, or the
/// groups or providers of a profile whose nodes all come from providers.
pub fn looks_like(text: &str) -> bool {
    text.lines().any(|l| {
        ["proxies:", "proxy-groups:", "proxy-providers:"]
            .iter()
            .any(|key| l.strip_prefix(key).is_some_and(|rest| rest.is_empty() || rest.starts_with([' ', '\t', '#'])))
    })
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
        "smux" => value.as_mapping().is_some() && value.get("enabled").is_none_or(explicitly_disabled),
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
    ("smux", "max-connections"),
    ("smux", "min-streams"),
    ("smux", "max-streams"),
    ("smux", "statistic"),
    ("ws-opts", "max-early-data"),
    ("ws-opts", "early-data-header-name"),
    ("reality-opts", "support-x25519mlkem768"),
    // HTTP/2 receive window per stream: buffer tuning only.
    ("xhttp-opts", "max-receive-buffer-per-stream"),
];

fn specific_options(kind: &str) -> Option<&'static [&'static str]> {
    Some(match kind {
        "ss" => &["cipher", "password", "plugin", "plugin-opts", "client-fingerprint", "smux"],
        "ssr" => &["cipher", "password", "protocol", "protocol-param", "obfs", "obfs-param"],
        "trojan" => &[
            "fingerprint",
            "password",
            "tls",
            "sni",
            "servername",
            "skip-cert-verify",
            "network",
            "ws-opts",
            "ws-path",
            "ws-headers",
            "grpc-opts",
            "xhttp-opts",
            "h2-opts",
            "alpn",
            "client-fingerprint",
            "smux",
        ],
        "vmess" => &[
            "fingerprint",
            "uuid",
            "alterId",
            "cipher",
            "tls",
            "sni",
            "servername",
            "skip-cert-verify",
            "network",
            "ws-opts",
            "ws-path",
            "ws-headers",
            "grpc-opts",
            "xhttp-opts",
            "h2-opts",
            "http-opts",
            "alpn",
            "client-fingerprint",
            "smux",
        ],
        "vless" => &[
            "fingerprint",
            "uuid",
            "flow",
            "tls",
            "sni",
            "servername",
            "skip-cert-verify",
            "reality-opts",
            "network",
            "ws-opts",
            "ws-path",
            "ws-headers",
            "grpc-opts",
            "xhttp-opts",
            "h2-opts",
            "alpn",
            "client-fingerprint",
            "smux",
        ],
        "anytls" => &["fingerprint", "password", "tls", "sni", "servername", "skip-cert-verify", "tfo", "alpn", "client-fingerprint", "padding-scheme"],
        "hysteria2" => &["fingerprint", "password", "sni", "servername", "skip-cert-verify", "obfs", "obfs-password", "ports", "hop-interval", "up", "down"],
        "hysteria" => {
            &["fingerprint", "auth-str", "auth_str", "auth", "obfs", "alpn", "up", "down", "sni", "servername", "skip-cert-verify", "ports", "hop-interval"]
        }
        // `multiplexing`, `handshake-mode` and `traffic-pattern` only shape how sessions are
        // shared and padded; the server accepts this client without them.
        "mieru" => &["username", "password", "transport", "port-range", "multiplexing", "handshake-mode", "traffic-pattern"],
        "juicity" => &[
            "uuid",
            "password",
            "sni",
            "servername",
            "skip-cert-verify",
            "congestion-controller",
            "congestion-control",
            "congestion_control",
            "pinned-certchain-sha256",
            "pinned_certchain_sha256",
        ],
        "tuic" => &[
            "fingerprint",
            "uuid",
            "password",
            "sni",
            "servername",
            "skip-cert-verify",
            "udp-relay-mode",
            "congestion-controller",
            "congestion-control",
            "alpn",
            "disable-sni",
            "heartbeat-interval",
            "request-timeout",
        ],
        "wireguard" => &[
            "private-key",
            "public-key",
            "pre-shared-key",
            "mtu",
            "keepalive",
            "persistent-keepalive",
            "ip",
            "ipv6",
            "reserved",
            "allowed-ips",
            "local-address",
        ],
        "snell" => &["psk", "version", "reuse", "udp-port", "obfs-opts"],
        "ssh" => &["username", "password", "private-key", "host-key", "known-hosts"],
        "trusttunnel" | "trust-tunnel" => &["fingerprint", "username", "password", "sni", "servername", "skip-cert-verify", "http-version"],
        "masque" => &[
            "username",
            "password",
            "sni",
            "servername",
            "skip-cert-verify",
            "http-version",
            "path",
            "mtu",
            "local-address",
            "ip",
            "ipv6",
            "client-cert",
            "client-key",
            "ca-cert",
        ],
        "socks5" | "http" | "https" | "http2" => {
            &["fingerprint", "username", "password", "tls", "sni", "servername", "skip-cert-verify", "alpn", "client-fingerprint"]
        }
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
        if !matches!(key, "name" | "type" | "server" | "port" | "udp" | "dialer-proxy")
            && !specific.contains(&key)
            && !is_default_option(kind, key, value)
            && !is_degradable_option(kind, key, value)
        {
            unsupported.push(key.to_string());
        }
    }
    Ok(unsupported)
}

/// `(node, dialer)` for each `proxies:` entry with a `dialer-proxy`: the node is reached
/// through that policy first.
pub(crate) fn dialer_chains(doc: &Value) -> Vec<(String, String)> {
    doc.get("proxies")
        .and_then(Value::as_sequence)
        .map(|items| items.iter().filter_map(|item| Some((s(item, "name")?, s(item, "dialer-proxy")?))).collect())
        .unwrap_or_default()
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
                        let rank = match key {
                            "Host" => 0,
                            "host" => 1,
                            _ => 2,
                        };
                        if !value.is_empty() && host.as_ref().is_none_or(|(r, _)| rank < *r) {
                            host = Some((rank, value.to_string()));
                        }
                        continue;
                    }
                    let value = value.as_str().ok_or_else(|| anyhow!("WS header value must be text"))?;
                    http::header::HeaderName::from_bytes(key.as_bytes()).map_err(|_| anyhow!("invalid WS header name"))?;
                    http::header::HeaderValue::from_str(value).map_err(|_| anyhow!("invalid WS header value"))?;
                    if value.contains('|') {
                        bail!("WS header values containing | cannot be represented in ws-headers");
                    }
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
                if !method.eq_ignore_ascii_case("GET") {
                    bail!("http-opts method {method:?} not supported (only GET)");
                }
            }
            let mut opts_http = WsOpts { path: first("path").unwrap_or_else(|| "/".into()), ..Default::default() };
            if let Some(headers) = opts.and_then(|o| o.get("headers")) {
                for (key, value) in headers.as_mapping().ok_or_else(|| anyhow!("http-opts headers must be a mapping"))? {
                    let key = key.as_str().ok_or_else(|| anyhow!("HTTP header name must be text"))?;
                    let value = value
                        .as_sequence()
                        .and_then(|l| l.first())
                        .and_then(Value::as_str)
                        .or(value.as_str())
                        .ok_or_else(|| anyhow!("HTTP header value must be text"))?;
                    if value.contains('|') {
                        bail!("HTTP header values containing | cannot be represented");
                    }
                    http::header::HeaderName::from_bytes(key.as_bytes()).map_err(|_| anyhow!("invalid HTTP header name"))?;
                    http::header::HeaderValue::from_str(value).map_err(|_| anyhow!("invalid HTTP header value"))?;
                    if key.eq_ignore_ascii_case("host") {
                        opts_http.host = Some(value.into());
                    } else {
                        opts_http.headers.push((key.into(), value.into()));
                    }
                }
            }
            Ok(Some(Layer::HttpHeader(opts_http)))
        }
        Some("h2") => {
            let opts = v.get("h2-opts");
            if opts.is_some_and(|o| !o.is_null() && !o.is_mapping()) {
                bail!("h2-opts must be a mapping");
            }
            let path = match opts.and_then(|o| o.get("path")) {
                None => "/".to_string(),
                Some(value) => value.as_str().ok_or_else(|| anyhow!("h2-opts path must be text"))?.to_string(),
            };
            let hosts = match opts.and_then(|o| o.get("host")) {
                None => Vec::new(),
                Some(value) => match value.as_sequence() {
                    Some(list) => {
                        list.iter().map(|h| h.as_str().map(str::to_string).ok_or_else(|| anyhow!("h2-opts host must be text"))).collect::<Result<_>>()?
                    }
                    None => vec![value.as_str().ok_or_else(|| anyhow!("h2-opts host must be text"))?.to_string()],
                },
            };
            if hosts.iter().any(|h| h.contains(['|', ',', '"'])) {
                bail!("h2-opts host contains | , or \"");
            }
            Ok(Some(Layer::H2(crate::transport::H2Opts { path, hosts })))
        }
        Some("grpc") => Ok(Some(Layer::Grpc { service: v.get("grpc-opts").and_then(|o| s(o, "grpc-service-name")).unwrap_or_default() })),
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
    if value.as_mapping().is_none() {
        bail!("smux must be a mapping")
    }
    if !flag(value, "enabled") {
        return Ok(None);
    }
    if value.get("brutal-opts").is_some_and(|b| flag(b, "enabled")) {
        bail!("smux brutal-opts not supported");
    }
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
                if crate::subscription::names_word(&text, &name) {
                    return Err(error);
                }
                bail!("ss plugin {name}: {text}");
            }
        }
        if let Some(fingerprint) = v.get("client-fingerprint").filter(|value| !value.is_null()) {
            let fingerprint = fingerprint.as_str().ok_or_else(|| anyhow!("ss client-fingerprint must be text"))?;
            // Mihomo does not use this field for plain SS, simple-obfs, or v2ray-plugin.
            if !fingerprint.is_empty()
                && !matches!(s(v, "plugin").as_deref().map(str::trim), None | Some("" | "obfs" | "obfs-local" | "simple-obfs" | "v2ray-plugin"))
            {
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
    if matches!(kind.as_str(), "anytls" | "trojan") && v.get("tls").is_some() && !flag(v, "tls") {
        bail!("{kind} requires TLS");
    }
    if flag(v, "udp") && matches!(kind.as_str(), "http" | "https" | "http2" | "ssh") {
        bail!("{kind} does not support UDP");
    }
    if kind == "vless" && v.get("reality-opts").is_some() {
        if let Some(fp) = s(v, "client-fingerprint").filter(|s| !s.is_empty() && s != "none") {
            if fp != "chrome" || v.get("reality-opts").is_none() {
                bail!("VLESS client-fingerprint is only supported by the Chrome-like REALITY handshake");
            }
        }
    }
    for (name, allowed) in NESTED {
        if let Some(options) = v.get(*name).filter(|o| !o.is_null()) {
            for key in options.as_mapping().ok_or_else(|| anyhow!("{name} must be a mapping"))?.keys() {
                let key = key.as_str().unwrap_or_default();
                if !allowed.contains(&key) {
                    bail!("unsupported YAML node option {name}.{key}");
                }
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
        return Ok((name, direct(v)?));
    }
    let server = need(v, "server")?;
    // mieru may name only a `port-range`.
    let port: u16 = match s(v, "port") {
        None if s(v, "type").as_deref() == Some("mieru") && s(v, "port-range").is_some() => 0,
        _ => need(v, "port")?.parse().map_err(|_| anyhow!("bad port"))?,
    };
    validate_options(v)?;
    let sni = s(v, "servername").or_else(|| s(v, "sni"));
    let kind = need(v, "type")?;
    let def = definition(&kind, v, Endpoint { server, port, sni, skip_cert_verify: flag(v, "skip-cert-verify") })?;
    // Around the protocol, from the inside out.
    let def = match smux(v)? {
        Some(_) if matches!(&def, ProxyDef::Vless { flow: Some(_), .. }) => bail!("smux cannot be used with a VLESS flow"),
        Some(mux) => ProxyDef::Muxed { inner: Box::new(def), mux },
        None => def,
    };
    let def = match tls_options(&kind, v)? {
        Some(options) => ProxyDef::TlsConfigured { inner: Box::new(def), options },
        None => def,
    };
    let udp_disabled = v.get("udp").is_some() && !flag(v, "udp") && kind != "anytls";
    Ok((name, if udp_disabled { ProxyDef::UdpDisabled(Box::new(def)) } else { def }))
}

/// Where a node is and how its server's certificate is checked: what every type shares.
struct Endpoint {
    server: String,
    port: u16,
    sni: Option<String>,
    skip_cert_verify: bool,
}

/// A named direct exit, optionally bound to one interface.
fn direct(v: &Value) -> Result<ProxyDef> {
    validate_options(v)?;
    let mut params = std::collections::HashMap::new();
    if let Some(interface) = s(v, "interface-name") {
        params.insert("interface".to_string(), interface);
    }
    let def = ProxyDef::Direct(crate::direct::Config::parse(&mut params)?);
    Ok(if v.get("udp").is_some_and(explicitly_disabled) { ProxyDef::UdpDisabled(Box::new(def)) } else { def })
}

fn definition(kind: &str, v: &Value, at: Endpoint) -> Result<ProxyDef> {
    let Endpoint { server, port, sni, skip_cert_verify } = at;
    Ok(match kind {
        "tuic" | "juicity" | "mieru" | "wireguard" | "snell" | "ssh" | "trusttunnel" | "trust-tunnel" | "masque" => {
            let mut params = parameters(kind, v, sni)?;
            match kind {
                "tuic" => ProxyDef::Tuic(crate::proxy::tuic::Tuic::parse(server, port, &mut params)?),
                "mieru" => ProxyDef::Mieru(crate::proxy::mieru::Mieru::parse(server, port, &mut params)?),
                "juicity" => ProxyDef::Juicity(crate::proxy::juicity::Juicity::parse(server, port, &mut params)?),
                "wireguard" => ProxyDef::WireGuard(crate::proxy::wireguard::Config::parse(server, port, &mut params)?),
                "snell" => ProxyDef::Snell(crate::proxy::snell::Config::parse(server, port, &mut params)?),
                "ssh" => ProxyDef::Ssh(crate::proxy::ssh::SshConfig::parse(server, port, &mut params)?),
                "masque" => ProxyDef::Masque(crate::proxy::masque::Config::parse(server, port, &mut params)?),
                _ => ProxyDef::TrustTunnel(crate::proxy::trust_tunnel::Config::parse(server, port, &mut params)?),
            }
        }
        "socks5" | "http" | "https" | "http2" => {
            let (username, password) = (s(v, "username"), s(v, "password"));
            let tls = kind == "https" || flag(v, "tls") || (kind == "http2" && v.get("tls").is_none());
            match kind {
                "socks5" => ProxyDef::Socks5 { server, port, username, password, tls, sni, skip_cert_verify },
                "http2" => ProxyDef::H2Connect { server, port, username, password, tls, sni, skip_cert_verify },
                _ => ProxyDef::HttpConnect { server, port, username, password, tls, sni, skip_cert_verify },
            }
        }
        "ss" => {
            let plugin = s(v, "plugin").map(|name| crate::proxy::obfs::SsPlugin::parse(&name, &plugin_opts(v))).transpose()?;
            ProxyDef::Shadowsocks { server, port, method: need(v, "cipher")?, password: need(v, "password")?, plugin }
        }
        "ssr" => ProxyDef::Ssr(crate::proxy::ssr::Config::new(
            server,
            port,
            &need(v, "cipher")?,
            &need(v, "password")?,
            &s(v, "protocol").unwrap_or_default(),
            &s(v, "protocol-param").unwrap_or_default(),
            &s(v, "obfs").unwrap_or_default(),
            &s(v, "obfs-param").unwrap_or_default(),
        )?),
        "trojan" => ProxyDef::Trojan { server, port, password: need(v, "password")?, sni, skip_cert_verify, layer: transport(v)? },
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
                skip_cert_verify,
                layer: transport(v)?,
                alter_id: s(v, "alterId").map(|a| a.parse().map_err(|_| anyhow!("invalid VMess alterId"))).transpose()?.unwrap_or(0),
            }
        }
        "vless" => {
            let flow = s(v, "flow").filter(|f| !f.is_empty());
            if let Some(f) = flow.as_deref().filter(|f| !crate::proxy::vision::is_vision(f)) {
                bail!("VLESS flow {f:?} not supported");
            }
            let reality = v.get("reality-opts").map(|options| reality(options, sni.as_deref().unwrap_or_default())).transpose()?;
            ProxyDef::Vless { server, port, uuid: need(v, "uuid")?, tls: flag(v, "tls"), sni, skip_cert_verify, layer: transport(v)?, reality, flow }
        }
        "anytls" => {
            let alpn = anytls_alpn(v)?;
            ProxyDef::AnyTls {
                server,
                port,
                password: need(v, "password")?,
                sni,
                skip_cert_verify,
                tfo: flag(v, "tfo"),
                alpn,
                client_fingerprint: s(v, "client-fingerprint"),
                padding_scheme: s(v, "padding-scheme").map(|s| crate::proxy::anytls::normalize_padding_scheme(&s)).transpose()?,
                udp: v.get("udp").is_none() || flag(v, "udp"),
            }
        }
        "hysteria2" => {
            let obfs = match s(v, "obfs").as_deref() {
                None | Some("none") => None,
                Some("salamander") => Some(need(v, "obfs-password")?),
                Some(other) => bail!("hysteria2 obfs {other:?} not supported"),
            };
            let (ports, hop_interval) = (hop_ports(v)?, hop_interval(v)?);
            let rate = |key: &str| s(v, key).map(|r| crate::proxy::hysteria::parse_rate_mbps(&r)).transpose().map(|r| r.filter(|r| *r > 0));
            let password = need(v, "password")?;
            let (up_mbps, down_mbps) = (rate("up")?, rate("down")?);
            ProxyDef::Hysteria2 { server, port, password, sni, skip_cert_verify, obfs, ports, hop_interval, up_mbps, down_mbps }
        }
        "hysteria" => {
            let auth = hysteria_auth(v)?;
            let ports = hop_ports(v)?;
            let alpn = match v.get("alpn") {
                Some(Value::Sequence(list)) => list.first().and_then(Value::as_str).map(str::to_string),
                _ => s(v, "alpn"),
            };
            ProxyDef::Hysteria {
                server,
                port,
                auth,
                sni,
                skip_cert_verify,
                obfs: s(v, "obfs"),
                alpn,
                up_mbps: crate::proxy::hysteria::parse_rate_mbps(&need(v, "up")?)?,
                down_mbps: crate::proxy::hysteria::parse_rate_mbps(&need(v, "down")?)?,
                ports,
                hop_interval: hop_interval(v)?,
            }
        }
        other => bail!("{other} not supported"),
    })
}

/// The options read by name for the types whose own parser takes `key=value` parameters.
fn parameters(kind: &str, v: &Value, sni: Option<String>) -> Result<std::collections::HashMap<String, String>> {
    let mut params = std::collections::HashMap::new();
    let keys: &[&str] = match kind {
        "tuic" => &[
            "uuid",
            "password",
            "sni",
            "skip-cert-verify",
            "udp-relay-mode",
            "congestion-controller",
            "congestion-control",
            "disable-sni",
            "heartbeat-interval",
            "request-timeout",
        ],
        "juicity" => &["uuid", "password", "skip-cert-verify", "congestion-controller", "pinned-certchain-sha256"],
        "mieru" => &["username", "password", "transport", "port-range"],
        "wireguard" => &["private-key", "public-key", "pre-shared-key", "mtu", "keepalive", "local-address"],
        "snell" => &["psk", "version", "reuse", "udp-port"],
        "ssh" => &["username", "password", "private-key", "host-key", "known-hosts"],
        _ => &["username", "password", "sni", "skip-cert-verify", "path", "mtu", "http-version", "local-address", "client-cert", "client-key", "ca-cert"],
    };
    for key in keys {
        if let Some(value) = s(v, key) {
            params.insert(if *key == "pre-shared-key" { "preshared-key".into() } else { key.to_string() }, value);
        }
    }
    if kind == "tuic" {
        if let Some(value) = v.get("alpn") {
            let values = value.as_sequence().map_or_else(|| vec![value], |values| values.iter().collect());
            let values = values.iter().map(|value| value.as_str().ok_or_else(|| anyhow!("TUIC alpn must contain text"))).collect::<Result<Vec<_>>>()?;
            if values.iter().any(|value| value.is_empty() || value.len() > 255 || value.contains('|')) {
                bail!("invalid TUIC ALPN protocol");
            }
            params.insert("alpn".into(), values.join("|"));
        }
    }
    if let Some(sni) = sni {
        params.insert("sni".into(), sni);
    }
    if kind == "wireguard" {
        if let Some(keepalive) = s(v, "persistent-keepalive") {
            if params.insert("keepalive".into(), keepalive).is_some() {
                bail!("duplicate WireGuard keepalive option");
            }
        }
        if let Some(allowed) = v.get("allowed-ips") {
            validate_wireguard_routes(allowed)?;
        }
    }
    if kind == "wireguard" || kind == "masque" {
        let mut addresses = Vec::new();
        if let Some(ip) = s(v, "ip") {
            addresses.push(if ip.contains('/') { ip } else { format!("{ip}/32") });
        }
        if let Some(ip) = s(v, "ipv6") {
            addresses.push(if ip.contains('/') { ip } else { format!("{ip}/128") });
        }
        if !addresses.is_empty() {
            params.insert("local-address".into(), addresses.join("|"));
        }
        if let Some(values) = v.get("reserved").and_then(Value::as_sequence) {
            params.insert("reserved".into(), values.iter().map(|v| v.as_u64().unwrap_or(256).to_string()).collect::<Vec<_>>().join("|"));
        }
    }
    if let Some(obfs) = v.get("obfs-opts") {
        if kind != "snell" && !obfs.is_null() {
            bail!("unexpected obfs-opts");
        }
        if let Some(mode) = s(obfs, "mode") {
            params.insert("obfs".into(), mode);
        }
        if let Some(host) = s(obfs, "host") {
            params.insert("obfs-host".into(), host);
        }
    }
    if kind == "juicity" {
        for alias in ["congestion-control", "congestion_control"] {
            if let Some(value) = s(v, alias) {
                params.insert("congestion-controller".into(), value);
            }
        }
        if let Some(value) = s(v, "pinned_certchain_sha256") {
            params.insert("pinned-certchain-sha256".into(), value);
        }
    }
    Ok(params)
}

fn reality(options: &Value, sni: &str) -> Result<crate::config::RealityDef> {
    let def = crate::config::RealityDef { public_key: need(options, "public-key")?, short_id: s(options, "short-id").unwrap_or_default() };
    crate::proxy::reality::RealityOpts::parse(&def.public_key, &def.short_id, sni)?;
    Ok(def)
}

fn anytls_alpn(v: &Value) -> Result<Vec<String>> {
    match v.get("alpn") {
        None => Ok(Vec::new()),
        Some(Value::Sequence(items)) => items.iter().map(|v| v.as_str().map(str::to_string).ok_or_else(|| anyhow!("bad anytls alpn"))).collect(),
        Some(Value::String(s)) => Ok(s.split([',', '|']).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string).collect()),
        _ => bail!("bad anytls alpn"),
    }
}

/// `auth-str` as it is, or `auth` in base64.
fn hysteria_auth(v: &Value) -> Result<String> {
    if let Some(text) = s(v, "auth-str").or_else(|| s(v, "auth_str")) {
        return Ok(text);
    }
    let Some(encoded) = s(v, "auth") else { return Ok(String::new()) };
    let bytes = base64::engine::general_purpose::STANDARD.decode(encoded.trim()).map_err(|_| anyhow!("hysteria auth is not base64"))?;
    String::from_utf8(bytes).map_err(|_| anyhow!("hysteria auth is not text"))
}

fn hop_ports(v: &Value) -> Result<Option<String>> {
    let ports = s(v, "ports");
    if let Some(ports) = &ports {
        crate::proxy::udphop::parse_ports(ports)?;
    }
    Ok(ports)
}

fn hop_interval(v: &Value) -> Result<Option<u64>> {
    s(v, "hop-interval").map(|i| i.parse().map_err(|_| anyhow!("bad hop-interval {i:?}"))).transpose()
}

/// `alpn` and `client-fingerprint` for the types that run over a TLS stream.
fn tls_options(kind: &str, v: &Value) -> Result<Option<crate::transport::TlsOptions>> {
    let over_tls = matches!(kind, "trojan" | "vmess" | "vless" | "socks5" | "http" | "https" | "http2");
    let check =
        crate::proxy::server_check::ServerCheck::new("fingerprint", s(v, "fingerprint").filter(|_| crate::config::checks_certificate(kind)).as_deref(), None)?;
    if !over_tls || (v.get("alpn").is_none() && v.get("client-fingerprint").is_none()) {
        return Ok((!check.is_default()).then(|| crate::transport::TlsOptions { check, ..Default::default() }));
    }
    let alpn = v
        .get("alpn")
        .map(|value| -> Result<Vec<String>> {
            let values = value.as_sequence().map_or_else(|| vec![value], |values| values.iter().collect());
            values
                .into_iter()
                .map(|value| {
                    let value = value.as_str().ok_or_else(|| anyhow!("TLS alpn must contain text"))?;
                    if value.is_empty() || value.len() > 255 || value.contains('|') {
                        bail!("invalid TLS ALPN protocol");
                    }
                    Ok(value.to_string())
                })
                .collect()
        })
        .transpose()?;
    let fingerprint = v
        .get("client-fingerprint")
        .filter(|value| !value.is_null())
        .map(|value| value.as_str().map(String::from).ok_or_else(|| anyhow!("client-fingerprint must be text")))
        .transpose()?;
    Ok(Some(crate::transport::TlsOptions { alpn, client_fingerprint: fingerprint, check }))
}

/// mihomo's node options per type (`resources/mihomo-node-options.json`, generated from its
/// source by `scripts/ci/mihomo_options.py`; the weekly node check fails when mihomo changes).
struct Contract {
    options: HashSet<String>,
    maps: HashMap<String, HashSet<String>>,
}

fn contract(kind: &str) -> Option<&'static Contract> {
    static TABLE: std::sync::OnceLock<HashMap<String, Contract>> = std::sync::OnceLock::new();
    TABLE
        .get_or_init(|| {
            let doc: serde_json::Value = serde_json::from_str(include_str!("../resources/mihomo-node-options.json")).expect("mihomo node options");
            let list = |v: &serde_json::Value| v.as_array().into_iter().flatten().filter_map(|k| k.as_str().map(str::to_string)).collect();
            doc["nodes"]
                .as_object()
                .expect("nodes")
                .iter()
                .map(|(kind, node)| {
                    (
                        kind.clone(),
                        Contract {
                            options: list(&node["options"]),
                            maps: node["maps"].as_object().into_iter().flatten().map(|(name, keys)| (name.clone(), list(keys))).collect(),
                        },
                    )
                })
                .collect()
        })
        .get(match kind {
            "trust-tunnel" => "trusttunnel",
            other => other,
        })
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
        if let Some(inner) = inner.as_mapping_mut() {
            dash_keys(inner);
        }
    }
    let keys: Vec<(String, Value)> = map.iter().filter_map(|(k, v)| Some((k.as_str()?.to_string(), v.clone()))).collect();
    for (key, value) in &keys {
        if matches!(key.as_str(), "name" | "type" | "server" | "port" | "udp" | "dialer-proxy")
            || specific.contains(&key.as_str())
            || is_default_option(&kind, key, value)
        {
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
                if DEGRADABLE_NESTED.contains(&(*name, key.as_str())) && !explicitly_disabled(&value) && !value.is_null() {
                    ignored.push(path);
                }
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
    let renamed: Vec<(String, String)> =
        map.keys().filter_map(Value::as_str).filter(|k| k.contains('_')).map(|k| (k.to_string(), k.replace('_', "-"))).collect();
    for (from, to) in renamed {
        if map.contains_key(to.as_str()) {
            continue;
        }
        if let Some(value) = map.remove(from.as_str()) {
            map.insert(Value::String(to), value);
        }
    }
}

/// The report key for an entry that could not be used: an unknown type, the option the
/// error names (or whose value it names, as in `transport "kcp"`; only the key is
/// reported), or `node:invalid`.
fn failure_key(v: &Value, error: &anyhow::Error) -> String {
    let Some(kind) = s(v, "type") else { return "node:invalid".into() };
    if specific_options(&kind).is_none() {
        return crate::subscription::issue_key("node-type", &kind);
    }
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
    let position = |word: &str| text.split(|c: char| !(c.is_ascii_alphanumeric() || matches!(c, '-' | '_'))).position(|w| w.eq_ignore_ascii_case(word));
    let named = paths
        .iter()
        .filter_map(|path| {
            let at = path.split('.').map(position).collect::<Option<Vec<_>>>()?;
            Some((at.into_iter().min()?, std::cmp::Reverse(path.matches('.').count()), path))
        })
        .min()
        .map(|(_, _, path)| path)
        .or_else(|| {
            paths
                .iter()
                .filter(|p| !p.contains('.'))
                .find(|key| s(v, key).or_else(|| s(v, &key.replace('-', "_"))).is_some_and(|value| crate::subscription::names_word(&text, &value)))
        });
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
mod tests;
