//! Share links (`ss://`, `vmess://`, `hysteria2://` …) read into nodes.

use super::*;

pub(super) fn b64(s: &str) -> Option<Vec<u8>> {
    use base64::engine::general_purpose::{STANDARD_NO_PAD, URL_SAFE_NO_PAD};
    let s: String = s.chars().filter(|c| !c.is_whitespace()).collect();
    let s = s.trim_end_matches('=');
    STANDARD_NO_PAD.decode(s).or_else(|_| URL_SAFE_NO_PAD.decode(s)).ok()
}

pub(super) fn b64_str(s: &str) -> Option<String> {
    String::from_utf8(b64(s)?).ok()
}

/// Pieces of `scheme://userinfo@host:port?query#name`.
pub(super) struct Link {
    pub(super) user: Option<String>,
    pub(super) host: String,
    pub(super) port: u16,
    pub(super) query: Query,
    pub(super) name: Option<String>,
}

/// A link's query parameters, keys lowercased. Every key a parser looks at counts as
/// recognized; the rest are reported as left out of the node.
#[derive(Default)]
pub(super) struct Query {
    pub(super) map: HashMap<String, String>,
    pub(super) read: std::cell::RefCell<HashSet<String>>,
}

impl Query {
    fn parse(query: &str) -> Self {
        let map = query.split('&').filter_map(|kv| kv.split_once('=')).map(|(k, v)| (k.to_ascii_lowercase(), percent_decode(v))).collect();
        Query { map, read: Default::default() }
    }

    fn get(&self, key: &str) -> Option<&String> {
        self.read.borrow_mut().insert(key.to_string());
        self.map.get(key)
    }

    fn remove(&mut self, key: &str) -> Option<String> {
        self.read.get_mut().insert(key.to_string());
        self.map.remove(key)
    }

    fn pairs(&self) -> Vec<(String, String)> {
        self.map.iter().map(|(k, v)| (k.clone(), v.clone())).collect()
    }

    /// Keys no parser looked at. An empty or `none` value says nothing, so it is not counted.
    fn unread(&self) -> Vec<String> {
        let read = self.read.borrow();
        let mut keys: Vec<String> = self
            .map
            .iter()
            .filter(|(key, value)| !read.contains(key.as_str()) && !value.is_empty() && !value.eq_ignore_ascii_case("none"))
            .map(|(key, _)| key.clone())
            .collect();
        keys.sort();
        keys
    }
}

/// A node from a link: its name, the node, and the options it is used without.
type LinkNode = (Option<String>, ProxyDef, Vec<String>);

pub(super) fn split_link(body: &str) -> Result<Link> {
    let (body, name) = match body.split_once('#') {
        Some((b, n)) => (b, Some(percent_decode(n)).filter(|n| !n.is_empty())),
        None => (body, None),
    };
    let (main, query_str) = body.split_once('?').unwrap_or((body, ""));
    let main = main.trim_end_matches('/');
    let (user, hostport) = match main.rsplit_once('@') {
        Some((u, h)) => (Some(crate::api::uri_decode(u)), h),
        None => (None, main),
    };
    let (host, port) = if let Some(rest) = hostport.strip_prefix('[') {
        let (h, p) = rest.split_once("]:").ok_or_else(|| anyhow!("bad host"))?;
        (h.to_string(), p)
    } else {
        let (h, p) = hostport.rsplit_once(':').ok_or_else(|| anyhow!("missing port"))?;
        (h.to_string(), p)
    };
    let port = port.trim_end_matches('/').parse().map_err(|_| anyhow!("bad port {port:?}"))?;
    Ok(Link { user, host, port, query: Query::parse(query_str), name })
}

fn truthy(v: Option<&String>) -> bool {
    matches!(v.map(String::as_str), Some("1" | "true"))
}

/// `type=ws` plus `path`/`host` query parameters, shared by vless:// and trojan://.
/// `h2` / `http` transport hosts: comma separated in share links, `|` inside Sluice.
fn h2_layer(path: Option<String>, host: Option<String>) -> Result<Layer> {
    let hosts: Vec<String> = host.map(|h| h.split(',').map(str::trim).filter(|h| !h.is_empty()).map(String::from).collect()).unwrap_or_default();
    if hosts.iter().any(|h| h.contains(['|', '"'])) {
        bail!("h2 host contains | or \"");
    }
    Ok(Layer::H2(crate::transport::H2Opts { path: path.filter(|p| !p.is_empty()).unwrap_or_else(|| "/".into()), hosts }))
}

