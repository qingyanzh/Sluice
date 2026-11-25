use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::net::IpAddr;
use std::pin::Pin;
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Context, Result};
use log::{debug, info, warn};
use rand::Rng;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::config::{Config, GroupDef, GroupKind, ProxyDef};
use crate::rule::{ConnInfo, Matcher, Rule};
use crate::ss::SsServer;
use crate::transport::Transport;
use crate::trojan::TrojanServer;
use crate::hysteria::HysteriaServer;
use crate::hysteria2::Hy2Server;
use crate::vless::VlessServer;
use crate::vmess::VmessServer;
use crate::util::{connect_tcp, BoxStream, Host, Target};

tokio::task_local! {
    static PREVIEW_ROUTE: bool;
    /// Set while a node is asked to leave over IPv6 (`exit-family=ipv6`, exit checks): the
    /// node's IPv6 is allowed then even when this profile keeps the Mac itself off IPv6.
    pub(crate) static REMOTE_V6: bool;
}

/// Previewing routes and choosing probe targets must not consume connection choices.
pub(crate) async fn preview_route<T>(future: impl Future<Output = T>) -> T {
    PREVIEW_ROUTE.scope(true, future).await
}

// Built once at startup and kept in a map; boxing the big variants would buy nothing.
#[allow(clippy::large_enum_variant)]
pub enum Outbound {
    Masque(crate::masque::Masque),
    TrustTunnel(crate::trust_tunnel::TrustTunnel),
    Snell(crate::snell::Snell),
    Ssh(crate::ssh::SshConfig),
    Tuic(crate::tuic::Tuic),
    Juicity(crate::juicity::Juicity),
    Mieru(crate::mieru::Mieru),
    WireGuard(crate::wireguard::WireGuard),
    Upstream(crate::upstream::Upstream),
    Direct,
    Reject,
    Shadowsocks(SsServer),
    Ssr(crate::ssr::SsrServer),
    BoundDirect(crate::direct::BoundDirect),
    Trojan(TrojanServer),
    AnyTls(crate::anytls::AnyTlsServer),
    Vless(VlessServer),
    Vmess(VmessServer),
    Hysteria2(Hy2Server),
    Hysteria(HysteriaServer),
    /// A node whose connections ride one sing-mux session.
    Mux(Box<crate::singmux::Mux>),
    Relay,
}

/// The copies of one rule set (one per rule) and the rules using it: number in matching
/// order, rule text, policy.
pub type RuleSetUse = (Vec<Arc<crate::ruleset::RuleSet>>, Vec<(usize, String, String)>);

pub struct Router {
    #[cfg(test)]
    pub(crate) test_streams: std::sync::Mutex<Option<std::collections::VecDeque<(String,BoxStream)>>>,
    pub scripts: Arc<crate::script::ScriptHost>,
    pub(crate) script_ports: Vec<u16>,
    maintenance: Arc<Maintenance>,
    rules: Vec<Rule>,
    sniff_tls: Vec<crate::rule::PortRange>,
    /// Who besides this Mac may use the HTTP and SOCKS5 listeners.
    lan: crate::inbound::LanPolicy,
    sniff_http: Vec<crate::rule::PortRange>,
    sniff_quic: Vec<crate::rule::PortRange>,
    dns: Arc<crate::dns::Resolver>,
    outbounds: HashMap<String, Outbound>,
    udp_disabled: HashSet<String>,
    /// Nodes with `interface=` (their own connections' binding) or `block-quic=true`.
    node_egress: HashMap<String, (Option<crate::direct::BoundDirect>, bool)>,
    groups: Vec<GroupDef>,
    proxy_targets: HashMap<String, Target>,
    proxy_defs: Vec<(String, ProxyDef)>,
    ipv6: bool,
    selected: RwLock<HashMap<String, String>>,
    balance: std::sync::Mutex<crate::balance::State>,
    /// Last health-check result and full error chain per option name.
    latency: RwLock<HashMap<String, HealthCheck>>,
    quality: crate::policy::SharedHistory,
    network: RwLock<crate::policy::NetworkEnvironment>,
    network_initialized: std::sync::atomic::AtomicBool,
    network_refresh: tokio::sync::Mutex<()>,
    geoip: Option<maxminddb::Reader<Vec<u8>>>,
    asn: Option<maxminddb::Reader<Vec<u8>>>,
    mode: RwLock<Mode>,
    global_policy: RwLock<Option<String>>,
    mitm: Option<Arc<crate::mitm::Mitm>>,
    http_capture: bool,
    rewrites: Arc<crate::rewrite::Rewrites>,
    guard: crate::guard::Guard,
}

/// Maintenance has a lifetime independent of the router's data-plane owners.
#[derive(Default)]
struct Maintenance {
    stopped: tokio_util::sync::CancellationToken,
    polling: RwLock<()>,
}

impl Maintenance {
    fn retire(&self) {
        // Wait only for a synchronous poll, never for network I/O. Once this returns,
        // an old audit/sweep cannot close or publish anything after the router swap.
        let _exclusive = self.polling.write().unwrap();
        self.stopped.cancel();
    }

    async fn run<T>(&self, work: impl Future<Output = T>) -> Option<T> {
        let stopped = self.stopped.cancelled();
        tokio::pin!(work, stopped);
        std::future::poll_fn(|cx| {
            let _active = self.polling.read().unwrap();
            if stopped.as_mut().poll(cx).is_ready() { return std::task::Poll::Ready(None); }
            // Check cancellation on every resumption, including after awaited probes,
            // network captures and sleeps. The lock covers synchronous guard effects
            // in this poll, and is released whenever the work yields.
            work.as_mut().poll(cx).map(Some)
        }).await
    }

    fn spawn(self: &Arc<Self>, work: impl Future<Output = ()> + Send + 'static) {
        let maintenance = self.clone();
        tokio::spawn(async move { maintenance.run(work).await; });
    }
}

/// Outbound mode: `Rule` follows the rules, `Direct` sends everything direct,
/// `Global` sends everything to the FINAL rule's policy.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mode {
    Rule,
    Direct,
    Global,
}

impl Mode {
    pub fn name(self) -> &'static str {
        match self {
            Mode::Rule => "rule",
            Mode::Direct => "direct",
            Mode::Global => "global",
        }
    }

    pub fn parse(s: &str) -> Option<Mode> {
        match s {
            "rule" => Some(Mode::Rule),
            "direct" => Some(Mode::Direct),
            "global" => Some(Mode::Global),
            _ => None,
        }
    }
}

pub const PROBE_TIMEOUT: Duration = Duration::from_secs(10);
/// Upper bound for opening one outbound stream, handshakes included. The TCP connect has
/// its own 10 s limit, but a server (or a middlebox answering for a blocked one) that
/// accepts the connection and then stays silent would otherwise hold the request, its
/// task and its sockets open for as long as the client is willing to wait. Generous
/// enough for a long proxy chain.
pub const OPEN_TIMEOUT: Duration = Duration::from_secs(30);
/// How long after a reading that shows another network the network is read again to confirm
/// it (`update_network_environment`).
const NETWORK_CONFIRM: Duration = Duration::from_millis(1500);

fn short_health_error(error: &str) -> String {
    error.chars().map(|c| if c.is_control() { ' ' } else { c }).take(160).collect()
}

#[derive(Clone, Debug)]
pub struct HealthCheck {
    pub latency_ms: Option<u64>,
    pub error: Option<String>,
}

impl HealthCheck {
    fn from_result(result: Result<u64>) -> Self {
        match result {
            Ok(ms) => Self { latency_ms: Some(ms), error: None },
            Err(e) => Self { latency_ms: None, error: Some(format!("{e:#}")) },
        }
    }
}

pub struct OptionStatus {
    pub name: String,
    /// Not yet tested: `None`; tested: `Some(latency or failure)`.
    pub latency: Option<Option<u64>>,
    pub error: Option<String>,
}

/// Result of [`Router::test_node`].
pub struct NodeTest {
    /// The concrete outbound the test went through.
    pub outbound: String,
    pub connect_ms: u64,
    pub latency_ms: u64,
    pub status: u16,
}

pub struct GroupStatus {
    pub name: String,
    pub kind: &'static str,
    pub selected: String,
    pub options: Vec<OptionStatus>,
    pub url: String,
    pub interval: u64,
    pub tolerance: Option<u64>,
    pub parameters: Vec<String>,
    /// `GroupDef::note`.
    pub note: Option<&'static str>,
}

fn kind_name(k: &GroupKind) -> &'static str {
    match k {
        GroupKind::Select => "select",
        GroupKind::UrlTest { .. } => "url-test",
        GroupKind::Fallback => "fallback",
        GroupKind::LoadBalance => "load-balance",
        GroupKind::Relay => "relay",
        GroupKind::Smart { .. } => "smart",
        GroupKind::Subnet { .. } => "subnet",
    }
}

/// Splits an `http://host[:port]/path` test URL.
fn parse_test_url(url: &str) -> Result<(Target, String)> {
    let (rest, port) = if let Some(rest) = url.strip_prefix("http://") { (rest, 80) }
        else if let Some(rest) = url.strip_prefix("https://") { (rest, 443) }
        else { bail!("test url must be http:// or https:// ({url})"); };
    let (authority, path) = rest.find('/').map_or((rest, "/"), |i| (&rest[..i], &rest[i..]));
    Ok((Target::parse_authority(authority, port)?, path.to_string()))
}

/// Result of matching a target: which rule hit, its policy, and the concrete outbound.
pub struct Decision {
    pub rule: String,
    pub policy: String,
    pub outbound: String,
    /// The client's process, when the local socket owner can be identified.
    pub process: Option<String>,
    pub(crate) traffic: Arc<crate::conns::Traffic>,
    /// Id of this decision in the recent-connections log; 0 until it is logged.
    pub(crate) record: u64,
    pub(crate) client: crate::conns::Client,
    pub(crate) timing: crate::conns::Timing,
    pub(crate) notes: Vec<crate::conns::Note>,
    path: Vec<String>,
    /// The `[Egress Guard]` entry that decided this connection.
    pub(crate) guard: Option<usize>,
}

/// The outbound for one proxy definition. Fails when its settings cannot be used
/// (a malformed UUID or key, an unknown cipher, ...).
pub(crate) fn build_outbound(name: &str, def: &ProxyDef) -> Result<Outbound> {
    if let Host::Domain(host) = def.endpoint().host {
        if host.is_empty() || host.chars().any(|c| c.is_whitespace() || c.is_control() || matches!(c, ',' | '"' | '=' | '[' | ']')) {
            bail!("invalid proxy server address");
        }
    }
    let outbound = build_base(name, def)?;
    let Some(mux) = def.mux_options() else { return Ok(outbound) };
    let base = match outbound {
        Outbound::Shadowsocks(s) => crate::singmux::Base::Shadowsocks(s),
        Outbound::Vmess(s) => crate::singmux::Base::Vmess(s),
        Outbound::Vless(s) => crate::singmux::Base::Vless(s),
        Outbound::Trojan(s) => crate::singmux::Base::Trojan(s),
        _ => bail!("{name}: smux is only supported on ss, vmess, vless and trojan nodes"),
    };
    Ok(Outbound::Mux(Box::new(crate::singmux::Mux::new(base, mux.clone()))))
}

fn build_base(name: &str, def: &ProxyDef) -> Result<Outbound> {
    let tls_options = def.tls_options();
    let configure_tls = |transport: Transport| transport.with_tls_options(&tls_options);
    Ok(match def.underlying().clone() {
        ProxyDef::UdpDisabled(_) | ProxyDef::TlsConfigured { .. } | ProxyDef::Muxed { .. } | ProxyDef::Egress { .. } => unreachable!(),
        ProxyDef::WireGuard(config) => Outbound::WireGuard(crate::wireguard::WireGuard::new(config)),
        ProxyDef::Tuic(config) => Outbound::Tuic(config),
        ProxyDef::Juicity(config) => Outbound::Juicity(config),
        ProxyDef::Mieru(config) => Outbound::Mieru(config),
        ProxyDef::Masque(config) => Outbound::Masque(crate::masque::Masque::new(config)?),
        ProxyDef::TrustTunnel(config) => Outbound::TrustTunnel(crate::trust_tunnel::TrustTunnel::new(config)?),
        ProxyDef::Snell(config) => Outbound::Snell(crate::snell::Snell::new(config)?),
        ProxyDef::Ssh(config) => Outbound::Ssh(config),
        ProxyDef::Socks5 { server, port, username, password, tls, sni, skip_cert_verify } => {
            Outbound::Upstream(crate::upstream::Upstream::new(configure_tls(Transport::new(server, port, tls, sni, skip_cert_verify, None)?)?, crate::upstream::Protocol::Socks5, username, password)?)
        }
        ProxyDef::H2Connect { server, port, username, password, tls, sni, skip_cert_verify } => {
            Outbound::Upstream(crate::upstream::Upstream::new(configure_tls(Transport::http2(server, port, tls, sni, skip_cert_verify)?)?, crate::upstream::Protocol::H2Connect, username, password)?)
        }
        ProxyDef::HttpConnect { server, port, username, password, tls, sni, skip_cert_verify } => {
            Outbound::Upstream(crate::upstream::Upstream::new(configure_tls(Transport::new(server, port, tls, sni, skip_cert_verify, None)?)?, crate::upstream::Protocol::HttpConnect, username, password)?)
        }

        ProxyDef::Shadowsocks { server, port, method, password, plugin } => {
            Outbound::Shadowsocks(SsServer::new(server, port, &method, &password, plugin)?)
        }
        ProxyDef::Direct(config) if config.interface.is_empty() => Outbound::Direct,
        ProxyDef::Direct(config) => Outbound::BoundDirect(crate::direct::BoundDirect::new(config)),
        ProxyDef::Ssr(config) => {
            Outbound::Ssr(crate::ssr::SsrServer::new(config)?)
        }
        ProxyDef::AnyTls { server, port, password, sni, skip_cert_verify, tfo, alpn, udp, client_fingerprint, padding_scheme } => {
            let transport = Transport::anytls(server, port, sni, skip_cert_verify, &alpn, tfo, client_fingerprint.as_deref())?;
            Outbound::AnyTls(crate::anytls::AnyTlsServer::new(transport, &password, udp).with_padding_scheme(padding_scheme.as_deref())?)
        }
        ProxyDef::Trojan { server, port, password, sni, skip_cert_verify, layer } => {
            Outbound::Trojan(TrojanServer::new(configure_tls(Transport::new(server, port, true, sni, skip_cert_verify, layer)?)?, &password))
        }
        ProxyDef::Vless { server, port, uuid, tls, sni, skip_cert_verify, layer, reality, flow } => {
            let reality = match reality {
                Some(r) => Some(crate::reality::RealityOpts::parse(
                    &r.public_key,
                    &r.short_id,
                    sni.as_deref().ok_or_else(|| anyhow!("REALITY node {name:?} needs sni"))?,
                )?),
                None => None,
            };
            Outbound::Vless(VlessServer::new(
                configure_tls(Transport::with_reality(server, port, tls, sni, skip_cert_verify, layer, reality)?)?,
                &uuid,
                flow.as_deref(),
            )?)
        }
        ProxyDef::Hysteria2 { server, port, password, sni, skip_cert_verify, obfs, ports, hop_interval, up_mbps, down_mbps } => {
            Outbound::Hysteria2(Hy2Server::new(server, port, password, sni, skip_cert_verify, obfs, ports, hop_interval)?
                .with_bandwidth(crate::hysteria::rate_bps(up_mbps.unwrap_or(0))?, crate::hysteria::rate_bps(down_mbps.unwrap_or(0))?))
        }
        ProxyDef::Hysteria { server, port, auth, sni, skip_cert_verify, obfs, alpn, up_mbps, down_mbps, ports, hop_interval } => {
            Outbound::Hysteria(HysteriaServer::new(crate::hysteria::Settings { server, port, auth, sni, skip_cert_verify, obfs, alpn, up_mbps, down_mbps, ports, hop_interval })?)
        }
        ProxyDef::Vmess { server, port, uuid, method, tls, sni, skip_cert_verify, layer, alter_id } => {
            let transport = configure_tls(Transport::new(server, port, tls, sni, skip_cert_verify, layer)?)?;
            Outbound::Vmess(VmessServer::new(transport, &uuid, &method, alter_id)?)
        }
    })
}

impl Router {
    pub fn new(cfg: &Config) -> Result<Self> {
        let mut outbounds = HashMap::from([("DIRECT".to_string(), Outbound::Direct), ("REJECT".to_string(), Outbound::Reject)]);
        for (name, def) in &cfg.proxies {
            let ob = build_outbound(name, def)?;
            if outbounds.insert(name.clone(), ob).is_some() {
                bail!("duplicate proxy name {name:?}");
            }
        }

        let mut selected = HashMap::new();
        for g in &cfg.groups {
            if outbounds.contains_key(&g.name) || selected.contains_key(&g.name) {
                bail!("group name {:?} is already used", g.name);
            }
            if !matches!(g.kind, GroupKind::Select | GroupKind::Subnet { .. }) {
                parse_test_url(&g.url).with_context(|| format!("group {:?}", g.name))?;
            }
            let Some(first) = g.options.first() else { bail!("group {:?} has no options", g.name) };
            selected.insert(g.name.clone(), first.clone());
        }
        let exists = |p: &str| outbounds.contains_key(p) || selected.contains_key(p);
        for rule in &cfg.dns_rules {
            if let Some(policy) = rule.outbound.as_deref().filter(|policy| !exists(policy)) {
                bail!("[DNS Rule] refers to unknown policy {policy:?}");
            }
        }
        for g in &cfg.groups {
            if let Some(bad) = g.options.iter().find(|o| !exists(o)) {
                bail!("group {:?} refers to unknown policy {bad:?}", g.name);
            }
        }
        for g in &cfg.groups {
            if matches!(g.kind, GroupKind::Smart { .. }) {
                if let Some(bad) = g.options.iter().find(|name| !outbounds.contains_key(*name) || matches!(name.as_str(), "DIRECT" | "REJECT")) {
                    bail!("smart group {:?} requires proxy nodes; {bad:?} is a built-in policy or nested group", g.name);
                }
            }
        }
        for rule in &cfg.rules {
            if !exists(&rule.policy) {
                bail!("rule `{rule}` refers to unknown policy {:?}", rule.policy);
            }
        }
        if !matches!(cfg.rules.last().map(|r| &r.matcher), Some(Matcher::Final)) {
            bail!("the last rule must be FINAL");
        }

        let geoip = match &cfg.general.geoip_db {
            Some(path) if path == "builtin:cn" => Some(maxminddb::Reader::from_source(include_bytes!("../resources/geoip-cn.mmdb").to_vec())?),
            Some(path) => Some(maxminddb::Reader::open_readfile(path).with_context(|| format!("open geoip-db {path}"))?),
            None => None,
        };
        if geoip.is_none() && cfg.rules.iter().any(|r| matches!(r.matcher, Matcher::GeoIp { .. })) {
            log::warn!("GEOIP rules present but no geoip-db configured; they will never match");
        }

        let asn = match &cfg.general.asn_db {
            Some(path) => Some(maxminddb::Reader::open_readfile(path).with_context(|| format!("open asn-db {path}"))?),
            None => None,
        };
        if asn.is_none() && cfg.rules.iter().any(|r| matches!(r.matcher, Matcher::IpAsn { .. })) {
            log::warn!("IP-ASN rules present but no asn-db configured; they will never match");
        }

        for group in cfg.groups.iter().filter(|g| g.kind == GroupKind::Relay) {
            outbounds.insert(group.name.clone(), Outbound::Relay);
        }
        let router = Router {
            #[cfg(test)]
            test_streams: std::sync::Mutex::new(None),
            scripts: crate::script::ScriptHost::new(cfg),
            script_ports: [&cfg.general.http_listen, &cfg.general.socks5_listen, &cfg.general.api_listen].into_iter().flatten().filter_map(|a| a.rsplit_once(':').and_then(|(_,p)| p.parse().ok())).collect(),
            maintenance: Arc::new(Maintenance::default()),
            dns: Arc::new(crate::dns::Resolver::new(cfg)?),
            lan: crate::inbound::LanPolicy::new(&cfg.general)?,
            sniff_tls: cfg.general.sniff_tls.clone(),
            sniff_http: cfg.general.sniff_http.clone(),
            sniff_quic: cfg.general.sniff_quic.clone(),
            rules: crate::geosite::configure_rules(&cfg.rules, cfg.general.geosite_db.as_deref()),
            outbounds,
            udp_disabled: cfg.proxies.iter().filter(|(_, def)| !def.udp_enabled()).map(|(name, _)| name.clone()).collect(),
            node_egress: cfg.proxies.iter().filter_map(|(name, def)| def.egress().map(|e| (name.clone(), (
                (!e.interface.interface.is_empty()).then(|| crate::direct::BoundDirect::new(e.interface.clone())), e.block_quic)))).collect(),
            groups: cfg.groups.clone(),
            ipv6: cfg.general.ipv6.unwrap_or(true),
            proxy_targets: cfg.proxies.iter().map(|(name, def)| (name.clone(), def.endpoint())).collect(),
            proxy_defs: cfg.proxies.clone(),
            selected: RwLock::new(selected),
            balance: std::sync::Mutex::new(Default::default()),
            latency: RwLock::new(HashMap::new()),
            quality: Arc::new(std::sync::Mutex::new(crate::policy::QualityHistory::default())),
            network: RwLock::new(Default::default()),
            network_initialized: std::sync::atomic::AtomicBool::new(false),
            network_refresh: tokio::sync::Mutex::new(()),
            mode: RwLock::new(Mode::Rule),
            global_policy: RwLock::new(None),
            geoip,
            asn,
            mitm: crate::mitm::Mitm::new(&cfg.mitm)?.map(Arc::new),
            http_capture: cfg.mitm.http_capture,
            rewrites: Arc::new(cfg.rewrites.clone()),
            guard: {
                let mut guard = crate::guard::Guard::new(cfg.guard.clone());
                guard.fake_range = cfg.general.fake_ip_range.as_deref().and_then(|r| r.parse().ok());
                guard
            },
        };
        crate::script::validate_references(cfg)?;
        router.dns.set_scripts(&router.scripts);
        router.validate_guards()?;
        router.validate_subnet_paths()?;
        router.validate_group_cycles()?;
        // Catches group cycles at load time rather than on first request.
        for g in &router.groups {
            router.resolve(&g.name)?;
            if g.kind == GroupKind::Relay { router.relay_nodes(&g.name, &mut Vec::new())?; }
        }
        Ok(router)
    }

    fn relay_nodes(&self, name: &str, visiting: &mut Vec<String>) -> Result<Vec<String>> {
        if visiting.len() >= 16 || visiting.iter().any(|n| n == name) { bail!("relay policy loop involving {name:?}"); }
        visiting.push(name.to_string());
        let result = if let Some(group) = self.group(name).filter(|g| g.kind == GroupKind::Relay) {
            if group.options.len() < 2 || group.policy_path.is_some() || !group.sources.is_empty() {
                bail!("relay group {name:?} needs at least two explicitly ordered hops");
            }
            let mut nodes = Vec::new();
            for option in &group.options { nodes.extend(self.relay_nodes(option, visiting)?); }
            if nodes.len() > 16 { bail!("relay group {name:?} exceeds 16 hops"); }
            nodes
        } else if self.proxy_targets.contains_key(name) { vec![name.to_string()] }
        else if self.group(name).is_some() {
            let selected = self.resolve(name)?;
            self.relay_nodes(&selected, visiting)?
        } else { bail!("relay hop {name:?} must resolve to a proxy node"); };
        visiting.pop();
        Ok(result)
    }

    async fn open_relay(&self, name: &str, target: &Target) -> Result<BoxStream> {
        let nodes = self.relay_nodes(name, &mut Vec::new())?;
        self.nodes_tcp(&nodes, target).await
    }

