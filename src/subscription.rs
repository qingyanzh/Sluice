//! Subscription sources (`[Subscription]`). Groups may flatten multiple sources or pin
//! source-scoped nodes from their public catalog.

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::time::Duration;

use anyhow::{anyhow, bail, Result};
use base64::Engine;
use log::{info, warn};
use serde::Serialize;

use crate::api::percent_decode;
use crate::config::{Config, GroupDef, GroupKind, ProxyDef};
use crate::ruleset::fetch_validated;
use crate::transport::{Layer, WsOpts, XhttpMode, XhttpOpts};

mod groups;
mod links;

pub(crate) use groups::{clash_patterns, import_group_defs, issue_key, names_word, parse_group_defs_report, GroupSources};
use links::b64_str;
pub use links::parse_link;
pub(crate) use links::parse_link_reporting;
#[cfg(test)]
use {
    groups::parse_yaml_group,
    links::{b64, split_link},
};

/// One entry per named source, shared with control API readers by the reloader.
/// `group` is retained for API compatibility; independent sources have no policy group.
#[derive(Debug, Clone, Serialize)]
pub struct SubscriptionInfo {
    pub group: String,
    pub url: String,
    #[serde(flatten)]
    pub metadata: crate::ruleset::FetchMetadata,
    #[serde(serialize_with = "crate::problem::serialize_text")]
    pub last_error: Option<crate::problem::Failure>,
    pub node_count: usize,
    /// Informational entries supplied as pseudo-nodes by the provider.
    pub notices: Vec<String>,
    /// Entries left out because Sluice cannot use them, after the source's filters.
    #[serde(skip_serializing_if = "Vec::is_empty", default)]
    pub skipped: Vec<SkippedNode>,
    /// Node names from this fetch, compared on the next update.
    #[serde(skip)]
    pub nodes: Vec<String>,
    /// Policy group names loaded from this source (`import-groups`).
    #[serde(skip)]
    pub groups: Vec<String>,
    /// How many rules were loaded from this source (`import-rules`).
    #[serde(skip)]
    pub rules: Option<usize>,
    /// The latest update that added or removed nodes, groups or rules.
    pub change: Option<SubscriptionChange>,
    /// A Sluice template: which version is in use and where it came from.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub template: Option<TemplateStatus>,
}

/// The Sluice template a smart profile follows, as loaded.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct TemplateStatus {
    /// `# sluice-template-version:` (0 for a template without one).
    pub version: u64,
    /// `builtin`, `signed` (downloaded now), `signed-cache` or `cache` (an earlier download).
    pub from: String,
    /// Local versions of groups this template renamed (`# sluice-template-renames:`) that
    /// still carry the old reference, so they override nothing: the app renames them to the
    /// new reference, with every reference to them. Old reference → new.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub renamed_overrides: Vec<RenamedOverride>,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct RenamedOverride {
    pub from: String,
    pub to: String,
}

/// The renames whose old group is overridden locally while the new one is not, for a template
/// that no longer has the old group and does have the new one. `local` are the profile's own
/// groups before the template's were imported; `template_groups` the template's group names.
fn renamed_overrides(source: &str, renames: &[(String, String)], local: &HashSet<String>, template_groups: &[String]) -> Vec<RenamedOverride> {
    let has = |name: &String| template_groups.contains(name);
    let mut out: Vec<RenamedOverride> = Vec::new();
    for (old, new) in renames {
        let (from, to) = (group_reference(source, old), group_reference(source, new));
        if has(old) || !has(new) || !local.contains(&from) || local.contains(&to) || out.iter().any(|o| o.to == to) {
            continue;
        }
        out.push(RenamedOverride { from, to });
    }
    out
}

/// How often a Sluice template is checked, whatever the profile's subscription interval:
/// templates are published independently of app releases.
pub const TEMPLATE_CHECK_SECS: u64 = 6 * 3600;

/// A subscription entry Sluice did not take exactly as written. `key` is a report key that
/// names only the protocol or option (`node-type:hysteria`, `node-option:smux`, `node:invalid`,
/// `node-ignored:alterId`), never a value from the entry; `reason` is the parser's message,
/// shown locally. A `kept` entry is one option left out of a node that is still used (one
/// entry per option); otherwise the whole node was left out.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct SkippedNode {
    pub name: String,
    pub key: String,
    pub reason: String,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub kept: bool,
}

impl SkippedNode {
    pub(crate) fn new(name: impl Into<String>, key: String, error: &anyhow::Error) -> Self {
        SkippedNode { name: name.into(), key, reason: crate::connection_failure::chain_text(error), kept: false }
    }

    /// An entry from a text line or link, whose key comes from the parser's message.
    pub(crate) fn from_error(name: impl Into<String>, error: &anyhow::Error) -> Self {
        let reason = crate::connection_failure::chain_text(error);
        SkippedNode { name: name.into(), key: key_from_error(&reason), reason, kept: false }
    }

    /// An option the node is used without: not recognized, or not usable as written.
    pub(crate) fn ignored(name: &str, option: &str) -> Self {
        SkippedNode { name: name.to_string(), key: format!("node-ignored:{option}"), reason: format!("option {option} ignored"), kept: true }
    }

    /// One entry per option left out of a node that is still used.
    pub(crate) fn ignored_all<'a>(name: &'a str, options: &'a [String]) -> impl Iterator<Item = Self> + 'a {
        options.iter().map(move |option| Self::ignored(name, option))
    }

    pub fn contains(&self, text: &str) -> bool {
        self.reason.contains(text)
    }
}

/// Tests compare skipped entries by the parser's message.
#[cfg(test)]
impl PartialEq<&str> for SkippedNode {
    fn eq(&self, other: &&str) -> bool {
        self.reason == *other
    }
}

impl std::fmt::Display for SkippedNode {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.reason)
    }
}

/// The report key for a parser message: an unknown protocol, the first unsupported
/// option, or `node:invalid` for anything else (a bad key, a missing field, ...).
pub(crate) fn key_from_error(message: &str) -> String {
    let first_word =
        |rest: &str| rest.trim_start_matches([' ', ':', '"']).split([',', ' ', '"', ')', ';', '=']).next().unwrap_or_default().to_ascii_lowercase();
    if let Some(rest) = message.strip_prefix("unsupported proxy type") {
        return issue_key("node-type", &first_word(rest));
    }
    if let Some(rest) = message.strip_prefix("unsupported sing-box type") {
        return issue_key("node-type", &first_word(rest));
    }
    if let Some(rest) = message.strip_prefix("sing-box outbound type") {
        return issue_key("node-type", &first_word(rest));
    }
    if let Some((scheme, _)) = message.split_once(":// not supported") {
        return issue_key("node-type", &scheme.to_ascii_lowercase());
    }
    for marker in ["parameter(s)", "option(s)", "URL option"] {
        if let Some((_, rest)) = message.split_once(marker) {
            if message.starts_with("unsupported") {
                return issue_key("node-option", &first_word(rest));
            }
        }
    }
    // A transport the node cannot use, as YAML reports it (`network: h2`).
    if message.starts_with("transport \"") {
        return issue_key("node-option", "network");
    }
    "node:invalid".into()
}

