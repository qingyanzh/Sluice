use parking_lot::RwLock;
use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::net::IpAddr;
use std::pin::Pin;
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Context, Result};
use log::{debug, info, warn};
use rand::Rng;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::config::{Config, GroupDef, GroupKind, ProxyDef};
use crate::proxy::hysteria::HysteriaServer;
use crate::proxy::hysteria2::Hy2Server;
use crate::proxy::ss::SsServer;
use crate::proxy::trojan::TrojanServer;
use crate::proxy::vless::VlessServer;
use crate::proxy::vmess::VmessServer;
use crate::rule::{ConnInfo, Matcher, Rule};
use crate::transport::Transport;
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

/// A decision made for Sluice's own look ahead (a route preview, a service check): no app asked,
/// so it is never a guard's refusal of an app, never in its tally or its recent list.
pub(crate) fn previewing() -> bool {
    PREVIEW_ROUTE.try_with(|preview| *preview).unwrap_or(false)
}
mod destination;
mod guard;
#[cfg(test)]
mod guard_tests;
mod health;
#[cfg(test)]
mod latency_tests;
mod privacy;
mod relay;
mod rules;
#[cfg(test)]
mod tests;
mod trace;

// Built once at startup and kept in a map; boxing the big variants would buy nothing.
#[allow(clippy::large_enum_variant)]
pub enum Outbound {
    Masque(crate::proxy::masque::Masque),
    TrustTunnel(crate::proxy::trust_tunnel::TrustTunnel),
    Snell(crate::proxy::snell::Snell),
    Ssh(crate::proxy::ssh::SshConfig),
    Tuic(crate::proxy::tuic::Tuic),
    Juicity(crate::proxy::juicity::Juicity),
    Mieru(crate::proxy::mieru::Mieru),
    WireGuard(crate::proxy::wireguard::WireGuard),
    Upstream(crate::upstream::Upstream),
    Direct,
    Reject,
    Shadowsocks(SsServer),
    Ssr(crate::proxy::ssr::SsrServer),
    BoundDirect(crate::direct::BoundDirect),
    Trojan(TrojanServer),
    AnyTls(crate::proxy::anytls::AnyTlsServer),
    Vless(VlessServer),
    Vmess(VmessServer),
    Hysteria2(Hy2Server),
    Hysteria(HysteriaServer),
    /// A node whose connections ride one sing-mux session.
    Mux(Box<crate::proxy::singmux::Mux>),
    Relay,
}

/// The copies of one rule set (one per rule) and the rules using it: number in matching
/// order, rule text, policy.
pub type RuleSetUse = (Vec<Arc<crate::ruleset::RuleSet>>, Vec<(usize, String, String)>);

pub struct Router {
    #[cfg(test)]
    pub(crate) test_streams: parking_lot::Mutex<Option<std::collections::VecDeque<(String, BoxStream)>>>,
    /// How long opening each queued test stream takes (the proxy handshake a fixture stands
    /// for), in queue order; none left means at once.
    /// Accepts any certificate from a probe's https:// test target (fixtures sign their own).
    #[cfg(test)]
    pub(crate) test_trust_probe_certificates: std::sync::atomic::AtomicBool,
    #[cfg(test)]
    pub(crate) test_open_delays: parking_lot::Mutex<std::collections::VecDeque<Duration>>,
    #[cfg(test)]
    pub(crate) test_datagrams: parking_lot::Mutex<Option<std::collections::VecDeque<(String, crate::udp::UdpPipe)>>>,
    pub scripts: Arc<crate::script::ScriptHost>,
    pub(crate) script_ports: Vec<u16>,
    /// The programs behind external nodes (canonical paths): their own connections leave
    /// directly, never back through a node (`crate::external`).
    external_programs: HashSet<String>,
    maintenance: Arc<Maintenance>,
    script_retests: parking_lot::Mutex<HashSet<String>>,
    rules: Vec<Rule>,
    /// How many connections each rule decided (same order as `rules`), as the rule sets count
    /// theirs: not previews; carried to the same rule across reloads (`carry_rule_hits`).
    rule_hits: Vec<std::sync::atomic::AtomicU64>,
    rule_index: crate::rule_index::RuleIndex,
    sniff_tls: Vec<crate::rule::PortRange>,
    /// Who besides this Mac may use the HTTP and SOCKS5 listeners.
    lan: crate::inbound::LanPolicy,
    sniff_http: Vec<crate::rule::PortRange>,
    sniff_quic: Vec<crate::rule::PortRange>,
    dns: Arc<crate::dns::Resolver>,
    outbounds: HashMap<String, Outbound>,
    global_nodes: Option<HashSet<String>>,
    library_chains: HashSet<String>,
    udp_disabled: HashSet<String>,
    udp_explicitly_disabled: HashSet<String>,
    /// Nodes with `interface=` (their own connections' binding) or `block-quic=true`.
    node_egress: HashMap<String, (Option<crate::direct::BoundDirect>, bool)>,
    groups: Vec<GroupDef>,
    proxy_targets: HashMap<String, Target>,
    proxy_defs: Vec<(String, ProxyDef)>,
    ipv6: bool,
    selected: RwLock<HashMap<String, String>>,
    /// Groups a Sluice template renamed (old reference, new): saved choices follow them.
    group_renames: Vec<(String, String)>,
    balance: parking_lot::Mutex<crate::balance::State>,
    /// Last health-check result and full error chain per option name.
    latency: RwLock<HashMap<String, HealthCheck>>,
    /// Every test's record (`stats::node_tests`); shared with the routers that replace this one.
    test_history: RwLock<Arc<crate::stats::node_tests::History>>,
    quality: crate::policy::SharedHistory,
    /// Per-node windows are shared across reloads only when their definition is unchanged.
    connection_quality: RwLock<std::collections::BTreeMap<String, Arc<parking_lot::Mutex<crate::stats::quality::Window>>>>,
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
        let _exclusive = self.polling.write();
        self.stopped.cancel();
    }

    async fn run<T>(&self, work: impl Future<Output = T>) -> Option<T> {
        let stopped = self.stopped.cancelled();
        tokio::pin!(work, stopped);
        std::future::poll_fn(|cx| {
            let _active = self.polling.read();
            if stopped.as_mut().poll(cx).is_ready() {
                return std::task::Poll::Ready(None);
            }
            // Check cancellation on every resumption, including after awaited probes,
            // network captures and sleeps. The lock covers synchronous guard effects
            // in this poll, and is released whenever the work yields.
            work.as_mut().poll(cx).map(Some)
        })
        .await
    }

    fn spawn(self: &Arc<Self>, work: impl Future<Output = ()> + Send + 'static) {
        let maintenance = self.clone();
        tokio::spawn(async move {
            maintenance.run(work).await;
        });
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

/// The three readings of one passing node test (`Router::test_node`), in milliseconds from the
/// start of the test unless said otherwise.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Readings {
    /// Until the node takes the request: DNS, TCP and the handshake with the node, never the test
    /// target's TLS. Whether the node's own connection to the target is in it depends on the
    /// protocol: SOCKS5, HTTP CONNECT, H2 CONNECT and Hysteria 2 wait for the node to report it;
    /// Shadowsocks, VMess, Trojan, VLESS, TUIC and Snell send the request without waiting, so
    /// theirs is in the first response; a reused session (AnyTLS, mux, QUIC) has no handshake. So
    /// it is shown, never compared across nodes (`config::LatencyMetric`). For DIRECT, DNS and TCP
    /// to the target.
    pub connect_ms: u64,
    /// Until the first response's status line arrived: the above, the target's TLS for https://,
    /// and one request. What was called `latency_ms` before.
    pub first_response_ms: u64,
    /// A second request on the same connection, from sending it to its status line: the path's
    /// round trip without any handshake. `None` when the connection could not be reused.
    pub rtt_ms: Option<u64>,
    /// Why `rtt_ms` is missing; `None` when it is there.
    pub rtt_unavailable: Option<String>,
}

impl Readings {
    pub fn get(&self, metric: crate::config::LatencyMetric) -> Option<u64> {
        use crate::config::LatencyMetric::*;
        match metric {
            Rtt => self.rtt_ms,
            FirstResponse => Some(self.first_response_ms),
        }
    }
}

/// A test's outcome as groups keep it: the readings, or the failure's full error chain.
#[derive(Clone, Debug)]
pub struct HealthCheck {
    pub readings: Option<Readings>,
    pub error: Option<String>,
}

impl HealthCheck {
    fn from_result(result: Result<Readings>) -> Self {
        match result {
            Ok(readings) => Self { readings: Some(readings), error: None },
            Err(e) => Self { readings: None, error: Some(format!("{e:#}")) },
        }
    }

    pub fn passed(&self) -> bool {
        self.readings.is_some()
    }

    pub fn reading(&self, metric: crate::config::LatencyMetric) -> Option<u64> {
        self.readings.as_ref().and_then(|r| r.get(metric))
    }
}

/// How far a group test has come when an option finishes: `done` of the `total` options the
/// test probes (one for a relay or subnet group, which is tested as a whole). The one count of
/// a group test's progress; the app shows it and does not count options itself.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct GroupProgress {
    pub done: usize,
    pub total: usize,
}

pub struct OptionStatus {
    pub name: String,
    /// Not yet tested: `None`.
    pub result: Option<HealthCheck>,
}

/// Result of [`Router::test_node`].
pub struct NodeTest {
    /// The concrete outbound the test went through.
    pub outbound: String,
    pub readings: Readings,
    pub status: u16,
    /// The URL tested: for DIRECT's stand-in URL, the site that counted.
    pub url: String,
}

