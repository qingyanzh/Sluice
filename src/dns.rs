//! DNS: fake-IP answers for TUN mode, and a resolver that bypasses the system one.
//!
//! The resolver speaks plain UDP, DNS over HTTPS (h2), DNS over TLS and DNS over QUIC,
//! queries every upstream at once and keeps the fastest answer, caches answers for as
//! long as their TTL allows, and honours the `[Host]` section (static addresses and
//! per-domain upstreams).

use crate::config::Config;
use crate::reload::RouterHandle;
use crate::util::{udp_socket, udp_socket_std, BoxStream, Target};
use anyhow::{anyhow, bail, Context, Result};
use bytes::Bytes;
use log::debug;
use parking_lot::{Mutex, RwLock};
use rand::Rng;
use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

pub(crate) mod https;
pub(crate) mod privacy;

mod cache;
mod fallback;
mod hosts;
#[cfg(test)]
mod privacy_tests;
mod upstream;
mod wire;

pub use cache::*;
pub use fallback::*;
pub use hosts::*;
pub use upstream::*;
pub use wire::*;

const TYPE_A: u16 = 1;

const TYPE_AAAA: u16 = 28;

const TYPE_OPT: u16 = 41;

const TYPE_SVCB: u16 = 64;

const TYPE_HTTPS: u16 = 65;

const FAKE_TTL: u32 = 1;

const STATIC_TTL: u32 = 60;

/// How long an answer without records (NXDOMAIN, NODATA) is cached.
const NEGATIVE_TTL: u32 = 30;

const MAX_TTL: u32 = 86400;

const UPSTREAM_TIMEOUT: Duration = Duration::from_secs(3);

const MAX_CACHE: usize = 4096;

/// Answers DNS for enhanced mode: names get addresses from the fake-IP pool
/// ([`crate::fakeip::Pool`], which also remembers what each one stands for).
pub struct FakeDns {
    pool: Arc<crate::fakeip::Pool>,
    upstream: Vec<SocketAddr>,
}

impl FakeDns {
    /// With a pool of its own, kept in memory (tests, probes).
    pub fn new(net: Ipv4Addr, prefix: u8, upstream: Vec<SocketAddr>) -> Self {
        FakeDns::with_pool(Arc::new(crate::fakeip::Pool::new(net, prefix)), upstream)
    }

    /// Answering from `pool`, the one installed for the running enhanced mode.
    pub fn with_pool(pool: Arc<crate::fakeip::Pool>, upstream: Vec<SocketAddr>) -> Self {
        FakeDns { pool, upstream }
    }

    pub fn pool(&self) -> &Arc<crate::fakeip::Pool> {
        &self.pool
    }

    pub fn addr(&self, offset: u32) -> Ipv4Addr {
        self.pool.addr(offset)
    }

    pub fn contains(&self, ip: Ipv4Addr) -> bool {
        self.pool.contains(ip)
    }

    pub fn lookup(&self, ip: Ipv4Addr) -> Option<String> {
        self.pool.lookup(ip)
    }

    /// The fake address for `name` (see [`crate::fakeip::Pool::alloc`]).
    pub fn alloc(&self, name: &str) -> Ipv4Addr {
        self.pool.alloc(name)
    }

    /// Whether a UDP packet to `dst` is a DNS query Sluice should answer (`hijack-dns`).
    pub fn hijacks(&self, dst: SocketAddr) -> bool {
        let r = resolver();
        if r.hijack.is_empty() {
            return dst.port() == 53;
        }
        dst.ip() == IpAddr::V4(self.addr(2)) || r.hijack.iter().any(|(ip, port)| *port == dst.port() && ip.is_none_or(|ip| ip == dst.ip()))
    }

    /// Answers a query received on the TUN. `[Host]` entries come first: static ones are
    /// answered as written, per-domain servers are asked for the real answer. Otherwise A
    /// gets a fake address, AAAA, SVCB and HTTPS get nothing (so apps fall back to IPv4 and to
    /// A), and everything else goes to the real upstream.
    pub async fn handle(&self, query: &[u8]) -> Option<Vec<u8>> {
        let router = current_router();
        self.handle_routed(query, router.as_deref()).await
    }

    pub(crate) async fn handle_routed(&self, query: &[u8], router: Option<&crate::router::Router>) -> Option<Vec<u8>> {
        if let Some(router) = router {
            return privacy::using(router.dns(), privacy::Cause::new("entry", "fake_dns"), self.handle_routed_inner(query, Some(router))).await;
        }
        self.handle_routed_inner(query, None).await
    }

    async fn handle_routed_inner(&self, query: &[u8], router: Option<&crate::router::Router>) -> Option<Vec<u8>> {
        if let (Some(router), Some(q)) = (router, parse_question(query)) {
            let guard = router.guard();
            if q.qtype == TYPE_HTTPS && guard.config.ech && guard.config.local_dns && guard.domain_guard(&q.name).is_some() {
                return Some(match https::answer(router, query, &q).await {
                    Ok(answer) => answer,
                    Err(error) => {
                        debug!("guarded HTTPS {}: {error:#}", q.name);
                        build_response(query, &q, &[], FAKE_TTL)
                    }
                });
            }
        }
        self.handle_guarded(query, router.map(crate::router::Router::guard)).await
    }

