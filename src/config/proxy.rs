//! One node: its options as defined and the `[Proxy]` line that writes it.

use super::*;

#[derive(Debug, Clone)]
pub enum ProxyDef {
    TlsConfigured {
        inner: Box<ProxyDef>,
        options: crate::transport::TlsOptions,
    },
    /// Connections ride a sing-mux session (`smux=true`) over the inner node.
    Muxed {
        inner: Box<ProxyDef>,
        mux: crate::proxy::singmux::MuxOptions,
    },
    /// Preserve an explicit per-node UDP policy without changing TCP transport.
    UdpDisabled(Box<ProxyDef>),
    /// Where the node's own connections leave this Mac, and whether QUIC goes through it.
    Egress {
        inner: Box<ProxyDef>,
        egress: NodeEgress,
    },
    Masque(crate::proxy::masque::Config),
    TrustTunnel(crate::proxy::trust_tunnel::Config),
    Snell(crate::proxy::snell::Config),
    Ssh(crate::proxy::ssh::SshConfig),
    /// A program the user runs, reached through its SOCKS5 port (`crate::external`).
    External(crate::external::Program),
    Tuic(crate::proxy::tuic::Tuic),
    Juicity(crate::proxy::juicity::Juicity),
    Mieru(crate::proxy::mieru::Mieru),
    WireGuard(crate::proxy::wireguard::Config),
    Socks5 {
        server: String,
        port: u16,
        username: Option<String>,
        password: Option<String>,
        tls: bool,
        sni: Option<String>,
        skip_cert_verify: bool,
    },
    H2Connect {
        server: String,
        port: u16,
        username: Option<String>,
        password: Option<String>,
        tls: bool,
        sni: Option<String>,
        skip_cert_verify: bool,
    },
    HttpConnect {
        server: String,
        port: u16,
        username: Option<String>,
        password: Option<String>,
        tls: bool,
        sni: Option<String>,
        skip_cert_verify: bool,
    },
    Shadowsocks {
        server: String,
        port: u16,
        method: String,
        password: String,
        plugin: Option<SsPlugin>,
    },
    Ssr(crate::proxy::ssr::Config),
    /// `name = direct[, interface=...]`.
    Direct(crate::direct::Config),
    Trojan {
        server: String,
        port: u16,
        password: String,
        sni: Option<String>,
        skip_cert_verify: bool,
        layer: Option<Layer>,
    },
    AnyTls {
        server: String,
        port: u16,
        password: String,
        sni: Option<String>,
        skip_cert_verify: bool,
        tfo: bool,
        alpn: Vec<String>,
        udp: bool,
        client_fingerprint: Option<String>,
        padding_scheme: Option<String>,
    },
    Vless {
        server: String,
        port: u16,
        uuid: String,
        tls: bool,
        sni: Option<String>,
        skip_cert_verify: bool,
        layer: Option<Layer>,
        /// REALITY instead of ordinary TLS; `sni` is the site it impersonates.
        reality: Option<RealityDef>,
        /// `xtls-rprx-vision` or none.
        flow: Option<String>,
    },
    /// `obfs`: Salamander obfuscation password. `ports`: port-hopping spec such as
    /// `443;20000-50000` (`port` is then just the first port); `hop_interval` in seconds.
    Hysteria2 {
        server: String,
        port: u16,
        password: String,
        sni: Option<String>,
        skip_cert_verify: bool,
        obfs: Option<String>,
        ports: Option<String>,
        hop_interval: Option<u64>,
        /// Upload and download bandwidth in Mbps: with `up`, uploads use Brutal at the
        /// rate the server accepts; `down` tells the server how fast to send.
        up_mbps: Option<u64>,
        down_mbps: Option<u64>,
    },
    /// Hysteria v1. `auth`: the auth bytes as text; `obfs`: xplus password; `alpn`:
    /// `hysteria` when unset; rates in Mbps (the server paces its sending at `down`).
    Hysteria {
        server: String,
        port: u16,
        auth: String,
        sni: Option<String>,
        skip_cert_verify: bool,
        obfs: Option<String>,
        alpn: Option<String>,
        up_mbps: u64,
        down_mbps: u64,
        ports: Option<String>,
        hop_interval: Option<u64>,
    },
    Vmess {
        server: String,
        port: u16,
        uuid: String,
        method: String,
        tls: bool,
        sni: Option<String>,
        skip_cert_verify: bool,
        layer: Option<Layer>,
        /// Above 0: legacy (non-AEAD) header.
        alter_id: u16,
    },
}

/// `interface=` (with `allow-other-interface`, `dns-follow-interface`) pins the node's own
/// connections to an interface, as on a `direct` policy; `block-quic=true` refuses QUIC
/// (UDP 443) through the node so browsers fall back to TCP at once instead of timing out on
/// a node or a path that handles QUIC badly.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct NodeEgress {
    pub interface: crate::direct::Config,
    pub block_quic: bool,
}

impl NodeEgress {
    pub(super) fn take(params: &mut HashMap<String, String>) -> Result<Option<Self>> {
        let block_quic = match params.remove("block-quic").as_deref() {
            None | Some("false" | "0") => false,
            Some("true" | "1") => true,
            Some(_) => bail!("block-quic must be true or false"),
        };
        let interface = crate::direct::Config::parse(params)?;
        let egress = NodeEgress { interface, block_quic };
        Ok((egress != NodeEgress::default()).then_some(egress))
    }

