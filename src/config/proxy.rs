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
        match self {
            Self::UdpDisabled(inner) => format!("{}, udp=false", inner.to_line(name)),
            Self::Egress { inner, egress } => format!("{}, {}", inner.to_line(name), egress.parts().join(", ")),
            Self::Muxed { inner, mux } => format!("{}, {}", inner.to_line(name), mux.parts().join(", ")),
            Self::TlsConfigured { inner, options } => {
                let quoted = |text: &str| serde_json::to_string(text).expect("string serialization");
                let mut line = inner.to_line(name);
                if let Some(alpn) = &options.alpn {
                    line.push_str(&format!(", alpn={}", quoted(&alpn.join("|"))));
                }
                if let Some(fingerprint) = &options.client_fingerprint {
                    line.push_str(&format!(", client-fingerprint={}", quoted(fingerprint)));
                }
                for part in options.check.parts() {
                    line.push_str(&format!(", {part}"));
                }
                line
            }
            _ => format!("{name} = {}", self.parts().into_iter().map(quoted_part).collect::<Vec<_>>().join(", ")),
        }
    }

    /// The protocol's own line: its type, server, port and options.
    fn parts(&self) -> Vec<String> {
        let mut parts: Vec<String> = Vec::new();
        match self {
            Self::UdpDisabled(_) | Self::TlsConfigured { .. } | Self::Muxed { .. } | Self::Egress { .. } => unreachable!("written around the protocol"),
            Self::Masque(config) => parts.extend(config.parts()),
            Self::TrustTunnel(config) => parts.extend(config.parts()),
            Self::Snell(config) => parts.extend(config.parts()),
            Self::Ssh(config) => parts.extend(config.parts()),
            Self::External(program) => parts.extend(program.parts()),
            Self::Tuic(config) => parts.extend(config.parts()),
            Self::Juicity(config) => parts.extend(config.parts()),
            Self::Mieru(config) => parts.extend(config.parts()),
            Self::WireGuard(config) => parts.extend(config.parts()),
            Self::Ssr(config) => config.to_line(&mut parts),
            Self::Direct(config) => config.to_line(&mut parts),
            Self::H2Connect { .. } | Self::Socks5 { .. } | Self::HttpConnect { .. } => self.upstream_parts(&mut parts),
            Self::Shadowsocks { server, port, method, password, plugin } => {
                parts.extend(["ss".into(), server.clone(), port.to_string(), format!("encrypt-method={method}"), format!("password={password}")]);
                ss_plugin_parts(&mut parts, plugin.as_ref());
            }
            Self::Trojan { server, port, password, sni, skip_cert_verify, layer } => {
                parts.extend(["trojan".into(), server.clone(), port.to_string(), format!("password={password}")]);
                tls_parts(&mut parts, sni, *skip_cert_verify);
                layer_parts(&mut parts, layer.as_ref());
            }
            Self::Vmess { server, port, uuid, method, tls, sni, skip_cert_verify, layer, alter_id } => {
                parts.extend(["vmess".into(), server.clone(), port.to_string(), format!("username={uuid}"), format!("encrypt-method={method}")]);
                parts.extend((*alter_id > 0).then(|| format!("alter-id={alter_id}")));
                parts.extend(tls.then(|| "tls=true".into()));
                tls_parts(&mut parts, sni, *skip_cert_verify);
                layer_parts(&mut parts, layer.as_ref());
            }
            Self::Vless { server, port, uuid, tls, sni, skip_cert_verify, layer, reality, flow } => {
                parts.extend(["vless".into(), server.clone(), port.to_string(), format!("uuid={uuid}")]);
                parts.extend(flow.iter().map(|f| format!("flow={f}")));
                parts.extend(tls.then(|| "tls=true".into()));
                tls_parts(&mut parts, sni, *skip_cert_verify);
                layer_parts(&mut parts, layer.as_ref());
                if let Some(reality) = reality {
                    parts.push(format!("reality-public-key={}", reality.public_key));
                    parts.extend((!reality.short_id.is_empty()).then(|| format!("reality-short-id={}", reality.short_id)));
                }
            }
            Self::AnyTls { server, port, password, sni, skip_cert_verify, tfo, alpn, udp, client_fingerprint, padding_scheme } => {
                use base64::Engine;
                parts.extend(["anytls".into(), server.clone(), port.to_string(), format!("password={password}")]);
                tls_parts(&mut parts, sni, *skip_cert_verify);
                parts.extend(client_fingerprint.iter().map(|f| format!("client-fingerprint={f}")));
                parts.extend(padding_scheme.iter().map(|s| format!("padding-scheme=base64:{}", base64::engine::general_purpose::STANDARD.encode(s))));
                parts.extend(tfo.then(|| "tfo=true".into()));
                parts.extend((!alpn.is_empty()).then(|| format!("alpn={}", alpn.join("|"))));
                parts.push(format!("udp={udp}"));
            }
            Self::Hysteria2 { server, port, password, sni, skip_cert_verify, obfs, ports, hop_interval, up_mbps, down_mbps } => {
                parts.extend(["hysteria2".into(), server.clone(), port.to_string(), format!("password={password}")]);
                tls_parts(&mut parts, sni, *skip_cert_verify);
                parts.extend(up_mbps.iter().map(|up| format!("up={up}")));
                parts.extend(down_mbps.iter().map(|down| format!("down={down}")));
                if let Some(password) = obfs {
                    parts.extend(["obfs=salamander".into(), format!("obfs-password={password}")]);
                }
                hop_parts(&mut parts, ports.as_deref(), *hop_interval);
            }
            Self::Hysteria { server, port, auth, sni, skip_cert_verify, obfs, alpn, up_mbps, down_mbps, ports, hop_interval } => {
                parts.extend(["hysteria".into(), server.clone(), port.to_string(), format!("auth={auth}")]);
                parts.extend([format!("up={up_mbps}"), format!("down={down_mbps}")]);
                tls_parts(&mut parts, sni, *skip_cert_verify);
                parts.extend(obfs.iter().map(|o| format!("obfs={o}")));
                parts.extend(alpn.iter().map(|a| format!("alpn={a}")));
                hop_parts(&mut parts, ports.as_deref(), *hop_interval);
            }
        }
        parts
    }

    fn upstream_parts(&self, parts: &mut Vec<String>) {
        let (Self::H2Connect { server, port, username, password, tls, sni, skip_cert_verify }
        | Self::Socks5 { server, port, username, password, tls, sni, skip_cert_verify }
        | Self::HttpConnect { server, port, username, password, tls, sni, skip_cert_verify }) = self
        else {
            return;
        };
        // The type says whether an HTTP proxy is reached over TLS; the other two say it beside.
        let (kind, switch) = match self {
            Self::H2Connect { .. } => ("http2", (!tls).then_some("tls=false")),
            Self::Socks5 { .. } => ("socks5", tls.then_some("tls=true")),
            _ => (if *tls { "https" } else { "http" }, None),
        };
        parts.extend([kind.into(), server.clone(), port.to_string()]);
        parts.extend(switch.map(String::from));
        parts.extend(username.iter().map(|value| format!("username={value}")));
        parts.extend(password.iter().map(|value| format!("password={value}")));
        tls_parts(parts, sni, *skip_cert_verify);
    }
}

