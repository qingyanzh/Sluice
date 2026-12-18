use std::collections::HashMap;

use anyhow::{anyhow, bail, Context, Result};

use crate::proxy::obfs::SsPlugin;
use crate::rule::Rule;
use crate::transport::{Layer, WsOpts, XhttpMode, XhttpOpts};

#[derive(Debug, Default)]
pub struct General {
    pub scripting: Option<bool>,
    /// `allow-lan = true`: the HTTP and SOCKS5 listeners take connections from this
    /// network too (their host becomes 0.0.0.0), from `lan-allowed-ips` only, and with
    /// `lan-auth = user:password` only after authenticating.
    pub allow_lan: bool,
    pub lan_allowed_ips: Vec<String>,
    pub lan_auth: Option<(String, String)>,
    /// `gateway-mode = true`: while enhanced mode runs (helper backend), other devices may
    /// use this Mac as their router and DNS server. Without enhanced mode it does nothing.
    pub gateway_mode: bool,
    pub http_listen: Option<String>,
    pub socks5_listen: Option<String>,
    pub api_listen: Option<String>,
    pub geoip_db: Option<String>,
    /// V2Ray geosite.dat file or HTTP(S) URL. Defaults to MetaCubeX's public database.
    pub geosite_db: Option<String>,
    /// MaxMind ASN database (e.g. GeoLite2-ASN.mmdb) for IP-ASN rules.
    pub asn_db: Option<String>,
    pub loglevel: Option<String>,
    pub enhanced_mode: bool,
    pub enhanced_backend: Option<String>,
    /// Allow IPv6 DNS answers and local outbound sockets; absent means enabled.
    pub ipv6: Option<bool>,
    pub dns_ipv6: Option<bool>,
    pub sniff_tls: Vec<crate::rule::PortRange>,
    pub sniff_http: Vec<crate::rule::PortRange>,
    pub sniff_quic: Vec<crate::rule::PortRange>,
    pub tun_mtu: Option<u16>,
    pub fake_ip_range: Option<String>,
    pub dns_server: Vec<String>,
    pub dns_bootstrap: Vec<String>,
    pub dns_bootstrap_system_fallback: bool,
    /// DoH (`https://`), DoT (`tls://`) or DoQ (`quic://`) servers, used instead of `dns_server`.
    pub encrypted_dns_server: Vec<String>,
    /// Send encrypted DNS through the proxy rules instead of straight out.
    pub encrypted_dns_follow_outbound_mode: bool,
    /// `ip:port` or `*:port` destinations whose DNS queries the TUN answers itself.
    pub hijack_dns: Vec<String>,
    /// Domains/globs resolved upstream instead of allocated fake IPs.
    pub always_real_ip: Vec<String>,
    /// More-specific destinations captured even when the physical interface has
    /// a local route; or bypassed over the physical gateway, respectively.
    pub tun_included_routes: Vec<String>,
    pub tun_excluded_routes: Vec<String>,
    pub rule_set_update_interval: Option<u64>,
}

#[derive(Debug, Clone)]
pub enum ProxyDef {
    TlsConfigured { inner: Box<ProxyDef>, options: crate::transport::TlsOptions },
    /// Connections ride a sing-mux session (`smux=true`) over the inner node.
    Muxed { inner: Box<ProxyDef>, mux: crate::proxy::singmux::MuxOptions },
    /// Preserve an explicit per-node UDP policy without changing TCP transport.
    UdpDisabled(Box<ProxyDef>),
    /// Where the node's own connections leave this Mac, and whether QUIC goes through it.
    Egress { inner: Box<ProxyDef>, egress: NodeEgress },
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
    Socks5 { server: String, port: u16, username: Option<String>, password: Option<String>, tls: bool, sni: Option<String>, skip_cert_verify: bool },
    H2Connect { server: String, port: u16, username: Option<String>, password: Option<String>, tls: bool, sni: Option<String>, skip_cert_verify: bool },
    HttpConnect { server: String, port: u16, username: Option<String>, password: Option<String>, tls: bool, sni: Option<String>, skip_cert_verify: bool },
    Shadowsocks { server: String, port: u16, method: String, password: String, plugin: Option<SsPlugin> },
    Ssr(crate::proxy::ssr::Config),
    /// `name = direct[, interface=...]`.
    Direct(crate::direct::Config),
    Trojan { server: String, port: u16, password: String, sni: Option<String>, skip_cert_verify: bool, layer: Option<Layer> },
    AnyTls {
        server: String, port: u16, password: String, sni: Option<String>,
        skip_cert_verify: bool, tfo: bool, alpn: Vec<String>, udp: bool,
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
    fn take(params: &mut HashMap<String, String>) -> Result<Option<Self>> {
        let block_quic = match params.remove("block-quic").as_deref() {
            None | Some("false" | "0") => false,
            Some("true" | "1") => true,
            Some(_) => bail!("block-quic must be true or false"),
        };
        let interface = crate::direct::Config::parse(params)?;
        let egress = NodeEgress { interface, block_quic };
        Ok((egress != NodeEgress::default()).then_some(egress))
    }

    fn parts(&self) -> Vec<String> {
        let mut parts = Vec::new();
        self.interface.to_line(&mut parts);
        parts.remove(0); // "direct"
        if self.block_quic { parts.push("block-quic=true".into()); }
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
        match self { Self::UdpDisabled(inner) | Self::TlsConfigured { inner, .. } | Self::Muxed { inner, .. } | Self::Egress { inner, .. } => inner.underlying(), _ => self }
    }
    pub fn underlying_mut(&mut self) -> &mut Self {
        match self { Self::UdpDisabled(inner) | Self::TlsConfigured { inner, .. } | Self::Muxed { inner, .. } | Self::Egress { inner, .. } => inner.underlying_mut(), _ => self }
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
        if let Self::TlsConfigured { inner, .. } | Self::Muxed { inner, .. } | Self::Egress { inner, .. } = self { return inner.udp_enabled(); }
        if let Self::Snell(config) = self { return config.supports_udp(); }
        !matches!(self, Self::UdpDisabled(_) | Self::AnyTls { udp: false, .. }
            | Self::HttpConnect { .. } | Self::H2Connect { .. } | Self::Ssh(_))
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
            Self::H2Connect { server, port, .. } | Self::Socks5 { server, port, .. } | Self::HttpConnect { server, port, .. }
            | Self::Shadowsocks { server, port, .. } | Self::Trojan { server, port, .. }
            | Self::AnyTls { server, port, .. } | Self::Vless { server, port, .. }
            | Self::Vmess { server, port, .. } | Self::Hysteria2 { server, port, .. } | Self::Hysteria { server, port, .. } => (server, port),
        };
        crate::util::Target::new(server, *port)
    }