/// The name a link carries: the `#fragment`, or a VMess link's `ps`.
fn link_name(line: &str) -> Option<String> {
    if let Some((_, fragment)) = line.rsplit_once('#') {
        let name = percent_decode(fragment);
        if !name.trim().is_empty() {
            return Some(name.trim().to_string());
        }
    }
    let body = line.strip_prefix("vmess://")?;
    let json: serde_json::Value = serde_json::from_str(&b64_str(body)?).ok()?;
    json.get("ps").and_then(serde_json::Value::as_str).map(str::to_string)
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct SubscriptionChange {
    /// Unix seconds.
    pub at: u64,
    pub added: Vec<String>,
    pub removed: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty", default)]
    pub groups_added: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty", default)]
    pub groups_removed: Vec<String>,
    /// Rule counts before and after, when a managed source's rules changed in number.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub rules: Option<(usize, usize)>,
}

/// Records what changed in each source since `previous`, keeping the last change
/// when an update brought nothing new. A source is matched by name and URL.
pub fn mark_changes(previous: &[SubscriptionInfo], current: &mut [SubscriptionInfo]) {
    for info in current {
        let Some(old) = previous.iter().find(|o| o.group == info.group && o.url == info.url) else { continue };
        info.change = old.change.clone();
        // A failed fetch with no cached body reports no nodes; that is not a change.
        if info.nodes.is_empty() && info.last_error.is_some() {
            continue;
        }
        let before: HashSet<&String> = old.nodes.iter().collect();
        let after: HashSet<&String> = info.nodes.iter().collect();
        let added: Vec<String> = info.nodes.iter().filter(|n| !before.contains(n)).cloned().collect();
        let removed: Vec<String> = old.nodes.iter().filter(|n| !after.contains(n)).cloned().collect();
        let groups_added: Vec<String> = info.groups.iter().filter(|g| !old.groups.contains(g)).cloned().collect();
        let groups_removed: Vec<String> = old.groups.iter().filter(|g| !info.groups.contains(g)).cloned().collect();
        let rules = match (old.rules, info.rules) {
            (Some(a), Some(b)) if a != b => Some((a, b)),
            _ => None,
        };
        if !added.is_empty() || !removed.is_empty() || !groups_added.is_empty() || !groups_removed.is_empty() || rules.is_some() {
            let at = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
            info.change = Some(SubscriptionChange { at, added, removed, groups_added, groups_removed, rules });
        }
    }
}

/// Public, credential-free catalog. References are scoped to a named source.
#[derive(Debug, Clone, Serialize)]
pub struct SubscriptionNode {
    pub id: String,
    pub name: String,
    pub source: String,
    pub kind: String,
    pub server: String,
    pub port: u16,
    pub udp: bool,
}

/// Escape config delimiters while keeping ordinary Unicode names readable.
pub fn node_reference(source: &str, name: &str) -> String {
    fn component(value: &str) -> String {
        let mut out = String::new();
        for c in value.chars() {
            if c.is_control() || c.is_ascii_whitespace() || matches!(c, '%' | '/' | ',' | '=' | '|' | '"' | '@') {
                let mut bytes = [0; 4];
                for b in c.encode_utf8(&mut bytes).as_bytes() {
                    out.push_str(&format!("%{b:02X}"));
                }
            } else {
                out.push(c);
            }
        }
        out
    }
    format!("@{}/{}", component(source), component(name))
}

pub fn group_reference(source: &str, name: &str) -> String {
    let node = node_reference(source, name);
    let (prefix, component) = node.split_once('/').unwrap();
    format!("{prefix}/group/{component}")
}

fn register_nodes(cfg: &mut Config, source: &str, nodes: &[(String, ProxyDef)]) -> Result<()> {
    let mut names = HashSet::new();
    for (name, def) in nodes {
        if !names.insert(name) {
            bail!("subscription {source:?} has duplicate node name {name:?}; node names within a source must be unique");
        }
        let id = node_reference(source, name);
        if cfg.proxies.iter().any(|(n, _)| n == &id) || cfg.groups.iter().any(|g| g.name == id) {
            bail!("subscription node reference {id:?} is already used");
        }
        cfg.proxies.push((id.clone(), def.clone()));
        cfg.subscription_nodes.push(describe(&id, name, source, def)?);
    }
    Ok(())
}

/// Provider notices sometimes masquerade as working proxies.
pub fn is_metadata(name: &str, server: &str, port: u16, local_source: bool) -> bool {
    static RE: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    let re = RE.get_or_init(|| regex::Regex::new(
        r"(?i)剩余流量|套餐到期|到期时间|流量重置|官网|重置|流量|有效期|到期|\b(?:traffic|expire|expiry|expiration|reset|website)\b|official\s*(?:site|website)|\d+(?:\.\d+)?\s*[KMGT]B\s*[|/丨]\s*\d+(?:\.\d+)?\s*[KMGT]B"
    ).unwrap());
    let server = server.trim_matches(['[', ']']).trim_end_matches('.');
    port <= 1 || matches!(server, "0.0.0.0" | "1.1.1.1") || (!local_source && is_loopback(server)) || re.is_match(name)
}

fn is_loopback(host: &str) -> bool {
    let host = host.trim_matches(['[', ']']).trim_end_matches('.');
    host.eq_ignore_ascii_case("localhost") || host.parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback())
}

fn node_is_metadata(name: &str, def: &ProxyDef, local_source: bool) -> bool {
    let endpoint = def.endpoint();
    is_metadata(name, &endpoint.host_str(), endpoint.port, local_source)
}

/// Parses a subscription body; returns named nodes and a list of skip reasons.
pub fn parse(text: &str) -> (Vec<(String, ProxyDef)>, Vec<SkippedNode>) {
    let (nodes, skipped, _) = parse_with_metadata(text, "");
    (nodes, skipped)
}

/// A subscription body as text: without a BOM, and base64-decoded when it is not already a
/// list, YAML, sing-box JSON or a Surge config. Node parsing, providers and `dialer-proxy`
/// all read this same text, so an encoded full config keeps its chains and providers.
pub(crate) fn decoded_body(text: &str) -> std::borrow::Cow<'_, str> {
    let text = text.trim_start_matches('\u{feff}');
    if text.contains("://")
        || text.contains(',')
        || crate::yaml_nodes::looks_like(text)
        || crate::singbox_nodes::looks_like(text)
        || text.trim_start().starts_with("#!MANAGED-CONFIG")
        || text.lines().any(|l| l.trim().eq_ignore_ascii_case("[Proxy]"))
    {
        std::borrow::Cow::Borrowed(text)
    } else {
        std::borrow::Cow::Owned(b64_str(text).unwrap_or_default())
    }
}

pub(crate) fn parse_with_metadata(text: &str, source: &str) -> (Vec<(String, ProxyDef)>, Vec<SkippedNode>, Vec<String>) {
    let local_source = match url::Url::parse(source) {
        Ok(url) => url.scheme() == "file" || url.host_str().is_some_and(is_loopback),
        Err(_) => !source.is_empty() && !source.contains("://"),
    };
    let text = decoded_body(text);
    let text = text.as_ref();
    if crate::yaml_nodes::looks_like(text) {
        return crate::yaml_nodes::parse_with_metadata(text, local_source)
            .unwrap_or_else(|e| (Vec::new(), vec![SkippedNode::new("", "node:invalid".into(), &e)], Vec::new()));
    }
    if crate::singbox_nodes::looks_like(text) {
        return crate::singbox_nodes::parse_with_metadata(text, local_source)
            .unwrap_or_else(|e| (Vec::new(), vec![SkippedNode::new("", "node:invalid".into(), &e)], Vec::new()));
    }
    let profile = text.starts_with("#!MANAGED-CONFIG") || text.lines().any(|l| l.trim().eq_ignore_ascii_case("[Proxy]"));
    let mut in_proxy = !profile;
    let (mut nodes, mut skipped, mut notices) = (Vec::new(), Vec::new(), Vec::new());
    for line in text.lines().map(str::trim) {
        if profile && line.starts_with('[') && line.ends_with(']') {
            in_proxy = line.eq_ignore_ascii_case("[Proxy]");
            continue;
        }
        if !in_proxy || line.is_empty() || line.starts_with(['#', ';']) || line.starts_with("//") {
            continue;
        }
        if let Some((_, value)) = line.split_once('=') {
            let kind = value.split(',').next().unwrap_or_default().trim();
            if matches!(kind.to_ascii_lowercase().as_str(), "direct" | "reject" | "reject-tinygif" | "reject-drop") {
                continue;
            }
        }
        let link = !profile && line.contains("://");
        let parsed = if link {
            parse_link_reporting(line).map(|(name, def, ignored)| (name.unwrap_or_else(|| format!("node {}", nodes.len() + 1)), def, ignored))
        } else {
            crate::config::parse_subscription_proxy(line)
        };
        match parsed {
            Ok((name, def, _)) if node_is_metadata(&name, &def, local_source) => notices.push(name),
            Ok((name, def, ignored)) => {
                skipped.extend(SkippedNode::ignored_all(&name, &ignored));
                nodes.push((name, def));
            }
            Err(e) => {
                warn!("subscription entry skipped: {e:#}");
                let name = if link { link_name(line) } else { line.split_once('=').map(|(name, _)| name.trim().to_string()) };
                skipped.push(SkippedNode::from_error(name.unwrap_or_else(|| format!("node {}", nodes.len() + skipped.len() + 1)), &e));
            }
        }
    }
    (nodes, skipped, notices)
}