/// Quotes a value that would break the line or lose its outer spaces.
fn quoted_part(part: String) -> String {
    match part.split_once('=') {
        Some((key, value)) if value.contains([',', '"', '\r', '\n']) || value.trim() != value => {
            format!("{key}={}", serde_json::to_string(value).expect("string serialization"))
        }
        _ => part,
    }
}

fn tls_parts(parts: &mut Vec<String>, sni: &Option<String>, skip_cert_verify: bool) {
    parts.extend(sni.iter().map(|s| format!("sni={s}")));
    parts.extend(skip_cert_verify.then(|| "skip-cert-verify=true".into()));
}

fn hop_parts(parts: &mut Vec<String>, ports: Option<&str>, interval: Option<u64>) {
    parts.extend(ports.map(|p| format!("port-hopping={}", p.replace(',', ";"))));
    parts.extend(interval.map(|i| format!("port-hopping-interval={i}")));
}

fn layer_parts(parts: &mut Vec<String>, layer: Option<&Layer>) {
    let (switch, ws) = match layer {
        None => return,
        Some(Layer::Grpc { service }) => return parts.extend(["grpc=true".into(), format!("grpc-service-name={service}")]),
        Some(Layer::H2(h2)) => {
            parts.extend(["h2=true".into(), format!("h2-path={}", h2.path)]);
            return parts.extend((!h2.hosts.is_empty()).then(|| format!("h2-host={}", h2.hosts.join("|"))));
        }
        Some(Layer::Xhttp(xhttp)) => {
            parts.extend(["xhttp=true".into(), format!("xhttp-path={}", xhttp.path)]);
            parts.extend(xhttp.host.iter().map(|h| format!("xhttp-host={h}")));
            parts.extend((xhttp.mode != XhttpMode::Auto).then(|| format!("xhttp-mode={}", xhttp.mode.as_str())));
            let (least, most) = xhttp.padding;
            return parts.extend((xhttp.padding != XhttpOpts::default().padding).then(|| format!("xhttp-padding-bytes={least}-{most}")));
        }
        Some(Layer::Ws(ws)) => ("ws=true", ws),
        Some(Layer::HttpUpgrade(ws)) => ("http-upgrade=true", ws),
        Some(Layer::HttpHeader(ws)) => ("http-header=true", ws),
    };
    parts.extend([switch.into(), format!("ws-path={}", ws.path)]);
    let host = ws.host.iter().map(|h| format!("Host:{h}"));
    let headers: Vec<String> = host.chain(ws.headers.iter().map(|(k, v)| format!("{k}:{v}"))).collect();
    parts.extend((!headers.is_empty()).then(|| format!("ws-headers={}", headers.join("|"))));
}