    fn nodes_tcp<'a>(&'a self, nodes: &'a [String], target: &'a Target) -> Pin<Box<dyn Future<Output = Result<BoxStream>> + Send + 'a>> {
        Box::pin(async move {
            let (last, prefix) = nodes.split_last().ok_or_else(|| anyhow!("empty relay"))?;
            if prefix.is_empty() {
                return self.open(last, target).await?.ok_or_else(|| anyhow!("relay entry rejected connection"));
            }
            let endpoint = &self.proxy_targets[last];
            let outbound = &self.outbounds[last];
            let result = match outbound {
                Outbound::Hysteria2(node) => {
                    let path = if node.hopping() { self.hopping_udp_prefix(prefix)? } else { self.nodes_udp(prefix, endpoint).await? };
                    let isolated = node.isolated();
                    let wire = crate::quic_pipe::through_route(path, prefix, isolated.connect(target)).await?;
                    Ok(crate::util::keep_stream(wire, isolated))
                },
                Outbound::Hysteria(node) => {
                    let path = if node.hopping() { self.hopping_udp_prefix(prefix)? } else { self.nodes_udp(prefix, endpoint).await? };
                    let isolated = node.isolated();
                    let wire = crate::quic_pipe::through_route(path, prefix, isolated.connect(target)).await?;
                    Ok(crate::util::keep_stream(wire, isolated))
                },
                Outbound::Tuic(node) => {
                    let path = self.nodes_udp(prefix, endpoint).await?;
                    crate::quic_pipe::through_route(path, prefix, node.connect(target)).await
                },
                Outbound::Juicity(node) => {
                    let path = self.nodes_udp(prefix, endpoint).await?;
                    crate::quic_pipe::through_route(path, prefix, node.connect(target)).await
                },
                Outbound::WireGuard(node) => {
                    let path = self.nodes_udp(prefix, endpoint).await?;
                    crate::quic_pipe::through_route(path, prefix, node.connect(target)).await
                },
                Outbound::Masque(node) if node.requires_udp() => {
                    let path = self.nodes_udp(prefix, endpoint).await?;
                    crate::quic_pipe::through_route(path, prefix, node.connect(target)).await
                },
                Outbound::TrustTunnel(node) if node.requires_udp() => {
                    let path = self.nodes_udp(prefix, endpoint).await?;
                    crate::quic_pipe::through_route(path, prefix, node.connect(target)).await
                },
                _ => {
                    let wire = self.nodes_tcp(prefix, endpoint).await?;
                    crate::quic_pipe::with_route(prefix, crate::transport::through(wire, async {
                        match outbound {
                            Outbound::Upstream(node) => node.connect(target).await,
                            Outbound::Masque(node) => node.connect(target).await,
                            Outbound::TrustTunnel(node) => node.connect(target).await,
                            Outbound::Snell(node) => node.connect(target).await,
                            Outbound::Ssh(node) => node.connect(target).await,
                            Outbound::Shadowsocks(node) => node.connect(target).await,
                            Outbound::Ssr(node) => node.connect(target).await,
                            Outbound::Trojan(node) => node.connect(target).await,
                            Outbound::Vless(node) => node.connect(target).await,
                            Outbound::Vmess(node) => node.connect(target).await,
                            Outbound::AnyTls(node) => node.isolated().connect(target).await,
                            Outbound::Mux(node) => node.connect_unshared(target).await,
                            Outbound::Mieru(node) => node.connect(target).await,
                            _ => bail!("unsupported relay hop {last:?}"),
                        }
                    })).await
                }
            };
            result.with_context(|| format!("relay hop {last:?}"))
        })
    }

    async fn open_relay_udp(&self, name: &str, first: &Target) -> Result<crate::udp::UdpPipe> {
        let nodes = self.relay_nodes(name, &mut Vec::new())?;
        self.nodes_udp(&nodes, first).await
    }

    /// Keep each hopping destination in its own nested association, including
    /// prefixes whose UDP transport pins the initial target or remote flow.
    fn hopping_udp_prefix(&self, nodes: &[String]) -> Result<crate::udp::UdpPipe> {
        let cfg = Config {
            proxies: self.proxy_defs.iter().filter(|(name, _)| nodes.contains(name)).cloned().collect(),
            rules: vec![Rule::parse("FINAL,DIRECT")?],
            general: crate::config::General { ipv6: Some(self.ipv6), ..Default::default() },
            ..Default::default()
        };
        let router = Arc::new(Router::new(&cfg)?);
        let nodes = nodes.to_vec();
        let (app, mut side) = crate::udp::pipe_pair();
        tokio::spawn(async move {
            let mut paths = HashMap::<String, (tokio::sync::mpsc::Sender<crate::udp::Packet>, Instant)>::new();
            while let Some(packet) = side.rx.recv().await {
                let key = packet.addr.to_string();
                paths.retain(|_, (tx, used)| !tx.is_closed() && used.elapsed() < Duration::from_secs(120));
                if !paths.contains_key(&key) {
                    let pipe = match router.nodes_udp(&nodes, &packet.addr).await {
                        Ok(pipe) => pipe,
                        Err(error) => { warn!("port-hopping relay path to {}: {error:#}", packet.addr); continue; }
                    };
                    if paths.len() >= 16 {
                        if let Some(oldest) = paths.iter().min_by_key(|(_, (_, used))| *used).map(|(key, _)| key.clone()) { paths.remove(&oldest); }
                    }
                    paths.insert(key.clone(), (pipe.tx, Instant::now()));
                    let mut rx = pipe.rx;
                    let back = side.tx.clone();
                    tokio::spawn(async move {
                        loop {
                            tokio::select! {
                                _ = back.closed() => break,
                                packet = rx.recv() => match packet {
                                    Some(packet) => if back.send(packet).await.is_err() { break; },
                                    None => break,
                                }
                            }
                        }
                    });
                }
                if let Some((tx, used)) = paths.get_mut(&key) { *used = Instant::now(); let _ = tx.send(packet).await; }
            }
        });
        Ok(app)
    }

    fn nodes_udp<'a>(&'a self, nodes: &'a [String], first: &'a Target) -> Pin<Box<dyn Future<Output = Result<crate::udp::UdpPipe>> + Send + 'a>> {
        Box::pin(async move {
            if nodes.iter().any(|name| self.udp_disabled.contains(name)) { bail!("relay contains a node with UDP disabled"); }
            let (last, prefix) = nodes.split_last().ok_or_else(|| anyhow!("empty relay"))?;
            if prefix.is_empty() { return self.open_udp(last, first).await; }
            let endpoint = &self.proxy_targets[last];
            let result = match &self.outbounds[last] {
                Outbound::Upstream(node) => {
                    let wire = self.nodes_tcp(prefix, endpoint).await?;
                    crate::transport::through(wire, node.open_udp(endpoint, |relay| async move { self.nodes_udp(prefix, &relay).await })).await
                },
                Outbound::Shadowsocks(node) => {
                    let path = self.nodes_udp(prefix, endpoint).await?;
                    crate::quic_pipe::through_route(path, prefix, node.open_udp()).await
                },
                Outbound::Ssr(node) => {
                    let path = self.nodes_udp(prefix, endpoint).await?;
                    crate::quic_pipe::through_route(path, prefix, node.open_udp()).await
                },
                Outbound::Tuic(node) => {
                    let path = self.nodes_udp(prefix, endpoint).await?;
                    crate::quic_pipe::through_route(path, prefix, node.open_udp()).await
                },
                Outbound::Juicity(node) => {
                    let path = self.nodes_udp(prefix, endpoint).await?;
                    crate::quic_pipe::through_route(path, prefix, node.open_udp(first)).await
                },
                Outbound::WireGuard(node) => {
                    let path = self.nodes_udp(prefix, endpoint).await?;
                    crate::quic_pipe::through_route(path, prefix, node.open_udp()).await
                },
                Outbound::Hysteria2(node) => {
                    let path = if node.hopping() { self.hopping_udp_prefix(prefix)? } else { self.nodes_udp(prefix, endpoint).await? };
                    let isolated = node.isolated();
                    let pipe = crate::quic_pipe::through_route(path, prefix, isolated.open_udp()).await?;
                    Ok(crate::udp::keep_pipe(pipe, isolated))
                },
                Outbound::Hysteria(node) => {
                    let path = if node.hopping() { self.hopping_udp_prefix(prefix)? } else { self.nodes_udp(prefix, endpoint).await? };
                    let isolated = node.isolated();
                    let pipe = crate::quic_pipe::through_route(path, prefix, isolated.open_udp()).await?;
                    Ok(crate::udp::keep_pipe(pipe, isolated))
                },
                Outbound::Masque(node) if node.requires_udp() => {
                    let path = self.nodes_udp(prefix, endpoint).await?;
                    crate::quic_pipe::through_route(path, prefix, node.open_udp()).await
                },
                Outbound::TrustTunnel(node) if node.requires_udp() => {
                    let path = self.nodes_udp(prefix, endpoint).await?;
                    crate::quic_pipe::through_route(path, prefix, node.open_udp()).await
                },
                Outbound::Mux(node) if node.udp_requires_datagrams() => {
                    let path = self.nodes_udp(prefix, endpoint).await?;
                    crate::quic_pipe::through_route(path, prefix, node.open_udp_unshared(first)).await
                },
                Outbound::Mux(node) => {
                    let wire = self.nodes_tcp(prefix, endpoint).await?;
                    crate::transport::through(wire, node.open_udp_unshared(first)).await
                },
                Outbound::Mieru(node) => {
                    let wire = self.nodes_tcp(prefix, endpoint).await?;
                    crate::transport::through(wire, node.open_udp()).await
                },
                Outbound::Masque(_) | Outbound::TrustTunnel(_) | Outbound::Snell(_) | Outbound::Trojan(_) | Outbound::Vless(_) | Outbound::Vmess(_) | Outbound::AnyTls(_) => {
                    let wire = self.nodes_tcp(prefix, endpoint).await?;
                    match &self.outbounds[last] {
                        Outbound::Masque(node) => crate::transport::through(wire, node.open_udp()).await,
                        Outbound::TrustTunnel(node) => crate::transport::through(wire, node.open_udp()).await,
                        Outbound::Snell(node) => crate::transport::through(wire, node.open_udp()).await,
                        Outbound::Trojan(node) => node.open_udp_over(wire, first).await,
                        Outbound::Vless(node) => node.open_udp_over(wire, first).await,
                        Outbound::Vmess(node) => node.open_udp_over(wire, first).await,
                        Outbound::AnyTls(node) => node.open_udp_over(wire).await,
                        _ => unreachable!(),
                    }
                },
                _ => bail!("relay hop {last:?} cannot carry UDP"),
            };
            result.with_context(|| format!("relay UDP hop {last:?}"))
        })
    }

    pub(crate) fn country(&self, ip: IpAddr) -> Option<String> {
        let country: maxminddb::geoip2::Country = self.geoip.as_ref()?.lookup(ip).ok()?;
        country.country?.iso_code.map(str::to_string)
    }

    pub(crate) fn asn_of(&self, ip: IpAddr) -> Option<u32> {
        let asn: maxminddb::geoip2::Asn = self.asn.as_ref()?.lookup(ip).ok()?;
        asn.autonomous_system_number
    }

    pub(crate) fn asn_organization(&self, ip: IpAddr) -> Option<String> {
        let asn: maxminddb::geoip2::Asn = self.asn.as_ref()?.lookup(ip).ok()?;
        asn.autonomous_system_organization.map(String::from)
    }
    pub(crate) fn script_network(&self) -> serde_json::Value {
        let n=self.network.read().unwrap();
        serde_json::json!({"wifi":{"ssid":n.ssid,"bssid":n.bssid},"v4":{"primaryAddress":n.addresses.iter().find(|ip| ip.is_ipv4()).map(|ip| ip.to_string())},"v6":{"primaryAddress":n.addresses.iter().find(|ip| ip.is_ipv6()).map(|ip| ip.to_string())},"dns":self.dns.script_servers()})
    }
    async fn ip_of(target: &Target, no_resolve: bool, cache: &mut Option<Option<IpAddr>>) -> Option<IpAddr> {
        match &target.host {
            Host::Ip(ip) => Some(*ip),
            Host::Domain(_) if no_resolve => None,
            Host::Domain(d) => {
                if cache.is_none() {
                    let ip = crate::util::resolve(d, target.port).await.ok().and_then(|a| a.first().map(|a| a.ip()));
                    *cache = Some(ip);
                }
                cache.flatten()
            }
        }
    }

    async fn match_rule(&self, target: &Target, ctx: &ConnInfo) -> &Rule {
        let mut resolved = None;
        let mut script_cache = HashMap::new();
        for rule in &self.rules {
            if self.eval(&rule.matcher, target, ctx, &mut resolved, &mut script_cache).await {
                return rule;
            }
        }
        self.rules.last().expect("FINAL rule validated")
    }

    /// Whether `m` matches; boxed because logical rules recurse.
    fn eval<'a>(
        &'a self,
        m: &'a Matcher,
        target: &'a Target,
        ctx: &'a ConnInfo,
        resolved: &'a mut Option<Option<IpAddr>>,
        script_cache: &'a mut HashMap<(String, bool), bool>,
    ) -> Pin<Box<dyn Future<Output = bool> + Send + 'a>> {
        Box::pin(async move {
            let domain = ctx.sniffed_domain.as_deref().or(match &target.host {
                Host::Domain(name) => Some(name.as_str()),
                Host::Ip(_) => None,
            });
            match m {
                Matcher::Script { name, requires_resolve } => {
                    if ctx.internal || crate::script::internal() { return false; }
                    let key = (name.clone(), *requires_resolve);
                    if let Some(value) = script_cache.get(&key) { return *value; }
                    let ip = if *requires_resolve { Self::ip_of(target, false, resolved).await } else { resolved.flatten() };
                    ctx.process().await;
                    let request = serde_json::json!({"hostname":domain,"destPort":target.port,
                        "sourceIP":ctx.src.map(|s| s.ip().to_string()),"sourcePort":ctx.src.map(|s| s.port()),
                        "listenPort":ctx.in_port,"protocol":ctx.proto.name(),"processPath":ctx.known_owner().and_then(|o| o.path.as_deref()),
                        "userAgent":null,"url":ctx.url,"dnsResult":ip.map(|ip| ip.to_string())});
                    let result = self.scripts.run_named(name,"rule",serde_json::json!({"$request":request})).await.value["matched"].as_bool()==Some(true);
                    script_cache.insert(key,result); result
                }
                Matcher::Final => true,
                Matcher::Domain(_) | Matcher::DomainSuffix(_) | Matcher::DomainKeyword(_) | Matcher::DomainRegex(_) | Matcher::DomainWildcard { .. } => {
                    domain.is_some_and(|name| m.match_domain(name))
                }
                Matcher::IpCidr { cidr, no_resolve, .. } => {
                    Self::ip_of(target, *no_resolve, resolved).await.is_some_and(|ip| cidr.contains(ip))
                }
                Matcher::GeoIp { country, no_resolve } => match Self::ip_of(target, *no_resolve, resolved).await {
                    Some(ip) => self.country(ip).as_deref() == Some(country.as_str()),
                    None => false,
                },
                Matcher::GeoSite { tag, set } => {
                    let hit = {
                        let data = set.data.read().unwrap();
                        data.geosite_loaded && domain.is_some_and(|name| data.match_domain(name) != tag.starts_with('!'))
                    };
                    if hit { set.hit(); }
                    hit
                }
                Matcher::IpAsn { asn, no_resolve } => match Self::ip_of(target, *no_resolve, resolved).await {
                    Some(ip) => self.asn_of(ip) == Some(*asn),
                    None => false,
                },
                Matcher::DstPort { range, .. } => range.contains(target.port),
                Matcher::InPort { range, .. } => ctx.in_port.is_some_and(|p| range.contains(p)),
                Matcher::SrcPort { range, .. } => ctx.src.is_some_and(|s| range.contains(s.port())),
                Matcher::SrcIp { cidr, .. } => ctx.src.is_some_and(|s| cidr.contains(s.ip())),
                Matcher::Protocol(p) => p.covers(ctx.proto),
                Matcher::OutboundMode(mode) => self.mode() == *mode,
                Matcher::UrlRegex(re) => ctx.url.as_deref().is_some_and(|u| re.is_match(u)),
                Matcher::ProcessName(name) => ctx.process().await.is_some_and(|p| p.eq_ignore_ascii_case(name)),
                Matcher::ProcessNameRegex(re) => ctx.process().await.is_some_and(|p| re.is_match(p)),
                Matcher::ProcessPath(path) => {
                    ctx.process().await;
                    ctx.known_owner().and_then(|o| o.path.as_deref()) == Some(path.as_str())
                }
                Matcher::ProcessPathRegex(re) => {
                    ctx.process().await;
                    ctx.known_owner().and_then(|o| o.path.as_deref()).is_some_and(|p| re.is_match(p))
                }
                Matcher::ProcessBundle(id) => {
                    ctx.process().await;
                    ctx.known_owner().and_then(|o| o.path.as_deref()).and_then(crate::guard::cached_bundle_identifier).as_deref() == Some(id.as_str())
                }
                Matcher::And(v) => {
                    for sub in v {
                        if !self.eval(sub, target, ctx, &mut *resolved, script_cache).await {
                            return false;
                        }
                    }
                    true
                }
                Matcher::Or(v) => {
                    for sub in v {
                        if self.eval(sub, target, ctx, &mut *resolved, script_cache).await {
                            return true;
                        }
                    }
                    false
                }
                Matcher::Not(sub) => !self.eval(sub, target, ctx, resolved, script_cache).await,
                Matcher::RuleSet { set, no_resolve } => {
                    let (domain_hit, has_ip, others) = {
                        let data = set.data.read().unwrap();
                        (domain.is_some_and(|name| data.match_domain(name)), data.has_ip_rules(), data.others())
                    };
                    if domain_hit
                        || (has_ip
                            && Self::ip_of(target, *no_resolve, &mut *resolved)
                                .await
                                .is_some_and(|ip| set.data.read().unwrap().match_ip(ip)))
                    {
                        set.hit();
                        return true;
                    }
                    for sub in others.iter() {
                        if self.eval(sub, target, ctx, &mut *resolved, script_cache).await {
                            set.hit();
                            return true;
                        }
                    }
                    false
                }
            }
        })
    }

    pub fn guard(&self) -> &crate::guard::Guard { &self.guard }

    /// Whether `name` is a proxy node (not a group, DIRECT or REJECT).
    pub fn is_proxy(&self, name: &str) -> bool {
        !matches!(self.outbounds.get(name), None | Some(Outbound::Direct | Outbound::BoundDirect(_) | Outbound::Reject))
    }

    /// Each guard's policy must exist and reach only proxy nodes: a guard never sends direct.
    fn validate_guards(&self) -> Result<()> {
        let known = |name: &str| self.outbounds.contains_key(name) || self.group(name).is_some();
        for def in &self.guard.config.defs {
            // Watch mode never routes by its policy (it is only checked ahead), so DIRECT in it is harmless.
            if !def.policy.is_empty() && !known(&def.policy) {
                bail!("egress guard {:?} refers to unknown policy {:?}", def.name, def.policy);
            }
            if !def.route { continue; }
            let mut usable = false;
            for entry in &def.nodes {
                if !known(entry) { bail!("egress guard {:?} refers to unknown node or group {entry:?}", def.name); }
                let leaves = self.guard_policy_nodes(entry);
                if let Some(direct) = leaves.iter().find(|n| matches!(self.outbounds.get(*n), Some(Outbound::Direct | Outbound::BoundDirect(_)))) {
                    bail!("egress guard {:?}: {entry:?} can reach {direct:?}, which connects directly; use proxy nodes only", def.name);
                }
                usable |= leaves.iter().any(|n| !matches!(self.outbounds.get(n), Some(Outbound::Reject)));
            }
            if !usable { bail!("egress guard {:?}: has no proxy node among its exit nodes", def.name); }
        }
        Ok(())
    }

    /// Every node `policy` can lead to, in option order.
    /// Every node a guard can send traffic through: its fixed exit nodes in route mode, the
    /// nodes of its policy otherwise (the same list `/v1/guard` shows).
    pub fn guard_def_nodes(&self, index: usize) -> Vec<String> {
        let Some(def) = self.guard.config.defs.get(index) else { return Vec::new() };
        let sources: Vec<&String> = if def.route { def.nodes.iter().collect() } else { (!def.policy.is_empty()).then_some(&def.policy).into_iter().collect() };
        let mut out: Vec<String> = Vec::new();
        for source in sources {
            for node in self.guard_policy_nodes(source) { if !out.contains(&node) { out.push(node); } }
        }
        out.retain(|n| !matches!(self.outbounds.get(n), Some(Outbound::Reject) | None));
        out
    }

    /// Manual checks also follow the current rule for watch-only guards without a policy.
    pub async fn guard_check_nodes(&self, index: usize) -> Vec<String> {
        let Some(def) = self.guard.config.defs.get(index) else { return Vec::new() };
        if def.route || !def.policy.is_empty() { return self.guard_def_nodes(index); }
        let mut nodes = Vec::new();
        for domain in &def.domains {
            let target = Target::new(domain, 443);
            if let Ok(decision) = preview_route(self.decide_unguarded(&target, &ConnInfo::default())).await {
                if !matches!(self.outbounds.get(&decision.outbound), Some(Outbound::Direct | Outbound::BoundDirect(_) | Outbound::Reject) | None)
                    && !nodes.contains(&decision.outbound) { nodes.push(decision.outbound); }
            }
        }
        for node in self.guard.recently_used(index) { if !nodes.contains(&node) { nodes.push(node); } }
        nodes
    }

    pub fn guard_policy_nodes(&self, policy: &str) -> Vec<String> {
        // Each group is expanded once: shared subgraphs (many groups listing the same automatic
        // groups) would otherwise be walked once per path, exponentially in the nesting depth.
        // An explicit stack keeps deep configurations off the call stack; cycles end at `seen`.
        let mut out = Vec::new();
        let mut seen = std::collections::HashSet::new();
        let mut stack = vec![policy];
        while let Some(name) = stack.pop() {
            if !seen.insert(name) { continue; }
            if self.outbounds.contains_key(name) {
                out.push(name.to_string());
            } else if let Some(group) = self.group(name) {
                // Reversed so the first option is visited first, as before.
                stack.extend(group.options.iter().rev().map(String::as_str));
            }
        }
        out
    }

    /// Candidate nodes for a guarded connection: the policy's current choice first, then the
    /// rest of its nodes; REJECT is never a candidate.
    fn guard_nodes(&self, policy: &str, target: &Target) -> Vec<String> {
        self.guard_nodes_from(policy, target, None)
    }

    fn guard_nodes_from(&self, policy: &str, target: &Target, source: Option<IpAddr>) -> Vec<String> {
        let mut out: Vec<String> = self.resolve_path_from(policy, Some(target), source).ok().and_then(|p| p.last().cloned()).into_iter().collect();
        for node in self.guard_policy_nodes(policy) { if !out.contains(&node) { out.push(node); } }
        out.retain(|n| !matches!(self.outbounds.get(n), Some(Outbound::Reject) | None));
        out
    }

    /// UDP from a browser on this Mac to a STUN/TURN port that the rules send DIRECT
    /// (`block-webrtc-leak`). Sluice's own traffic, other devices and native apps are left alone.
    async fn webrtc_would_leak(&self, target: &Target, ctx: &ConnInfo, d: &Decision) -> bool {
        if !(self.guard.config.block_webrtc_leak
            && matches!(ctx.proto, crate::rule::Proto::Udp)
            && ctx.src.is_some() && ctx.is_local_client()
            && crate::guard::is_webrtc_discovery(target.port)
            && matches!(self.outbounds.get(&d.outbound), Some(Outbound::Direct | Outbound::BoundDirect(_)))) { return false; }
        ctx.process().await;
        ctx.known_owner().and_then(|o| o.path.as_deref()).is_some_and(crate::guard::is_browser)
    }

    /// Strict egress guard: an app's own encrypted DNS is refused (Sluice's own lookups have
    /// no client and are not affected).
    fn encrypted_dns_decision(&self, target: &Target, ctx: &ConnInfo) -> Option<Decision> {
        if self.guard.is_empty() || !self.guard.config.strict || !self.guard.config.block_encrypted_dns || ctx.src.is_none() { return None; }
        let what = crate::guard::encrypted_dns(target)?;
        warn!("egress guard: rejected {target}: {what}, which would hide guarded names");
        Some(Decision {
            rule: "GUARD-DNS".into(), policy: "REJECT".into(), outbound: "REJECT".into(), process: ctx.known_process().map(str::to_string),
            traffic: Default::default(), record: 0, client: Default::default(), timing: Default::default(),
            notes: vec![crate::conns::Note::new("guard").detail(format!("{what} is blocked in strict mode; the app uses the system DNS instead"))],
            path: vec!["REJECT".into()], guard: None,
        })
    }

    /// Whether `outbound` connects to addresses, so a name has to be resolved before it.
    fn resolves_locally(&self, outbound: &str) -> bool {
        match self.outbounds.get(outbound) {
            Some(Outbound::WireGuard(_) | Outbound::Masque(_)) => true,
            Some(Outbound::Relay) => self.relay_nodes(outbound, &mut Vec::new()).ok()
                .and_then(|nodes| nodes.last().cloned()).is_some_and(|last| matches!(self.outbounds.get(&last), Some(Outbound::WireGuard(_) | Outbound::Masque(_)))),
            _ => false,
        }
    }

    /// The `[Egress Guard]` entry covering a connection, if any.
    async fn guard_match(&self, target: &Target, ctx: &ConnInfo) -> Option<usize> {
        if self.guard.is_empty() { return None; }
        let (path, pid) = if self.guard.uses_apps() {
            ctx.process().await;
            ctx.known_owner().map_or((None, None), |o| (o.path.clone(), Some(o.pid)))
        } else { (None, None) };
        // A connection is judged by the name it carries too (TLS server name, HTTP Host): an
        // address that names a guarded service, or a domain that names another one.
        if let Some(name) = ctx.sniffed_domain.as_deref().filter(|name| !name.eq_ignore_ascii_case(&target.host_str())) {
            if let Some(index) = self.guard.matches_process(&Target::new(name, target.port), path.as_deref(), pid) { return Some(index); }
        }
        self.guard.matches_process(target, path.as_deref(), pid)
    }

    fn guard_reject(&self, index: usize, target: &Target, ctx: &ConnInfo, policy: &str, node: Option<&str>, reason: String) -> Decision {
        let def = &self.guard.config.defs[index];
        self.guard.record_block(index, target, node, &reason, ctx.known_owner(), ctx.proto.name());
        warn!("egress guard {}: rejected {target}: {reason}", def.name);
        Decision {
            rule: crate::guard::rule_name(&def.name), policy: policy.to_string(), outbound: "REJECT".into(),
            process: ctx.known_process().map(str::to_string), traffic: Default::default(), record: 0,
            client: Default::default(), timing: Default::default(), notes: vec![crate::conns::Note::new("guard").detail(reason)],
            path: vec![policy.to_string(), "REJECT".into()], guard: Some(index),
        }
    }

    /// What no node can carry for a guard: UDP (unless allowed), ICMP, IPv6 without an IPv6 range.
    fn guard_precheck(&self, index: usize, target: &Target, ctx: &ConnInfo) -> Option<Decision> {
        let def = &self.guard.config.defs[index];
        let reason = if matches!(ctx.proto, crate::rule::Proto::Udp | crate::rule::Proto::Quic) && !def.udp {
            "guarded UDP is blocked; the app falls back to TCP"
        } else if ctx.proto == crate::rule::Proto::Icmp {
            "guarded ICMP is blocked"
        } else if matches!(target.host, Host::Ip(IpAddr::V6(_))) && !def.expect.iter().any(|n| matches!(n, ipnet::IpNet::V6(_))) {
            "guarded IPv6 is blocked: no IPv6 exit is allowed"
        } else { return None };
        Some(self.guard_reject(index, target, ctx, &def.policy, None, reason.into()))
    }

    /// Checks `node` now if it has no fresh result (waiting at most `WAIT`).
    async fn guard_ensure(&self, index: usize, node: &str) -> bool {
        if !self.guard.allows(index, node) {
            let _ = tokio::time::timeout(crate::guard::WAIT, Box::pin(self.guard.verify(self, index, node))).await;
        }
        self.guard.allows(index, node)
    }

    fn guard_verified_note(&self, index: usize, node: &str) -> crate::conns::Note {
        let ips = self.guard.exit(index, node).map(|e| e.ips.iter().map(ToString::to_string).collect::<Vec<_>>().join(", ")).unwrap_or_default();
        crate::conns::Note::new("guard").node(node).detail(format!("exit {ips} verified"))
    }

    fn guard_reason(&self, index: usize, node: &str) -> String {
        let ranges = self.guard.config.defs[index].expect.iter().map(ToString::to_string).collect::<Vec<_>>().join(", ");
        match self.guard.exit(index, node) {
            None => format!("the exit of {node} is not checked yet"),
            Some(e) => {
                let ips = e.ips.iter().map(ToString::to_string).collect::<Vec<_>>().join(", ");
                let def = &self.guard.config.defs[index];
                match e.state {
                    _ if crate::guard::dual_stack(def, &e) => format!("{node} leaves over both IPv4 and IPv6 ({ips}); allowed: {ranges}"),
                    crate::guard::State::Mismatch => format!("exit {ips} of {node} is outside {ranges}"),
                    crate::guard::State::Unstable => format!("{node} rotates its exit ({ips})"),
                    crate::guard::State::Leak => format!("{node} exits from this machine's own address"),
                    crate::guard::State::Failed => format!("could not check the exit of {node}: {}", e.error.as_deref().unwrap_or("")),
                    crate::guard::State::Verified => format!("the check of {node} expired"),
                }
            }
        }
    }

    /// Watch mode: the path the rules chose, if its node has a verified exit; otherwise REJECT.
    /// It never sends the connection anywhere else.
    async fn guard_watch(&self, index: usize, target: &Target, ctx: &ConnInfo, mut chosen: Decision) -> Decision {
        let node = chosen.outbound.clone();
        match self.outbounds.get(&node) {
            Some(Outbound::Reject) => { chosen.guard = Some(index); return chosen; }
            Some(Outbound::Direct | Outbound::BoundDirect(_)) => {
                let reason = format!("{} sends it directly (rule {})", chosen.policy, chosen.rule);
                return self.guard_reject(index, target, ctx, &chosen.policy, None, reason);
            }
            _ => {}
        }
        if self.guard_ensure(index, &node).await {
            self.guard.note_use(index, &node);
            chosen.notes.push(self.guard_verified_note(index, &node));
            chosen.guard = Some(index);
            return chosen;
        }
        let reason = self.guard_reason(index, &node);
        self.guard_reject(index, target, ctx, &chosen.policy, Some(&node), reason)
    }

    /// Route mode: a verified node of the guard's policy (its current choice first), or REJECT.
    /// A route-mode guard's candidates: each entry's nodes in order (a group's current choice first).
    fn guard_route_nodes(&self, index: usize, target: &Target) -> Vec<(String, String)> {
        self.guard_route_nodes_from(index, target, None)
    }

    fn guard_route_nodes_from(&self, index: usize, target: &Target, source: Option<IpAddr>) -> Vec<(String, String)> {
        let mut out: Vec<(String, String)> = Vec::new();
        for entry in &self.guard.config.defs[index].nodes {
            for node in self.guard_nodes_from(entry, target, source) {
                if !out.iter().any(|(n, _)| *n == node) { out.push((node, entry.clone())); }
            }
        }
        out
    }

    async fn guard_route(&self, index: usize, target: &Target, ctx: &ConnInfo) -> Decision {
        let label = self.guard.config.defs[index].nodes.join(", ");
        let source = ctx.src.map(|address| address.ip());
        let nodes = self.guard_route_nodes_from(index, target, source);
        let Some((current, _)) = nodes.first() else { return self.guard_reject(index, target, ctx, &label, None, format!("policy {label} has no node")) };
        self.guard_ensure(index, current).await;
        let def = &self.guard.config.defs[index];
        match nodes.iter().find(|(n, _)| self.guard.allows(index, n)) {
            Some((node, entry)) => {
                self.guard.note_use(index, node);
                let mut path = PREVIEW_ROUTE.sync_scope(true, || self.resolve_path_from(entry, Some(target), source)).unwrap_or_default();
                if path.last() != Some(node) { path = if entry == node { vec![node.clone()] } else { vec![entry.clone(), node.clone()] }; }
                Decision {
                    rule: crate::guard::rule_name(&def.name), policy: entry.clone(), outbound: node.clone(),
                    process: ctx.known_process().map(str::to_string), traffic: Default::default(), record: 0,
                    client: Default::default(), timing: Default::default(), notes: vec![self.guard_verified_note(index, node)], path, guard: Some(index),
                }
            }
            None => { let reason = self.guard_reason(index, current); self.guard_reject(index, target, ctx, &label, Some(current), reason) }
        }
    }

    fn group(&self, name: &str) -> Option<&GroupDef> {
        self.groups.iter().find(|g| g.name == name)
    }

    /// Follows group selections down to a concrete outbound name.
    pub fn resolve(&self, policy: &str) -> Result<String> {
        self.resolve_for(policy, None)
    }

    fn resolve_for(&self, policy: &str, target: Option<&Target>) -> Result<String> {
        Ok(self.resolve_path_for(policy, target)?.pop().unwrap())
    }

    fn resolve_path_for(&self, policy: &str, target: Option<&Target>) -> Result<Vec<String>> {
        self.resolve_path_from(policy, target, None)
    }

    fn resolve_path_from(&self, policy: &str, target: Option<&Target>, source: Option<IpAddr>) -> Result<Vec<String>> {
        let selected = self.selected.read().unwrap();
        let latency = self.latency.read().unwrap();
        let mut cur = policy.to_string();
        let mut path = Vec::new();
        for _ in 0..16 {
            path.push(cur.clone());
            if self.outbounds.contains_key(&cur) {
                return Ok(path);
            }
            let g = self.group(&cur).ok_or_else(|| anyhow!("unknown policy {cur:?}"))?;
            if g.options.is_empty() { bail!("group {:?} has no options", g.name); }
            cur = if let GroupKind::Subnet { default, entries } = &g.kind {
                let network = self.network.read().unwrap();
                entries.iter().find(|(condition, _)| network.matches(condition)).map_or(default, |(_, policy)| policy).clone()
            } else if let GroupKind::Smart { priorities } = &g.kind {
                let host = target.map(Target::host_str);
                self.quality.lock().unwrap().candidates(&g.options, &selected[&cur], host.as_deref(), priorities)[0].clone()
            } else if g.kind == GroupKind::LoadBalance {
                if let Some(strategy) = g.strategy {
                    let healthy: Vec<_> = g.options.iter().map(|option| latency.get(option).is_none_or(|value| value.latency_ms.is_some())).collect();
                    let mut balance = self.balance.lock().unwrap();
                    cur = if PREVIEW_ROUTE.try_with(|preview| *preview).unwrap_or(false) {
                        balance.clone().choose(strategy, &g.name, &g.options, &healthy, target, source)
                    } else {
                        balance.choose(strategy, &g.name, &g.options, &healthy, target, source)
                    };
                    continue;
                }
                // Untested options count as healthy; if all failed, try any.
                let healthy: Vec<&String> =
                    g.options.iter().filter(|o| latency.get(*o).is_none_or(|l| l.latency_ms.is_some())).collect();
                let pool: Vec<&String> = if healthy.is_empty() { g.options.iter().collect() } else { healthy };
                if let Some(target) = target.filter(|_| g.persistent) {
                    // Stable rendezvous hash: ordering changes do not reshuffle destinations.
                    use sha2::{Digest, Sha256};
                    let host = target.host_str();
                    pool.into_iter().max_by_key(|node| {
                        let mut hash = Sha256::new();
                        hash.update(host.as_bytes()); hash.update([0]); hash.update(node.as_bytes());
                        <[u8; 32]>::from(hash.finalize())
                    }).unwrap().clone()
                } else { pool[rand::thread_rng().gen_range(0..pool.len())].clone() }
            } else {
                selected[&cur].clone()
            };
        }
        bail!("policy group loop involving {policy:?}")
    }

    pub fn mode(&self) -> Mode {
        *self.mode.read().unwrap()
    }

    pub fn set_mode(&self, mode: Mode) {
        let changed = std::mem::replace(&mut *self.mode.write().unwrap(), mode) != mode;
        if changed { self.reroute_guarded("the outbound mode changed"); }
    }

    /// Whether `old` routes guarded traffic exactly as this router does: the same guards, rules,
    /// groups and nodes. Selections, the mode and the global exit are carried over on reload.
    pub fn routes_like(&self, old: &Router) -> bool {
        if self.scripts.enabled != old.scripts.enabled || serde_json::to_value(&self.scripts.scripts).ok() != serde_json::to_value(&old.scripts.scripts).ok() { return false; }
        let identity = |r: &Router| r.proxy_defs.iter().map(|(n, d)| format!("{n}={}", d.to_line("identity"))).collect::<Vec<_>>();
        format!("{:?}", self.guard.config.defs) == format!("{:?}", old.guard.config.defs)
            && self.same_rules(old)
            && format!("{:?}", self.groups) == format!("{:?}", old.groups)
            && identity(self) == identity(old)
            && self.selected.read().unwrap().clone() == old.selected.read().unwrap().clone()
    }

    /// Closes every open connection an egress guard covers, so it reconnects along the current
    /// path and is checked again. A connection opened before a node switch (or before the guard
    /// existed) would otherwise keep its old path for as long as the app keeps it open.
    pub fn reroute_guarded(&self, why: &str) {
        if self.guard.is_empty() { return; }
        let mut closed = 0;
        for c in crate::live::active() {
            let Ok(target) = Target::parse_authority(&c.meta.target, 443) else { continue };
            let guarded = c.meta.guard.is_some() || self.guard.matches_process(&target, c.meta.client.path.as_deref(), c.meta.client.pid).is_some();
            if guarded && crate::live::close(c.id) { closed += 1; }
        }
        if closed > 0 { info!("egress guard: {why}; closed {closed} guarded connection(s) to reconnect and be checked again"); }
    }

    /// After a reload from `old`: closes the guarded connections whose path could differ now,
    /// so they reconnect and are checked again. A connection whose guard was removed (or whose
    /// program left the guard) keeps going on the path it has: it was held to a stricter path
    /// than it needs now, and cutting it would drop the conversation the user is in.
    pub fn reroute_after_reload(&self, old: &Router) {
        if self.guard.is_empty() { return; }
        let others_same = self.same_rules(old)
            && format!("{:?}", self.groups) == format!("{:?}", old.groups)
            && self.proxy_defs.iter().map(|(n, d)| format!("{n}={}", d.to_line("identity"))).eq(old.proxy_defs.iter().map(|(n, d)| format!("{n}={}", d.to_line("identity"))))
            && self.selected.read().unwrap().clone() == old.selected.read().unwrap().clone();
        let def = |r: &Router, name: &str| r.guard.config.defs.iter().find(|d| d.name == name).cloned();
        let mut closed = 0;
        for c in crate::live::active() {
            let Ok(target) = Target::parse_authority(&c.meta.target, 443) else { continue };
            let Some(now) = self.guard.matches_process(&target, c.meta.client.path.as_deref(), c.meta.client.pid) else { continue };
            let name = &self.guard.config.defs[now].name;
            let keep = c.meta.guard.as_deref() == Some(name.as_str())
                && def(old, name) == def(self, name)
                && others_same;
            if !keep && crate::live::close(c.id) { closed += 1; }
        }
        if closed > 0 { info!("egress guard: the guards or routing changed; closed {closed} guarded connection(s) to reconnect and be checked again"); }
    }

    pub fn ipv6_enabled(&self) -> bool { self.ipv6 }

    fn same_rules(&self, old: &Router) -> bool {
        self.rules.len() == old.rules.len() && self.rules.iter().zip(&old.rules).all(|(a, b)| a.same_definition(b))
    }

    /// The `[Egress Guard]` switches, with or without any guard defined.
    pub fn guard_config(&self) -> &crate::guard::GuardConfig { &self.guard.config }

    pub fn global_policy(&self) -> String {
        self.global_policy.read().unwrap().clone().unwrap_or_else(||
            self.rules.iter().find(|r| matches!(r.matcher, Matcher::Final))
                .map_or_else(|| "DIRECT".to_string(), |r| r.policy.clone()))
    }

    pub fn global_options(&self) -> Vec<String> {
        let mut names: Vec<String> = self.outbounds.keys().filter(|n| n.as_str() != "REJECT").cloned().collect();
        if let Some(rule) = self.rules.iter().find(|r| matches!(r.matcher, Matcher::Final)) {
            if !names.contains(&rule.policy) { names.push(rule.policy.clone()); }
        }
        names.sort();
        names
    }

    pub fn select_global(&self, name: &str) -> Result<()> {
        if !self.global_options().iter().any(|option| option == name) { bail!("unknown global outbound {name:?}"); }
        let previous = self.global_policy.write().unwrap().replace(name.to_string());
        if previous.as_deref() != Some(name) && self.mode() == Mode::Global { self.reroute_guarded("the global outbound changed"); }
        Ok(())
    }

    pub async fn decide(&self, target: &Target) -> Result<Decision> {
        self.decide_with(target, &ConnInfo::default()).await
    }

    /// Like [`decide`](Self::decide), with what is known about the client for
    /// PROCESS-NAME, SRC-IP, IN-PORT, PROTOCOL and URL-REGEX rules.
    pub async fn decide_with(&self, target: &Target, ctx: &ConnInfo) -> Result<Decision> {
        if !self.network_initialized.load(std::sync::atomic::Ordering::Acquire) { self.update_network_environment(false).await; }
        if let Some(decision) = self.encrypted_dns_decision(target, ctx) { return Ok(decision); }
        // The guarded path is boxed: every caller embeds this future, and the checks (probes
        // through a node) are large; the unguarded path stays inline.
        if self.guard.is_empty() { return self.decide_unguarded(target, ctx).await; }
        Box::pin(self.decide_guarded(target, ctx)).await
    }

    async fn decide_guarded(&self, target: &Target, ctx: &ConnInfo) -> Result<Decision> {
        let Some(index) = self.guard_match(target, ctx).await else { return Box::pin(self.decide_unguarded(target, ctx)).await };
        // Who asked, for the guard's record of what it refused (looked up once per connection).
        ctx.process().await;
        if let Some(rejected) = self.guard_precheck(index, target, ctx) { return Ok(rejected); }
        // Route mode picks the path itself; watch mode (the default) lets the rules and the
        // outbound mode pick it and only checks the node they chose.
        if self.guard.config.defs[index].route { return Ok(Box::pin(self.guard_route(index, target, ctx)).await); }
        let chosen = Box::pin(self.decide_unguarded(target, ctx)).await?;
        Ok(Box::pin(self.guard_watch(index, target, ctx, chosen)).await)
    }

    /// The rules and the outbound mode, without any egress guard.
    async fn decide_unguarded(&self, target: &Target, ctx: &ConnInfo) -> Result<Decision> {
        let mode = self.mode();
        let explicit_mode = self.rules.iter().any(|rule| matches!(rule.matcher, Matcher::OutboundMode(value) if value == mode));
        match mode {
            Mode::Direct if !explicit_mode => {
                return Ok(Decision { rule: "DIRECT-MODE".into(), policy: "DIRECT".into(), outbound: "DIRECT".into(), process: None, traffic: Default::default(), record: 0, client: Default::default(), timing: Default::default(), notes: Vec::new(), path: vec!["DIRECT".into()], guard: None })
            }
            Mode::Global if !explicit_mode => {
                let policy = self.global_policy();
                let path = self.resolve_path_from(&policy, Some(target), ctx.src.map(|address| address.ip()))?;
                return Ok(Decision { rule: "GLOBAL-MODE".into(), outbound: path.last().unwrap().clone(), policy, process: None, traffic: Default::default(), record: 0, client: Default::default(), timing: Default::default(), notes: Vec::new(), path, guard: None });
            }
            _ => {}
        }
        let rule = self.match_rule(target, ctx).await;
        let policy = if matches!(rule.matcher, Matcher::OutboundMode(Mode::Global)) {
            self.global_policy.read().unwrap().clone().unwrap_or_else(|| rule.policy.clone())
        } else { rule.policy.clone() };
        let path = self.resolve_path_from(&policy, Some(target), ctx.src.map(|address| address.ip()))?;
        Ok(Decision {
            rule: rule.to_string(),
            policy,
            outbound: path.last().unwrap().clone(),
            path,
            process: ctx.known_process().map(str::to_string),
            traffic: Default::default(), record: 0, client: Default::default(), timing: Default::default(), notes: Vec::new(),
            guard: None,
        })
    }

    pub async fn decide_logged(&self, target: &Target, ctx: &ConnInfo) -> Result<Decision> {
        let started = std::time::Instant::now();
        let mut d = self.decide_with(target, ctx).await?;
        if self.webrtc_would_leak(target, ctx, &d).await {
            // A browser asks a STUN/TURN server over UDP which address it comes from, and tells
            // the page. Sent DIRECT that is the real address; through the proxy it is the node's.
            warn!("refused {} {target} DIRECT: WebRTC address discovery would reveal the real IP (block-webrtc-leak)", ctx.proto.name());
            d.notes.push(crate::conns::Note::new("rejected").detail(format!("{} would have gone DIRECT; WebRTC would learn the real IP from it", d.rule)));
            d.rule = "WEBRTC".into();
            d.policy = "REJECT".into();
            d.outbound = "REJECT".into();
            d.path = vec!["REJECT".into()];
        }
        d.timing.rule_ms = Some(started.elapsed().as_millis() as u64);
        d.notes.push(crate::conns::Note::new("rule").node(&d.outbound).detail(d.rule.clone()));
        self.log_decision(target, ctx, &mut d).await;
        Ok(d)
    }

    async fn log_decision(&self, target: &Target, ctx: &ConnInfo, d: &mut Decision) {
        d.process = ctx.process().await.map(str::to_string);
        d.client = crate::conns::Client {
            pid: ctx.known_owner().map(|o| o.pid).filter(|pid| *pid > 0),
            path: ctx.known_owner().and_then(|o| o.path.clone()),
            internal: ctx.is_internal(),
            hidden_owner: ctx.known_owner().is_none() && ctx.is_local_client() && !crate::process::sees_all_processes(),
        };
        let remote = self.remote_of(&d.outbound, target);
        let proc_note = d.process.as_deref().map_or(String::new(), |p| format!(" ({p})"));
        info!("{} {target}{proc_note} -> {} [{}] via {}", ctx.proto.name(), d.policy, d.rule, d.outbound);
        d.record = crate::conns::record(crate::conns::ConnRecord {
            id: 0,
            time_ms: 0,
            network: ctx.proto.name(),
            target: target.to_string(),
            src: ctx.src.map(|s| s.to_string()),
            rule: d.rule.clone(),
            policy: d.policy.clone(),
            outbound: d.outbound.clone(),
            process: d.process.clone(),
            url: ctx.url.clone(),
            mitm: ctx.mitm,
            traffic: d.traffic.clone(),
            client: d.client.clone(),
            remote,
            timing: d.timing.clone(),
            notes: d.notes.clone(),
        });
        if let (Some(index), "REJECT") = (d.guard, d.outbound.as_str()) { self.guard.link_block(index, &target.to_string(), d.record); }
    }

    /// Where `outbound` sends a connection to `target`: the node's server, or the target
    /// itself for DIRECT, with its country and network when it is an address.
    fn remote_of(&self, outbound: &str, target: &Target) -> crate::conns::Remote {
        let address = match self.outbounds.get(outbound) {
            Some(Outbound::Direct) => Some(target.clone()),
            Some(Outbound::Reject) | None => None,
            _ => self.proxy_defs.iter().find(|(name, _)| name == outbound).map(|(_, def)| def.endpoint()).filter(|t| t.port != 0),
        };
        let ip = address.as_ref().and_then(|t| match &t.host { Host::Ip(ip) => Some(*ip), Host::Domain(_) => None });
        crate::conns::Remote {
            address: address.map(|t| t.to_string()),
            country: ip.and_then(|ip| self.country(ip)),
            asn: ip.and_then(|ip| self.asn_of(ip)),
        }
    }

    /// The groups followed from `policy` down to `outbound`, `outbound` last. Load-balance
    /// groups pick per connection, so the walk takes the option that leads to `outbound`.
    pub fn chain(&self, policy: &str, outbound: &str) -> Vec<String> {
        let selected = self.selected.read().unwrap();
        let mut out = vec![policy.to_string()];
        let mut cur = policy.to_string();
        while cur != outbound && out.len() < 16 {
            let Some(g) = self.group(&cur) else { break };
            if let GroupKind::Subnet { default, entries } = &g.kind {
                let network = self.network.read().unwrap();
                cur = entries.iter().find(|(condition, _)| network.matches(condition)).map_or(default, |(_, policy)| policy).clone();
                out.push(cur.clone());
                continue;
            }
            cur = match selected.get(&cur) {
                Some(s) if !matches!(g.kind, GroupKind::LoadBalance | GroupKind::Smart { .. } | GroupKind::Subnet { .. }) => s.clone(),
                _ => g.options.iter().find(|o| *o == outbound).unwrap_or(&outbound.to_string()).clone(),
            };
            out.push(cur.clone());
        }
        if matches!(self.outbounds.get(outbound), Some(Outbound::Relay)) {
            if let Ok(nodes) = self.relay_nodes(outbound, &mut Vec::new()) { out.extend(nodes); }
            return out;
        }
        if out.last().map(String::as_str) != Some(outbound) {
            out.push(outbound.to_string());
        }
        out
    }

    fn decision_chain(&self, decision: &Decision) -> Vec<String> {
        let mut path = decision.path.clone();
        if matches!(self.outbounds.get(&decision.outbound), Some(Outbound::Relay)) {
            if let Ok(nodes) = self.relay_nodes(&decision.outbound, &mut Vec::new()) { path.extend(nodes); }
        }
        path
    }

    /// Connects to `target` through whatever the rules pick; `None` means rejected.
    pub async fn dispatch_with(&self, target: &Target, ctx: &ConnInfo) -> Result<Option<BoxStream>> {
        let started = std::time::Instant::now();
        let mut d = self.decide_with(target, ctx).await?;
        d.timing.rule_ms = Some(started.elapsed().as_millis() as u64);
        d.notes.push(crate::conns::Note::new("rule").node(&d.outbound).detail(d.rule.clone()));
        let mut candidates = vec![d.outbound.clone()];
        // Retry only opening the stream: no application bytes have been sent yet.
        // Replaying a request after a silent relay failure could duplicate a side effect.
        for group in self.groups.iter().filter(|g| matches!(g.kind, GroupKind::Smart { .. })) {
            if d.path.contains(&group.name) {
                if let GroupKind::Smart { priorities } = &group.kind {
                    let ranked = self.quality.lock().unwrap().candidates(&group.options, &d.outbound, Some(&target.host_str()), priorities);
                    candidates.extend(ranked.into_iter().filter(|name| name != &d.outbound));
                }
                break;
            }
        }
        if let Some(index) = d.guard {
            candidates.retain(|c| c == "REJECT" || self.guard.allows(index, c));
            if candidates.is_empty() { candidates.push("REJECT".into()); }
        }
        let smart = d.path.iter().any(|name| self.group(name).is_some_and(|g| matches!(g.kind, GroupKind::Smart { .. })));
        let family = self.exit_family(&d);
        let mut stream = None;
        let mut last_error = None;
        for (index, candidate) in candidates.into_iter().take(3).enumerate() {
            if index > 0 { d.notes.push(crate::conns::Note::new("retry").node(&candidate)); }
            let opening = std::time::Instant::now();
            let attempt = async {
                tokio::time::timeout(if smart { PROBE_TIMEOUT } else { OPEN_TIMEOUT }, self.open_as(&candidate, target, family)).await
            }.await;
            let took = opening.elapsed().as_millis() as u64;
            match attempt {
                Ok(Ok(opened)) => {
                    d.timing.connect_ms = Some(took);
                    d.notes.push(if opened.is_some() { crate::conns::Note::new("connected").node(&candidate).ms(took) } else { crate::conns::Note::new("rejected").node(&candidate) });
                    d.outbound = candidate.clone(); *d.path.last_mut().unwrap() = candidate; stream = opened; last_error = None; break;
                },
                Ok(Err(error)) => {
                    // The caller logs the final failure once (`util::warn_failed_connection`);
                    // each attempt is only worth a debug line.
                    debug!("connection via {candidate} failed: {error:#}");
                    if let Some(index) = d.guard { self.guard.mark_stale(index, &candidate); }
                    d.notes.push(crate::conns::Note::new("failed").node(&candidate).ms(took).detail(crate::diag::redact(&format!("{error:#}"))));
                    last_error = Some(error);
                },
                Err(_) => {
                    if smart { self.quality.lock().unwrap().record(&candidate, Some(&target.host_str()), None); }
                    warn!("connection via {candidate} timed out");
                    d.notes.push(crate::conns::Note::new("timeout").node(&candidate).ms(took));
                    last_error = Some(anyhow!("connection via {candidate} timed out"));
                },
            }
        }
        self.log_decision(target, ctx, &mut d).await;
        if last_error.is_some() || stream.is_none() { d.traffic.end(); }
        if let Some(error) = last_error { return Err(error); }
        let meta = self.live_meta(&d, target, ctx);
        Ok(stream.map(|s| crate::stats::counted_live(s, meta)))
    }

    /// What `/v1/connections/active` and the guard's audit know about a stream opened for `d`.
    fn live_meta(&self, d: &Decision, target: &Target, ctx: &ConnInfo) -> crate::live::ConnMeta {
        let unknown = d.process.is_none();
        crate::live::ConnMeta {
            network: ctx.proto.name(),
            target: target.to_string(),
            src: ctx.src.map(|s| s.to_string()),
            chain: self.decision_chain(d),
            rule: d.rule.clone(),
            policy: d.policy.clone(),
            outbound: d.outbound.clone(),
            process: d.process.clone(),
            client: d.client.clone(),
            traffic: d.traffic.clone(),
            guard: d.guard.map(|i| self.guard.config.defs[i].name.clone()),
            name: ctx.sniffed_domain.clone(),
            lookup: (unknown && ctx.is_local_client() && !ctx.is_internal())
                .then_some(ctx.src).flatten().map(|src| (matches!(ctx.proto, crate::rule::Proto::Udp | crate::rule::Proto::Quic), src, ctx.app_remote_port)),
        }
    }

    /// The decision for UDP to `target`; `None` means rejected.
    pub async fn route_udp_decision_with(&self, target: &Target, ctx: &ConnInfo) -> Result<Option<Decision>> {
        if !self.ipv6 && matches!(target.host, Host::Ip(IpAddr::V6(_))) { bail!("IPv6 is disabled in the current profile"); }
        let d = self.decide_logged(target, ctx).await?;
        Ok((!matches!(self.outbounds[&d.outbound], Outbound::Reject)).then_some(d))
    }

    pub fn udp_meta(&self, target: &Target, ctx: &ConnInfo, d: &Decision) -> crate::live::ConnMeta {
        crate::live::ConnMeta {
            network: ctx.proto.name(),
            target: target.to_string(),
            src: ctx.src.map(|s| s.to_string()),
            chain: self.decision_chain(d),
            rule: d.rule.clone(),
            policy: d.policy.clone(),
            outbound: d.outbound.clone(),
            process: d.process.clone(),
            client: d.client.clone(),
            traffic: d.traffic.clone(),
            guard: d.guard.map(|i| self.guard.config.defs[i].name.clone()),
            name: ctx.sniffed_domain.clone(),
            lookup: (d.process.is_none() && ctx.is_local_client() && !ctx.is_internal())
                .then_some(ctx.src).flatten().map(|src| (matches!(ctx.proto, crate::rule::Proto::Udp | crate::rule::Proto::Quic), src, ctx.app_remote_port)),
        }
    }

    /// Opens a UDP association through `outbound`; `first` is where its first packet goes.
    pub async fn open_udp(&self, outbound: &str, first: &Target) -> Result<crate::udp::UdpPipe> {
        if self.udp_disabled.contains(outbound) { bail!("UDP disabled for outbound {outbound:?}"); }
        if first.port == 443 && self.node_egress.get(outbound).is_some_and(|(_, block_quic)| *block_quic) {
            bail!("QUIC blocked for outbound {outbound:?} (block-quic=true): the client falls back to TCP");
        }
        let binding = self.node_binding(outbound).await?;
        // One absolute deadline for the whole setup (relay hops and protocol handshakes), like
        // opening a TCP stream: a server that accepts TCP and never answers TLS would otherwise
        // hold the flow's task and socket forever, since idle handling starts after setup.
        // Keep the protocol union on the heap: relay setup recursively re-enters
        // this dispatcher and must fit on an ordinary executor/test-thread stack.
        let setup = Box::pin(async { Ok(match self.outbounds.get(outbound).ok_or_else(|| anyhow!("unknown outbound {outbound:?}"))? {
            Outbound::Upstream(node) => node.open_udp(&self.proxy_targets[outbound], |_| async { Ok(crate::udp::direct_proxy()) }).await?,
            Outbound::Tuic(s) => s.open_udp().await?,
            Outbound::Juicity(s) => s.open_udp(first).await?,
            Outbound::Mieru(s) => s.open_udp().await?,
            Outbound::WireGuard(s) => s.open_udp().await?,
            Outbound::Masque(node) => node.open_udp().await?,
            Outbound::TrustTunnel(node) => node.open_udp().await?,
            Outbound::Snell(node) => node.open_udp().await?,
            Outbound::Ssh(_) => bail!("SSH direct-tcpip does not carry UDP"),
            Outbound::Reject => bail!("{outbound} rejects UDP"),
            Outbound::Relay => self.open_relay_udp(outbound, first).await?,
            Outbound::Direct => crate::udp::direct(),
            Outbound::BoundDirect(d) => d.open_udp().await?,
            Outbound::Shadowsocks(s) => s.open_udp().await?,
            Outbound::Ssr(s) => s.open_udp().await?,
            Outbound::Trojan(t) => t.open_udp(first).await?,
            Outbound::AnyTls(a) => a.open_udp().await?,
            Outbound::Vless(v) => v.open_udp(first),
            Outbound::Vmess(v) => v.open_udp(first),
            Outbound::Hysteria2(h) => h.open_udp().await?,
            Outbound::Hysteria(h) => h.open_udp().await?,
            Outbound::Mux(m) => m.open_udp(first).await?,
        }) });
        let result: Result<crate::udp::UdpPipe> = match tokio::time::timeout(OPEN_TIMEOUT, crate::util::with_binding(binding, setup)).await {
            Ok(result) => result,
            Err(_) => Err(anyhow!("opening UDP through {outbound:?} timed out after {}s", OPEN_TIMEOUT.as_secs())),
        };
        if self.smart_node(outbound) {
            return match result {
                Ok(pipe) => Ok(crate::policy::observed_udp(pipe, self.quality.clone(), outbound)),
                Err(error) => { self.quality.lock().unwrap().record(outbound, Some(&first.host_str()), None); Err(error) },
            };
        }
        result
    }

    pub fn lan(&self) -> &crate::inbound::LanPolicy { &self.lan }

    pub fn mitm(&self) -> Option<&Arc<crate::mitm::Mitm>> {
        self.mitm.as_ref()
    }

    pub async fn echo(&self, outbound: &str, destination: IpAddr, payload: &[u8]) -> Result<Vec<u8>> {
        match self.outbounds.get(outbound) {
            Some(Outbound::WireGuard(node)) => node.echo(destination, payload).await,
            Some(Outbound::Masque(node)) => node.echo(destination, payload).await,
            Some(Outbound::TrustTunnel(node)) => node.echo(destination, payload).await,
            Some(Outbound::Relay) => {
                let nodes = self.relay_nodes(outbound, &mut Vec::new())?;
                let (last, prefix) = nodes.split_last().ok_or_else(|| anyhow!("empty relay"))?;
                let endpoint = &self.proxy_targets[last];
                match self.outbounds.get(last) {
                    Some(Outbound::WireGuard(node)) => {
                        let path = self.nodes_udp(prefix, endpoint).await?;
                        crate::quic_pipe::through(path, node.echo(destination, payload)).await
                    },
                    Some(Outbound::Masque(node)) if node.requires_udp() => {
                        let path = self.nodes_udp(prefix, endpoint).await?;
                        crate::quic_pipe::through(path, node.echo(destination, payload)).await
                    },
                    Some(Outbound::TrustTunnel(node)) if node.requires_udp() => {
                        let path = self.nodes_udp(prefix, endpoint).await?;
                        crate::quic_pipe::through(path, node.echo(destination, payload)).await
                    },
                    Some(Outbound::Masque(node)) => {
                        let path = self.nodes_tcp(prefix, endpoint).await?;
                        crate::transport::through(path, node.echo(destination, payload)).await
                    },
                    Some(Outbound::TrustTunnel(node)) => {
                        let path = self.nodes_tcp(prefix, endpoint).await?;
                        crate::transport::through(path, node.echo(destination, payload)).await
                    },
                    _ => bail!("ICMP relay exit must carry ICMP (WireGuard, MASQUE or TrustTunnel)"),
                }
            },
            _ => bail!("outbound {outbound:?} does not carry ICMP"),
        }
    }

    /// `[MITM] http-capture`: send plain HTTP through the HTTP engine to record it.
    pub fn http_capture(&self) -> bool { self.http_capture }

    pub(crate) fn sniff_ports(&self, port: u16) -> (bool, bool, bool) {
        (self.sniff_tls.iter().any(|range| range.contains(port)),
         self.sniff_http.iter().any(|range| range.contains(port)),
         self.sniff_quic.iter().any(|range| range.contains(port)))
    }

    pub fn rewrites(&self) -> &Arc<crate::rewrite::Rewrites> {
        &self.rewrites
    }

    /// Opens `target` through an outbound already decided on; `None` means rejected.
    pub async fn connect(&self, outbound: &str, target: &Target) -> Result<Option<BoxStream>> {
        Ok(self.open(outbound, target).await?.map(crate::stats::counted))
    }

    /// The exit address family a decision's guard requires (`Any` when unguarded).
    pub(crate) fn exit_family(&self, d: &Decision) -> crate::guard::ExitFamily {
        d.guard.map_or(crate::guard::ExitFamily::Any, |i| self.guard.config.defs[i].family)
    }

    /// [`connect`] for the outbound of `d`, keeping its guard's exit family so a dual-stack
    /// node cannot pick the other family for a guarded destination.
    /// The stream is listed as an active connection, so the guard's audit and reroutes can
    /// close it like any other (MITM upstreams included).
    pub async fn connect_decided(&self, d: &Decision, target: &Target, ctx: &ConnInfo) -> Result<Option<BoxStream>> {
        let opened = self.open_as(&d.outbound, target, self.exit_family(d)).await?;
        Ok(opened.map(|s| crate::stats::counted_live(s, self.live_meta(d, target, ctx))))
    }

    fn smart_node(&self, outbound: &str) -> bool {
        self.groups.iter().any(|g| matches!(g.kind, GroupKind::Smart { .. }) && g.options.iter().any(|name| name == outbound))
    }

    fn open<'a>(&'a self, outbound: &'a str, target: &'a Target) -> Pin<Box<dyn Future<Output = Result<Option<BoxStream>>> + Send + 'a>> {
        self.open_as(outbound, target, crate::guard::ExitFamily::Any)
    }

    /// [`open`], for a guard whose exit must use `family` (`exit-family=`): the name is
    /// resolved through the node for that family and the node is handed the address, so it
    /// cannot pick the other family itself. An address of the other family is refused.
    fn open_as<'a>(&'a self, outbound: &'a str, target: &'a Target, family: crate::guard::ExitFamily) -> Pin<Box<dyn Future<Output = Result<Option<BoxStream>>> + Send + 'a>> {
        Box::pin(async move {
            use crate::guard::ExitFamily;
            let pinned=crate::script::pinned(&target.host_str(),target.port).map(|ip|Target {host:Host::Ip(ip),port:target.port});
            let target=pinned.as_ref().unwrap_or(target);
            let proxied = !matches!(self.outbounds.get(outbound), Some(Outbound::Reject | Outbound::Direct) | None);
            // A node that tunnels addresses (WireGuard, MASQUE) needs the name resolved first.
            // A guarded name is resolved through that same node, never by this machine's DNS.
            let resolved;
            let target = match &target.host {
                Host::Domain(name) if proxied && family != ExitFamily::Any => {
                    let ip = crate::guard::resolve_through(self, outbound, name, family).await
                        .with_context(|| format!("resolving guarded {name} through {outbound} for an {} exit", family.name()))?;
                    resolved = Target { host: Host::Ip(ip), port: target.port };
                    &resolved
                }
                Host::Domain(name) if !self.guard.is_empty() && self.guard.domain_guard(name).is_some() && self.resolves_locally(outbound) => {
                    let ip = crate::guard::resolve_through(self, outbound, name, ExitFamily::Any).await
                        .with_context(|| format!("resolving guarded {name} through {outbound}"))?;
                    resolved = Target { host: Host::Ip(ip), port: target.port };
                    &resolved
                }
                Host::Ip(ip) if proxied && !family.admits(ip) => bail!("the guard's exit is {} only; {ip} is not", family.name()),
                _ => target,
            };
            if family == ExitFamily::V6 {
                return REMOTE_V6.scope(true, self.open_measured(outbound, target)).await;
            }
            self.open_measured(outbound, target).await
        })
    }

    fn open_measured<'a>(&'a self, outbound: &'a str, target: &'a Target) -> Pin<Box<dyn Future<Output = Result<Option<BoxStream>>> + Send + 'a>> {
        Box::pin(async move {
            let start = Instant::now();
            let result = self.open_raw(outbound, target).await;
            if !self.smart_node(outbound) { return result; }
            match result {
                Ok(Some(stream)) => Ok(Some(crate::policy::observed_stream(stream, self.quality.clone(), outbound, target, start))),
                Err(error) => { self.quality.lock().unwrap().record(outbound, Some(&target.host_str()), None); Err(error) },
                other => other,
            }
        })
    }

    /// The binding a node with `interface=` puts its own connections under (`None`: as usual).
    async fn node_binding(&self, outbound: &str) -> Result<Option<crate::util::Binding>> {
        match self.node_egress.get(outbound) {
            Some((Some(bound), _)) => bound.binding().await,
            _ => Ok(None),
        }
    }

    fn open_raw<'a>(&'a self, outbound: &'a str, target: &'a Target) -> Pin<Box<dyn Future<Output = Result<Option<BoxStream>>> + Send + 'a>> {
        Box::pin(async move {
            let binding = self.node_binding(outbound).await?;
            crate::util::with_binding(binding, self.open_unbound(outbound, target)).await
        })
    }

    fn open_unbound<'a>(&'a self, outbound: &'a str, target: &'a Target) -> Pin<Box<dyn Future<Output = Result<Option<BoxStream>>> + Send + 'a>> {
        Box::pin(async move {
        // `[General] ipv6 = false` keeps this Mac off IPv6. A node's own IPv6 exit, asked for by
        // a guard's `exit-family=ipv6` or by an exit check, is the node's business: allowed.
        let remote_v6 = REMOTE_V6.try_with(|v| *v).unwrap_or(false) && !matches!(self.outbounds.get(outbound), Some(Outbound::Direct | Outbound::BoundDirect(_)));
        if !self.ipv6 && !remote_v6 && matches!(target.host, Host::Ip(IpAddr::V6(_))) { bail!("IPv6 is disabled in the current profile"); }
        #[cfg(test)]
        {
            let mut streams=self.test_streams.lock().unwrap();
            if let Some(streams)=streams.as_mut() {
                let (expected,stream)=streams.pop_front().ok_or_else(|| anyhow!("test stream queue empty"))?;
                anyhow::ensure!(expected==outbound,"unexpected test outbound {outbound}");return Ok(Some(stream));
            }
        }
        let stream: BoxStream = match self.outbounds.get(outbound).ok_or_else(|| anyhow!("unknown outbound {outbound:?}"))? {
            Outbound::Reject => return Ok(None),
            Outbound::Relay => self.open_relay(outbound, target).await?,
            Outbound::Direct => Box::new(connect_tcp(&target.host_str(), target.port).await?),
            Outbound::BoundDirect(d) => Box::new(d.connect(target).await?),
            Outbound::Upstream(s) => s.connect(target).await?,
            Outbound::Masque(s) => s.connect(target).await?,
            Outbound::TrustTunnel(s) => s.connect(target).await?,
            Outbound::Snell(s) => s.connect(target).await?,
            Outbound::Ssh(s) => s.connect(target).await?,
            Outbound::Tuic(s) => s.connect(target).await?,
            Outbound::Juicity(s) => s.connect(target).await?,
            Outbound::Mieru(s) => s.connect(target).await?,
            Outbound::WireGuard(s) => s.connect(target).await?,
            Outbound::Shadowsocks(s) => s.connect(target).await?,
            Outbound::Ssr(s) => s.connect(target).await?,
            Outbound::Trojan(t) => t.connect(target).await?,
            Outbound::AnyTls(a) => a.connect(target).await?,
            Outbound::Vless(v) => v.connect(target).await?,
            Outbound::Vmess(v) => v.connect(target).await?,
            Outbound::Hysteria2(h) => h.connect(target).await?,
            Outbound::Hysteria(h) => h.connect(target).await?,
            Outbound::Mux(m) => m.connect(target).await?,
        };
        Ok(Some(stream))
        })
    }

    pub(crate) fn dns(&self) -> Arc<crate::dns::Resolver> { self.dns.clone() }

    /// Rule sets grouped by what they read (each rule has its own copy of a set), with the
    /// rules that use them (number in matching order, rule, policy); sets only DNS rules
    /// use have no rules here.
    pub fn rule_set_usage(&self) -> Vec<RuleSetUse> {
        let key = |s: &crate::ruleset::RuleSet| (s.source.clone(), s.kind.name(), s.geosite_tag.clone(), s.geoip_tag.clone());
        let mut out: Vec<RuleSetUse> = Vec::new();
        for set in self.rule_sets() {
            match out.iter_mut().find(|(sets, _)| key(&sets[0]) == key(&set)) {
                Some((sets, _)) => sets.push(set),
                None => out.push((vec![set], Vec::new())),
            }
        }
        for (index, rule) in self.rules.iter().enumerate() {
            let mut sets = Vec::new();
            rule.matcher.collect_rule_sets(&mut sets);
            for set in sets {
                if let Some((_, uses)) = out.iter_mut().find(|(group, _)| group.iter().any(|s| Arc::ptr_eq(s, &set))) {
                    if uses.last().map(|(i, _, _)| *i) != Some(index + 1) { uses.push((index + 1, rule.matcher.to_string(), rule.policy.clone())); }
                }
            }
        }
        out
    }

    pub fn rule_sets(&self) -> Vec<Arc<crate::ruleset::RuleSet>> {
        let mut sets = self.dns.rule_sets();
        for rule in &self.rules { rule.matcher.collect_rule_sets(&mut sets); }
        sets
    }

    pub fn groups(&self) -> Vec<GroupStatus> {
        let selected = self.selected.read().unwrap();
        let latency = self.latency.read().unwrap();
        self.groups
            .iter()
            .map(|g| GroupStatus {
                name: g.name.clone(),
                kind: kind_name(&g.kind),
                // Load-balance picks per connection, so there is no single selection.
                selected: if g.kind == GroupKind::LoadBalance { "*".to_string() } else if let GroupKind::Subnet { default, entries } = &g.kind {
                    let network = self.network.read().unwrap();
                    entries.iter().find(|(condition, _)| network.matches(condition)).map_or(default, |(_, policy)| policy).clone()
                } else if let GroupKind::Smart { priorities } = &g.kind {
                    self.quality.lock().unwrap().candidates(&g.options, &selected[&g.name], None, priorities)[0].clone()
                } else { selected[&g.name].clone() },
                options: g.options.iter().map(|o| OptionStatus { name: o.clone(), latency: latency.get(o).map(|r| r.latency_ms), error: latency.get(o).and_then(|r| r.error.clone()) }).collect(),
                url: g.url.clone(), interval: g.interval_secs, note: g.note,
                tolerance: if let GroupKind::UrlTest { tolerance_ms } = g.kind { Some(tolerance_ms) } else { None },
                parameters: match &g.kind {
                    GroupKind::LoadBalance if g.strategy.is_some() => vec![format!("strategy={}", g.strategy.unwrap().name())],
                    GroupKind::Subnet { default, entries } => std::iter::once(format!("default={default}")).chain(entries.iter().map(|(condition, policy)| format!("{condition}={policy}"))).collect(),
                    GroupKind::Smart { priorities } if !priorities.is_empty() => vec![format!("policy-priority=\"{}\"", priorities.iter().map(|(pattern, factor)| format!("{pattern}:{factor}")).collect::<Vec<_>>().join(";"))],
                    _ => Vec::new(),
                },
            })
            .collect()
    }

    /// Rejects a group that can reach itself through any branch it may take on its own.
    /// Automatic groups (url-test, fallback, load-balance, smart) and subnet groups choose at
    /// request time, so every one of their options counts; a select group follows its current
    /// choice, which `select` checks again when it changes. Resolving one sample path (no
    /// target) misses a cycle that only some destinations hash to.
    fn validate_group_cycles(&self) -> Result<()> {
        let selected = self.selected.read().unwrap();
        let edges = |name: &str| -> Vec<&str> {
            let Some(g) = self.group(name) else { return Vec::new() };
            match &g.kind {
                GroupKind::Select => selected.get(name).map(String::as_str).into_iter().collect(),
                GroupKind::Subnet { default, entries } => std::iter::once(default.as_str()).chain(entries.iter().map(|(_, p)| p.as_str())).collect(),
                GroupKind::Relay => Vec::new(),
                _ => g.options.iter().map(String::as_str).collect(),
            }
        };
        // 1 = on the current path, 2 = finished. Iterative, so a long chain cannot overflow.
        let mut state: HashMap<&str, u8> = HashMap::new();
        for root in &self.groups {
            if state.contains_key(root.name.as_str()) { continue; }
            let mut stack: Vec<(&str, Vec<&str>, usize)> = vec![(root.name.as_str(), edges(&root.name), 0)];
            state.insert(root.name.as_str(), 1);
            while let Some(top) = stack.last_mut() {
                let name = top.0;
                let Some(&child) = top.1.get(top.2) else {
                    state.insert(name, 2);
                    stack.pop();
                    continue;
                };
                top.2 += 1;
                if self.group(child).is_none() { continue; }
                match state.get(child) {
                    Some(1) => bail!("policy loop: group {child:?} can reach itself through {name:?}"),
                    Some(_) => {}
                    None => { state.insert(child, 1); stack.push((child, edges(child), 0)); }
                }
            }
        }
        Ok(())
    }

    fn validate_subnet_paths(&self) -> Result<()> {
        // Returns how many groups the longest path from `name` passes through. Heights are
        // memoized, so a subgraph shared by many groups is walked once instead of once per
        // path (exponential in the nesting); a memoized group still counts towards the limit
        // of 16 groups along the path that reaches it.
        fn height<'a>(router: &'a Router, selected: &'a HashMap<String, String>, name: &'a str, stack: &mut Vec<&'a str>, memo: &mut HashMap<&'a str, usize>) -> Result<usize> {
            let Some(group) = router.group(name) else { return Ok(0) };
            let fail = || anyhow!("subnet policy path contains a loop or exceeds 16 groups at {name:?}");
            if let Some(&h) = memo.get(name) {
                return if stack.len() + h > 16 { Err(fail()) } else { Ok(h) };
            }
            if stack.len() >= 16 || stack.contains(&name) { return Err(fail()); }
            stack.push(name);
            let mut below = 0;
            if group.kind == GroupKind::Select { below = height(router, selected, &selected[name], stack, memo)?; }
            else { for option in &group.options { below = below.max(height(router, selected, option, stack, memo)?); } }
            stack.pop();
            memo.insert(name, below + 1);
            Ok(below + 1)
        }
        let selected = self.selected.read().unwrap();
        let mut memo = HashMap::new();
        for group in self.groups.iter().filter(|g| matches!(g.kind, GroupKind::Subnet { .. })) { height(self, &selected, &group.name, &mut Vec::new(), &mut memo)?; }
        Ok(())
    }

    /// Install saved choices together: applying them one at a time can temporarily
    /// form a cycle with a default choice even when the complete saved graph is valid.
    fn selections_valid(&self) -> bool {
        self.groups.iter().all(|group| self.resolve(&group.name).is_ok()
            && (group.kind != GroupKind::Relay || self.relay_nodes(&group.name, &mut Vec::new()).is_ok())) && self.validate_subnet_paths().is_ok() && self.validate_group_cycles().is_ok()
    }

    /// Which server a node is, apart from its name: protocol, host and port. Providers
    /// rename nodes ("HK 01" → "🇭🇰 香港 01") far more often than they move them.
    pub fn node_identity(&self, name: &str) -> Option<String> {
        let (_, def) = self.proxy_defs.iter().find(|(n, _)| n == name)?;
        let kind = def.to_line("n").split_once('=')?.1.split(',').next()?.trim().to_string();
        let endpoint = def.endpoint();
        (endpoint.port != 0).then(|| format!("{kind}|{}|{}", endpoint.host_str().to_ascii_lowercase(), endpoint.port))
    }

    pub fn restore_selections(&self, saved: &std::collections::BTreeMap<String, String>) {
        self.restore_selections_by_identity(saved, &Default::default());
    }

    /// Restores saved choices. A chosen node that is gone under its old name is found
    /// again by identity when exactly one option of the group is that server.
    pub fn restore_selections_by_identity(&self, saved: &std::collections::BTreeMap<String, String>, identities: &std::collections::BTreeMap<String, String>) {
        let previous = self.selected.read().unwrap().clone();
        {
            let mut selected = self.selected.write().unwrap();
            for group in self.groups.iter().filter(|g| g.kind == GroupKind::Select) {
                let Some(option) = saved.get(&group.name) else { continue };
                if group.options.contains(option) {
                    selected.insert(group.name.clone(), option.clone());
                } else if let Some(identity) = identities.get(option) {
                    let same: Vec<_> = group.options.iter().filter(|o| self.node_identity(o).as_ref() == Some(identity)).collect();
                    if let [renamed] = same.as_slice() {
                        log::info!("group {:?}: {option:?} is now {renamed:?}", group.name);
                        selected.insert(group.name.clone(), (*renamed).clone());
                    }
                }
            }
        }
        if !self.selections_valid() {
            *self.selected.write().unwrap() = previous;
            log::warn!("saved selections contain an invalid policy path; keeping prior choices");
        }
    }

    pub fn select(&self, group: &str, option: &str) -> Result<()> {
        let g = self.group(group).ok_or_else(|| anyhow!("no such group {group:?}"))?;
        if g.kind != GroupKind::Select {
            bail!("{group:?} is a {} group and picks its option automatically", kind_name(&g.kind));
        }
        if !g.options.iter().any(|o| o == option) {
            bail!("{option:?} is not an option of group {group:?}");
        }
        let previous = self.selected.write().unwrap().insert(group.to_string(), option.to_string());
        let validated = self.resolve(group).and_then(|_| {
            self.validate_subnet_paths()?;
            self.validate_group_cycles()?;
            for relay in self.groups.iter().filter(|g| g.kind == GroupKind::Relay) { self.relay_nodes(&relay.name, &mut Vec::new())?; }
            Ok(())
        });
        if let Err(e) = validated {
            self.selected.write().unwrap().insert(group.to_string(), previous.unwrap());
            return Err(e);
        }
        info!("group {group} -> {option}");
        if previous.as_deref() != Some(option) { self.reroute_guarded("a group switched nodes"); }
        Ok(())
    }

    pub fn test_url(&self, name: &str) -> &str {
        let group = self.group(name).or_else(|| self.groups.iter().find(|g| g.kind != GroupKind::Select && g.options.iter().any(|o| o == name)))
            .or_else(|| self.groups.iter().find(|g| g.options.iter().any(|o| o == name)));
        match group {
            // The same target a group test uses for it (`option_probe_url`).
            Some(g) if g.kind == GroupKind::Select && name.eq_ignore_ascii_case("DIRECT") && g.url == crate::config::DEFAULT_TEST_URL => DIRECT_PROBE_URL,
            Some(g) => g.url.as_str(),
            None if name.eq_ignore_ascii_case("DIRECT") => DIRECT_PROBE_URL,
            None => crate::config::DEFAULT_TEST_URL,
        }
    }

    /// Tests one node or group through its current selection: time to open the stream
    /// through it (TCP connect plus the proxy handshake), and time until the test URL's
    /// HTTP status line arrives. Also stored as the option's health-check result.
    ///
    /// `DIRECT_PROBE_URL` stands for "a site any direct connection reaches": the sites in
    /// `DIRECT_PROBE_SITES` are tested at once and the fastest answer counts, so DIRECT reads
    /// its real latency both where Apple's servers are near and where they are far.
    pub async fn test_node(&self, name: &str, url: &str, timeout: Duration) -> Result<NodeTest> {
        if url == DIRECT_PROBE_URL {
            let attempts = DIRECT_PROBE_SITES.iter().map(|site| Box::pin(self.test_node_once(name, site, timeout)));
            return futures_util::future::select_ok(attempts).await.map(|(test, _)| test);
        }
        self.test_node_once(name, url, timeout).await
    }

    async fn test_node_once(&self, name: &str, url: &str, timeout: Duration) -> Result<NodeTest> {
        if !self.network_initialized.load(std::sync::atomic::Ordering::Acquire) { self.update_network_environment(false).await; }
        if !self.outbounds.contains_key(name) && self.group(name).is_none() {
            bail!("no such node or group {name:?}");
        }
        let start = Instant::now();
        let mut stage = "connecting to node (DNS, TCP and proxy handshake)";
        let attempt = async {
            let (target, path) = parse_test_url(url)?;
            let outbound = self.resolve(name)?;
            let mut s = self.open_raw(&outbound, &target).await?.ok_or_else(|| anyhow!("rejected by {outbound}"))?;
            if url.starts_with("https://") {
                stage = "establishing HTTPS to test target";
                let (connector, name) = crate::trojan::tls_client(&target.host_str(), None, false)?;
                s = Box::new(connector.connect(name, s).await.context("probe HTTPS handshake")?);
            }
            let connect_ms = start.elapsed().as_millis() as u64;
            stage = "writing test request";
            let req = format!("HEAD {path} HTTP/1.1\r\nHost: {}\r\nConnection: close\r\n\r\n", target.host_str());
            s.write_all(req.as_bytes()).await?;
            s.flush().await?;
            stage = "waiting for HTTP response from test target";
            let mut head = [0u8; 12];
            s.read_exact(&mut head).await?;
            if !head.starts_with(b"HTTP/1.") {
                bail!("not an HTTP response");
            }
            let status = std::str::from_utf8(&head[9..12]).ok().and_then(|c| c.parse().ok()).unwrap_or(0);
            if !(200..300).contains(&status) {
                bail!("probe returned HTTP {status} via {outbound}; redirect, authentication and error responses are not successful latency checks");
            }
            Ok(NodeTest { outbound, connect_ms, latency_ms: start.elapsed().as_millis() as u64, status })
        };
        let r = match tokio::time::timeout(timeout, attempt).await {
            Ok(r) => r,
            Err(_) => Err(anyhow!("timed out after {}ms while {stage}", timeout.as_millis())),
        };
        let health = HealthCheck::from_result(r.as_ref().map(|t| t.latency_ms).map_err(|e| anyhow!("{e:#}")));
        if let Some(error) = &health.error { warn!("health check {name}: {error}"); }
        if self.smart_node(name) { self.quality.lock().unwrap().record(name, None, health.latency_ms); }
        self.latency.write().unwrap().insert(name.to_string(), health);
        r
    }

    /// Time until the test URL's status line arrives, retaining the full failure chain.
    async fn probe(&self, option: &str, url: &str) -> HealthCheck {
        // Groups and individual nodes must measure the same request, timeout and
        // response validation. Keep the established REJECT diagnostic unchanged.
        let result = self.test_node(option, url, PROBE_TIMEOUT).await.map(|t| t.latency_ms)
            .map_err(|e| if e.to_string() == "rejected by REJECT" { anyhow!("rejected") } else { e });
        HealthCheck::from_result(result)
    }

    /// Probes every option of a group, updates an automatic group's selection, and
    /// returns each option's latency and error, or `None` for no such group.
    pub async fn check_group(self: &Arc<Self>, name: &str) -> Option<Vec<(String, HealthCheck)>> {
        self.check_group_progress(name, 4, |_, _| {}).await
    }

    /// Manual checks use a bounded worker pool and publish each completed option
    /// immediately. Automatic selection is still evaluated from the full result set.
    pub async fn check_group_progress<F>(self: &Arc<Self>, name: &str, concurrency: usize, progress: F) -> Option<Vec<(String, HealthCheck)>>
    where F: FnMut(&str, &HealthCheck) + Send {
        self.check_group_inner(name, concurrency, progress, false).await
    }

    async fn check_group_inner<F>(self: &Arc<Self>, name: &str, concurrency: usize, mut progress: F, background: bool) -> Option<Vec<(String, HealthCheck)>>
    where F: FnMut(&str, &HealthCheck) + Send {
        let g = self.group(name).cloned()?;
        if matches!(g.kind, GroupKind::Relay | GroupKind::Subnet { .. }) {
            let result = self.probe(name, &g.url).await;
            progress(name, &result);
            return Some(vec![(name.to_string(), result)]);
        }
        let mut set = tokio::task::JoinSet::<(usize, HealthCheck)>::new();
        let mut results = vec![HealthCheck::from_result(Err(anyhow!("health check task did not complete"))); g.options.len()];
        for (i, o) in g.options.iter().enumerate() {
            if set.len() >= concurrency.clamp(1, 16) {
                match set.join_next().await {
                    Some(Ok((i, result))) => {
                        progress(&g.options[i], &result);
                        results[i] = result;
                    },
                    Some(Err(error)) => warn!("health check {name}: task failed: {error}"),
                    None => {}
                }
            }
            let (me, o, url) = (self.clone(), o.clone(), option_probe_url(&g.kind, o, &g.url));
            set.spawn(async move {
                let result = if background {
                    // JoinSet workers are separately polled tasks; they need the same
                    // cancellation barrier as their maintenance parent.
                    me.maintenance.run(me.probe(&o, &url)).await
                        .unwrap_or_else(|| HealthCheck::from_result(Err(anyhow!("router retired"))))
                } else { me.probe(&o, &url).await };
                (i, result)
            });
        }
        while let Some(joined) = set.join_next().await {
            match joined {
                Ok((i, r)) => {
                    progress(&g.options[i], &r);
                    results[i] = r;
                },
                Err(e) => warn!("health check {name}: task failed: {e}"),
            }
        }
        for (option, r) in g.options.iter().zip(&results) {
            if let Some(error) = &r.error { warn!("health check {name}: {option}: {error}"); }
        }
        {
            let mut latency = self.latency.write().unwrap();
            for (o, r) in g.options.iter().zip(&results) {
                latency.insert(o.clone(), r.clone());
            }
        }
        let current = self.selected.read().unwrap()[name].clone();
        let pick = match g.kind {
            GroupKind::UrlTest { tolerance_ms } => {
                let best = g.options.iter().zip(&results).filter_map(|(o, r)| r.latency_ms.map(|ms| (o, ms))).min_by_key(|(_, ms)| *ms);
                let cur_ms = g.options.iter().position(|o| *o == current).and_then(|i| results[i].latency_ms);
                match (best, cur_ms) {
                    (Some((o, ms)), Some(cur)) if ms.saturating_add(tolerance_ms) < cur => Some(o.clone()),
                    (Some((o, _)), None) => Some(o.clone()),
                    _ => None,
                }
            }
            GroupKind::Smart { ref priorities } => self.quality.lock().unwrap().candidates(&g.options, &current, None, priorities).first().cloned(),
            GroupKind::Fallback => g.options.iter().zip(&results).find(|(_, r)| r.latency_ms.is_some()).map(|(o, _)| o.clone()),
            _ => None,
        };
        let summary: Vec<String> = g
            .options
            .iter()
            .zip(&results)
            .map(|(o, r)| format!("{o}={}", r.latency_ms.map_or_else(|| format!("fail({})", short_health_error(r.error.as_deref().unwrap_or("unknown error"))), |ms| format!("{ms}ms"))))
            .collect();
        info!("health check {name}: {}", summary.join(", "));
        if let Some(p) = pick.filter(|p| *p != current) {
            info!("group {name}: {current} -> {p}");
            self.selected.write().unwrap().insert(name.to_string(), p);
            self.reroute_guarded("an automatic group switched nodes");
        }
        Some(g.options.into_iter().zip(results).collect())
    }

    /// Groups needed by the active routing mode. Manual groups follow their current
    /// selection; automatic groups need all candidates to make their next choice.
    pub fn required_groups(&self) -> std::collections::HashSet<String> {
        let mut pending: Vec<String> = match self.mode() {
            Mode::Direct => Vec::new(),
            Mode::Global => vec![self.global_policy()],
            Mode::Rule => self.rules.iter().map(|r| r.policy.clone()).collect(),
        };
        let selected = self.selected.read().unwrap();
        let mut required = std::collections::HashSet::new();
        while let Some(name) = pending.pop() {
            let Some(group) = self.group(&name) else { continue };
            if !required.insert(name.clone()) { continue; }
            if let GroupKind::Subnet { default, entries } = &group.kind {
                let network = self.network.read().unwrap();
                pending.push(entries.iter().find(|(condition, _)| network.matches(condition)).map_or(default, |(_, policy)| policy).clone());
            } else if group.kind == GroupKind::Select {
                if let Some(option) = selected.get(&name) { pending.push(option.clone()); }
            } else { pending.extend(group.options.iter().cloned()); }
        }
        required
    }

    /// Only reachable automatic groups probe in the background. A newly selected
    /// group is checked on the next tick instead of waiting a full probe interval.
    pub fn spawn_health_checks(self: &Arc<Self>) {
        self.scripts.bind(self);
        self.scripts.start_cron(&self.maintenance.stopped);
        if !self.guard.is_empty() {
            // Keeps each guard's selected node checked, and refreshes verified nodes before
            // they expire, so guarded requests rarely wait for a check.
            let weak = Arc::downgrade(self);
            self.maintenance.spawn(async move {
                loop {
                    let Some(router) = weak.upgrade() else { break };
                    let recheck = router.guard.config.recheck;
                    for index in 0..router.guard.config.defs.len() {
                        let def = &router.guard.config.defs[index];
                        let probe_target = Target::new(def.domains.first().map_or("guard.invalid", String::as_str), 443);
                        let mut nodes: Vec<String> = preview_route(async { if def.route {
                            router.guard_route_nodes(index, &probe_target).into_iter().take(1).map(|(n, _)| n).collect()
                        } else if !def.policy.is_empty() {
                            router.guard_nodes(&def.policy, &probe_target).into_iter().take(1).collect()
                        } else if !def.domains.is_empty() {
                            // Watch mode: whatever the rules would pick for the service right now.
                            router.decide_unguarded(&probe_target, &ConnInfo::default()).await.ok().map(|d| d.outbound).into_iter().collect()
                        } else { Vec::new() } }).await;
                        for node in router.guard.recently_used(index) { if !nodes.contains(&node) { nodes.push(node); } }
                        let direct = |n: &String| matches!(router.outbounds.get(n), Some(Outbound::Direct | Outbound::BoundDirect(_) | Outbound::Reject));
                        for node in nodes.iter().filter(|n| !direct(n)) {
                            let due = match router.guard.exit(index, node) {
                                None => true,
                                Some(e) if e.state == crate::guard::State::Verified => e.checked.elapsed() >= recheck / 2,
                                Some(e) => e.checked.elapsed() >= Duration::from_secs(15),
                            };
                            if due { router.guard.verify(&router, index, node).await; }
                        }
                    }
                    drop(router);
                    tokio::time::sleep(Duration::from_secs(2)).await;
                }
            });
        }
        if !self.guard.is_empty() {
            // The last net: every connected socket on this Mac, checked for ones Sluice is not
            // carrying (`Guard::sweep`).
            let weak = Arc::downgrade(self);
            self.maintenance.spawn(async move {
                let own = std::process::id() as i32;
                loop {
                    tokio::time::sleep(Duration::from_secs(4)).await;
                    let Some(router) = weak.upgrade() else { break };
                    // First what Sluice carries: each connection checked again, independently of
                    // the decision that let it through (`Guard::audit`).
                    let live = crate::live::active();
                    let direct = |name: &str| matches!(router.outbounds.get(name), Some(Outbound::Direct | Outbound::BoundDirect(_)));
                    let violations = router.guard.audit(&live, &direct, Instant::now());
                    if !violations.is_empty() { crate::live::publish("guard", "{\"audit\":true}"); }
                    let Ok(flows) = tokio::task::spawn_blocking(crate::process::flows).await else { continue };
                    // Inside the system extension's sandbox the core sees only itself; the app,
                    // which sees this user's programs, sends their sockets instead (`/v1/guard/flows`).
                    let processes = flows.iter().map(|f| f.pid).collect::<std::collections::HashSet<_>>().len();
                    router.guard.note_own_view(processes, Instant::now());
                    let blind = flows.iter().all(|f| f.pid == own);
                    if blind && router.guard.fed_recently(Instant::now()) { continue; }
                    let fake = router.guard.fake_range;
                    if let Ok(elsewhere) = tokio::task::spawn_blocking(move || crate::sysnet::tunnel_addresses_held_elsewhere(fake)).await {
                        router.guard.note_tunnel_addresses_elsewhere(elsewhere);
                    }
                    let carried = crate::live::carried_ports();
                    let leaks = router.guard.sweep(&flows, &carried, own, crate::process::sees_all_processes(), &crate::process::path_of, Instant::now());
                    if !leaks.is_empty() { crate::live::publish("guard", "{\"bypass\":true}"); }
                }
            });
        }
        if self.watches_network() {
            let weak = Arc::downgrade(self);
            self.maintenance.spawn(async move {
                let mut rounds = 0u32;
                loop {
                    let Some(router) = weak.upgrade() else { break; };
                    let changed = router.refresh_network_environment_changed().await;
                    drop(router);
                    // Enhanced mode keeps its own connections on a default route scoped to the
                    // physical interface. Wi-Fi going down takes that route with it, and nothing
                    // puts it back when the network returns: every proxy connection then fails
                    // with "Network is unreachable" until someone asks. Check it after each
                    // change, and every 30 s in case a drop was too short to show as one.
                    rounds = rounds.wrapping_add(1);
                    if changed || rounds.is_multiple_of(15) { repair_pinned_route().await; }
                    // Another VPN may lay its routes over enhanced mode's: take them back every
                    // few seconds, and say who it was.
                    if changed || rounds.is_multiple_of(2) { reclaim_tunnel_routes().await; }
                    tokio::time::sleep(Duration::from_secs(2)).await;
                }
            });
        }
        let weak = Arc::downgrade(self);
        self.maintenance.spawn(async move {
            let mut checked = HashMap::<String, Instant>::new();
            let mut running = std::collections::HashSet::new();
            let mut tasks = tokio::task::JoinSet::new();
            loop {
                while let Some(result) = tasks.try_join_next() {
                    if let Ok(name) = result { running.remove(&name); }
                }
                let Some(router) = weak.upgrade() else { break };
                let needed = router.required_groups();
                checked.retain(|name, _| needed.contains(name));
                for group in router.groups.iter().filter(|g| !matches!(g.kind, GroupKind::Select | GroupKind::Relay | GroupKind::Subnet { .. }) && needed.contains(&g.name)) {
                    if running.contains(&group.name) || checked.get(&group.name).is_some_and(|last| last.elapsed().as_secs() < group.interval_secs) { continue; }
                    let (name, owner) = (group.name.clone(), router.clone());
                    let maintenance = router.maintenance.clone();
                    checked.insert(name.clone(), Instant::now()); running.insert(name.clone());
                    tasks.spawn(async move {
                        maintenance.run(owner.check_group_inner(&name, 4, |_, _| {}, true)).await;
                        name
                    });
                }
                drop(router);
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
        });
    }

    /// Stops background enforcement and sampling without touching existing streams.
    pub(crate) fn retire(&self) { self.maintenance.retire(); }

    /// `subnet` groups and `[Network DNS]` both follow the outgoing network.
    fn watches_network(&self) -> bool {
        self.scripts.scripts.iter().any(|s| s.enabled && s.kind == "event" && s.event_name.as_deref()==Some("network-changed")) || self.groups.iter().any(|g| matches!(g.kind, GroupKind::Subnet { .. })) || crate::dns::resolver().follows_network() || !self.guard.is_empty()
    }

    pub async fn refresh_network_environment(&self) { self.update_network_environment(true).await; }

    /// Reads the network again; true when it is not the one seen before.
    async fn refresh_network_environment_changed(&self) -> bool {
        let before = self.network.read().unwrap().clone();
        self.update_network_environment(true).await;
        *self.network.read().unwrap() != before
    }

    async fn update_network_environment(&self, force: bool) {
        let _singleflight = self.network_refresh.lock().await;
        if !force && self.network_initialized.load(std::sync::atomic::Ordering::Acquire) { return; }
        if !self.watches_network() { self.network_initialized.store(true, std::sync::atomic::Ordering::Release); return; }
        let Ok(mut network) = tokio::task::spawn_blocking(crate::policy::NetworkEnvironment::capture).await else { return };
        // While Wi-Fi renegotiates its link (quality flipping between good and poor) one
        // reading can miss the network name, router or address and look like another network,
        // which would drop every checked exit and close guarded connections. Another network
        // is believed only when a second reading a moment later still shows it.
        let initialized = self.network_initialized.load(std::sync::atomic::Ordering::Acquire);
        if initialized && network.moved_from(&self.network.read().unwrap()) {
            tokio::time::sleep(NETWORK_CONFIRM).await;
            let Ok(again) = tokio::task::spawn_blocking(crate::policy::NetworkEnvironment::capture).await else { return };
            if !again.moved_from(&self.network.read().unwrap()) {
                info!("ignored a momentary network reading on {} ({})", network.interface, network.changes(&self.network.read().unwrap()).join(", "));
            }
            network = again;
        }
        self.set_network_environment(network);
    }

    /// Injection point for platform network notifications and deterministic routing tests.
    pub fn set_network_environment(&self, environment: crate::policy::NetworkEnvironment) {
        let mut network = self.network.write().unwrap();
        if *network != environment {
            let changes = environment.changes(&network);
            info!("outgoing network environment changed on {} ({})", environment.interface, changes.join(", "));
            if self.network_initialized.load(std::sync::atomic::Ordering::Acquire) {
                // On another network this machine's own address may differ, and guarded
                // connections are checked again from scratch. The same network seen again
                // (Wi-Fi roaming, IPv6 temporary addresses) keeps the checked exits and the
                // open connections; only the own address is looked up again.
                if environment.moved_from(&network) { self.guard.invalidate_all(); } else { self.guard.forget_real(); }
            }
            *network = environment;
            self.scripts.fire_event("network-changed", serde_json::json!({"interface":network.interface,"ssid":network.ssid}));
        }
        crate::dns::set_network(&network);
        self.network_initialized.store(true, std::sync::atomic::Ordering::Release);
    }

    /// Carries group selections and health-check results over from the router being
    /// replaced, wherever the same group and option still exist.
    pub fn inherit_state(&self, old: &Router) {
        self.scripts.inherit_overrides(&old.scripts);
        // Copied without `set_mode`/`select_global`: those close guarded connections when the
        // value changes, but this router is not installed yet and starts in rule mode. Whether
        // the reload changed routing is decided afterwards (`reroute_after_reload`).
        *self.mode.write().unwrap() = old.mode();
        // Compare the full canonical proxy definition in memory. It includes server,
        // credentials and transport options; never log these identity strings.
        let unchanged: std::collections::HashSet<String> = self.proxy_defs.iter().filter(|(name, definition)| {
            self.smart_node(name) && old.proxy_defs.iter().any(|(old_name, old_definition)| old_name == name && old_definition.to_line("identity") == definition.to_line("identity"))
        }).map(|(name, _)| name.clone()).collect();
        let quality = old.quality.lock().unwrap().retained(&unchanged);
        *self.quality.lock().unwrap() = quality;
        let same_node = |name: &str| self.proxy_defs.iter().any(|(n, d)| n == name
            && old.proxy_defs.iter().any(|(o, od)| o == name && od.to_line("identity") == d.to_line("identity")));
        self.guard.inherit(&old.guard, &same_node);
        if old.network_initialized.load(std::sync::atomic::Ordering::Acquire) { self.set_network_environment(old.network.read().unwrap().clone()); }
        if let Some(global) = old.global_policy.read().unwrap().clone().filter(|g| self.global_options().contains(g)) {
            *self.global_policy.write().unwrap() = Some(global);
        }
        let old_selected = old.selected.read().unwrap().clone();
        let mut selected = self.selected.write().unwrap();
        for g in self.groups.iter().filter(|g| g.kind != GroupKind::LoadBalance) {
            if let Some(prev) = old_selected.get(&g.name).filter(|p| g.options.contains(p)) {
                selected.insert(g.name.clone(), prev.clone());
            }
        }
        drop(selected);
        if !self.selections_valid() {
            // A carried-over choice formed a loop with the new groups; fall back to defaults.
            let mut selected = self.selected.write().unwrap();
            for g in &self.groups {
                selected.insert(g.name.clone(), g.options[0].clone());
            }
        }
        let old_latency = old.latency.read().unwrap();
        let mut latency = self.latency.write().unwrap();
        for g in &self.groups {
            for o in &g.options {
                if let Some(l) = old_latency.get(o) {
                    latency.insert(o.clone(), l.clone());
                }
            }
        }
    }
}