/// The node library, next to the profiles and shared by all of them: subscriptions,
/// manually added nodes and chains (`relay` groups of nodes). Only the app writes it.
pub const NODE_LIBRARY_FILE: &str = "nodes.library";
/// `use=*` and a template's `include-all-providers`: every node in the profile's
/// `[Node Scope]` (every node without one): subscription nodes, manual nodes, chains.
pub const ALL_NODES: &str = "*";

/// Adds the node library in `dir` to `cfg`. Its names may not repeat a name the profile
/// defines; a clash names both instead of picking one. A missing file is an empty library.
pub fn merge_node_library(cfg: &mut Config, dir: &Path) -> Result<()> {
    let path = dir.join(NODE_LIBRARY_FILE);
    let text = match std::fs::read_to_string(&path) {
        Ok(text) => text,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(anyhow!(e).context(format!("read {}", path.display()))),
    };
    let library = node_library(&text).map_err(|e| e.context(format!("node library {}", path.display())))?;
    let mut profile: HashMap<String, &'static str> = HashMap::new();
    for p in &cfg.providers {
        profile.insert(p.name.clone(), "订阅");
    }
    for (name, _) in &cfg.proxies {
        profile.insert(name.clone(), "节点");
    }
    for g in &cfg.groups {
        profile.insert(g.name.clone(), "策略组");
    }
    let names = library
        .providers
        .iter()
        .map(|p| (p.name.as_str(), "订阅"))
        .chain(library.proxies.iter().map(|(n, _)| (n.as_str(), "节点")))
        .chain(library.groups.iter().map(|g| (g.name.as_str(), "链路")));
    for (name, kind) in names {
        if let Some(theirs) = profile.get(name) {
            bail!("节点库里的{kind}「{name}」和这份配置里的{theirs}「{name}」同名，请修改其中一个");
        }
    }
    cfg.library_chains.extend(library.groups.iter().map(|g| g.name.clone()));
    cfg.library_subscriptions.extend(library.providers.iter().map(|p| p.name.clone()));
    cfg.providers.extend(library.providers);
    cfg.proxies.extend(library.proxies);
    cfg.groups.extend(library.groups);
    Ok(())
}

/// The node library's text as a config: only subscriptions, nodes and chains, each made
/// of nodes (library nodes, other library chains, `@subscription/node`).
pub(crate) fn node_library(text: &str) -> Result<Config> {
    for line in text.lines().map(str::trim) {
        if line.starts_with('[') && line.ends_with(']') && !matches!(&line[1..line.len() - 1], "Subscription" | "Proxy" | "Proxy Group") {
            bail!("the node library holds only [Subscription], [Proxy] and [Proxy Group] (chains), not {line}");
        }
    }
    let library = Config::parse(text)?;
    if let Some(bad) = library.providers.iter().find(|p| p.template) {
        bail!("{:?} in the node library must be a plain node subscription", bad.name);
    }
    let nodes: HashSet<&str> = library.proxies.iter().map(|(n, _)| n.as_str()).chain(library.groups.iter().map(|g| g.name.as_str())).collect();
    for g in &library.groups {
        if g.kind != GroupKind::Relay {
            bail!("{:?} in the node library is not a chain; policy groups belong in a profile", g.name);
        }
        if let Some(bad) = g.options.iter().find(|o| !o.starts_with('@') && !nodes.contains(o.as_str())) {
            bail!("chain {:?} goes through {bad:?}, which is not a node; a chain that starts from a policy group belongs in a profile", g.name);
        }
    }
    if !library.rules.is_empty() {
        bail!("the node library cannot hold rules");
    }
    Ok(library)
}

/// What a node is apart from its name, for scopes, regions and protocol filters.
fn describe(id: &str, name: &str, source: &str, def: &ProxyDef) -> Result<SubscriptionNode> {
    let line = def.to_line("node");
    let parts: Vec<_> = line.split_once('=').unwrap().1.split(',').map(str::trim).collect();
    // A named direct exit has no server of its own.
    let (server, port) = match parts.get(1..3) {
        Some([server, port]) if !server.contains('=') => (server.to_string(), port.parse()?),
        _ => (String::new(), 0),
    };
    Ok(SubscriptionNode { id: id.into(), name: name.into(), source: source.into(), kind: parts[0].into(), server, port, udp: def.udp_enabled() })
}

/// Which subscriptions a manual update downloads now: every one, or one by name (the nodes
/// inspector's 更新此订阅); the rest keep their cache until their own interval.
#[derive(Clone, Debug)]
enum Refresh {
    All,
    Only(String),
}

impl Refresh {
    fn covers(&self, name: &str) -> bool {
        match self {
            Refresh::All => true,
            Refresh::Only(only) => only == name,
        }
    }
    /// The one subscription asked for by name: its download counts as asked for (a network
    /// failure is a failure, `ruleset::as_requested`); the others that happen to be due in the
    /// same build stay background downloads, so they cannot fail or mark this update.
    fn asks_for(&self, name: &str) -> bool {
        matches!(self, Refresh::Only(only) if only == name)
    }
}

/// A single update names a subscription the profile has; an unknown or empty name is refused
/// (`POST /v1/subscriptions/update?name=`), not a reload that downloads nothing.
pub fn require_named(cfg: &Config, name: &str) -> Result<()> {
    if name.is_empty() || !cfg.providers.iter().any(|p| p.name == name) {
        bail!(crate::problem::Cause::new(crate::problem::Code::Failed, format!("unknown subscription {name:?}")));
    }
    Ok(())
}

tokio::task_local! { static FORCE_REFRESH: Option<Refresh>; }

/// A manual update owns its force-download policy; concurrent background builds
/// must neither consume that request nor inherit it.
pub async fn with_refresh<T>(force: bool, future: impl std::future::Future<Output = T>) -> T {
    FORCE_REFRESH.scope(force.then_some(Refresh::All), future).await
}

/// As `with_refresh`, for one subscription: it is downloaded now, the others are not.
pub async fn with_refresh_of<T>(name: &str, future: impl std::future::Future<Output = T>) -> T {
    FORCE_REFRESH.scope(Some(Refresh::Only(name.to_string())), future).await
}

fn validate_download(text: &str, source: &str) -> Result<()> {
    let (nodes, skipped, notices) = parse_with_metadata(text, source);
    let remote = source.starts_with("http://") || source.starts_with("https://");
    if !nodes.is_empty() || (!remote && !notices.is_empty()) {
        return Ok(());
    }
    if remote && !notices.is_empty() {
        bail!(crate::problem::Cause::new(crate::problem::Code::FetchNoNodes, "subscription contains notices but no usable nodes"));
    }
    let decoded = b64_str(text);
    let content = decoded
        .as_deref()
        .filter(|_| !text.contains(',') && !text.contains("://") && !crate::yaml_nodes::looks_like(text) && !crate::singbox_nodes::looks_like(text))
        .unwrap_or(text);
    if !remote
        && content.lines().all(|line| {
            let line = line.trim();
            line.is_empty() || line.starts_with(['#', ';']) || line.starts_with("//")
        })
    {
        return Ok(());
    }
    if crate::yaml_nodes::looks_like(content) {
        // An empty list is valid, and so is a whole profile whose nodes all come
        // from its providers: its groups and rules are what a managed source loads.
        if let Ok(v) = crate::yaml_nodes::load(content) {
            let proxies = v.get("proxies");
            let empty = proxies.and_then(serde_norway::Value::as_sequence).is_some_and(Vec::is_empty);
            let topology = v.get("proxy-groups").and_then(serde_norway::Value::as_sequence).is_some_and(|g| !g.is_empty())
                || v.get("proxy-providers").and_then(serde_norway::Value::as_mapping).is_some_and(|p| !p.is_empty());
            if empty || (topology && proxies.is_none_or(serde_norway::Value::is_null)) {
                return Ok(());
            }
        }
    } else if crate::singbox_nodes::looks_like(content) {
        if serde_json::from_str::<serde_json::Value>(content).ok().and_then(|v| v.get("outbounds").and_then(serde_json::Value::as_array).map(Vec::is_empty))
            == Some(true)
        {
            return Ok(());
        }
    } else if skipped.is_empty() && content.lines().any(|line| line.trim().eq_ignore_ascii_case("[Proxy]") || line.trim().eq_ignore_ascii_case("[Proxy Group]"))
    {
        return Ok(());
    }
    bail!("subscription has no usable nodes or valid empty proxy list ({} invalid entries)", skipped.len())
}