fn ss_plugin_parts(parts: &mut Vec<String>, plugin: Option<&SsPlugin>) {
    match plugin {
        None => {}
        Some(SsPlugin::Obfs { tls, host, uri }) => {
            parts.extend([format!("obfs={}", if *tls { "tls" } else { "http" }), format!("obfs-host={host}"), format!("obfs-uri={uri}")]);
        }
        Some(SsPlugin::ShadowTls(o)) => {
            parts.extend([format!("shadow-tls-password={}", o.password), format!("shadow-tls-sni={}", o.sni), "shadow-tls-version=3".into()]);
        }
        Some(plugin) => {
            let (name, opts) = plugin.to_sip003();
            parts.extend([format!("plugin={name}"), format!("plugin-opts={opts}")]);
        }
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
    let kind = parts[0].to_ascii_lowercase();
    let (def, left) = match kind.as_str() {
        "external" | "direct" => parse_serverless(&kind, &parts, lenient)?,
        _ => parse_server_proxy(&kind, &parts, lenient)?,
    };
    Ok((name.to_string(), def, left))
}

/// A line's `key=value` options, taken out as they are read: what is left at the end is unknown.
pub(super) struct Options(HashMap<String, String>);

impl Options {
    fn parse(fields: &[impl AsRef<str>]) -> Result<Self> {
        let mut options = HashMap::new();
        for field in fields {
            let (key, value) = split_kv(field.as_ref())?;
            options.insert(key.to_ascii_lowercase(), Self::value(value)?);
        }
        Ok(Self(options))
    }

    fn value(text: &str) -> Result<String> {
        if !text.starts_with('"') {
            return Ok(text.to_string());
        }
        // New exports use JSON escapes. Retain legacy quoted paths such as "DOMAIN\user", whose
        // backslash sequence is not JSON.
        serde_json::from_str(text)
            .or_else(|_| text.strip_prefix('"').and_then(|s| s.strip_suffix('"')).map(str::to_string).ok_or_else(|| anyhow!("invalid quoted proxy value")))
    }

    pub(super) fn take(&mut self, key: &str) -> Option<String> {
        self.0.remove(key)
    }

    pub(super) fn has(&self, key: &str) -> bool {
        self.0.contains_key(key)
    }

    pub(super) fn get(&self, key: &str) -> Option<&str> {
        self.0.get(key).map(String::as_str)
    }

    pub(super) fn set(&mut self, key: &str, value: &str) {
        self.0.insert(key.into(), value.into());
    }

    /// Gives `from`'s value to `to`; a value `to` already has stays.
    pub(super) fn rename(&mut self, from: &str, to: &str) {
        if let Some(value) = self.0.remove(from) {
            self.0.entry(to.into()).or_insert(value);
        }
    }

    pub(super) fn drop_if(&mut self, key: &str, values: &[&str]) {
        if self.get(key).is_some_and(|value| values.contains(&value)) {
            self.0.remove(key);
        }
    }

    fn on(&mut self, key: &str) -> bool {
        matches!(self.take(key).as_deref(), Some("true" | "1"))
    }

    fn need(&mut self, key: &str, missing: &'static str) -> Result<String> {
        self.take(key).ok_or_else(|| anyhow!(missing))
    }

    pub(super) fn is(&self, key: &str, values: [&str; 2]) -> bool {
        self.0.get(key).is_some_and(|value| values.contains(&value.as_str()))
    }

    fn udp_disabled(&mut self) -> Result<bool> {
        match self.take("udp").as_deref() {
            None | Some("true" | "1") => Ok(false),
            Some("false" | "0") => Ok(true),
            Some(_) => bail!("udp must be true or false"),
        }
    }

    fn left(self) -> Vec<String> {
        let mut left: Vec<String> = self.0.into_keys().collect();
        left.sort_unstable();
        left
    }
}

fn with_udp(def: ProxyDef, disabled: bool) -> ProxyDef {
    if disabled {
        ProxyDef::UdpDisabled(Box::new(def))
    } else {
        def
    }
}

/// The kinds that name no server: a program to run and a direct exit.
fn parse_serverless(kind: &str, parts: &[&str], lenient: bool) -> Result<(ProxyDef, Vec<String>)> {
    let external = kind == "external";
    // A program to run: only a profile's own lines may name one, never a subscription.
    if external && lenient {
        bail!("unsupported proxy type \"external\" here: a program to run is added in Sluice itself, never from a subscription or pasted text");
    }
    let mut options = Options::parse(&parts[1..])?;
    let udp_disabled = options.udp_disabled()?;
    let def = if external {
        ProxyDef::External(crate::external::Program::parse(&mut options.0)?)
    } else {
        ProxyDef::Direct(crate::direct::Config::parse(&mut options.0)?)
    };
    let left = options.left();
    if !left.is_empty() && !lenient {
        bail!("unsupported {kind} parameter(s): {}", left.join(", "));
    }
    Ok((with_udp(def, udp_disabled), left))
}

fn parse_server_proxy(kind: &str, parts: &[&str], lenient: bool) -> Result<(ProxyDef, Vec<String>)> {
    if kind == "wireguard" && parts.iter().any(|part| part.starts_with("section-name")) {
        bail!("unsupported proxy parameter(s): section-name (write the tunnel's keys and addresses on the node's own line)");
    }
    if parts.len() < 3 {
        bail!("proxy needs `type, server, port, ...`");
    }
    let server = parts[1].to_string();
    let port: u16 = parts[2].parse().with_context(|| format!("bad port {:?}", parts[2]))?;
    let kind = surge::kind(kind);
    let mut options = Options::parse(&surge::named_credentials(kind, &parts[3..]))?;
    surge::translate(kind, &mut options)?;
    check_switches(kind, &options)?;
    // AnyTLS keeps the switch as a field of its own.
    let udp_disabled = kind != "anytls" && options.udp_disabled()?;
    let mut tls = crate::transport::TlsOptions::default();
    if matches!(kind, "trojan" | "vmess" | "vless" | "socks5" | "socks5-tls" | "http" | "https" | "http2") {
        tls.alpn = options.take("alpn").map(|value| value.split('|').map(String::from).collect());
        tls.client_fingerprint = options.take("client-fingerprint");
    }
    if checks_certificate(kind) {
        use crate::proxy::server_check::{ServerCheck, NAME, PIN};
        tls.check = ServerCheck::new(PIN, options.take(PIN).as_deref(), options.take(NAME).as_deref())?;
    }
    let layer = take_layer(&mut options)?;
    if let Some(why) = refused_layer(kind).filter(|_| layer.is_some()) {
        bail!(why);
    }
    let def = take_definition(kind, server, port, layer, &mut options)?;
    let mux = crate::proxy::singmux::MuxOptions::take(&mut options.0)?;
    let egress = NodeEgress::take(&mut options.0)?;
    let left = options.left();
    if !left.is_empty() && !lenient {
        bail!("unsupported proxy parameter(s): {}", left.join(", "));
    }
    surge::refuse_missing(&left)?;
    // Around the protocol, from the inside out.
    let mut def = with_mux(def, mux)?;
    if tls != Default::default() {
        def = ProxyDef::TlsConfigured { inner: Box::new(def), options: tls };
    }
    if let Some(egress) = egress {
        def = ProxyDef::Egress { inner: Box::new(def), egress };
    }
    Ok((with_udp(def, udp_disabled), left))
}

/// The kinds whose own TLS or QUIC handshake shows a server certificate. Juicity pins its chain in
/// its own way; the certificate under ShadowTLS or REALITY is another site's.
pub(crate) fn checks_certificate(kind: &str) -> bool {
    matches!(
        kind,
        "trojan"
            | "vmess"
            | "vless"
            | "socks5"
            | "socks5-tls"
            | "http"
            | "https"
            | "http2"
            | "anytls"
            | "hysteria"
            | "hysteria2"
            | "hy2"
            | "tuic"
            | "tuic-v5"
            | "trust-tunnel"
            | "trusttunnel"
            | "masque"
    )
}

/// Switches hold true or false, and none asks for what its protocol cannot do.
fn check_switches(kind: &str, options: &Options) -> Result<()> {
    for key in ["tls", "skip-cert-verify", "tfo", "udp", "ws", "h2", "grpc", "http-header", "http-upgrade", "xhttp"] {
        if options.0.contains_key(key) && !options.is(key, ["true", "1"]) && !options.is(key, ["false", "0"]) {
            bail!("{key} must be true or false");
        }
    }
    if matches!(kind, "http" | "https" | "http2" | "ssh") && options.is("udp", ["true", "1"]) {
        bail!("this proxy type does not support UDP");
    }
    if matches!(kind, "trojan" | "anytls") && options.is("tls", ["false", "0"]) {
        bail!("this protocol requires TLS");
    }
    Ok(())
}

/// The stream transport under the protocol (`ws=true`, `grpc=true`…); the first switched on wins.
fn take_layer(options: &mut Options) -> Result<Option<Layer>> {
    let ws = |options: &mut Options| WsOpts::from_params(options.take("ws-path"), options.take("ws-headers"));
    Ok(if options.on("h2") {
        let hosts = options.take("h2-host").map(|h| h.split('|').map(str::trim).filter(|h| !h.is_empty()).map(String::from).collect()).unwrap_or_default();
        Some(Layer::H2(crate::transport::H2Opts { path: options.take("h2-path").unwrap_or_else(|| "/".into()), hosts }))
    } else if options.on("grpc") {
        Some(Layer::Grpc { service: options.need("grpc-service-name", "grpc=true needs grpc-service-name")? })
    } else if options.on("xhttp") {
        let path = options.take("xhttp-path").unwrap_or_else(|| "/".into());
        let mut xhttp = XhttpOpts { path, host: options.take("xhttp-host"), ..Default::default() };
        xhttp.mode = XhttpMode::parse(&options.take("xhttp-mode").unwrap_or_default())?;
        if let Some(padding) = options.take("xhttp-padding-bytes") {
            xhttp.padding = XhttpOpts::parse_padding(&padding)?;
        }
        Some(Layer::Xhttp(xhttp))
    } else if options.on("http-header") {
        Some(Layer::HttpHeader(ws(options)))
    } else if options.on("http-upgrade") {
        Some(Layer::HttpUpgrade(ws(options)))
    } else if options.on("ws") {
        Some(Layer::Ws(ws(options)))
    } else {
        None
    })
}

/// Why a protocol takes no stream transport; `None` for the ones that do.
fn refused_layer(kind: &str) -> Option<&'static str> {
    Some(match kind {
        "masque" => "MASQUE uses HTTP/2 or HTTP/3 CONNECT-IP transport",
        "trust-tunnel" | "trusttunnel" => "TrustTunnel uses HTTP/2 or HTTP/3 transport",
        "snell" => "Snell does not support additional stream transports",
        "wireguard" => "WireGuard uses UDP, not a TCP stream transport",
        "mieru" => "mieru does not take another stream transport",
        "juicity" => "juicity uses QUIC, not a TCP stream transport",
        "tuic" | "tuic-v5" => "TUIC uses QUIC, not a TCP stream transport",
        "ssh" => "SSH does not support additional stream transports",
        "socks5" | "socks5-tls" | "http" | "https" | "http2" => "standard upstream proxies do not support ws/grpc/xhttp transports",
        "ss" => "Shadowsocks uses SIP003 plugins, not ws/grpc/xhttp transports",
        "ssr" | "shadowsocksr" => "SSR uses its own obfs, not ws/grpc/xhttp transports",
        "anytls" => "AnyTLS uses TLS directly, not ws/grpc/xhttp transports",
        _ => return None,
    })
}