    pub(super) fn parts(&self) -> Vec<String> {
        let mut parts = Vec::new();
        self.interface.to_line(&mut parts);
        parts.remove(0); // "direct"
        if self.block_quic {
            parts.push("block-quic=true".into());
        }
        parts
    }
}

impl ProxyDef {
    /// The node's egress settings, when it has them.
    pub fn egress(&self) -> Option<&NodeEgress> {
        match self {
            Self::Egress { egress, .. } => Some(egress),
            Self::UdpDisabled(inner) | Self::TlsConfigured { inner, .. } | Self::Muxed { inner, .. } => inner.egress(),
            _ => None,
        }
    }
    pub fn underlying(&self) -> &Self {
        match self {
            Self::UdpDisabled(inner) | Self::TlsConfigured { inner, .. } | Self::Muxed { inner, .. } | Self::Egress { inner, .. } => inner.underlying(),
            _ => self,
        }
    }
    pub fn underlying_mut(&mut self) -> &mut Self {
        match self {
            Self::UdpDisabled(inner) | Self::TlsConfigured { inner, .. } | Self::Muxed { inner, .. } | Self::Egress { inner, .. } => inner.underlying_mut(),
            _ => self,
        }
    }
    pub fn tls_options(&self) -> crate::transport::TlsOptions {
        match self {
            Self::TlsConfigured { options, .. } => options.clone(),
            Self::UdpDisabled(inner) | Self::Muxed { inner, .. } | Self::Egress { inner, .. } => inner.tls_options(),
            _ => Default::default(),
        }
    }
    /// The node's sing-mux settings, when it has them.
    pub fn mux_options(&self) -> Option<&crate::proxy::singmux::MuxOptions> {
        match self {
            Self::Muxed { mux, .. } => Some(mux),
            Self::UdpDisabled(inner) | Self::TlsConfigured { inner, .. } | Self::Egress { inner, .. } => inner.mux_options(),
            _ => None,
        }
    }
    /// An explicit user policy remains binding even when a relay hop only carries TCP.
    /// Protocols that intrinsically lack UDP (HTTP CONNECT, SSH, old Snell) are different:
    /// they can still be stream prefixes for another node's UDP encapsulation.
    pub fn udp_disabled_by_user(&self) -> bool {
        match self {
            Self::TlsConfigured { inner, .. } | Self::Muxed { inner, .. } | Self::Egress { inner, .. } => inner.udp_disabled_by_user(),
            Self::UdpDisabled(_) | Self::AnyTls { udp: false, .. } => true,
            _ => false,
        }
    }

    pub fn udp_enabled(&self) -> bool {
        if let Self::TlsConfigured { inner, .. } | Self::Muxed { inner, .. } | Self::Egress { inner, .. } = self {
            return inner.udp_enabled();
        }
        if let Self::Snell(config) = self {
            return config.supports_udp();
        }
        !matches!(self, Self::UdpDisabled(_) | Self::AnyTls { udp: false, .. } | Self::HttpConnect { .. } | Self::H2Connect { .. } | Self::Ssh(_))
    }

    pub fn endpoint(&self) -> crate::util::Target {
        let (server, port) = match self {
            Self::UdpDisabled(inner) => return inner.endpoint(),
            Self::TlsConfigured { inner, .. } | Self::Muxed { inner, .. } | Self::Egress { inner, .. } => return inner.endpoint(),
            Self::Masque(config) => (&config.server, &config.port),
            Self::TrustTunnel(config) => (&config.server, &config.port),
            Self::Snell(config) => (&config.server, &config.port),
            Self::WireGuard(config) => (&config.server, &config.port),
            Self::Tuic(config) => (&config.server, &config.port),
            Self::Juicity(config) => (&config.server, &config.port),
            Self::Mieru(config) => (&config.server, &config.port),
            Self::Ssh(config) => (&config.server, &config.port),
            Self::Ssr(config) => (&config.server, &config.port),
            Self::Direct(_) => return crate::util::Target::new("0.0.0.0", 0),
            Self::External(program) => return crate::util::Target::new("127.0.0.1", program.port),
            Self::H2Connect { server, port, .. }
            | Self::Socks5 { server, port, .. }
            | Self::HttpConnect { server, port, .. }
            | Self::Shadowsocks { server, port, .. }
            | Self::Trojan { server, port, .. }
            | Self::AnyTls { server, port, .. }
            | Self::Vless { server, port, .. }
            | Self::Vmess { server, port, .. }
            | Self::Hysteria2 { server, port, .. }
            | Self::Hysteria { server, port, .. } => (server, port),
        };
        crate::util::Target::new(server, *port)
    }