pub(crate) fn resolve_source_paths(nodes: &mut [(String, ProxyDef)], source: &str, base: &Path) -> Result<()> {
    let origin = match url::Url::parse(source) {
        Ok(url) if url.scheme() == "file" => Some(url.to_file_path().map_err(|_| anyhow!("invalid local subscription URL"))?),
        Ok(_) => None,
        Err(_) => Some(base.join(source)),
    };
    // Local source files own their relative assets. Remote subscriptions can
    // still refer to credentials intentionally stored beside the user's config.
    let directory = origin.as_deref().and_then(Path::parent).unwrap_or(base);
    for (_, node) in nodes {
        match node.underlying_mut() {
            ProxyDef::Ssh(config) => config.resolve_paths(directory),
            ProxyDef::Masque(config) => config.resolve_paths(directory),
            _ => {}
        }
    }
    Ok(())
}

pub async fn expand(cfg: &mut Config, base: &Path, strict: bool) -> Result<()> {
    let refresh = FORCE_REFRESH.try_with(Clone::clone).ok().flatten();
    let max_age = |name: &str, secs: u64| if refresh.as_ref().is_some_and(|r| r.covers(name)) { Duration::ZERO } else { Duration::from_secs(secs) };
    let mut source_names = HashSet::new();
    for name in cfg.providers.iter().map(|p| &p.name) {
        if !source_names.insert(name.clone()) {
            bail!("duplicate subscription source {name:?}");
        }
    }
    // Manual nodes (the library's and the profile's own) are the proxies there are before
    // any subscription adds its nodes.
    let manual: Vec<(String, ProxyDef)> = cfg.proxies.clone();
    let mut taken: HashSet<String> = cfg.proxies.iter().map(|(n, _)| n.clone()).collect();
    taken.extend(cfg.groups.iter().map(|g| g.name.clone()));
    taken.extend(["DIRECT".to_string(), "REJECT".to_string()]);
    let mut imported_rules: HashMap<String, Vec<(String, crate::rule::Rule)>> = HashMap::new();
    cfg.subscriptions.clear();
    cfg.template_renames.clear();
    cfg.subscription_nodes.clear();
    for provider in cfg.providers.clone() {
        // Groups and rules come only from Sluice's own templates; any other source gives nodes.
        if provider.template && !provider.path.starts_with("sluice:") {
            bail!("subscription {:?}: a template must be a Sluice template (sluice:template/…)", provider.name);
        }
        let interval = if provider.template { provider.update_interval_secs.min(TEMPLATE_CHECK_SECS) } else { provider.update_interval_secs };
        let fetch = fetch_validated(&provider.path, base, max_age(&provider.name, interval), provider.user_agent.as_deref(), |text| {
            validate_download(text, &provider.path)
        });
        let result = if refresh.as_ref().is_some_and(|r| r.asks_for(&provider.name)) { crate::ruleset::as_requested(fetch).await } else { fetch.await };
        let mut template = None;
        let (text, metadata, last_error) = match result {
            Ok(r) => {
                if provider.template {
                    template =
                        Some(TemplateStatus { version: crate::ruleset::template_version(&r.text), from: r.from.to_string(), renamed_overrides: Vec::new() });
                }
                let fetched = !matches!(r.from, "cache" | "startup cache" | "stale cache" | "signed-cache");
                (r.text, r.metadata, crate::problem::settled_failure(&provider.path, r.last_error, fetched))
            }
            Err(e) if strict && !cfg.library_subscriptions.contains(&provider.name) => return Err(e.context(format!("subscription {:?}", provider.name))),
            Err(e) => {
                warn!("{}", subscription_failure(&provider.name, &format!("{e:#}")));
                (String::new(), Default::default(), crate::problem::settled_failure(&provider.path, Some(crate::problem::Failure::of(&e)), false))
            }
        };
        let text = decoded_body(&text).into_owned();
        let (mut nodes, mut skipped, notices) = parse_with_metadata(&text, &provider.path);
        resolve_source_paths(&mut nodes, &provider.path, base)?;
        let mut nodes = usable_nodes(&provider.name, nodes, &mut skipped);
        let filter = provider.filter.as_deref().map(crate::util::NameFilter::new).transpose()?;
        let exclude = provider.exclude.as_deref().map(crate::util::NameFilter::new).transpose()?;
        nodes.retain(|(name, _)| filter.as_ref().is_none_or(|re| re.is_match(name)) && !exclude.as_ref().is_some_and(|re| re.is_match(name)));
        info!("{}", expansion_summary(&provider.name, nodes.len(), &provider.path, &summarize(&skipped)));
        cfg.subscriptions.push(SubscriptionInfo {
            group: provider.name.clone(),
            url: provider.path.clone(),
            metadata,
            last_error,
            node_count: nodes.len(),
            notices,
            skipped: skipped
                .iter()
                .filter(|n| filter.as_ref().is_none_or(|re| re.is_match(&n.name)) && !exclude.as_ref().is_some_and(|re| re.is_match(&n.name)))
                .cloned()
                .collect(),
            nodes: nodes.iter().map(|(n, _)| n.clone()).collect(),
            groups: Vec::new(),
            rules: None,
            change: None,
            template,
        });
        register_nodes(cfg, &provider.name, &nodes)?;
        if provider.template {
            for (old, new) in crate::ruleset::template_renames(&text) {
                cfg.template_renames.push((group_reference(&provider.name, &old), group_reference(&provider.name, &new)));
            }
        }
        if !provider.template && crate::yaml_nodes::looks_like(&text) {
            // A full config is still only nodes here: its providers' nodes count under this
            // subscription, and `dialer-proxy` becomes a chain inside it.
            let mut extra = provider_nodes(cfg, &provider, &text, base, &|secs| max_age(&provider.name, secs)).await?;
            let doc = crate::yaml_nodes::load(&text).ok();
            if let Some(doc) = &doc {
                extra.extend(apply_dialers(cfg, &provider.name, doc)?);
            }
            if let Some(info) = cfg.subscriptions.last_mut() {
                for (name, skip) in extra {
                    match skip {
                        Some(skip) => {
                            info.nodes.retain(|n| n != &name);
                            info.skipped.push(skip);
                        }
                        None => {
                            info.nodes.push(name);
                        }
                    }
                }
                info.node_count = info.nodes.len();
            }
        }
        if provider.template {
            let before = cfg.groups.len();
            let local: HashSet<String> = cfg.groups.iter().map(|g| g.name.clone()).collect();
            import_source_groups(cfg, &provider, &text)?;
            let prefix = group_reference(&provider.name, "");
            let names: Vec<String> =
                cfg.groups[before..].iter().map(|g| g.name.strip_prefix(&prefix).map_or_else(|| g.name.clone(), crate::profile_import::unescape)).collect();
            if provider.template {
                // Overridden groups are not imported, so the template's own names come from its text.
                let sources = source_groups_context(cfg, &provider, source_yaml(&text).as_ref());
                let all: Vec<String> = parse_group_defs_report(&provider.name, &text, &sources)
                    .map(|(groups, _)| groups.into_iter().map(|g| g.name).collect())
                    .unwrap_or_default();
                let stale = renamed_overrides(&provider.name, &crate::ruleset::template_renames(&text), &local, &all);
                for o in &stale {
                    warn!("template {:?}: local group {:?} overrides a group the template renamed to {:?}", provider.name, o.from, o.to);
                }
                if let Some(t) = cfg.subscriptions.last_mut().and_then(|i| i.template.as_mut()) {
                    t.renamed_overrides = stale;
                }
            }
            if let Some(info) = cfg.subscriptions.last_mut() {
                info.groups = names;
            }
        }
        if provider.template {
            let rules = source_rules(cfg, &provider, &text);
            if let Some(info) = cfg.subscriptions.last_mut() {
                info.rules = Some(rules.len());
            }
            imported_rules.insert(provider.name.clone(), rules);
        }
    }
    // Source rules go where their SUBSCRIPTION-RULES line is; the first source FINAL
    // replaces the local one, which only serves until the source has loaded once.
    // A skipped source rule is left out; skipping the source FINAL keeps the local one.
    // The modules' rules already carry theirs (`module::apply`); the profile's own have none.
    let mut origins: Vec<Option<crate::config::RuleOrigin>> = std::mem::take(&mut cfg.rule_origins);
    origins.resize(cfg.rules.len(), None);
    let origin = |source: &str, id: &str| Some(crate::config::RuleOrigin { source: source.to_string(), id: id.to_string(), kind: "template" });
    let mut offset = 0;
    let mut source_final = None;
    for (index, name, skip) in std::mem::take(&mut cfg.rule_imports) {
        let rules = imported_rules.get(&name).ok_or_else(|| anyhow!("SUBSCRIPTION-RULES,{name}: no [Subscription] {name:?} with import-rules=true"))?;
        let kept: Vec<_> = rules.iter().filter(|(id, _)| !skip.contains(id)).collect();
        let end = kept.iter().position(|(_, rule)| matches!(rule.matcher, crate::rule::Matcher::Final)).unwrap_or(kept.len());
        let at = (index + offset).min(cfg.rules.len());
        cfg.rules.splice(at..at, kept[..end].iter().map(|(_, rule)| rule.clone()));
        origins.splice(at..at, kept[..end].iter().map(|(id, _)| origin(&name, id)));
        offset += end;
        if source_final.is_none() {
            source_final = kept.get(end).map(|(id, rule)| (name.clone(), id.clone(), rule.clone()));
        }
    }
    if let Some((name, id, rule)) = source_final {
        match cfg.rules.last_mut() {
            Some(last) if matches!(last.matcher, crate::rule::Matcher::Final) => {
                let replaced = std::mem::replace(last, rule).policy;
                *origins.last_mut().expect("origin per rule") = origin(&name, &id);
                drop_shadowed_fallback(cfg, &name, &replaced);
            }
            _ => {
                cfg.rules.push(rule);
                origins.push(origin(&name, &id));
            }
        }
    }
    cfg.rule_origins = origins;
    let available: HashSet<_> = cfg.subscription_nodes.iter().map(|n| n.id.as_str()).collect();
    let prefixes: Vec<_> = source_names.iter().map(|s| node_reference(s, "")).collect();
    let concrete: HashSet<String> = cfg.proxies.iter().map(|(name, _)| name.clone()).chain(cfg.groups.iter().map(|g| g.name.clone())).collect();
    // A node reached through a dialer relay is offered as that relay wherever a group
    // takes all of its source's nodes.
    // Only the relays an import made for `dialer-proxy`, which carry the name of the node
    // they lead to; library chains and a profile's own relays are nodes or policies of
    // their own and never stand in for a node.
    let dialer_relay = |g: &GroupDef| {
        let escaped = node_reference("x", &g.name);
        let tail = &escaped["@x/".len()..];
        g.kind == GroupKind::Relay
            && g.options.len() == 2
            && g.options[1].starts_with('@')
            && g.options[1].ends_with(&format!("/{tail}"))
            && !cfg.library_chains.contains(&g.name)
    };
    let chained: HashMap<String, String> = cfg.groups.iter().filter(|g| dialer_relay(g)).map(|g| (g.options[1].clone(), g.name.clone())).collect();
    // The regions some group stands for; a node exiting elsewhere is "other".
    let regions: HashSet<String> = cfg.groups.iter().filter_map(|g| g.node_region.clone()).filter(|r| r != "OTHER").collect();
    // Groups the dialer itself goes through cannot offer that node: the chain would
    // need itself as its first hop.
    let mut dialer_paths: HashMap<String, HashSet<String>> = HashMap::new();
    for (node, relay) in &chained {
        let first = cfg.groups.iter().find(|g| &g.name == relay).map(|g| g.options[0].clone()).unwrap_or_default();
        let mut seen = HashSet::new();
        let mut queue = vec![first];
        while let Some(name) = queue.pop() {
            if !seen.insert(name.clone()) {
                continue;
            }
            if let Some(group) = cfg.groups.iter().find(|g| g.name == name) {
                queue.extend(group.options.iter().cloned());
            }
        }
        dialer_paths.insert(node.clone(), seen);
    }
    let all_nodes = AllNodes::new(cfg, &manual)?;
    cfg.node_scope_missing = all_nodes.missing;
    cfg.scoped_node_options = cfg.node_scope.as_ref().map(|_| all_nodes.nodes.iter().map(|(_, name)| name.clone()).collect());
    for g in &mut cfg.groups {
        let takes_all = g.sources.iter().any(|s| s == ALL_NODES);
        g.sources.retain(|s| s != ALL_NODES);
        let filter = g.node_filter.as_deref().map(crate::util::NameFilter::new).transpose()?;
        let exclude = g.node_exclude_filter.as_deref().map(crate::util::NameFilter::new).transpose()?;
        let exclude_region = g.node_exclude_region_filter.as_deref().map(crate::util::NameFilter::new).transpose()?;
        // A region group's name filter only guesses; a confirmed exit region decides.
        let region_of = |n: &SubscriptionNode| cfg.node_regions.get(&node_identity(n));
        let in_region = |n: &SubscriptionNode| match (&g.node_region, region_of(n)) {
            (Some(region), Some(exit)) if region == "OTHER" => Some(!regions.contains(exit.as_str())),
            (Some(region), Some(exit)) => Some(region == exit),
            _ => None,
        };
        let wanted = |n: &SubscriptionNode| {
            in_region(n).unwrap_or_else(|| filter.as_ref().is_none_or(|re| re.is_match(&n.name)))
                && !region_of(n).map_or_else(|| exclude_region.as_ref().is_some_and(|re| re.is_match(&n.name)), |r| g.node_exclude_regions.contains(r))
                && !exclude.as_ref().is_some_and(|re| re.is_match(&n.name))
                && !g.node_exclude_type.iter().any(|kind| node_is_type(n, kind))
        };
        if takes_all {
            let picked: Vec<String> = all_nodes
                .nodes
                .iter()
                .filter(|(n, _)| wanted(n))
                .filter(|(n, _)| !dialer_paths.get(&n.id).is_some_and(|path| path.contains(&g.name)))
                .map(|(n, option)| chained.get(&n.id).filter(|relay| **relay != g.name).cloned().unwrap_or_else(|| option.clone()))
                .filter(|option| option != &g.name)
                .collect();
            g.options.extend(picked);
        }
        for source in &g.sources {
            if !source_names.contains(source) {
                bail!("group {:?} refers to unknown subscription {source:?}", g.name);
            }
            let mut nodes: Vec<&SubscriptionNode> = cfg.subscription_nodes.iter().filter(|n| &n.source == source).collect();
            // Byte order, as Go's `slices.Sort` that mihomo uses.
            if g.sources_by_name.contains(source) {
                nodes.sort_by(|a, b| a.name.cmp(&b.name));
            }
            let picked: Vec<_> = nodes
                .into_iter()
                .filter(|n| wanted(n))
                .filter(|n| !dialer_paths.get(&n.id).is_some_and(|path| path.contains(&g.name)))
                .map(|n| chained.get(&n.id).filter(|relay| **relay != g.name).cloned().unwrap_or_else(|| n.id.clone()))
                .collect();
            g.options.extend(picked);
        }
        for option in &g.options {
            if option.starts_with('@')
                && option.contains('/')
                && !available.contains(option.as_str())
                && !concrete.contains(option.as_str())
                && !prefixes.iter().any(|prefix| option.starts_with(prefix))
            {
                bail!("group {:?} refers to an unknown subscription node source in {option:?}", g.name);
            }
        }
        let mut seen = HashSet::new();
        g.options.retain(|option| {
            if option.starts_with('@') && option.contains('/') && !available.contains(option.as_str()) && !concrete.contains(option.as_str()) {
                warn!("group {:?}: subscription node {option:?} is unavailable; skipping it", g.name);
                return false;
            }
            seen.insert(option.clone())
        });
        if g.options.is_empty() {
            warn!("group {:?} has no usable nodes; it will REJECT", g.name);
            g.options.push("REJECT".into());
            g.empty = true;
        }
    }
    prune_empty_template_groups(cfg);
    Ok(())
}