fn layer_from_query(q: &Query) -> Result<Option<Layer>> {
    match q.get("type").map(String::as_str) {
        None | Some("tcp") if q.get("headertype").map(String::as_str) == Some("http") => Ok(Some(Layer::HttpHeader(WsOpts {
            path: q.get("path").and_then(|p| p.split(',').next()).filter(|p| !p.is_empty()).unwrap_or("/").into(),
            host: q.get("host").and_then(|h| h.split(',').next()).filter(|h| !h.is_empty()).map(str::to_string),
            headers: Vec::new(),
        }))),
        None | Some("tcp") => Ok(None),
        Some("ws") => Ok(Some(Layer::Ws(WsOpts {
            path: q.get("path").cloned().unwrap_or_else(|| "/".into()),
            host: q.get("host").cloned().filter(|h| !h.is_empty()),
            headers: Vec::new(),
        }))),
        Some("httpupgrade") => Ok(Some(Layer::HttpUpgrade(WsOpts {
            path: q.get("path").cloned().unwrap_or_else(|| "/".into()),
            host: q.get("host").cloned().filter(|h| !h.is_empty()),
            headers: Vec::new(),
        }))),
        Some("h2" | "http") => Ok(Some(h2_layer(q.get("path").cloned(), q.get("host").cloned())?)),
        Some("grpc") => {
            // `mode=gun` is gRPC's ordinary mode, what Sluice speaks; only `multi` is left out.
            if q.map.get("mode").is_some_and(|m| m.eq_ignore_ascii_case("gun")) {
                q.get("mode");
            }
            Ok(Some(Layer::Grpc { service: q.get("servicename").cloned().unwrap_or_default() }))
        }
        Some("xhttp" | "splithttp") => {
            let mut x = XhttpOpts { host: q.get("host").cloned().filter(|h| !h.is_empty()), ..Default::default() };
            x.path = q.get("path").cloned().unwrap_or(x.path);
            x.mode = XhttpMode::parse(q.get("mode").map_or("", String::as_str))?;
            // `extra` is the JSON of further XHTTP settings; only the padding range matters here.
            let extra: Option<serde_json::Value> = q.get("extra").and_then(|e| serde_json::from_str(e).ok());
            match extra.as_ref().map(|e| &e["xPaddingBytes"]) {
                Some(serde_json::Value::String(p)) => x.padding = XhttpOpts::parse_padding(p)?,
                Some(serde_json::Value::Number(n)) => x.padding = XhttpOpts::parse_padding(&n.to_string())?,
                Some(serde_json::Value::Object(o)) => {
                    let get = |k: &str| o.get(k).and_then(|v| v.as_u64()).ok_or_else(|| anyhow!("xhttp padding {k} must be an unsigned integer"));
                    let (a, b) = (get("from")?, get("to")?);
                    x.padding = XhttpOpts::parse_padding(&format!("{a}-{b}"))?;
                }
                _ => {}
            }
            Ok(Some(Layer::Xhttp(x)))
        }
        Some(other) => bail!("transport {other:?} not supported yet"),
    }
}

fn parse_ss(body: &str) -> Result<LinkNode> {
    // SIP002: base64(method:password)@host:port; legacy: base64(method:password@host:port).
    let (main, name) = body.split_once('#').map_or((body, None), |(m, n)| (m, Some(percent_decode(n))));
    let main = main.split('?').next().unwrap_or(main);
    let sip002 = main.contains('@');
    let expanded = if sip002 {
        main.trim_end_matches('/').to_string()
    } else {
        b64_str(main).or_else(|| main.strip_suffix('/').and_then(b64_str)).ok_or_else(|| anyhow!("bad ss link"))?
    };
    // Decode legacy credentials separately: base64 '/' and decoded passwords
    // containing '?' are data, not URI path/query delimiters.
    let (user, authority) = expanded.rsplit_once('@').ok_or_else(|| anyhow!("ss link without credentials"))?;
    let user = if sip002 { crate::api::uri_decode(user) } else { user.to_string() };
    let l = split_link(authority)?;
    let creds = if user.contains(':') { user } else { b64_str(&user).ok_or_else(|| anyhow!("bad ss credentials"))? };
    let (method, password) = creds.split_once(':').ok_or_else(|| anyhow!("bad ss credentials"))?;
    // SIP002 `?plugin=name;opt=v;flag` (percent-encoded).
    let query = Query::parse(body.split('#').next().and_then(|b| b.split_once('?')).map_or("", |(_, q)| q));
    let plugin = query.get("plugin").cloned().filter(|p| !p.is_empty());
    let plugin = match plugin {
        Some(p) => {
            let (name, opts) = p.split_once(';').unwrap_or((&p, ""));
            Some(crate::proxy::obfs::SsPlugin::parse(name, opts)?)
        }
        None => None,
    };
    let def = ProxyDef::Shadowsocks { server: l.host, port: l.port, method: method.into(), password: password.into(), plugin };
    Ok((name.filter(|n| !n.is_empty()), def, query.unread()))
}