    /// Renders the proxy as a `[Proxy]` line that `parse_proxy` reads back.
    pub fn to_line(&self, name: &str) -> String {
        if let Self::UdpDisabled(inner) = self {
            return format!("{}, udp=false", inner.to_line(name));
        }
        if let Self::Egress { inner, egress } = self {
            return format!("{}, {}", inner.to_line(name), egress.parts().join(", "));
        }
        if let Self::Muxed { inner, mux } = self {
            return format!("{}, {}", inner.to_line(name), mux.parts().join(", "));
        }
        if let Self::TlsConfigured { inner, options } = self {
            let mut line = inner.to_line(name);
            if let Some(alpn) = &options.alpn {
                line.push_str(&format!(", alpn={}", serde_json::to_string(&alpn.join("|")).expect("string serialization")));
            }
            if let Some(fingerprint) = &options.client_fingerprint {
                line.push_str(&format!(", client-fingerprint={}", serde_json::to_string(fingerprint).expect("string serialization")));
            }
            return line;
        }
        let mut parts: Vec<String> = Vec::new();
        let tls_bits = |parts: &mut Vec<String>, sni: &Option<String>, skip: bool| {
            if let Some(s) = sni {
                parts.push(format!("sni={s}"));
            }
            if skip {
                parts.push("skip-cert-verify=true".into());
            }
        };
        let layer_bits = |parts: &mut Vec<String>, layer: &Option<Layer>| {
            if let Some(Layer::Grpc { service }) = layer {
                parts.push("grpc=true".into());
                parts.push(format!("grpc-service-name={service}"));
            }
            if let Some(Layer::H2(h)) = layer {
                parts.push("h2=true".into());
                parts.push(format!("h2-path={}", h.path));
                if !h.hosts.is_empty() {
                    parts.push(format!("h2-host={}", h.hosts.join("|")));
                }
            }
            if let Some(Layer::Xhttp(x)) = layer {
                parts.push("xhttp=true".into());
                parts.push(format!("xhttp-path={}", x.path));
                parts.extend(x.host.iter().map(|h| format!("xhttp-host={h}")));
                if x.mode != XhttpMode::Auto {
                    parts.push(format!("xhttp-mode={}", x.mode.as_str()));
                }
                if x.padding != XhttpOpts::default().padding {
                    parts.push(format!("xhttp-padding-bytes={}-{}", x.padding.0, x.padding.1));
                }
            }
            if let Some(Layer::Ws(w) | Layer::HttpUpgrade(w) | Layer::HttpHeader(w)) = layer {
                parts.push(
                    match layer {
                        Some(Layer::Ws(_)) => "ws=true",
                        Some(Layer::HttpUpgrade(_)) => "http-upgrade=true",
                        _ => "http-header=true",
                    }
                    .into(),
                );
                parts.push(format!("ws-path={}", w.path));
                let mut headers: Vec<String> = w.host.iter().map(|h| format!("Host:{h}")).collect();
                headers.extend(w.headers.iter().map(|(k, v)| format!("{k}:{v}")));
                if !headers.is_empty() {
                    parts.push(format!("ws-headers={}", headers.join("|")));
                }
            }
        };
        match self {
            Self::UdpDisabled(_) | Self::TlsConfigured { .. } | Self::Muxed { .. } | Self::Egress { .. } => unreachable!(),
            ProxyDef::Masque(config) => parts.extend(config.parts()),
            ProxyDef::TrustTunnel(config) => parts.extend(config.parts()),
            ProxyDef::Snell(config) => parts.extend(config.parts()),
            ProxyDef::Ssh(config) => parts.extend(config.parts()),
            ProxyDef::External(program) => parts.extend(program.parts()),
            ProxyDef::Tuic(config) => parts.extend(config.parts()),
            ProxyDef::Juicity(config) => parts.extend(config.parts()),
            ProxyDef::Mieru(config) => parts.extend(config.parts()),
            ProxyDef::WireGuard(config) => parts.extend(config.parts()),
            ProxyDef::H2Connect { server, port, username, password, tls, sni, skip_cert_verify }
            | ProxyDef::Socks5 { server, port, username, password, tls, sni, skip_cert_verify }
            | ProxyDef::HttpConnect { server, port, username, password, tls, sni, skip_cert_verify } => {
                let kind = if matches!(self, Self::H2Connect { .. }) {
                    "http2"
                } else if matches!(self, Self::Socks5 { .. }) {
                    "socks5"
                } else if *tls {
                    "https"
                } else {
                    "http"
                };
                parts.extend([kind.into(), server.clone(), port.to_string()]);
                if matches!(self, Self::H2Connect { tls: false, .. }) {
                    parts.push("tls=false".into());
                }
                if matches!(self, Self::Socks5 { .. }) && *tls {
                    parts.push("tls=true".into());
                }
                if let Some(value) = username {
                    parts.push(format!("username={value}"));
                }
                if let Some(value) = password {
                    parts.push(format!("password={value}"));
                }
                tls_bits(&mut parts, sni, *skip_cert_verify);
            }
            ProxyDef::Shadowsocks { server, port, method, password, plugin } => {
                parts.extend(["ss".into(), server.clone(), port.to_string()]);
                parts.push(format!("encrypt-method={method}"));
                parts.push(format!("password={password}"));
                match plugin {
                    Some(SsPlugin::Obfs { tls, host, uri }) => {
                        parts.push(format!("obfs={}", if *tls { "tls" } else { "http" }));
                        parts.push(format!("obfs-host={host}"));
                        parts.push(format!("obfs-uri={uri}"));
                    }
                    Some(SsPlugin::ShadowTls(o)) => {
                        parts.push(format!("shadow-tls-password={}", o.password));
                        parts.push(format!("shadow-tls-sni={}", o.sni));
                        parts.push("shadow-tls-version=3".into());
                    }
                    Some(p) => {
                        let (name, opts) = p.to_sip003();
                        parts.push(format!("plugin={name}"));
                        parts.push(format!("plugin-opts={opts}"));
                    }
                    None => {}
                }
            }
            ProxyDef::Ssr(c) => c.to_line(&mut parts),
            ProxyDef::Direct(c) => c.to_line(&mut parts),
            ProxyDef::Trojan { server, port, password, sni, skip_cert_verify, layer } => {
                parts.extend(["trojan".into(), server.clone(), port.to_string(), format!("password={password}")]);
                tls_bits(&mut parts, sni, *skip_cert_verify);
                layer_bits(&mut parts, layer);
            }
            ProxyDef::AnyTls { server, port, password, sni, skip_cert_verify, tfo, alpn, udp, client_fingerprint, padding_scheme } => {
                parts.extend(["anytls".into(), server.clone(), port.to_string(), format!("password={password}")]);
                tls_bits(&mut parts, sni, *skip_cert_verify);
                if let Some(fp) = client_fingerprint {
                    parts.push(format!("client-fingerprint={fp}"));
                }
                if let Some(scheme) = padding_scheme {
                    use base64::Engine;
                    parts.push(format!("padding-scheme=base64:{}", base64::engine::general_purpose::STANDARD.encode(scheme)));
                }
                if *tfo {
                    parts.push("tfo=true".into());
                }
                if !alpn.is_empty() {
                    parts.push(format!("alpn={}", alpn.join("|")));
                }
                parts.push(format!("udp={udp}"));
            }
            ProxyDef::Vless { server, port, uuid, tls, sni, skip_cert_verify, layer, reality, flow } => {
                parts.extend(["vless".into(), server.clone(), port.to_string(), format!("uuid={uuid}")]);
                if let Some(f) = flow {
                    parts.push(format!("flow={f}"));
                }
                if *tls {
                    parts.push("tls=true".into());
                }
                tls_bits(&mut parts, sni, *skip_cert_verify);
                layer_bits(&mut parts, layer);
                if let Some(r) = reality {
                    parts.push(format!("reality-public-key={}", r.public_key));
                    if !r.short_id.is_empty() {
                        parts.push(format!("reality-short-id={}", r.short_id));
                    }
                }
            }
            ProxyDef::Hysteria2 { server, port, password, sni, skip_cert_verify, obfs, ports, hop_interval, up_mbps, down_mbps } => {
                parts.extend(["hysteria2".into(), server.clone(), port.to_string(), format!("password={password}")]);
                tls_bits(&mut parts, sni, *skip_cert_verify);
                if let Some(up) = up_mbps {
                    parts.push(format!("up={up}"));
                }
                if let Some(down) = down_mbps {
                    parts.push(format!("down={down}"));
                }
                if let Some(o) = obfs {
                    parts.push("obfs=salamander".into());
                    parts.push(format!("obfs-password={o}"));
                }
                if let Some(p) = ports {
                    parts.push(format!("port-hopping={}", p.replace(',', ";")));
                }
                if let Some(i) = hop_interval {
                    parts.push(format!("port-hopping-interval={i}"));
                }
            }
            ProxyDef::Hysteria { server, port, auth, sni, skip_cert_verify, obfs, alpn, up_mbps, down_mbps, ports, hop_interval } => {
                parts.extend(["hysteria".into(), server.clone(), port.to_string(), format!("auth={auth}")]);
                parts.push(format!("up={up_mbps}"));
                parts.push(format!("down={down_mbps}"));
                tls_bits(&mut parts, sni, *skip_cert_verify);
                if let Some(o) = obfs {
                    parts.push(format!("obfs={o}"));
                }
                if let Some(a) = alpn {
                    parts.push(format!("alpn={a}"));
                }
                if let Some(p) = ports {
                    parts.push(format!("port-hopping={}", p.replace(',', ";")));
                }
                if let Some(i) = hop_interval {
                    parts.push(format!("port-hopping-interval={i}"));
                }
            }
            ProxyDef::Vmess { server, port, uuid, method, tls, sni, skip_cert_verify, layer, alter_id } => {
                parts.extend(["vmess".into(), server.clone(), port.to_string(), format!("username={uuid}")]);
                parts.push(format!("encrypt-method={method}"));
                if *alter_id > 0 {
                    parts.push(format!("alter-id={alter_id}"));
                }
                if *tls {
                    parts.push("tls=true".into());
                }
                tls_bits(&mut parts, sni, *skip_cert_verify);
                layer_bits(&mut parts, layer);
            }
        }
        let parts: Vec<String> = parts
            .into_iter()
            .map(|part| {
                if let Some((key, value)) = part.split_once('=') {
                    if value.contains([',', '"', '\r', '\n']) || value.trim() != value {
                        return format!("{key}={}", serde_json::to_string(value).expect("string serialization"));
                    }
                }
                part
            })
            .collect();
        format!("{name} = {}", parts.join(", "))
    }
}