/// Pasted or file text read as manually added nodes: `[Proxy]` lines for the node
/// library, chains for `dialer-proxy` (the node itself kept as "<name> 直连"), and what
/// could not be used. Names are made safe for a `[Proxy]` line and unique.
#[derive(Debug, Default, Serialize)]
pub struct ManualImport {
    pub nodes: Vec<String>,
    pub chains: Vec<String>,
    pub skipped: Vec<SkippedNode>,
}

pub fn manual_nodes(text: &str) -> ManualImport {
    let (nodes, mut skipped, _) = parse_with_metadata(text, "");
    let nodes = usable_nodes("pasted", nodes, &mut skipped);
    let mut taken = HashSet::new();
    let mut unique = |raw: &str| {
        let base: String = raw.chars().map(|c| if matches!(c, '=' | ',' | '\r' | '\n') { ' ' } else { c }).collect::<String>().trim().to_string();
        // A line starting with a comment marker would be read as a comment, and a section
        // heading as a heading: the node would vanish from the library it was added to.
        let base = base.trim_start_matches(['#', ';', '/', '[']).trim().to_string();
        let base = if base.is_empty() { "节点".to_string() } else { base };
        let mut name = base.clone();
        let mut n = 2;
        while !taken.insert(name.clone()) {
            name = format!("{base} {n}");
            n += 1;
        }
        name
    };
    let dialers: HashMap<String, String> = crate::yaml_nodes::looks_like(text)
        .then(|| crate::yaml_nodes::load(text).ok())
        .flatten()
        .map(|doc| crate::yaml_nodes::dialer_chains(&doc).into_iter().collect())
        .unwrap_or_default();
    let parsed: HashSet<&str> = nodes.iter().map(|(n, _)| n.as_str()).collect();
    let mut names: HashMap<String, String> = HashMap::new();
    let mut out = ManualImport::default();
    for (name, def) in &nodes {
        if let Some(dialer) = dialers.get(name) {
            let mut hop = dialer.as_str();
            let mut looped = false;
            for _ in 0..16 {
                if hop == name {
                    looped = true;
                    break;
                }
                match dialers.get(hop) {
                    Some(next) => hop = next,
                    None => break,
                }
            }
            let reason = if looped {
                Some(format!("dialer-proxy chain of {name:?} loops back to itself"))
            } else if !parsed.contains(dialer.as_str()) {
                Some(format!("dialer-proxy {dialer:?} is not one of the pasted nodes (a policy group is not imported)"))
            } else {
                None
            };
            if let Some(reason) = reason {
                out.skipped.push(SkippedNode { name: name.clone(), key: "node-option:dialer-proxy".into(), reason, kept: false });
                continue;
            }
            let direct = unique(&format!("{name} 直连"));
            out.nodes.push(def.to_line(&direct));
            names.insert(format!("{name}\u{0}direct"), direct);
            names.insert(name.clone(), unique(name));
            continue;
        }
        let safe = unique(name);
        out.nodes.push(def.to_line(&safe));
        // A repeated name: a chain's dialer means the first one.
        names.entry(name.clone()).or_insert(safe);
    }
    for (name, dialer) in &dialers {
        let (Some(chain), Some(direct), Some(first)) = (names.get(name), names.get(&format!("{name}\u{0}direct")), names.get(dialer)) else { continue };
        // A dialer that is itself chained goes through its own chain first.
        out.chains.push(format!("{chain} = relay, {first}, {direct}"));
    }
    out.chains.sort();
    out.skipped.extend(skipped);
    out
}