fn take_definition(kind: &str, server: String, port: u16, layer: Option<Layer>, options: &mut Options) -> Result<ProxyDef> {
    let all = &mut options.0;
    Ok(match kind {
        "masque" => ProxyDef::Masque(crate::proxy::masque::Config::parse(server, port, all)?),
        "trust-tunnel" | "trusttunnel" => ProxyDef::TrustTunnel(crate::proxy::trust_tunnel::Config::parse(server, port, all)?),
        "snell" => ProxyDef::Snell(crate::proxy::snell::Config::parse(server, port, all)?),
        "wireguard" => ProxyDef::WireGuard(crate::proxy::wireguard::Config::parse(server, port, all)?),
        "mieru" => ProxyDef::Mieru(crate::proxy::mieru::Mieru::parse(server, port, all)?),
        "juicity" => ProxyDef::Juicity(crate::proxy::juicity::Juicity::parse(server, port, all)?),
        "tuic" | "tuic-v5" => ProxyDef::Tuic(crate::proxy::tuic::Tuic::parse(server, port, all)?),
        "ssh" => ProxyDef::Ssh(crate::proxy::ssh::SshConfig::parse(server, port, all)?),
        "ssr" | "shadowsocksr" => ProxyDef::Ssr(crate::proxy::ssr::Config::parse(server, port, all)?),
        "socks5" | "socks5-tls" | "http" | "https" | "http2" => take_upstream(kind, server, port, options),
        "ss" => take_shadowsocks(server, port, options)?,
        "trojan" => {
            // Always over TLS; the common explicit switch is accepted for round trips with imports.
            let _ = options.take("tls");
            ProxyDef::Trojan {
                server,
                port,
                password: options.need("password", "trojan needs password")?,
                sni: options.take("sni"),
                skip_cert_verify: options.on("skip-cert-verify"),
                layer,
            }
        }
        "anytls" => take_anytls(server, port, options)?,
        "vless" => take_vless(server, port, layer, options)?,
        "vmess" => take_vmess(server, port, layer, options)?,
        "hysteria2" | "hy2" => take_hysteria2(server, port, options)?,
        "hysteria" => take_hysteria(server, port, options)?,
        other => bail!("unsupported proxy type {other:?} (supported: socks5, http, https, http2, ssh, ss, ssr, trojan, anytls, vless, vmess, hysteria, hysteria2, tuic, wireguard, snell, trust-tunnel, masque)"),
    })
}