#[cfg(test)]
impl Router {
    /// Replaces the egress guard's network probe: (node, url) -> exit address.
    pub(crate) fn set_guard_probe(&mut self, probe: crate::guard::ProbeFn) { self.guard.probe = Some(probe); }
}

#[cfg(test)]
mod guard_tests {
    use super::*;
    use crate::rule::Proto;
    use std::sync::atomic::{AtomicUsize, Ordering};

    const CONFIG: &str = "[Proxy]\nGood = trojan, 203.0.113.1, 443, password=x\nOther = trojan, 203.0.113.2, 443, password=x\nBad = trojan, 203.0.113.3, 443, password=x\n\
        [Proxy Group]\nAI = select, Good, Other, Bad\n\
        [Egress Guard]\nchatgpt = domains=\"chatgpt.com,openai.com\", mode=route, policy=AI, expect-ip=\"198.51.100.0/28\"\n\
        [Rule]\nDOMAIN-SUFFIX,chatgpt.com,DIRECT\nFINAL,DIRECT\n";

    /// Good and Other exit inside the range, Bad outside it; DIRECT is this machine.
    fn guarded(exits: impl Fn(&str) -> Result<IpAddr> + Send + Sync + 'static) -> (Router, Arc<AtomicUsize>) {
        let mut router = Router::new(&Config::parse(CONFIG).unwrap()).unwrap();
        let probes = Arc::new(AtomicUsize::new(0));
        let (count, exits) = (probes.clone(), Arc::new(exits));
        router.set_guard_probe(Arc::new(move |node, _url| {
            if node != "DIRECT" { count.fetch_add(1, Ordering::SeqCst); }
            let answer = exits(&node);
            Box::pin(async move { answer })
        }));
        (router, probes)
    }