/// The nodes of a full config's `proxy-providers`, registered under `provider`'s name
/// as `@<subscription>/<provider>/<node>` with the node's own name for display. Returns
/// (name, None) for each node added and (provider, Some(why)) for a provider that could
/// not be used. A provider's own providers are not followed.
async fn provider_nodes(
    cfg: &mut Config,
    provider: &crate::config::SubscriptionDef,
    text: &str,
    base: &Path,
    max_age: &impl Fn(u64) -> Duration,
) -> Result<Vec<(String, Option<SkippedNode>)>> {
    let Ok(doc) = crate::yaml_nodes::load(text) else { return Ok(Vec::new()) };
    let mut issues = Vec::new();
    // A relative subscription path is a file next to the profile; providers resolve from it.
    let origin = if url::Url::parse(&provider.path).is_ok() || Path::new(&provider.path).is_absolute() {
        provider.path.clone()
    } else {
        base.join(&provider.path).to_string_lossy().into_owned()
    };
    let mut unusable = Vec::new();
    let specs = crate::profile_import::provider_subscriptions(&doc, &origin, &provider.name, &mut issues, &mut unusable);
    let mut out = Vec::new();
    // Options that only tune a provider (health checks, size limits) do not skip it.
    for (name, key) in unusable {
        out.push((
            String::new(),
            Some(SkippedNode { name: name.clone(), key: key.clone(), reason: format!("provider {name:?} not used: {key}"), kept: false }),
        ));
    }
    for spec in specs {
        let def = Config::parse(&format!("[Subscription]\n{}\n", spec.line))?.providers.remove(0);
        // The same address is already a subscription (written by hand, or by an older
        // import): its nodes are there once, under that name. Kept on purpose.
        if cfg.providers.iter().any(|p| p.path == def.path) {
            continue;
        }
        let interval = if def.update_interval_secs == 86400 { provider.update_interval_secs } else { def.update_interval_secs };
        let fetched = fetch_validated(&def.path, base, max_age(interval), def.user_agent.as_deref().or(provider.user_agent.as_deref()), |text| {
            validate_download(text, &def.path)
        })
        .await;
        let body = match fetched {
            Ok(result) => decoded_body(&result.text).into_owned(),
            Err(e) => {
                warn!("{}", subscription_failure(&format!("{}/{}", provider.name, spec.clash), &format!("{e:#}")));
                out.push((
                    spec.clash.clone(),
                    Some(SkippedNode {
                        name: spec.clash.clone(),
                        key: "provider:download".into(),
                        reason: format!("provider {:?} could not be downloaded: {}", spec.clash, crate::connection_failure::chain_text(&e)),
                        kept: false,
                    }),
                ));
                continue;
            }
        };
        let (mut nodes, mut skipped, _) = parse_with_metadata(&body, &def.path);
        resolve_source_paths(&mut nodes, &def.path, base)?;
        let nodes = usable_nodes(&provider.name, nodes, &mut skipped);
        let filter = def.filter.as_deref().map(crate::util::NameFilter::new).transpose()?;
        let exclude = def.exclude.as_deref().map(crate::util::NameFilter::new).transpose()?;
        // The subscription's own filters cover its providers' nodes too.
        let outer_filter = provider.filter.as_deref().map(crate::util::NameFilter::new).transpose()?;
        let outer_exclude = provider.exclude.as_deref().map(crate::util::NameFilter::new).transpose()?;
        let mut seen = HashSet::new();
        for (name, node) in nodes {
            if !filter.as_ref().is_none_or(|re| re.is_match(&name)) || exclude.as_ref().is_some_and(|re| re.is_match(&name)) {
                continue;
            }
            if !outer_filter.as_ref().is_none_or(|re| re.is_match(&name)) || outer_exclude.as_ref().is_some_and(|re| re.is_match(&name)) {
                continue;
            }
            if !seen.insert(name.clone()) {
                continue;
            }
            let id = node_reference(&provider.name, &format!("{}/{name}", spec.clash));
            if cfg.proxies.iter().any(|(n, _)| n == &id) {
                continue;
            }
            cfg.proxies.push((id.clone(), node.clone()));
            cfg.subscription_nodes.push(describe(&id, &name, &provider.name, &node)?);
            out.push((format!("{}/{name}", spec.clash), None));
        }
        out.extend(skipped.into_iter().map(|s| (String::new(), Some(s))));
        // `dialer-proxy` inside the provider: its nodes keep their chains, as the
        // subscription's own nodes do.
        if let Ok(provider_doc) = crate::yaml_nodes::load(&body) {
            for (name, skip) in apply_dialers_in(cfg, &provider.name, &format!("{}/", spec.clash), &provider_doc)? {
                if let Some(skip) = skip {
                    out.retain(|(n, _)| n != &name);
                    out.push((name, Some(skip)));
                }
            }
        }
    }
    Ok(out)
}

/// `dialer-proxy` in a subscription: the node is reached through another node of the
/// same source, so `@source/node` becomes a chain (dialer first) and the node itself
/// stays as a hidden hop. A dialer that is not a node of this source (a policy group of
/// the source config, which is not imported) or a loop skips the node with the reason.
fn apply_dialers(cfg: &mut Config, source: &str, doc: &serde_norway::Value) -> Result<Vec<(String, Option<SkippedNode>)>> {
    apply_dialers_in(cfg, source, "", doc)
}