fn parse_vmess(body: &str) -> Result<LinkNode> {
    let json: serde_json::Value = serde_json::from_str(&b64_str(body).ok_or_else(|| anyhow!("bad vmess base64"))?)?;
    let read = std::cell::RefCell::new(HashSet::from(["v".to_string()]));
    let field = |k: &str| {
        read.borrow_mut().insert(k.to_string());
        match &json[k] {
            serde_json::Value::String(s) => Some(s.clone()).filter(|s| !s.is_empty()),
            serde_json::Value::Number(n) => Some(n.to_string()),
            _ => None,
        }
    };
    let layer = match field("net").as_deref() {
        // v2rayN writes TCP with HTTP camouflage as `net: tcp, type: http`.
        None | Some("tcp") if field("type").as_deref() == Some("http") => Some(Layer::HttpHeader(WsOpts {
            path: field("path").and_then(|p| p.split(',').next().map(str::to_string)).filter(|p| !p.is_empty()).unwrap_or_else(|| "/".into()),
            host: field("host").and_then(|h| h.split(',').next().map(str::to_string)).filter(|h| !h.is_empty()),
            headers: Vec::new(),
        })),
        None | Some("tcp") => None,
        Some("ws") => Some(Layer::Ws(WsOpts { path: field("path").unwrap_or_else(|| "/".into()), host: field("host"), headers: Vec::new() })),
        Some("httpupgrade") => Some(Layer::HttpUpgrade(WsOpts { path: field("path").unwrap_or_else(|| "/".into()), host: field("host"), headers: Vec::new() })),
        Some("h2" | "http") => Some(h2_layer(field("path"), field("host"))?),
        Some("grpc") => Some(Layer::Grpc { service: field("path").unwrap_or_default() }),
        Some("xhttp" | "splithttp") => {
            let mode = XhttpMode::parse(field("type").as_deref().filter(|t| *t != "none").unwrap_or(""))?;
            Some(Layer::Xhttp(XhttpOpts { path: field("path").unwrap_or_else(|| "/".into()), host: field("host"), mode, ..Default::default() }))
        }
        Some(other) => bail!("transport {other:?} not supported yet"),
    };
    let server = field("add").ok_or_else(|| anyhow!("vmess link without address"))?;
    let method = field("scy").unwrap_or_else(|| "auto".into());
    crate::proxy::vmess::Security::parse(&method)?;
    let def = ProxyDef::Vmess {
        port: field("port").and_then(|p| p.parse().ok()).ok_or_else(|| anyhow!("vmess link without port"))?,
        uuid: field("id").ok_or_else(|| anyhow!("vmess link without id"))?,
        method,
        tls: field("tls").as_deref() == Some("tls"),
        sni: field("sni").or_else(|| field("host")),
        // Not in the v2rayN format proper, but common in generated links.
        skip_cert_verify: field("allowInsecure").is_some_and(|v| v == "1" || v == "true") || field("verify_cert").is_some_and(|v| v == "false"),
        layer,
        server,
        alter_id: field("aid").and_then(|a| a.parse().ok()).unwrap_or(0),
    };
    let pin = PINS.iter().chain(&["pinSHA256"]).find_map(|key| Some((*key, field(key)?)));
    let def = match pin {
        Some((key, pin)) => with_pin(def, &key.to_ascii_lowercase(), &pin)?,
        None => def,
    };
    let name = field("ps");
    // An alterId that is not a number is left at 0.
    let bad_aid = field("aid").is_some_and(|a| a.parse::<u16>().is_err());
    let read = read.borrow().clone();
    let mut unread: Vec<String> = json
        .as_object()
        .into_iter()
        .flatten()
        .filter(|(key, value)| {
            !read.contains(key.as_str())
                && !matches!(value, serde_json::Value::Null)
                && value.as_str().is_none_or(|v| !v.is_empty() && !v.eq_ignore_ascii_case("none"))
        })
        .map(|(key, _)| key.clone())
        .collect();
    if bad_aid {
        unread.push("aid".into());
    }
    unread.sort();
    Ok((name, def, unread))
}