pub struct GroupStatus {
    pub name: String,
    pub kind: &'static str,
    pub selected: String,
    pub options: Vec<OptionStatus>,
    pub url: String,
    pub interval: u64,
    pub tolerance: Option<u64>,
    /// The reading a url-test group compares (`latency-metric=`, default applied).
    pub latency_metric: Option<crate::config::LatencyMetric>,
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
    let (rest, port) = if let Some(rest) = url.strip_prefix("http://") {
        (rest, 80)
    } else if let Some(rest) = url.strip_prefix("https://") {
        (rest, 443)
    } else {
        bail!("test url must be http:// or https:// ({url})");
    };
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

impl Decision {
    pub(crate) fn path(&self) -> &[String] {
        &self.path
    }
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
        Outbound::Shadowsocks(s) => crate::proxy::singmux::Base::Shadowsocks(s),
        Outbound::Vmess(s) => crate::proxy::singmux::Base::Vmess(s),
        Outbound::Vless(s) => crate::proxy::singmux::Base::Vless(s),
        Outbound::Trojan(s) => crate::proxy::singmux::Base::Trojan(s),
        _ => bail!("{name}: smux is only supported on ss, vmess, vless and trojan nodes"),
    };
    Ok(Outbound::Mux(Box::new(crate::proxy::singmux::Mux::new(base, mux.clone()))))
}