    fn standard(node: &str) -> Result<IpAddr> {
        Ok(match node { "Good" => "198.51.100.1", "Other" => "198.51.100.2", "Bad" => "203.0.113.200", _ => "192.0.2.50" }.parse().unwrap())
    }

    fn chatgpt() -> Target { Target::new("api.chatgpt.com", 443) }

    #[tokio::test]
    async fn retirement_cancels_guard_checks_waiting_for_a_probe() {
        let started = Arc::new(tokio::sync::Notify::new());
        let release = Arc::new(tokio::sync::Notify::new());
        let dropped = Arc::new(AtomicUsize::new(0));
        struct PendingProbe(Arc<AtomicUsize>);
        impl Drop for PendingProbe {
            fn drop(&mut self) { self.0.fetch_add(1, Ordering::SeqCst); }
        }
        let mut router = Router::new(&Config::parse(&CONFIG.replace("chatgpt", "retirement-probe")).unwrap()).unwrap();
        router.set_guard_probe(Arc::new({
            let (started, release, dropped) = (started.clone(), release.clone(), dropped.clone());
            move |_, _| {
                let (started, release, pending) = (started.clone(), release.clone(), PendingProbe(dropped.clone()));
                Box::pin(async move {
                    let _pending = pending;
                    started.notify_one();
                    release.notified().await;
                    Ok("198.51.100.1".parse().unwrap())
                })
            }
        }));
        let router = Arc::new(router);
        router.spawn_health_checks();
        tokio::time::timeout(Duration::from_secs(1), started.notified()).await.unwrap();
        router.retire();
        // Make the awaited probe ready too: cancellation must win over its result.
        release.notify_waiters();
        tokio::time::timeout(Duration::from_secs(1), async {
            while dropped.load(Ordering::SeqCst) == 0 {
                tokio::task::yield_now().await;
            }
        }).await.unwrap();
        assert!(router.guard.exit(0, "Good").is_none(), "a retired check must not record or publish its result");
    }