/// REALITY parameters as written in configs and links (validated when the router is built).
#[derive(Debug, Clone, PartialEq)]
pub struct RealityDef {
    pub public_key: String,
    pub short_id: String,
}

/// The comma-separated fields of a proxy line's value; quoted values may hold commas.
pub(super) fn proxy_fields(rest: &str) -> Result<Vec<&str>> {
    let mut quoted = false;
    let mut escaped = false;
    let parts: Vec<&str> = rest
        .split(|c| {
            if escaped {
                escaped = false;
                return false;
            }
            if quoted && c == '\\' {
                escaped = true;
                return false;
            }
            if c == '"' {
                quoted = !quoted;
            }
            c == ',' && !quoted
        })
        .map(str::trim)
        .collect();
    if quoted || escaped {
        bail!("unterminated quoted proxy value");
    }
    Ok(parts)
}

pub fn parse_proxy(line: &str) -> Result<(String, ProxyDef)> {
    parse_proxy_with(line, false).map(|(name, def, _)| (name, def))
}

/// A `[Proxy]` line from a subscription: parameters Sluice does not read are left off and
/// returned, as the subscription's own client would ignore them. A profile's own lines go
/// through `parse_proxy`, where an unknown parameter is a mistake to point out.
pub(crate) fn parse_subscription_proxy(line: &str) -> Result<(String, ProxyDef, Vec<String>)> {
    parse_proxy_with(line, true)
}