    /// Renders the proxy as a `[Proxy]` line that `parse_proxy` reads back.
    pub fn to_line(&self, name: &str) -> String {
        if let Self::UdpDisabled(inner) = self { return format!("{}, udp=false", inner.to_line(name)); }
        if let Self::Egress { inner, egress } = self { return format!("{}, {}", inner.to_line(name), egress.parts().join(", ")); }
        if let Self::Muxed { inner, mux } = self { return format!("{}, {}", inner.to_line(name), mux.parts().join(", ")); }
        if let Self::TlsConfigured { inner, options } = self {
            let mut line = inner.to_line(name);
            if let Some(alpn) = &options.alpn { line.push_str(&format!(", alpn={}", serde_json::to_string(&alpn.join("|")).expect("string serialization"))); }
            if let Some(fingerprint) = &options.client_fingerprint { line.push_str(&format!(", client-fingerprint={}", serde_json::to_string(fingerprint).expect("string serialization"))); }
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
                if !h.hosts.is_empty() { parts.push(format!("h2-host={}", h.hosts.join("|"))); }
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
                parts.push(match layer { Some(Layer::Ws(_)) => "ws=true", Some(Layer::HttpUpgrade(_)) => "http-upgrade=true", _ => "http-header=true" }.into());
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
                let kind = if matches!(self, Self::H2Connect { .. }) { "http2" } else if matches!(self, Self::Socks5 { .. }) { "socks5" } else if *tls { "https" } else { "http" };
                parts.extend([kind.into(), server.clone(), port.to_string()]);
                if matches!(self, Self::H2Connect { tls: false, .. }) { parts.push("tls=false".into()); }
                if matches!(self, Self::Socks5 { .. }) && *tls { parts.push("tls=true".into()); }
                if let Some(value) = username { parts.push(format!("username={value}")); }
                if let Some(value) = password { parts.push(format!("password={value}")); }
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
                if let Some(fp) = client_fingerprint { parts.push(format!("client-fingerprint={fp}")); }
                if let Some(scheme) = padding_scheme {
                    use base64::Engine;
                    parts.push(format!("padding-scheme=base64:{}", base64::engine::general_purpose::STANDARD.encode(scheme)));
                }
                if *tfo { parts.push("tfo=true".into()); }
                if !alpn.is_empty() { parts.push(format!("alpn={}", alpn.join("|"))); }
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
                if let Some(up) = up_mbps { parts.push(format!("up={up}")); }
                if let Some(down) = down_mbps { parts.push(format!("down={down}")); }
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
                if let Some(o) = obfs { parts.push(format!("obfs={o}")); }
                if let Some(a) = alpn { parts.push(format!("alpn={a}")); }
                if let Some(p) = ports { parts.push(format!("port-hopping={}", p.replace(',', ";"))); }
                if let Some(i) = hop_interval { parts.push(format!("port-hopping-interval={i}")); }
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
        let parts: Vec<String> = parts.into_iter().map(|part| {
            if let Some((key, value)) = part.split_once('=') {
                if value.contains([',', '"', '\r', '\n']) || value.trim() != value {
                    return format!("{key}={}", serde_json::to_string(value).expect("string serialization"));
                }
            }
            part
        }).collect();
        format!("{name} = {}", parts.join(", "))
    }
}

/// REALITY parameters as written in configs and links (validated when the router is built).
#[derive(Debug, Clone, PartialEq)]
pub struct RealityDef {
    pub public_key: String,
    pub short_id: String,
}

#[derive(Debug, Clone, PartialEq)]
pub enum GroupKind {
    Select,
    /// Picks the lowest `metric` reading; only switches when the gain exceeds `tolerance_ms`,
    /// which is in the same reading.
    UrlTest { tolerance_ms: u64, metric: LatencyMetric },
    /// Picks the first option that passes the health check.
    Fallback,
    /// Spreads connections randomly over healthy options.
    LoadBalance,
    /// Adaptive quality from real connection first responses, tests and failures.
    Smart { priorities: Vec<(String, f64)> },
    /// First matching condition of the current outgoing network, otherwise default.
    Subnet { default: String, entries: Vec<(String, String)> },
    /// Ordered TCP proxy hops, entry first and exit last.
    Relay,
}

#[derive(Debug, Clone)]
pub struct GroupDef {
    pub name: String,
    pub kind: GroupKind,
    pub options: Vec<String>,
    /// Rendezvous hash by destination host for load-balance.
    pub persistent: bool,
    /// Imported Clash load-balancing semantics, separate from native persistent hashing.
    pub strategy: Option<BalanceStrategy>,
    pub url: String,
    pub interval_secs: u64,
    /// Subscription URL or file whose nodes are appended to `options`.
    pub policy_path: Option<String>,
    pub user_agent: Option<String>,
    /// Only subscription nodes whose name matches this regex are kept.
    pub policy_filter: Option<String>,
    /// Subscription nodes whose name matches this regex are left out.
    pub policy_exclude: Option<String>,
    pub update_interval_secs: u64,
    /// Named subscription sources whose nodes are flattened into this group.
    pub sources: Vec<String>,
    /// Of `sources`, those whose nodes are taken in name order rather than the source's own
    /// order (`use-by-name=`): a mihomo `include-all-proxies` lists the config's proxies sorted.
    pub sources_by_name: Vec<String>,
    pub node_filter: Option<String>,
    /// Source nodes whose name matches this regex are left out.
    pub node_exclude_filter: Option<String>,
    /// Source nodes of these protocol types (`ss`, `http`, ...) are left out.
    pub node_exclude_type: Vec<String>,
    /// The region this group stands for (`HK`, ... or `OTHER`). A node whose exit
    /// region is known (`Config::node_regions`) is placed by it instead of `node_filter`.
    pub node_region: Option<String>,
    /// Exclude source nodes by confirmed exit; unknown exits use the paired name filter.
    pub node_exclude_regions: Vec<String>,
    pub node_exclude_region_filter: Option<String>,
    pub import_groups: bool,
    /// Only for `[Subscription]`: the source's rules are loaded at each
    /// `SUBSCRIPTION-RULES,<name>` line of `[Rule]`.
    pub import_rules: bool,
    /// Only for `[Subscription]`: a template of groups and rules with no nodes of its
    /// own; its `include-all-providers` groups take the profile's other subscriptions.
    pub template: bool,
    /// Set while loading, never parsed: why the group is not what it was written as.
    /// `regions-unavailable`: a template group that picks among region groups lost all
    /// of them because no subscription has nodes there, so only its non-region
    /// members remain. Service-restricted groups instead reject when empty.
    pub note: Option<&'static str>,
    /// No usable node: the group holds only the REJECT placeholder (set on load, not parsed).
    pub empty: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BalanceStrategy { ConsistentHashing, RoundRobin, StickySessions }

impl BalanceStrategy {
    pub fn parse(value: &str) -> Result<Self> {
        match value {
            "consistent-hashing" => Ok(Self::ConsistentHashing),
            "round-robin" => Ok(Self::RoundRobin),
            "sticky-sessions" => Ok(Self::StickySessions),
            _ => bail!("unsupported load-balance strategy {value:?}"),
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Self::ConsistentHashing => "consistent-hashing",
            Self::RoundRobin => "round-robin",
            Self::StickySessions => "sticky-sessions",
        }
    }
}

#[derive(Debug, Clone)]
pub struct SubscriptionDef {
    pub name: String,
    pub path: String,
    pub user_agent: Option<String>,
    pub filter: Option<String>,
    pub exclude: Option<String>,
    pub update_interval_secs: u64,
    /// A Sluice template (`template=true, import-groups=true, import-rules=true`): groups and
    /// rules, no nodes of its own. Every other subscription gives only nodes.
    pub template: bool,
}

pub const DEFAULT_TEST_URL: &str = "https://www.gstatic.com/generate_204";

/// Which reading of a node test (`router::Readings`) a url-test group compares. Connect time is
/// not one: whether it includes the node's own connection to the target depends on the protocol
/// (SOCKS5, HTTP CONNECT and Hysteria 2 wait for it; Shadowsocks, VMess, Trojan, VLESS, TUIC and
/// Snell do not, and a reused session has no handshake at all), so comparing it would favour some
/// protocols over others.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LatencyMetric {
    /// A second request on the connection the test already opened: the path's own round trip.
    Rtt,
    /// From the start of the test to the first response's status line: everything up to and
    /// including one request through the node to the target.
    FirstResponse,
}

/// What a url-test group compares when its line names neither `latency-metric=` nor `tolerance=`.
/// The app's editor shows the core's value (`/v1/policies` gives each url-test group's `latency_metric`).
pub const DEFAULT_LATENCY_METRIC: LatencyMetric = LatencyMetric::Rtt;

/// A line that sets `tolerance=` without `latency-metric=` was written when the only reading was
/// the first response (by hand, by the app before 2026-12, or imported from mihomo, whose delay is
/// the same full request): its tolerance stays in that unit.
pub const LEGACY_TOLERANCE_METRIC: LatencyMetric = LatencyMetric::FirstResponse;

impl LatencyMetric {
    pub fn parse(value: &str) -> Result<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "rtt" => Ok(Self::Rtt),
            "first-response" => Ok(Self::FirstResponse),
            "connect" => bail!("latency-metric=connect is not supported: connect time is measured to different points by different protocols"),
            _ => bail!("latency-metric must be rtt or first-response (got {value:?})"),
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Self::Rtt => "rtt",
            Self::FirstResponse => "first-response",
        }
    }
}