fn take_upstream(kind: &str, server: String, port: u16, options: &mut Options) -> ProxyDef {
    let (username, password) = (options.take("username"), options.take("password"));
    let switch = options.take("tls");
    let tls = match kind {
        "http2" => !matches!(switch.as_deref(), Some("false" | "0")),
        "socks5-tls" | "https" => true,
        _ => matches!(switch.as_deref(), Some("true" | "1")),
    };
    let (sni, skip_cert_verify) = (options.take("sni"), options.on("skip-cert-verify"));
    match kind {
        "socks5" | "socks5-tls" => ProxyDef::Socks5 { server, port, username, password, tls, sni, skip_cert_verify },
        "http2" => ProxyDef::H2Connect { server, port, username, password, tls, sni, skip_cert_verify },
        _ => ProxyDef::HttpConnect { server, port, username, password, tls, sni, skip_cert_verify },
    }
}

fn take_shadowsocks(server: String, port: u16, options: &mut Options) -> Result<ProxyDef> {
    Ok(ProxyDef::Shadowsocks {
        server,
        port,
        method: options.need("encrypt-method", "ss needs encrypt-method")?,
        password: options.need("password", "ss needs password")?,
        plugin: take_ss_plugin(options)?,
    })
}

/// Shadow TLS as Surge writes it (`shadow-tls-password`, `-sni`, `-version`), the INI
/// `obfs=http|tls, obfs-host, obfs-uri`, or SIP003 `plugin` with `plugin-opts`.
fn take_ss_plugin(options: &mut Options) -> Result<Option<SsPlugin>> {
    Ok(match (options.take("shadow-tls-password"), options.take("obfs"), options.take("plugin")) {
        (Some(password), None, None) => Some(SsPlugin::ShadowTls(crate::proxy::shadowtls::ShadowTlsOpts::new(
            &password,
            &options.need("shadow-tls-sni", "shadow-tls-password needs shadow-tls-sni")?,
            options.take("shadow-tls-version").as_deref(),
        )?)),
        (Some(_), _, _) => bail!("shadow-tls cannot be combined with obfs or another plugin"),
        (None, Some(_), Some(_)) => bail!("obfs cannot be combined with another Shadowsocks plugin"),
        (None, Some(mode), None) => {
            let opts = [("obfs", Some(mode)), ("obfs-host", options.take("obfs-host")), ("obfs-uri", options.take("obfs-uri"))];
            let opts: Vec<String> = opts.iter().filter_map(|(k, v)| Some(format!("{k}={}", v.as_ref()?))).collect();
            Some(SsPlugin::parse("obfs-local", &opts.join(";"))?)
        }
        (None, None, Some(name)) => Some(SsPlugin::parse(&name, &options.take("plugin-opts").unwrap_or_default())?),
        (None, None, None) => None,
    })
}