    #[tokio::test]
    async fn guarded_traffic_takes_a_verified_node_whatever_the_rules_and_mode_say() {
        let (router, probes) = guarded(standard);
        let d = router.decide(&chatgpt()).await.unwrap();
        assert_eq!((d.rule.as_str(), d.outbound.as_str()), ("GUARD,chatgpt", "Good"), "a DIRECT rule does not apply");
        assert_eq!(probes.load(Ordering::SeqCst), 3, "three samples");
        router.set_mode(Mode::Direct);
        assert_eq!(router.decide(&chatgpt()).await.unwrap().outbound, "Good", "direct mode does not apply either");
        router.set_mode(Mode::Global);
        assert_eq!(router.decide(&chatgpt()).await.unwrap().outbound, "Good");
        assert_eq!(probes.load(Ordering::SeqCst), 3, "a fresh result is reused");
        assert_eq!(router.decide(&Target::new("example.com", 443)).await.unwrap().rule, "GLOBAL-MODE", "unguarded traffic is untouched");
    }

    #[tokio::test]
    async fn an_address_carrying_a_guarded_name_is_guarded() {
        let (router, _) = guarded(standard);
        let mut ctx = ConnInfo::new(Proto::Tcp, None, None, 443);
        ctx.sniffed_domain = Some("ab.chatgpt.com".into());
        let d = router.decide_with(&Target::new("104.18.32.47", 443), &ctx).await.unwrap();
        assert_eq!((d.rule.as_str(), d.outbound.as_str()), ("GUARD,chatgpt", "Good"), "its own DoH or a cached answer does not escape");
        let plain = ConnInfo::new(Proto::Tcp, None, None, 443);
        assert_ne!(router.decide_with(&Target::new("104.18.32.47", 443), &plain).await.unwrap().rule, "GUARD,chatgpt");
        // A domain whose connection names another service is that service's.
        let d = router.decide_with(&Target::new("cdn.example.org", 443), &ctx).await.unwrap();
        assert_eq!(d.rule, "GUARD,chatgpt", "the name inside wins over the name asked for");
    }

    #[tokio::test]
    async fn a_mismatched_selection_falls_back_to_a_verified_node_or_is_rejected() {
        let (router, _) = guarded(standard);
        assert_eq!(router.decide(&chatgpt()).await.unwrap().outbound, "Good");
        router.select("AI", "Bad").unwrap();
        let d = router.decide(&chatgpt()).await.unwrap();
        assert_eq!(d.outbound, "Good", "another node of the guard's policy already verified");
        let (router, _) = guarded(standard);
        router.select("AI", "Bad").unwrap();
        let d = router.decide(&chatgpt()).await.unwrap();
        assert_eq!(d.outbound, "REJECT", "nothing verified yet: rejected, never sent through Bad");
        assert!(d.notes[0].detail.as_deref().unwrap().contains("outside 198.51.100.0/28"), "{:?}", d.notes);
        assert_eq!(router.guard().exit(0, "Bad").unwrap().state, crate::guard::State::Mismatch);
    }

