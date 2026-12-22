use crate::proxy::obfs::SsPlugin;
use crate::rule::Rule;
use crate::transport::{Layer, WsOpts, XhttpMode, XhttpOpts};
use anyhow::{anyhow, bail, Context, Result};
use std::collections::HashMap;

mod group;
mod proxy;

pub use group::*;
pub use proxy::*;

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
    pub fn takes_subscription(&self, name: &str) -> bool {
        self.subscriptions.iter().any(|s| s == name)
    }
    /// A manual node or chain, by its name: names are case-sensitive everywhere else, so
    /// `HK` and `hk` are different nodes here too.
    pub fn takes_node(&self, name: &str) -> bool {
        self.nodes.iter().any(|n| n == name)
    }
    /// A subscription node, by its server identity (`kind|server|port`), whose host part
    /// is case-insensitive.
    pub fn takes_server(&self, identity: &str) -> bool {
        self.nodes.iter().any(|n| n.eq_ignore_ascii_case(identity))
    }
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
                if !matches!(
                    section.as_str(),
                    "General"
                        | "Proxy"
                        | "Proxy Group"
                        | "Subscription"
                        | "Host"
                        | "Network DNS"
                        | "DNS Rule"
                        | "DNS Fallback"
                        | "Rule"
                        | "MITM"
                        | "URL Rewrite"
                        | "Header Rewrite"
                        | "Body Rewrite"
                        | "Map Local"
                        | "Egress Guard"
                        | "Node Scope"
                        | "Module"
                        | "Script"
                ) {
                    bail!("line {}: unsupported section [{}]", i + 1, section);
                }
                if section == "Node Scope" {
                    cfg.node_scope.get_or_insert_with(NodeScope::default);
                }
                continue;
            }
            // Never echo a whole config line: proxy credentials may be present.
            let ctx = || format!("line {}", i + 1);
            match section.as_str() {
                "General" => {
                    let (k, v) = split_kv(line).with_context(ctx)?;
                    let g = &mut cfg.general;
                    match k {
                        "scripting" => {
                            g.scripting = Some(match v {
                                "true" => true,
                                "false" => false,
                                _ => bail!("scripting must be true or false"),
                            })
                        }
                        "http-listen" => g.http_listen = Some(listen_addr(v)),
                        "socks5-listen" => g.socks5_listen = Some(listen_addr(v)),
                        "api-listen" => g.api_listen = Some(listen_addr(v)),
                        "geoip-db" => g.geoip_db = Some(v.to_string()),
                        "geosite-db" => g.geosite_db = Some(v.to_string()),
                        "asn-db" => g.asn_db = Some(v.to_string()),
                        "loglevel" => g.loglevel = Some(v.to_string()),
                        "ipv6" => {
                            g.ipv6 = Some(match v {
                                "true" | "1" => true,
                                "false" | "0" => false,
                                _ => bail!("invalid ipv6 value {v:?}"),
                            })
                        }
                        "dns-ipv6" => {
                            g.dns_ipv6 = Some(match v {
                                "true" | "1" => true,
                                "false" | "0" => false,
                                _ => bail!("invalid dns-ipv6 value"),
                            })
                        }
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
                            if !matches!(v, "helper" | "network-extension") {
                                bail!("invalid enhanced-backend");
                            }
                            g.enhanced_backend = Some(v.into());
                        }
                        "tun-mtu" => g.tun_mtu = Some(v.parse().map_err(|_| anyhow!("bad tun-mtu")).with_context(ctx)?),
                        "fake-ip-range" => g.fake_ip_range = Some(v.to_string()),
                        "rule-set-update-interval" => {
                            g.rule_set_update_interval = Some(v.parse().map_err(|_| anyhow!("bad rule-set-update-interval")).with_context(ctx)?)
                        }
                        "dns-server" => g.dns_server = v.split(',').map(str::trim).filter(|s| !s.is_empty() && *s != "system").map(String::from).collect(),
                        "dns-bootstrap-server" => g.dns_bootstrap = list(v),
                        "dns-bootstrap-system-fallback" => g.dns_bootstrap_system_fallback = matches!(v, "true" | "1"),
                        "encrypted-dns-server" => g.encrypted_dns_server = list(v),
                        "encrypted-dns-follow-outbound-mode" => g.encrypted_dns_follow_outbound_mode = matches!(v, "true" | "1"),
                        "hijack-dns" => g.hijack_dns = list(v),
                        "always-real-ip" => g.always_real_ip = list(v),
                        "allow-lan" => {
                            g.allow_lan = match v {
                                "true" | "1" => true,
                                "false" | "0" => false,
                                _ => bail!("{}: allow-lan must be true or false", ctx()),
                            }
                        }
                        "gateway-mode" => {
                            g.gateway_mode = match v {
                                "true" | "1" => true,
                                "false" | "0" => false,
                                _ => bail!("{}: gateway-mode must be true or false", ctx()),
                            }
                        }
                        "lan-allowed-ips" => {
                            let ranges = list(v);
                            for range in &ranges {
                                crate::rule::Cidr::parse(range).with_context(|| format!("{}: lan-allowed-ips {range:?}", ctx()))?;
                            }
                            g.lan_allowed_ips = ranges;
                        }
                        "lan-auth" => {
                            let (user, pass) = v
                                .split_once(':')
                                .filter(|(u, p)| !u.is_empty() && !p.is_empty())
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
                    cfg.providers.push(SubscriptionDef {
                        name: name.into(),
                        path,
                        user_agent: group.user_agent,
                        filter: group.policy_filter,
                        exclude: group.policy_exclude,
                        update_interval_secs: group.update_interval_secs,
                        template: group.template,
                    });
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
                    if value.is_empty() {
                        bail!("{}: [Node Scope] needs a value", ctx());
                    }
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
                    if cfg.dns_fallback.replace(fallback).is_some() {
                        bail!("[DNS Fallback] accepts one configuration");
                    }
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
                        if name.is_empty() {
                            bail!("{}: SUBSCRIPTION-RULES needs a subscription name", ctx());
                        }
                        cfg.rule_imports.push((cfg.rules.len(), name, skip));
                    }
                    None => cfg.rules.push(Rule::parse(line).with_context(ctx)?),
                },
                "MITM" => {
                    let (k, v) = split_kv(line).with_context(ctx)?;
                    if !matches!(
                        k,
                        "hostname" | "ca-p12" | "ca-passphrase" | "ca-cert" | "ca-key" | "skip-server-cert-verify" | "h2" | "enable" | "http-capture"
                    ) {
                        bail!("line {}: unsupported [MITM] option {k:?}", i + 1);
                    }
                    cfg.mitm.set(k, v);
                }
                "Egress Guard" => cfg.guard.set(line).with_context(ctx)?,
                "Script" => {
                    let script = crate::script::ScriptConfig::parse(line).with_context(ctx)?;
                    if cfg.scripts.iter().any(|s| s.name == script.name) {
                        bail!("duplicate script name {:?}", script.name);
                    }
                    cfg.scripts.push(script);
                }
                "Module" => {
                    let module = crate::module::ModuleDef::parse(line).with_context(ctx)?;
                    if cfg.modules.iter().any(|m| m.name == module.name) {
                        bail!("{}: module {:?} is listed twice", ctx(), module.name);
                    }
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
        crate::sysnet::RoutePlan::new(
            cfg.general.fake_ip_range.as_deref().unwrap_or("198.18.0.0/15"),
            &cfg.general.tun_included_routes,
            &cfg.general.tun_excluded_routes,
        )?;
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
mod tests;