pub(super) fn parse_proxy_with(line: &str, lenient: bool) -> Result<(String, ProxyDef, Vec<String>)> {
    let (name, rest) = split_kv(line)?;
    let parts = proxy_fields(rest)?;
    let value = |s: &str| -> Result<String> {
        if s.starts_with('"') {
            // New exports use JSON escapes. Retain legacy quoted paths such as
            // "DOMAIN\user", whose backslash sequence is not JSON.
            serde_json::from_str(s)
                .or_else(|_| s.strip_prefix('"').and_then(|s| s.strip_suffix('"')).map(str::to_string).ok_or_else(|| anyhow!("invalid quoted proxy value")))
        } else {
            Ok(s.to_string())
        }
    };
    if parts[0].eq_ignore_ascii_case("external") {
        // A program to run: only a profile's own lines may name one, never a subscription.
        if lenient {
            bail!("unsupported proxy type \"external\" here: a program to run is added in Sluice itself, never from a subscription or pasted text");
        }
        let mut params = HashMap::new();
        for p in &parts[1..] {
            let (k, v) = split_kv(p)?;
            params.insert(k.to_ascii_lowercase(), value(v)?);
        }
        let udp_disabled = match params.remove("udp").as_deref() {
            None | Some("true" | "1") => false,
            Some("false" | "0") => true,
            Some(_) => bail!("udp must be true or false"),
        };
        let def = ProxyDef::External(crate::external::Program::parse(&mut params)?);
        let def = if udp_disabled { ProxyDef::UdpDisabled(Box::new(def)) } else { def };
        let mut unknown: Vec<String> = params.into_keys().collect();
        unknown.sort_unstable();
        if !unknown.is_empty() {
            bail!("unsupported external parameter(s): {}", unknown.join(", "));
        }
        return Ok((name.to_string(), def, unknown));
    }
    if parts[0].eq_ignore_ascii_case("direct") {
        let mut params = HashMap::new();
        for p in &parts[1..] {
            let (k, v) = split_kv(p)?;
            params.insert(k.to_ascii_lowercase(), value(v)?);
        }
        let udp_disabled = match params.remove("udp").as_deref() {
            None | Some("true" | "1") => false,
            Some("false" | "0") => true,
            Some(_) => bail!("udp must be true or false"),
        };
        let def = ProxyDef::Direct(crate::direct::Config::parse(&mut params)?);
        let def = if udp_disabled { ProxyDef::UdpDisabled(Box::new(def)) } else { def };
        let mut unknown: Vec<String> = params.into_keys().collect();
        unknown.sort_unstable();
        if !unknown.is_empty() && !lenient {
            bail!("unsupported direct parameter(s): {}", unknown.join(", "));
        }
        return Ok((name.to_string(), def, unknown));
    }
    if parts.len() < 3 {
        bail!("proxy needs `type, server, port, ...`");
    }
    let server = parts[1].to_string();
    let port: u16 = parts[2].parse().with_context(|| format!("bad port {:?}", parts[2]))?;
    let mut params = HashMap::new();
    for p in &parts[3..] {
        let (k, v) = split_kv(p)?;
        params.insert(k.to_ascii_lowercase(), value(v)?);
    }
    for key in ["tls", "skip-cert-verify", "tfo", "udp", "ws", "h2", "grpc", "http-header", "http-upgrade", "xhttp"] {
        if params.get(key).is_some_and(|value| !matches!(value.as_str(), "true" | "false" | "1" | "0")) {
            bail!("{key} must be true or false");
        }
    }
    if matches!(parts[0].to_ascii_lowercase().as_str(), "http" | "https" | "http2" | "ssh")
        && params.get("udp").is_some_and(|value| matches!(value.as_str(), "true" | "1"))
    {
        bail!("this proxy type does not support UDP");
    }
    if matches!(parts[0].to_ascii_lowercase().as_str(), "trojan" | "anytls") && params.get("tls").is_some_and(|value| matches!(value.as_str(), "false" | "0")) {
        bail!("this protocol requires TLS");
    }
    let udp_disabled = if !parts[0].eq_ignore_ascii_case("anytls") {
        match params.remove("udp").as_deref() {
            None | Some("true" | "1") => false,
            Some("false" | "0") => true,
            Some(_) => bail!("udp must be true or false"),
        }
    } else {
        false
    };
    let stream_tls_options =
        if matches!(parts[0].to_ascii_lowercase().as_str(), "trojan" | "vmess" | "vless" | "socks5" | "socks5-tls" | "http" | "https" | "http2") {
            Some(crate::transport::TlsOptions {
                alpn: params.remove("alpn").map(|value| value.split('|').map(String::from).collect()),
                client_fingerprint: params.remove("client-fingerprint"),
            })
        } else {
            None
        };
    let mut take = |k: &str| params.remove(k);
    let layer = if matches!(take("h2").as_deref(), Some("true" | "1")) {
        let hosts = take("h2-host").map(|h| h.split('|').map(str::trim).filter(|h| !h.is_empty()).map(String::from).collect()).unwrap_or_default();
        Some(Layer::H2(crate::transport::H2Opts { path: take("h2-path").unwrap_or_else(|| "/".into()), hosts }))
    } else if matches!(take("grpc").as_deref(), Some("true" | "1")) {
        Some(Layer::Grpc { service: take("grpc-service-name").ok_or_else(|| anyhow!("grpc=true needs grpc-service-name"))? })
    } else if matches!(take("xhttp").as_deref(), Some("true" | "1")) {
        let mut x = XhttpOpts { path: take("xhttp-path").unwrap_or_else(|| "/".into()), host: take("xhttp-host"), ..Default::default() };
        x.mode = XhttpMode::parse(&take("xhttp-mode").unwrap_or_default())?;
        if let Some(p) = take("xhttp-padding-bytes") {
            x.padding = XhttpOpts::parse_padding(&p)?;
        }
        Some(Layer::Xhttp(x))
    } else if matches!(take("http-header").as_deref(), Some("true" | "1")) {
        Some(Layer::HttpHeader(WsOpts::from_params(take("ws-path"), take("ws-headers"))))
    } else if matches!(take("http-upgrade").as_deref(), Some("true" | "1")) {
        Some(Layer::HttpUpgrade(WsOpts::from_params(take("ws-path"), take("ws-headers"))))
    } else {
        matches!(take("ws").as_deref(), Some("true" | "1")).then(|| Layer::Ws(WsOpts::from_params(take("ws-path"), take("ws-headers"))))
    };
    let def = match parts[0].to_ascii_lowercase().as_str() {
        "masque" => {
            if layer.is_some() { bail!("MASQUE uses HTTP/2 or HTTP/3 CONNECT-IP transport"); }
            ProxyDef::Masque(crate::proxy::masque::Config::parse(server, port, &mut params)?)
        },
        "trust-tunnel" | "trusttunnel" => {
            if layer.is_some() { bail!("TrustTunnel uses HTTP/2 or HTTP/3 transport"); }
            ProxyDef::TrustTunnel(crate::proxy::trust_tunnel::Config::parse(server, port, &mut params)?)
        },
        "snell" => {
            if layer.is_some() { bail!("Snell does not support additional stream transports"); }
            ProxyDef::Snell(crate::proxy::snell::Config::parse(server, port, &mut params)?)
        },
        "wireguard" => {
            if layer.is_some() { bail!("WireGuard uses UDP, not a TCP stream transport"); }
            ProxyDef::WireGuard(crate::proxy::wireguard::Config::parse(server, port, &mut params)?)
        },
        "mieru" => {
            if layer.is_some() { bail!("mieru does not take another stream transport"); }
            ProxyDef::Mieru(crate::proxy::mieru::Mieru::parse(server, port, &mut params)?)
        },
        "juicity" => {
            if layer.is_some() { bail!("juicity uses QUIC, not a TCP stream transport"); }
            ProxyDef::Juicity(crate::proxy::juicity::Juicity::parse(server, port, &mut params)?)
        },
        "tuic" | "tuic-v5" => {
            if layer.is_some() { bail!("TUIC uses QUIC, not a TCP stream transport"); }
            ProxyDef::Tuic(crate::proxy::tuic::Tuic::parse(server, port, &mut params)?)
        },
        "ssh" => {
            if layer.is_some() { bail!("SSH does not support additional stream transports"); }
            ProxyDef::Ssh(crate::proxy::ssh::SshConfig::parse(server, port, &mut params)?)
        },
        kind @ ("socks5" | "socks5-tls" | "http" | "https" | "http2") => {
            if layer.is_some() { bail!("standard upstream proxies do not support ws/grpc/xhttp transports"); }
            let username = take("username"); let password = take("password");
            let explicit_tls = take("tls");
            let tls = if kind == "http2" { !matches!(explicit_tls.as_deref(), Some("false" | "0")) } else { matches!(kind, "socks5-tls" | "https") || matches!(explicit_tls.as_deref(), Some("true" | "1")) };
            let sni = take("sni"); let skip_cert_verify = matches!(take("skip-cert-verify").as_deref(), Some("true" | "1"));
            if kind.starts_with("socks5") { ProxyDef::Socks5 { server, port, username, password, tls, sni, skip_cert_verify } }
            else if kind == "http2" { ProxyDef::H2Connect { server, port, username, password, tls, sni, skip_cert_verify } }
            else { ProxyDef::HttpConnect { server, port, username, password, tls, sni, skip_cert_verify } }
        }
        "ss" => {
            if layer.is_some() { bail!("Shadowsocks uses SIP003 plugins, not ws/grpc/xhttp transports"); }
            ProxyDef::Shadowsocks {
            server,
            port,
            method: take("encrypt-method").ok_or_else(|| anyhow!("ss needs encrypt-method"))?,
            password: take("password").ok_or_else(|| anyhow!("ss needs password"))?,
            // the INI `obfs=http|tls, obfs-host, obfs-uri`, or SIP003 `plugin` + `plugin-opts`.
            plugin: match (take("shadow-tls-password"), take("obfs"), take("plugin")) {
                // Surge: `shadow-tls-password=..., shadow-tls-sni=..., shadow-tls-version=3`.
                (Some(stls), None, None) => Some(SsPlugin::ShadowTls(crate::proxy::shadowtls::ShadowTlsOpts::new(
                    &stls,
                    &take("shadow-tls-sni").ok_or_else(|| anyhow!("shadow-tls-password needs shadow-tls-sni"))?,
                    take("shadow-tls-version").as_deref(),
                )?)),
                (Some(_), _, _) => bail!("shadow-tls cannot be combined with obfs or another plugin"),
                (None, Some(_), Some(_)) => bail!("obfs cannot be combined with another Shadowsocks plugin"),
                (None, Some(mode), None) => {
                    let opts = [("obfs", Some(mode)), ("obfs-host", take("obfs-host")), ("obfs-uri", take("obfs-uri"))];
                    let opts: Vec<String> = opts.iter().filter_map(|(k, v)| Some(format!("{k}={}", v.as_ref()?))).collect();
                    Some(SsPlugin::parse("obfs-local", &opts.join(";"))?)
                }
                (None, None, Some(name)) => Some(SsPlugin::parse(&name, &take("plugin-opts").unwrap_or_default())?),
                (None, None, None) => None,
            },
        }},
        "ssr" | "shadowsocksr" => {
            if layer.is_some() { bail!("SSR uses its own obfs, not ws/grpc/xhttp transports"); }
            ProxyDef::Ssr(crate::proxy::ssr::Config::parse(server, port, &mut params)?)
        }
        "trojan" => { let _ = take("tls"); ProxyDef::Trojan {
            server,
            port,
            password: take("password").ok_or_else(|| anyhow!("trojan needs password"))?,
            // Trojan always uses TLS; accept the common explicit flag for
            // round trips with imported configurations.
            sni: take("sni"),
            skip_cert_verify: matches!(take("skip-cert-verify").as_deref(), Some("true" | "1")),
            layer: layer.clone(),
        } },
        "anytls" => {
            let _ = take("tls");
            if layer.is_some() { bail!("AnyTLS uses TLS directly, not ws/grpc/xhttp transports"); }
            ProxyDef::AnyTls {
            server, port,
            password: take("password").ok_or_else(|| anyhow!("anytls needs password"))?,
            client_fingerprint: take("client-fingerprint").filter(|s| !s.is_empty()),
            padding_scheme: take("padding-scheme").map(|value| -> Result<String> {
                use base64::Engine;
                let encoded = value.strip_prefix("base64:").ok_or_else(|| anyhow!("padding-scheme requires base64: encoded UTF-8"))?;
                crate::proxy::anytls::normalize_padding_scheme(&String::from_utf8(base64::engine::general_purpose::STANDARD.decode(encoded)?)?)
            }).transpose()?,
            sni: take("sni"),
            skip_cert_verify: matches!(take("skip-cert-verify").as_deref(), Some("true" | "1")),
            tfo: matches!(take("tfo").as_deref(), Some("true" | "1")),
            alpn: take("alpn").map_or_else(Vec::new, |s| s.split('|').filter(|s| !s.is_empty()).map(str::to_string).collect()),
            udp: !matches!(take("udp").as_deref(), Some("false" | "0")),
        }},
        "vless" => ProxyDef::Vless {
            server,
            port,
            uuid: { let preferred = take("uuid"); let alias = take("username"); preferred.or(alias).ok_or_else(|| anyhow!("vless needs uuid"))? },
            tls: matches!(take("tls").as_deref(), Some("true" | "1")),
            sni: take("sni"),
            skip_cert_verify: matches!(take("skip-cert-verify").as_deref(), Some("true" | "1")),
            layer: layer.clone(),
            reality: take("reality-public-key")
                .map(|public_key| RealityDef { public_key, short_id: take("reality-short-id").unwrap_or_default() }),
            flow: take("flow").filter(|f| !f.is_empty()),
        },
        "vmess" => ProxyDef::Vmess {
            server,
            port,
            uuid: { let preferred = take("username"); let alias = take("uuid"); preferred.or(alias).ok_or_else(|| anyhow!("vmess needs username (the uuid)"))? },
            method: take("encrypt-method").unwrap_or_else(|| "auto".to_string()),
            alter_id: take("alter-id").map_or(Ok(0), |a| a.parse().map_err(|_| anyhow!("bad alter-id {a:?}")))?,
            tls: matches!(take("tls").as_deref(), Some("true" | "1")),
            sni: take("sni"),
            skip_cert_verify: matches!(take("skip-cert-verify").as_deref(), Some("true" | "1")),
            layer: layer.clone(),
        },
        "hysteria2" | "hy2" => {
            let preferred_ports = take("port-hopping");
            let alias_ports = take("ports");
            let preferred_interval = take("port-hopping-interval");
            let alias_interval = take("hop-interval");
            ProxyDef::Hysteria2 {
            up_mbps: take("up").map(|v| crate::proxy::hysteria::parse_rate_mbps(&v)).transpose()?.filter(|v| *v > 0),
            down_mbps: take("down").map(|v| crate::proxy::hysteria::parse_rate_mbps(&v)).transpose()?.filter(|v| *v > 0),
            server,
            port,
            password: take("password").ok_or_else(|| anyhow!("hysteria2 needs password"))?,
            sni: take("sni"),
            skip_cert_verify: matches!(take("skip-cert-verify").as_deref(), Some("true" | "1")),
            obfs: match take("obfs").as_deref() {
                None | Some("none") => None,
                Some("salamander") => Some(take("obfs-password").ok_or_else(|| anyhow!("obfs=salamander needs obfs-password"))?),
                Some(other) => bail!("unsupported hysteria2 obfs {other:?} (supported: salamander)"),
            },
            ports: match preferred_ports.or(alias_ports) {
                Some(p) => {
                    crate::proxy::udphop::parse_ports(&p)?;
                    Some(p.replace(';', ","))
                }
                None => None,
            },
            hop_interval: match preferred_interval.or(alias_interval) {
                Some(i) => Some(i.trim_end_matches('s').parse().map_err(|_| anyhow!("bad port-hopping-interval {i:?}"))?),
                None => None,
            },
        }},
        "hysteria" => ProxyDef::Hysteria {
            server,
            port,
            auth: take("auth").ok_or_else(|| anyhow!("hysteria needs auth"))?,
            sni: take("sni"),
            skip_cert_verify: matches!(take("skip-cert-verify").as_deref(), Some("true" | "1")),
            obfs: take("obfs").filter(|o| !o.is_empty()),
            alpn: take("alpn").filter(|a| !a.is_empty()),
            up_mbps: crate::proxy::hysteria::parse_rate_mbps(&take("up").ok_or_else(|| anyhow!("hysteria needs up (Mbps)"))?)?,
            down_mbps: crate::proxy::hysteria::parse_rate_mbps(&take("down").ok_or_else(|| anyhow!("hysteria needs down (Mbps)"))?)?,
            ports: match take("port-hopping") {
                Some(p) => { crate::proxy::udphop::parse_ports(&p)?; Some(p.replace(';', ",")) }
                None => None,
            },
            hop_interval: match take("port-hopping-interval") {
                Some(i) => Some(i.trim_end_matches('s').parse().map_err(|_| anyhow!("bad port-hopping-interval {i:?}"))?),
                None => None,
            },
        },
        other => bail!("unsupported proxy type {other:?} (supported: socks5, http, https, http2, ssh, ss, ssr, trojan, anytls, vless, vmess, hysteria, hysteria2, tuic, wireguard, snell, trust-tunnel, masque)"),
    };
    let mux = crate::proxy::singmux::MuxOptions::take(&mut params)?;
    let egress = NodeEgress::take(&mut params)?;
    let mut unknown: Vec<String> = params.into_keys().collect();
    unknown.sort_unstable();
    if !unknown.is_empty() && !lenient {
        bail!("unsupported proxy parameter(s): {}", unknown.join(", "));
    }
    let def = match mux {
        Some(mux) => {
            match &def {
                ProxyDef::Shadowsocks { .. } | ProxyDef::Vmess { .. } | ProxyDef::Trojan { .. } => {}
                ProxyDef::Vless { flow: Some(_), .. } => bail!("smux cannot be used with a VLESS flow"),
                ProxyDef::Vless { .. } => {}
                _ => bail!("smux is only supported on ss, vmess, vless and trojan nodes"),
            }
            ProxyDef::Muxed { inner: Box::new(def), mux }
        }
        None => def,
    };
    let def = match stream_tls_options.filter(|options| options.alpn.is_some() || options.client_fingerprint.is_some()) {
        Some(options) => ProxyDef::TlsConfigured { inner: Box::new(def), options },
        None => def,
    };
    let def = match egress {
        Some(egress) => ProxyDef::Egress { inner: Box::new(def), egress },
        None => def,
    };
    Ok((name.to_string(), if udp_disabled { ProxyDef::UdpDisabled(Box::new(def)) } else { def }, unknown))
}