    #[tokio::test]
    async fn leaking_rotating_and_unanswered_exits_are_rejected() {
        // A node that exits from this machine's own address (say, a misconfigured local relay).
        let (router, _) = guarded(|_| Ok("192.0.2.50".parse().unwrap()));
        assert_eq!(router.decide(&chatgpt()).await.unwrap().outbound, "REJECT");
        assert_eq!(router.guard().exit(0, "Good").unwrap().state, crate::guard::State::Leak);

        let turn = AtomicUsize::new(0);
        let (router, _) = guarded(move |node| if node == "DIRECT" { standard(node) } else {
            Ok(if turn.fetch_add(1, Ordering::SeqCst).is_multiple_of(2) { "198.51.100.1" } else { "198.51.100.3" }.parse().unwrap())
        });
        assert_eq!(router.decide(&chatgpt()).await.unwrap().outbound, "REJECT", "both inside the range, but rotating");
        assert_eq!(router.guard().exit(0, "Good").unwrap().state, crate::guard::State::Unstable);

        let (router, _) = guarded(|node| if node == "DIRECT" { standard(node) } else { Err(anyhow!("connection refused")) });
        let d = router.decide(&chatgpt()).await.unwrap();
        assert_eq!(d.outbound, "REJECT");
        assert_eq!(router.guard().exit(0, "Good").unwrap().state, crate::guard::State::Failed);
        assert!(d.notes[0].detail.as_deref().unwrap().contains("could not check"));
    }

    #[tokio::test]
    async fn guarded_udp_icmp_and_ipv6_are_blocked() {
        let (router, probes) = guarded(standard);
        for proto in [Proto::Udp, Proto::Quic, Proto::Icmp] {
            let d = router.decide_with(&chatgpt(), &ConnInfo::new(proto, None, None, 0)).await.unwrap();
            assert_eq!(d.outbound, "REJECT", "{proto:?}");
        }
        assert!(router.route_udp_decision_with(&chatgpt(), &ConnInfo::new(Proto::Quic, None, None, 0)).await.unwrap().is_none());
        assert_eq!(probes.load(Ordering::SeqCst), 0, "rejected before any check");
        assert!(!router.guard().config.defs[0].udp);
    }

    #[tokio::test]
    async fn retries_stay_on_verified_nodes_and_failures_bring_the_check_forward() {
        let (router, _) = guarded(standard);
        assert_eq!(router.decide(&chatgpt()).await.unwrap().outbound, "Good");
        assert!(router.guard().allows(0, "Good"));
        assert!(!router.guard().allows(0, "Other"), "never checked, so never a retry candidate");
        router.guard().mark_stale(0, "Good");
        assert!(router.guard().allows(0, "Good") && router.guard().wants_refresh(0, "Good"));
    }

    #[tokio::test]
    async fn every_connection_of_a_guarded_app_is_guarded_whatever_its_domain() {
        let root = std::env::temp_dir().join(format!("sluice-guard-app-{}", std::process::id()));
        let bin = root.join("Chat.app/Contents/Frameworks/Chat Helper.app/Contents/MacOS");
        std::fs::create_dir_all(&bin).unwrap();
        let mut info = plist::Dictionary::new();
        info.insert("CFBundleIdentifier".into(), "com.example.chat".into());
        plist::Value::Dictionary(info).to_file_xml(root.join("Chat.app/Contents/Info.plist")).unwrap();
        let text = CONFIG.replace("chatgpt = domains=\"chatgpt.com,openai.com\"", "chatgpt = apps=com.example.chat");
        let mut router = Router::new(&Config::parse(&text).unwrap()).unwrap();
        router.set_guard_probe(Arc::new(|node, _| { let a = standard(&node); Box::pin(async move { a }) }));
        let helper = crate::process::Owner { pid: 7, name: "Chat Helper".into(), path: Some(bin.join("Chat Helper").to_string_lossy().into()) };
        let ctx = ConnInfo::new(Proto::Tcp, Some("127.0.0.1:50000".parse().unwrap()), Some(6152), 6152).with_owner(helper);
        let d = router.decide_with(&Target::new("telemetry.example", 443), &ctx).await.unwrap();
        assert_eq!((d.rule.as_str(), d.outbound.as_str()), ("GUARD,chatgpt", "Good"));
        let other = crate::process::Owner { pid: 8, name: "curl".into(), path: Some("/usr/bin/curl".into()) };
        let ctx = ConnInfo::new(Proto::Tcp, Some("127.0.0.1:50001".parse().unwrap()), Some(6152), 6152).with_owner(other);
        assert_eq!(router.decide_with(&Target::new("telemetry.example", 443), &ctx).await.unwrap().outbound, "DIRECT");
        std::fs::remove_dir_all(root).ok();
    }

    #[tokio::test]
    async fn process_bundle_rules_route_every_process_of_an_app() {
        let root = std::env::temp_dir().join(format!("sluice-bundle-rule-{}", std::process::id()));
        let bin = root.join("Meet.app/Contents/Frameworks/Meet Helper.app/Contents/MacOS");
        std::fs::create_dir_all(&bin).unwrap();
        let mut info = plist::Dictionary::new();
        info.insert("CFBundleIdentifier".into(), "com.example.Meet".into());
        plist::Value::Dictionary(info).to_file_xml(root.join("Meet.app/Contents/Info.plist")).unwrap();
        let router = Router::new(&Config::parse("[Proxy]\nHK = trojan, 203.0.113.9, 8443, password=x\n[Rule]\nPROCESS-BUNDLE,com.example.meet,DIRECT\nFINAL,HK\n").unwrap()).unwrap();
        let helper = crate::process::Owner { pid: 9, name: "Meet Helper".into(), path: Some(bin.join("Meet Helper").to_string_lossy().into()) };
        let ctx = ConnInfo::new(Proto::Tcp, Some("127.0.0.1:50002".parse().unwrap()), Some(6152), 6152).with_owner(helper);
        assert_eq!(router.decide_with(&Target::new("media.example", 443), &ctx).await.unwrap().outbound, "DIRECT", "a helper of the app matches");
        let other = crate::process::Owner { pid: 10, name: "curl".into(), path: Some("/usr/bin/curl".into()) };
        let ctx = ConnInfo::new(Proto::Tcp, Some("127.0.0.1:50003".parse().unwrap()), Some(6152), 6152).with_owner(other);
        assert_eq!(router.decide_with(&Target::new("media.example", 443), &ctx).await.unwrap().outbound, "HK");
        std::fs::remove_dir_all(root).ok();
    }

    #[tokio::test]
    async fn strict_mode_refuses_apps_own_encrypted_dns_but_not_sluices() {
        let (router, _) = guarded(standard);
        let client = || ConnInfo::new(Proto::Tcp, Some("127.0.0.1:50000".parse().unwrap()), Some(6152), 6152).with_process("Chrome");
        let d = router.decide_with(&Target::new("dns.google", 443), &client()).await.unwrap();
        assert_eq!((d.rule.as_str(), d.outbound.as_str()), ("GUARD-DNS", "REJECT"));
        assert_eq!(router.decide_with(&Target::new("1.1.1.1", 853), &client()).await.unwrap().outbound, "REJECT");
        assert_eq!(router.decide(&Target::new("dns.google", 443)).await.unwrap().outbound, "DIRECT", "Sluice's own lookups have no client");
        let relaxed = CONFIG.replace("[Egress Guard]\n", "[Egress Guard]\nstrict = false\n");
        let router = Router::new(&Config::parse(&relaxed).unwrap()).unwrap();
        assert_eq!(router.decide_with(&Target::new("dns.google", 443), &client()).await.unwrap().outbound, "DIRECT", "only strict mode");
    }

    const WATCH: &str = "[Proxy]\nGood = trojan, 203.0.113.1, 443, password=x\nBad = trojan, 203.0.113.3, 443, password=x\n\
        [Proxy Group]\nAI = select, Good, Bad, DIRECT\n\
        [Egress Guard]\nchatgpt = domains=chatgpt.com, expect-ip=198.51.100.0/28\n\
        [Rule]\nDOMAIN-SUFFIX,chatgpt.com,AI\nFINAL,DIRECT\n";

    fn watching() -> Router {
        let mut router = Router::new(&Config::parse(WATCH).unwrap()).unwrap();
        router.set_guard_probe(Arc::new(|node, _| { let a = standard(&node); Box::pin(async move { a }) }));
        router
    }

    #[tokio::test]
    async fn manual_checks_follow_watch_rules_and_preserve_the_selected_node() {
        let router = watching();
        assert!(router.guard_def_nodes(0).is_empty(), "watch mode has no fixed policy");
        assert_eq!(router.guard_check_nodes(0).await, ["Good"]);
        router.select("AI", "Bad").unwrap();
        assert_eq!(router.guard_check_nodes(0).await, ["Bad"]);
        router.select("AI", "DIRECT").unwrap();
        assert!(router.guard_check_nodes(0).await.is_empty(), "direct traffic has no proxy exit to verify");
        assert_eq!(router.resolve("AI").unwrap(), "DIRECT");
        let (route, _) = guarded(standard);
        assert_eq!(route.guard_check_nodes(0).await, route.guard_def_nodes(0));
    }

    #[tokio::test]
    async fn watch_mode_keeps_the_rules_path_and_only_lets_a_verified_exit_through() {
        let router = watching();
        let d = router.decide(&chatgpt()).await.unwrap();
        assert_eq!((d.rule.as_str(), d.outbound.as_str()), ("DOMAIN-SUFFIX,chatgpt.com", "Good"), "the rule's own path");
        assert_eq!(d.guard, Some(0));
        router.select("AI", "Bad").unwrap();
        let d = router.decide(&chatgpt()).await.unwrap();
        assert_eq!(d.outbound, "REJECT", "Good is verified, but watch mode never switches nodes");
        assert_eq!(d.rule, "GUARD,chatgpt");
        let status: serde_json::Value = serde_json::from_str(&router.guard().status_json(&|p| router.guard_policy_nodes(p))).unwrap();
        let block = &status["guards"][0]["recent"][0];
        assert_eq!((block["target"].as_str(), block["node"].as_str(), block["ips"][0].as_str()), (Some("api.chatgpt.com:443"), Some("Bad"), Some("203.0.113.200")),
                   "the card shows what was refused, through which node and its exit");
        let logged = router.decide_logged(&chatgpt(), &ConnInfo::default()).await.unwrap();
        let status: serde_json::Value = serde_json::from_str(&router.guard().status_json(&|p| router.guard_policy_nodes(p))).unwrap();
        assert_eq!(status["guards"][0]["recent"][0]["request_id"].as_u64(), Some(logged.record), "a block links to its request record");
        assert!(status["guards"][0]["recent"][1]["request_id"].is_null(), "an unlogged decision has no record");
        router.select("AI", "DIRECT").unwrap();
        let d = router.decide(&chatgpt()).await.unwrap();
        assert_eq!(d.outbound, "REJECT");
        assert!(d.notes[0].detail.as_deref().unwrap().contains("sends it directly"), "{:?}", d.notes);
        router.select("AI", "Good").unwrap();
        router.set_mode(Mode::Direct);
        assert_eq!(router.decide(&chatgpt()).await.unwrap().outbound, "REJECT", "direct mode is caught, not rerouted");
        router.set_mode(Mode::Global);
        router.select_global("Good").unwrap();
        assert_eq!(router.decide(&chatgpt()).await.unwrap().outbound, "Good", "global mode's own node, verified");
        router.set_mode(Mode::Rule);
        assert_eq!(router.decide(&Target::new("example.com", 443)).await.unwrap().outbound, "DIRECT", "others untouched");
    }

    #[tokio::test]
    async fn route_mode_uses_its_own_exit_nodes_in_order_groups_and_single_nodes_alike() {
        // Bad first (rejected after its check), then the group whose current choice is Good.
        let text = CONFIG.replace("mode=route, policy=AI", "mode=route, nodes=\"Bad,AI\"");
        let mut router = Router::new(&Config::parse(&text).unwrap()).unwrap();
        router.set_guard_probe(Arc::new(|node, _| { let a = standard(&node); Box::pin(async move { a }) }));
        assert_eq!(router.guard().config.defs[0].nodes, ["Bad", "AI"]);
        assert_eq!(router.guard_route_nodes(0, &chatgpt()).iter().map(|(n, _)| n.as_str()).collect::<Vec<_>>(), ["Bad", "Good", "Other"]);
        let mut checked = router.guard_def_nodes(0);
        checked.sort();
        assert_eq!(checked, ["Bad", "Good", "Other"], "\"check now\" covers a route-mode guard's own exit nodes");
        // Good gets checked by the first decision's fallback only once it is verified; check it.
        router.guard().verify(&router, 0, "Good").await;
        let d = router.decide(&chatgpt()).await.unwrap();
        assert_eq!((d.outbound.as_str(), d.policy.as_str()), ("Good", "AI"), "the first verified candidate, under its group");
        for bad in ["mode=route, nodes=\"Missing\"", "mode=route, nodes=\"DIRECT\"", "nodes=\"Good\""] {
            let text = CONFIG.replace("mode=route, policy=AI", bad);
            assert!(Config::parse(&text).and_then(|c| Router::new(&c)).is_err(), "{bad}");
        }
    }

    #[tokio::test]
    async fn switching_nodes_or_modes_closes_guarded_connections_so_they_are_checked_again() {
        let (router, _) = guarded(standard);
        let open = |target: &str| crate::live::register(crate::live::ConnMeta {
            network: "TCP", target: target.into(), src: None, rule: "GUARD,chatgpt".into(), policy: "AI".into(),
            chain: vec![], outbound: "Good".into(), process: None, client: Default::default(), traffic: Default::default(), guard: target.contains("chatgpt").then(|| "chatgpt".into()), name: None, lookup: None
        });
        let guarded_conn = open("reroute.chatgpt.com:443");
        let other = open("reroute-other.example:443");
        router.select("AI", "Other").unwrap();
        assert!(guarded_conn.is_closed(), "an old Codex conversation must not keep using the previous node");
        assert!(!other.is_closed(), "unguarded traffic is left alone");
        let again = open("reroute2.chatgpt.com:443");
        router.set_mode(Mode::Global);
        assert!(again.is_closed());
        crate::live::unregister(other.id); crate::live::unregister(guarded_conn.id); crate::live::unregister(again.id);
    }

    #[tokio::test]
    async fn a_dual_stack_node_is_told_apart_and_an_exit_family_checks_it_over_that_family() {
        // The node's server has both: it picks IPv6 when handed a name, IPv4 when told to.
        let dual: crate::guard::ProbeFn = Arc::new(|node, url| {
            let ip: IpAddr = if node == "DIRECT" { "192.0.2.50" } else if url.ends_with("#ipv4") { "198.51.100.1" } else { "2001:db8::9" }.parse().unwrap();
            Box::pin(async move { Ok(ip) })
        });
        let mut any = Router::new(&Config::parse(CONFIG).unwrap()).unwrap();
        any.set_guard_probe(dual.clone());
        any.guard().verify(&any, 0, "Good").await;
        assert!(!any.guard().allows(0, "Good"), "the node leaves over IPv6, outside the allowed IPv4");
        let exit = any.guard().exit(0, "Good").unwrap();
        assert!(crate::guard::dual_stack(&any.guard().config.defs[0], &exit), "told apart from a wrong node");
        assert!(any.guard_reason(0, "Good").contains("both IPv4 and IPv6"));
        let v4 = CONFIG.replace("expect-ip=\"198.51.100.0/28\"", "expect-ip=\"198.51.100.0/28\", exit-family=ipv4");
        let mut family = Router::new(&Config::parse(&v4).unwrap()).unwrap();
        family.set_guard_probe(dual);
        family.guard().verify(&family, 0, "Good").await;
        assert!(family.guard().allows(0, "Good"), "checked over IPv4, the way its connections go");
        assert!(family.guard().status_json(&|_| vec!["Good".into()]).contains("\"exit_family\":\"ipv4\""));
        // HTTP/MITM and rule-set downloads open a decided outbound later; they must keep
        // the guard's family instead of letting the node pick (`connect_decided`).
        let d = family.decide(&Target::new("chatgpt.com", 443)).await.unwrap();
        assert!(d.guard.is_some());
        assert_eq!(family.exit_family(&d), crate::guard::ExitFamily::V4);
        let plain = family.decide(&Target::new("unguarded.example", 443)).await.unwrap();
        assert_eq!(family.exit_family(&plain), crate::guard::ExitFamily::Any);
    }

    #[test]
    fn removing_a_guard_keeps_its_open_connections_while_a_new_guard_reroutes() {
        let two = CONFIG.replace("[Rule]", "claude = domains=\"claude.ai\", mode=route, policy=AI, expect-ip=\"198.51.100.0/28\"\n[Rule]");
        let base = Router::new(&Config::parse(&two).unwrap()).unwrap();
        let open = |target: &str, guard: Option<&str>| crate::live::register(crate::live::ConnMeta {
            network: "TCP", target: target.into(), src: None, rule: "FINAL".into(), policy: "AI".into(),
            chain: vec![], outbound: "Good".into(), process: None, client: Default::default(), traffic: Default::default(), guard: guard.map(Into::into), name: None, lookup: None
        });
        let chat = open("removed.chatgpt.com:443", Some("chatgpt"));
        let claude = open("kept.claude.ai:443", Some("claude"));
        let without_chatgpt = two.replace("chatgpt = domains=\"chatgpt.com,openai.com\", mode=route, policy=AI, expect-ip=\"198.51.100.0/28\"\n", "");
        let removed = Router::new(&Config::parse(&without_chatgpt).unwrap()).unwrap();
        removed.reroute_after_reload(&base);
        assert!(!chat.is_closed(), "a conversation whose guard was removed keeps running");
        assert!(!claude.is_closed(), "an unchanged guard's connections are left alone");
        let plain = open("newly.example.org:443", None);
        let added = Router::new(&Config::parse(&without_chatgpt.replace("[Rule]", "example = domains=\"example.org\", mode=route, policy=AI, expect-ip=\"198.51.100.0/28\"\n[Rule]")).unwrap()).unwrap();
        added.reroute_after_reload(&removed);
        assert!(plain.is_closed(), "a connection a new guard covers reconnects to be guarded");
        assert!(!claude.is_closed());
        let changed = Router::new(&Config::parse(&without_chatgpt.replace("claude.ai\", mode=route, policy=AI, expect-ip=\"198.51.100.0/28", "claude.ai\", mode=route, policy=AI, expect-ip=\"198.51.100.0/29")).unwrap()).unwrap();
        changed.reroute_after_reload(&removed);
        assert!(claude.is_closed(), "a guard whose allowed exits changed checks its connections again");
        for c in [chat, claude, plain] { crate::live::unregister(c.id); }
    }

    #[test]
    fn toggling_guard_switches_keeps_guarded_connections_while_routing_changes_reroute_them() {
        let base = Router::new(&Config::parse(CONFIG).unwrap()).unwrap();
        let switches = CONFIG.replace("[Egress Guard]\n", "[Egress Guard]\nstrict = false\nkill-switch = false\nlocal-dns = false\n");
        assert!(Router::new(&Config::parse(&switches).unwrap()).unwrap().routes_like(&base), "switches only: no interruption");
        let exits = CONFIG.replace("198.51.100.0/28", "198.51.100.0/29");
        assert!(!Router::new(&Config::parse(&exits).unwrap()).unwrap().routes_like(&base), "other allowed exits: check again");
        let rules = CONFIG.replace("FINAL,DIRECT", "DOMAIN,x.test,REJECT\nFINAL,DIRECT");
        assert!(!Router::new(&Config::parse(&rules).unwrap()).unwrap().routes_like(&base));
        let moved = Router::new(&Config::parse(CONFIG).unwrap()).unwrap();
        moved.select("AI", "Other").unwrap();
        assert!(!moved.routes_like(&base), "a different selection is a different path");
    }

    #[test]
    fn changing_only_a_rule_policy_reroutes_guarded_connections() {
        let before = Router::new(&Config::parse(CONFIG).unwrap()).unwrap();
        let after = Router::new(&Config::parse(&CONFIG.replace("FINAL,DIRECT", "FINAL,AI")).unwrap()).unwrap();
        assert!(!after.routes_like(&before));
        let connection = crate::live::register(crate::live::ConnMeta {
            network: "TCP", target: "policy-reload.chatgpt.com:443".into(), src: None,
            rule: "FINAL".into(), policy: "AI".into(), chain: vec![], outbound: "Good".into(),
            process: None, client: Default::default(), traffic: Default::default(),
            guard: Some("chatgpt".into()), name: None, lookup: None,
        });
        after.reroute_after_reload(&before);
        assert!(connection.is_closed());
        crate::live::unregister(connection.id);
    }

    #[test]
    fn switches_parse_and_watch_mode_needs_no_policy() {
        let text = WATCH.replace("[Egress Guard]\n", "[Egress Guard]\nlocal-dns = false\nblock-encrypted-dns = false\nkill-switch = false\n");
        let cfg = Config::parse(&text).unwrap();
        assert!(!cfg.guard.local_dns && !cfg.guard.block_encrypted_dns && !cfg.guard.kill_switch);
        assert!(!cfg.guard.defs[0].route && cfg.guard.defs[0].policy.is_empty());
        assert!(Router::new(&cfg).is_ok());
        let route_without_policy = WATCH.replace("expect-ip=198.51.100.0/28", "mode=route, expect-ip=198.51.100.0/28");
        assert!(Config::parse(&route_without_policy).is_err());
        let route_via_direct = WATCH.replace("expect-ip=198.51.100.0/28", "mode=route, policy=AI, expect-ip=198.51.100.0/28");
        assert!(Router::new(&Config::parse(&route_via_direct).unwrap()).is_err(), "route mode refuses a group that can go direct");
    }

    #[tokio::test]
    async fn encrypted_dns_blocking_has_its_own_switch() {
        let text = CONFIG.replace("[Egress Guard]\n", "[Egress Guard]\nblock-encrypted-dns = false\n");
        let router = Router::new(&Config::parse(&text).unwrap()).unwrap();
        let ctx = ConnInfo::new(Proto::Tcp, Some("127.0.0.1:50000".parse().unwrap()), Some(6152), 6152).with_process("Chrome");
        assert_eq!(router.decide_with(&Target::new("dns.google", 443), &ctx).await.unwrap().outbound, "DIRECT");
    }

    #[test]
    fn a_guard_policy_that_can_reach_direct_does_not_load() {
        for (group, expected) in [("AI = select, Good, DIRECT", "connects directly"), ("AI = select, REJECT", "has no proxy node")] {
            let text = format!("[Proxy]\nGood = trojan, 203.0.113.1, 443, password=x\n[Proxy Group]\n{group}\n[Egress Guard]\nc = domains=chatgpt.com, mode=route, policy=AI, expect-ip=198.51.100.1\n[Rule]\nFINAL,DIRECT\n");
            let error = Router::new(&Config::parse(&text).unwrap()).err().unwrap().to_string();
            assert!(error.contains(expected), "{error}");
        }
        let text = "[Egress Guard]\nc = domains=chatgpt.com, policy=Missing, expect-ip=198.51.100.1\n[Rule]\nFINAL,DIRECT\n";
        assert!(Router::new(&Config::parse(text).unwrap()).is_err());
    }
}

/// A site reachable without a proxy, for testing DIRECT in a manual group. Also the app's
/// name for "test DIRECT": `test_node` then races `DIRECT_PROBE_SITES`.
pub(crate) const DIRECT_PROBE_URL: &str = "http://captive.apple.com/hotspot-detect.html";
/// Connectivity checks with nearby servers in different regions: Apple's answers fast where
/// its servers are close; inside mainland China it resolves overseas (0.5–1 s), where the MIUI
/// check answers in tens of milliseconds.
const DIRECT_PROBE_SITES: [&str; 2] = [DIRECT_PROBE_URL, "http://connect.rom.miui.com/generate_204"];

/// The URL an option of `kind` is tested against. In a manual (select) group DIRECT is only an
/// alternative the user picks; with the default test URL (gstatic, which needs the proxy) it
/// would always "fail", so it is tested against a site any direct connection reaches instead.
/// A URL the user set on the group is kept. Automatic groups keep their URL for every option, so
/// DIRECT is only chosen when it really reaches what the group is for.
pub(crate) fn option_probe_url(kind: &GroupKind, option: &str, group_url: &str) -> String {
    if matches!(kind, GroupKind::Select) && option.eq_ignore_ascii_case("DIRECT") && group_url == crate::config::DEFAULT_TEST_URL {
        DIRECT_PROBE_URL.to_string()
    } else {
        group_url.to_string()
    }
}

#[cfg(test)]
mod tests {
    /// A node's `interface=` and `block-quic=true` survive the profile round trip; the node's
    /// own connections resolve the interface first (a missing one fails instead of leaving
    /// by the usual egress), and QUIC through a `block-quic` node fails at once.
    #[tokio::test]
    async fn node_interface_and_block_quic() {
        let line = "Pinned = ss, proxy.example, 8388, encrypt-method=aes-128-gcm, password=pw, interface=sluice-none0, dns-follow-interface=true, block-quic=true";
        let (_, def) = crate::config::parse_proxy(line).unwrap();
        let egress = def.egress().unwrap();
        assert_eq!((egress.interface.interface.as_str(), egress.interface.dns_follow_interface, egress.block_quic), ("sluice-none0", true, true));
        let again = def.to_line("Pinned");
        assert_eq!(crate::config::parse_proxy(&again).unwrap().1.to_line("Pinned"), again);
        assert!(crate::config::parse_proxy("X = ss, p.example, 1, encrypt-method=aes-128-gcm, password=pw, block-quic=maybe").is_err());
        assert!(crate::config::parse_proxy("X = ss, p.example, 1, encrypt-method=aes-128-gcm, password=pw, allow-other-interface=true").is_err());
        let (_, plain) = crate::config::parse_proxy("Plain = ss, p.example, 1, encrypt-method=aes-128-gcm, password=pw").unwrap();
        assert!(plain.egress().is_none());

        let cfg = Config::parse(&format!("[Proxy]\n{line}\nQuic = ss, proxy.example, 8388, encrypt-method=aes-128-gcm, password=pw, block-quic=true\n[Rule]\nFINAL,Pinned\n")).unwrap();
        let router = Router::new(&cfg).unwrap();
        let web = Target::new("example.com", 443);
        let error = router.open("Pinned", &web).await.err().unwrap();
        assert!(format!("{error:#}").contains("interface sluice-none0 is not available"), "{error:#}");
        let quic = router.open_udp("Quic", &web).await.err().unwrap();
        assert!(quic.to_string().contains("QUIC blocked"), "{quic}");
        // Other UDP still goes through the node.
        if let Err(other) = router.open_udp("Quic", &Target::new("127.0.0.1", 53)).await {
            assert!(!other.to_string().contains("QUIC blocked"), "{other}");
        }
    }