impl GroupDef {
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn to_line(&self) -> String {
        let kind = match self.kind {
            GroupKind::Select => "select",
            GroupKind::UrlTest { .. } => "url-test",
            GroupKind::Fallback => "fallback",
            GroupKind::LoadBalance => "load-balance",
            GroupKind::Relay => "relay",
            GroupKind::Smart { .. } => "smart",
            GroupKind::Subnet { .. } => "subnet",
        };
        if let GroupKind::Subnet { default, entries } = &self.kind {
            let mut parts = vec!["subnet".to_string(), format!("default={default}")];
            parts.extend(entries.iter().map(|(condition, policy)| format!("{condition}={policy}")));
            return format!("{} = {}", self.name, parts.join(", "));
        }
        let mut parts = vec![kind.to_string()];
        if let GroupKind::Smart { priorities } = &self.kind {
            if !priorities.is_empty() { parts.push(format!("policy-priority=\"{}\"", priorities.iter().map(|(re, factor)| format!("{re}:{factor}")).collect::<Vec<_>>().join(";"))); }
        }
        parts.extend(self.options.iter().cloned());
        if self.persistent { parts.push("persistent=true".into()); }
        if let Some(strategy) = self.strategy { parts.push(format!("strategy={}", strategy.name())); }
        parts.push(format!("url=\"{}\"", self.url));
        parts.push(format!("interval={}", self.interval_secs));
        if let GroupKind::UrlTest { tolerance_ms, metric } = self.kind {
            // Always both: a tolerance alone means the first response (`LEGACY_TOLERANCE_METRIC`).
            parts.push(format!("tolerance={tolerance_ms}"));
            parts.push(format!("latency-metric={}", metric.name()));
        }
        for (key, value) in [("policy-path", &self.policy_path), ("user-agent", &self.user_agent), ("policy-regex-filter", &self.policy_filter), ("policy-regex-exclude", &self.policy_exclude)] {
            if let Some(value) = value {
                parts.push(format!("{key}=\"{value}\""));
            }
        }
        parts.push(format!("update-interval={}", self.update_interval_secs));
        if !self.sources.is_empty() { parts.push(format!("use={}", self.sources.join("|"))); }
        if !self.sources_by_name.is_empty() { parts.push(format!("use-by-name={}", self.sources_by_name.join("|"))); }
        if let Some(filter) = &self.node_filter { parts.push(format!("node-filter=\"{filter}\"")); }
        if let Some(filter) = &self.node_exclude_filter { parts.push(format!("node-exclude-filter=\"{filter}\"")); }
        if !self.node_exclude_type.is_empty() { parts.push(format!("node-exclude-type={}", self.node_exclude_type.join("|"))); }
        if let Some(region) = &self.node_region { parts.push(format!("node-region={region}")); }
        if !self.node_exclude_regions.is_empty() { parts.push(format!("node-exclude-regions={}", self.node_exclude_regions.join("|"))); }
        if let Some(filter) = &self.node_exclude_region_filter { parts.push(format!("node-exclude-region-filter=\"{filter}\"")); }
        format!("{} = {}", self.name, parts.join(", "))
    }
}

/// Where a loaded rule came from: a template's source rule (`kind` "template", `id` its
/// [`crate::profile_import::rule_id`], which `SUBSCRIPTION-RULES,…,skip=` names) or a module
/// (`kind` "module", `id` its place among the module's rules). The app names the source; only a
/// template's rule can be turned off from the rules page.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RuleOrigin {
    pub source: String,
    pub id: String,
    pub kind: &'static str,
}

#[derive(Debug, Default)]
pub struct Config {
    pub scripts: Vec<crate::script::ScriptConfig>,
    pub script_store_uid: u32,
    pub script_store: Option<std::path::PathBuf>,
    pub general: General,
    pub proxies: Vec<(String, ProxyDef)>,
    pub groups: Vec<GroupDef>,
    pub rules: Vec<Rule>,
    /// `SUBSCRIPTION-RULES,<name>[,skip=<id>|<id>]` lines: where in `rules` that
    /// subscription's rules go, and the source rules left out (by [`crate::profile_import::rule_id`]).
    pub rule_imports: Vec<(usize, String, Vec<String>)>,
    /// For each rule after loading: where it came from, when not the profile itself.
    pub rule_origins: Vec<Option<RuleOrigin>>,
    /// Confirmed exit regions of nodes, by node identity (`kind|server|port`), from
    /// `<profile>.node-regions.json`; see `GroupDef::node_region`.
    pub node_regions: HashMap<String, String>,
    /// `[Host]` lines: name or wildcard pattern, and its value (addresses or `server:...`).
    pub hosts: Vec<(String, String)>,
    /// `[Network DNS]` lines: a network condition (as in `subnet` groups) and the DNS
    /// servers to use while it matches. The first matching line wins.
    pub network_dns: Vec<(String, String)>,
    pub dns_rules: Vec<crate::dns::RuleConfig>,
    pub dns_fallback: Option<crate::dns::FallbackConfig>,
    pub mitm: crate::mitm::MitmConfig,
    pub rewrites: crate::rewrite::Rewrites,
    pub subscriptions: Vec<crate::subscription::SubscriptionInfo>,
    pub providers: Vec<SubscriptionDef>,
    pub subscription_nodes: Vec<crate::subscription::SubscriptionNode>,
    /// `[Egress Guard]`: apps and domains that may only leave through verified exits.
    pub guard: crate::guard::GuardConfig,
    /// `[Node Scope]`: the nodes `use=*` (and a template's `include-all-providers`)
    /// takes in this profile. `None` is every node.
    pub node_scope: Option<NodeScope>,
    /// Resolved by subscription::AllNodes once; shared by use=* and global candidates.
    pub scoped_node_options: Option<Vec<String>>,
    /// Chains (`relay` groups) that came from the node library: nodes, not policies,
    /// so `use=*` offers them.
    pub library_chains: Vec<String>,
    /// Single nodes named in `[Node Scope]` that no source has any more (set on load).
    pub node_scope_missing: usize,
    /// `[Module]` lines, and what loading them did (`crate::module::apply`).
    pub modules: Vec<crate::module::ModuleDef>,
    pub module_status: Vec<crate::module::ModuleStatus>,
    /// The text this was parsed from, so modules can be merged into it.
    pub source: String,
    /// Subscriptions that came from the node library. One that cannot be downloaded is an
    /// error of that subscription, never of the profile being loaded or checked: every
    /// profile loads them all, so one broken source must not stop every profile.
    pub library_subscriptions: Vec<String>,
    /// Group references a Sluice template renamed (`# sluice-template-renames:`): old, new.
    pub template_renames: Vec<(String, String)>,
}