/// [`apply_dialers`] for the nodes of one provider of a full config, named `<provider>/<node>`
/// inside the subscription (`prefix` is `<provider>/`): a dialer is a node of that provider.
fn apply_dialers_in(cfg: &mut Config, source: &str, prefix: &str, doc: &serde_norway::Value) -> Result<Vec<(String, Option<SkippedNode>)>> {
    let pairs: Vec<(String, String)> =
        crate::yaml_nodes::dialer_chains(doc).into_iter().map(|(n, d)| (format!("{prefix}{n}"), format!("{prefix}{d}"))).collect();
    let mut out = Vec::new();
    let present = |cfg: &Config, name: &str| {
        let id = node_reference(source, name);
        cfg.proxies.iter().any(|(n, _)| n == &id)
    };
    // Already chained through a relay group of the same name (hand-written or older
    // imports): one chain, not two. Kept on purpose.
    let chained = |cfg: &Config, name: &str| {
        let id = node_reference(source, name);
        cfg.groups.iter().any(|g| g.kind == GroupKind::Relay && g.options.get(1) == Some(&id))
    };
    let pairs: Vec<(String, String)> = pairs.into_iter().filter(|(node, _)| present(cfg, node) && !chained(cfg, node)).collect();
    let dialers: HashMap<&str, &str> = pairs.iter().map(|(n, d)| (n.as_str(), d.as_str())).collect();
    // Judge the whole graph before changing anything, so the result does not depend on the
    // order of the nodes: a node is skipped when its chain loops, when its dialer is not a node
    // of this source, or when its dialer is itself skipped.
    let mut skipped: HashMap<&str, String> = HashMap::new();
    for (node, dialer) in &pairs {
        let mut hop = dialer.as_str();
        for _ in 0..16 {
            if hop == node {
                skipped.insert(node, format!("dialer-proxy chain of {node:?} loops back to itself"));
                break;
            }
            match dialers.get(hop) {
                Some(next) => hop = next,
                None => break,
            }
        }
        if !skipped.contains_key(node.as_str()) && !present(cfg, dialer) {
            skipped.insert(node, format!("dialer-proxy {dialer:?} is not a node of this subscription (a policy group of the source config is not imported)"));
        }
    }
    loop {
        let more: Vec<(&str, String)> = pairs
            .iter()
            .filter(|(node, dialer)| !skipped.contains_key(node.as_str()) && skipped.contains_key(dialer.as_str()))
            .map(|(node, dialer)| (node.as_str(), format!("dialer-proxy {dialer:?} cannot be used: {}", skipped[dialer.as_str()])))
            .collect();
        if more.is_empty() {
            break;
        }
        skipped.extend(more);
    }
    for (node, _) in &pairs {
        let id = node_reference(source, node);
        if let Some(reason) = skipped.get(node.as_str()) {
            cfg.proxies.retain(|(n, _)| n != &id);
            cfg.subscription_nodes.retain(|n| n.id != id);
            out.push((node.clone(), Some(SkippedNode { name: node.clone(), key: "node-option:dialer-proxy".into(), reason: reason.clone(), kept: false })));
        }
    }
    let mut taken: HashSet<String> = cfg.proxies.iter().map(|(n, _)| n.clone()).chain(cfg.groups.iter().map(|g| g.name.clone())).collect();
    for (node, dialer) in &pairs {
        if skipped.contains_key(node.as_str()) {
            continue;
        }
        let id = node_reference(source, node);
        // The hidden hop's name must not be one a node of the source already has (`A#direct`).
        let mut direct = format!("{id}#direct");
        let mut n = 2;
        while taken.contains(&direct) {
            direct = format!("{id}#direct{n}");
            n += 1;
        }
        taken.insert(direct.clone());
        if let Some(entry) = cfg.proxies.iter_mut().find(|(n, _)| n == &id) {
            entry.0 = direct.clone();
        }
        cfg.groups.push(crate::config::parse_group(&format!("{id} = relay, {}, {direct}", node_reference(source, dialer)))?);
    }
    Ok(out)
}

/// Every node "all nodes" can offer in this profile, in order (subscription nodes by
/// source, then manual nodes, then library chains), each described for filters and
/// regions, and narrowed to the profile's `[Node Scope]` when it has one. A chain is
/// described by its last hop, which is where its traffic leaves.
struct AllNodes {
    nodes: Vec<(SubscriptionNode, String)>,
    /// Single scoped nodes no subscription, manual node or chain has any more.
    missing: usize,
}

/// Global lists consume the same scope that use=* consumes. Directly constructed
/// local configs (without subscription expansion) use this same AllNodes implementation.
pub(crate) fn scoped_node_names(cfg: &Config) -> Result<Option<Vec<String>>> {
    if cfg.node_scope.is_none() {
        return Ok(None);
    }
    if let Some(names) = &cfg.scoped_node_options {
        return Ok(Some(names.clone()));
    }
    let ids: HashSet<&str> = cfg.subscription_nodes.iter().map(|n| n.id.as_str()).collect();
    let manual = cfg.proxies.iter().filter(|(name, _)| !ids.contains(name.as_str())).cloned().collect::<Vec<_>>();
    Ok(Some(AllNodes::new(cfg, &manual)?.nodes.into_iter().map(|(_, name)| name).collect()))
}

impl AllNodes {
    fn new(cfg: &Config, manual: &[(String, ProxyDef)]) -> Result<Self> {
        let scope = cfg.node_scope.as_ref();
        let in_scope_sub = |n: &SubscriptionNode| scope.is_none_or(|s| s.takes_subscription(&n.source) || s.takes_server(&node_identity(n)));
        let mut nodes: Vec<(SubscriptionNode, String)> = Vec::new();
        let plain: Vec<&str> = cfg.providers.iter().filter(|p| !p.template).map(|p| p.name.as_str()).collect();
        for source in &plain {
            nodes.extend(cfg.subscription_nodes.iter().filter(|n| &n.source == source && in_scope_sub(n)).map(|n| (n.clone(), n.id.clone())));
        }
        let mut by_name: HashMap<&str, SubscriptionNode> = HashMap::new();
        for (name, def) in manual {
            let node = describe(name, name, "", def)?;
            by_name.insert(name.as_str(), node.clone());
            if scope.is_none_or(|s| s.takes_node(name)) {
                nodes.push((node, name.clone()));
            }
        }
        let subscription: HashMap<&str, &SubscriptionNode> = cfg.subscription_nodes.iter().map(|n| (n.id.as_str(), n)).collect();
        for chain in &cfg.library_chains {
            if scope.is_some_and(|s| !s.takes_node(chain)) {
                continue;
            }
            // Follow the last hop through nested chains to the node traffic leaves from.
            let mut hop = chain.clone();
            let mut exit = None;
            for _ in 0..16 {
                if let Some(n) = subscription.get(hop.as_str()) {
                    exit = Some((*n).clone());
                    break;
                }
                if let Some(n) = by_name.get(hop.as_str()) {
                    exit = Some(n.clone());
                    break;
                }
                match cfg.groups.iter().find(|g| g.name == hop && g.kind == GroupKind::Relay).and_then(|g| g.options.last()) {
                    Some(last) => hop = last.clone(),
                    None => break,
                }
            }
            // Filters and regions read the exit's own name and server; the option is the chain.
            if let Some(mut exit) = exit {
                exit.id = chain.clone();
                nodes.push((exit, chain.clone()));
            }
        }
        let missing = scope
            .map_or(0, |s| s.nodes.iter().filter(|key| !nodes.iter().any(|(n, option)| option == *key || node_identity(n).eq_ignore_ascii_case(key))).count());
        if missing > 0 {
            warn!("{missing} node(s) in [Node Scope] are no longer available");
        }
        Ok(AllNodes { nodes, missing })
    }
}