fn build_base(name: &str, def: &ProxyDef) -> Result<Outbound> {
    let tls_options = def.tls_options();
    let configure_tls = |transport: Transport| transport.with_tls_options(&tls_options);
    Ok(match def.underlying().clone() {
        ProxyDef::UdpDisabled(_) | ProxyDef::TlsConfigured { .. } | ProxyDef::Muxed { .. } | ProxyDef::Egress { .. } => unreachable!(),
        ProxyDef::WireGuard(config) => Outbound::WireGuard(crate::proxy::wireguard::WireGuard::new(config)),
        ProxyDef::Tuic(config) => Outbound::Tuic(config),
        ProxyDef::Juicity(config) => Outbound::Juicity(config),
        ProxyDef::Mieru(config) => Outbound::Mieru(config),
        ProxyDef::Masque(config) => Outbound::Masque(crate::proxy::masque::Masque::new(config)?),
        ProxyDef::TrustTunnel(config) => Outbound::TrustTunnel(crate::proxy::trust_tunnel::TrustTunnel::new(config)?),
        ProxyDef::Snell(config) => Outbound::Snell(crate::proxy::snell::Snell::new(config)?),
        ProxyDef::Ssh(config) => Outbound::Ssh(config),
        ProxyDef::External(program) => {
            let transport = Transport::new("127.0.0.1".into(), program.port, false, None, false, None)?;
            Outbound::Upstream(crate::upstream::Upstream::new(transport, crate::upstream::Protocol::Socks5, None, None)?.with_program(program))
        }
        ProxyDef::Socks5 { server, port, username, password, tls, sni, skip_cert_verify } => Outbound::Upstream(crate::upstream::Upstream::new(
            configure_tls(Transport::new(server, port, tls, sni, skip_cert_verify, None)?)?,
            crate::upstream::Protocol::Socks5,
            username,
            password,
        )?),
        ProxyDef::H2Connect { server, port, username, password, tls, sni, skip_cert_verify } => Outbound::Upstream(crate::upstream::Upstream::new(
            configure_tls(Transport::http2(server, port, tls, sni, skip_cert_verify)?)?,
            crate::upstream::Protocol::H2Connect,
            username,
            password,
        )?),
        ProxyDef::HttpConnect { server, port, username, password, tls, sni, skip_cert_verify } => Outbound::Upstream(crate::upstream::Upstream::new(
            configure_tls(Transport::new(server, port, tls, sni, skip_cert_verify, None)?)?,
            crate::upstream::Protocol::HttpConnect,
            username,
            password,
        )?),

        ProxyDef::Shadowsocks { server, port, method, password, plugin } => Outbound::Shadowsocks(SsServer::new(server, port, &method, &password, plugin)?),
        ProxyDef::Direct(config) if config.interface.is_empty() => Outbound::Direct,
        ProxyDef::Direct(config) => Outbound::BoundDirect(crate::direct::BoundDirect::new(config)),
        ProxyDef::Ssr(config) => Outbound::Ssr(crate::proxy::ssr::SsrServer::new(config)?),
        ProxyDef::AnyTls { server, port, password, sni, skip_cert_verify, tfo, alpn, udp, client_fingerprint, padding_scheme } => {
            let transport = Transport::anytls(server, port, sni, skip_cert_verify, &alpn, tfo, client_fingerprint.as_deref())?;
            Outbound::AnyTls(crate::proxy::anytls::AnyTlsServer::new(transport, &password, udp).with_padding_scheme(padding_scheme.as_deref())?)
        }
        ProxyDef::Trojan { server, port, password, sni, skip_cert_verify, layer } => {
            Outbound::Trojan(TrojanServer::new(configure_tls(Transport::new(server, port, true, sni, skip_cert_verify, layer)?)?, &password))
        }
        ProxyDef::Vless { server, port, uuid, tls, sni, skip_cert_verify, layer, reality, flow } => {
            let reality = match reality {
                Some(r) => Some(crate::proxy::reality::RealityOpts::parse(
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
        ProxyDef::Hysteria2 { server, port, password, sni, skip_cert_verify, obfs, ports, hop_interval, up_mbps, down_mbps } => Outbound::Hysteria2(
            Hy2Server::new(server, port, password, sni, skip_cert_verify, obfs, ports, hop_interval)?
                .with_bandwidth(crate::proxy::hysteria::rate_bps(up_mbps.unwrap_or(0))?, crate::proxy::hysteria::rate_bps(down_mbps.unwrap_or(0))?),
        ),
        ProxyDef::Hysteria { server, port, auth, sni, skip_cert_verify, obfs, alpn, up_mbps, down_mbps, ports, hop_interval } => {
            Outbound::Hysteria(HysteriaServer::new(crate::proxy::hysteria::Settings {
                server,
                port,
                auth,
                sni,
                skip_cert_verify,
                obfs,
                alpn,
                up_mbps,
                down_mbps,
                ports,
                hop_interval,
            })?)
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
                return Err(crate::problem::Cause::new(crate::problem::Code::ConfigUnknownPolicy, format!("[DNS Rule] refers to unknown policy {policy:?}"))
                    .about("dns_rule", rule.matcher.clone())
                    .other(policy)
                    .into());
            }
        }
        for g in &cfg.groups {
            if let Some(bad) = g.options.iter().find(|o| !exists(o)) {
                return Err(crate::problem::Cause::new(
                    crate::problem::Code::ConfigUnknownPolicy,
                    format!("group {:?} refers to unknown policy {bad:?}", g.name),
                )
                .about("group", g.name.clone())
                .other(bad.clone())
                .into());
            }
        }
        for g in &cfg.groups {
            // A smart group whose `use=` has no nodes yet holds only the REJECT placeholder, as
            // other groups do (a profile started from Sluice's rules before any node is added).
            if matches!(g.kind, GroupKind::Smart { .. }) && !g.empty {
                if let Some(bad) = g.options.iter().find(|name| !outbounds.contains_key(*name) || matches!(name.as_str(), "DIRECT" | "REJECT")) {
                    bail!("smart group {:?} requires proxy nodes; {bad:?} is a built-in policy or nested group", g.name);
                }
            }
        }
        for rule in &cfg.rules {
            if !exists(&rule.policy) {
                return Err(crate::problem::Cause::new(
                    crate::problem::Code::ConfigUnknownPolicy,
                    format!("rule `{rule}` refers to unknown policy {:?}", rule.policy),
                )
                .about("rule", rule.to_string())
                .other(rule.policy.clone())
                .into());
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
        let mut router = Router {
            #[cfg(test)]
            test_streams: parking_lot::Mutex::new(None),
            #[cfg(test)]
            test_open_delays: parking_lot::Mutex::default(),
            #[cfg(test)]
            test_trust_probe_certificates: Default::default(),
            #[cfg(test)]
            test_datagrams: parking_lot::Mutex::new(None),
            scripts: crate::script::ScriptHost::new(cfg),
            external_programs: cfg
                .proxies
                .iter()
                .filter_map(|(_, def)| match def.underlying() {
                    ProxyDef::External(program) => {
                        Some(std::fs::canonicalize(&program.exec).map_or_else(|_| program.exec.clone(), |p| p.to_string_lossy().into_owned()))
                    }
                    _ => None,
                })
                .collect(),
            script_ports: [&cfg.general.http_listen, &cfg.general.socks5_listen, &cfg.general.api_listen]
                .into_iter()
                .flatten()
                .filter_map(|a| a.rsplit_once(':').and_then(|(_, p)| p.parse().ok()))
                .collect(),
            maintenance: Arc::new(Maintenance::default()),
            script_retests: parking_lot::Mutex::new(HashSet::new()),
            dns: Arc::new(crate::dns::Resolver::new(cfg)?),
            lan: crate::inbound::LanPolicy::new(&cfg.general)?,
            sniff_tls: cfg.general.sniff_tls.clone(),
            sniff_http: cfg.general.sniff_http.clone(),
            sniff_quic: cfg.general.sniff_quic.clone(),
            rules: crate::geosite::configure_rules(
                &cfg.rules,
                cfg.general.geosite_db.as_deref().or(cfg
                    .providers
                    .iter()
                    .any(|p| p.template && p.path.starts_with("sluice:template/"))
                    .then_some(crate::ruleset::SLUICE_GEOSITE)),
            ),
            rule_index: Default::default(),
            rule_hits: Vec::new(),
            connection_quality: RwLock::new(
                outbounds
                    .iter()
                    .filter(|(_, out)| !matches!(out, Outbound::Reject))
                    .map(|(name, _)| (name.clone(), Arc::new(parking_lot::Mutex::new(Default::default()))))
                    .collect(),
            ),
            outbounds,
            library_chains: cfg.library_chains.iter().cloned().collect(),
            global_nodes: crate::subscription::scoped_node_names(cfg)?.map(|names| names.into_iter().collect()),
            udp_disabled: cfg.proxies.iter().filter(|(_, def)| !def.udp_enabled()).map(|(name, _)| name.clone()).collect(),
            udp_explicitly_disabled: cfg.proxies.iter().filter(|(_, def)| def.udp_disabled_by_user()).map(|(name, _)| name.clone()).collect(),
            node_egress: cfg
                .proxies
                .iter()
                .filter_map(|(name, def)| {
                    def.egress().map(|e| {
                        (name.clone(), ((!e.interface.interface.is_empty()).then(|| crate::direct::BoundDirect::new(e.interface.clone())), e.block_quic))
                    })
                })
                .collect(),
            groups: cfg.groups.clone(),
            ipv6: cfg.general.ipv6.unwrap_or(true),
            proxy_targets: cfg.proxies.iter().map(|(name, def)| (name.clone(), def.endpoint())).collect(),
            proxy_defs: cfg.proxies.clone(),
            selected: RwLock::new(selected),
            group_renames: cfg.template_renames.clone(),
            balance: parking_lot::Mutex::new(Default::default()),
            latency: RwLock::new(HashMap::new()),
            test_history: RwLock::default(),
            quality: Arc::new(parking_lot::Mutex::new(crate::policy::QualityHistory::default())),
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
        router.rule_index = crate::rule_index::RuleIndex::build(&router.rules);
        router.rule_hits = (0..router.rules.len()).map(|_| Default::default()).collect();
        crate::script::validate_references(cfg)?;
        router.dns.set_scripts(&router.scripts);
        router.validate_guards()?;
        router.validate_subnet_paths()?;
        router.validate_group_cycles()?;
        // Catches group cycles at load time rather than on first request.
        for g in &router.groups {
            router.resolve(&g.name)?;
            if g.kind == GroupKind::Relay {
                router.relay_nodes(&g.name, &mut Vec::new())?;
            }
        }
        Ok(router)
    }

    pub(crate) fn country(&self, ip: IpAddr) -> Option<String> {
        let country: maxminddb::geoip2::Country = self.geoip.as_ref()?.lookup(ip).ok()?.decode().ok()??;
        country.country.iso_code.map(str::to_string)
    }

    pub(crate) fn asn_of(&self, ip: IpAddr) -> Option<u32> {
        let asn: maxminddb::geoip2::Asn = self.asn.as_ref()?.lookup(ip).ok()?.decode().ok()??;
        asn.autonomous_system_number
    }

    pub(crate) fn asn_organization(&self, ip: IpAddr) -> Option<String> {
        let asn: maxminddb::geoip2::Asn = self.asn.as_ref()?.lookup(ip).ok()?.decode().ok()??;
        asn.autonomous_system_organization.map(String::from)
    }
    pub(crate) fn script_network(&self) -> serde_json::Value {
        let n = self.network.read();
        serde_json::json!({"wifi":{"ssid":n.ssid,"bssid":n.bssid},"v4":{"primaryAddress":n.addresses.iter().find(|ip| ip.is_ipv4()).map(|ip| ip.to_string())},"v6":{"primaryAddress":n.addresses.iter().find(|ip| ip.is_ipv6()).map(|ip| ip.to_string())},"dns":self.dns.script_servers()})
    }

    fn group(&self, name: &str) -> Option<&GroupDef> {
        self.groups.iter().find(|g| g.name == name)
    }

    /// Follows group selections down to a concrete outbound name.
    pub fn resolve(&self, policy: &str) -> Result<String> {
        self.resolve_for(policy, None)
    }

    /// The node `policy` leads to now, read without consuming a load-balancer's choice.
    pub(crate) fn preview_leaf(&self, policy: &str) -> Option<String> {
        PREVIEW_ROUTE.sync_scope(true, || self.resolve(policy)).ok()
    }

    fn resolve_for(&self, policy: &str, target: Option<&Target>) -> Result<String> {
        Ok(self.resolve_path_for(policy, target)?.pop().unwrap())
    }

    fn resolve_path_for(&self, policy: &str, target: Option<&Target>) -> Result<Vec<String>> {
        self.resolve_path_from(policy, target, None)
    }

    fn resolve_path_from(&self, policy: &str, target: Option<&Target>, source: Option<IpAddr>) -> Result<Vec<String>> {
        let selected = self.selected.read();
        let latency = self.latency.read();
        let mut cur = policy.to_string();
        let mut path = Vec::new();
        for _ in 0..16 {
            path.push(cur.clone());
            if self.outbounds.contains_key(&cur) {
                return Ok(path);
            }
            let g = self.group(&cur).ok_or_else(|| anyhow!("unknown policy {cur:?}"))?;
            if g.options.is_empty() {
                bail!("group {:?} has no options", g.name);
            }
            cur = if let GroupKind::Subnet { default, entries } = &g.kind {
                let network = self.network.read();
                entries.iter().find(|(condition, _)| network.matches(condition)).map_or(default, |(_, policy)| policy).clone()
            } else if let GroupKind::Smart { priorities } = &g.kind {
                let host = target.map(Target::host_str);
                self.quality.lock().candidates(&g.options, &selected[&cur], host.as_deref(), priorities)[0].clone()
            } else if g.kind == GroupKind::LoadBalance {
                if let Some(strategy) = g.strategy {
                    let healthy: Vec<_> = g.options.iter().map(|option| latency.get(option).is_none_or(|value| value.passed())).collect();
                    let mut balance = self.balance.lock();
                    cur = if PREVIEW_ROUTE.try_with(|preview| *preview).unwrap_or(false) {
                        balance.clone().choose(strategy, &g.name, &g.options, &healthy, target, source)
                    } else {
                        balance.choose(strategy, &g.name, &g.options, &healthy, target, source)
                    };
                    continue;
                }
                // Untested options count as healthy; if all failed, try any.
                let healthy: Vec<&String> = g.options.iter().filter(|o| latency.get(*o).is_none_or(|l| l.passed())).collect();
                let pool: Vec<&String> = if healthy.is_empty() { g.options.iter().collect() } else { healthy };
                if let Some(target) = target.filter(|_| g.persistent) {
                    // Stable rendezvous hash: ordering changes do not reshuffle destinations.
                    use sha2::{Digest, Sha256};
                    let host = target.host_str();
                    pool.into_iter()
                        .max_by_key(|node| {
                            let mut hash = Sha256::new();
                            hash.update(host.as_bytes());
                            hash.update([0]);
                            hash.update(node.as_bytes());
                            <[u8; 32]>::from(hash.finalize())
                        })
                        .unwrap()
                        .clone()
                } else {
                    pool[rand::thread_rng().gen_range(0..pool.len())].clone()
                }
            } else {
                selected[&cur].clone()
            };
        }
        bail!("policy group loop involving {policy:?}")
    }

    pub fn mode(&self) -> Mode {
        *self.mode.read()
    }

    pub fn set_mode(&self, mode: Mode) {
        let changed = std::mem::replace(&mut *self.mode.write(), mode) != mode;
        if changed {
            crate::live::policies_changed();
            self.reroute_guarded("the outbound mode changed");
        }
    }

    /// Whether `old` routes guarded traffic exactly as this router does: the same guards, rules,
    /// groups and nodes. Selections, the mode and the global exit are carried over on reload.
    /// Each rule with the connections it decided: (index, rule, policy, hits), in order.
    pub fn rule_hits(&self) -> Vec<(usize, String, String, u64)> {
        self.rules
            .iter()
            .zip(&self.rule_hits)
            .enumerate()
            .map(|(i, (rule, hits))| (i, rule.matcher.to_string(), rule.policy.clone(), hits.load(std::sync::atomic::Ordering::Relaxed)))
            .collect()
    }

    /// Counts a hit on the rule that decided a connection (`match_rule`).
    pub(super) fn credit_rule(&self, rule: &Rule) {
        let range = self.rules.as_ptr_range();
        let ptr = rule as *const Rule;
        if !range.contains(&ptr) {
            return;
        }
        // SAFETY: `ptr` lies inside `self.rules` (checked above), one allocation.
        let index = unsafe { ptr.offset_from(range.start) } as usize;
        if let Some(hits) = self.rule_hits.get(index) {
            hits.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        }
    }

    /// After a reload, each rule takes the hits of the same rule (text and policy) in `old`; of
    /// rules written twice, the first takes the first's. A rule new or changed starts at 0.
    pub fn carry_rule_hits(&self, old: &Router) {
        let mut taken = vec![false; old.rules.len()];
        for (rule, hits) in self.rules.iter().zip(&self.rule_hits) {
            let key = (rule.matcher.to_string(), &rule.policy);
            if let Some(i) = (0..old.rules.len()).find(|&i| !taken[i] && (old.rules[i].matcher.to_string(), &old.rules[i].policy) == key) {
                taken[i] = true;
                hits.store(old.rule_hits[i].load(std::sync::atomic::Ordering::Relaxed), std::sync::atomic::Ordering::Relaxed);
            }
        }
    }

    pub fn routes_like(&self, old: &Router) -> bool {
        if self.scripts.enabled != old.scripts.enabled || serde_json::to_value(&self.scripts.scripts).ok() != serde_json::to_value(&old.scripts.scripts).ok() {
            return false;
        }
        let identity = |r: &Router| r.proxy_defs.iter().map(|(n, d)| format!("{n}={}", d.to_line("identity"))).collect::<Vec<_>>();
        format!("{:?}", self.guard.config.defs) == format!("{:?}", old.guard.config.defs)
            && self.same_rules(old)
            && format!("{:?}", self.groups) == format!("{:?}", old.groups)
            && identity(self) == identity(old)
            && self.selected.read().clone() == old.selected.read().clone()
    }

    /// Closes every open connection an egress guard covers, so it reconnects along the current
    /// path and is checked again. A connection opened before a node switch (or before the guard
    /// existed) would otherwise keep its old path for as long as the app keeps it open.
    pub fn reroute_guarded(&self, why: &str) {
        if self.guard.is_empty() {
            return;
        }
        if self.outbounds.values().any(|outbound| matches!(outbound, Outbound::Relay)) {
            self.guard.invalidate_nodes(&|node| matches!(self.outbounds.get(node), Some(Outbound::Relay)));
        }
        let mut closed = 0;
        for c in crate::live::active() {
            let Ok(target) = Target::parse_authority(&c.meta.target, 443) else { continue };
            let guarded = c.meta.guard.is_some() || self.guard.matches_process(&target, c.meta.client.path.as_deref(), c.meta.client.pid).is_some();
            if guarded && crate::live::close(c.id) {
                closed += 1;
            }
        }
        if closed > 0 {
            info!("egress guard: {why}; closed {closed} guarded connection(s) to reconnect and be checked again");
        }
    }

    /// After a reload from `old`: closes the guarded connections whose path could differ now,
    /// so they reconnect and are checked again. A connection whose guard was removed (or whose
    /// program left the guard) keeps going on the path it has: it was held to a stricter path
    /// than it needs now, and cutting it would drop the conversation the user is in.
    pub fn reroute_after_reload(&self, old: &Router) {
        if self.guard.is_empty() {
            return;
        }
        let others_same = self.same_rules(old)
            && format!("{:?}", self.groups) == format!("{:?}", old.groups)
            && self
                .proxy_defs
                .iter()
                .map(|(n, d)| format!("{n}={}", d.to_line("identity")))
                .eq(old.proxy_defs.iter().map(|(n, d)| format!("{n}={}", d.to_line("identity"))))
            && self.selected.read().clone() == old.selected.read().clone();
        let def = |r: &Router, name: &str| r.guard.config.defs.iter().find(|d| d.name == name).cloned();
        let mut closed = 0;
        for c in crate::live::active() {
            let Ok(target) = Target::parse_authority(&c.meta.target, 443) else { continue };
            let Some(now) = self.guard.matches_process(&target, c.meta.client.path.as_deref(), c.meta.client.pid) else { continue };
            let name = &self.guard.config.defs[now].name;
            let keep = c.meta.guard.as_deref() == Some(name.as_str()) && def(old, name) == def(self, name) && others_same;
            if !keep && crate::live::close(c.id) {
                closed += 1;
            }
        }
        if closed > 0 {
            info!("egress guard: the guards or routing changed; closed {closed} guarded connection(s) to reconnect and be checked again");
        }
    }

    /// Existing UDP associations keep their router. Recreate direct discovery-capable flows
    /// when this option changes, including when there are no named guards at all.
    pub(crate) fn reroute_privacy_changes(&self, old: &Router) {
        if self.guard.config.block_webrtc_leak == old.guard.config.block_webrtc_leak {
            return;
        }
        for c in crate::live::active() {
            if !matches!(old.outbounds.get(&c.meta.outbound), Some(Outbound::Direct | Outbound::BoundDirect(_))) {
                continue;
            }
            let (Ok(target), Some(source)) = (Target::parse_authority(&c.meta.target, 443), c.meta.src.as_deref().and_then(|s| s.parse().ok())) else {
                continue;
            };
            let proto = crate::rule::Proto::parse(c.meta.network).unwrap_or(crate::rule::Proto::Tcp);
            let discovery = matches!(proto, crate::rule::Proto::Udp | crate::rule::Proto::Quic) || crate::guard::is_webrtc_discovery(target.port);
            if discovery && ConnInfo::new(proto, Some(source), None, target.port).is_local_client() {
                crate::live::close(c.id);
            }
        }
    }

    pub fn ipv6_enabled(&self) -> bool {
        self.ipv6
    }

    fn same_rules(&self, old: &Router) -> bool {
        self.rules.len() == old.rules.len() && self.rules.iter().zip(&old.rules).all(|(a, b)| a.same_definition(b))
    }

    /// The `[Egress Guard]` switches, with or without any guard defined.
    pub fn guard_config(&self) -> &crate::guard::GuardConfig {
        &self.guard.config
    }

    pub fn global_policy(&self) -> String {
        self.global_policy.read().clone().unwrap_or_else(|| {
            self.rules
                .iter()
                .find(|r| matches!(r.matcher, Matcher::Final))
                .map_or_else(|| "DIRECT".to_string(), |r| if self.global_candidate(&r.policy) { r.policy.clone() } else { "REJECT".into() })
        })
    }

    fn global_candidate(&self, name: &str) -> bool {
        name == "DIRECT"
            || self.global_nodes.as_ref().is_none_or(|nodes| nodes.contains(name))
            || (self.group(name).is_some() && !self.library_chains.contains(name))
    }

    pub fn global_options(&self) -> Vec<String> {
        let mut names: Vec<String> = self.outbounds.keys().filter(|n| n.as_str() != "REJECT" && self.global_candidate(n)).cloned().collect();
        if let Some(scoped) = &self.global_nodes {
            for name in scoped {
                if name != "REJECT" && (self.outbounds.contains_key(name) || self.group(name).is_some()) && !names.contains(name) {
                    names.push(name.clone());
                }
            }
        }
        if let Some(rule) = self.rules.iter().find(|r| matches!(r.matcher, Matcher::Final)) {
            let fallback = if self.global_candidate(&rule.policy) { &rule.policy } else { "REJECT" };
            if !names.iter().any(|name| name == fallback) {
                names.push(fallback.to_string());
            }
        }
        names.sort();
        names
    }

    pub fn select_global(&self, name: &str) -> Result<()> {
        if !self.global_options().iter().any(|option| option == name) {
            bail!("unknown global outbound {name:?}");
        }
        let previous = self.global_policy.write().replace(name.to_string());
        if previous.as_deref() != Some(name) {
            crate::live::policies_changed();
            if self.mode() == Mode::Global {
                self.reroute_guarded("the global outbound changed");
            }
        }
        Ok(())
    }

    pub async fn decide(&self, target: &Target) -> Result<Decision> {
        self.decide_with(target, &ConnInfo::default()).await
    }

    /// Like [`decide`](Self::decide), with what is known about the client for
    /// PROCESS-NAME, SRC-IP, IN-PORT, PROTOCOL and URL-REGEX rules.
    pub async fn decide_with(&self, target: &Target, ctx: &ConnInfo) -> Result<Decision> {
        // What the client meant (`destination`): every caller gets the same answer for a fake
        // address or a named one, whether or not its entry point resolved it already.
        let resolved = self.destination(target, ctx.sniffed_domain.as_deref())?;
        let target = &resolved;
        if !self.network_initialized.load(std::sync::atomic::Ordering::Acquire) {
            self.update_network_environment(false).await;
        }
        if let Some(decision) = self.encrypted_dns_decision(target, ctx) {
            return Ok(decision);
        }
        if !self.external_programs.is_empty() && {
            ctx.process().await;
            ctx.known_owner().and_then(|o| o.path.as_deref()).is_some_and(|path| self.external_programs.contains(path))
        } {
            // An external node's program reaching its own server: through a node would loop.
            return Ok(Decision {
                rule: "EXTERNAL-PROGRAM".into(),
                policy: "DIRECT".into(),
                outbound: "DIRECT".into(),
                process: ctx.known_process().map(str::to_string),
                traffic: Default::default(),
                record: 0,
                client: Default::default(),
                timing: Default::default(),
                notes: Vec::new(),
                path: vec!["DIRECT".into()],
                guard: None,
            });
        }
        // The guarded path is boxed: every caller embeds this future, and the checks (probes
        // through a node) are large; the unguarded path stays inline.
        let mut d = if self.guard.is_empty() { self.decide_unguarded(target, ctx).await? } else { Box::pin(self.decide_guarded(target, ctx)).await? };
        self.protect_address_discovery(target, ctx, &mut d);
        Ok(d)
    }

    async fn decide_guarded(&self, target: &Target, ctx: &ConnInfo) -> Result<Decision> {
        let Some(index) = self.guard_match(target, ctx).await else { return Box::pin(self.decide_unguarded(target, ctx)).await };
        // Who asked, for the guard's record of what it refused (looked up once per connection).
        ctx.process().await;
        if let Some(rejected) = self.guard_precheck(index, target, ctx) {
            return Ok(rejected);
        }
        // Route mode picks the path itself; watch mode (the default) lets the rules and the
        // outbound mode pick it and only checks the node they chose.
        if self.guard.config.defs[index].route {
            return Ok(Box::pin(self.guard_route(index, target, ctx)).await);
        }
        let chosen = Box::pin(self.decide_unguarded(target, ctx)).await?;
        Ok(Box::pin(self.guard_watch(index, target, ctx, chosen)).await)
    }

    /// The rules and the outbound mode, without any egress guard.
    async fn decide_unguarded(&self, target: &Target, ctx: &ConnInfo) -> Result<Decision> {
        let mode = self.mode();
        let explicit_mode = self.rules.iter().any(|rule| matches!(rule.matcher, Matcher::OutboundMode(value) if value == mode));
        match mode {
            Mode::Direct if !explicit_mode => {
                return Ok(Decision {
                    rule: "DIRECT-MODE".into(),
                    policy: "DIRECT".into(),
                    outbound: "DIRECT".into(),
                    process: None,
                    traffic: Default::default(),
                    record: 0,
                    client: Default::default(),
                    timing: Default::default(),
                    notes: Vec::new(),
                    path: vec!["DIRECT".into()],
                    guard: None,
                })
            }
            Mode::Global if !explicit_mode => {
                let policy = self.global_policy();
                let path = self.resolve_path_from(&policy, Some(target), ctx.src.map(|address| address.ip()))?;
                return Ok(Decision {
                    rule: "GLOBAL-MODE".into(),
                    outbound: path.last().unwrap().clone(),
                    policy,
                    process: None,
                    traffic: Default::default(),
                    record: 0,
                    client: Default::default(),
                    timing: Default::default(),
                    notes: Vec::new(),
                    path,
                    guard: None,
                });
            }
            _ => {}
        }
        let rule = self.match_rule(target, ctx).await;
        let policy = if matches!(rule.matcher, Matcher::OutboundMode(Mode::Global)) {
            self.global_policy.read().clone().unwrap_or_else(|| rule.policy.clone())
        } else {
            rule.policy.clone()
        };
        let path = self.resolve_path_from(&policy, Some(target), ctx.src.map(|address| address.ip()))?;
        Ok(Decision {
            rule: rule.to_string(),
            policy,
            outbound: path.last().unwrap().clone(),
            path,
            process: ctx.known_process().map(str::to_string),
            traffic: Default::default(),
            record: 0,
            client: Default::default(),
            timing: Default::default(),
            notes: Vec::new(),
            guard: None,
        })
    }

    pub async fn decide_logged(&self, target: &Target, ctx: &ConnInfo) -> Result<Decision> {
        let resolved = self.destination(target, ctx.sniffed_domain.as_deref())?;
        let target = &resolved;
        let started = std::time::Instant::now();
        let mut d = self.decide_with(target, ctx).await?;
        d.timing.rule_ms = Some(started.elapsed().as_millis() as u64);
        d.notes.push(crate::conns::Note::new("rule").node(&d.outbound).detail(d.rule.clone()));
        self.log_decision(target, ctx, &mut d).await;
        Ok(d)
    }

    fn protect_address_discovery(&self, target: &Target, ctx: &ConnInfo, d: &mut Decision) {
        if self.webrtc_would_leak(target, ctx, &d.outbound) {
            warn!("refused {} {target} DIRECT: WebRTC address discovery would reveal the real IP (block-webrtc-leak)", ctx.proto.name());
            d.notes.push(crate::conns::Note::new("rejected").detail(format!("{} would have gone DIRECT; WebRTC would learn the real IP from it", d.rule)));
            d.rule = "WEBRTC".into();
            d.policy = "REJECT".into();
            d.outbound = "REJECT".into();
            d.path = vec!["REJECT".into()];
        }
    }

    async fn log_decision(&self, target: &Target, ctx: &ConnInfo, d: &mut Decision) {
        d.process = ctx.process().await.map(str::to_string);
        d.client = crate::conns::Client {
            pid: ctx.known_owner().map(|o| o.pid).filter(|pid| *pid > 0),
            path: ctx.known_owner().and_then(|o| o.path.clone()),
            internal: ctx.is_internal(),
            hidden_owner: ctx.known_owner().is_none() && ctx.is_local_client() && !crate::process::sees_all_processes(),
        };
        *d.traffic.failure_stage.lock() = self.failure_stage(&d.outbound);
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
        if let (Some(index), "REJECT") = (d.guard, d.outbound.as_str()) {
            self.guard.link_block(index, &target.to_string(), d.record);
        }
    }

    /// Where `outbound` sends a connection to `target`: the node's server, or the target
    /// itself for DIRECT, with its country and network when it is an address.
    fn remote_of(&self, outbound: &str, target: &Target) -> crate::conns::Remote {
        let address = match self.outbounds.get(outbound) {
            Some(Outbound::Direct) => Some(target.clone()),
            Some(Outbound::Reject) | None => None,
            _ => self.proxy_defs.iter().find(|(name, _)| name == outbound).map(|(_, def)| def.endpoint()).filter(|t| t.port != 0),
        };
        let ip = address.as_ref().and_then(|t| match &t.host {
            Host::Ip(ip) => Some(*ip),
            Host::Domain(_) => None,
        });
        crate::conns::Remote { address: address.map(|t| t.to_string()), country: ip.and_then(|ip| self.country(ip)), asn: ip.and_then(|ip| self.asn_of(ip)) }
    }

    /// The groups followed from `policy` down to `outbound`, `outbound` last. Load-balance
    /// groups pick per connection, so the walk takes the option that leads to `outbound`.
    pub fn chain(&self, policy: &str, outbound: &str) -> Vec<String> {
        let selected = self.selected.read();
        let mut out = vec![policy.to_string()];
        let mut cur = policy.to_string();
        while cur != outbound && out.len() < 16 {
            let Some(g) = self.group(&cur) else { break };
            if let GroupKind::Subnet { default, entries } = &g.kind {
                let network = self.network.read();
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
            if let Ok(nodes) = self.relay_nodes(outbound, &mut Vec::new()) {
                out.extend(nodes);
            }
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
            if let Ok(nodes) = self.relay_nodes(&decision.outbound, &mut Vec::new()) {
                path.extend(nodes);
            }
        }
        path
    }

    /// Connects to `target` through whatever the rules pick; `None` means rejected.
    pub async fn dispatch_with(&self, target: &Target, ctx: &ConnInfo) -> Result<Option<BoxStream>> {
        let resolved = self.destination(target, ctx.sniffed_domain.as_deref())?;
        let target = &resolved;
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
                    let ranked = self.quality.lock().candidates(&group.options, &d.outbound, Some(&target.host_str()), priorities);
                    candidates.extend(ranked.into_iter().filter(|name| name != &d.outbound));
                }
                break;
            }
        }
        if let Some(index) = d.guard {
            candidates.retain(|c| c == "REJECT" || self.guard.allows(index, c));
            if candidates.is_empty() {
                candidates.push("REJECT".into());
            }
        }
        // A smart group's failed proxy must not turn address discovery into a direct retry.
        candidates.retain(|candidate| !self.webrtc_would_leak(target, ctx, candidate));
        let smart = d.path.iter().any(|name| self.group(name).is_some_and(|g| matches!(g.kind, GroupKind::Smart { .. })));
        let family = self.exit_family(&d);
        let mut stream = None;
        let mut last_error = None;
        for (index, candidate) in candidates.into_iter().take(3).enumerate() {
            if index > 0 {
                d.notes.push(crate::conns::Note::new("retry").node(&candidate));
            }
            let opening = std::time::Instant::now();
            let attempt = async {
                tokio::time::timeout(
                    if smart { PROBE_TIMEOUT } else { OPEN_TIMEOUT },
                    crate::dns::privacy::because(
                        crate::dns::privacy::Cause::new("rule", format!("{},{}", d.rule, d.policy)),
                        self.open_as(&candidate, target, family),
                    ),
                )
                .await
            }
            .await;
            let took = opening.elapsed().as_millis() as u64;
            match attempt {
                Ok(Ok(opened)) => {
                    if opened.is_some() {
                        self.record_connection_quality(&candidate, Some(took), d.traffic.clone());
                    }
                    d.timing.connect_ms = Some(took);
                    d.notes.push(if opened.is_some() {
                        crate::conns::Note::new("connected").node(&candidate).ms(took)
                    } else {
                        crate::conns::Note::new("rejected").node(&candidate)
                    });
                    d.outbound = candidate.clone();
                    *d.path.last_mut().unwrap() = candidate;
                    stream = opened;
                    last_error = None;
                    break;
                }
                Ok(Err(error)) => {
                    let error = crate::connection_failure::tag(error, self.failure_stage(&candidate), crate::connection_failure::Code::Handshake);
                    self.record_quality_failure(&candidate, &error);
                    // The caller logs the final failure once (`util::warn_failed_connection`);
                    // each attempt is only worth a debug line.
                    debug!("connection via {candidate} failed: {error:#}");
                    if let Some(index) = d.guard {
                        self.guard.mark_stale(index, &candidate);
                    }
                    d.notes.push(crate::conns::Note::new("failed").node(&candidate).ms(took).detail(crate::diag::redact(&format!("{error:#}"))));
                    last_error = Some(error);
                }
                Err(elapsed) => {
                    if smart {
                        self.quality.lock().record(&candidate, Some(&target.host_str()), None);
                    }
                    warn!("connection via {candidate} timed out");
                    d.notes.push(crate::conns::Note::new("timeout").node(&candidate).ms(took));
                    let error = crate::connection_failure::tag(
                        anyhow::Error::new(elapsed).context(format!("connection via {candidate} timed out")),
                        self.failure_stage(&candidate),
                        crate::connection_failure::Code::Timeout,
                    );
                    self.record_quality_failure(&candidate, &error);
                    last_error = Some(error);
                }
            }
        }
        self.log_decision(target, ctx, &mut d).await;
        if last_error.is_some() || stream.is_none() {
            d.traffic.end();
        }
        if let Some(error) = last_error {
            d.traffic.fail(&error, crate::connection_failure::Code::Handshake);
            return Err(error);
        }
        if stream.is_some() {
            crate::dns::privacy::routed(target, self.is_proxy(&d.outbound), &d.rule, &d.outbound);
        }
        let meta = self.live_meta(&d, target, ctx);
        Ok(stream.map(|s| self.counted_live(s, meta)))
    }

    /// Lists the stream as an active connection, then checks it once listed: a companion
    /// connection routed before its program reached the guarded service, but listed only after
    /// the visit closed the program's earlier companion connections, is closed here (connecting
    /// can take seconds). Either the visit's sweep or this check sees it.
    fn counted_live(&self, stream: BoxStream, meta: crate::live::ConnMeta) -> BoxStream {
        let live = crate::live::register(meta);
        if let Some(index) = self.guard.missed_companion(&live.meta, std::time::Instant::now()) {
            live.close();
            warn!(
                "egress guard {}: closed {} of {}: companion host made outside the guard as the service was reached",
                self.guard.config.defs[index].name,
                live.meta.target,
                live.meta.client.path.as_deref().unwrap_or("unknown")
            );
        }
        crate::stats::counted_registered(stream, live)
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
                .then_some(ctx.src)
                .flatten()
                .map(|src| (matches!(ctx.proto, crate::rule::Proto::Udp | crate::rule::Proto::Quic), src, ctx.app_remote_port)),
        }
    }

    /// The decision for UDP to `target`; `None` means rejected.
    pub async fn route_udp_decision_with(&self, target: &Target, ctx: &ConnInfo) -> Result<Option<Decision>> {
        let resolved = self.destination(target, ctx.sniffed_domain.as_deref())?;
        let target = &resolved;
        if !self.ipv6 && matches!(target.host, Host::Ip(IpAddr::V6(_))) {
            bail!("IPv6 is disabled in the current profile");
        }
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
                .then_some(ctx.src)
                .flatten()
                .map(|src| (matches!(ctx.proto, crate::rule::Proto::Udp | crate::rule::Proto::Quic), src, ctx.app_remote_port)),
        }
    }

    /// Opens a UDP association through `outbound`; `first` is where its first packet goes.
    pub async fn open_udp(&self, outbound: &str, first: &Target) -> Result<crate::udp::UdpPipe> {
        crate::dns::privacy::using(self.dns(), crate::dns::privacy::Cause::new("outbound", outbound), Box::pin(self.open_udp_inner(outbound, first))).await
    }

    async fn open_udp_inner(&self, outbound: &str, first: &Target) -> Result<crate::udp::UdpPipe> {
        self.refuse_fake_dial(outbound, first)?;
        self.require_udp_capability(self.udp_capability(outbound, first.port), outbound)?;
        #[cfg(test)]
        {
            let mut datagrams = self.test_datagrams.lock();
            if let Some(datagrams) = datagrams.as_mut() {
                let (expected, pipe) = datagrams.pop_front().ok_or_else(|| anyhow!("test datagram queue empty"))?;
                anyhow::ensure!(expected == outbound, "unexpected test datagram outbound {outbound}");
                return Ok(pipe);
            }
        }
        let binding = self.node_binding(outbound).await?;
        // One absolute deadline for the whole setup (relay hops and protocol handshakes), like
        // opening a TCP stream: a server that accepts TCP and never answers TLS would otherwise
        // hold the flow's task and socket forever, since idle handling starts after setup.
        // Keep the protocol union on the heap: relay setup recursively re-enters
        // this dispatcher and must fit on an ordinary executor/test-thread stack.
        let setup = Box::pin(async {
            Ok(match self.outbounds.get(outbound).ok_or_else(|| anyhow!("unknown outbound {outbound:?}"))? {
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
            })
        });
        let result: Result<crate::udp::UdpPipe> = match tokio::time::timeout(OPEN_TIMEOUT, crate::util::with_binding(binding, setup)).await {
            Ok(result) => result,
            Err(elapsed) => Err(anyhow::Error::new(elapsed).context(format!("opening UDP through {outbound:?} timed out after {}s", OPEN_TIMEOUT.as_secs()))),
        };
        if self.smart_node(outbound) {
            return match result {
                Ok(pipe) => Ok(crate::policy::observed_udp(pipe, self.quality.clone(), outbound)),
                Err(error) => {
                    self.quality.lock().record(outbound, Some(&first.host_str()), None);
                    Err(error)
                }
            };
        }
        result
    }

    pub fn lan(&self) -> &crate::inbound::LanPolicy {
        &self.lan
    }

    pub fn mitm(&self) -> Option<&Arc<crate::mitm::Mitm>> {
        self.mitm.as_ref()
    }

    pub async fn echo(&self, outbound: &str, destination: IpAddr, payload: &[u8]) -> Result<Vec<u8>> {
        self.refuse_fake_dial(outbound, &Target { host: Host::Ip(destination), port: 0 })?;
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
                    }
                    Some(Outbound::Masque(node)) if node.requires_udp() => {
                        let path = self.nodes_udp(prefix, endpoint).await?;
                        crate::quic_pipe::through(path, node.echo(destination, payload)).await
                    }
                    Some(Outbound::TrustTunnel(node)) if node.requires_udp() => {
                        let path = self.nodes_udp(prefix, endpoint).await?;
                        crate::quic_pipe::through(path, node.echo(destination, payload)).await
                    }
                    Some(Outbound::Masque(node)) => {
                        let path = self.nodes_tcp(prefix, endpoint).await?;
                        crate::transport::through(path, node.echo(destination, payload)).await
                    }
                    Some(Outbound::TrustTunnel(node)) => {
                        let path = self.nodes_tcp(prefix, endpoint).await?;
                        crate::transport::through(path, node.echo(destination, payload)).await
                    }
                    _ => bail!("ICMP relay exit must carry ICMP (WireGuard, MASQUE or TrustTunnel)"),
                }
            }
            _ => bail!("outbound {outbound:?} does not carry ICMP"),
        }
    }

    /// `[MITM] http-capture`: send plain HTTP through the HTTP engine to record it.
    pub fn http_capture(&self) -> bool {
        self.http_capture
    }

    pub(crate) fn sniff_ports(&self, port: u16) -> (bool, bool, bool) {
        (
            self.sniff_tls.iter().any(|range| range.contains(port)),
            self.sniff_http.iter().any(|range| range.contains(port)),
            self.sniff_quic.iter().any(|range| range.contains(port)),
        )
    }

    pub fn rewrites(&self) -> &Arc<crate::rewrite::Rewrites> {
        &self.rewrites
    }

    /// Opens `target` through an outbound already decided on; `None` means rejected.
    pub async fn connect(&self, outbound: &str, target: &Target) -> Result<Option<BoxStream>> {
        Ok(self.open(outbound, target).await?.map(crate::stats::counted))
    }

    /// A service probe uses exactly the previewed decision and guard family, without
    /// connection-log or real-traffic quality registration.
    pub(crate) async fn open_probe_decided(&self, decision: &Decision, target: &Target) -> Result<Option<BoxStream>> {
        self.open_as(&decision.outbound, target, self.exit_family(decision))
            .await
            .map_err(|e| crate::connection_failure::tag(e, self.failure_stage(&decision.outbound), crate::connection_failure::Code::Handshake))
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
        *d.traffic.failure_stage.lock() = self.failure_stage(&d.outbound);
        let started = Instant::now();
        let opening = tokio::time::timeout(
            OPEN_TIMEOUT,
            crate::dns::privacy::because(
                crate::dns::privacy::Cause::new("rule", format!("{},{}", d.rule, d.policy)),
                self.open_as(&d.outbound, target, self.exit_family(d)),
            ),
        )
        .await;
        let result = match opening {
            Ok(result) => result,
            Err(elapsed) => Err(elapsed.into()),
        };
        match result {
            Ok(opened) => {
                if opened.is_some() {
                    self.record_connection_quality(&d.outbound, Some(started.elapsed().as_millis() as u64), d.traffic.clone());
                }
                if opened.is_none() {
                    d.traffic.end();
                }
                Ok(opened.map(|s| self.counted_live(s, self.live_meta(d, target, ctx))))
            }
            Err(error) => {
                let error = crate::connection_failure::tag(error, self.failure_stage(&d.outbound), crate::connection_failure::Code::Handshake);
                self.record_quality_failure(&d.outbound, &error);
                d.traffic.fail(&error, crate::connection_failure::Code::Handshake);
                Err(error)
            }
        }
    }

    pub(crate) fn failure_stage(&self, outbound: &str) -> crate::connection_failure::Stage {
        if matches!(self.outbounds.get(outbound), Some(Outbound::Direct | Outbound::BoundDirect(_))) {
            crate::connection_failure::Stage::Target
        } else {
            crate::connection_failure::Stage::Node
        }
    }

    fn record_connection_quality(&self, outbound: &str, connect_ms: Option<u64>, traffic: Arc<crate::conns::Traffic>) {
        let window = self.connection_quality.read().get(outbound).cloned();
        if let Some(window) = window {
            window.lock().record(crate::stats::quality::now(), connect_ms, traffic);
        }
    }

    fn record_quality_failure(&self, outbound: &str, error: &anyhow::Error) {
        let traffic = Arc::new(crate::conns::Traffic::default());
        *traffic.failure_stage.lock() = self.failure_stage(outbound);
        traffic.fail(error, crate::connection_failure::Code::Handshake);
        self.record_connection_quality(outbound, None, traffic);
    }

    /// The policy everything without a more specific rule goes to: the FINAL rule's in rule
    /// mode, the global outbound in global mode, DIRECT in direct mode.
    pub(crate) fn fallback_policy(&self) -> String {
        match self.mode() {
            Mode::Direct => "DIRECT".into(),
            Mode::Global => self.global_policy(),
            Mode::Rule => self.rules.iter().find(|r| matches!(r.matcher, Matcher::Final)).map_or_else(|| "DIRECT".into(), |r| r.policy.clone()),
        }
    }

    /// The node the fallback route reaches now, read from the current selections without
    /// advancing a load balancer; None when it picks per connection.
    pub(crate) fn fallback_node(&self) -> Option<String> {
        let mut node = self.fallback_policy();
        for _ in 0..16 {
            if self.outbounds.contains_key(&node) {
                return Some(node);
            }
            let g = self.group(&node)?;
            node = match &g.kind {
                GroupKind::LoadBalance => return None,
                GroupKind::Subnet { default, entries } => {
                    let network = self.network.read();
                    entries.iter().find(|(condition, _)| network.matches(condition)).map_or(default, |(_, policy)| policy).clone()
                }
                GroupKind::Smart { priorities } => {
                    let current = self.selected.read().get(&g.name).cloned()?;
                    self.quality.lock().candidates(&g.options, &current, None, priorities).first()?.clone()
                }
                _ => self.selected.read().get(&g.name)?.clone(),
            };
        }
        None
    }

    /// The exit layer's passive evidence (`netstate`): the fallback node's newest real
    /// connections (K1). DIRECT is the physical network, which the internet layer covers.
    /// Samples from before `since` (the current network generation began) do not count.
    pub(crate) fn exit_reading(&self, since: Instant) -> crate::stats::quality::ExitReading {
        use crate::stats::quality::{ExitOutcome, ExitReading};
        let Some(node) = self.fallback_node() else { return ExitReading::unknown() };
        let outcome = match self.outbounds.get(&node) {
            Some(Outbound::Direct | Outbound::BoundDirect(_)) => ExitOutcome::Forwarding,
            Some(Outbound::Reject) | None => ExitOutcome::Unknown,
            Some(_) => {
                self.connection_quality.read().get(&node).cloned().map_or(ExitOutcome::Unknown, |w| w.lock().exit_outcome(crate::stats::quality::now(), since))
            }
        };
        ExitReading { fingerprint: self.node_fingerprint(&node), node: Some(node), outcome, checked: false }
    }

    /// A digest of a node's whole definition line, so evidence about it is tied to exactly
    /// this definition and never shows its settings (passwords included).
    pub(crate) fn node_fingerprint(&self, name: &str) -> Option<String> {
        use sha2::{Digest, Sha256};
        let (_, def) = self.proxy_defs.iter().find(|(n, _)| n == name)?;
        let digest = Sha256::digest(def.to_line(name).as_bytes());
        Some(digest.iter().take(8).map(|b| format!("{b:02x}")).collect())
    }

    /// Whether an on-demand check through `node` can say anything (a proxy, not DIRECT or REJECT).
    pub(crate) fn checks_exit(&self, node: &str) -> bool {
        !matches!(self.outbounds.get(node), Some(Outbound::Direct | Outbound::BoundDirect(_) | Outbound::Reject) | None)
    }

    /// An exit check opens `target` through `outbound` itself, like a service probe: no
    /// connection log, no real-traffic quality.
    pub(crate) async fn open_probe_via(&self, outbound: &str, target: &Target) -> Result<Option<BoxStream>> {
        self.open_as(outbound, target, crate::guard::ExitFamily::Any)
            .await
            .map_err(|e| crate::connection_failure::tag(e, self.failure_stage(outbound), crate::connection_failure::Code::Handshake))
    }

    /// Every concrete outbound, plus aliases for each group's currently selected leaf.
    /// Resolving from one group snapshot avoids advancing load-balancers just to read stats.
    pub fn connection_quality_json(&self) -> serde_json::Value {
        let now = crate::stats::quality::now();
        let mut entries = serde_json::Map::new();
        for (name, window) in self.connection_quality.read().iter() {
            let mut entry = serde_json::to_value(window.lock().snapshot(now)).expect("quality summary serializes");
            entry["outbound"] = name.clone().into();
            entries.insert(name.clone(), entry);
        }
        let groups = self.groups();
        let selections: HashMap<_, _> = groups.iter().filter(|g| g.kind != "load-balance").map(|g| (g.name.as_str(), g.selected.as_str())).collect();
        for group in &groups {
            if self.outbounds.contains_key(&group.name) {
                continue;
            }
            let mut node = group.name.as_str();
            for _ in 0..16 {
                let Some(next) = selections.get(node) else {
                    break;
                };
                node = next;
            }
            if let Some(entry) = entries.get(node).cloned() {
                entries.insert(group.name.clone(), entry);
            }
        }
        entries.into()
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
    fn open_as<'a>(
        &'a self,
        outbound: &'a str,
        target: &'a Target,
        family: crate::guard::ExitFamily,
    ) -> Pin<Box<dyn Future<Output = Result<Option<BoxStream>>> + Send + 'a>> {
        Box::pin(crate::dns::privacy::using(self.dns(), crate::dns::privacy::Cause::new("outbound", outbound), async move {
            use crate::guard::ExitFamily;
            let pinned = crate::script::pinned(&target.host_str(), target.port).map(|ip| Target { host: Host::Ip(ip), port: target.port });
            let target = pinned.as_ref().unwrap_or(target);
            self.refuse_fake_dial(outbound, target)?;
            let proxied = !matches!(self.outbounds.get(outbound), Some(Outbound::Reject | Outbound::Direct) | None);
            // A node that tunnels addresses (WireGuard, MASQUE) needs the name resolved first.
            // A guarded name is resolved through that same node, never by this machine's DNS.
            let resolved;
            let target = match &target.host {
                Host::Domain(name) if proxied && family != ExitFamily::Any => {
                    let ip = crate::guard::resolve_through(self, outbound, name, family)
                        .await
                        .map_err(|e| crate::connection_failure::tag(e, crate::connection_failure::Stage::Target, crate::connection_failure::Code::Dns))
                        .with_context(|| format!("resolving guarded {name} through {outbound} for an {} exit", family.name()))?;
                    resolved = Target { host: Host::Ip(ip), port: target.port };
                    &resolved
                }
                Host::Domain(name) if !self.guard.is_empty() && self.guard.domain_guard(name).is_some() && self.resolves_locally(outbound) => {
                    let ip = crate::guard::resolve_through(self, outbound, name, ExitFamily::Any)
                        .await
                        .map_err(|e| crate::connection_failure::tag(e, crate::connection_failure::Stage::Target, crate::connection_failure::Code::Dns))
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
        }))
    }

    fn open_measured<'a>(&'a self, outbound: &'a str, target: &'a Target) -> Pin<Box<dyn Future<Output = Result<Option<BoxStream>>> + Send + 'a>> {
        Box::pin(async move {
            let start = Instant::now();
            let result = self.open_raw(outbound, target).await;
            if !self.smart_node(outbound) {
                return result;
            }
            match result {
                Ok(Some(stream)) => Ok(Some(crate::policy::observed_stream(stream, self.quality.clone(), outbound, target, start))),
                Err(error) => {
                    self.quality.lock().record(outbound, Some(&target.host_str()), None);
                    Err(error)
                }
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
            let remote_v6 =
                REMOTE_V6.try_with(|v| *v).unwrap_or(false) && !matches!(self.outbounds.get(outbound), Some(Outbound::Direct | Outbound::BoundDirect(_)));
            if !self.ipv6 && !remote_v6 && matches!(target.host, Host::Ip(IpAddr::V6(_))) {
                bail!("IPv6 is disabled in the current profile");
            }
            #[cfg(test)]
            {
                let queued = self.test_streams.lock().as_mut().map(|streams| streams.pop_front());
                if let Some(queued) = queued {
                    let (expected, stream) = queued.ok_or_else(|| anyhow!("test stream queue empty"))?;
                    anyhow::ensure!(expected == outbound, "unexpected test outbound {outbound}");
                    let delay = self.test_open_delays.lock().pop_front();
                    if let Some(delay) = delay {
                        tokio::time::sleep(delay).await;
                    }
                    return Ok(Some(stream));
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
            if self.is_proxy(outbound) && !self.resolves_locally(outbound) && matches!(target.host, Host::Domain(_)) {
                crate::dns::privacy::domain_handoff();
            }
            Ok(Some(stream))
        })
    }

    pub(crate) fn dns(&self) -> Arc<crate::dns::Resolver> {
        self.dns.clone()
    }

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
                    if uses.last().map(|(i, _, _)| *i) != Some(index + 1) {
                        uses.push((index + 1, rule.matcher.to_string(), rule.policy.clone()));
                    }
                }
            }
        }
        out
    }

    pub fn rule_sets(&self) -> Vec<Arc<crate::ruleset::RuleSet>> {
        let mut sets = self.dns.rule_sets();
        for rule in &self.rules {
            rule.matcher.collect_rule_sets(&mut sets);
        }
        sets
    }

    pub fn groups(&self) -> Vec<GroupStatus> {
        let selected = self.selected.read();
        let latency = self.latency.read();
        self.groups
            .iter()
            .map(|g| GroupStatus {
                name: g.name.clone(),
                kind: kind_name(&g.kind),
                // Load-balance picks per connection, so there is no single selection.
                selected: if g.kind == GroupKind::LoadBalance {
                    "*".to_string()
                } else if let GroupKind::Subnet { default, entries } = &g.kind {
                    let network = self.network.read();
                    entries.iter().find(|(condition, _)| network.matches(condition)).map_or(default, |(_, policy)| policy).clone()
                } else if let GroupKind::Smart { priorities } = &g.kind {
                    self.quality.lock().candidates(&g.options, &selected[&g.name], None, priorities)[0].clone()
                } else {
                    selected[&g.name].clone()
                },
                options: g.options.iter().map(|o| OptionStatus { name: o.clone(), result: latency.get(o).cloned() }).collect(),
                url: g.url.clone(),
                interval: g.interval_secs,
                note: g.note,
                tolerance: if let GroupKind::UrlTest { tolerance_ms, .. } = g.kind { Some(tolerance_ms) } else { None },
                latency_metric: if let GroupKind::UrlTest { metric, .. } = g.kind { Some(metric) } else { None },
                parameters: match &g.kind {
                    GroupKind::LoadBalance if g.strategy.is_some() => vec![format!("strategy={}", g.strategy.unwrap().name())],
                    GroupKind::Subnet { default, entries } => {
                        std::iter::once(format!("default={default}")).chain(entries.iter().map(|(condition, policy)| format!("{condition}={policy}"))).collect()
                    }
                    GroupKind::Smart { priorities } if !priorities.is_empty() => vec![format!(
                        "policy-priority=\"{}\"",
                        priorities.iter().map(|(pattern, factor)| format!("{pattern}:{factor}")).collect::<Vec<_>>().join(";")
                    )],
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
        let selected = self.selected.read();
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
            if state.contains_key(root.name.as_str()) {
                continue;
            }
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
                if self.group(child).is_none() {
                    continue;
                }
                match state.get(child) {
                    Some(1) => bail!("policy loop: group {child:?} can reach itself through {name:?}"),
                    Some(_) => {}
                    None => {
                        state.insert(child, 1);
                        stack.push((child, edges(child), 0));
                    }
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
        fn height<'a>(
            router: &'a Router,
            selected: &'a HashMap<String, String>,
            name: &'a str,
            stack: &mut Vec<&'a str>,
            memo: &mut HashMap<&'a str, usize>,
        ) -> Result<usize> {
            let Some(group) = router.group(name) else { return Ok(0) };
            let fail = || anyhow!("subnet policy path contains a loop or exceeds 16 groups at {name:?}");
            if let Some(&h) = memo.get(name) {
                return if stack.len() + h > 16 { Err(fail()) } else { Ok(h) };
            }
            if stack.len() >= 16 || stack.contains(&name) {
                return Err(fail());
            }
            stack.push(name);
            let mut below = 0;
            if group.kind == GroupKind::Select {
                below = height(router, selected, &selected[name], stack, memo)?;
            } else {
                for option in &group.options {
                    below = below.max(height(router, selected, option, stack, memo)?);
                }
            }
            stack.pop();
            memo.insert(name, below + 1);
            Ok(below + 1)
        }
        let selected = self.selected.read();
        let mut memo = HashMap::new();
        for group in self.groups.iter().filter(|g| matches!(g.kind, GroupKind::Subnet { .. })) {
            height(self, &selected, &group.name, &mut Vec::new(), &mut memo)?;
        }
        Ok(())
    }

    /// Install saved choices together: applying them one at a time can temporarily
    /// form a cycle with a default choice even when the complete saved graph is valid.
    fn selections_valid(&self) -> bool {
        self.groups
            .iter()
            .all(|group| self.resolve(&group.name).is_ok() && (group.kind != GroupKind::Relay || self.relay_nodes(&group.name, &mut Vec::new()).is_ok()))
            && self.validate_subnet_paths().is_ok()
            && self.validate_group_cycles().is_ok()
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

    /// Saved choices with a template's renamed groups under their new names: a choice saved
    /// for a group that was folded into another becomes that group's choice, unless it has
    /// one of its own (the first old group listed wins), and a choice of a renamed group
    /// points at its new name.
    fn follow_renames(&self, saved: &std::collections::BTreeMap<String, String>) -> std::collections::BTreeMap<String, String> {
        let mut out = saved.clone();
        if self.group_renames.is_empty() {
            return out;
        }
        let renamed = |name: &String| self.group_renames.iter().find(|(old, _)| old == name).map_or_else(|| name.clone(), |(_, new)| new.clone());
        for value in out.values_mut() {
            *value = renamed(value);
        }
        for (old, new) in &self.group_renames {
            if out.contains_key(new) || self.groups.iter().any(|g| &g.name == old) {
                continue;
            }
            if let Some(choice) = saved.get(old) {
                out.insert(new.clone(), renamed(choice));
            }
        }
        out
    }

    /// Restores saved choices. A chosen node that is gone under its old name is found
    /// again by identity when exactly one option of the group is that server.
    pub fn restore_selections_by_identity(&self, saved: &std::collections::BTreeMap<String, String>, identities: &std::collections::BTreeMap<String, String>) {
        let previous = self.selected.read().clone();
        let saved = &self.follow_renames(saved);
        {
            let mut selected = self.selected.write();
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
            *self.selected.write() = previous;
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
        let previous = self.selected.write().insert(group.to_string(), option.to_string());
        let validated = self.resolve(group).and_then(|_| {
            self.validate_subnet_paths()?;
            self.validate_group_cycles()?;
            for relay in self.groups.iter().filter(|g| g.kind == GroupKind::Relay) {
                self.relay_nodes(&relay.name, &mut Vec::new())?;
            }
            Ok(())
        });
        if let Err(e) = validated {
            self.selected.write().insert(group.to_string(), previous.unwrap());
            return Err(e);
        }
        info!("group {group} -> {option}");
        if previous.as_deref() != Some(option) {
            crate::live::policies_changed();
            self.reroute_guarded("a group switched nodes");
        }
        Ok(())
    }

    /// Stops background enforcement and sampling without touching existing streams.
    /// Rule downloads share the same retirement barrier as audits and probes: a
    /// long-lived old data-plane connection must not keep its refresh job active.
    pub(crate) fn spawn_rule_set_refresh(self: &Arc<Self>, interval: Duration, path: &str) {
        self.maintenance.spawn(crate::ruleset::refresh_task(self.rule_sets(), interval, path.to_string()));
    }

    pub(crate) fn retire(&self) {
        self.maintenance.retire();
    }

    /// Background events belong to the active configuration, unlike request hooks
    /// which may finish on an old connection after a reload.
    pub(crate) async fn script_event(&self, script: &crate::script::ScriptConfig, globals: serde_json::Value) {
        use crate::script::ScriptExecutor;
        self.maintenance.run(self.scripts.execute(script, globals)).await;
    }

    /// `subnet` groups and `[Network DNS]` both follow the outgoing network.
    fn watches_network(&self) -> bool {
        self.scripts.scripts.iter().any(|s| s.enabled && s.kind == "event" && s.event_name.as_deref() == Some("network-changed"))
            || self.groups.iter().any(|g| matches!(g.kind, GroupKind::Subnet { .. }))
            || crate::dns::resolver().follows_network()
            || !self.guard.is_empty()
    }

    pub async fn refresh_network_environment(&self) {
        self.update_network_environment(true).await;
    }

    /// Reads the network again; true when it is not the one seen before.
    async fn refresh_network_environment_changed(&self) -> bool {
        let before = self.network.read().clone();
        self.update_network_environment(true).await;
        *self.network.read() != before
    }

    async fn update_network_environment(&self, force: bool) {
        let _singleflight = self.network_refresh.lock().await;
        if !force && self.network_initialized.load(std::sync::atomic::Ordering::Acquire) {
            return;
        }
        if !self.watches_network() {
            self.network_initialized.store(true, std::sync::atomic::Ordering::Release);
            return;
        }
        // An unreadable moment is not another network: keep the one seen before. With no
        // reading yet (a sandbox that cannot reach configd), start from "no network" as
        // before, so DNS and subnet groups still get a network to follow.
        let Ok(Some(mut network)) = tokio::task::spawn_blocking(crate::policy::NetworkEnvironment::capture).await else {
            debug!("the outgoing network could not be read; keeping the previous reading");
            if !self.network_initialized.load(std::sync::atomic::Ordering::Acquire) {
                self.set_network_environment(Default::default());
            }
            return;
        };
        // While Wi-Fi renegotiates its link (quality flipping between good and poor) one
        // reading can miss the network name, router or address and look like another network,
        // which would drop every checked exit and close guarded connections. Another network
        // is believed only when a second reading a moment later still shows it.
        let initialized = self.network_initialized.load(std::sync::atomic::Ordering::Acquire);
        if initialized && network.moved_from(&self.network.read()) {
            tokio::time::sleep(NETWORK_CONFIRM).await;
            let Ok(Some(again)) = tokio::task::spawn_blocking(crate::policy::NetworkEnvironment::capture).await else { return };
            if !again.moved_from(&self.network.read()) {
                info!("ignored a momentary network reading on {} ({})", network.interface, network.changes(&self.network.read()).join(", "));
            }
            network = again;
        }
        self.set_network_environment(network);
    }

    /// Injection point for platform network notifications and deterministic routing tests.
    pub fn set_network_environment(&self, environment: crate::policy::NetworkEnvironment) {
        let mut network = self.network.write();
        if *network != environment {
            let changes = environment.changes(&network);
            info!("outgoing network environment changed on {} ({})", environment.interface, changes.join(", "));
            if self.network_initialized.load(std::sync::atomic::Ordering::Acquire) {
                // On another network this machine's own address may differ, and guarded
                // connections are checked again from scratch. The same network seen again
                // (Wi-Fi roaming, IPv6 temporary addresses) keeps the checked exits and the
                // open connections; only the own address is looked up again.
                if environment.moved_from(&network) {
                    self.guard.invalidate_all();
                } else {
                    self.guard.forget_real();
                }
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
        *self.mode.write() = old.mode();
        // Compare the full canonical proxy definition in memory. It includes server,
        // credentials and transport options; never log these identity strings.
        let unchanged: std::collections::HashSet<String> = self
            .proxy_defs
            .iter()
            .filter(|(name, definition)| {
                self.smart_node(name)
                    && old
                        .proxy_defs
                        .iter()
                        .any(|(old_name, old_definition)| old_name == name && old_definition.to_line("identity") == definition.to_line("identity"))
            })
            .map(|(name, _)| name.clone())
            .collect();
        let quality = old.quality.lock().retained(&unchanged);
        *self.quality.lock() = quality;
        let same_node = |name: &str| {
            self.proxy_defs.iter().any(|(n, d)| n == name && old.proxy_defs.iter().any(|(o, od)| o == name && od.to_line("identity") == d.to_line("identity")))
        };
        for (name, window) in self.connection_quality.write().iter_mut() {
            if name == "DIRECT" || same_node(name) {
                if let Some(previous) = old.connection_quality.read().get(name) {
                    *window = previous.clone();
                }
            }
        }
        self.guard.inherit(&old.guard, &same_node);
        if old.network_initialized.load(std::sync::atomic::Ordering::Acquire) {
            self.set_network_environment(old.network.read().clone());
        }
        if let Some(global) = old.global_policy.read().clone().filter(|g| self.global_options().contains(g)) {
            *self.global_policy.write() = Some(global);
        }
        let old_selected = old.selected.read().clone();
        let mut selected = self.selected.write();
        for g in self.groups.iter().filter(|g| g.kind != GroupKind::LoadBalance) {
            if let Some(prev) = old_selected.get(&g.name).filter(|p| g.options.contains(p)) {
                selected.insert(g.name.clone(), prev.clone());
            }
        }
        drop(selected);
        if !self.selections_valid() {
            // A carried-over choice formed a loop with the new groups; fall back to defaults.
            let mut selected = self.selected.write();
            for g in &self.groups {
                selected.insert(g.name.clone(), g.options[0].clone());
            }
        }
        *self.test_history.write() = old.test_history();
        let old_latency = old.latency.read();
        let mut latency = self.latency.write();
        for g in &self.groups {
            for o in &g.options {
                if let Some(l) = old_latency.get(o) {
                    latency.insert(o.clone(), l.clone());
                }
            }
        }
    }
}

impl Router {
    /// The record of every node test (`/v1/nodes/history`).
    pub fn test_history(&self) -> Arc<crate::stats::node_tests::History> {
        self.test_history.read().clone()
    }

    /// Keeps test records beside the profile at `config` (`stats::node_tests::path_for`); a path
    /// that is not a file keeps them in memory only.
    pub fn attach_test_history(&self, config: &str) {
        if let Some(file) = crate::stats::node_tests::path_for(config) {
            self.test_history().attach(file);
        }
    }
}

#[cfg(test)]
impl Router {
    /// Tests read this clock instead of the machine's; the test history starts over with it.
    pub(crate) fn set_clock(&self, clock: crate::stats::node_tests::Clock) {
        *self.test_history.write() = Arc::new(crate::stats::node_tests::History::new(clock));
    }

    /// Replaces the egress guard's network probe: (node, url) -> exit address.
    pub(crate) fn set_guard_probe(&mut self, probe: crate::guard::ProbeFn) {
        self.guard.probe = Some(probe);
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

/// Points enhanced mode's tunnel routes back at its utun when another program moved them,
/// and tells the app who it was (`takeover` on the live feed).
async fn reclaim_tunnel_routes() {
    let Ok(found) = tokio::task::spawn_blocking(|| {
        crate::sysnet::reclaim_routes()
            .into_iter()
            .map(|t| {
                let pid = crate::process::utun_owner(&t.interface);
                (t, pid, pid.and_then(crate::process::path_of))
            })
            .collect::<Vec<_>>()
    })
    .await
    else {
        return;
    };
    if found.is_empty() {
        return;
    }
    let items: Vec<serde_json::Value> = found
        .iter()
        .map(|(t, pid, path)| {
            serde_json::json!({
                "net": t.net, "interface": t.interface, "restored": t.restored, "pid": pid, "process_path": path,
            })
        })
        .collect();
    crate::live::publish("takeover", &serde_json::json!({ "kind": "routes", "items": items }).to_string());
}

/// Puts enhanced mode's scoped default route back when the network dropped it (see
/// `sysnet::refresh_pinned`). Nothing outside enhanced mode. Another interface means the
/// app must restart enhanced mode: say so on the log and the live feed.
async fn repair_pinned_route() {
    if let Ok(Some(crate::sysnet::NetworkVerdict::Restart)) = tokio::task::spawn_blocking(crate::sysnet::refresh_pinned).await {
        warn!("the interface enhanced mode is pinned to is gone; enhanced mode needs a restart");
        crate::problem::set("interface", Some(crate::problem::Problem::new(crate::problem::Code::TunInterfaceGone)));
        crate::live::publish("network", "{\"restart\":true}");
    }
}