fn take_anytls(server: String, port: u16, options: &mut Options) -> Result<ProxyDef> {
    let _ = options.take("tls");
    let padding = |value: String| -> Result<String> {
        use base64::Engine;
        let encoded = value.strip_prefix("base64:").ok_or_else(|| anyhow!("padding-scheme requires base64: encoded UTF-8"))?;
        crate::proxy::anytls::normalize_padding_scheme(&String::from_utf8(base64::engine::general_purpose::STANDARD.decode(encoded)?)?)
    };
    Ok(ProxyDef::AnyTls {
        server,
        port,
        password: options.need("password", "anytls needs password")?,
        client_fingerprint: options.take("client-fingerprint").filter(|s| !s.is_empty()),
        padding_scheme: options.take("padding-scheme").map(padding).transpose()?,
        sni: options.take("sni"),
        skip_cert_verify: options.on("skip-cert-verify"),
        tfo: options.on("tfo"),
        alpn: options.take("alpn").map_or_else(Vec::new, |s| s.split('|').filter(|s| !s.is_empty()).map(str::to_string).collect()),
        udp: !matches!(options.take("udp").as_deref(), Some("false" | "0")),
    })
}

fn take_vless(server: String, port: u16, layer: Option<Layer>, options: &mut Options) -> Result<ProxyDef> {
    let (uuid, alias) = (options.take("uuid"), options.take("username"));
    Ok(ProxyDef::Vless {
        server,
        port,
        uuid: uuid.or(alias).ok_or_else(|| anyhow!("vless needs uuid"))?,
        tls: options.on("tls"),
        sni: options.take("sni"),
        skip_cert_verify: options.on("skip-cert-verify"),
        layer,
        reality: options.take("reality-public-key").map(|public_key| RealityDef { public_key, short_id: options.take("reality-short-id").unwrap_or_default() }),
        flow: options.take("flow").filter(|f| !f.is_empty()),
    })
}