    pub(crate) async fn handle_guarded(&self, query: &[u8], guard: Option<&crate::guard::Guard>) -> Option<Vec<u8>> {
        let q = parse_question(query)?;
        // An egress-guarded name is never asked upstream, whatever the type or `[Host]`
        // says: A gets a fake address, everything else (AAAA, HTTPS/SVCB with ECH keys)
        // gets nothing, so the name stays visible to the guard and no resolver learns it.
        if guard.is_some_and(|guard| guard.config.local_dns && guard.domain_guard(&q.name).is_some()) {
            return Some(match q.qtype {
                TYPE_A => {
                    privacy::fake_answer();
                    build_response(query, &q, &[IpAddr::V4(self.alloc(&q.name))], FAKE_TTL)
                }
                _ => build_response(query, &q, &[], FAKE_TTL),
            });
        }
        let r = resolver();
        if r.hosts.lookup(&q.name).is_some() {
            return r.query(query).await.ok();
        }
        if let Some(pattern) = r.always_real_pattern(&q.name) {
            return privacy::because(privacy::Cause::new("always_real_ip", pattern), r.query(query)).await.ok();
        }
        match q.qtype {
            TYPE_A => {
                let ip = self.alloc(&q.name);
                privacy::fake_answer();
                Some(build_response(query, &q, &[IpAddr::V4(ip)], FAKE_TTL))
            }
            // SVCB and HTTPS records carry the server's real addresses as hints: an app that
            // connects to one is seen by its address, and no rule on the name applies. With no
            // record it asks for A and gets the fake one.
            TYPE_AAAA | TYPE_SVCB | TYPE_HTTPS => Some(build_response(query, &q, &[], FAKE_TTL)),
            _ => match r.query(query).await {
                Ok(resp) => Some(resp),
                // The live egress servers: they follow a same-interface network change.
                Err(_) => {
                    let live = crate::util::egress_dns();
                    privacy::because(privacy::Cause::new("config", "fake-dns-fallback"), exchange(query, if live.is_empty() { &self.upstream } else { &live }))
                        .await
                        .ok()
                }
            },
        }
    }
}

// ---------------------------------------------------------------- wire format

tokio::task_local! {
    /// Set while connecting to an encrypted server: names resolved then (the server's
    /// own, or a proxy's) use plain upstreams only, so DoH can't wait on itself.
    static BOOTSTRAP: ();
    static BOOTSTRAP_SERVER: ();
    static BOOTSTRAP_SYSTEM: ();
    static PROXY_ENDPOINT: ();
    static DNS_OUTBOUND: Option<String>;
    static BUILD_RESOLVER: Arc<Resolver>;
}

pub(crate) async fn bootstrap_with<T>(resolver: Arc<Resolver>, future: impl std::future::Future<Output = T>) -> T {
    BUILD_RESOLVER.scope(resolver, BOOTSTRAP.scope((), future)).await
}

pub(crate) async fn for_proxy_endpoint<T, F>(resolve: impl Fn() -> F) -> Result<T>
where
    F: std::future::Future<Output = Result<T>>,
{
    privacy::because(privacy::Cause::new("purpose", "proxy_endpoint"), for_proxy_endpoint_inner(resolve)).await
}

async fn for_proxy_endpoint_inner<T, F>(resolve: impl Fn() -> F) -> Result<T>
where
    F: std::future::Future<Output = Result<T>>,
{
    let resolver = resolver();
    let scoped = !resolver.bootstrap.is_empty()
        || resolver.follow_outbound
        || resolver.rules.iter().any(|rule| rule.outbound.as_deref().is_some_and(|policy| policy != "DIRECT"));
    if !scoped {
        return resolve().await;
    }
    let lookup = BOOTSTRAP.scope((), PROXY_ENDPOINT.scope((), resolve()));
    if !resolver.bootstrap_system_fallback || resolver.bootstrap.is_empty() || BOOTSTRAP_SERVER.try_with(|_| ()).is_ok() {
        return lookup.await;
    }
    match tokio::time::timeout(Duration::from_millis(1500), lookup).await {
        Ok(Ok(addresses)) => Ok(addresses),
        _ => BOOTSTRAP
            .scope((), PROXY_ENDPOINT.scope((), BOOTSTRAP_SYSTEM.scope((), resolve())))
            .await
            .context("configured proxy bootstrap DNS and system fallback failed"),
    }
}

fn bootstrapping() -> bool {
    BOOTSTRAP.try_with(|_| ()).is_ok()
}

/// A and AAAA records for `name` from `servers` only (a DIRECT policy's own interface DNS).
pub async fn lookup_via(name: &str, servers: &[SocketAddr]) -> Result<Vec<IpAddr>> {
    lookup_for(name, servers, privacy::Cause::new("config", "dns-follow-interface")).await
}

/// `netstate`'s web-login check: the physical network's own DNS servers, never Sluice's.
pub(crate) async fn lookup_physical(name: &str, servers: &[SocketAddr]) -> Result<Vec<IpAddr>> {
    lookup_for(name, servers, privacy::Cause::new("purpose", "network_check")).await
}

async fn lookup_for(name: &str, servers: &[SocketAddr], cause: privacy::Cause) -> Result<Vec<IpAddr>> {
    let mut ips = Vec::new();
    let types: &[u16] = if resolver().ipv6_enabled() { &[TYPE_A, TYPE_AAAA] } else { &[TYPE_A] };
    for &qtype in types {
        let (id, query) = build_query(name, qtype)?;
        if let Ok(reply) = privacy::because(cause.clone(), exchange(&query, servers)).await {
            if be16(&reply, 0) == Some(id) {
                ips.extend(answer_ips(&reply));
            }
        }
    }
    if ips.is_empty() {
        bail!("{name}: no answer from the interface DNS {servers:?}");
    }
    Ok(ips)
}

