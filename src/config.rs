use crate::proxy::obfs::SsPlugin;
use crate::rule::Rule;
use crate::transport::{Layer, WsOpts, XhttpMode, XhttpOpts};
use anyhow::{anyhow, bail, Context, Result};
use std::collections::HashMap;

mod group;
mod proxy;
mod surge;

pub use group::*;
pub use proxy::*;
pub(crate) use surge::{underlying_proxy, without_comment};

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
    /// `[Ruleset <name>]` sections; the rules that name one hold its lines already.
    pub rulesets: crate::ruleset::inline::Sections,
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

/// The sections a profile may have. A module may bring others along; they are left out.
const SECTIONS: [&str; 18] = [
    "General",
    "Proxy",
    "Proxy Group",
    "Subscription",
    "Host",
    "Network DNS",
    "DNS Rule",
    "DNS Fallback",
    "Rule",
    "MITM",
    "URL Rewrite",
    "Header Rewrite",
    "Body Rewrite",
    "Map Local",
    "Egress Guard",
    "Node Scope",
    "Module",
    "Script",
];

const MITM_OPTIONS: [&str; 9] = ["hostname", "ca-p12", "ca-passphrase", "ca-cert", "ca-key", "skip-server-cert-verify", "h2", "enable", "http-capture"];

/// One line of a profile. It prints as where it stands, never as its text: a line may hold a
/// node's credentials, and what is wrong with it goes to logs and reports.
struct Line<'a> {
    number: usize,
    text: &'a str,
}

impl std::fmt::Display for Line<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "line {}", self.number)
    }
}

impl<'a> Line<'a> {
    fn pair(&self) -> Result<(&'a str, &'a str)> {
        split_kv(self.text).with_context(|| self.to_string())
    }
}

/// Whether `[section]` is one Sluice reads.
pub(crate) fn is_section(section: &str) -> bool {
    SECTIONS.contains(&section) || crate::ruleset::inline::section_name(section).is_some()
}

impl General {
    /// One `key = value` of `[General]`.
    fn set(&mut self, line: &Line, key: &str, v: &str) -> Result<()> {
        let on = || matches!(v, "true" | "1");
        // Only true, 1, false and 0; `None` for anything else.
        let switch = || match v {
            "true" | "1" => Some(true),
            "false" | "0" => Some(false),
            _ => None,
        };
        match key {
            "scripting" => match v {
                "true" => self.scripting = Some(true),
                "false" => self.scripting = Some(false),
                _ => bail!("scripting must be true or false"),
            },
            "http-listen" => self.http_listen = Some(listen_addr(v)),
            "socks5-listen" => self.socks5_listen = Some(listen_addr(v)),
            "api-listen" => self.api_listen = Some(listen_addr(v)),
            "geoip-db" => self.geoip_db = Some(v.to_string()),
            "geosite-db" => self.geosite_db = Some(v.to_string()),
            "asn-db" => self.asn_db = Some(v.to_string()),
            "loglevel" => self.loglevel = Some(v.to_string()),
            "ipv6" => self.ipv6 = Some(switch().ok_or_else(|| anyhow!("invalid ipv6 value {v:?}"))?),
            "dns-ipv6" => self.dns_ipv6 = Some(switch().ok_or_else(|| anyhow!("invalid dns-ipv6 value"))?),
            "sniff-tls" | "sniff-http" | "sniff-quic" => {
                let ranges = list(v).iter().map(|port| crate::rule::PortRange::parse(port)).collect::<Result<_>>()?;
                match key {
                    "sniff-tls" => self.sniff_tls = ranges,
                    "sniff-http" => self.sniff_http = ranges,
                    _ => self.sniff_quic = ranges,
                }
            }
            "enhanced-mode" => self.enhanced_mode = on(),
            "enhanced-backend" => {
                if !matches!(v, "helper" | "network-extension") {
                    bail!("invalid enhanced-backend");
                }
                self.enhanced_backend = Some(v.into());
            }
            "tun-mtu" => self.tun_mtu = Some(v.parse().map_err(|_| anyhow!("bad tun-mtu")).with_context(|| line.to_string())?),
            "fake-ip-range" => self.fake_ip_range = Some(v.to_string()),
            "rule-set-update-interval" => {
                self.rule_set_update_interval = Some(v.parse().map_err(|_| anyhow!("bad rule-set-update-interval")).with_context(|| line.to_string())?)
            }
            "dns-server" => self.dns_server = list(v).into_iter().filter(|s| s != "system").collect(),
            "dns-bootstrap-server" => self.dns_bootstrap = list(v),
            "dns-bootstrap-system-fallback" => self.dns_bootstrap_system_fallback = on(),
            "encrypted-dns-server" => self.encrypted_dns_server = list(v),
            "encrypted-dns-follow-outbound-mode" => self.encrypted_dns_follow_outbound_mode = on(),
            "hijack-dns" => self.hijack_dns = list(v),
            "always-real-ip" => self.always_real_ip = list(v),
            "allow-lan" => self.allow_lan = switch().ok_or_else(|| anyhow!("{line}: allow-lan must be true or false"))?,
            "gateway-mode" => self.gateway_mode = switch().ok_or_else(|| anyhow!("{line}: gateway-mode must be true or false"))?,
            "lan-allowed-ips" => {
                let ranges = list(v);
                for range in &ranges {
                    crate::rule::Cidr::parse(range).with_context(|| format!("{line}: lan-allowed-ips {range:?}"))?;
                }
                self.lan_allowed_ips = ranges;
            }
            "lan-auth" => {
                let (user, pass) =
                    v.split_once(':').filter(|(u, p)| !u.is_empty() && !p.is_empty()).ok_or_else(|| anyhow!("{line}: lan-auth must be user:password"))?;
                self.lan_auth = Some((user.to_string(), pass.to_string()));
            }
            "tun-included-routes" => self.tun_included_routes = list(v),
            "tun-excluded-routes" => self.tun_excluded_routes = list(v),
            _ => bail!("{line}: unsupported [General] option {key:?}"),
        }
        Ok(())
    }
}