fn take_vmess(server: String, port: u16, layer: Option<Layer>, options: &mut Options) -> Result<ProxyDef> {
    let (uuid, alias) = (options.take("username"), options.take("uuid"));
    Ok(ProxyDef::Vmess {
        server,
        port,
        uuid: uuid.or(alias).ok_or_else(|| anyhow!("vmess needs username (the uuid)"))?,
        method: options.take("encrypt-method").unwrap_or_else(|| "auto".to_string()),
        alter_id: options.take("alter-id").map_or(Ok(0), |a| a.parse().map_err(|_| anyhow!("bad alter-id {a:?}")))?,
        tls: options.on("tls"),
        sni: options.take("sni"),
        skip_cert_verify: options.on("skip-cert-verify"),
        layer,
    })
}

/// The ports a Hysteria node hops between, as Sluice keeps them (`,` between ranges).
fn hop_ports(ports: Option<String>) -> Result<Option<String>> {
    let Some(ports) = ports else { return Ok(None) };
    crate::proxy::udphop::parse_ports(&ports)?;
    Ok(Some(ports.replace(';', ",")))
}

fn hop_interval(interval: Option<String>) -> Result<Option<u64>> {
    interval.map(|i| i.trim_end_matches('s').parse().map_err(|_| anyhow!("bad port-hopping-interval {i:?}"))).transpose()
}