/// Which nodes a profile's "all nodes" means (`[Node Scope]`): whole subscriptions,
/// whose new nodes join on update, and single nodes. A subscription node is named by
/// its server identity (`kind|server|port`, as saved choices are), a manual node or a
/// chain by its name.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct NodeScope {
    pub subscriptions: Vec<String>,
    pub nodes: Vec<String>,
}

impl NodeScope {
    pub fn takes_subscription(&self, name: &str) -> bool { self.subscriptions.iter().any(|s| s == name) }
    /// A manual node or chain, by its name: names are case-sensitive everywhere else, so
    /// `HK` and `hk` are different nodes here too.
    pub fn takes_node(&self, name: &str) -> bool { self.nodes.iter().any(|n| n == name) }
    /// A subscription node, by its server identity (`kind|server|port`), whose host part
    /// is case-insensitive.
    pub fn takes_server(&self, identity: &str) -> bool { self.nodes.iter().any(|n| n.eq_ignore_ascii_case(identity)) }
}

fn split_kv(line: &str) -> Result<(&str, &str)> {
    let (k, v) = line.split_once('=').ok_or_else(|| anyhow!("expected `key = value`"))?;
    Ok((k.trim(), v.trim()))
}

fn list(v: &str) -> Vec<String> {
    v.split(',').map(str::trim).filter(|s| !s.is_empty()).map(String::from).collect()
}

fn unquote(s: &str) -> &str {
    s.strip_prefix('"').and_then(|s| s.strip_suffix('"')).unwrap_or(s)
}

/// Accepts `addr:port` or a bare port (bound to localhost).
/// The same port on every interface.
fn lan_listen(addr: &str) -> String {
    match addr.parse::<std::net::SocketAddr>() {
        Ok(a) => format!("0.0.0.0:{}", a.port()),
        Err(_) => addr.rsplit_once(':').map_or_else(|| addr.to_string(), |(_, port)| format!("0.0.0.0:{port}")),
    }
}

fn listen_addr(v: &str) -> String {
    if v.parse::<u16>().is_ok() {
        format!("127.0.0.1:{v}")
    } else {
        v.to_string()
    }
}