fn parse_vless(body: &str) -> Result<LinkNode> {
    let l = split_link(body)?;
    let q = &l.query;
    if let Some(encryption) = q.get("encryption").filter(|e| !e.is_empty() && !e.eq_ignore_ascii_case("none")) {
        bail!("VLESS encryption {encryption:?} not supported");
    }
    let flow = q.get("flow").cloned().filter(|f| !f.is_empty());
    if let Some(f) = flow.as_deref().filter(|f| !crate::proxy::vision::is_vision(f)) {
        bail!("VLESS flow {f:?} not supported");
    }
    let reality = match q.get("security").map(String::as_str) {
        Some("reality") => {
            let def = crate::config::RealityDef {
                public_key: q.get("pbk").cloned().ok_or_else(|| anyhow!("REALITY link without pbk"))?,
                short_id: q.get("sid").cloned().unwrap_or_default(),
            };
            // Reject bad parameters here, so one bad node can't fail the whole config later.
            let sni = q.get("sni").map(String::as_str).unwrap_or_default();
            crate::proxy::reality::RealityOpts::parse(&def.public_key, &def.short_id, sni)?;
            Some(def)
        }
        _ => None,
    };
    let def = ProxyDef::Vless {
        reality,
        flow,
        uuid: l.user.ok_or_else(|| anyhow!("vless link without uuid"))?,
        tls: q.get("security").is_some_and(|s| s == "tls"),
        sni: q.get("sni").cloned().filter(|s| !s.is_empty()),
        skip_cert_verify: truthy(q.get("allowinsecure")),
        layer: layer_from_query(q)?,
        server: l.host,
        port: l.port,
    };
    let def = pinned(def, q)?;
    Ok((l.name, def, l.query.unread()))
}

fn parse_trojan(body: &str) -> Result<LinkNode> {
    let l = split_link(body)?;
    let q = &l.query;
    // Trojan always runs over TLS: `security=tls` says so; anything else (REALITY) it cannot do.
    if let Some(security) = q.get("security").filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("tls") && !s.eq_ignore_ascii_case("none")) {
        bail!("unsupported trojan URL option security={security}");
    }
    let def = ProxyDef::Trojan {
        password: l.user.ok_or_else(|| anyhow!("trojan link without password"))?,
        sni: q.get("sni").or(q.get("peer")).cloned().filter(|s| !s.is_empty()),
        skip_cert_verify: truthy(q.get("allowinsecure")),
        layer: layer_from_query(q)?,
        server: l.host,
        port: l.port,
    };
    let def = pinned(def, q)?;
    Ok((l.name, def, l.query.unread()))
}

fn parse_anytls(body: &str) -> Result<LinkNode> {
    // `split_link` decodes userinfo as a URI component: a literal '+' stays a password byte.
    let l = split_link(body)?;
    if l.host.is_empty() {
        bail!("anytls link without host");
    }
    let q = &l.query;
    let def = ProxyDef::AnyTls {
        server: l.host,
        port: l.port,
        client_fingerprint: None,
        padding_scheme: None,
        password: l.user.ok_or_else(|| anyhow!("anytls link without password"))?,
        sni: q.get("sni").cloned().filter(|s| !s.is_empty()),
        skip_cert_verify: truthy(q.get("insecure")) || truthy(q.get("allowinsecure")),
        tfo: truthy(q.get("tfo")),
        alpn: q.get("alpn").map_or_else(Vec::new, |s| s.split([',', '|']).filter(|s| !s.is_empty()).map(str::to_string).collect()),
        udp: !matches!(q.get("udp").map(String::as_str), Some("false" | "0")),
    };
    let def = pinned(def, q)?;
    Ok((l.name, def, l.query.unread()))
}

/// The certificate a link pins, around its node: without it a link that also says `insecure=1`
/// would accept any server.
fn pinned(def: ProxyDef, q: &Query) -> Result<ProxyDef> {
    // `fingerprint` is as often the browser to look like.
    let digest = q.map.get("fingerprint").is_some_and(|value| value.bytes().filter(u8::is_ascii_hexdigit).count() == 64);
    let keys = PINS.into_iter().chain(digest.then_some("fingerprint"));
    let found = keys.filter_map(|key| Some((key, q.get(key)?))).find(|(_, pin)| !pin.is_empty());
    match found {
        Some((key, pin)) => with_pin(def, key, pin),
        None => Ok(def),
    }
}

/// What links call the pin: Hysteria 2's own name, taken over by other clients, and Xray's.
const PINS: [&str; 2] = ["pinsha256", "pcs"];