fn take_hysteria2(server: String, port: u16, options: &mut Options) -> Result<ProxyDef> {
    let (ports, ports_alias) = (options.take("port-hopping"), options.take("ports"));
    let (interval, interval_alias) = (options.take("port-hopping-interval"), options.take("hop-interval"));
    let rate = |value: Option<String>| value.map(|v| crate::proxy::hysteria::parse_rate_mbps(&v)).transpose().map(|v| v.filter(|v| *v > 0));
    Ok(ProxyDef::Hysteria2 {
        server,
        port,
        up_mbps: rate(options.take("up"))?,
        down_mbps: rate(options.take("down"))?,
        password: options.need("password", "hysteria2 needs password")?,
        sni: options.take("sni"),
        skip_cert_verify: options.on("skip-cert-verify"),
        obfs: match options.take("obfs").as_deref() {
            None | Some("none") => None,
            Some("salamander") => Some(options.need("obfs-password", "obfs=salamander needs obfs-password")?),
            Some(other) => bail!("unsupported hysteria2 obfs {other:?} (supported: salamander)"),
        },
        ports: hop_ports(ports.or(ports_alias))?,
        hop_interval: hop_interval(interval.or(interval_alias))?,
    })
}

fn take_hysteria(server: String, port: u16, options: &mut Options) -> Result<ProxyDef> {
    Ok(ProxyDef::Hysteria {
        server,
        port,
        auth: options.need("auth", "hysteria needs auth")?,
        sni: options.take("sni"),
        skip_cert_verify: options.on("skip-cert-verify"),
        obfs: options.take("obfs").filter(|o| !o.is_empty()),
        alpn: options.take("alpn").filter(|a| !a.is_empty()),
        up_mbps: crate::proxy::hysteria::parse_rate_mbps(&options.need("up", "hysteria needs up (Mbps)")?)?,
        down_mbps: crate::proxy::hysteria::parse_rate_mbps(&options.need("down", "hysteria needs down (Mbps)")?)?,
        ports: hop_ports(options.take("port-hopping"))?,
        hop_interval: hop_interval(options.take("port-hopping-interval"))?,
    })
}

fn with_mux(def: ProxyDef, mux: Option<crate::proxy::singmux::MuxOptions>) -> Result<ProxyDef> {
    let Some(mux) = mux else { return Ok(def) };
    match &def {
        ProxyDef::Vless { flow: Some(_), .. } => bail!("smux cannot be used with a VLESS flow"),
        ProxyDef::Shadowsocks { .. } | ProxyDef::Vmess { .. } | ProxyDef::Trojan { .. } | ProxyDef::Vless { .. } => {}
        _ => bail!("smux is only supported on ss, vmess, vless and trojan nodes"),
    }
    Ok(ProxyDef::Muxed { inner: Box::new(def), mux })
}