    #[test]
    fn direct_in_a_manual_group_is_tested_against_a_directly_reachable_site() {
        let group = crate::config::DEFAULT_TEST_URL;
        assert_eq!(super::option_probe_url(&GroupKind::Select, "DIRECT", group), super::DIRECT_PROBE_URL);
        assert_eq!(super::option_probe_url(&GroupKind::Select, "Proxy", group), group);
        assert_eq!(super::option_probe_url(&GroupKind::UrlTest { tolerance_ms: 50 }, "DIRECT", group), group);
        // A URL the user set on the group is respected.
        assert_eq!(super::option_probe_url(&GroupKind::Select, "DIRECT", "http://intranet/check"), "http://intranet/check");
        // A single DIRECT test aims where the group test does.
        let r = router("[Proxy Group]\nG = select, Proxy, DIRECT\nProxy = select, DIRECT\n[Rule]\nFINAL,G\n");
        assert_eq!(r.test_url("DIRECT"), super::DIRECT_PROBE_URL);
        // DIRECT outside every group still goes to a directly reachable site, and a
        // group's own URL wins over it (the app no longer overrides this).
        let r = router("[Proxy Group]\nG = select, REJECT\n[Rule]\nFINAL,G\n");
        assert_eq!(r.test_url("DIRECT"), super::DIRECT_PROBE_URL);
        let r = router("[Proxy Group]\nG = select, DIRECT, url=http://127.0.0.1:9/check\n[Rule]\nFINAL,G\n");
        assert_eq!(r.test_url("DIRECT"), "http://127.0.0.1:9/check");
    }

    use super::*;
    use crate::rule::Proto;

    /// A dispatched connection records how long the rules and the connect took, and
    /// notes the rule, a failed node and the retry that succeeded.
    #[tokio::test]
    async fn dispatch_records_timing_and_notes_including_a_failed_attempt() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let cfg = Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
        let router = Router::new(&cfg).unwrap();
        let ok = Target::new("127.0.0.1", port);
        let accept = tokio::spawn(async move { listener.accept().await.unwrap() });
        let stream = router.dispatch_with(&ok, &ConnInfo::new(Proto::Tcp, None, None, 0).with_process("timing-test")).await.unwrap();
        assert!(stream.is_some());
        accept.await.unwrap();
        let record = crate::conns::recent().into_iter().rev().find(|c| c.target == ok.to_string() && c.process.as_deref() == Some("timing-test")).unwrap();
        assert!(record.timing.rule_ms.is_some() && record.timing.connect_ms.is_some());
        let kinds: Vec<_> = record.notes.iter().map(|n| n.kind).collect();
        assert_eq!(kinds, ["rule", "connected"]);
        assert_eq!(record.notes[0].detail.as_deref(), Some("FINAL"));
        assert_eq!(record.notes[1].node.as_deref(), Some("DIRECT"));

        let dead = Target::new("dead-node.test", 443);
        let cfg = Config::parse("[Proxy]\nDead = socks5, 127.0.0.1, 9\n[Rule]\nFINAL,Dead\n").unwrap();
        let router = Router::new(&cfg).unwrap();
        assert!(router.dispatch_with(&dead, &ConnInfo::new(Proto::Tcp, None, None, 0).with_process("timing-test")).await.is_err());
        let record = crate::conns::recent().into_iter().rev().find(|c| c.target == dead.to_string()).unwrap();
        let failed = record.notes.iter().find(|n| n.kind == "failed").expect("the failed attempt is noted");
        assert_eq!(failed.node.as_deref(), Some("Dead"));
        assert!(failed.detail.is_some());
        assert_ne!(record.traffic.ended_ms.load(std::sync::atomic::Ordering::Relaxed), 0, "a failed connection has ended");
    }

    /// Sluice's own requests are marked internal, and each record says where the
    /// connection went: the node's server for a proxy, the target for DIRECT.
    #[tokio::test]
    async fn records_mark_internal_requests_and_their_remote() {
        let cfg = Config::parse("[Proxy]\nHK = trojan, 203.0.113.9, 8443, password=x\n[Rule]\nDOMAIN,direct.test,DIRECT\nFINAL,HK\n").unwrap();
        let router = Router::new(&cfg).unwrap();
        let proxied = Target::new("remote-test.example", 443);
        router.decide_logged(&proxied, &ConnInfo::default()).await.unwrap();
        let direct = Target::new("direct.test", 80);
        router.decide_logged(&direct, &ConnInfo::new(Proto::Tcp, None, None, 0).with_process("curl")).await.unwrap();
        let recent = crate::conns::recent();
        let p = recent.iter().rev().find(|c| c.target == proxied.to_string()).unwrap();
        assert!(p.client.internal && p.client.pid.is_none());
        assert_eq!(p.remote.address.as_deref(), Some("203.0.113.9:8443"));
        let d = recent.iter().rev().find(|c| c.target == direct.to_string()).unwrap();
        assert!(!d.client.internal, "a request with a known process is not internal");
        assert_eq!(d.remote.address.as_deref(), Some("direct.test:80"));
        assert_eq!(d.traffic.ended_ms.load(std::sync::atomic::Ordering::Relaxed), 0, "a decision alone has not ended");
        assert!(!p.client.hidden_owner && !d.client.hidden_owner);
        // A local client nobody owns as far as this core can see: another user's process.
        let hidden = Target::new("hidden-owner.test", 443);
        let src: std::net::SocketAddr = "127.0.0.1:1".parse().unwrap();
        router.decide_logged(&hidden, &ConnInfo::new(Proto::Tcp, Some(src), Some(6152), 6152)).await.unwrap();
        let h = crate::conns::recent().into_iter().rev().find(|c| c.target == hidden.to_string()).unwrap();
        assert_eq!(h.client.hidden_owner, !crate::process::sees_all_processes(), "flagged when the core runs as the user");
    }

    fn router(text: &str) -> Router {
        Router::new(&Config::parse(text).unwrap()).unwrap()
    }

    /// K01-03: a Trojan server that accepts TCP and never answers TLS must not hold a UDP
    /// flow's setup forever; the one setup deadline ends it and the peer sees the close.
    #[tokio::test(start_paused = true)]
    async fn udp_setup_through_a_silent_tls_peer_ends_at_the_setup_deadline() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let peer = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            // Take whatever the client sends (its ClientHello) and never answer.
            let mut sink = Vec::new();
            let _ = stream.read_to_end(&mut sink).await;
        });
        let r = router(&format!("[Proxy]\nSilent = trojan, 127.0.0.1, {port}, password=fixture, sni=silent.test\n[Rule]\nFINAL,Silent\n"));
        let started = tokio::time::Instant::now();
        let error = r.open_udp("Silent", &Target::new("dns.test", 53)).await.err().expect("setup must fail, not hang");
        assert!(format!("{error:#}").contains("timed out"), "{error:#}");
        assert!(started.elapsed() >= OPEN_TIMEOUT, "ended by the setup deadline");
        // The abandoned setup dropped its socket: the peer's read ends.
        tokio::time::timeout(Duration::from_secs(5), peer).await.expect("peer sees the close").unwrap();
    }

    #[tokio::test]
    async fn port_hopping_prefix_builds_independent_vless_associations_per_port() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let peer = tokio::spawn(async move {
            for expected in [8443u16, 9443] {
                let (mut wire, _) = listener.accept().await.unwrap();
                let mut head = [0; 19];
                wire.read_exact(&mut head).await.unwrap();
                assert_eq!(head[18], 3, "VLESS XUDP command");
                wire.write_all(&[0, 0]).await.unwrap();
                let meta_length = wire.read_u16().await.unwrap() as usize;
                let mut metadata = vec![0; meta_length];
                wire.read_exact(&mut metadata).await.unwrap();
                assert_eq!(u16::from_be_bytes([metadata[5], metadata[6]]), expected);
                let size = wire.read_u16().await.unwrap() as usize;
                let mut payload = vec![0; size];
                wire.read_exact(&mut payload).await.unwrap();
                wire.write_all(&crate::udp::xudp_frame(false, &Target::new("127.0.0.1", expected), &payload).unwrap()).await.unwrap();
            }
        });
        let router = router(&format!("[Proxy]\nPrefix=vless,127.0.0.1,{port},uuid=01010101-0101-0101-0101-010101010101\n[Rule]\nFINAL,DIRECT\n"));
        let mut pipe = router.hopping_udp_prefix(&["Prefix".into()]).unwrap();
        for port in [8443, 9443] {
            pipe.tx.send(crate::udp::Packet { addr: Target::new("127.0.0.1", port), data: b"quic".to_vec() }).await.unwrap();
            let reply = tokio::time::timeout(Duration::from_secs(1), pipe.rx.recv()).await.unwrap().unwrap();
            assert_eq!(reply.addr.port, port);
            assert_eq!(reply.data, b"quic");
        }
        peer.await.unwrap();
    }

    #[tokio::test]
    async fn a_rule_list_cidr_with_its_own_no_resolve_still_matches_addresses() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-nores-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        std::fs::write(dir.join("ten.list"), "IP-CIDR,10.0.0.0/8,no-resolve\n").unwrap();
        let path = dir.join("ten.list");
        let r = router(&format!("[Rule]\nRULE-SET,{},REJECT\nFINAL,DIRECT\n", path.display()));
        for set in r.rule_sets() { crate::ruleset::load(&set, &dir, Duration::ZERO).await.unwrap(); }
        assert_eq!(r.decide(&Target::new("10.2.3.4", 443)).await.unwrap().outbound, "REJECT");
        assert_eq!(r.decide(&Target::new("11.0.0.1", 443)).await.unwrap().outbound, "DIRECT");
    }

    #[test]
    fn a_cycle_only_some_destinations_take_is_rejected_at_load() {
        // Without a target, consistent hashing picks DIRECT; example.com would pick G itself.
        let hashed = Config::parse("[Proxy Group]\nG = load-balance,DIRECT,G,strategy=consistent-hashing\n[Rule]\nFINAL,G\n").unwrap();
        assert!(Router::new(&hashed).err().unwrap().to_string().contains("policy loop"));
        let through = Config::parse("[Proxy Group]\nA = fallback,DIRECT,B\nB = url-test,DIRECT,A\n[Rule]\nFINAL,A\n").unwrap();
        assert!(Router::new(&through).is_err(), "a cycle through two automatic groups");
        // A select group follows its choice: listing an option that would loop is fine until chosen.
        let r = router("[Proxy Group]\nS = select,DIRECT,P\nP = fallback,DIRECT,S\n[Rule]\nFINAL,S\n");
        assert!(r.select("S", "P").is_err(), "choosing P would loop through the fallback");
        assert!(r.select("S", "DIRECT").is_ok());
    }

    #[test]
    fn shared_automatic_groups_are_validated_and_walked_once_per_group() {
        // 8 layers of 16 load-balance groups, each listing every group of the next layer:
        // 16^8 paths, but only 128 groups. Walking every path would never finish.
        let mut groups = String::new();
        for layer in 0..8 {
            for i in 0..16 {
                let next = if layer == 7 { "DIRECT".to_string() } else { (0..16).map(|j| format!("L{}_{j}", layer + 1)).collect::<Vec<_>>().join(",") };
                groups += &format!("L{layer}_{i} = load-balance,{next}\n");
            }
        }
        let started = std::time::Instant::now();
        let r = router(&format!("[Proxy Group]\nNetwork = subnet,default=L0_0,SSID:Home=DIRECT\n{groups}[Rule]\nFINAL,Network\n"));
        assert_eq!(r.guard_policy_nodes("Network"), ["DIRECT"]);
        assert!(started.elapsed() < Duration::from_secs(5), "took {:?}", started.elapsed());
        // The depth limit still counts groups along a path that reaches a memoized subgraph.
        let mut deep = String::new();
        for i in 0..17 { deep += &format!("D{i} = load-balance,{}\n", if i == 16 { "DIRECT".into() } else { format!("D{}", i + 1) }); }
        let config = Config::parse(&format!("[Proxy Group]\nNetwork = subnet,default=D0,SSID:Home=D8\n{deep}[Rule]\nFINAL,Network\n")).unwrap();
        assert!(Router::new(&config).is_err(), "a path through 17 groups exceeds the limit");
    }

    #[tokio::test]
    async fn subnet_changes_route_in_order_without_reloading_and_exposes_parameters() {
        let invalid = Config::parse("[Proxy Group]\nN = subnet,default=DIRECT,SSID:Home=N\n[Rule]\nFINAL,N\n").unwrap();
        assert!(Router::new(&invalid).err().unwrap().to_string().contains("loop"));
        let guarded = router("[Proxy Group]\nN = subnet,default=DIRECT,SSID:Home=Choice\nChoice = select,DIRECT,N\n[Rule]\nFINAL,N\n");
        assert!(guarded.select("Choice", "N").unwrap_err().to_string().contains("loop"));
        assert_eq!(guarded.resolve("Choice").unwrap(), "DIRECT");
        let r = router("[Proxy Group]\nNetwork = subnet, default=REJECT, SSID:Office-*=DIRECT, TYPE:WIFI=REJECT, IP-CIDR:10.0.0.0/8=DIRECT\n[Rule]\nFINAL,Network\n");
        let target = Target::new("example.test", 443);
        r.set_network_environment(crate::policy::NetworkEnvironment { kind: "WIFI".into(), ssid: Some("Office-East".into()), ..Default::default() });
        assert_eq!(r.decide(&target).await.unwrap().outbound, "DIRECT");
        assert_eq!(r.groups()[0].selected, "DIRECT");
        assert_eq!(r.groups()[0].parameters[1], "SSID:Office-*=DIRECT");
        r.set_network_environment(crate::policy::NetworkEnvironment { kind: "WIFI".into(), ssid: Some("Other".into()), ..Default::default() });
        assert_eq!(r.decide(&target).await.unwrap().outbound, "REJECT");
        r.set_network_environment(crate::policy::NetworkEnvironment { kind: "WIRED".into(), addresses: vec!["10.9.8.7".parse().unwrap()], ..Default::default() });
        assert_eq!(r.decide(&target).await.unwrap().outbound, "DIRECT");
        r.set_network_environment(Default::default());
        assert_eq!(r.decide(&target).await.unwrap().outbound, "REJECT");
    }

    #[test]
    fn smart_reload_preserves_only_unchanged_proxy_identity() {
        let old = router("[Proxy]\nA = trojan,a.example,443,password=old\nB = trojan,b.example,443,password=keep\nRemoved = trojan,removed.example,443,password=gone\n[Proxy Group]\nSmart = smart,B,A,Removed\n[Rule]\nFINAL,Smart\n");
        {
            let mut quality = old.quality.lock().unwrap();
            for _ in 0..12 { quality.record("A", Some("site.test"), Some(20000)); }
            quality.record("B", Some("site.test"), None);
            quality.record("Removed", Some("site.test"), None);
        }
        // Changing either the endpoint or a credential must reset A, while B's
        // failure must survive. Clearing everything would incorrectly prefer B.
        for definition in ["a.example,443,password=new", "new.example,443,password=old"] {
            let current = router(&format!("[Proxy]\nA = trojan,{definition}\nB = trojan,b.example,443,password=keep\n[Proxy Group]\nSmart = smart,B,A\n[Rule]\nFINAL,Smart\n"));
            current.inherit_state(&old);
            assert_eq!(current.resolve("Smart").unwrap(), "A");
        }
    }

    #[tokio::test]
    async fn smart_retries_a_failed_handshake_through_select_and_subnet_and_observes_real_response() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let unavailable = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let failed_port = unavailable.local_addr().unwrap().port(); drop(unavailable);
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut header = Vec::new();
            while !header.ends_with(b"\r\n\r\n") { header.push(stream.read_u8().await.unwrap()); }
            assert!(String::from_utf8_lossy(&header).starts_with("CONNECT target.test:443 HTTP/1.1"));
            stream.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n").await.unwrap();
            let mut data = [0; 5]; stream.read_exact(&mut data).await.unwrap(); assert_eq!(&data, b"hello");
            stream.write_all(b"reply").await.unwrap();
        });
        let r = router(&format!("[Proxy]\nBad = http,127.0.0.1,{failed_port}\nGood = http,127.0.0.1,{port}\n[Proxy Group]\nAdaptive = smart,Bad,Good\nPool = load-balance,Adaptive\nNetwork = subnet,default=REJECT,SSID:Home=Pool\nMain = select,Network\n[Rule]\nFINAL,Main\n"));
        r.set_network_environment(crate::policy::NetworkEnvironment { kind: "WIFI".into(), ssid: Some("Home".into()), ..Default::default() });
        let target = Target::new("target.test", 443);
        assert_eq!(r.decide(&target).await.unwrap().path, vec!["Main", "Network", "Pool", "Adaptive", "Bad"]);
        let mut stream = r.dispatch_with(&target, &ConnInfo::default()).await.unwrap().unwrap();
        stream.write_all(b"hello").await.unwrap();
        let mut data = [0; 5]; stream.read_exact(&mut data).await.unwrap(); assert_eq!(&data, b"reply");
        server.await.unwrap();
        assert_eq!(r.decide(&target).await.unwrap().outbound, "Good");
        assert_eq!(r.groups()[0].selected, "Good");
        assert_eq!(r.decide(&target).await.unwrap().path, vec!["Main", "Network", "Pool", "Adaptive", "Good"]);
        let sites = r.quality.lock().unwrap();
        assert_eq!(sites.candidates(&["Bad".into(), "Good".into()], "Bad", Some("target.test"), &[])[0], "Good");
        for member in ["DIRECT", "REJECT", "Nested"] {
            let cfg = Config::parse(&format!("[Proxy Group]\nNested = select,DIRECT\nSmart = smart,{member}\n[Rule]\nFINAL,Smart\n")).unwrap();
            assert!(Router::new(&cfg).err().unwrap().to_string().contains("requires proxy nodes"));
        }
    }

    #[tokio::test]
    async fn balance_preview_and_guard_paths_do_not_consume_extra_connections() {
        let text = "[Proxy]\nA=trojan,a.example,443,password=p\nB=trojan,b.example,443,password=p\n[Proxy Group]\nPool=load-balance,A,B,strategy=round-robin\n[Egress Guard]\nchatgpt=domains=chatgpt.com,mode=route,nodes=Pool,expect-ip=198.51.100.0/28\n[Rule]\nFINAL,Pool\n";
        let r = router(text);
        r.set_network_environment(Default::default());
        for node in ["A", "B"] {
            r.guard.record_exit_for_test(0, node, crate::guard::State::Verified);
        }
        let target = Target::new("api.chatgpt.com", 443);
        let ctx = ConnInfo::new(Proto::Tcp, Some("192.0.2.1:1234".parse().unwrap()), None, 0);
        for _ in 0..3 {
            assert_eq!(preview_route(r.decide_with(&target, &ctx)).await.unwrap().outbound, "A");
            let candidates = preview_route(async { r.guard_route_nodes(0, &target) }).await;
            assert_eq!(candidates[0].0, "A");
        }
        assert_eq!(r.decide_with(&target, &ctx).await.unwrap().outbound, "A");
        assert_eq!(r.decide_with(&target, &ctx).await.unwrap().outbound, "B");
        assert_eq!(r.decide_with(&target, &ctx).await.unwrap().outbound, "A");
    }

    #[tokio::test]
    async fn guarded_sticky_sessions_use_the_client_source_address() {
        let r = router("[Proxy]\nA=trojan,a.example,443,password=p\nB=trojan,b.example,443,password=p\n[Proxy Group]\nPool=load-balance,A,B,strategy=sticky-sessions\n[Egress Guard]\nchatgpt=domains=chatgpt.com,mode=route,nodes=Pool,expect-ip=198.51.100.0/28\n[Rule]\nFINAL,Pool\n");
        r.set_network_environment(Default::default());
        for node in ["A", "B"] { r.guard.record_exit_for_test(0, node, crate::guard::State::Verified); }
        let target = Target::new("api.chatgpt.com", 443);
        let mut expected = crate::balance::State::default();
        let options = vec!["A".into(), "B".into()];
        let mut choices = HashSet::new();
        for last in 1..=32 {
            let source: IpAddr = format!("192.0.2.{last}").parse().unwrap();
            let wanted = expected.choose(crate::config::BalanceStrategy::StickySessions, "Pool", &options, &[true, true], Some(&target), Some(source));
            let ctx = ConnInfo::new(Proto::Tcp, Some(std::net::SocketAddr::new(source, 1234)), None, 0);
            let actual = r.decide_with(&target, &ctx).await.unwrap().outbound;
            assert_eq!(actual, wanted);
            choices.insert(actual);
        }
        assert_eq!(choices.len(), 2, "distinct sources must reach both members");
    }

    #[test]
    fn persistent_balance_is_stable_across_order_and_avoids_failed_nodes() {
        let nodes="[Proxy]\nA=http,127.0.0.1,1\nB=http,127.0.0.1,2\nC=http,127.0.0.1,3\n[Proxy Group]\n";
        let first=router(&format!("{nodes}Pool=load-balance,A,B,C,persistent=true\n[Rule]\nFINAL,Pool"));
        let reordered=router(&format!("{nodes}Pool=load-balance,C,A,B,persistent=true\n[Rule]\nFINAL,Pool"));
        let mut selected=std::collections::HashSet::new();
        for i in 0..100 {
            let target=Target::new(&format!("site-{i}.example"),443);
            let name=first.resolve_for("Pool",Some(&target)).unwrap();selected.insert(name.clone());
            assert_eq!(first.resolve_for("Pool",Some(&target)).unwrap(),name);
            assert_eq!(reordered.resolve_for("Pool",Some(&target)).unwrap(),name);
        }
        assert_eq!(selected.len(),3);
        first.latency.write().unwrap().insert("B".into(),HealthCheck::from_result(Err(anyhow!("offline"))));
        for i in 0..100 {assert_ne!(first.resolve_for("Pool",Some(&Target::new(&format!("site-{i}.example"),443))).unwrap(),"B");}
    }

    // Real AEAD framing on each hop: the exit target deliberately cannot resolve,
    // so this only succeeds if the nested stream reaches both mock proxies.
    async fn accept_ss(listener: tokio::net::TcpListener) -> tokio::io::DuplexStream {
        let (wire, _) = listener.accept().await.unwrap();
        let (rd, wr) = wire.into_split();
        let (plain, peer) = tokio::io::duplex(65536);
        let (pr, pw) = tokio::io::split(peer);
        let key = crate::ss::evp_bytes_to_key(b"secret", 16);
        let decrypt_key = key.clone();
        tokio::spawn(async move { let _ = crate::ss::decrypt_loop(crate::ss::Method::Aes128Gcm, &decrypt_key, rd, pw).await; });
        tokio::spawn(async move { let _ = crate::ss::encrypt_loop(crate::ss::Method::Aes128Gcm, &key, Vec::new(), pr, wr).await; });
        plain
    }

    #[tokio::test]
    async fn relay_sends_real_nested_handshakes_in_order_and_supports_ss_udp_exit() {
        use tokio::net::{TcpListener, TcpStream};
        let entry = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let exit = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let entry_port = entry.local_addr().unwrap().port();
        let exit_addr = exit.local_addr().unwrap();
        let first = tokio::spawn(async move {
            let mut plain = accept_ss(entry).await;
            let next = crate::udp::read_socks_addr(&mut plain).await.unwrap();
            assert_eq!(next.to_string(), exit_addr.to_string());
            let mut next = TcpStream::connect(exit_addr).await.unwrap();
            let _ = tokio::io::copy_bidirectional(&mut plain, &mut next).await;
        });
        let last = tokio::spawn(async move {
            let mut plain = accept_ss(exit).await;
            assert_eq!(crate::udp::read_socks_addr(&mut plain).await.unwrap().to_string(), "destination.invalid:443");
            let mut payload = [0; 5];
            plain.read_exact(&mut payload).await.unwrap();
            assert_eq!(&payload, b"hello");
            plain.write_all(b"chain-ok").await.unwrap();
            plain.shutdown().await.unwrap();
        });
        let r = router(&format!("[Proxy]\nEntry = ss,127.0.0.1,{entry_port},encrypt-method=aes-128-gcm,password=secret\nExit = ss,127.0.0.1,{},encrypt-method=aes-128-gcm,password=secret\n[Proxy Group]\nChain = relay,Entry,Exit\nProxy = select,DIRECT,Chain\n[Rule]\nFINAL,Proxy\n", exit_addr.port()));
        r.select("Proxy", "Chain").unwrap();
        assert_eq!(r.resolve("Proxy").unwrap(), "Chain");
        let target = Target::new("destination.invalid", 443);
        let mut stream = r.connect(&r.resolve("Proxy").unwrap(), &target).await.unwrap().unwrap();
        stream.write_all(b"hello").await.unwrap();
        let mut reply = [0; 8];
        tokio::time::timeout(Duration::from_secs(2), stream.read_exact(&mut reply)).await.unwrap().unwrap();
        assert_eq!(&reply, b"chain-ok");
        last.await.unwrap();
        assert!(r.open_udp("Chain", &target).await.is_ok());
        first.abort();
    }

    #[tokio::test]
    async fn relay_udp_reaches_vless_exit_and_preserves_packet_addresses() {
        use tokio::net::{TcpListener, TcpStream};
        let entry = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let exit = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let entry_port = entry.local_addr().unwrap().port();
        let exit_addr = exit.local_addr().unwrap();
        let first = tokio::spawn(async move {
            let mut plain = accept_ss(entry).await;
            assert_eq!(crate::udp::read_socks_addr(&mut plain).await.unwrap().to_string(), exit_addr.to_string());
            let mut next = TcpStream::connect(exit_addr).await.unwrap();
            let _ = tokio::io::copy_bidirectional(&mut plain, &mut next).await;
        });
        let last = tokio::spawn(async move {
            let mut wire = exit.accept().await.unwrap().0;
            let mut header = [0u8; 19];
            wire.read_exact(&mut header).await.unwrap();
            assert_eq!(header[0], 0);
            assert_eq!(&header[1..17], &[0x11; 16]);
            assert_eq!(&header[17..], &[0, 3]);
            for (index, payload) in [b"one".as_slice(), b"two".as_slice()].into_iter().enumerate() {
                let meta_len = wire.read_u16().await.unwrap() as usize;
                let mut meta = vec![0; meta_len];
                wire.read_exact(&mut meta).await.unwrap();
                assert_eq!(&meta[..4], &[0, 0, if payload == b"one" { 1 } else { 2 }, 1]);
                let (address, _) = crate::udp::parse_port_addr(&meta[5..]).unwrap();
                let length = wire.read_u16().await.unwrap() as usize;
                let mut data = vec![0; length];
                wire.read_exact(&mut data).await.unwrap();
                assert_eq!(data, payload);
                let mut reply = if index == 0 { vec![0, 0] } else { Vec::new() };
                reply.extend_from_slice(&crate::udp::xudp_frame(true, &address, payload).unwrap());
                wire.write_all(&reply).await.unwrap();
            }
        });
        let r = router(&format!("[Proxy]\nEntry=ss,127.0.0.1,{entry_port},encrypt-method=aes-128-gcm,password=secret\nExit=vless,127.0.0.1,{},uuid=11111111-1111-1111-1111-111111111111\n[Proxy Group]\nChain=relay,Entry,Exit\n[Rule]\nFINAL,Chain\n", exit_addr.port()));
        let first_target = Target::new("first.invalid", 53);
        let second_target = Target::new("second.invalid", 5353);
        let mut pipe = r.open_udp("Chain", &first_target).await.unwrap();
        for (target, data) in [(first_target, b"one".to_vec()), (second_target, b"two".to_vec())] {
            pipe.tx.send(crate::udp::Packet { addr: target.clone(), data: data.clone() }).await.unwrap();
            let reply = tokio::time::timeout(Duration::from_secs(2), pipe.rx.recv()).await.unwrap().unwrap();
            assert_eq!(reply.addr.to_string(), target.to_string());
            assert_eq!(reply.data, data);
        }
        last.await.unwrap();
        first.abort();
    }

    #[test]
    fn relay_rejects_invalid_hops_and_saved_selections() {
        let nodes = "[Proxy]\nA=ss,127.0.0.1,1,encrypt-method=aes-128-gcm,password=p\nB=ss,127.0.0.1,2,encrypt-method=aes-128-gcm,password=p\n";
        for groups in ["Chain=relay,A,DIRECT", "Chain=relay,A", "Chain=relay,A,Chain"] {
            assert!(Router::new(&Config::parse(&format!("{nodes}[Proxy Group]\n{groups}\n[Rule]\nFINAL,Chain")).unwrap()).is_err());
        }
        let r = router(&format!("{nodes}[Proxy Group]\nHop=select,A,DIRECT\nChain=relay,Hop,B\n[Rule]\nFINAL,Chain"));
        assert!(r.select("Hop", "DIRECT").is_err());
        r.restore_selections(&[("Hop".into(), "DIRECT".into())].into());
        assert_eq!(r.resolve("Hop").unwrap(), "A");
        let old = router(&format!("{nodes}[Proxy Group]\nHop=select,DIRECT,A\n[Rule]\nFINAL,Hop"));
        r.inherit_state(&old);
        assert_eq!(r.resolve("Hop").unwrap(), "A");
    }

    #[tokio::test]
    async fn ipv6_disabled_rejects_literal_targets() {
        let r = router("[General]\nipv6=false\n[Rule]\nFINAL,DIRECT");
        assert!(r.connect("DIRECT", &Target::new("::1", 80)).await.err().unwrap().to_string().contains("IPv6"));
    }

    #[tokio::test]
    async fn unknown_outbound_returns_an_error_without_panicking() {
        let r = router("[Rule]\nFINAL,DIRECT");
        let error = r.connect("missing", &Target::new("example.test", 443)).await.err().unwrap();
        assert!(error.to_string().contains("unknown outbound"));
    }

    #[test]
    fn background_probes_follow_routing_mode_rules_and_manual_selections() {
        let r = router("[Proxy Group]\nRoot = select, DIRECT, Auto\nWork = select, Auto, DIRECT\nAuto = url-test, DIRECT\nUnused = fallback, REJECT\n[Rule]\nDOMAIN,work.test,Work\nFINAL,Root\n");
        assert_eq!(r.required_groups(), ["Root", "Work", "Auto"].into_iter().map(String::from).collect());
        r.select("Work", "DIRECT").unwrap();
        assert!(!r.required_groups().contains("Auto"));
        r.select("Root", "Auto").unwrap();
        assert!(r.required_groups().contains("Auto"));
        assert!(!r.required_groups().contains("Unused"));
        r.set_mode(Mode::Global);
        assert_eq!(r.required_groups(), ["Root", "Auto"].into_iter().map(String::from).collect());
        r.set_mode(Mode::Direct);
        assert!(r.required_groups().is_empty());
    }

    #[tokio::test]
    async fn newly_referenced_automatic_group_is_probed_without_waiting_its_long_interval() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let r = Arc::new(router(&format!("[Proxy Group]\nRoot = select, DIRECT, Auto\nAuto = url-test, DIRECT, interval=600, url=http://{address}/\n[Rule]\nFINAL,Root\n")));
        r.spawn_health_checks();
        assert!(tokio::time::timeout(Duration::from_millis(150), listener.accept()).await.is_err());
        r.select("Root", "Auto").unwrap();
        let (mut stream, _) = tokio::time::timeout(Duration::from_secs(3), listener.accept()).await.unwrap().unwrap();
        let mut buffer = [0; 1024];
        let count = stream.read(&mut buffer).await.unwrap();
        assert!(count > 0);
        stream.write_all(b"HTTP/1.1 204 No Content\r\n\r\n").await.unwrap();
    }

    #[tokio::test]
    async fn group_and_node_probes_use_the_same_target_and_report_the_timeout_phase() {
        use tokio::net::TcpListener;
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            for _ in 0..2 {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut request = [0; 1024];
                let received = stream.read(&mut request).await.unwrap();
                assert!(received > 0);
                stream.write_all(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n").await.unwrap();
            }
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut request = [0; 1024];
            let received = stream.read(&mut request).await.unwrap();
            assert!(received > 0);
            tokio::time::sleep(Duration::from_secs(2)).await;
        });
        let config = format!("[Proxy Group]\nG = select, DIRECT, url=http://{address}/measured\n[Rule]\nFINAL,G\n");
        let router = Arc::new(router(&config));
        assert_eq!(router.test_url("DIRECT"), format!("http://{address}/measured"));
        let node = router.test_node("DIRECT", router.test_url("DIRECT"), PROBE_TIMEOUT).await.unwrap();
        assert_eq!(node.status, 204);
        let results = router.check_group("G").await.unwrap();
        assert!(results[0].1.latency_ms.is_some());
        assert!(results[0].1.error.is_none());
        let error = router.test_node("DIRECT", router.test_url("DIRECT"), Duration::from_millis(100)).await.err().unwrap().to_string();
        assert!(error.contains("waiting for HTTP response"), "{error}");
        server.abort();
    }

    #[tokio::test]
    async fn probes_reject_http_errors_and_redirects_instead_of_recording_fast_success() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            for status in [302, 403, 407, 500, 204] {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut request = [0; 1024];
                assert!(socket.read(&mut request).await.unwrap() > 0);
                socket.write_all(format!("HTTP/1.1 {status} Test\r\nContent-Length: 0\r\n\r\n").as_bytes()).await.unwrap();
            }
        });
        let r = router("[Rule]\nFINAL,DIRECT\n");
        for status in [302, 403, 407, 500] {
            let error = r.test_node("DIRECT", &format!("http://{address}/"), PROBE_TIMEOUT).await.err().unwrap();
            assert!(error.to_string().contains(&format!("HTTP {status}")));
            assert!(r.latency.read().unwrap()["DIRECT"].latency_ms.is_none());
        }
        assert_eq!(r.test_node("DIRECT", &format!("http://{address}/"), PROBE_TIMEOUT).await.unwrap().status, 204);
        server.await.unwrap();
    }

    #[tokio::test]
    async fn manual_probe_pool_caps_at_sixteen_and_reports_before_slow_options_finish() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let (release, released) = tokio::sync::watch::channel(false);
        let active = Arc::new(AtomicUsize::new(0));
        let peak = Arc::new(AtomicUsize::new(0));
        let server_peak = peak.clone();
        let server = tokio::spawn(async move {
            for index in 0..17 {
                let (mut socket, _) = listener.accept().await.unwrap();
                let active = active.clone(); let peak = server_peak.clone(); let mut released = released.clone();
                tokio::spawn(async move {
                    let mut request = [0; 1024];
                    assert!(socket.read(&mut request).await.unwrap() > 0);
                    let count = active.fetch_add(1, Ordering::SeqCst) + 1;
                    peak.fetch_max(count, Ordering::SeqCst);
                    if index != 15 { while !*released.borrow_and_update() { released.changed().await.unwrap(); } }
                    else { while peak.load(Ordering::SeqCst) < 16 { tokio::task::yield_now().await; } }
                    active.fetch_sub(1, Ordering::SeqCst);
                    socket.write_all(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n").await.unwrap();
                });
            }
        });
        let names = (0..17).map(|i| format!("N{i}")).collect::<Vec<_>>();
        let config = format!("[Proxy Group]\nG = fallback, {}, url=http://{address}/check\n{}\n[Rule]\nFINAL,G\n",
            names.join(", "), names.iter().map(|n| format!("{n} = select, DIRECT")).collect::<Vec<_>>().join("\n"));
        let owner = Arc::new(router(&config));
        let (send, mut received) = tokio::sync::mpsc::unbounded_channel();
        let r = owner.clone();
        let check = tokio::spawn(async move { r.check_group_progress("G", usize::MAX, |name, value| { send.send((name.to_string(), value.clone())).unwrap(); }).await.unwrap() });
        let first = tokio::time::timeout(Duration::from_secs(2), received.recv()).await.unwrap().unwrap();
        assert!(first.1.latency_ms.is_some());
        assert!(!check.is_finished(), "A finished option must be reported while slow options are still pending");
        assert_eq!(peak.load(Ordering::SeqCst), 16, "The pool must fill sixteen slots but never exceed the limit");
        release.send(true).unwrap();
        let results = tokio::time::timeout(Duration::from_secs(2), check).await.unwrap().unwrap();
        assert_eq!(results.iter().map(|(name, _)| name).collect::<Vec<_>>(), names.iter().collect::<Vec<_>>());
        assert!(results.iter().all(|(_, result)| result.latency_ms.is_some()));
        assert_eq!(owner.groups().into_iter().find(|g| g.name == "G").unwrap().selected, "N0", "Fallback priority follows config order, not completion order");
        server.await.unwrap();
    }

    #[tokio::test]
    async fn health_errors_are_stored_exposed_and_inherited() {
        let conf = "[Proxy Group]\nG = select, REJECT, url=http://test.invalid/\n[Rule]\nFINAL,G\n";
        let r = Arc::new(router(conf));
        let result = r.check_group("G").await.unwrap();
        assert_eq!(result[0].0, "REJECT");
        assert_eq!(result[0].1.latency_ms, None);
        assert_eq!(result[0].1.error.as_deref(), Some("rejected"));
        let group = r.groups().pop().unwrap();
        assert_eq!(group.options[0].latency, Some(None));
        assert_eq!(group.options[0].error.as_deref(), Some("rejected"));
        let new = router(conf);
        new.inherit_state(&r);
        assert_eq!(new.groups()[0].options[0].error.as_deref(), Some("rejected"));
        let error = r.test_node("REJECT", "http://test.invalid/", Duration::from_secs(1)).await.err().unwrap();
        assert!(error.to_string().contains("rejected by REJECT"));
        assert_eq!(r.groups()[0].options[0].error.as_deref(), Some("rejected by REJECT"));
        assert!(r.check_group("missing").await.is_none());
        let chained = HealthCheck::from_result(Err(anyhow!("bad signature").context("TLS handshake")));
        assert_eq!(chained.error.as_deref(), Some("TLS handshake: bad signature"));
        r.latency.write().unwrap().insert("REJECT".into(), HealthCheck::from_result(Ok(12)));
        let status = &r.groups()[0].options[0];
        assert_eq!(status.latency, Some(Some(12)));
        assert!(status.error.is_none());
        assert_eq!(short_health_error("TLS\nerror\r\n雪"), "TLS error  雪");
        assert_eq!(short_health_error(&"雪".repeat(200)).chars().count(), 160);
    }

    const CONF: &str = "