/// Whether an option nothing read asks for a certificate to be pinned, under any other name.
fn is_pin(key: &str) -> bool {
    let name: String = key.chars().filter(char::is_ascii_alphanumeric).collect::<String>().to_ascii_lowercase();
    PINS.contains(&name.as_str())
        || ["pinned", "certsha", "certificatesha", "certfingerprint", "certificatefingerprint", "peercert", "publickeysha"]
            .iter()
            .any(|word| name.contains(word))
}

fn with_pin(def: ProxyDef, key: &str, pin: &str) -> Result<ProxyDef> {
    if let ProxyDef::Vmess { tls: false, .. }
    | ProxyDef::Vless { tls: false, reality: None, .. }
    | ProxyDef::Socks5 { tls: false, .. }
    | ProxyDef::HttpConnect { tls: false, .. } = &def
    {
        bail!("{key} on a node without TLS");
    }
    let check = crate::proxy::server_check::ServerCheck::new(key, Some(pin), None)?;
    Ok(ProxyDef::TlsConfigured { inner: Box::new(def), options: crate::transport::TlsOptions { check, ..Default::default() } })
}

/// `host:20000-50000` / `host:443,8443` is a port-hopping spec; the first port stands in
/// as the plain port so split_link can parse the rest.
fn hop_link(body: &str) -> Result<(String, Option<String>)> {
    let end = body.find(['/', '?', '#']).unwrap_or(body.len());
    match body[..end].rsplit_once(':') {
        Some((head, spec)) if spec.contains(['-', ',']) => {
            let first = crate::proxy::udphop::parse_ports(spec)?[0];
            Ok((format!("{head}:{first}{}", &body[end..]), Some(spec.to_string())))
        }
        _ => Ok((body.to_string(), None)),
    }
}

/// `hysteria://host:port?auth=…&peer=sni&insecure=1&upmbps=10&downmbps=50&alpn=hysteria
/// &obfs=xplus&obfsParam=…&protocol=udp#name` (Hysteria v1's URI scheme).
fn parse_hysteria(body: &str) -> Result<LinkNode> {
    let (body, ports) = hop_link(body)?;
    let l = split_link(&body)?;
    let q = &l.query;
    let get = |k: &str| q.get(k).cloned().filter(|v| !v.is_empty());
    if let Some(protocol) = get("protocol").filter(|p| p != "udp") {
        bail!("unsupported hysteria URL option protocol={protocol}");
    }
    let obfs = match get("obfs").as_deref() {
        None | Some("none") => None,
        Some("xplus") => Some(get("obfsparam").or_else(|| get("obfs-password")).ok_or_else(|| anyhow!("hysteria obfs=xplus without obfsParam"))?),
        Some(other) => bail!("unsupported hysteria URL option obfs={other}"),
    };
    let rate = |keys: [&str; 2]| -> Result<u64> {
        let value = keys.iter().find_map(|k| get(k)).ok_or_else(|| anyhow!("hysteria link without {}", keys[0]))?;
        crate::proxy::hysteria::parse_rate_mbps(&value)
    };
    let def = ProxyDef::Hysteria {
        auth: get("auth").or(l.user).unwrap_or_default(),
        sni: get("peer").or_else(|| get("sni")),
        skip_cert_verify: truthy(q.get("insecure")),
        obfs,
        alpn: get("alpn").map(|a| a.split(',').next().unwrap_or_default().to_string()),
        up_mbps: rate(["upmbps", "up"])?,
        down_mbps: rate(["downmbps", "down"])?,
        ports: ports.or_else(|| get("mport")),
        hop_interval: None,
        server: l.host,
        port: l.port,
    };
    let def = pinned(def, q)?;
    Ok((l.name, def, l.query.unread()))
}

fn parse_hy2(body: &str) -> Result<LinkNode> {
    let (body, ports) = hop_link(body)?;
    let l = split_link(&body)?;
    let q = &l.query;
    let obfs = match q.get("obfs").map(String::as_str) {
        None | Some("") | Some("none") => None,
        Some("salamander") => Some(q.get("obfs-password").cloned().ok_or_else(|| anyhow!("salamander without obfs-password"))?),
        Some(other) => bail!("hysteria2 obfs {other:?} not supported"),
    };
    let ports = ports.or_else(|| q.get("mport").cloned().filter(|p| !p.is_empty()));
    if let Some(p) = &ports {
        crate::proxy::udphop::parse_ports(p)?;
    }
    let def = ProxyDef::Hysteria2 {
        password: l.user.ok_or_else(|| anyhow!("hysteria2 link without password"))?,
        sni: q.get("sni").cloned().filter(|s| !s.is_empty()),
        skip_cert_verify: truthy(q.get("insecure")),
        obfs,
        ports,
        hop_interval: None,
        up_mbps: None,
        down_mbps: None,
        server: l.host,
        port: l.port,
    };
    let def = pinned(def, q)?;
    Ok((l.name, def, l.query.unread()))
}