/// A template names every region it knows; a profile shows only the regions its
/// nodes are in. A template group that drew no node and that no rule uses is left
/// out, and so is every mention of it, until nothing changes.
fn prune_empty_template_groups(cfg: &mut Config) {
    let prefixes: Vec<String> = cfg.providers.iter().filter(|p| p.template).map(|p| group_reference(&p.name, "")).collect();
    if prefixes.is_empty() {
        return;
    }
    let regions: HashSet<String> = cfg.groups.iter().filter(|g| g.node_region.is_some()).map(|g| g.name.clone()).collect();
    let picks_regions: HashSet<String> = cfg
        .groups
        .iter()
        .filter(|g| g.node_region.is_none() && prefixes.iter().any(|p| g.name.starts_with(p.as_str())) && g.options.iter().any(|o| regions.contains(o)))
        .map(|g| g.name.clone())
        .collect();
    loop {
        let used: HashSet<&str> = cfg.rules.iter().map(|r| r.policy.as_str()).collect();
        let empty: HashSet<String> = cfg
            .groups
            .iter()
            .filter(|g| prefixes.iter().any(|p| g.name.starts_with(p.as_str())) && g.options == ["REJECT"] && !used.contains(g.name.as_str()))
            .map(|g| g.name.clone())
            .collect();
        if empty.is_empty() {
            break;
        }
        info!("template groups without nodes left out: {}", empty.len());
        cfg.groups.retain(|g| !empty.contains(&g.name));
        for g in &mut cfg.groups {
            g.options.retain(|o| !empty.contains(o));
            if g.options.is_empty() {
                g.options.push("REJECT".into());
                g.empty = true;
            }
        }
    }
    for g in cfg.groups.iter_mut().filter(|g| picks_regions.contains(&g.name) && !g.options.iter().any(|o| regions.contains(o))) {
        info!("template group {:?}: no region it picks from has nodes; only {:?} remain", g.name, g.options);
        g.note = Some("regions-unavailable");
    }
}

/// The subscriptions a managed source's `proxy-providers` were imported as. A template's
/// providers are the profile's own node subscriptions, under their names.
fn source_groups_context(cfg: &Config, provider: &crate::config::SubscriptionDef, yaml: Option<&serde_norway::Value>) -> GroupSources {
    if provider.template {
        // A template's "all providers" is every node in the profile's scope.
        return GroupSources { inline: None, providers: vec![(ALL_NODES.to_string(), ALL_NODES.to_string())] };
    }
    let providers = yaml
        .map(|yaml| crate::profile_import::provider_subscriptions(yaml, &provider.path, &provider.name, &mut Vec::new(), &mut Vec::new()))
        .unwrap_or_default()
        .into_iter()
        .filter(|p| cfg.providers.iter().any(|known| known.name == p.name))
        .map(|p| (p.clash, p.name))
        .collect();
    GroupSources { inline: Some(provider.name.clone()), providers }
}

fn source_yaml(text: &str) -> Option<serde_norway::Value> {
    crate::yaml_nodes::looks_like(text).then(|| crate::yaml_nodes::load(text).ok()).flatten()
}

/// A subscription's policy groups, loaded on every update. Groups that cannot be
/// converted are skipped with a warning so an upstream change never stops a reload.
fn import_source_groups(cfg: &mut Config, provider: &crate::config::SubscriptionDef, text: &str) -> Result<()> {
    let sources = source_groups_context(cfg, provider, source_yaml(text).as_ref());
    let (groups, issues) = parse_group_defs_report(&provider.name, text, &sources)?;
    if !issues.is_empty() {
        warn!("subscription {:?}: {} group item(s) not converted", provider.name, issues.len());
    }
    import_group_defs(cfg, &provider.name, groups)
}

/// A subscription's rules, converted like a profile import and pointed at the
/// groups and nodes loaded from it. Unconvertible rules are skipped with a warning.
fn source_rules(cfg: &Config, provider: &crate::config::SubscriptionDef, text: &str) -> Vec<(String, crate::rule::Rule)> {
    let yaml = source_yaml(text);
    let resolve = |name: &str| {
        let group = group_reference(&provider.name, name);
        if cfg.groups.iter().any(|g| g.name == group) {
            return Some(group);
        }
        cfg.subscription_nodes.iter().any(|n| n.source == provider.name && n.name == name).then(|| node_reference(&provider.name, name))
    };
    let mut issues = Vec::new();
    let lines = crate::profile_import::convert_rules_with_ids(text, yaml.as_ref(), &provider.path, &resolve, &mut issues).unwrap_or_else(|e| {
        warn!("subscription {:?}: rules not loaded: {e:#}", provider.name);
        Vec::new()
    });
    let rules: Vec<_> = lines
        .iter()
        .filter_map(|(id, line)| {
            crate::rule::Rule::parse(line).map_err(|e| warn!("subscription {:?}: rule skipped: {e:#}", provider.name)).ok().map(|rule| (id.clone(), rule))
        })
        .collect();
    if !issues.is_empty() {
        warn!("subscription {:?}: {} rule(s) not converted", provider.name, issues.len());
    }
    info!("subscription {:?}: {} rule(s) loaded", provider.name, rules.len());
    rules
}

/// Nodes whose settings cannot be used (a malformed UUID or key, ...) are left out with
/// a warning, so one broken entry does not stop the whole profile from loading.
fn usable_nodes(source: &str, nodes: Vec<(String, ProxyDef)>, skipped: &mut Vec<SkippedNode>) -> Vec<(String, ProxyDef)> {
    nodes
        .into_iter()
        .filter(|(name, def)| match crate::router::build_outbound(name, def) {
            Ok(_) => true,
            Err(e) => {
                warn!("subscription {source:?}: node {name:?} skipped: {e:#}");
                skipped.push(SkippedNode::from_error(name.clone(), &e));
                false
            }
        })
        .collect()
}

/// Which server a node is apart from its name, as the app records confirmed exits:
/// the same `kind|host|port` as `Router::node_identity`.
pub fn node_identity(node: &SubscriptionNode) -> String {
    format!("{}|{}|{}", node.kind.to_ascii_lowercase(), node.server.to_ascii_lowercase(), node.port)
}

/// Clash `exclude-type` names against the native protocol keyword of a node.
fn node_is_type(node: &SubscriptionNode, kind: &str) -> bool {
    // mihomo names its adapters Shadowsocks, ShadowsocksR, Socks5, Http, ...
    let native = node.kind.to_ascii_lowercase();
    native == kind
        || matches!(
            (kind, native.as_str()),
            ("shadowsocks", "ss")
                | ("shadowsocksr", "ssr")
                | ("socks5" | "socks", "socks5" | "socks5-tls")
                | ("http", "https" | "http2")
                | ("hy2", "hysteria2")
                | ("trusttunnel", "trust-tunnel")
        )
}

fn subscription_failure(name: &str, error: &str) -> String {
    crate::diag::redact(&format!("subscription {name:?}: download failed: {error}"))
}

fn expansion_summary(group: &str, count: usize, source: &str, note: &str) -> String {
    crate::diag::redact(&format!("group {group}: {count} nodes from {source}{note}"))
}

pub(crate) fn summarize(entries: &[SkippedNode]) -> String {
    let ignored = entries.iter().filter(|n| n.kept).count();
    let skipped: Vec<&SkippedNode> = entries.iter().filter(|n| !n.kept).collect();
    if skipped.is_empty() {
        return if ignored == 0 { String::new() } else { format!(" ({ignored} options ignored)") };
    }
    let mut reasons: Vec<(&String, usize)> = Vec::new();
    for r in skipped.iter().map(|n| &n.reason) {
        match reasons.iter_mut().find(|(s, _)| *s == r) {
            Some((_, n)) => *n += 1,
            None => reasons.push((r, 1)),
        }
    }
    let parts: Vec<String> = reasons.iter().map(|(r, n)| format!("{n}× {r}")).collect();
    let ignored = if ignored == 0 { String::new() } else { format!("; {ignored} options ignored") };
    format!(" ({} skipped: {}{ignored})", skipped.len(), parts.join("; "))
}

/// A smart profile keeps a local `默认出口` for its FINAL until the template has loaded once;
/// once the template's own FINAL has taken over, that local group would sit beside the
/// template's group of the same name, and the policy page would list two "默认出口". It is
/// dropped when nothing else names it (no rule, group, guard or DNS rule: its name appears in
/// the profile text only on its own line and the FINAL line) and the source has a group of that name.
fn drop_shadowed_fallback(cfg: &mut Config, source: &str, local: &str) {
    if local.starts_with('@') || !cfg.groups.iter().any(|g| g.name == group_reference(source, local)) {
        return;
    }
    if cfg.rules.iter().any(|r| r.policy == local) {
        return;
    }
    if cfg.groups.iter().any(|g| g.options.iter().any(|o| o == local)) {
        return;
    }
    let mentions = cfg
        .source
        .lines()
        .filter(|line| !line.trim_start().starts_with('#') && !line.trim_start().starts_with(';'))
        .filter(|line| line.contains(local))
        .count();
    if mentions > 2 {
        return;
    }
    cfg.groups.retain(|g| g.name != local);
}

#[cfg(test)]
mod tests;