#[cfg(test)]
tokio::task_local! {
    /// Accept a loopback test server's self-signed certificate.
    static DOH3_TEST_INSECURE: ();
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RuleConfig {
    #[serde(rename = "match")]
    pub matcher: String,
    pub servers: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub outbound: Option<String>,
}

struct DnsRule {
    matcher: crate::rule::Matcher,
    servers: Vec<Arc<Upstream>>,
    outbound: Option<String>,
}

fn is_dns_matcher(rule: &crate::rule::Matcher) -> bool {
    use crate::rule::Matcher;
    match rule {
        Matcher::Final
        | Matcher::Domain(_)
        | Matcher::DomainSuffix(_)
        | Matcher::DomainKeyword(_)
        | Matcher::DomainRegex(_)
        | Matcher::DomainWildcard { .. }
        | Matcher::GeoSite { .. } => true,
        Matcher::RuleSet { set, .. } => {
            // Of a list with other conditions too, its domains are what a lookup can meet.
            !matches!(set.kind, crate::ruleset::SetKind::IpCidrs | crate::ruleset::SetKind::GeoIpDat)
        }
        Matcher::And(rules) | Matcher::Or(rules) => rules.iter().all(is_dns_matcher),
        Matcher::Not(rule) => is_dns_matcher(rule),
        _ => false,
    }
}

fn domain_rule_matches(rule: &crate::rule::Matcher, name: &str) -> Option<bool> {
    use crate::rule::Matcher;
    match rule {
        Matcher::Final => Some(true),
        Matcher::GeoSite { tag, set } => {
            let data = set.data.read();
            data.geosite_loaded.then(|| data.match_domain(name) != tag.starts_with('!'))
        }
        Matcher::RuleSet { set, .. } => {
            let data = set.data.read();
            let listed = |rule: &Matcher| is_dns_matcher(rule) && domain_rule_matches(rule, name) == Some(true);
            data.loaded.then(|| data.match_domain(name) || data.others().iter().any(listed))
        }
        Matcher::And(rules) => rules.iter().try_fold(true, |matched, rule| Some(matched && domain_rule_matches(rule, name)?)),
        Matcher::Or(rules) => rules.iter().try_fold(false, |matched, rule| Some(matched || domain_rule_matches(rule, name)?)),
        Matcher::Not(rule) => domain_rule_matches(rule, name).map(|matched| !matched),
        _ => Some(rule.match_domain(name)),
    }
}

fn script_allowed(proxy_endpoint: bool) -> bool {
    !bootstrapping() && !proxy_endpoint && !crate::script::internal()
}

pub struct Resolver {
    privacy: Arc<Mutex<privacy::Evidence>>,
    scripts: RwLock<std::sync::Weak<crate::script::ScriptHost>>,
    ipv6: bool,
    dns_ipv6: bool,
    always_real_ip: Vec<String>,
    /// `dns-server`: plain servers, also used to look up encrypted servers' names.
    plain: Vec<Arc<Upstream>>,
    bootstrap: Vec<Arc<Upstream>>,
    bootstrap_system_fallback: bool,
    proxy_endpoint_cache: Mutex<Cache>,
    rules: Vec<DnsRule>,
    fallback: Option<Fallback>,
    /// `encrypted-dns-server`: used instead of `plain` when set.
    encrypted: Vec<Arc<Upstream>>,
    hosts: Hosts,
    /// `[Host]` servers, keyed by their text, so their connections are reused.
    per_domain: HashMap<String, Arc<Upstream>>,
    follow_outbound: bool,
    /// `hijack-dns`: (address or any, port).
    hijack: Vec<(Option<IpAddr>, u16)>,
    /// `[Network DNS]`, in order; the first entry matching the current network replaces
    /// `dns-server` / `encrypted-dns-server`.
    networks: Vec<NetworkDns>,
    /// Index into `networks` of the entry for the current network.
    network: RwLock<Option<usize>>,
}

struct NetworkDns {
    condition: String,
    plain: Vec<Arc<Upstream>>,
    encrypted: Vec<Arc<Upstream>>,
}

/// The addresses in `dns-server`, which enhanced mode asks before the resolver runs. Encrypted
/// servers there are the resolver's alone.
pub fn plain_servers(list: &[String]) -> Result<Vec<SocketAddr>> {
    let mut plain = Vec::new();
    for server in list {
        if let Server::Udp(address) = Server::parse(server).with_context(|| format!("bad dns-server {server:?}"))? {
            plain.push(address);
        }
    }
    Ok(plain)
}

fn parse_hijack(s: &str) -> Result<(Option<IpAddr>, u16)> {
    let (h, port) = host_port(s.trim(), 53)?;
    if h == "*" {
        return Ok((None, port));
    }
    Ok((Some(h.parse().with_context(|| format!("bad hijack-dns entry {s:?}"))?), port))
}

impl Resolver {
    pub fn new(cfg: &Config) -> Result<Self> {
        let g = &cfg.general;
        let servers = |list: &[String]| -> Result<Vec<Arc<Upstream>>> {
            list.iter().map(|s| Server::parse(s).map(Upstream::new).with_context(|| format!("bad DNS server {s:?}"))).collect()
        };
        let plain = servers(&g.dns_server)?;
        let encrypted = servers(&g.encrypted_dns_server)?;
        if let Some(u) = encrypted.iter().find(|u| !u.server.is_encrypted()) {
            bail!("encrypted-dns-server {} is not https://, tls:// or quic://", u.server);
        }
        let mut networks = Vec::new();
        for (condition, list) in &cfg.network_dns {
            let list: Vec<String> = list.split(',').map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect();
            let (encrypted, plain): (Vec<_>, Vec<_>) =
                servers(&list).with_context(|| format!("[Network DNS] {condition}"))?.into_iter().partition(|u| u.server.is_encrypted());
            networks.push(NetworkDns { condition: condition.clone(), plain, encrypted });
        }
        let mut rules = Vec::new();
        let mut linker = crate::ruleset::inline::Linker::new(&cfg.rulesets);
        for config in &cfg.dns_rules {
            if config.servers.is_empty() {
                bail!("DNS rule requires a server");
            }
            let parsed = crate::rule::Rule::parse(&format!("{},DIRECT", config.matcher))?;
            let mut parsed = parsed;
            linker.link(&mut parsed.matcher)?;
            let matcher = crate::geosite::configure_rules(&[parsed], g.geosite_db.as_deref()).remove(0).matcher;
            if !is_dns_matcher(&matcher) {
                bail!("[DNS Rule] requires a domain condition or FINAL");
            }
            let servers = servers(&config.servers)?;
            if config.outbound.as_deref().is_some_and(|outbound| outbound != "DIRECT")
                && servers.iter().any(|up| !matches!(up.server, Server::Https { .. } | Server::Tls { .. }))
            {
                bail!("DNS rules with an explicit proxy require DoH or DoT");
            }
            rules.push(DnsRule { matcher, servers, outbound: config.outbound.clone() });
        }
        let bootstrap = servers(&g.dns_bootstrap)?;
        let hosts = Hosts::parse(&cfg.hosts)?;
        let mut per_domain = HashMap::new();
        for v in hosts.exact.values().chain(hosts.patterns.iter().map(|(_, v)| v)) {
            if let HostValue::Server(list) | HostValue::Alias(_, list) = v {
                for s in list {
                    per_domain.entry(s.to_string()).or_insert_with(|| Upstream::new(s.clone()));
                }
            }
        }
        Ok(Resolver {
            privacy: Default::default(),
            scripts: RwLock::new(std::sync::Weak::new()),
            ipv6: g.ipv6.unwrap_or(true),
            dns_ipv6: g.dns_ipv6.or(g.ipv6).unwrap_or(true),
            always_real_ip: g.always_real_ip.iter().map(|s| s.trim_end_matches('.').to_ascii_lowercase()).collect(),
            plain,
            bootstrap,
            bootstrap_system_fallback: g.dns_bootstrap_system_fallback,
            proxy_endpoint_cache: Mutex::new(Cache::default()),
            rules,
            fallback: cfg.dns_fallback.as_ref().map(|config| Fallback::new(config, cfg)).transpose()?,
            encrypted,
            hosts,
            per_domain,
            follow_outbound: g.encrypted_dns_follow_outbound_mode,
            hijack: g.hijack_dns.iter().map(|s| parse_hijack(s)).collect::<Result<_>>()?,
            networks,
            network: RwLock::new(None),
        })
    }

    pub(crate) fn rule_sets(&self) -> Vec<Arc<crate::ruleset::RuleSet>> {
        let mut sets = Vec::new();
        for rule in &self.rules {
            rule.matcher.collect_rule_sets(&mut sets);
        }
        if let Some(fallback) = &self.fallback {
            for rule in &fallback.domains {
                rule.collect_rule_sets(&mut sets);
            }
        }
        sets
    }

    /// Whether `[Network DNS]` is configured, so the network needs watching.
    pub fn follows_network(&self) -> bool {
        !self.networks.is_empty()
    }

    /// Picks the `[Network DNS]` entry for `env`. Returns true when that changed.
    pub fn apply_network(&self, env: &crate::policy::NetworkEnvironment) -> bool {
        let next = self.networks.iter().position(|n| env.matches(&n.condition));
        let mut current = self.network.write();
        if *current == next {
            return false;
        }
        *current = next;
        self.proxy_endpoint_cache.lock().flush();
        true
    }

    /// The `[Network DNS]` condition in effect, if any.
    pub fn network_condition(&self) -> Option<String> {
        (*self.network.read()).map(|i| self.networks[i].condition.clone())
    }

    fn always_real_pattern(&self, name: &str) -> Option<&str> {
        let name = name.trim_end_matches('.').to_ascii_lowercase();
        self.always_real_ip.iter().find(|pat| glob(pat.as_bytes(), name.as_bytes())).map(String::as_str)
    }

    fn empty() -> Self {
        Resolver {
            privacy: Default::default(),
            scripts: RwLock::new(std::sync::Weak::new()),
            ipv6: true,
            dns_ipv6: true,
            always_real_ip: Vec::new(),
            plain: Vec::new(),
            bootstrap: Vec::new(),
            bootstrap_system_fallback: false,
            proxy_endpoint_cache: Mutex::new(Cache::default()),
            rules: Vec::new(),
            fallback: None,
            encrypted: Vec::new(),
            hosts: Hosts::default(),
            per_domain: HashMap::new(),
            follow_outbound: false,
            hijack: Vec::new(),
            networks: Vec::new(),
            network: RwLock::new(None),
        }
    }

    /// Whether anything is configured beyond the system resolver.
    fn is_configured(&self) -> bool {
        self.fallback.is_some()
            || !self.dns_ipv6
            || !self.ipv6
            || !self.rules.is_empty()
            || !self.bootstrap.is_empty()
            || !self.plain.is_empty()
            || !self.encrypted.is_empty()
            || !self.hosts.is_empty()
            || !self.networks.is_empty()
    }

    /// The servers for a query about `name`, and whether they came from `[Host]`.
    fn upstreams_for(&self, name: &str) -> Vec<Arc<Upstream>> {
        let boot = bootstrapping();
        if boot && BOOTSTRAP_SYSTEM.try_with(|_| ()).is_ok() {
            return vec![Upstream::new(Server::System)];
        }
        if boot && !self.bootstrap.is_empty() && BOOTSTRAP_SERVER.try_with(|_| ()).is_err() {
            return self.bootstrap.clone();
        }

        if let Some(HostValue::Server(list)) = (!boot).then(|| self.hosts.lookup(name)).flatten() {
            return list.iter().filter_map(|s| self.per_domain.get(&s.to_string()).cloned()).collect();
        }
        if let Some(network) = (*self.network.read()).map(|i| &self.networks[i]) {
            if !network.encrypted.is_empty() && !boot {
                return network.encrypted.clone();
            }
            if !network.plain.is_empty() {
                return network.plain.clone();
            }
        }
        if !self.encrypted.is_empty() && !boot {
            return self.encrypted.clone();
        }
        if !self.plain.is_empty() {
            return self.plain.clone();
        }
        vec![Upstream::new(Server::System)]
    }

    fn privacy_source(&self, name: &str) -> privacy::Cause {
        use privacy::Cause;
        if bootstrapping() {
            if BOOTSTRAP_SYSTEM.try_with(|_| ()).is_ok() {
                return Cause::new("config", "dns-bootstrap-system-fallback");
            }
            if !self.bootstrap.is_empty() && BOOTSTRAP_SERVER.try_with(|_| ()).is_err() {
                return Cause::new("config", "dns-bootstrap-server");
            }
            if let Some(index) = *self.network.read() {
                if !self.networks[index].plain.is_empty() {
                    return Cause::new("network_dns", &self.networks[index].condition);
                }
            }
            return Cause::new("config", "dns-server");
        }
        if self.hosts.exact.contains_key(name) {
            return Cause::new("host", name);
        }
        if let Some((pattern, _)) = self.hosts.patterns.iter().find(|(p, _)| glob(p.as_bytes(), name.as_bytes())) {
            return Cause::new("host", pattern);
        }
        if let Some(condition) = self.network_condition() {
            return Cause::new("network_dns", condition);
        }
        Cause::new("config", if self.encrypted.is_empty() { "dns-server" } else { "encrypted-dns-server" })
    }

    /// Answers a raw DNS query: `[Host]` static entries, then the cache, then all
    /// upstreams at once (the first good answer wins).
    pub(crate) fn script_servers(&self) -> Vec<String> {
        self.plain.iter().chain(&self.encrypted).map(|s| s.server.to_string()).collect()
    }

    pub(crate) fn set_scripts(&self, host: &Arc<crate::script::ScriptHost>) {
        *self.scripts.write() = Arc::downgrade(host);
    }

    pub(crate) fn record_remote_dns(&self) {
        self.privacy.lock().remote_query();
    }

    pub fn privacy_json(&self) -> serde_json::Value {
        self.privacy.lock().json()
    }

    pub async fn query(&self, query: &[u8]) -> Result<Vec<u8>> {
        privacy::with_evidence(self.privacy.clone(), self.query_inner(query)).await
    }

    async fn query_inner(&self, query: &[u8]) -> Result<Vec<u8>> {
        let q = parse_question(query).ok_or_else(|| anyhow!("malformed DNS query"))?;
        if q.qtype == TYPE_AAAA && !self.dns_ipv6 {
            return Ok(build_response(query, &q, &[], NEGATIVE_TTL));
        }
        if let Some(HostValue::Static(ips)) = self.hosts.lookup(&q.name) {
            return Ok(build_response(query, &q, ips, STATIC_TTL));
        }
        let proxy_endpoint = PROXY_ENDPOINT.try_with(|_| ()).is_ok();
        let generation = with_cache(|c| c.generation);
        let store = |response: &[u8]| {
            with_cache(|cache| {
                if cache.generation == generation {
                    cache.put(&q.name, q.qtype, response, Instant::now());
                }
            })
        };
        let cached = if proxy_endpoint {
            self.proxy_endpoint_cache.lock().get(&q.name, q.qtype, q.id, Instant::now())
        } else if !bootstrapping() {
            with_cache(|c| c.get(&q.name, q.qtype, q.id, Instant::now()))
        } else {
            None
        };
        if let Some(resp) = cached {
            return Ok(resp);
        }
        if let Some(HostValue::Alias(name, servers)) = self.hosts.lookup(&q.name) {
            let response = self.query_alias(query, &q, name, servers, proxy_endpoint).await?;
            if !proxy_endpoint && !bootstrapping() {
                store(&response);
            }
            return Ok(response);
        }
        let mut script_servers = None;
        if script_allowed(proxy_endpoint) {
            if let Some(HostValue::Script(name)) = self.hosts.lookup(&q.name) {
                let host = self.scripts.read().upgrade();
                if let Some(host) = host {
                    let output = host.run_named(name, "dns", serde_json::json!({"$domain":q.name})).await;
                    match crate::script::dns::answer(&output.value) {
                        Ok(crate::script::dns::Answer::Addresses(ips, ttl)) => {
                            let response = build_response(query, &q, &ips, ttl.unwrap_or(0));
                            if ttl.is_some_and(|ttl| ttl > 0) {
                                store(&response);
                            }
                            return Ok(response);
                        }
                        Ok(crate::script::dns::Answer::Servers(servers)) => script_servers = Some(servers.into_iter().map(Upstream::new).collect()),
                        Ok(crate::script::dns::Answer::Fallback) => {}
                        Err(e) => log::warn!("DNS script {name}: {e}"),
                    }
                }
            }
        }
        if let Some(ups) = script_servers {
            let mut wire = query.to_vec();
            wire[..2].copy_from_slice(&[0, 0]);
            let mut response = crate::script::INTERNAL.scope((), self.query_upstreams(&q, ups, wire.into(), None, false, self.privacy_source(&q.name))).await?;
            response[..2].copy_from_slice(&q.id.to_be_bytes());
            store(&response);
            return Ok(response);
        }
        let selected = (!bootstrapping() && !matches!(self.hosts.lookup(&q.name), Some(HostValue::Server(_))))
            .then(|| self.rules.iter().find(|rule| domain_rule_matches(&rule.matcher, &q.name) == Some(true)))
            .flatten();
        let ups = selected.map(|rule| rule.servers.clone()).unwrap_or_else(|| self.upstreams_for(&q.name));
        let outbound = selected.and_then(|rule| rule.outbound.clone());
        let mut wire = query.to_vec();
        wire[..2].copy_from_slice(&[0, 0]);
        let wire: Arc<[u8]> = wire.into();
        let primary = self.query_upstreams(
            &q,
            ups,
            wire.clone(),
            outbound.clone(),
            proxy_endpoint,
            selected.map_or_else(|| self.privacy_source(&q.name), |r| privacy::Cause::new("dns_rule", r.matcher.to_string())),
        );
        let filter = self.fallback_for(&q, selected);
        let mut response = if let Some(filter) = filter {
            select_fallback(
                filter,
                filter.only_fallback(&q.name)?,
                primary,
                self.query_upstreams(&q, filter.servers.clone(), wire, outbound, proxy_endpoint, privacy::Cause::new("config", "DNS Fallback")),
            )
            .await?
        } else {
            primary.await?
        };
        response[..2].copy_from_slice(&q.id.to_be_bytes());
        if proxy_endpoint {
            if !answer_ips(&response).is_empty() {
                self.proxy_endpoint_cache.lock().put(&q.name, q.qtype, &response, Instant::now());
            }
        } else if !bootstrapping() {
            store(&response);
        }
        Ok(response)
    }

    /// `[Host] a = b`: `b`'s addresses under `a`'s name. `[Host]` is not read again for `b`'s own
    /// addresses, so `*.example.com = www.example.com` does not go round.
    async fn query_alias(&self, query: &[u8], q: &Question, name: &str, servers: &[Server], proxy_endpoint: bool) -> Result<Vec<u8>> {
        if !matches!(q.qtype, TYPE_A | TYPE_AAAA) {
            return Ok(build_response(query, q, &[], STATIC_TTL));
        }
        let (_, mut wire) = build_query(name, q.qtype)?;
        wire[..2].copy_from_slice(&[0, 0]);
        let target = parse_question(&wire).ok_or_else(|| anyhow!("malformed DNS query"))?;
        let rule = (servers.is_empty() && !bootstrapping())
            .then(|| self.rules.iter().find(|rule| domain_rule_matches(&rule.matcher, &target.name) == Some(true)))
            .flatten();
        let ups = match rule {
            _ if !servers.is_empty() => servers.iter().filter_map(|s| self.per_domain.get(&s.to_string()).cloned()).collect(),
            Some(rule) => rule.servers.clone(),
            None => self.upstreams_for(&target.name),
        };
        let outbound = rule.and_then(|rule| rule.outbound.clone());
        let reply = self.query_upstreams(&target, ups, wire.into(), outbound, proxy_endpoint, privacy::Cause::new("host", &q.name)).await?;
        if matches!(reply[3] & 0x0f, 2 | 5) {
            bail!("{name}: the DNS server refused or failed");
        }
        let ips = answer_ips(&reply);
        Ok(build_response(query, q, &ips, if ips.is_empty() { NEGATIVE_TTL } else { STATIC_TTL }))
    }

    fn fallback_for(&self, q: &Question, selected: Option<&DnsRule>) -> Option<&Fallback> {
        if bootstrapping()
            || !matches!(q.qtype, TYPE_A | TYPE_AAAA)
            || matches!(self.hosts.lookup(&q.name), Some(HostValue::Server(_)))
            || selected.is_some_and(|rule| !matches!(rule.matcher, crate::rule::Matcher::Final))
        {
            return None;
        }
        self.fallback.as_ref()
    }

    async fn query_upstreams(
        &self,
        q: &Question,
        ups: Vec<Arc<Upstream>>,
        wire: Arc<[u8]>,
        outbound: Option<String>,
        proxy_endpoint: bool,
        source: privacy::Cause,
    ) -> Result<Vec<u8>> {
        let mut set = tokio::task::JoinSet::new();
        for up in ups {
            let (wire, follow) = (wire.clone(), follows_rules(outbound.is_some(), self.follow_outbound, proxy_endpoint));
            let outbound = outbound.clone();
            let boot = bootstrapping();
            let build_resolver = BUILD_RESOLVER.try_with(Clone::clone).ok();
            let source = source.clone();
            set.spawn(privacy::inherit(async move {
                let started = Instant::now();
                let run = privacy::because(source, DNS_OUTBOUND.scope(outbound, ask(up.clone(), wire, follow)));
                let res = if let Some(resolver) = build_resolver {
                    BUILD_RESOLVER
                        .scope(resolver, async {
                            if boot {
                                BOOTSTRAP.scope((), BOOTSTRAP_SERVER.scope((), run)).await
                            } else {
                                run.await
                            }
                        })
                        .await
                } else if boot {
                    BOOTSTRAP.scope((), BOOTSTRAP_SERVER.scope((), run)).await
                } else {
                    run.await
                };
                (up.server.to_string(), started.elapsed(), res)
            }));
        }
        let mut last = anyhow!("no DNS server configured");
        // SERVFAIL or REFUSED from a fast server must not cancel one that is about to answer;
        // it is returned only when no server gives a real answer.
        let mut failure: Option<Vec<u8>> = None;
        while let Some(joined) = set.join_next().await {
            let Ok((server, took, res)) = joined else { continue };
            match res {
                Ok(resp) if resp.len() >= 12 && resp[2] & 0x80 != 0 && same_question(&wire, &resp) => {
                    if matches!(resp[3] & 0x0f, 2 | 5) {
                        debug!("DNS {} {} via {server}: rcode {}", q.name, type_name(q.qtype), resp[3] & 0x0f);
                        failure.get_or_insert(resp);
                        continue;
                    }
                    debug!("DNS {} {} answered by {server} in {}ms", q.name, type_name(q.qtype), took.as_millis());
                    set.abort_all();
                    return Ok(resp);
                }
                Ok(_) => last = anyhow!("{server}: malformed answer"),
                Err(e) => {
                    debug!("DNS {} via {server}: {e:#}", q.name);
                    last = e.context(server);
                }
            }
        }
        failure.ok_or(last)
    }

    pub fn ipv6_enabled(&self) -> bool {
        self.ipv6
    }

    pub fn lookup_ips<'a>(&'a self, name: &'a str) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Vec<IpAddr>>> + Send + 'a>> {
        Box::pin(async move {
            if !self.ipv6 || !self.dns_ipv6 {
                return self.lookup_v4(name).await;
            }
            let v4 = self.lookup_v4(name);
            let v6 = async {
                let (id, query) = build_query(name, TYPE_AAAA)?;
                let reply = self.query(&query).await?;
                let ips = if be16(&reply, 0) == Some(id) { answer_ips(&reply).into_iter().filter(IpAddr::is_ipv6).collect::<Vec<_>>() } else { Vec::new() };
                if ips.is_empty() {
                    bail!("{name}: no AAAA records");
                }
                Ok::<_, anyhow::Error>(ips)
            };
            tokio::pin!(v4);
            tokio::pin!(v6);
            tokio::select! {
                first = &mut v4 => match first {
                    Ok(mut ips) => { if let Ok(Ok(other)) = tokio::time::timeout(Duration::from_millis(50), &mut v6).await { ips.extend(other); } Ok(ips) },
                    Err(_) => v6.await,
                },
                first = &mut v6 => match first {
                    Ok(mut ips) => { if let Ok(Ok(other)) = tokio::time::timeout(Duration::from_millis(50), &mut v4).await { ips.extend(other); } Ok(ips) },
                    Err(_) => v4.await,
                },
            }
        })
    }

    /// IPv4 addresses for `name`. Boxed: resolving can recurse (an encrypted server's
    /// connection resolves names too), and the future must still be `Send`.
    pub fn lookup_v4<'a>(&'a self, name: &'a str) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Vec<IpAddr>>> + Send + 'a>> {
        Box::pin(async move {
            let (id, q) = build_query(name, TYPE_A)?;
            let resp = self.query(&q).await?;
            match parse_a_records(&resp, id) {
                Some(ips) if !ips.is_empty() => Ok(ips),
                _ => bail!("{name}: no A records"),
            }
        })
    }
}

/// Sends one id-0 query to one upstream, within [`UPSTREAM_TIMEOUT`].
async fn ask(up: Arc<Upstream>, wire: Arc<[u8]>, follow: bool) -> Result<Vec<u8>> {
    #[cfg(test)]
    if let Some(exchange) = &up.test_exchange {
        return exchange(&wire);
    }
    let run = async {
        match &up.server {
            Server::Udp(addr) => Ok(udp_exchange(&wire, addr).await?),
            Server::System => match crate::util::egress_dns() {
                dns if !dns.is_empty() => exchange(&wire, &dns).await,
                _ => getaddrinfo_exchange(&wire).await,
            },
            Server::Https { host, port, path } => doh_exchange(&up, host, *port, path, &wire, follow).await,
            Server::Tls { host, port } => dot_exchange(&up, host, *port, &wire, follow).await,
            Server::Quic { host, port } => {
                if follow {
                    doq_route_allows(host, *port).await?;
                }
                doq_exchange(host, *port, &wire).await
            }
            Server::Https3 { host, port, path } => {
                if follow {
                    doq_route_allows(host, *port).await?;
                }
                doh3_exchange(host, *port, path, &wire).await
            }
        }
    };
    // Encrypted servers may need a TLS handshake (and a proxy) first: give them longer.
    let limit = if up.server.is_encrypted() { UPSTREAM_TIMEOUT * 2 } else { UPSTREAM_TIMEOUT };
    tokio::time::timeout(limit, run).await.map_err(|_| anyhow!("timed out"))?
}

static RESOLVER: RwLock<Option<Arc<Resolver>>> = RwLock::new(None);

static ROUTER: RwLock<Option<std::sync::Weak<RouterHandle>>> = RwLock::new(None);

/// The last network seen, so a reloaded resolver starts on the right `[Network DNS]` entry.
static NETWORK: RwLock<Option<crate::policy::NetworkEnvironment>> = RwLock::new(None);

/// Makes `r` the active resolver; the cache is flushed since upstreams may have changed.
pub fn install(r: impl Into<Arc<Resolver>>) {
    let r = r.into();
    if let Some(env) = NETWORK.read().as_ref() {
        r.apply_network(env);
    }
    *RESOLVER.write() = Some(r);
    flush_cache();
}

/// Tells the resolver the current network. Answers from the previous network's servers
/// are flushed when that changes which servers are used.
pub fn set_network(env: &crate::policy::NetworkEnvironment) {
    *NETWORK.write() = Some(env.clone());
    let r = resolver();
    if r.apply_network(env) {
        let flushed = flush_cache();
        match r.network_condition() {
            Some(condition) => log::info!("DNS now uses [Network DNS] {condition}; {flushed} cached answers flushed"),
            None => log::info!("DNS back to the [General] servers; {flushed} cached answers flushed"),
        }
    }
}

/// Gives the resolver the router, for `encrypted-dns-follow-outbound-mode`.
pub fn set_router(handle: Arc<RouterHandle>) {
    *ROUTER.write() = Some(Arc::downgrade(&handle));
}

/// The router currently in use, if one was installed.
pub fn current_router() -> Option<Arc<crate::router::Router>> {
    ROUTER.read().as_ref().and_then(std::sync::Weak::upgrade).map(|handle| handle.current())
}

pub fn resolver() -> Arc<Resolver> {
    if let Ok(resolver) = BUILD_RESOLVER.try_with(Clone::clone) {
        return resolver;
    }
    RESOLVER.read().clone().unwrap_or_else(|| Arc::new(Resolver::empty()))
}

/// Whether name lookups should go through Sluice's resolver rather than the system's.
pub fn active() -> bool {
    resolver().is_configured()
}

/// Resolves `name` to IPv4 addresses via `upstream`, never via the (hijacked) system resolver.
pub async fn resolve_a(name: &str, upstream: &[SocketAddr]) -> Result<Vec<IpAddr>> {
    let (id, q) = build_query(name, TYPE_A)?;
    let resp = exchange(&q, upstream).await?;
    match parse_a_records(&resp, id) {
        Some(ips) if !ips.is_empty() => Ok(ips),
        _ => bail!("{name}: no A records"),
    }
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod script_tests {
    use super::*;
    #[tokio::test]
    async fn script_dns_addresses_cache_only_with_ttl_and_internal_queries_bypass() {
        assert!(script_allowed(false));
        assert!(!script_allowed(true));
        assert!(!crate::script::INTERNAL.scope((), async { script_allowed(false) }).await);
        assert!(!BOOTSTRAP.scope((), async { script_allowed(false) }).await);
        let mut cfg=Config::parse("[Host]\nscript-cache.example=script:test\nscript-no-cache.example=script:test\n[Script]\ntest=type=dns,script-path=dns.js,timeout=0.1\n[Rule]\nFINAL,DIRECT\n").unwrap();
        cfg.scripts[0].source=Some("$persistentStore.write(String(Number($persistentStore.read('n')||0)+1),'n');$done($domain==='script-cache.example'?{address:'203.0.113.89',ttl:30}:{address:'203.0.113.89'});".into());
        let router = Arc::new(crate::router::Router::new(&cfg).unwrap());
        router.scripts.bind(&router);
        let dns = router.dns();
        assert!(dns.scripts.read().upgrade().is_some());
        let output = router.scripts.run_named("test", "dns", serde_json::json!({"$domain":"script-cache.example"})).await;
        assert_eq!(output.value, serde_json::json!({"address":"203.0.113.89","ttl":30}), "{:?}", output.run);
        assert!(matches!(dns.hosts.lookup("script-cache.example"), Some(HostValue::Script(_))));
        for name in ["script-cache.example", "script-cache.example", "script-no-cache.example", "script-no-cache.example"] {
            let (_, query) = build_query(name, TYPE_A).unwrap();
            let response = dns.query(&query).await.unwrap();
            assert_eq!(answer_ips(&response), ["203.0.113.89".parse::<IpAddr>().unwrap()]);
        }
    }
}