fn parse_standard_proxy(scheme: &str, body: &str) -> Result<LinkNode> {
    let (body, name) = body.split_once('#').map_or((body, None), |(b, n)| (b, Some(percent_decode(n))));
    let (authority, query) = body.split_once('?').unwrap_or((body, ""));
    let authority = authority.trim_end_matches('/');
    let (user, address) = authority.rsplit_once('@').map_or((None, authority), |(u, a)| (Some(u), a));
    if address.contains('/') {
        bail!("proxy links cannot contain a URL path");
    }
    let port = if scheme == "https" {
        443
    } else if scheme.starts_with("socks") {
        1080
    } else {
        80
    };
    let target = crate::util::Target::parse_authority(address, port)?;
    let (username, password) = match user {
        Some(value) => {
            let (user, password) = if let Some((user, password)) = value.split_once(':') {
                (crate::api::uri_decode(user), crate::api::uri_decode(password))
            } else if scheme.starts_with("socks") {
                let decoded = b64_str(value).ok_or_else(|| anyhow!("SOCKS5 credentials need username:password"))?;
                let (user, password) = decoded.split_once(':').ok_or_else(|| anyhow!("SOCKS5 credentials need username:password"))?;
                (user.to_string(), password.to_string())
            } else {
                (crate::api::uri_decode(value), String::new())
            };
            (Some(user), Some(password))
        }
        None => (None, None),
    };
    let query = Query::parse(query);
    let tls = scheme == "https" || scheme == "socks5-tls" || truthy(query.get("tls"));
    let sni = query.get("sni").or_else(|| query.get("peer")).cloned();
    let skip_cert_verify = truthy(query.get("insecure")) || truthy(query.get("allowinsecure"));
    let server = target.host_str();
    let port = target.port;
    let proxy = if scheme.starts_with("socks") {
        ProxyDef::Socks5 { server, port, username, password, tls, sni, skip_cert_verify }
    } else {
        ProxyDef::HttpConnect { server, port, username, password, tls, sni, skip_cert_verify }
    };
    let proxy = pinned(proxy, &query)?;
    Ok((name, proxy, query.unread()))
}

pub fn parse_link(line: &str) -> Result<(Option<String>, ProxyDef)> {
    parse_link_reporting(line).map(|(name, def, _)| (name, def))
}

/// A link as a node, and the query options it is used without: those its parser did not
/// read. A value Sluice cannot honour leaves the node out.
pub(crate) fn parse_link_reporting(line: &str) -> Result<LinkNode> {
    let node = parse_link_exact(line)?;
    // Left off, the node would trust a server its owner ruled out.
    match node.2.iter().find(|key| is_pin(key)) {
        Some(key) => bail!("unsupported proxy parameter(s): {key}"),
        None => Ok(node),
    }
}