[Proxy]
A = ss, 127.0.0.1, 1, encrypt-method=aes-128-gcm, password=x
[Proxy Group]
Proxy = select, A, DIRECT
Outer = select, Proxy, REJECT
[Rule]
DOMAIN,exact.com,REJECT
DOMAIN-SUFFIX,google.com,Proxy
DOMAIN-KEYWORD,tracker,REJECT
IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
IP-CIDR,172.16.0.0/12,Outer,no-resolve
FINAL,DIRECT
";

    async fn decide(r: &Router, host: &str) -> (String, String) {
        let d = r.decide(&Target::parse_authority(host, 443).unwrap()).await.unwrap();
        (d.rule, d.outbound)
    }

    #[tokio::test]
    async fn routing() {
        let r = router(CONF);
        assert_eq!(decide(&r, "exact.com").await, ("DOMAIN,exact.com".into(), "REJECT".into()));
        assert_eq!(decide(&r, "www.google.com").await.1, "A");
        assert_eq!(decide(&r, "x.tracker.io").await.1, "REJECT");
        assert_eq!(decide(&r, "10.1.2.3").await.1, "DIRECT");
        assert_eq!(decide(&r, "172.20.0.1:80").await, ("IP-CIDR,172.16.0.0/12".into(), "A".into()));
        assert_eq!(decide(&r, "other.org").await.0, "FINAL");
    }

    #[tokio::test]
    async fn selection() {
        let r = router(CONF);
        r.select("Proxy", "DIRECT").unwrap();
        assert_eq!(decide(&r, "google.com").await.1, "DIRECT");
        assert!(r.select("Proxy", "REJECT").is_err());
        assert!(r.select("Nope", "A").is_err());
    }

    #[tokio::test]
    async fn modes() {
        let r = router(&CONF.replace("FINAL,DIRECT", "FINAL,Proxy"));
        r.set_mode(Mode::Direct);
        assert_eq!(decide(&r, "exact.com").await.1, "DIRECT");
        r.set_mode(Mode::Global);
        assert_eq!(decide(&r, "10.1.2.3").await, ("GLOBAL-MODE".into(), "A".into()));
        let new = router(CONF);
        new.inherit_state(&r);
        assert_eq!(new.mode(), Mode::Global);
        r.set_mode(Mode::Rule);
        assert_eq!(decide(&r, "exact.com").await.1, "REJECT");
    }

    #[tokio::test]
    async fn global_choice_is_independent_of_rule_groups_and_survives_valid_reload() {
        let r = router(&CONF.replace("FINAL,DIRECT", "FINAL,Proxy"));
        assert_eq!(r.global_options(), vec!["A", "DIRECT", "Proxy"]);
        r.select_global("DIRECT").unwrap();
        r.set_mode(Mode::Global);
        assert_eq!(decide(&r, "google.com").await.1, "DIRECT");
        assert_eq!(r.groups().iter().find(|g| g.name == "Proxy").unwrap().selected, "A");
        let new = router(CONF);
        new.inherit_state(&r);
        assert_eq!(new.global_policy(), "DIRECT");
        r.set_mode(Mode::Rule);
        assert_eq!(decide(&r, "google.com").await.1, "A");
        assert!(r.select_global("Missing").is_err());
        assert!(r.select_global("REJECT").is_err());
        assert_eq!(r.global_policy(), "DIRECT");
    }

    #[test]
    fn removed_global_node_falls_back_to_new_final_policy() {
        let old = router(CONF);
        old.select_global("A").unwrap();
        let new = router("[Rule]\nFINAL,DIRECT\n");
        new.inherit_state(&old);
        assert_eq!(new.global_policy(), "DIRECT");
        assert_eq!(new.global_options(), vec!["DIRECT"]);
    }

    #[test]
    fn inheriting_global_mode_does_not_close_guarded_connections() {
        let old = router(CONF);
        old.set_mode(Mode::Global);
        let conn = crate::live::register(crate::live::ConnMeta {
            network: "TCP", target: "inherit-mode.chatgpt.com:443".into(), src: None, rule: "GUARD,chatgpt".into(), policy: "Proxy".into(),
            chain: vec![], outbound: "A".into(), process: None, client: Default::default(), traffic: Default::default(), guard: Some("chatgpt".into()), name: None, lookup: None
        });
        let new = router(CONF);
        new.inherit_state(&old);
        assert_eq!(new.mode(), Mode::Global);
        assert!(!conn.is_closed(), "an unchanged reload must not reroute before installation");
        crate::live::unregister(conn.id);
    }

    #[test]
    fn inherit_state_keeps_valid_choices() {
        let old = router(CONF);
        old.select("Proxy", "DIRECT").unwrap();
        let new = router(CONF);
        new.inherit_state(&old);
        assert_eq!(new.groups().iter().find(|g| g.name == "Proxy").unwrap().selected, "DIRECT");
        // An option that no longer exists is not carried over.
        let gone = router(&CONF.replace("Proxy = select, A, DIRECT", "Proxy = select, A"));
        gone.inherit_state(&old);
        assert_eq!(gone.groups().iter().find(|g| g.name == "Proxy").unwrap().selected, "A");
    }

    async fn decide_ctx(r: &Router, host: &str, ctx: ConnInfo) -> String {
        r.decide_with(&Target::parse_authority(host, 443).unwrap(), &ctx).await.unwrap().rule
    }

    #[tokio::test]
    async fn extended_rules() {
        let r = router(
            "
[Rule]
AND,((DOMAIN-SUFFIX,a.com),(DST-PORT,443)),REJECT
OR,((PROCESS-NAME,Curl),(SRC-IP,192.168.9.0/24)),REJECT
NOT,((PROTOCOL,TCP)),DIRECT
IN-PORT,7000-7999,DIRECT
URL-REGEX,^http://ads\\.,REJECT
IP-CIDR6,2001:db8::/32,DIRECT
FINAL,DIRECT
",
        );
        let tcp = || ConnInfo::new(Proto::Https, Some("127.0.0.1:50000".parse().unwrap()), Some(6252), 6252);
        assert_eq!(decide_ctx(&r, "x.a.com", tcp()).await, "AND,((DOMAIN-SUFFIX,a.com),(DST-PORT,443))");
        assert_eq!(decide_ctx(&r, "x.a.com:80", tcp().with_process("other")).await, "FINAL");
        assert_eq!(decide_ctx(&r, "b.com", tcp().with_process("curl")).await, "OR,((PROCESS-NAME,Curl),(SRC-IP,192.168.9.0/24))");
        let lan = ConnInfo::new(Proto::Tcp, Some("192.168.9.4:1234".parse().unwrap()), Some(6252), 6252).with_process("x");
        assert_eq!(decide_ctx(&r, "b.com", lan).await.split(',').next(), Some("OR"));
        let quic = ConnInfo::new(Proto::Quic, None, None, 0).with_process("x");
        assert_eq!(decide_ctx(&r, "b.com", quic).await, "NOT,((PROTOCOL,TCP))");
        let inport = ConnInfo::new(Proto::Tcp, None, Some(7001), 0).with_process("x");
        assert_eq!(decide_ctx(&r, "b.com", inport).await, "IN-PORT,7000-7999");
        let http = || tcp().with_process("x");
        assert_eq!(decide_ctx(&r, "ads.b.com:80", http().with_url("http://ads.b.com/x".into())).await, "URL-REGEX,^http://ads\\.");
        assert_eq!(decide_ctx(&r, "[2001:db8::1]:80", http()).await, "IP-CIDR6,2001:db8::/32");
        let d = r.decide_with(&Target::parse_authority("b.com", 443).unwrap(), &tcp().with_process("curl")).await.unwrap();
        assert_eq!(d.process.as_deref(), Some("curl"));
    }

    #[tokio::test]
    async fn rule_set_with_extended_lines() {
        let r = router("[Rule]\nRULE-SET,inline.list,REJECT\nFINAL,DIRECT\n");
        let set = r.rule_sets().pop().unwrap();
        *set.data.write().unwrap() = crate::ruleset::SetData::parse("PROCESS-NAME,curl\nDST-PORT,22\n", crate::ruleset::SetKind::Rules).0;
        let ctx = || ConnInfo::new(Proto::Tcp, None, None, 0).with_process("curl");
        assert_eq!(decide_ctx(&r, "x.org", ctx()).await, "RULE-SET,inline.list");
        let other = ConnInfo::new(Proto::Tcp, None, None, 0).with_process("wget");
        assert_eq!(decide_ctx(&r, "x.org:22", other).await, "RULE-SET,inline.list");
        let other = ConnInfo::new(Proto::Tcp, None, None, 0).with_process("wget");
        assert_eq!(decide_ctx(&r, "x.org", other).await, "FINAL");
    }

    #[tokio::test]
    async fn webrtc_address_discovery_never_goes_direct_unless_turned_off() {
        let config = "[Proxy]\nHK = trojan, 203.0.113.9, 8443, password=x\n[Rule]\nDOMAIN-SUFFIX,stun.example,DIRECT\nFINAL,HK\n";
        let router = Router::new(&Config::parse(config).unwrap()).unwrap();
        assert!(router.guard_config().block_webrtc_leak && router.guard_config().block_ipv6_bypass, "both are on by default");
        let owner = crate::process::Owner { pid: 9, name: "Google Chrome Helper".into(),
            path: Some("/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper".into()) };
        let udp = |port: u16| ConnInfo::new(Proto::Udp, Some(format!("198.18.0.1:{port}").parse().unwrap()), None, 19302).with_owner(owner.clone());
        let d = router.decide_logged(&Target::new("stun.example", 19302), &udp(50010)).await.unwrap();
        assert_eq!((d.rule.as_str(), d.outbound.as_str()), ("WEBRTC", "REJECT"), "STUN sent DIRECT would reveal the real address");
        assert_eq!(router.decide_logged(&Target::new("turn.other", 3478), &udp(50011)).await.unwrap().outbound, "HK", "through the proxy it is the node's");
        assert_eq!(router.decide_logged(&Target::new("stun.example", 443), &udp(50012)).await.unwrap().outbound, "DIRECT", "other UDP follows the rules");
        let meeting = crate::process::Owner { pid: 11, name: "TencentMeeting".into(), path: Some("/Applications/TencentMeeting.app/Contents/MacOS/TencentMeeting".into()) };
        let native = ConnInfo::new(Proto::Udp, Some("198.18.0.1:50015".parse().unwrap()), None, 3478).with_owner(meeting);
        assert_eq!(router.decide_logged(&Target::new("stun.example", 3478), &native).await.unwrap().outbound, "DIRECT", "a native app's own calls keep their rule");
        let tcp = ConnInfo::new(Proto::Tcp, Some("198.18.0.1:50013".parse().unwrap()), None, 3478).with_owner(owner.clone());
        assert_eq!(router.decide_logged(&Target::new("stun.example", 3478), &tcp).await.unwrap().outbound, "DIRECT", "TCP keeps its rule");

        let off = Router::new(&Config::parse(&format!("[Egress Guard]\nblock-webrtc-leak = false\nblock-ipv6-bypass = false\n{config}")).unwrap()).unwrap();
        assert!(!off.guard_config().block_webrtc_leak && !off.guard_config().block_ipv6_bypass);
        assert_eq!(off.decide_logged(&Target::new("stun.example", 19302), &udp(50014)).await.unwrap().outbound, "DIRECT");
        assert!(Config::parse("[Egress Guard]\nblock-webrtc-leak = maybe\n").is_err());
    }

    #[tokio::test]
    async fn native_geosite_routes_domains_and_combinations() {
        let r = router("[General]\ngeosite-db = local.dat\n[Rule]\nAND,((GEOSITE,category-ads-all),(DST-PORT,443)),REJECT\nGEOSITE,category-ads-all,REJECT\nFINAL,DIRECT\n");
        let sets = r.rule_sets();
        assert_eq!(sets.len(), 1, "repeated categories share a loaded database view");
        assert_eq!(sets[0].source, "local.dat");
        *sets[0].data.write().unwrap() = crate::geosite::parse(&crate::geosite::tests::fixture(), "category-ads-all").unwrap();
        for domain in ["x.ads.example", "exact.example", "ad12.example.org", "ad-keyword.test"] {
            let (rule, outbound) = decide(&r, domain).await;
            assert!(rule.starts_with("AND,((GEOSITE,category-ads-all)"));
            assert_eq!(outbound, "REJECT");
        }
        assert_eq!(decide(&r, "x.ads.example:80").await, ("GEOSITE,category-ads-all".into(), "REJECT".into()));
        assert_eq!(decide(&r, "badads.example").await, ("FINAL".into(), "DIRECT".into()));
        assert_eq!(decide(&r, "1.1.1.1").await.1, "DIRECT");
        let inverted = router("[Rule]\nGEOSITE,!category-ads-all,REJECT\nFINAL,DIRECT\n");
        assert_eq!(decide(&inverted, "normal.example").await.1, "DIRECT", "unloaded negated sets never match");
        *inverted.rule_sets()[0].data.write().unwrap() = crate::geosite::parse(&crate::geosite::tests::fixture(), "!category-ads-all").unwrap();
        assert_eq!(decide(&inverted, "normal.example").await.1, "REJECT");
        assert_eq!(decide(&inverted, "ads.example").await.1, "DIRECT");
        assert_eq!(decide(&inverted, "1.1.1.1").await.1, "DIRECT");
    }

    #[test]
    fn validation() {
        let bad = |t: &str| Router::new(&Config::parse(t).unwrap()).is_err();
        assert!(bad("[Rule]\nDOMAIN,a.com,DIRECT\n"));
        assert!(bad("[Rule]\nDOMAIN,a.com,Missing\nFINAL,DIRECT\n"));
        assert!(bad("[Proxy Group]\nG = select, Ghost\n[Rule]\nFINAL,G\n"));
        assert!(bad("[Proxy Group]\nX = select, Y\nY = select, X\n[Rule]\nFINAL,X\n"));
    }
}

/// Points enhanced mode's tunnel routes back at its utun when another program moved them,
/// and tells the app who it was (`takeover` on the live feed).
async fn reclaim_tunnel_routes() {
    let Ok(found) = tokio::task::spawn_blocking(|| {
        crate::sysnet::reclaim_routes().into_iter().map(|t| {
            let pid = crate::process::utun_owner(&t.interface);
            (t, pid, pid.and_then(crate::process::path_of))
        }).collect::<Vec<_>>()
    }).await else { return };
    if found.is_empty() { return; }
    let items: Vec<serde_json::Value> = found.iter().map(|(t, pid, path)| serde_json::json!({
        "net": t.net, "interface": t.interface, "restored": t.restored, "pid": pid, "process_path": path,
    })).collect();
    crate::live::publish("takeover", &serde_json::json!({ "kind": "routes", "items": items }).to_string());
}

/// Puts enhanced mode's scoped default route back when the network dropped it (see
/// `sysnet::refresh_pinned`). Nothing outside enhanced mode. Another interface means the
/// app must restart enhanced mode: say so on the log and the live feed.
async fn repair_pinned_route() {
    if let Ok(Some(crate::sysnet::NetworkVerdict::Restart)) = tokio::task::spawn_blocking(crate::sysnet::refresh_pinned).await {
        warn!("the interface enhanced mode is pinned to is gone; enhanced mode needs a restart");
        crate::live::publish("network", "{\"restart\":true}");
    }
}