/// The comma-separated fields of a proxy line's value; quoted values may hold commas.
fn proxy_fields(rest: &str) -> Result<Vec<&str>> {
    let mut quoted = false;
    let mut escaped = false;
    let parts: Vec<&str> = rest.split(|c| {
        if escaped { escaped = false; return false; }
        if quoted && c == '\\' { escaped = true; return false; }
        if c == '"' { quoted = !quoted; }
        c == ',' && !quoted
    }).map(str::trim).collect();
    if quoted || escaped { bail!("unterminated quoted proxy value"); }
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

fn parse_proxy_with(line: &str, lenient: bool) -> Result<(String, ProxyDef, Vec<String>)> {
    let (name, rest) = split_kv(line)?;
    let parts = proxy_fields(rest)?;
    let value = |s: &str| -> Result<String> {
        if s.starts_with('"') {
            // New exports use JSON escapes. Retain legacy quoted paths such as
            // "DOMAIN\user", whose backslash sequence is not JSON.
            serde_json::from_str(s).or_else(|_| {
                s.strip_prefix('"').and_then(|s| s.strip_suffix('"')).map(str::to_string)
                    .ok_or_else(|| anyhow!("invalid quoted proxy value"))
            })
        }
        else { Ok(s.to_string()) }
    };
    if parts[0].eq_ignore_ascii_case("external") {
        // A program to run: only a profile's own lines may name one, never a subscription.
        if lenient { bail!("unsupported proxy type \"external\" here: a program to run is added in Sluice itself, never from a subscription or pasted text"); }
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
        if !unknown.is_empty() { bail!("unsupported external parameter(s): {}", unknown.join(", ")); }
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
        if params.get(key).is_some_and(|value| !matches!(value.as_str(), "true" | "false" | "1" | "0")) { bail!("{key} must be true or false"); }
    }
    if matches!(parts[0].to_ascii_lowercase().as_str(), "http" | "https" | "http2" | "ssh") && params.get("udp").is_some_and(|value| matches!(value.as_str(), "true" | "1")) { bail!("this proxy type does not support UDP"); }
    if matches!(parts[0].to_ascii_lowercase().as_str(), "trojan" | "anytls") && params.get("tls").is_some_and(|value| matches!(value.as_str(), "false" | "0")) { bail!("this protocol requires TLS"); }
    let udp_disabled = if !parts[0].eq_ignore_ascii_case("anytls") {
        match params.remove("udp").as_deref() {
            None | Some("true" | "1") => false,
            Some("false" | "0") => true,
            Some(_) => bail!("udp must be true or false"),
        }
    } else { false };
    let stream_tls_options = if matches!(parts[0].to_ascii_lowercase().as_str(), "trojan" | "vmess" | "vless" | "socks5" | "socks5-tls" | "http" | "https" | "http2") {
        Some(crate::transport::TlsOptions {
            alpn: params.remove("alpn").map(|value| value.split('|').map(String::from).collect()),
            client_fingerprint: params.remove("client-fingerprint"),
        })
    } else { None };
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
        matches!(take("ws").as_deref(), Some("true" | "1"))
            .then(|| Layer::Ws(WsOpts::from_params(take("ws-path"), take("ws-headers"))))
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

pub(crate) fn parse_group(line: &str) -> Result<GroupDef> {
    let (name, rest) = split_kv(line)?;
    let mut quoted = false;
    let mut parts = rest.split(|c| {
        if c == '"' { quoted = !quoted; }
        c == ',' && !quoted
    }).map(str::trim).filter(|p| !p.is_empty());
    let kind = parts.next().ok_or_else(|| anyhow!("empty group"))?.to_ascii_lowercase();
    if kind == "subnet" {
        let mut default = None;
        let mut entries = Vec::new();
        for part in parts {
            let (condition, policy) = part.split_once('=').ok_or_else(|| anyhow!("subnet entries require condition=policy"))?;
            let (condition, policy) = (condition.trim(), unquote(policy.trim()));
            if policy.is_empty() { bail!("empty subnet policy"); }
            if condition.eq_ignore_ascii_case("default") {
                if default.replace(policy.to_string()).is_some() { bail!("duplicate subnet default"); }
            } else {
                crate::policy::validate_condition(condition)?;
                entries.push((condition.to_string(), policy.to_string()));
            }
        }
        let default = default.ok_or_else(|| anyhow!("subnet requires default=policy"))?;
        let mut group = parse_group(&format!("{name} = select, {default}"))?;
        for (_, policy) in &entries { if !group.options.contains(policy) { group.options.push(policy.clone()); } }
        group.kind = GroupKind::Subnet { default, entries };
        return Ok(group);
    }
    let (mut options, mut params) = (Vec::new(), HashMap::new());
    for p in parts {
        match p.split_once('=') {
            Some((k, v)) => {
                params.insert(k.trim().to_ascii_lowercase(), unquote(v.trim()).to_string());
            }
            None => options.push(p.to_string()),
        }
    }
    let num = |k: &str, default: u64| -> Result<u64> {
        params.get(k).map_or(Ok(default), |v| v.parse().map_err(|_| anyhow!("bad {k} {v:?}")))
    };
    let kind = match kind.as_str() {
        "select" => GroupKind::Select,
        "url-test" => GroupKind::UrlTest {
            tolerance_ms: num("tolerance", 100)?,
            metric: match params.get("latency-metric") {
                Some(value) => LatencyMetric::parse(value)?,
                None if params.contains_key("tolerance") => LEGACY_TOLERANCE_METRIC,
                None => DEFAULT_LATENCY_METRIC,
            },
        },
        "fallback" => GroupKind::Fallback,
        "load-balance" => GroupKind::LoadBalance,
        "relay" => GroupKind::Relay,
        "smart" => {
            let mut priorities = Vec::new();
            if let Some(value) = params.get("policy-priority") {
                for part in value.split(';') {
                    let (pattern, factor) = part.rsplit_once(':').ok_or_else(|| anyhow!("policy-priority requires regex:factor pairs"))?;
                    crate::policy::priority_regex(pattern).context("bad policy-priority regex")?;
                    let factor: f64 = factor.parse().context("bad policy-priority factor")?;
                    if !factor.is_finite() || factor <= 0.0 { bail!("policy-priority factor must be positive and finite"); }
                    priorities.push((pattern.to_string(), factor));
                }
            }
            GroupKind::Smart { priorities }
        },
        other => bail!("unsupported group type {other:?} (supported: select, url-test, fallback, load-balance, relay, smart, subnet)"),
    };
    let policy_path = params.get("policy-path").cloned();
    let list = |key: &str| -> Vec<String> { params.get(key).map(|v| v.split('|').map(str::trim).filter(|s| !s.is_empty()).map(String::from).collect()).unwrap_or_default() };
    let sources = list("use");
    // Only a source the group uses; one an editor removed from `use=` but left here is ignored.
    let sources_by_name: Vec<String> = list("use-by-name").into_iter().filter(|s| sources.contains(s)).collect();
    let node_filter = params.get("node-filter").cloned();
    if let Some(filter) = &node_filter { crate::util::NameFilter::new(filter).context("bad node-filter")?; }
    let node_exclude_filter = params.get("node-exclude-filter").cloned();
    if let Some(filter) = &node_exclude_filter { crate::util::NameFilter::new(filter).context("bad node-exclude-filter")?; }
    let node_region = params.get("node-region").map(|r| r.trim().to_ascii_uppercase());
    if node_region.as_ref().is_some_and(|r| r != "OTHER" && !(r.len() == 2 && r.bytes().all(|b| b.is_ascii_alphabetic()))) {
        bail!("node-region must be a two-letter region code or OTHER");
    }
    let node_exclude_regions: Vec<_> = list("node-exclude-regions").into_iter().map(|r| r.to_ascii_uppercase()).collect();
    if node_exclude_regions.iter().any(|r| r.len() != 2 || !r.bytes().all(|b| b.is_ascii_alphabetic())) {
        bail!("node-exclude-regions must contain two-letter region codes");
    }
    let node_exclude_region_filter = params.get("node-exclude-region-filter").cloned();
    if node_exclude_regions.is_empty() != node_exclude_region_filter.is_none() {
        bail!("node-exclude-regions and node-exclude-region-filter must be configured together");
    }
    if let Some(filter) = &node_exclude_region_filter {
        crate::util::NameFilter::new(filter).context("bad node-exclude-region-filter")?;
    }
    let node_exclude_type: Vec<String> = params.get("node-exclude-type").map(|v| v.split('|').map(str::trim)
        .filter(|s| !s.is_empty()).map(str::to_ascii_lowercase).collect()).unwrap_or_default();
    let user_agent = params.get("user-agent").cloned();
    if let Some(value) = &user_agent {
        http::HeaderValue::from_str(value).context("bad user-agent")?;
    }
    if options.is_empty() && policy_path.is_none() && sources.is_empty() {
        bail!("group {name:?} has no options");
    }
    if let Some(re) = params.get("policy-regex-filter") {
        crate::util::NameFilter::new(re).map_err(|e| anyhow!("bad policy-regex-filter: {e}"))?;
    }
    if let Some(re) = params.get("policy-regex-exclude") {
        crate::util::NameFilter::new(re).map_err(|e| anyhow!("bad policy-regex-exclude: {e}"))?;
    }
    let supported = ["policy-path", "policy-regex-exclude", "use", "use-by-name", "node-filter", "node-exclude-filter", "node-exclude-type", "node-region", "node-exclude-regions", "node-exclude-region-filter", "user-agent", "policy-regex-filter",
        "url", "interval", "update-interval", "import-groups", "import-rules", "template", "tolerance", "latency-metric", "persistent", "policy-priority", "strategy"];
    let mut unknown: Vec<_> = params.keys().filter(|key| !supported.contains(&key.as_str())).map(String::as_str).collect();
    unknown.sort_unstable();
    if !unknown.is_empty() { bail!("unsupported group parameter(s): {}", unknown.join(", ")); }
    let persistent = match params.get("persistent").map(String::as_str) {
        None | Some("false" | "0") => false, Some("true" | "1") => true,
        _ => bail!("persistent must be true or false"),
    };
    if params.contains_key("policy-priority") && !matches!(kind, GroupKind::Smart { .. }) { bail!("policy-priority requires a smart group"); }
    // Only url-test compares test readings: fallback takes the first option that passes, load-balance
    // only whether one passes, smart its own model of real first responses.
    if params.contains_key("latency-metric") && !matches!(kind, GroupKind::UrlTest { .. }) {
        bail!("latency-metric requires a url-test group (fallback, load-balance and smart do not compare test readings)");
    }
    if persistent && kind != GroupKind::LoadBalance { bail!("persistent requires a load-balance group"); }
    let strategy = params.get("strategy").map(|value| BalanceStrategy::parse(value)).transpose()?;
    if strategy.is_some() && (kind != GroupKind::LoadBalance || persistent) {
        bail!("strategy requires a load-balance group without persistent=true");
    }
    Ok(GroupDef {
        name: name.to_string(),
        kind,
        options,
        persistent,
        strategy,
        url: params.get("url").cloned().unwrap_or_else(|| DEFAULT_TEST_URL.to_string()),
        interval_secs: num("interval", 600)?.max(10),
        policy_path,
        user_agent,
        policy_filter: params.get("policy-regex-filter").cloned(),
        policy_exclude: params.get("policy-regex-exclude").cloned(),
        update_interval_secs: num("update-interval", 86400)?.max(60),
        sources,
        sources_by_name,
        node_filter,
        node_exclude_filter,
        node_exclude_type,
        node_region,
        node_exclude_regions,
        node_exclude_region_filter,
        import_groups: match params.get("import-groups").map(String::as_str) {
            None | Some("false") => false,
            Some("true") => true,
            _ => bail!("import-groups must be true or false"),
        },
        import_rules: match params.get("import-rules").map(String::as_str) {
            None | Some("false") => false,
            Some("true") => true,
            _ => bail!("import-rules must be true or false"),
        },
        template: match params.get("template").map(String::as_str) {
            None | Some("false") => false,
            Some("true") => true,
            _ => bail!("template must be true or false"),
        },
        note: None,
        empty: false,
    })
}

impl Config {
    /// Parses a profile. An error in a line carries `config.line` with its number.
    pub fn parse(text: &str) -> Result<Self> {
        let at = std::cell::Cell::new(0);
        Self::parse_lines(text, &at).map_err(|error| match at.get() {
            0 => error,
            line => anyhow::Error::new(crate::problem::Cause::new(crate::problem::Code::ConfigLine, format!("line {line}")).at_line(line).wrapping(error)),
        })
    }

    fn parse_lines(text: &str, at: &std::cell::Cell<usize>) -> Result<Self> {
        let mut cfg = Config { mitm: crate::mitm::MitmConfig::new(), ..Config::default() };
        let mut section = String::new();
        for (i, raw) in text.lines().enumerate() {
            at.set(i + 1);
            let line = raw.trim();
            if line.is_empty() || line.starts_with('#') || line.starts_with(';') || line.starts_with("//") {
                continue;
            }
            if line.starts_with('[') && line.ends_with(']') {
                section = line[1..line.len() - 1].trim().to_string();
                if !matches!(section.as_str(), "General" | "Proxy" | "Proxy Group" | "Subscription" |
                    "Host" | "Network DNS" | "DNS Rule" | "DNS Fallback" | "Rule" | "MITM" | "URL Rewrite" | "Header Rewrite" | "Body Rewrite" | "Map Local" | "Egress Guard" | "Node Scope" | "Module" | "Script") {
                    bail!("line {}: unsupported section [{}]", i + 1, section);
                }
                if section == "Node Scope" { cfg.node_scope.get_or_insert_with(NodeScope::default); }
                continue;
            }
            // Never echo a whole config line: proxy credentials may be present.
            let ctx = || format!("line {}", i + 1);
            match section.as_str() {
                "General" => {
                    let (k, v) = split_kv(line).with_context(ctx)?;
                    let g = &mut cfg.general;
                    match k {
                        "scripting" => g.scripting = Some(match v { "true" => true, "false" => false, _ => bail!("scripting must be true or false") }),
                        "http-listen" => g.http_listen = Some(listen_addr(v)),
                        "socks5-listen" => g.socks5_listen = Some(listen_addr(v)),
                        "api-listen" => g.api_listen = Some(listen_addr(v)),
                        "geoip-db" => g.geoip_db = Some(v.to_string()),
                        "geosite-db" => g.geosite_db = Some(v.to_string()),
                        "asn-db" => g.asn_db = Some(v.to_string()),
                        "loglevel" => g.loglevel = Some(v.to_string()),
                        "ipv6" => g.ipv6 = Some(match v { "true" | "1" => true, "false" | "0" => false, _ => bail!("invalid ipv6 value {v:?}") }),
                        "dns-ipv6" => g.dns_ipv6 = Some(match v { "true" | "1" => true, "false" | "0" => false, _ => bail!("invalid dns-ipv6 value") }),
                        "sniff-tls" | "sniff-http" | "sniff-quic" => {
                            let ranges = list(v).iter().map(|port| crate::rule::PortRange::parse(port)).collect::<Result<_>>()?;
                            match k {
                                "sniff-tls" => g.sniff_tls = ranges,
                                "sniff-http" => g.sniff_http = ranges,
                                _ => g.sniff_quic = ranges,
                            }
                        }
                        "enhanced-mode" => g.enhanced_mode = matches!(v, "true" | "1"),
                        "enhanced-backend" => {
                            if !matches!(v, "helper" | "network-extension") { bail!("invalid enhanced-backend"); }
                            g.enhanced_backend = Some(v.into());
                        },
                        "tun-mtu" => g.tun_mtu = Some(v.parse().map_err(|_| anyhow!("bad tun-mtu")).with_context(ctx)?),
                        "fake-ip-range" => g.fake_ip_range = Some(v.to_string()),
                        "rule-set-update-interval" => {
                            g.rule_set_update_interval = Some(v.parse().map_err(|_| anyhow!("bad rule-set-update-interval")).with_context(ctx)?)
                        }
                        "dns-server" => {
                            g.dns_server = v.split(',').map(str::trim).filter(|s| !s.is_empty() && *s != "system").map(String::from).collect()
                        }
                        "dns-bootstrap-server" => g.dns_bootstrap = list(v),
                        "dns-bootstrap-system-fallback" => g.dns_bootstrap_system_fallback = matches!(v, "true" | "1"),
                        "encrypted-dns-server" => g.encrypted_dns_server = list(v),
                        "encrypted-dns-follow-outbound-mode" => g.encrypted_dns_follow_outbound_mode = matches!(v, "true" | "1"),
                        "hijack-dns" => g.hijack_dns = list(v),
                        "always-real-ip" => g.always_real_ip = list(v),
                        "allow-lan" => g.allow_lan = match v { "true" | "1" => true, "false" | "0" => false, _ => bail!("{}: allow-lan must be true or false", ctx()) },
                        "gateway-mode" => g.gateway_mode = match v { "true" | "1" => true, "false" | "0" => false, _ => bail!("{}: gateway-mode must be true or false", ctx()) },
                        "lan-allowed-ips" => {
                            let ranges = list(v);
                            for range in &ranges { crate::rule::Cidr::parse(range).with_context(|| format!("{}: lan-allowed-ips {range:?}", ctx()))?; }
                            g.lan_allowed_ips = ranges;
                        }
                        "lan-auth" => {
                            let (user, pass) = v.split_once(':').filter(|(u, p)| !u.is_empty() && !p.is_empty())
                                .ok_or_else(|| anyhow!("{}: lan-auth must be user:password", ctx()))?;
                            g.lan_auth = Some((user.to_string(), pass.to_string()));
                        }
                        "tun-included-routes" => g.tun_included_routes = list(v),
                        "tun-excluded-routes" => g.tun_excluded_routes = list(v),
                        _ => bail!("line {}: unsupported [General] option {k:?}", i + 1),
                    }
                }
                "Proxy" => cfg.proxies.push(parse_proxy(line).with_context(ctx)?),
                "Proxy Group" => {
                    let group = parse_group(line).with_context(ctx)?;
                    if group.policy_path.is_some() || group.import_groups || group.import_rules || group.template {
                        bail!("{}: policy-path, import-groups, import-rules and template belong in [Subscription]", ctx());
                    }
                    cfg.groups.push(group);
                }
                "Subscription" => {
                    let (name, params) = split_kv(line).with_context(ctx)?;
                    if name.is_empty() || name.contains(['|', ',', '=', '\r', '\n']) {
                        bail!("{}: invalid subscription name", ctx());
                    }
                    let group = parse_group(&format!("{name} = select, {params}")).with_context(ctx)?;
                    let path = group.policy_path.ok_or_else(|| anyhow!("{}: subscription needs policy-path", ctx()))?;
                    if path.is_empty() || !group.options.is_empty() || !group.sources.is_empty() {
                        bail!("{}: subscription only accepts source parameters", ctx());
                    }
                    cfg.providers.push(SubscriptionDef { name: name.into(), path, user_agent: group.user_agent,
                        filter: group.policy_filter, exclude: group.policy_exclude, update_interval_secs: group.update_interval_secs, template: group.template });
                    // Groups and rules come only from a Sluice template, and a template brings both.
                    if (group.import_groups || group.import_rules || group.template) && !(group.import_groups && group.import_rules && group.template) {
                        bail!("{}: template=true, import-groups=true and import-rules=true go together", ctx());
                    }
                }
                "Host" => {
                    let (k, v) = split_kv(line).with_context(ctx)?;
                    cfg.hosts.push((k.to_string(), v.to_string()));
                }
                "Node Scope" => {
                    let (k, v) = split_kv(line).with_context(ctx)?;
                    let value = unquote(v).trim().to_string();
                    if value.is_empty() { bail!("{}: [Node Scope] needs a value", ctx()); }
                    let scope = cfg.node_scope.get_or_insert_with(NodeScope::default);
                    match k {
                        "subscription" => scope.subscriptions.push(value),
                        "node" => scope.nodes.push(value),
                        other => bail!("{}: [Node Scope] takes subscription = <name> or node = <name or kind|server|port>, not {other:?}", ctx()),
                    }
                }
                "Network DNS" => {
                    let (k, v) = split_kv(line).with_context(ctx)?;
                    if !k.contains(':') {
                        bail!("line {}: [Network DNS] needs a condition such as SSID:Home or TYPE:WIRED", i + 1);
                    }
                    crate::policy::validate_condition(k).with_context(ctx)?;
                    if v.split(',').all(|s| s.trim().is_empty()) {
                        bail!("line {}: [Network DNS] {k} lists no DNS server", i + 1);
                    }
                    cfg.network_dns.push((k.to_string(), v.to_string()));
                }
                "DNS Rule" => cfg.dns_rules.push(serde_json::from_str(line).with_context(ctx)?),
                "DNS Fallback" => {
                    let fallback = serde_json::from_str(line).with_context(ctx)?;
                    if cfg.dns_fallback.replace(fallback).is_some() { bail!("[DNS Fallback] accepts one configuration"); }
                }
                "Rule" => match line.split_once(',').filter(|(kind, _)| kind.trim().eq_ignore_ascii_case("SUBSCRIPTION-RULES")) {
                    // Filled in from the subscription when it is loaded.
                    Some((_, rest)) => {
                        let mut parts = rest.split(',').map(str::trim);
                        let name = parts.next().unwrap_or_default().to_string();
                        let mut skip = Vec::new();
                        for part in parts {
                            match part.split_once('=') {
                                Some(("skip", ids)) => skip.extend(ids.split('|').map(str::trim).filter(|id| !id.is_empty()).map(String::from)),
                                _ => bail!("{}: SUBSCRIPTION-RULES only accepts skip=<id>|<id>", ctx()),
                            }
                        }
                        if name.is_empty() { bail!("{}: SUBSCRIPTION-RULES needs a subscription name", ctx()); }
                        cfg.rule_imports.push((cfg.rules.len(), name, skip));
                    }
                    None => cfg.rules.push(Rule::parse(line).with_context(ctx)?),
                },
                "MITM" => {
                    let (k, v) = split_kv(line).with_context(ctx)?;
                    if !matches!(k, "hostname" | "ca-p12" | "ca-passphrase" | "ca-cert" | "ca-key" | "skip-server-cert-verify" | "h2" | "enable" | "http-capture") {
                        bail!("line {}: unsupported [MITM] option {k:?}", i + 1);
                    }
                    cfg.mitm.set(k, v);
                }
                "Egress Guard" => cfg.guard.set(line).with_context(ctx)?,
                "Script" => {
                    let script = crate::script::ScriptConfig::parse(line).with_context(ctx)?;
                    if cfg.scripts.iter().any(|s| s.name == script.name) { bail!("duplicate script name {:?}", script.name); }
                    cfg.scripts.push(script);
                }
                "Module" => {
                    let module = crate::module::ModuleDef::parse(line).with_context(ctx)?;
                    if cfg.modules.iter().any(|m| m.name == module.name) { bail!("{}: module {:?} is listed twice", ctx(), module.name); }
                    cfg.modules.push(module);
                }
                "Map Local" => cfg.rewrites.local.push(crate::map_local::MapLocal::parse(line).with_context(ctx)?),
                "URL Rewrite" => cfg.rewrites.url.push(crate::rewrite::UrlRewrite::parse(line).with_context(ctx)?),
                "Header Rewrite" => cfg.rewrites.header.push(crate::rewrite::HeaderRewrite::parse(line).with_context(ctx)?),
                "Body Rewrite" => cfg.rewrites.body.push(crate::rewrite::BodyRewrite::parse(line).with_context(ctx)?),
                _ => bail!("line {}: entry outside a section", i + 1),
            }
        }
        at.set(0);
        crate::sysnet::RoutePlan::new(cfg.general.fake_ip_range.as_deref().unwrap_or("198.18.0.0/15"),
            &cfg.general.tun_included_routes, &cfg.general.tun_excluded_routes)?;
        if cfg.general.allow_lan {
            for listen in [&mut cfg.general.http_listen, &mut cfg.general.socks5_listen].into_iter().flatten() {
                *listen = lan_listen(listen);
            }
        }
        cfg.source = text.to_string();
        Ok(cfg)
    }
}

#[cfg(test)]
mod tests {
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
        assert_eq!(default, "DIRECT"); assert_eq!(entries[0].0, "SSID:Office-*"); assert_eq!(entries[1].0, "TYPE:WIFI");
        assert_eq!(parse_group(&group.to_line()).unwrap().kind, group.kind);
        assert!(parse_group("N = ssid, default=DIRECT").is_err(), "only subnet");
        assert!(parse_group("N = subnet, Office=DIRECT, default=DIRECT").is_err(), "a condition names its type");
        for line in ["N = subnet, TYPE:WIFI=DIRECT", "N = subnet, default=DIRECT, TYPE:INVALID=DIRECT", "N = subnet, default=DIRECT, ROUTER:wrong=DIRECT", "N = subnet, default=DIRECT, IP-CIDR:no=DIRECT", "S = smart, HK, policy-priority=\"HK:0\"", "S = smart, HK, policy-priority=\"HK:NaN\""] { assert!(parse_group(line).is_err(), "{line}"); }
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
        for options in ["node-exclude-regions=HKG, node-exclude-region-filter=HK", "node-exclude-regions=HK", "node-exclude-region-filter=HK", "node-exclude-regions=HK, node-exclude-region-filter=["] {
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
        ] { assert!(parse_proxy(&format!("Test = {node}")).is_err(), "{node}"); }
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
                    server: "ss.example".into(), port: 8388,
                    method: "chacha20-ietf-poly1305".into(), password: "secret:with=punctuation".into(), plugin: None,
                },
            ),
            (
                "hy2, ::1, 8443, password=secret, sni=tls.example, skip-cert-verify=1, obfs=salamander, obfs-password=mask, ports=443;5000-5002, hop-interval=15s".to_string(),
                ProxyDef::Hysteria2 {
                    server: "::1".into(), port: 8443, password: "secret".into(),
                    sni: Some("tls.example".into()), skip_cert_verify: true, obfs: Some("mask".into()),
                    ports: Some("443,5000-5002".into()), hop_interval: Some(15), up_mbps: None, down_mbps: None,
                },
            ),
            (
                "hysteria2, h.example, 443, password=secret, obfs=none".to_string(),
                ProxyDef::Hysteria2 {
                    server: "h.example".into(), port: 443, password: "secret".into(),
                    sni: None, skip_cert_verify: false, obfs: None, ports: None, hop_interval: None, up_mbps: None, down_mbps: None,
                },
            ),
        ];
        let mut transports = vec![
            (String::new(), None),
            (
                ", ws=1, ws-path=/socket, ws-headers=host:cdn.example|User-Agent:sluice|X-Test:a:b".into(),
                Some(Layer::Ws(WsOpts {
                    path: "/socket".into(), host: Some("cdn.example".into()),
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
                            server: "proxy.example".into(), port: 443, password: "secret".into(),
                            sni: Some("tls.example".into()), skip_cert_verify: true, layer: layer.clone(),
                        },
                    ),
                    (
                        format!("vmess, proxy.example, 443, username=test-uuid, encrypt-method=aes-128-gcm, {opts}"),
                        ProxyDef::Vmess {
                            server: "proxy.example".into(), port: 443, uuid: "test-uuid".into(), method: "aes-128-gcm".into(),
                            tls, sni: Some("tls.example".into()), skip_cert_verify: true, layer: layer.clone(), alter_id: 0,
                        },
                    ),
                    (
                        format!("vless, proxy.example, 443, uuid=test-uuid, {opts}"),
                        ProxyDef::Vless {
                            server: "proxy.example".into(), port: 443, uuid: "test-uuid".into(),
                            tls, sni: Some("tls.example".into()), skip_cert_verify: true, layer: layer.clone(), reality: None, flow: None,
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
            ("V = VMESS, h, 1, UUID=u", ProxyDef::Vmess {
                server: "h".into(), port: 1, uuid: "u".into(), method: "auto".into(),
                tls: false, sni: None, skip_cert_verify: false, layer: None, alter_id: 0,
            }),
            ("V = VLESS, h, 1, USERNAME=\"u\"", ProxyDef::Vless {
                server: "h".into(), port: 1, uuid: "u".into(), tls: false, sni: None,
                skip_cert_verify: false, layer: None, reality: None, flow: None,
            }),
            ("T = trojan, h, 1, password=p, ws=true", ProxyDef::Trojan {
                server: "h".into(), port: 1, password: "p".into(), sni: None, skip_cert_verify: false,
                layer: Some(Layer::Ws(WsOpts { path: "/".into(), host: None, headers: vec![] })),
            }),
            ("T = trojan, h, 1, password=p, xhttp=true", ProxyDef::Trojan {
                server: "h".into(), port: 1, password: "p".into(), sni: None, skip_cert_verify: false,
                layer: Some(Layer::Xhttp(XhttpOpts::default())),
            }),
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
                    server: "r.example".into(), port: 443, uuid: "u".into(), tls: false,
                    sni: Some("www.example.com".into()), skip_cert_verify: false, layer: None,
                    reality: Some(RealityDef {
                        public_key: "9I6Pn-IkB7bhN8WjQWdKJhwFS7VS9qGcApt5SmR43G4".into(), short_id: short_id.into(),
                    }),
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
                    ProxyDef::Vmess { tls, skip_cert_verify, layer: None, .. }
                    | ProxyDef::Vless { tls, skip_cert_verify, layer: None, .. } => {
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
            if let Some(agent) = agent { line.push_str(&format!(", user-agent=\"{agent}\"")); }
            let original = parse_group(&line).unwrap();
            assert_eq!(original.user_agent.as_deref(), agent);
            let back = parse_group(&original.to_line()).unwrap();
            assert_eq!(format!("{original:?}"), format!("{back:?}"));
        }
        assert!(parse_group("Sub = select, policy-path=nodes.txt, user-agent=bad\rvalue").is_err());
    }

    #[test]
    fn general_settings_comments_and_hosts() {
        let cfg = Config::parse(r#"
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
"#).unwrap();
        let expected = General {
            scripting: None,
            allow_lan: false, lan_allowed_ips: Vec::new(), lan_auth: None, gateway_mode: false,
            ipv6: None, dns_ipv6: None, dns_bootstrap: Vec::new(), dns_bootstrap_system_fallback: false,
            sniff_tls: Vec::new(), sniff_http: Vec::new(), sniff_quic: Vec::new(),
            http_listen: Some("127.0.0.1:8080".into()), socks5_listen: Some("[::1]:1080".into()),
            api_listen: Some("127.0.0.2:9090".into()), geoip_db: Some("geoip.mmdb".into()),
            geosite_db: None, asn_db: Some("asn.mmdb".into()), loglevel: Some("debug".into()), enhanced_mode: true, enhanced_backend: None,
            tun_mtu: Some(1500), fake_ip_range: Some("198.18.0.0/15".into()),
            dns_server: vec!["1.1.1.1".into(), "8.8.8.8".into()],
            encrypted_dns_server: vec!["https://dns.example/query".into(), "tls://dns.example".into()],
            encrypted_dns_follow_outbound_mode: true, hijack_dns: vec!["*:53".into(), "8.8.8.8:53".into()], always_real_ip: Vec::new(),
            tun_included_routes: Vec::new(), tun_excluded_routes: Vec::new(),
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
        let cfg = Config::parse(include_str!("../examples/sluice.conf")).unwrap();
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
        let line = "X = vless, v.example, 443, uuid=u, tls=true, xhttp=true, xhttp-path=/xh, xhttp-host=cdn.example, xhttp-mode=stream-up, xhttp-padding-bytes=10-20";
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
}