fn parse_link_exact(line: &str) -> Result<LinkNode> {
    let (scheme, body) = line.split_once("://").ok_or_else(|| anyhow!("not a link"))?;
    match scheme.to_ascii_lowercase().as_str() {
        kind @ ("socks" | "socks5" | "socks5-tls" | "http" | "https") => parse_standard_proxy(kind, body),
        "tuic" => {
            let link = split_link(body)?;
            let mut params = std::collections::HashMap::new();
            let (uuid, password) = link
                .user
                .as_deref()
                .ok_or_else(|| anyhow!("TUIC link requires userinfo"))?
                .split_once(':')
                .ok_or_else(|| anyhow!("TUIC v5 link requires uuid:password"))?;
            params.insert("uuid".into(), uuid.into());
            params.insert("password".into(), password.into());
            for (key, value) in link.query.pairs() {
                // Panels and mihomo write these with `_` (`udp_relay_mode`) as often as with `-`.
                let target = match key.replace('_', "-").as_str() {
                    name @ ("sni" | "udp-relay-mode" | "disable-sni" | "heartbeat-interval" | "request-timeout") => name.to_string(),
                    "congestion-control" | "congestion-controller" => "congestion-controller".into(),
                    "allow-insecure" | "insecure" => "skip-cert-verify".into(),
                    "alpn" => {
                        link.query.get(&key);
                        params.insert("alpn".into(), value.split(',').collect::<Vec<_>>().join("|"));
                        continue;
                    }
                    _ => continue,
                };
                link.query.get(&key);
                params.insert(target, value);
            }
            let def = ProxyDef::Tuic(crate::proxy::tuic::Tuic::parse(link.host, link.port, &mut params)?);
            let def = pinned(def, &link.query)?;
            let unread = link.query.unread();
            Ok((link.name, def, unread))
        }
        "juicity" => {
            let link = split_link(body)?;
            let mut params = std::collections::HashMap::new();
            let (uuid, password) = link
                .user
                .as_deref()
                .ok_or_else(|| anyhow!("juicity link requires uuid:password"))?
                .split_once(':')
                .ok_or_else(|| anyhow!("juicity link requires uuid:password"))?;
            params.insert("uuid".into(), uuid.into());
            params.insert("password".into(), password.into());
            for (key, value) in link.query.pairs() {
                let target = match key.as_str() {
                    "sni" => "sni",
                    "congestion_control" | "congestion-control" | "congestion-controller" => "congestion-controller",
                    "allow_insecure" | "allow-insecure" | "insecure" => "skip-cert-verify",
                    "pinned_certchain_sha256" | "pinned-certchain-sha256" => "pinned-certchain-sha256",
                    _ => continue,
                };
                link.query.get(&key);
                params.insert(target.into(), value);
            }
            let unread = link.query.unread();
            Ok((link.name, ProxyDef::Juicity(crate::proxy::juicity::Juicity::parse(link.host, link.port, &mut params)?), unread))
        }
        "ss" => parse_ss(body),
        "ssr" => crate::proxy::ssr::parse_link(line).map(|(name, c)| (name, ProxyDef::Ssr(c), crate::proxy::ssr::unread_link_options(line))),
        "vmess" => parse_vmess(body),
        "vless" => parse_vless(body),
        "trojan" => parse_trojan(body),
        "anytls" => parse_anytls(body),
        "hysteria2" | "hy2" => parse_hy2(body),
        "hysteria" => parse_hysteria(body),
        "wireguard" | "wg" => parse_wireguard(body),
        "ssh" => parse_ssh_link(body),
        "snell" => parse_snell_link(body),
        other => bail!("{other}:// not supported"),
    }
}

/// The first value among several spellings of one query key, removed from the query.
fn take_any(query: &mut Query, keys: &[&str]) -> Option<String> {
    keys.iter().find_map(|key| query.remove(key)).filter(|value| !value.is_empty())
}

/// Options a client adds that change nothing for the node itself.
fn drop_cosmetic(query: &mut Query) {
    for key in ["flag", "remarks", "udp"] {
        query.remove(key);
    }
}

/// `wireguard://<private key>@host:port?publickey=…&address=10.0.0.2/32,fd00::2/128` as written
/// by v2rayN, Hiddify and sing-box share links (also `wg://`).
fn parse_wireguard(body: &str) -> Result<LinkNode> {
    let mut l = split_link(body)?;
    let q = &mut l.query;
    drop_cosmetic(q);
    let mut params = HashMap::new();
    let private = l
        .user
        .take()
        .filter(|k| !k.is_empty())
        .or_else(|| take_any(q, &["privatekey", "private_key", "private-key", "secretkey"]))
        .ok_or_else(|| anyhow!("WireGuard link needs the private key"))?;
    params.insert("private-key".into(), private.replace(' ', "+"));
    let public = take_any(q, &["publickey", "public_key", "public-key", "peer_public_key", "peerpublickey", "pubkey"])
        .ok_or_else(|| anyhow!("WireGuard link needs publickey"))?;
    params.insert("public-key".into(), public.replace(' ', "+"));
    if let Some(psk) = take_any(q, &["presharedkey", "preshared_key", "pre_shared_key", "preshared-key", "psk"]) {
        params.insert("preshared-key".into(), psk.replace(' ', "+"));
    }
    let addresses = take_any(q, &["address", "addresses", "ip", "local_address", "local-address"]).ok_or_else(|| anyhow!("WireGuard link needs address"))?;
    // A bare address is that one host.
    let addresses: Vec<String> = addresses
        .split([',', '|'])
        .map(str::trim)
        .filter(|a| !a.is_empty())
        .map(|a| {
            if a.contains('/') {
                a.to_string()
            } else if a.contains(':') {
                format!("{a}/128")
            } else {
                format!("{a}/32")
            }
        })
        .collect();
    params.insert("local-address".into(), addresses.join("|"));
    if let Some(mtu) = take_any(q, &["mtu"]) {
        params.insert("mtu".into(), mtu);
    }
    if let Some(keepalive) = take_any(q, &["keepalive", "persistent_keepalive", "persistentkeepalive", "persistent-keepalive"]) {
        params.insert("keepalive".into(), keepalive);
    }
    if let Some(reserved) = take_any(q, &["reserved"]) {
        // Either "1,2,3" or the three bytes in base64.
        let bytes: Vec<u8> = if reserved.contains([',', '|']) {
            reserved.split([',', '|']).map(|b| b.trim().parse::<u8>().map_err(|_| anyhow!("bad WireGuard reserved"))).collect::<Result<_>>()?
        } else {
            base64::engine::general_purpose::STANDARD.decode(&reserved).map_err(|_| anyhow!("bad WireGuard reserved"))?
        };
        params.insert("reserved".into(), bytes.iter().map(u8::to_string).collect::<Vec<_>>().join("|"));
    }
    // A full tunnel is the only kind Sluice routes; anything narrower cannot be honoured.
    if let Some(allowed) = take_any(q, &["allowedips", "allowed_ips", "allowed-ips"]) {
        let all = allowed.split(',').map(str::trim).all(|a| matches!(a, "0.0.0.0/0" | "::/0"));
        if !all {
            bail!("WireGuard allowedips other than 0.0.0.0/0 and ::/0 are not supported");
        }
    }
    let unread = l.query.unread();
    Ok((l.name, ProxyDef::WireGuard(crate::proxy::wireguard::Config::parse(l.host, l.port, &mut params)?), unread))
}