/// `DOMAIN-SET:<list>` or `RULE-SET:<list>` in place of a host name in `[Host]`.
fn is_set_key(key: &str) -> bool {
    key.split_once(':').is_some_and(|(kind, _)| kind.eq_ignore_ascii_case("DOMAIN-SET") || kind.eq_ignore_ascii_case("RULE-SET"))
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
        let mut section = "";
        for (i, raw) in text.lines().enumerate() {
            at.set(i + 1);
            let line = Line { number: i + 1, text: raw.trim() };
            if line.text.is_empty() || line.text.starts_with('#') || line.text.starts_with(';') || line.text.starts_with("//") {
                continue;
            }
            if line.text.starts_with('[') && line.text.ends_with(']') {
                section = line.text[1..line.text.len() - 1].trim();
                if let Some(name) = crate::ruleset::inline::section_name(section) {
                    cfg.rulesets.entry(name.to_string()).or_default();
                } else if !SECTIONS.contains(&section) {
                    bail!("{line}: unsupported section [{section}]");
                }
                if section == "Node Scope" {
                    cfg.node_scope.get_or_insert_with(NodeScope::default);
                }
                continue;
            }
            cfg.add(section, &line)?;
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
        let mut linker = crate::ruleset::inline::Linker::new(&cfg.rulesets);
        for rule in &mut cfg.rules {
            linker.link(&mut rule.matcher)?;
        }
        cfg.source = text.to_string();
        Ok(cfg)
    }

    /// Reads one entry of `section`.
    fn add(&mut self, section: &str, line: &Line) -> Result<()> {
        let at = || line.to_string();
        let text = line.text;
        match section {
            "General" => {
                let (key, value) = line.pair()?;
                self.general.set(line, key, value)?;
            }
            "Proxy" => self.proxies.push(parse_proxy(text).with_context(at)?),
            "Proxy Group" => {
                let group = parse_group(text).with_context(at)?;
                if group.policy_path.is_some() || group.import_groups || group.import_rules || group.template {
                    bail!("{line}: policy-path, import-groups, import-rules and template belong in [Subscription]");
                }
                self.groups.push(group);
            }
            "Subscription" => self.add_subscription(line)?,
            "Host" => {
                // A set's address may hold `=` itself; the value begins at ` = ` or `=server:`.
                let (key, value) = match text.rsplit_once("server:").filter(|_| is_set_key(text)) {
                    Some((key, servers)) => (key.trim_end().trim_end_matches('=').trim_end(), format!("server:{servers}")),
                    None => line.pair().map(|(key, value)| (key, value.to_string()))?,
                };
                match (key.split_once(':').filter(|_| is_set_key(key)), value.strip_prefix("server:")) {
                    (Some((kind, source)), Some(servers)) => self.dns_rules.push(crate::dns::RuleConfig {
                        matcher: format!("{},{}", kind.to_ascii_uppercase(), source.trim()),
                        servers: list(servers),
                        outbound: None,
                    }),
                    _ => self.hosts.push((key.to_string(), value)),
                }
            }
            "Node Scope" => self.add_node_scope(line)?,
            "Network DNS" => self.add_network_dns(line)?,
            "DNS Rule" => self.dns_rules.push(serde_json::from_str(text).with_context(at)?),
            "DNS Fallback" => {
                if self.dns_fallback.replace(serde_json::from_str(text).with_context(at)?).is_some() {
                    bail!("[DNS Fallback] accepts one configuration");
                }
            }
            "Rule" => self.add_rule(line)?,
            "MITM" => {
                let (key, value) = line.pair()?;
                if !MITM_OPTIONS.contains(&key) {
                    bail!("{line}: unsupported [MITM] option {key:?}");
                }
                self.mitm.set(key, value);
            }
            "Egress Guard" => self.guard.set(text).with_context(at)?,
            "Script" => {
                let script = crate::script::ScriptConfig::parse(text).with_context(at)?;
                if self.scripts.iter().any(|s| s.name == script.name) {
                    bail!("duplicate script name {:?}", script.name);
                }
                self.scripts.push(script);
            }
            "Module" => {
                let module = crate::module::ModuleDef::parse(text).with_context(at)?;
                if self.modules.iter().any(|m| m.name == module.name) {
                    bail!("{line}: module {:?} is listed twice", module.name);
                }
                self.modules.push(module);
            }
            "Map Local" => self.rewrites.local.extend(Some(crate::map_local::MapLocal::parse(text).with_context(at)?).filter(|r| r.entry.enabled)),
            "URL Rewrite" => self.rewrites.url.extend(Some(crate::rewrite::UrlRewrite::parse(text).with_context(at)?).filter(|r| r.entry.enabled)),
            "Header Rewrite" => self.rewrites.header.extend(Some(crate::rewrite::HeaderRewrite::parse(text).with_context(at)?).filter(|r| r.entry.enabled)),
            "Body Rewrite" => self.rewrites.body.extend(Some(crate::rewrite::BodyRewrite::parse(text).with_context(at)?).filter(|r| r.entry.enabled)),
            _ => {
                let Some(name) = crate::ruleset::inline::section_name(section) else { bail!("{line}: entry outside a section") };
                crate::ruleset::inline::parse_line(text).with_context(at)?;
                self.rulesets.entry(name.to_string()).or_default().push(text.to_string());
            }
        }
        Ok(())
    }

    /// `name = policy-path=…`: a group line without options, so it is read as one.
    fn add_subscription(&mut self, line: &Line) -> Result<()> {
        let (name, params) = line.pair()?;
        if name.is_empty() || name.contains(['|', ',', '=', '\r', '\n']) {
            bail!("{line}: invalid subscription name");
        }
        let group = parse_group(&format!("{name} = select, {params}")).with_context(|| line.to_string())?;
        let path = group.policy_path.ok_or_else(|| anyhow!("{line}: subscription needs policy-path"))?;
        if path.is_empty() || !group.options.is_empty() || !group.sources.is_empty() {
            bail!("{line}: subscription only accepts source parameters");
        }
        self.providers.push(SubscriptionDef {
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
            bail!("{line}: template=true, import-groups=true and import-rules=true go together");
        }
        Ok(())
    }

    fn add_node_scope(&mut self, line: &Line) -> Result<()> {
        let (key, value) = line.pair()?;
        let value = unquote(value).trim().to_string();
        if value.is_empty() {
            bail!("{line}: [Node Scope] needs a value");
        }
        let scope = self.node_scope.get_or_insert_with(NodeScope::default);
        match key {
            "subscription" => scope.subscriptions.push(value),
            "node" => scope.nodes.push(value),
            other => bail!("{line}: [Node Scope] takes subscription = <name> or node = <name or kind|server|port>, not {other:?}"),
        }
        Ok(())
    }

    fn add_network_dns(&mut self, line: &Line) -> Result<()> {
        let (condition, servers) = line.pair()?;
        if !condition.contains(':') {
            bail!("{line}: [Network DNS] needs a condition such as SSID:Home or TYPE:WIRED");
        }
        crate::policy::validate_condition(condition).with_context(|| line.to_string())?;
        if servers.split(',').all(|s| s.trim().is_empty()) {
            bail!("{line}: [Network DNS] {condition} lists no DNS server");
        }
        self.network_dns.push((condition.to_string(), servers.to_string()));
        Ok(())
    }

    fn add_rule(&mut self, line: &Line) -> Result<()> {
        let Some((_, rest)) = line.text.split_once(',').filter(|(kind, _)| kind.trim().eq_ignore_ascii_case("SUBSCRIPTION-RULES")) else {
            self.rules.push(Rule::parse(line.text).with_context(|| line.to_string())?);
            return Ok(());
        };
        // Filled in from the subscription when it is loaded.
        let mut parts = rest.split(',').map(str::trim);
        let name = parts.next().unwrap_or_default().to_string();
        let mut skip = Vec::new();
        for part in parts {
            match part.split_once('=') {
                Some(("skip", ids)) => skip.extend(ids.split('|').map(str::trim).filter(|id| !id.is_empty()).map(String::from)),
                _ => bail!("{line}: SUBSCRIPTION-RULES only accepts skip=<id>|<id>"),
            }
        }
        if name.is_empty() {
            bail!("{line}: SUBSCRIPTION-RULES needs a subscription name");
        }
        self.rule_imports.push((self.rules.len(), name, skip));
        Ok(())
    }
}

#[cfg(test)]
mod tests;