/// `ssh://user:password@host:port?hk=<host key or SHA256 fingerprint>`. A raw OpenSSH public
/// host key is turned into its SHA256 pin; private keys go in the profile as a file path.
fn parse_ssh_link(body: &str) -> Result<LinkNode> {
    let mut l = split_link(body)?;
    let q = &mut l.query;
    drop_cosmetic(q);
    let user = l.user.take().ok_or_else(|| anyhow!("SSH link needs user"))?;
    let (username, password) = match user.split_once(':') {
        Some((u, p)) => (u.to_string(), Some(p.to_string()).filter(|p| !p.is_empty())),
        None => (user, None),
    };
    if username.is_empty() {
        bail!("SSH link needs user");
    }
    let mut params = HashMap::from([("username".to_string(), username)]);
    if let Some(password) = password.or_else(|| take_any(q, &["password", "pass"])) {
        params.insert("password".into(), password);
    }
    if take_any(q, &["pk", "privatekey", "private_key", "private-key"]).is_some() {
        bail!("SSH links cannot carry a private key; add it to the profile as private-key=<file>");
    }
    if let Some(key) = take_any(q, &["hk", "hostkey", "host_key", "host-key", "fingerprint"]) {
        let key = key.split(',').next().unwrap_or_default().trim().to_string();
        let pin = if key.starts_with("SHA256:") {
            key
        } else {
            russh::keys::ssh_key::PublicKey::from_openssh(&key)
                .map_err(|_| anyhow!("SSH host key must be SHA256:… or an OpenSSH public key"))?
                .fingerprint(russh::keys::ssh_key::HashAlg::Sha256)
                .to_string()
        };
        params.insert("host-key".into(), pin);
    }
    let unread = l.query.unread();
    Ok((l.name, ProxyDef::Ssh(crate::proxy::ssh::SshConfig::parse(l.host, l.port, &mut params)?), unread))
}

/// `snell://psk@host:port?version=4&obfs=http&obfs-host=www.bing.com&reuse=true&udp-port=…`.
fn parse_snell_link(body: &str) -> Result<LinkNode> {
    let mut l = split_link(body)?;
    let q = &mut l.query;
    drop_cosmetic(q);
    let psk = l.user.take().filter(|p| !p.is_empty()).or_else(|| take_any(q, &["psk"])).ok_or_else(|| anyhow!("Snell link needs psk"))?;
    let mut params = HashMap::from([("psk".to_string(), psk)]);
    for (target, keys) in [
        ("version", &["version", "v"][..]),
        ("obfs", &["obfs", "obfs-mode"][..]),
        ("obfs-host", &["obfs-host", "obfshost", "obfs_host", "host"][..]),
        ("reuse", &["reuse"][..]),
        ("udp-port", &["udp-port", "udpport", "udp_port"][..]),
    ] {
        if let Some(value) = take_any(q, keys) {
            params.insert(target.into(), value);
        }
    }
    let unread = l.query.unread();
    Ok((l.name, ProxyDef::Snell(crate::proxy::snell::Config::parse(l.host, l.port, &mut params)?), unread))
}
