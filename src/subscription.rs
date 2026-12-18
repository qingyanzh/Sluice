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
        if has(old) || !has(new) || !local.contains(&from) || local.contains(&to) || out.iter().any(|o| o.to == to) { continue; }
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

    pub fn contains(&self, text: &str) -> bool { self.reason.contains(text) }
}

/// Tests compare skipped entries by the parser's message.
#[cfg(test)]
impl PartialEq<&str> for SkippedNode {
    fn eq(&self, other: &&str) -> bool { self.reason == *other }
}

impl std::fmt::Display for SkippedNode {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { f.write_str(&self.reason) }
}

/// The report key for a parser message: an unknown protocol, the first unsupported
/// option, or `node:invalid` for anything else (a bad key, a missing field, ...).
pub(crate) fn key_from_error(message: &str) -> String {
    let first_word = |rest: &str| rest.trim_start_matches([' ', ':', '"']).split([',', ' ', '"', ')', ';', '=']).next().unwrap_or_default().to_ascii_lowercase();
    if let Some(rest) = message.strip_prefix("unsupported proxy type") { return issue_key("node-type", &first_word(rest)); }
    if let Some(rest) = message.strip_prefix("unsupported sing-box type") { return issue_key("node-type", &first_word(rest)); }
    if let Some(rest) = message.strip_prefix("sing-box outbound type") { return issue_key("node-type", &first_word(rest)); }
    if let Some((scheme, _)) = message.split_once(":// not supported") { return issue_key("node-type", &scheme.to_ascii_lowercase()); }
    for marker in ["parameter(s)", "option(s)", "URL option"] {
        if let Some((_, rest)) = message.split_once(marker) {
            if message.starts_with("unsupported") { return issue_key("node-option", &first_word(rest)); }
        }
    }
    // A transport the node cannot use, as YAML reports it (`network: h2`).
    if message.starts_with("transport \"") { return issue_key("node-option", "network"); }
    "node:invalid".into()
}

/// The name a link carries: the `#fragment`, or a VMess link's `ps`.
fn link_name(line: &str) -> Option<String> {
    if let Some((_, fragment)) = line.rsplit_once('#') {
        let name = percent_decode(fragment);
        if !name.trim().is_empty() { return Some(name.trim().to_string()); }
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
        if info.nodes.is_empty() && info.last_error.is_some() { continue; }
        let before: HashSet<&String> = old.nodes.iter().collect();
        let after: HashSet<&String> = info.nodes.iter().collect();
        let added: Vec<String> = info.nodes.iter().filter(|n| !before.contains(n)).cloned().collect();
        let removed: Vec<String> = old.nodes.iter().filter(|n| !after.contains(n)).cloned().collect();
        let groups_added: Vec<String> = info.groups.iter().filter(|g| !old.groups.contains(g)).cloned().collect();
        let groups_removed: Vec<String> = old.groups.iter().filter(|g| !info.groups.contains(g)).cloned().collect();
        let rules = match (old.rules, info.rules) { (Some(a), Some(b)) if a != b => Some((a, b)), _ => None };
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
                for b in c.encode_utf8(&mut bytes).as_bytes() { out.push_str(&format!("%{b:02X}")); }
            } else { out.push(c); }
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

/// Where a Clash group's `use:` and `include-all*` take their nodes from: the
/// source's own `proxies:` and the subscriptions made from its `proxy-providers`.
#[derive(Debug, Default, Clone)]
pub(crate) struct GroupSources {
    pub inline: Option<String>,
    /// Clash provider name → subscription name.
    pub providers: Vec<(String, String)>,
}

/// Whether `text` names `word` on its own (`up` is not named by `unsupported`).
pub(crate) fn names_word(text: &str, word: &str) -> bool {
    !word.is_empty() && text.split(|c: char| !(c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))).any(|w| w.eq_ignore_ascii_case(word))
}

/// A report key holding only a fixed family and an option, type or member name.
/// Anything else from the source is reduced to `other`, so values never leave the device.
pub(crate) fn issue_key(family: &str, key: &str) -> String {
    // `.` joins an option map and its key (`ws-opts.path`); option names never hold values.
    let key = if !key.is_empty() && key.len() <= 48 && key.bytes().all(|byte|
        byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.')) { key } else { "other" };
    format!("{family}:{key}")
}

/// Shown only by clients; no effect on which node carries traffic.
const GROUP_COSMETIC: &[&str] = &["icon", "hidden"];
/// Health-check tuning; Sluice keeps its own probe timing.
const GROUP_DEGRADABLE: &[&str] = &["lazy", "timeout", "max-failed-times", "expected-status"];
const GROUP_TYPES: &[&str] = &["select", "url-test", "fallback", "load-balance", "relay", "smart", "subnet", "ssid"];

/// Clash `filter`/`exclude-filter`: one or more regexes separated by backticks.
pub(crate) fn clash_patterns(value: &serde_norway::Value) -> std::result::Result<Option<String>, String> {
    let text = value.as_str().ok_or("group-filter:invalid")?;
    let parts: Vec<_> = text.split('`').filter(|p| !p.is_empty()).collect();
    let joined = match parts.as_slice() {
        [] => return Ok(None),
        [one] => one.to_string(),
        many => many.iter().map(|p| format!("(?:{p})")).collect::<Vec<_>>().join("|"),
    };
    if joined.contains('"') || crate::util::NameFilter::new(&joined).is_err() { return Err("group-filter:unsupported-regex".into()); }
    Ok(Some(joined))
}

/// One Clash group, or the report key explaining why it cannot be converted
/// without changing which nodes it may use. The list holds degraded options.
fn parse_yaml_group(item: &serde_norway::Value, sources: &GroupSources) -> std::result::Result<(GroupDef, Vec<String>), String> {
    let invalid = || "group:invalid".to_string();
    let value = |key| item.get(key).and_then(serde_norway::Value::as_str);
    let name = value("name").ok_or_else(invalid)?;
    let kind = value("type").ok_or_else(invalid)?;
    if !GROUP_TYPES.contains(&kind) { return Err(issue_key("group-type", kind)); }
    let mut degraded = Vec::new();
    for (key, option) in item.as_mapping().ok_or_else(invalid)? {
        let key = key.as_str().ok_or_else(invalid)?;
        let inactive = matches!(option, serde_norway::Value::Bool(false) | serde_norway::Value::Null)
            || option.as_str() == Some("") || option.as_i64() == Some(0);
        match key {
            "name" | "type" | "proxies" | "url" | "interval" | "tolerance" | "latency-metric" | "policy-priority" | "strategy" |
            "default-selected" | "use" | "filter" | "exclude-filter" | "exclude-type" | "sluice-region" | "sluice-exclude-regions" | "sluice-exclude-region-filter" |
            "include-all" | "include-all-proxies" | "include-all-providers" => {}
            key if GROUP_COSMETIC.contains(&key) => {}
            key if GROUP_DEGRADABLE.contains(&key) => degraded.push(issue_key("group-degraded", key)),
            // An empty group already rejects; another fallback is approximated the same way.
            "empty-fallback" => if option.as_str() != Some("REJECT") { degraded.push("group-degraded:empty-fallback".into()) },
            "disable-udp" | "interface-name" | "routing-mark" if inactive => {}
            key => return Err(issue_key("group-option", key)),
        }
    }
    let priority = value("policy-priority").map(|value| format!(", policy-priority=\"{value}\"")).unwrap_or_default();
    let mut group = crate::config::parse_group(&format!("Temporary = {kind}, REJECT{priority}")).map_err(|_| invalid())?;
    group.name = name.into();
    group.options.clear();
    for member in item.get("proxies").and_then(serde_norway::Value::as_sequence).map(Vec::as_slice).unwrap_or_default() {
        match member.as_str().ok_or_else(invalid)? {
            // A rule-level skip; as a member it only offers "try the next rule".
            "PASS" => degraded.push("group-degraded:PASS".into()),
            "REJECT-DROP" => group.options.push("REJECT".into()),
            "COMPATIBLE" => group.options.push("DIRECT".into()),
            member => group.options.push(member.into()),
        }
    }
    // As mihomo orders them: the explicit `proxies:`, then the config's own proxies sorted by
    // name (`include-all-proxies`), then the providers — all of them sorted by provider name in
    // place of `use:` (`include-all-providers`), or `use:` as written.
    let enabled = |key: &str| item.get(key).and_then(serde_norway::Value::as_bool) == Some(true);
    let mut wanted = Vec::new();
    if enabled("include-all") || enabled("include-all-proxies") {
        if let Some(inline) = &sources.inline { wanted.push(inline.clone()); group.sources_by_name.push(inline.clone()); }
    }
    if enabled("include-all") || enabled("include-all-providers") {
        let mut all: Vec<_> = sources.providers.iter().collect();
        all.sort_by(|a, b| a.0.cmp(&b.0));
        wanted.extend(all.into_iter().map(|(_, sub)| sub.clone()));
    } else {
        for provider in item.get("use").and_then(serde_norway::Value::as_sequence).map(Vec::as_slice).unwrap_or_default() {
            let provider = provider.as_str().ok_or_else(invalid)?;
            let (_, sub) = sources.providers.iter().find(|(clash, _)| clash == provider).ok_or("group-option:use")?;
            wanted.push(sub.clone());
        }
    }
    for source in wanted { if !group.sources.contains(&source) { group.sources.push(source); } }
    if group.options.is_empty() && group.sources.is_empty() { return Err("group:empty".into()); }
    if let Some(filter) = item.get("filter") { group.node_filter = clash_patterns(filter)?; }
    if let Some(filter) = item.get("exclude-filter") { group.node_exclude_filter = clash_patterns(filter)?; }
    // Sluice templates mark region groups, so a node's confirmed exit decides its region.
    if let Some(region) = item.get("sluice-region") {
        let region = region.as_str().map(str::to_ascii_uppercase).filter(|r| r == "OTHER" || (r.len() == 2 && r.bytes().all(|b| b.is_ascii_alphabetic())))
            .ok_or("group-option:sluice-region")?;
        group.node_region = Some(region);
    }
    if let Some(regions) = item.get("sluice-exclude-regions") {
        group.node_exclude_regions = regions.as_sequence().ok_or("group-option:sluice-exclude-regions")?.iter()
            .map(|r| r.as_str().map(str::to_ascii_uppercase)
                .filter(|r| r.len() == 2 && r.bytes().all(|b| b.is_ascii_alphabetic()))
                .ok_or("group-option:sluice-exclude-regions"))
            .collect::<std::result::Result<_, _>>()?;
    }
    if let Some(filter) = item.get("sluice-exclude-region-filter") {
        group.node_exclude_region_filter = clash_patterns(filter)?;
    }
    if group.node_exclude_regions.is_empty() != group.node_exclude_region_filter.is_none() {
        return Err("group-option:sluice-exclude-regions".into());
    }
    if let Some(types) = item.get("exclude-type") {
        let types: Vec<_> = types.as_str().ok_or("group-option:exclude-type")?.split('|').map(str::trim).filter(|t| !t.is_empty()).map(str::to_ascii_lowercase).collect();
        if types.iter().any(|t| !t.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')) { return Err("group-option:exclude-type".into()); }
        group.node_exclude_type = types;
    }
    if let Some(strategy) = item.get("strategy") {
        match strategy.as_str().map(crate::config::BalanceStrategy::parse) {
            Some(Ok(strategy)) if group.kind == GroupKind::LoadBalance => group.strategy = Some(strategy),
            _ => return Err("group-option:strategy".into()),
        }
    } else if group.kind == GroupKind::LoadBalance {
        group.strategy = Some(crate::config::BalanceStrategy::ConsistentHashing);
    }
    if let Some(default) = item.get("default-selected") {
        let index = default.as_str().and_then(|name| group.options.iter().position(|option| option == name));
        match (group.kind == GroupKind::Select, index) {
            // Sluice initially selects the first option and restores any saved choice on reload.
            (true, Some(index)) => group.options[..=index].rotate_right(1),
            _ => degraded.push("group-degraded:default-selected".into()),
        }
    }
    if let Some(url) = value("url") { group.url = url.into(); }
    if let Some(interval) = item.get("interval").and_then(serde_norway::Value::as_u64) { group.interval_secs = interval.max(10); }
    if let GroupKind::UrlTest { ref mut tolerance_ms, ref mut metric } = group.kind {
        // mihomo's delay is the whole first request, so its tolerance is in first responses,
        // unless the source names its reading (Sluice's own templates do).
        if let Some(tolerance) = item.get("tolerance").and_then(serde_norway::Value::as_u64) {
            *tolerance_ms = tolerance;
            *metric = crate::config::LEGACY_TOLERANCE_METRIC;
        }
        if let Some(named) = item.get("latency-metric").and_then(serde_norway::Value::as_str) {
            *metric = crate::config::LatencyMetric::parse(named).map_err(|_| "group-option:latency-metric".to_string())?;
        }
    }
    Ok((group, degraded))
}

/// Groups of a YAML or INI source. Groups that cannot be converted are left out;
/// the keys say why, along with options that were left out of converted groups.
pub(crate) fn parse_group_defs_report(source: &str, text: &str, sources: &GroupSources) -> Result<(Vec<GroupDef>, Vec<String>)> {
    let decoded = b64_str(text);
    let text = if text.contains("proxy-groups:") || text.contains("[Proxy Group]") { text }
        else { decoded.as_deref().unwrap_or(text) };
    let mut groups = Vec::new();
    let mut issues = Vec::new();
    if text.lines().any(|l| l.starts_with("proxy-groups:")) {
        let document = crate::yaml_nodes::load(text)?;
        let items = document.get("proxy-groups").and_then(serde_norway::Value::as_sequence)
            .ok_or_else(|| anyhow!("subscription {source:?}: proxy-groups must be a list"))?;
        // A node with `dialer-proxy` is used through a relay of the same name.
        let declared: HashSet<&str> = items.iter().filter_map(|i| i.get("name").and_then(serde_norway::Value::as_str)).collect();
        for (node, dialer) in crate::yaml_nodes::dialer_chains(&document) {
            if declared.contains(node.as_str()) { issues.push("node:dialer-name-taken".into()); continue; }
            let mut relay = crate::config::parse_group("Chain = relay, REJECT").expect("relay group");
            relay.name = node.clone();
            relay.options = vec![dialer, node_reference(source, &node)];
            groups.push(relay);
        }
        for item in items {
            match parse_yaml_group(item, sources) {
                Ok((group, degraded)) => { groups.push(group); issues.extend(degraded); }
                Err(key) => {
                    warn!("subscription {source:?}: group {:?} skipped ({key})", item.get("name").and_then(serde_norway::Value::as_str).unwrap_or_default());
                    issues.push(key);
                }
            }
        }
    } else {
        let mut section = "";
        for line in text.lines().map(str::trim) {
            if line.starts_with('[') && line.ends_with(']') { section = line; continue; }
            if section == "[Proxy Group]" && !line.is_empty() && !line.starts_with(['#', ';']) && !line.starts_with("//") {
                match crate::config::parse_group(line) {
                    Ok(group) => groups.push(group),
                    Err(error) => {
                        warn!("subscription {source:?}: group skipped: {error:#}");
                        let kind = line.split_once('=').and_then(|(_, v)| v.split(',').next()).map(str::trim).unwrap_or_default();
                        issues.push(if GROUP_TYPES.contains(&kind) { "group:invalid".into() } else { issue_key("group-type", kind) });
                    }
                }
            }
        }
    }
    // Later duplicates and groups with their own subscription cannot be referenced unambiguously.
    let mut names = HashSet::new();
    groups.retain(|group| {
        let keep = if !names.insert(group.name.clone()) { issues.push("group:duplicate-name".into()); false }
            else if group.policy_path.is_some() { issues.push("group:nested-source".into()); false } else { true };
        if !keep { warn!("subscription {source:?}: group {:?} skipped", group.name); }
        keep
    });
    Ok((groups, issues))
}

pub(crate) fn import_group_defs(cfg: &mut Config, source: &str, groups: Vec<GroupDef>) -> Result<()> {
    let mut names = HashSet::new();
    for group in &groups {
        if !names.insert(group.name.clone()) { bail!("subscription {source:?}: duplicate group {:?}", group.name); }
    }
    let nodes: HashSet<_> = cfg.subscription_nodes.iter().filter(|n| n.source == source).map(|n| n.name.clone()).collect();
    let node_ids: HashSet<_> = nodes.iter().map(|n| node_reference(source, n)).collect();
    // A relay needs two hops that exist; one that lost members is left out, and so
    // are relays that relied on it, until nothing changes.
    let mut groups = groups;
    loop {
        let before = groups.len();
        let available: HashSet<String> = groups.iter().map(|g| g.name.clone()).collect();
        let mut unusable = Vec::new();
        groups.retain(|g| {
            let hops = g.options.iter().filter(|o| available.contains(*o) || nodes.contains(*o) || node_ids.contains(*o)).count();
            let keep = g.kind != GroupKind::Relay || hops >= 2;
            if !keep {
                warn!("subscription {source:?}: relay {:?} has fewer than two available hops; skipped", g.name);
                unusable.extend(g.options.iter().filter(|o| node_ids.contains(*o)).cloned());
            }
            keep
        });
        // A node meant to be reached only through its dialer is not offered without it.
        cfg.subscription_nodes.retain(|n| !unusable.contains(&n.id));
        cfg.proxies.retain(|(name, _)| !unusable.contains(name));
        if groups.len() == before { break; }
    }
    let nodes: HashSet<_> = cfg.subscription_nodes.iter().filter(|n| n.source == source).map(|n| n.name.clone()).collect();
    let node_ids: HashSet<_> = nodes.iter().map(|n| node_reference(source, n)).collect();
    let names: HashSet<String> = groups.iter().map(|g| g.name.clone()).collect();
    for mut group in groups {
        if group.policy_path.is_some() {
            bail!("subscription group {:?}: nested subscription sources are not supported", group.name);
        }
        group.name = group_reference(source, &group.name);
        // A local group under the upstream group's reference overrides it: references
        // to the upstream group keep working and use the local definition.
        if cfg.groups.iter().any(|g| g.name == group.name) {
            info!("subscription {source:?}: group {:?} is overridden locally", group.name);
            continue;
        }
        if cfg.proxies.iter().any(|(n, _)| n == &group.name) {
            bail!("imported subscription group {:?} is already used", group.name);
        }
        group.options = group.options.iter().filter_map(|name| {
            if matches!(name.as_str(), "DIRECT" | "REJECT") { Some(name.clone()) }
            else if names.contains(name) { Some(group_reference(source, name)) }
            else if nodes.contains(name) { Some(node_reference(source, name)) }
            // The node inside its own dialer relay is named exactly.
            else if node_ids.contains(name) { Some(name.clone()) }
            else { warn!("subscription {source:?}: unavailable member {name:?} skipped"); None }
        }).collect();
        if let crate::config::GroupKind::Subnet { default, entries } = &mut group.kind {
            let remap = |name: &str| -> Result<String> {
                if matches!(name, "DIRECT" | "REJECT") { Ok(name.to_string()) }
                else if names.contains(name) { Ok(group_reference(source, name)) }
                else if nodes.contains(name) { Ok(node_reference(source, name)) }
                else { bail!("subscription subnet group has unavailable policy {name:?}"); }
            };
            *default = remap(default)?;
            for (_, policy) in entries { *policy = remap(policy)?; }
        }
        if group.options.is_empty() && group.sources.is_empty() { group.options.push("REJECT".into()); }
        cfg.groups.push(group);
    }
    Ok(())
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

fn b64(s: &str) -> Option<Vec<u8>> {
    use base64::engine::general_purpose::{STANDARD_NO_PAD, URL_SAFE_NO_PAD};
    let s: String = s.chars().filter(|c| !c.is_whitespace()).collect();
    let s = s.trim_end_matches('=');
    STANDARD_NO_PAD.decode(s).or_else(|_| URL_SAFE_NO_PAD.decode(s)).ok()
}

fn b64_str(s: &str) -> Option<String> {
    String::from_utf8(b64(s)?).ok()
}

/// Pieces of `scheme://userinfo@host:port?query#name`.
struct Link {
    user: Option<String>,
    host: String,
    port: u16,
    query: Query,
    name: Option<String>,
}

/// A link's query parameters, keys lowercased. Every key a parser looks at counts as
/// recognized; the rest are reported as left out of the node.
#[derive(Default)]
struct Query {
    map: HashMap<String, String>,
    read: std::cell::RefCell<HashSet<String>>,
}

impl Query {
    fn parse(query: &str) -> Self {
        let map = query.split('&').filter_map(|kv| kv.split_once('='))
            .map(|(k, v)| (k.to_ascii_lowercase(), percent_decode(v))).collect();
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
        let mut keys: Vec<String> = self.map.iter()
            .filter(|(key, value)| !read.contains(key.as_str()) && !value.is_empty() && !value.eq_ignore_ascii_case("none"))
            .map(|(key, _)| key.clone()).collect();
        keys.sort();
        keys
    }
}

/// A node from a link: its name, the node, and the options it is used without.
type LinkNode = (Option<String>, ProxyDef, Vec<String>);

fn split_link(body: &str) -> Result<Link> {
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
    if hosts.iter().any(|h| h.contains(['|', '"'])) { bail!("h2 host contains | or \""); }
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
            if q.map.get("mode").is_some_and(|m| m.eq_ignore_ascii_case("gun")) { q.get("mode"); }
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
                    let get = |k: &str| o.get(k).and_then(|v| v.as_u64())
                        .ok_or_else(|| anyhow!("xhttp padding {k} must be an unsigned integer"));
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
    let expanded = if sip002 { main.trim_end_matches('/').to_string() }
        else { b64_str(main).or_else(|| main.strip_suffix('/').and_then(b64_str)).ok_or_else(|| anyhow!("bad ss link"))? };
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
    }};
    let layer = match field("net").as_deref() {
        // v2rayN writes TCP with HTTP camouflage as `net: tcp, type: http`.
        None | Some("tcp") if field("type").as_deref() == Some("http") => Some(Layer::HttpHeader(WsOpts {
            path: field("path").and_then(|p| p.split(',').next().map(str::to_string)).filter(|p| !p.is_empty()).unwrap_or_else(|| "/".into()),
            host: field("host").and_then(|h| h.split(',').next().map(str::to_string)).filter(|h| !h.is_empty()),
            headers: Vec::new(),
        })),
        None | Some("tcp") => None,
        Some("ws") => Some(Layer::Ws(WsOpts { path: field("path").unwrap_or_else(|| "/".into()), host: field("host"), headers: Vec::new() })),
        Some("httpupgrade") => {
            Some(Layer::HttpUpgrade(WsOpts { path: field("path").unwrap_or_else(|| "/".into()), host: field("host"), headers: Vec::new() }))
        }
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
        skip_cert_verify: field("allowInsecure").is_some_and(|v| v == "1" || v == "true")
            || field("verify_cert").is_some_and(|v| v == "false"),
        layer,
        server,
        alter_id: field("aid").and_then(|a| a.parse().ok()).unwrap_or(0),
    };
    let name = field("ps");
    // An alterId that is not a number is left at 0.
    let bad_aid = field("aid").is_some_and(|a| a.parse::<u16>().is_err());
    let read = read.borrow().clone();
    let mut unread: Vec<String> = json.as_object().into_iter().flatten()
        .filter(|(key, value)| !read.contains(key.as_str()) && !matches!(value, serde_json::Value::Null)
            && value.as_str().is_none_or(|v| !v.is_empty() && !v.eq_ignore_ascii_case("none")))
        .map(|(key, _)| key.clone()).collect();
    if bad_aid { unread.push("aid".into()); }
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
    Ok((l.name, def, l.query.unread()))
}

fn parse_anytls(body: &str) -> Result<LinkNode> {
    // `split_link` decodes userinfo as a URI component: a literal '+' stays a password byte.
    let l = split_link(body)?;
    if l.host.is_empty() { bail!("anytls link without host"); }
    let q = &l.query;
    let def = ProxyDef::AnyTls {
        server: l.host, port: l.port,
        client_fingerprint: None,
        padding_scheme: None,
        password: l.user.ok_or_else(|| anyhow!("anytls link without password"))?,
        sni: q.get("sni").cloned().filter(|s| !s.is_empty()),
        skip_cert_verify: truthy(q.get("insecure")) || truthy(q.get("allowinsecure")),
        tfo: truthy(q.get("tfo")),
        alpn: q.get("alpn").map_or_else(Vec::new, |s| s.split([',', '|']).filter(|s| !s.is_empty()).map(str::to_string).collect()),
        udp: !matches!(q.get("udp").map(String::as_str), Some("false" | "0")),
    };
    Ok((l.name, def, l.query.unread()))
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
    Ok((l.name, def, l.query.unread()))
}

fn parse_standard_proxy(scheme: &str, body: &str) -> Result<LinkNode> {
    let (body, name) = body.split_once('#').map_or((body, None), |(b, n)| (b, Some(percent_decode(n))));
    let (authority, query) = body.split_once('?').unwrap_or((body, ""));
    let authority = authority.trim_end_matches('/');
    let (user, address) = authority.rsplit_once('@').map_or((None, authority), |(u, a)| (Some(u), a));
    if address.contains('/') { bail!("proxy links cannot contain a URL path"); }
    let port = if scheme == "https" { 443 } else if scheme.starts_with("socks") { 1080 } else { 80 };
    let target = crate::util::Target::parse_authority(address, port)?;
    let (username, password) = match user {
        Some(value) => {
            let (user, password) = if let Some((user, password)) = value.split_once(':') {
                (crate::api::uri_decode(user), crate::api::uri_decode(password))
            } else if scheme.starts_with("socks") {
                let decoded = b64_str(value).ok_or_else(|| anyhow!("SOCKS5 credentials need username:password"))?;
                let (user, password) = decoded.split_once(':').ok_or_else(|| anyhow!("SOCKS5 credentials need username:password"))?;
                (user.to_string(), password.to_string())
            } else { (crate::api::uri_decode(value), String::new()) };
            (Some(user), Some(password))
        }
        None => (None, None),
    };
    let query = Query::parse(query);
    let tls = scheme == "https" || scheme == "socks5-tls" || truthy(query.get("tls"));
    let sni = query.get("sni").or_else(|| query.get("peer")).cloned();
    let skip_cert_verify = truthy(query.get("insecure")) || truthy(query.get("allowinsecure"));
    let server = target.host_str(); let port = target.port;
    let proxy = if scheme.starts_with("socks") { ProxyDef::Socks5 { server, port, username, password, tls, sni, skip_cert_verify } }
        else { ProxyDef::HttpConnect { server, port, username, password, tls, sni, skip_cert_verify } };
    Ok((name, proxy, query.unread()))
}

pub fn parse_link(line: &str) -> Result<(Option<String>, ProxyDef)> {
    parse_link_reporting(line).map(|(name, def, _)| (name, def))
}

/// A link as a node, and the query options it is used without: those its parser did not
/// read. A value Sluice cannot honour leaves the node out.
pub(crate) fn parse_link_reporting(line: &str) -> Result<LinkNode> {
    parse_link_exact(line)
}

fn parse_link_exact(line: &str) -> Result<LinkNode> {
    let (scheme, body) = line.split_once("://").ok_or_else(|| anyhow!("not a link"))?;
    match scheme.to_ascii_lowercase().as_str() {
        kind @ ("socks" | "socks5" | "socks5-tls" | "http" | "https") => parse_standard_proxy(kind, body),
        "tuic" => {
            let link = split_link(body)?;
            let mut params = std::collections::HashMap::new();
            let (uuid, password) = link.user.as_deref().ok_or_else(|| anyhow!("TUIC link requires userinfo"))?
                .split_once(':').ok_or_else(|| anyhow!("TUIC v5 link requires uuid:password"))?;
            params.insert("uuid".into(), uuid.into());
            params.insert("password".into(), password.into());
            for (key, value) in link.query.pairs() {
                // Panels and mihomo write these with `_` (`udp_relay_mode`) as often as with `-`.
                let target = match key.replace('_', "-").as_str() {
                    name @ ("sni" | "udp-relay-mode" | "disable-sni" | "heartbeat-interval" | "request-timeout") => name.to_string(),
                    "congestion-control" | "congestion-controller" => "congestion-controller".into(),
                    "allow-insecure" | "insecure" => "skip-cert-verify".into(),
                    "alpn" => { link.query.get(&key); params.insert("alpn".into(), value.split(',').collect::<Vec<_>>().join("|")); continue; }
                    _ => continue,
                };
                link.query.get(&key);
                params.insert(target, value);
            }
            let unread = link.query.unread();
            Ok((link.name, ProxyDef::Tuic(crate::proxy::tuic::Tuic::parse(link.host, link.port, &mut params)?), unread))
        },
        "juicity" => {
            let link = split_link(body)?;
            let mut params = std::collections::HashMap::new();
            let (uuid, password) = link.user.as_deref().ok_or_else(|| anyhow!("juicity link requires uuid:password"))?
                .split_once(':').ok_or_else(|| anyhow!("juicity link requires uuid:password"))?;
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
        },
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
    for key in ["flag", "remarks", "udp"] { query.remove(key); }
}

/// `wireguard://<private key>@host:port?publickey=…&address=10.0.0.2/32,fd00::2/128` as written
/// by v2rayN, Hiddify and sing-box share links (also `wg://`).
fn parse_wireguard(body: &str) -> Result<LinkNode> {
    let mut l = split_link(body)?;
    let q = &mut l.query;
    drop_cosmetic(q);
    let mut params = HashMap::new();
    let private = l.user.take().filter(|k| !k.is_empty())
        .or_else(|| take_any(q, &["privatekey", "private_key", "private-key", "secretkey"]))
        .ok_or_else(|| anyhow!("WireGuard link needs the private key"))?;
    params.insert("private-key".into(), private.replace(' ', "+"));
    let public = take_any(q, &["publickey", "public_key", "public-key", "peer_public_key", "peerpublickey", "pubkey"])
        .ok_or_else(|| anyhow!("WireGuard link needs publickey"))?;
    params.insert("public-key".into(), public.replace(' ', "+"));
    if let Some(psk) = take_any(q, &["presharedkey", "preshared_key", "pre_shared_key", "preshared-key", "psk"]) {
        params.insert("preshared-key".into(), psk.replace(' ', "+"));
    }
    let addresses = take_any(q, &["address", "addresses", "ip", "local_address", "local-address"])
        .ok_or_else(|| anyhow!("WireGuard link needs address"))?;
    // A bare address is that one host.
    let addresses: Vec<String> = addresses.split([',', '|']).map(str::trim).filter(|a| !a.is_empty())
        .map(|a| if a.contains('/') { a.to_string() } else if a.contains(':') { format!("{a}/128") } else { format!("{a}/32") })
        .collect();
    params.insert("local-address".into(), addresses.join("|"));
    if let Some(mtu) = take_any(q, &["mtu"]) { params.insert("mtu".into(), mtu); }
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
        if !all { bail!("WireGuard allowedips other than 0.0.0.0/0 and ::/0 are not supported"); }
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
    if username.is_empty() { bail!("SSH link needs user"); }
    let mut params = HashMap::from([("username".to_string(), username)]);
    if let Some(password) = password.or_else(|| take_any(q, &["password", "pass"])) { params.insert("password".into(), password); }
    if take_any(q, &["pk", "privatekey", "private_key", "private-key"]).is_some() {
        bail!("SSH links cannot carry a private key; add it to the profile as private-key=<file>");
    }
    if let Some(key) = take_any(q, &["hk", "hostkey", "host_key", "host-key", "fingerprint"]) {
        let key = key.split(',').next().unwrap_or_default().trim().to_string();
        let pin = if key.starts_with("SHA256:") { key } else {
            russh::keys::ssh_key::PublicKey::from_openssh(&key).map_err(|_| anyhow!("SSH host key must be SHA256:… or an OpenSSH public key"))?
                .fingerprint(russh::keys::ssh_key::HashAlg::Sha256).to_string()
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
    let psk = l.user.take().filter(|p| !p.is_empty()).or_else(|| take_any(q, &["psk"]))
        .ok_or_else(|| anyhow!("Snell link needs psk"))?;
    let mut params = HashMap::from([("psk".to_string(), psk)]);
    for (target, keys) in [("version", &["version", "v"][..]), ("obfs", &["obfs", "obfs-mode"][..]),
                           ("obfs-host", &["obfs-host", "obfshost", "obfs_host", "host"][..]),
                           ("reuse", &["reuse"][..]), ("udp-port", &["udp-port", "udpport", "udp_port"][..])] {
        if let Some(value) = take_any(q, keys) { params.insert(target.into(), value); }
    }
    let unread = l.query.unread();
    Ok((l.name, ProxyDef::Snell(crate::proxy::snell::Config::parse(l.host, l.port, &mut params)?), unread))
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
    if text.contains("://") || text.contains(',') || crate::yaml_nodes::looks_like(text) || crate::singbox_nodes::looks_like(text) || text.trim_start().starts_with("#!MANAGED-CONFIG") || text.lines().any(|l| l.trim().eq_ignore_ascii_case("[Proxy]")) {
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
        return crate::yaml_nodes::parse_with_metadata(text, local_source).unwrap_or_else(|e| (Vec::new(), vec![SkippedNode::new("", "node:invalid".into(), &e)], Vec::new()));
    }
    if crate::singbox_nodes::looks_like(text) {
        return crate::singbox_nodes::parse_with_metadata(text, local_source).unwrap_or_else(|e| (Vec::new(), vec![SkippedNode::new("", "node:invalid".into(), &e)], Vec::new()));
    }
    let profile = text.starts_with("#!MANAGED-CONFIG") || text.lines().any(|l| l.trim().eq_ignore_ascii_case("[Proxy]"));
    let mut in_proxy = !profile;
    let (mut nodes, mut skipped, mut notices) = (Vec::new(), Vec::new(), Vec::new());
    for line in text.lines().map(str::trim) {
        if profile && line.starts_with('[') && line.ends_with(']') {
            in_proxy = line.eq_ignore_ascii_case("[Proxy]");
            continue;
        }
        if !in_proxy || line.is_empty() || line.starts_with(['#', ';']) || line.starts_with("//") { continue; }
        if let Some((_, value)) = line.split_once('=') {
            let kind = value.split(',').next().unwrap_or_default().trim();
            if matches!(kind.to_ascii_lowercase().as_str(), "direct" | "reject" | "reject-tinygif" | "reject-drop") { continue; }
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
    for p in &cfg.providers { profile.insert(p.name.clone(), "订阅"); }
    for (name, _) in &cfg.proxies { profile.insert(name.clone(), "节点"); }
    for g in &cfg.groups { profile.insert(g.name.clone(), "策略组"); }
    let names = library.providers.iter().map(|p| (p.name.as_str(), "订阅"))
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
        if g.kind != GroupKind::Relay { bail!("{:?} in the node library is not a chain; policy groups belong in a profile", g.name); }
        if let Some(bad) = g.options.iter().find(|o| !o.starts_with('@') && !nodes.contains(o.as_str())) {
            bail!("chain {:?} goes through {bad:?}, which is not a node; a chain that starts from a policy group belongs in a profile", g.name);
        }
    }
    if !library.rules.is_empty() { bail!("the node library cannot hold rules"); }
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
enum Refresh { All, Only(String) }

impl Refresh {
    fn covers(&self, name: &str) -> bool {
        match self { Refresh::All => true, Refresh::Only(only) => only == name }
    }
    /// The one subscription asked for by name: its download counts as asked for (a network
    /// failure is a failure, `ruleset::as_requested`); the others that happen to be due in the
    /// same build stay background downloads, so they cannot fail or mark this update.
    fn asks_for(&self, name: &str) -> bool { matches!(self, Refresh::Only(only) if only == name) }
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
    if !nodes.is_empty() || (!remote && !notices.is_empty()) { return Ok(()); }
    if remote && !notices.is_empty() { bail!(crate::problem::Cause::new(crate::problem::Code::FetchNoNodes, "subscription contains notices but no usable nodes")); }
    let decoded = b64_str(text);
    let content = decoded.as_deref().filter(|_| !text.contains(',') && !text.contains("://") && !crate::yaml_nodes::looks_like(text) && !crate::singbox_nodes::looks_like(text)).unwrap_or(text);
    if !remote && content.lines().all(|line| { let line = line.trim(); line.is_empty() || line.starts_with(['#', ';']) || line.starts_with("//") }) {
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
            if empty || (topology && proxies.is_none_or(serde_norway::Value::is_null)) { return Ok(()); }
        }
    } else if crate::singbox_nodes::looks_like(content) {
        if serde_json::from_str::<serde_json::Value>(content).ok().and_then(|v| v.get("outbounds").and_then(serde_json::Value::as_array).map(Vec::is_empty)) == Some(true) {
            return Ok(());
        }
    } else if skipped.is_empty() && content.lines().any(|line| line.trim().eq_ignore_ascii_case("[Proxy]") || line.trim().eq_ignore_ascii_case("[Proxy Group]")) {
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
            _ => {},
        }
    }
    Ok(())
}

pub async fn expand(cfg: &mut Config, base: &Path, strict: bool) -> Result<()> {
    let refresh = FORCE_REFRESH.try_with(Clone::clone).ok().flatten();
    let max_age = |name: &str, secs: u64| if refresh.as_ref().is_some_and(|r| r.covers(name)) { Duration::ZERO } else { Duration::from_secs(secs) };
    let mut source_names = HashSet::new();
    for name in cfg.providers.iter().map(|p| &p.name) {
        if !source_names.insert(name.clone()) { bail!("duplicate subscription source {name:?}"); }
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
        let fetch = fetch_validated(&provider.path, base, max_age(&provider.name, interval), provider.user_agent.as_deref(), |text| validate_download(text, &provider.path));
        let result = if refresh.as_ref().is_some_and(|r| r.asks_for(&provider.name)) { crate::ruleset::as_requested(fetch).await } else { fetch.await };
        let mut template = None;
        let (text, metadata, last_error) = match result {
            Ok(r) => {
                if provider.template {
                    template = Some(TemplateStatus { version: crate::ruleset::template_version(&r.text), from: r.from.to_string(), renamed_overrides: Vec::new() });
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
        cfg.subscriptions.push(SubscriptionInfo { group: provider.name.clone(), url: provider.path.clone(),
            metadata, last_error, node_count: nodes.len(), notices,
            skipped: skipped.iter().filter(|n| filter.as_ref().is_none_or(|re| re.is_match(&n.name)) && !exclude.as_ref().is_some_and(|re| re.is_match(&n.name))).cloned().collect(),
            nodes: nodes.iter().map(|(n, _)| n.clone()).collect(),
            groups: Vec::new(), rules: None, change: None, template });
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
            if let Some(doc) = &doc { extra.extend(apply_dialers(cfg, &provider.name, doc)?); }
            if let Some(info) = cfg.subscriptions.last_mut() {
                for (name, skip) in extra {
                    match skip {
                        Some(skip) => { info.nodes.retain(|n| n != &name); info.skipped.push(skip); }
                        None => { info.nodes.push(name); }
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
            let names: Vec<String> = cfg.groups[before..].iter().map(|g| g.name.strip_prefix(&prefix).map_or_else(|| g.name.clone(), crate::profile_import::unescape)).collect();
            if provider.template {
                // Overridden groups are not imported, so the template's own names come from its text.
                let sources = source_groups_context(cfg, &provider, source_yaml(&text).as_ref());
                let all: Vec<String> = parse_group_defs_report(&provider.name, &text, &sources).map(|(groups, _)| groups.into_iter().map(|g| g.name).collect()).unwrap_or_default();
                let stale = renamed_overrides(&provider.name, &crate::ruleset::template_renames(&text), &local, &all);
                for o in &stale { warn!("template {:?}: local group {:?} overrides a group the template renamed to {:?}", provider.name, o.from, o.to); }
                if let Some(t) = cfg.subscriptions.last_mut().and_then(|i| i.template.as_mut()) { t.renamed_overrides = stale; }
            }
            if let Some(info) = cfg.subscriptions.last_mut() { info.groups = names; }
        }
        if provider.template {
            let rules = source_rules(cfg, &provider, &text);
            if let Some(info) = cfg.subscriptions.last_mut() { info.rules = Some(rules.len()); }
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
        if source_final.is_none() { source_final = kept.get(end).map(|(id, rule)| (name.clone(), id.clone(), rule.clone())); }
    }
    if let Some((name, id, rule)) = source_final {
        match cfg.rules.last_mut() {
            Some(last) if matches!(last.matcher, crate::rule::Matcher::Final) => {
                let replaced = std::mem::replace(last, rule).policy;
                *origins.last_mut().expect("origin per rule") = origin(&name, &id);
                drop_shadowed_fallback(cfg, &name, &replaced);
            }
            _ => { cfg.rules.push(rule); origins.push(origin(&name, &id)); }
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
        g.kind == GroupKind::Relay && g.options.len() == 2 && g.options[1].starts_with('@')
            && g.options[1].ends_with(&format!("/{tail}")) && !cfg.library_chains.contains(&g.name)
    };
    let chained: HashMap<String, String> = cfg.groups.iter()
        .filter(|g| dialer_relay(g))
        .map(|g| (g.options[1].clone(), g.name.clone())).collect();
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
            if !seen.insert(name.clone()) { continue; }
            if let Some(group) = cfg.groups.iter().find(|g| g.name == name) { queue.extend(group.options.iter().cloned()); }
        }
        dialer_paths.insert(node.clone(), seen);
    }
    let all_nodes = AllNodes::new(cfg, &manual)?;
    cfg.node_scope_missing = all_nodes.missing;
    cfg.scoped_node_options = cfg.node_scope.as_ref().map(|_| all_nodes.nodes.iter().map(|(_,name)|name.clone()).collect());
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
        let wanted = |n: &SubscriptionNode| in_region(n).unwrap_or_else(|| filter.as_ref().is_none_or(|re| re.is_match(&n.name)))
            && !region_of(n).map_or_else(|| exclude_region.as_ref().is_some_and(|re| re.is_match(&n.name)), |r| g.node_exclude_regions.contains(r))
            && !exclude.as_ref().is_some_and(|re| re.is_match(&n.name))
            && !g.node_exclude_type.iter().any(|kind| node_is_type(n, kind));
        if takes_all {
            let picked: Vec<String> = all_nodes.nodes.iter().filter(|(n, _)| wanted(n))
                .filter(|(n, _)| !dialer_paths.get(&n.id).is_some_and(|path| path.contains(&g.name)))
                .map(|(n, option)| chained.get(&n.id).filter(|relay| **relay != g.name).cloned().unwrap_or_else(|| option.clone()))
                .filter(|option| option != &g.name).collect();
            g.options.extend(picked);
        }
        for source in &g.sources {
            if !source_names.contains(source) { bail!("group {:?} refers to unknown subscription {source:?}", g.name); }
            let mut nodes: Vec<&SubscriptionNode> = cfg.subscription_nodes.iter().filter(|n| &n.source == source).collect();
            // Byte order, as Go's `slices.Sort` that mihomo uses.
            if g.sources_by_name.contains(source) { nodes.sort_by(|a, b| a.name.cmp(&b.name)); }
            let picked: Vec<_> = nodes.into_iter().filter(|n| wanted(n))
                .filter(|n| !dialer_paths.get(&n.id).is_some_and(|path| path.contains(&g.name)))
                .map(|n| chained.get(&n.id).filter(|relay| **relay != g.name).cloned().unwrap_or_else(|| n.id.clone())).collect();
            g.options.extend(picked);
        }
        for option in &g.options {
            if option.starts_with('@') && option.contains('/') && !available.contains(option.as_str())
                && !concrete.contains(option.as_str()) && !prefixes.iter().any(|prefix| option.starts_with(prefix)) {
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
        while !taken.insert(name.clone()) { name = format!("{base} {n}"); n += 1; }
        name
    };
    let dialers: HashMap<String, String> = crate::yaml_nodes::looks_like(text).then(|| crate::yaml_nodes::load(text).ok()).flatten()
        .map(|doc| crate::yaml_nodes::dialer_chains(&doc).into_iter().collect()).unwrap_or_default();
    let parsed: HashSet<&str> = nodes.iter().map(|(n, _)| n.as_str()).collect();
    let mut names: HashMap<String, String> = HashMap::new();
    let mut out = ManualImport::default();
    for (name, def) in &nodes {
        if let Some(dialer) = dialers.get(name) {
            let mut hop = dialer.as_str();
            let mut looped = false;
            for _ in 0..16 { if hop == name { looped = true; break; } match dialers.get(hop) { Some(next) => hop = next, None => break } }
            let reason = if looped { Some(format!("dialer-proxy chain of {name:?} loops back to itself")) }
                else if !parsed.contains(dialer.as_str()) { Some(format!("dialer-proxy {dialer:?} is not one of the pasted nodes (a policy group is not imported)")) }
                else { None };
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
async fn provider_nodes(cfg: &mut Config, provider: &crate::config::SubscriptionDef, text: &str, base: &Path, max_age: &impl Fn(u64) -> Duration) -> Result<Vec<(String, Option<SkippedNode>)>> {
    let Ok(doc) = crate::yaml_nodes::load(text) else { return Ok(Vec::new()) };
    let mut issues = Vec::new();
    // A relative subscription path is a file next to the profile; providers resolve from it.
    let origin = if url::Url::parse(&provider.path).is_ok() || Path::new(&provider.path).is_absolute() { provider.path.clone() }
        else { base.join(&provider.path).to_string_lossy().into_owned() };
    let mut unusable = Vec::new();
    let specs = crate::profile_import::provider_subscriptions(&doc, &origin, &provider.name, &mut issues, &mut unusable);
    let mut out = Vec::new();
    // Options that only tune a provider (health checks, size limits) do not skip it.
    for (name, key) in unusable {
        out.push((String::new(), Some(SkippedNode { name: name.clone(), key: key.clone(), reason: format!("provider {name:?} not used: {key}"), kept: false })));
    }
    for spec in specs {
        let def = Config::parse(&format!("[Subscription]\n{}\n", spec.line))?.providers.remove(0);
        // The same address is already a subscription (written by hand, or by an older
        // import): its nodes are there once, under that name. Kept on purpose.
        if cfg.providers.iter().any(|p| p.path == def.path) { continue; }
        let interval = if def.update_interval_secs == 86400 { provider.update_interval_secs } else { def.update_interval_secs };
        let fetched = fetch_validated(&def.path, base, max_age(interval), def.user_agent.as_deref().or(provider.user_agent.as_deref()), |text| validate_download(text, &def.path)).await;
        let body = match fetched {
            Ok(result) => decoded_body(&result.text).into_owned(),
            Err(e) => {
                warn!("{}", subscription_failure(&format!("{}/{}", provider.name, spec.clash), &format!("{e:#}")));
                out.push((spec.clash.clone(), Some(SkippedNode { name: spec.clash.clone(), key: "provider:download".into(), reason: format!("provider {:?} could not be downloaded: {}", spec.clash, crate::connection_failure::chain_text(&e)), kept: false })));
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
            if !filter.as_ref().is_none_or(|re| re.is_match(&name)) || exclude.as_ref().is_some_and(|re| re.is_match(&name)) { continue; }
            if !outer_filter.as_ref().is_none_or(|re| re.is_match(&name)) || outer_exclude.as_ref().is_some_and(|re| re.is_match(&name)) { continue; }
            if !seen.insert(name.clone()) { continue; }
            let id = node_reference(&provider.name, &format!("{}/{name}", spec.clash));
            if cfg.proxies.iter().any(|(n, _)| n == &id) { continue; }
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
    let pairs: Vec<(String, String)> = crate::yaml_nodes::dialer_chains(doc).into_iter().map(|(n, d)| (format!("{prefix}{n}"), format!("{prefix}{d}"))).collect();
    let mut out = Vec::new();
    let present = |cfg: &Config, name: &str| { let id = node_reference(source, name); cfg.proxies.iter().any(|(n, _)| n == &id) };
    // Already chained through a relay group of the same name (hand-written or older
    // imports): one chain, not two. Kept on purpose.
    let chained = |cfg: &Config, name: &str| { let id = node_reference(source, name); cfg.groups.iter().any(|g| g.kind == GroupKind::Relay && g.options.get(1) == Some(&id)) };
    let pairs: Vec<(String, String)> = pairs.into_iter().filter(|(node, _)| present(cfg, node) && !chained(cfg, node)).collect();
    let dialers: HashMap<&str, &str> = pairs.iter().map(|(n, d)| (n.as_str(), d.as_str())).collect();
    // Judge the whole graph before changing anything, so the result does not depend on the
    // order of the nodes: a node is skipped when its chain loops, when its dialer is not a node
    // of this source, or when its dialer is itself skipped.
    let mut skipped: HashMap<&str, String> = HashMap::new();
    for (node, dialer) in &pairs {
        let mut hop = dialer.as_str();
        for _ in 0..16 {
            if hop == node { skipped.insert(node, format!("dialer-proxy chain of {node:?} loops back to itself")); break; }
            match dialers.get(hop) { Some(next) => hop = next, None => break }
        }
        if !skipped.contains_key(node.as_str()) && !present(cfg, dialer) {
            skipped.insert(node, format!("dialer-proxy {dialer:?} is not a node of this subscription (a policy group of the source config is not imported)"));
        }
    }
    loop {
        let more: Vec<(&str, String)> = pairs.iter().filter(|(node, dialer)| !skipped.contains_key(node.as_str()) && skipped.contains_key(dialer.as_str()))
            .map(|(node, dialer)| (node.as_str(), format!("dialer-proxy {dialer:?} cannot be used: {}", skipped[dialer.as_str()]))).collect();
        if more.is_empty() { break; }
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
        if skipped.contains_key(node.as_str()) { continue; }
        let id = node_reference(source, node);
        // The hidden hop's name must not be one a node of the source already has (`A#direct`).
        let mut direct = format!("{id}#direct");
        let mut n = 2;
        while taken.contains(&direct) { direct = format!("{id}#direct{n}"); n += 1; }
        taken.insert(direct.clone());
        if let Some(entry) = cfg.proxies.iter_mut().find(|(n, _)| n == &id) { entry.0 = direct.clone(); }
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
    if cfg.node_scope.is_none() { return Ok(None); }
    if let Some(names) = &cfg.scoped_node_options { return Ok(Some(names.clone())); }
    let ids: HashSet<&str> = cfg.subscription_nodes.iter().map(|n|n.id.as_str()).collect();
    let manual = cfg.proxies.iter().filter(|(name,_)|!ids.contains(name.as_str())).cloned().collect::<Vec<_>>();
    Ok(Some(AllNodes::new(cfg,&manual)?.nodes.into_iter().map(|(_,name)|name).collect()))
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
            if scope.is_none_or(|s| s.takes_node(name)) { nodes.push((node, name.clone())); }
        }
        let subscription: HashMap<&str, &SubscriptionNode> = cfg.subscription_nodes.iter().map(|n| (n.id.as_str(), n)).collect();
        for chain in &cfg.library_chains {
            if scope.is_some_and(|s| !s.takes_node(chain)) { continue; }
            // Follow the last hop through nested chains to the node traffic leaves from.
            let mut hop = chain.clone();
            let mut exit = None;
            for _ in 0..16 {
                if let Some(n) = subscription.get(hop.as_str()) { exit = Some((*n).clone()); break; }
                if let Some(n) = by_name.get(hop.as_str()) { exit = Some(n.clone()); break; }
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
        let missing = scope.map_or(0, |s| s.nodes.iter().filter(|key| !nodes.iter().any(|(n, option)| option == *key || node_identity(n).eq_ignore_ascii_case(key))).count());
        if missing > 0 { warn!("{missing} node(s) in [Node Scope] are no longer available"); }
        Ok(AllNodes { nodes, missing })
    }
}

/// A template names every region it knows; a profile shows only the regions its
/// nodes are in. A template group that drew no node and that no rule uses is left
/// out, and so is every mention of it, until nothing changes.
fn prune_empty_template_groups(cfg: &mut Config) {
    let prefixes: Vec<String> = cfg.providers.iter().filter(|p| p.template).map(|p| group_reference(&p.name, "")).collect();
    if prefixes.is_empty() { return; }
    let regions: HashSet<String> = cfg.groups.iter().filter(|g| g.node_region.is_some()).map(|g| g.name.clone()).collect();
    let picks_regions: HashSet<String> = cfg.groups.iter()
        .filter(|g| g.node_region.is_none() && prefixes.iter().any(|p| g.name.starts_with(p.as_str())) && g.options.iter().any(|o| regions.contains(o)))
        .map(|g| g.name.clone()).collect();
    loop {
        let used: HashSet<&str> = cfg.rules.iter().map(|r| r.policy.as_str()).collect();
        let empty: HashSet<String> = cfg.groups.iter()
            .filter(|g| prefixes.iter().any(|p| g.name.starts_with(p.as_str())) && g.options == ["REJECT"] && !used.contains(g.name.as_str()))
            .map(|g| g.name.clone()).collect();
        if empty.is_empty() { break; }
        info!("template groups without nodes left out: {}", empty.len());
        cfg.groups.retain(|g| !empty.contains(&g.name));
        for g in &mut cfg.groups {
            g.options.retain(|o| !empty.contains(o));
            if g.options.is_empty() { g.options.push("REJECT".into()); g.empty = true; }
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
    let providers = yaml.map(|yaml| crate::profile_import::provider_subscriptions(yaml, &provider.path, &provider.name, &mut Vec::new(), &mut Vec::new()))
        .unwrap_or_default().into_iter()
        .filter(|p| cfg.providers.iter().any(|known| known.name == p.name))
        .map(|p| (p.clash, p.name)).collect();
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
    if !issues.is_empty() { warn!("subscription {:?}: {} group item(s) not converted", provider.name, issues.len()); }
    import_group_defs(cfg, &provider.name, groups)
}

/// A subscription's rules, converted like a profile import and pointed at the
/// groups and nodes loaded from it. Unconvertible rules are skipped with a warning.
fn source_rules(cfg: &Config, provider: &crate::config::SubscriptionDef, text: &str) -> Vec<(String, crate::rule::Rule)> {
    let yaml = source_yaml(text);
    let resolve = |name: &str| {
        let group = group_reference(&provider.name, name);
        if cfg.groups.iter().any(|g| g.name == group) { return Some(group); }
        cfg.subscription_nodes.iter().any(|n| n.source == provider.name && n.name == name).then(|| node_reference(&provider.name, name))
    };
    let mut issues = Vec::new();
    let lines = crate::profile_import::convert_rules_with_ids(text, yaml.as_ref(), &provider.path, &resolve, &mut issues).unwrap_or_else(|e| {
        warn!("subscription {:?}: rules not loaded: {e:#}", provider.name);
        Vec::new()
    });
    let rules: Vec<_> = lines.iter().filter_map(|(id, line)| crate::rule::Rule::parse(line)
        .map_err(|e| warn!("subscription {:?}: rule skipped: {e:#}", provider.name)).ok().map(|rule| (id.clone(), rule))).collect();
    if !issues.is_empty() { warn!("subscription {:?}: {} rule(s) not converted", provider.name, issues.len()); }
    info!("subscription {:?}: {} rule(s) loaded", provider.name, rules.len());
    rules
}

/// Nodes whose settings cannot be used (a malformed UUID or key, ...) are left out with
/// a warning, so one broken entry does not stop the whole profile from loading.
fn usable_nodes(source: &str, nodes: Vec<(String, ProxyDef)>, skipped: &mut Vec<SkippedNode>) -> Vec<(String, ProxyDef)> {
    nodes.into_iter().filter(|(name, def)| match crate::router::build_outbound(name, def) {
        Ok(_) => true,
        Err(e) => {
            warn!("subscription {source:?}: node {name:?} skipped: {e:#}");
            skipped.push(SkippedNode::from_error(name.clone(), &e));
            false
        }
    }).collect()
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
    native == kind || matches!((kind, native.as_str()),
        ("shadowsocks", "ss") | ("shadowsocksr", "ssr") | ("socks5" | "socks", "socks5" | "socks5-tls")
        | ("http", "https" | "http2") | ("hy2", "hysteria2") | ("trusttunnel", "trust-tunnel"))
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
    if local.starts_with('@') || !cfg.groups.iter().any(|g| g.name == group_reference(source, local)) { return; }
    if cfg.rules.iter().any(|r| r.policy == local) { return; }
    if cfg.groups.iter().any(|g| g.options.iter().any(|o| o == local)) { return; }
    let mentions = cfg.source.lines()
        .filter(|line| !line.trim_start().starts_with('#') && !line.trim_start().starts_with(';'))
        .filter(|line| line.contains(local)).count();
    if mentions > 2 { return; }
    cfg.groups.retain(|g| g.name != local);
}

#[cfg(test)]
mod tests {
    /// Found by comparing share links with mihomo (`scripts/ci/node-compat-links.txt`): TUIC
    /// parameters written with `_` were dropped, Trojan's `security` and gRPC's `mode=gun`
    /// were reported though honoured, and an unusable transport had no report key.
    #[test]
    fn share_link_parameters_match_what_mihomo_reads() {
        let uuid = "b831381d-6324-4d53-ad4f-8cda48b30811";
        for key in ["udp_relay_mode", "udp-relay-mode"] {
            let (_, def, ignored) = parse_link_reporting(&format!("tuic://{uuid}:p@t.example:443?{key}=quic&congestion_control=bbr&allow_insecure=1#T")).unwrap();
            assert!(ignored.is_empty(), "{key}: {ignored:?}");
            let line = def.to_line("T");
            assert!(line.contains("udp-relay-mode=quic") && line.contains("skip-cert-verify=true"), "{key}: {line}");
        }
        let (_, _, ignored) = parse_link_reporting("trojan://p@t.example:443?security=tls&type=grpc&serviceName=s&mode=gun#T").unwrap();
        assert!(ignored.is_empty(), "{ignored:?}");
        let (_, _, ignored) = parse_link_reporting("trojan://p@t.example:443?type=grpc&serviceName=s&mode=multi#T").unwrap();
        assert_eq!(ignored, ["mode"], "multi mode is not used");
        let error = parse_link_reporting("trojan://p@t.example:443?security=reality&pbk=k#T").unwrap_err();
        assert_eq!(key_from_error(&format!("{error:#}")), "node-option:security");
        let vmess = format!("vmess://{}", base64::Engine::encode(&base64::engine::general_purpose::STANDARD,
            format!(r#"{{"v":"2","ps":"H2","add":"v.example","port":"443","id":"{uuid}","net":"h2","tls":"tls"}}"#)));
        let (_, def, ignored) = parse_link_reporting(&vmess).unwrap();
        assert!(ignored.is_empty() && format!("{def:?}").contains("H2(H2Opts"), "{def:?} {ignored:?}");
        let vmess = format!("vmess://{}", base64::Engine::encode(&base64::engine::general_purpose::STANDARD,
            format!(r#"{{"v":"2","ps":"Q","add":"v.example","port":"443","id":"{uuid}","net":"quic","tls":"tls"}}"#)));
        let error = parse_link_reporting(&vmess).unwrap_err();
        assert_eq!(key_from_error(&format!("{error:#}")), "node-option:network");
    }

    /// A template's groups as loading takes them (`expand` for a `template=true` source).
    fn import_groups(cfg: &mut Config, source: &str, text: &str) -> Result<()> {
        let (groups, _) = parse_group_defs_report(source, text, &GroupSources::default())?;
        import_group_defs(cfg, source, groups)
    }

    #[test]
    fn imports_smart_and_subnet_with_namespaced_mapping_targets_and_order() {
        let mut cfg = Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
        let nodes = parse("HK = trojan, hk.example, 443, password=p\nJP = trojan, jp.example, 443, password=p\n").0;
        register_nodes(&mut cfg, "Airport", &nodes).unwrap();
        import_groups(&mut cfg, "Airport", "[Proxy Group]\nSmart = smart,HK,JP,policy-priority=\"^HK$:0.8\"\nNetwork = subnet,SSID:Home=Smart,TYPE:WIFI=JP,default=DIRECT\n").unwrap();
        let crate::config::GroupKind::Subnet { default, entries } = &cfg.groups[1].kind else { panic!() };
        assert_eq!(default, "DIRECT");
        assert_eq!(entries, &[("SSID:Home".into(), "@Airport/group/Smart".into()), ("TYPE:WIFI".into(), "@Airport/JP".into())]);
        let router = crate::router::Router::new(&cfg).unwrap();
        router.set_network_environment(crate::policy::NetworkEnvironment { ssid: Some("Home".into()), ..Default::default() });
        assert_eq!(router.resolve("@Airport/group/Network").unwrap(), "@Airport/HK");
    }

    #[test]
    fn imports_upstream_group_topology_without_overwriting_profile_rules_or_settings() {
        let mut cfg = Config::parse("[General]\nhttp-listen=127.0.0.1:12345\n[Rule]\nFINAL,DIRECT\n").unwrap();
        let nodes = parse("HK = trojan, hk.example, 443, password=p\nJP = trojan, jp.example, 443, password=p\n").0;
        register_nodes(&mut cfg, "Airport", &nodes).unwrap();
        let yaml = "proxies: []\nproxy-groups:\n  - {name: Auto, type: url-test, proxies: [HK, JP], url: 'https://example.test/check', interval: 120, tolerance: 25}\n  - {name: Main, type: select, proxies: [Auto, DIRECT]}\nrules: [MATCH,REJECT]\n";
        import_groups(&mut cfg, "Airport", yaml).unwrap();
        assert_eq!(cfg.groups[0].name, "@Airport/group/Auto");
        assert_eq!(cfg.groups[0].options, ["@Airport/HK", "@Airport/JP"]);
        assert_eq!(cfg.groups[0].interval_secs, 120);
        assert_eq!(cfg.groups[0].kind, crate::config::GroupKind::UrlTest { tolerance_ms: 25, metric: crate::config::LatencyMetric::FirstResponse });
        // A source that names its reading (Sluice's templates) keeps it; a bad one is refused.
        let mut named = Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
        register_nodes(&mut named, "Airport", &nodes).unwrap();
        import_groups(&mut named, "Airport", &yaml.replace("tolerance: 25}", "tolerance: 25, latency-metric: rtt}")).unwrap();
        assert_eq!(named.groups[0].kind, crate::config::GroupKind::UrlTest { tolerance_ms: 25, metric: crate::config::LatencyMetric::Rtt });
        let mut bad = Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
        register_nodes(&mut bad, "Airport", &nodes).unwrap();
        let _ = import_groups(&mut bad, "Airport", &yaml.replace("tolerance: 25}", "tolerance: 25, latency-metric: connect}"));
        assert!(!bad.groups.iter().any(|g| g.name == "@Airport/group/Auto"), "connect is not a reading to choose by");
        assert_eq!(cfg.groups[1].options, ["@Airport/group/Auto", "DIRECT"]);
        assert_eq!(cfg.general.http_listen.as_deref(), Some("127.0.0.1:12345"));
        assert_eq!(cfg.rules[0].policy, "DIRECT");
        crate::router::Router::new(&cfg).unwrap();
        let ini = "[General]\nhttp-listen=0.0.0.0:9999\n[Proxy Group]\nAuto = fallback, HK, JP, url=http://127.0.0.1/\nMain = select, Auto, DIRECT\n[Rule]\nFINAL,REJECT\n";
        register_nodes(&mut cfg, "Other", &nodes).unwrap();
        import_groups(&mut cfg, "Other", &STANDARD.encode(ini)).unwrap();
        assert_eq!(cfg.groups[3].name, "@Other/group/Main");
        assert_eq!(cfg.groups[3].options, ["@Other/group/Auto", "DIRECT"]);
        crate::router::Router::new(&cfg).unwrap();
    }

    #[test]
    fn unknown_group_sources_are_skipped_instead_of_importing_an_empty_group() {
        let mut cfg = Config::default();
        let yaml = "proxy-groups:\n  - {name: Main, type: select, use: [External]}\n  - {name: Other, type: select, proxies: [DIRECT], icon: x}\n";
        import_groups(&mut cfg, "A", yaml).unwrap();
        assert_eq!(cfg.groups.iter().map(|g| g.name.as_str()).collect::<Vec<_>>(), [group_reference("A", "Other")]);
        let (_, issues) = parse_group_defs_report("A", yaml, &GroupSources::default()).unwrap();
        assert_eq!(issues, ["group-option:use"]);
        assert_ne!(node_reference("A", "group/Main"), group_reference("A", "Main"));
    }

    #[test]
    fn imported_server_addresses_cannot_inject_config_lines_or_parameters() {
        for server in ["host\n[General]\nallow-lan = true", "host,password=changed", "host\r\n[Rule]", "", "bad host"] {
            let yaml = format!("proxies: [{{name: Test, type: ss, server: {}, port: 443, cipher: aes-128-gcm, password: p}}]", serde_json::to_string(server).unwrap());
            let imported = manual_nodes(&yaml);
            assert!(imported.nodes.is_empty(), "invalid server was exported: {:?}", imported.nodes);
            assert!(!imported.skipped.is_empty());
        }
    }
    use super::*;

    #[tokio::test]
    async fn one_subscription_refresh_covers_only_that_subscription() {
        let covers = |name: &'static str| async move { FORCE_REFRESH.try_with(|r| r.as_ref().is_some_and(|r| r.covers(name))).unwrap_or(false) };
        assert!(with_refresh_of("Delta", covers("Delta")).await);
        assert!(!with_refresh_of("Delta", covers("Gamma")).await);
        assert!(with_refresh(true, covers("Gamma")).await);
        assert!(!with_refresh(false, covers("Gamma")).await);
        assert!(!covers("Gamma").await, "no scope, no forced download");
    }
    use crate::config::parse_proxy;

    fn library_dir(library: &str) -> crate::util::TestPath {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-nodelib-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        std::fs::write(dir.join("a.yaml"), "proxies:\n  - {name: 香港 01, type: trojan, server: a1.example, port: 443, password: x}\n  - {name: 日本 01, type: trojan, server: a2.example, port: 443, password: x}\n").unwrap();
        std::fs::write(dir.join("b.yaml"), "proxies:\n  - {name: 美国 01, type: trojan, server: b1.example, port: 443, password: x}\n").unwrap();
        std::fs::write(dir.join(NODE_LIBRARY_FILE), library).unwrap();
        dir
    }

    const LIBRARY: &str = "[Subscription]\nA = policy-path=a.yaml\nB = policy-path=b.yaml\n[Proxy]\n我的新加坡 = trojan, sg.example, 443, password=x\n[Proxy Group]\n经新加坡到美国 = relay, 我的新加坡, @B/美国%2001\n";

    async fn load(dir: &Path, profile: &str) -> Result<Config> {
        let mut cfg = Config::parse(profile)?;
        merge_node_library(&mut cfg, dir)?;
        expand(&mut cfg, dir, true).await?;
        Ok(cfg)
    }

    fn options<'a>(cfg: &'a Config, group: &str) -> Vec<&'a str> {
        cfg.groups.iter().find(|g| g.name == group).unwrap().options.iter().map(String::as_str).collect()
    }

    #[tokio::test]
    async fn a_subscription_keeps_its_dialer_chains_and_never_drops_one_silently() {
        let dir = library_dir("");
        std::fs::write(dir.join("c.yaml"), concat!(
            "proxies:\n",
            "  - {name: 前置, type: trojan, server: f.example, port: 443, password: x}\n",
            "  - {name: 落地, type: trojan, server: l.example, port: 443, password: x, dialer-proxy: 前置}\n",
            "  - {name: 经组, type: trojan, server: g.example, port: 443, password: x, dialer-proxy: 自动选择}\n",
            "  - {name: 甲, type: trojan, server: a.example, port: 443, password: x, dialer-proxy: 乙}\n",
            "  - {name: 乙, type: trojan, server: b.example, port: 443, password: x, dialer-proxy: 甲}\n",
            "proxy-groups:\n  - {name: 自动选择, type: url-test, proxies: [前置]}\n",
        )).unwrap();
        let cfg = load(&dir, "[Subscription]\nC = policy-path=c.yaml\n[Proxy Group]\nP = select, use=C\n[Rule]\nFINAL,P\n").await.unwrap();
        assert_eq!(options(&cfg, "P"), ["@C/前置", "@C/落地"]);
        let chain = cfg.groups.iter().find(|g| g.name == "@C/落地").expect("the node is reached through its dialer");
        assert_eq!((chain.kind.clone(), chain.options.clone()), (GroupKind::Relay, vec!["@C/前置".to_string(), "@C/落地#direct".to_string()]));
        let info = &cfg.subscriptions[0];
        let skipped: Vec<_> = info.skipped.iter().map(|n| (n.name.as_str(), n.key.as_str())).collect();
        assert_eq!(skipped, [("经组", "node-option:dialer-proxy"), ("甲", "node-option:dialer-proxy"), ("乙", "node-option:dialer-proxy")]);
        assert!(info.skipped[0].reason.contains("policy group"));
        assert_eq!(info.node_count, 2);
        let router = crate::router::Router::new(&cfg).unwrap();
        router.resolve("@C/落地").unwrap();
    }

    #[tokio::test]
    async fn provider_nodes_and_base64_configs_keep_their_dialer_chains() {
        use base64::Engine;
        let dir = library_dir("");
        std::fs::write(dir.join("p.yaml"), "proxies:\n  - {name: Entry, type: trojan, server: e.example, port: 443, password: x}\n  - {name: Exit, type: trojan, server: x.example, port: 443, password: x, dialer-proxy: Entry}\n").unwrap();
        std::fs::write(dir.join("full.yaml"), "proxy-providers:\n  P: {type: file, path: p.yaml}\nproxy-groups:\n  - {name: G, type: select, use: [P]}\n").unwrap();
        let cfg = load(&dir, "[Subscription]\nS = policy-path=full.yaml\n[Proxy Group]\nX = select, use=S\n[Rule]\nFINAL,X\n").await.unwrap();
        let exit = node_reference("S", "P/Exit");
        let chain = cfg.groups.iter().find(|g| g.name == exit).expect("the provider's Exit goes through its Entry");
        assert_eq!(chain.options[0], node_reference("S", "P/Entry"));
        crate::router::Router::new(&cfg).unwrap();
        let yaml = "proxies:\n  - {name: Entry, type: trojan, server: e.example, port: 443, password: x}\n  - {name: Exit, type: trojan, server: x.example, port: 443, password: x, dialer-proxy: Entry}\n";
        std::fs::write(dir.join("b64.txt"), base64::engine::general_purpose::STANDARD.encode(yaml)).unwrap();
        let cfg = load(&dir, "[Subscription]\nB = policy-path=b64.txt\n[Proxy Group]\nX = select, use=B\n[Rule]\nFINAL,X\n").await.unwrap();
        assert!(cfg.groups.iter().any(|g| g.name == "@B/Exit" && g.kind == GroupKind::Relay), "an encoded config keeps its chain");
    }

    #[tokio::test]
    async fn dialer_chains_do_not_depend_on_node_order_and_hidden_hops_get_free_names() {
        let dir = library_dir("");
        std::fs::write(dir.join("c.yaml"), concat!(
            "proxies:\n",
            "  - {name: E, type: trojan, server: e.example, port: 443, password: x}\n",
            "  - {name: A, type: trojan, server: a.example, port: 443, password: x, dialer-proxy: E}\n",
            "  - {name: B, type: trojan, server: b.example, port: 443, password: x, dialer-proxy: A}\n",
            "  - {name: A#direct, type: trojan, server: d.example, port: 443, password: x}\n",
            "  - {name: X, type: trojan, server: x.example, port: 443, password: x, dialer-proxy: Y}\n",
            "  - {name: Y, type: trojan, server: y.example, port: 443, password: x, dialer-proxy: Missing}\n",
        )).unwrap();
        let cfg = load(&dir, "[Subscription]\nC = policy-path=c.yaml\n[Proxy Group]\nP = select, use=C\n[Rule]\nFINAL,P\n").await.unwrap();
        let chain = |name: &str| cfg.groups.iter().find(|g| g.name == name).map(|g| g.options.clone());
        assert_eq!(chain("@C/A").unwrap()[0], "@C/E");
        assert_eq!(chain("@C/B").unwrap()[0], "@C/A", "B goes through A's chain even though A was converted first");
        assert_ne!(chain("@C/A").unwrap()[1], "@C/A#direct", "the hidden hop does not take a real node's name");
        let skipped: Vec<_> = cfg.subscriptions[0].skipped.iter().map(|n| n.name.as_str()).collect();
        assert!(skipped.contains(&"X") && skipped.contains(&"Y"), "a node whose dialer is skipped is skipped too: {skipped:?}");
        crate::router::Router::new(&cfg).unwrap();
    }

    #[tokio::test]
    async fn a_full_configs_providers_are_nodes_of_that_one_subscription() {
        let dir = library_dir("");
        std::fs::write(dir.join("hk.yaml"), "proxies:\n  - {name: 香港 01, type: trojan, server: h1.example, port: 443, password: x}\n  - {name: 香港 高倍 x3, type: trojan, server: h2.example, port: 443, password: x}\n").unwrap();
        std::fs::write(dir.join("jp.yaml"), "proxies:\n  - {name: 香港 01, type: trojan, server: j1.example, port: 443, password: x}\n").unwrap();
        std::fs::write(dir.join("full.yaml"), concat!(
            "proxies:\n  - {name: 自有, type: trojan, server: o.example, port: 443, password: x}\n",
            "proxy-providers:\n",
            "  香港: {type: file, path: hk.yaml, exclude-filter: 高倍}\n",
            "  日本: {type: file, path: jp.yaml, health-check: {enable: true, url: 'http://cp.example'}}\n",
            "  坏的: {type: inline, payload: []}\n",
            "proxy-groups:\n  - {name: 全部, type: select, use: [香港, 日本]}\n",
            "rules:\n  - MATCH,全部\n",
        )).unwrap();
        let cfg = load(&dir, "[Subscription]\n机场 = policy-path=full.yaml\n[Proxy Group]\nP = select, use=机场\n[Rule]\nFINAL,P\n").await.unwrap();
        assert_eq!(options(&cfg, "P"), ["@机场/自有", "@机场/香港%2F香港%2001", "@机场/日本%2F香港%2001"], "same names from two providers stay apart: {:?}", cfg.subscriptions[0].skipped);
        assert_eq!(cfg.subscriptions.len(), 1, "providers do not become subscriptions");
        let info = &cfg.subscriptions[0];
        assert_eq!(info.node_count, 3);
        assert!(info.skipped.iter().all(|n| n.name != "日本"), "a health check only tunes a provider: {:?}", info.skipped);
        assert!(info.skipped.iter().any(|n| n.name == "坏的" && n.key.starts_with("provider-")), "an unusable provider is reported by name: {:?}", info.skipped);
        let names: Vec<_> = cfg.subscription_nodes.iter().map(|n| n.name.as_str()).collect();
        assert_eq!(names, ["自有", "香港 01", "香港 01"], "nodes keep their own names for display");
        assert!(cfg.groups.iter().all(|g| !g.name.contains("全部")), "the source's groups and rules are not imported");
        let filtered = load(&dir, "[Subscription]\n机场 = policy-path=full.yaml, policy-regex-exclude=\"香港\"\n[Proxy Group]\nP = select, use=机场\n[Rule]\nFINAL,P\n").await.unwrap();
        let names: Vec<_> = filtered.subscription_nodes.iter().map(|n| n.name.as_str()).collect();
        assert_eq!(names, ["自有"], "the subscription's own exclude also covers its providers' nodes");
    }

    #[test]
    fn pasted_nodes_become_library_lines_with_their_chains() {
        let yaml = concat!(
            "proxies:\n",
            "  - {name: 前置, type: trojan, server: f.example, port: 443, password: x}\n",
            "  - {name: 落地, type: trojan, server: l.example, port: 443, password: x, dialer-proxy: 前置}\n",
            "  - {name: \"名,字=有\", type: trojan, server: n.example, port: 443, password: x}\n",
            "  - {name: 前置, type: trojan, server: g.example, port: 443, password: x}\n",
            "  - {name: 经组, type: trojan, server: o.example, port: 443, password: x, dialer-proxy: 某组}\n",
            "  - {name: 坏, type: vless, server: b.example, port: 443, uuid: not-a-uuid-and-longer-than-thirty-bytes}\n",
        );
        let out = manual_nodes(yaml);
        let names: Vec<_> = out.nodes.iter().map(|l| l.split_once(" =").unwrap().0.to_string()).collect();
        assert_eq!(names, ["前置", "落地 直连", "名 字 有", "前置 2"]);
        assert_eq!(out.chains, ["落地 = relay, 前置, 落地 直连"]);
        let skipped: Vec<_> = out.skipped.iter().map(|n| (n.name.as_str(), n.key.as_str())).collect();
        assert_eq!(skipped, [("经组", "node-option:dialer-proxy"), ("坏", "node:invalid")]);
        // What it prints is a valid node library.
        let library = format!("[Proxy]\n{}\n[Proxy Group]\n{}\n", out.nodes.join("\n"), out.chains.join("\n"));
        node_library(&library).unwrap();
        let links = manual_nodes("trojan://x@a.example:443#A\nnot a node\n");
        assert_eq!(links.nodes.len(), 1);
        assert_eq!(links.skipped.len(), 1);
    }

    #[tokio::test]
    async fn the_node_library_is_every_profiles_nodes_and_all_nodes_means_all_of_them() {
        let dir = library_dir(LIBRARY);
        let cfg = load(&dir, "[Proxy Group]\n默认出口 = select, use=*\n只要 A = select, use=A\n[Rule]\nFINAL,默认出口\n").await.unwrap();
        assert_eq!(options(&cfg, "默认出口"), ["@A/香港%2001", "@A/日本%2001", "@B/美国%2001", "我的新加坡", "经新加坡到美国"]);
        assert_eq!(options(&cfg, "只要 A"), ["@A/香港%2001", "@A/日本%2001"]);
        assert_eq!(cfg.library_chains, ["经新加坡到美国"]);
        // A profile's own relay group is a policy, not a node; it is not offered as one.
        let cfg = load(&dir, "[Proxy Group]\n本地链 = relay, 我的新加坡, @A/日本%2001\n默认出口 = select, use=*\n[Rule]\nFINAL,默认出口\n").await.unwrap();
        assert!(!options(&cfg, "默认出口").contains(&"本地链"));
        // Filters and protocol exclusions apply to manual nodes and chains too.
        let cfg = load(&dir, "[Proxy Group]\n美国 = select, use=*, node-filter=\"美国\"\n[Rule]\nFINAL,美国\n").await.unwrap();
        assert_eq!(options(&cfg, "美国"), ["@B/美国%2001", "经新加坡到美国"], "a chain is placed by its last hop, its name aside");
    }

    #[tokio::test]
    async fn a_broken_library_subscription_is_its_own_error_not_every_profiles() {
        let dir = library_dir("[Subscription]\nA = policy-path=a.yaml\n坏的 = policy-path=missing.yaml\n");
        let cfg = load(&dir, "[Proxy Group]\n默认出口 = select, use=*\n[Rule]\nFINAL,默认出口\n").await.expect("a strict load still succeeds");
        let broken = cfg.subscriptions.iter().find(|s| s.group == "坏的").unwrap();
        assert!(broken.last_error.is_some());
        assert_eq!(options(&cfg, "默认出口"), ["@A/香港%2001", "@A/日本%2001"]);
        // A profile's own subscription stays strict.
        assert!(load(&dir, "[Subscription]\n自己的 = policy-path=missing.yaml\n[Proxy Group]\nP = select, use=自己的, DIRECT\n[Rule]\nFINAL,P\n").await.is_err());
    }

    #[tokio::test]
    async fn a_smart_profile_lists_one_default_exit_once_its_template_loads() {
        let dir = library_dir(LIBRARY);
        let text = crate::profile_import::smart_profile("", "smart-cn", &[]).unwrap();
        let cfg = load(&dir, &text).await.unwrap();
        let named: Vec<_> = cfg.groups.iter().filter(|g| g.name == "默认出口" || g.name.ends_with("/group/默认出口")).map(|g| g.name.clone()).collect();
        assert_eq!(named.len(), 1, "{named:?}");
        assert!(named[0].starts_with('@'), "the template's group stays: {named:?}");
        // A profile that routes something else through its own group keeps it.
        let kept = text.replace("[Rule]\n", "[Rule]\nDOMAIN,example.org,默认出口\n");
        let cfg = load(&dir, &kept).await.unwrap();
        assert!(cfg.groups.iter().any(|g| g.name == "默认出口"));
    }

    #[tokio::test]
    async fn library_names_never_shadow_a_profiles_own() {
        let dir = library_dir(LIBRARY);
        for (profile, kind) in [("[Proxy Group]\nA = select, DIRECT\n", "策略组"), ("[Proxy]\n我的新加坡 = trojan, x.example, 443, password=y\n", "节点"),
                                ("[Subscription]\n经新加坡到美国 = policy-path=b.yaml\n", "订阅")] {
            let error = load(&dir, profile).await.unwrap_err().to_string();
            assert!(error.contains("同名") && error.contains(kind), "{error}");
        }
        for bad in ["[Rule]\nFINAL,DIRECT\n", "[Proxy Group]\nP = select, DIRECT\n", "[Proxy Group]\nC = relay, 自动选择, @A/香港%2001\n",
                    "[Subscription]\nT = policy-path=sluice:template/smart-cn, template=true, import-groups=true, import-rules=true\n", "[General]\nhttp-listen = 127.0.0.1:1\n"] {
            assert!(node_library(bad).is_err(), "{bad}");
        }
        let mut cfg = Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
        merge_node_library(&mut cfg, &dir.join("no-such-dir")).unwrap();
        assert!(cfg.providers.is_empty(), "no library is an empty library");
    }

    #[tokio::test]
    async fn a_node_scope_narrows_all_nodes_by_subscription_server_and_name() {
        let dir = library_dir(LIBRARY);
        let profile = "[Node Scope]\nsubscription = B\nnode = trojan|A2.example|443\nnode = 经新加坡到美国\nnode = trojan|gone.example|443\n[Proxy Group]\n默认出口 = select, use=*\n[Rule]\nFINAL,默认出口\n";
        let cfg = load(&dir, profile).await.unwrap();
        assert_eq!(options(&cfg, "默认出口"), ["@A/日本%2001", "@B/美国%2001", "经新加坡到美国"], "the identity matches whatever the node is called");
        assert_eq!(cfg.node_scope_missing, 1);
        let router = crate::router::Router::new(&cfg).unwrap();
        assert_eq!(router.global_options(),vec!["@A/日本%2001","@B/美国%2001","DIRECT","经新加坡到美国","默认出口"]);
        assert!(router.select_global("@A/香港%2001").is_err());
        assert!(router.select_global("经新加坡到美国").is_ok());
        let empty = load(&dir,"[Node Scope]\n[Proxy Group]\nP=select,use=*\n[Rule]\nFINAL,P\n").await.unwrap();
        assert!(empty.node_scope.is_some());
        assert_eq!(options(&empty,"P"),vec!["REJECT"]);
        let router=crate::router::Router::new(&empty).unwrap();
        assert_eq!(router.global_options(),vec!["DIRECT","P"]);
        assert!(Config::parse("[Node Scope]\nsomething = A\n").is_err());
        let scope = crate::config::NodeScope { subscriptions: vec![], nodes: vec!["HK".into(), "trojan|A2.example|443".into()] };
        assert!(scope.takes_node("HK") && !scope.takes_node("hk"), "manual nodes and chains named apart by case stay apart");
        assert!(scope.takes_server("trojan|a2.example|443"), "server names are case-insensitive");
    }

    #[tokio::test]
    async fn smart_templates_take_manual_nodes_and_chains_into_their_region_groups() {
        let dir = library_dir(&LIBRARY.replace("我的新加坡 = trojan", "新加坡 自建 = trojan").replace("relay, 我的新加坡", "relay, 新加坡 自建"));
        let text = crate::profile_import::smart_profile("[General]\napi-listen = 127.0.0.1:0\n", "smart-cn", &[("A".into(), "a.yaml".into())]).unwrap()
            .replace("A = policy-path=\"a.yaml\"\n", "");
        let cfg = load(&dir, &text).await.unwrap();
        let group = |name: &str| options(&cfg, &group_reference(crate::profile_import::SMART_TEMPLATE_NAME, name)).into_iter().map(str::to_string).collect::<Vec<_>>();
        assert_eq!(group("新加坡"), ["新加坡 自建"], "a manual node joins its region by name");
        assert_eq!(group("美国"), ["@B/美国%2001", "经新加坡到美国"], "a chain joins the region it leaves from");
        assert!(group("全部节点").contains(&"@A/香港%2001".to_string()));
        for service in ["AI", "TikTok"] {
            let allowed = group(&format!("{service} 自动"));
            assert!(allowed.contains(&"新加坡 自建".to_string()));
            assert!(allowed.contains(&"经新加坡到美国".to_string()));
            assert!(!allowed.contains(&"@A/香港%2001".to_string()));
        }
    }

    #[tokio::test]
    async fn service_filters_apply_to_confirmed_relay_exits_and_empty_node_scopes() {
        let dir = library_dir(LIBRARY);
        let text = crate::profile_import::smart_profile("", "smart-cn", &[]).unwrap();
        let mut cfg = Config::parse(&text).unwrap();
        cfg.node_regions.insert("trojan|b1.example|443".into(), "HK".into());
        cfg.node_regions.insert("trojan|sg.example|443".into(), "HK".into());
        merge_node_library(&mut cfg, &dir).unwrap();
        expand(&mut cfg, &dir, true).await.unwrap();
        for service in ["AI", "TikTok"] {
            let key = group_reference(crate::profile_import::SMART_TEMPLATE_NAME, &format!("{service} 自动"));
            assert_eq!(options(&cfg, &key), ["@A/日本%2001"]);
        }
        let mut cfg = Config::parse(&format!("{text}\n[Node Scope]\n")).unwrap();
        merge_node_library(&mut cfg, &dir).unwrap();
        expand(&mut cfg, &dir, true).await.unwrap();
        let router = crate::router::Router::new(&cfg).unwrap();
        for service in ["AI", "TikTok"] {
            let key = group_reference(crate::profile_import::SMART_TEMPLATE_NAME, service);
            assert_eq!(router.resolve(&key).unwrap(), "REJECT");
        }
    }

    #[test]
    fn yaml_region_exclusions_reject_malformed_or_unpaired_metadata() {
        let sources = GroupSources::default();
        for extra in ["sluice-exclude-regions: HK", "sluice-exclude-regions: [HKG], sluice-exclude-region-filter: HK", "sluice-exclude-region-filter: HK", "sluice-exclude-regions: [HK], sluice-exclude-region-filter: 42", "sluice-exclude-regions: [HK], sluice-exclude-region-filter: '['"] {
            let doc = crate::yaml_nodes::load(&format!("{{name: Service, type: select, proxies: [REJECT], {extra}}}")).unwrap();
            assert!(parse_yaml_group(&doc, &sources).is_err(), "{extra}");
        }
    }

    use base64::engine::general_purpose::STANDARD;

    const NOTICES: &[&str] = &[
        "剩余流量：254.46 GB", "套餐到期：长期有效", "9.2 GB | 150 GB", "Expire Date：2026-12-22",
        "官网", "重置", "Traffic: 254 GB", "Expire: never", "Placeholder", "Zero", "DNS", "Port one", "Port zero",
    ];

    fn pseudo_nodes() -> Vec<(&'static str, &'static str, u16)> {
        NOTICES.iter().enumerate().map(|(i, name)| (*name,
            match i { 8 => "127.0.0.1", 9 => "0.0.0.0", 10 => "1.1.1.1", _ => "node.example.com" },
            match i { 11 => 1, 12 => 0, _ => 443 },
        )).collect()
    }

    #[test]
    fn standard_proxy_links_roundtrip_credentials_tls_and_default_ports() {
        for (link, kind, port) in [
            ("socks5://user:p%40ss%3Aword@[2001:db8::1]:1080#Socks", "socks5", 1080),
            ("socks://dXNlcjpwYXNz@localhost:1081#Socks", "socks5", 1081),
            ("http://user:pass@localhost#Http", "http", 80),
            ("https://user:pass@localhost?sni=proxy.example#Tls", "https", 443),
            ("socks5-tls://user:pass@localhost:443#SocksTls", "socks5", 443),
        ] {
            let (name, proxy) = parse_link(link).unwrap();
            assert_eq!(proxy.endpoint().port, port);
            let line = proxy.to_line(name.as_deref().unwrap());
            assert!(line.split_once('=').unwrap().1.trim_start().starts_with(kind));
            let (_, again) = crate::config::parse_proxy(&line).unwrap();
            assert_eq!(again.to_line("node"), proxy.to_line("node"));
            crate::router::Router::new(&crate::config::Config::parse(&format!("[Proxy]\n{line}\n[Rule]\nFINAL,{}", name.unwrap())).unwrap()).unwrap();
        }
        assert!(parse_link("https://provider.example/subscription/token").is_err());
        let (_, proxy) = parse_link("socks5://u:p%2540@localhost:1080").unwrap();
        assert!(proxy.to_line("P").contains("p%40"), "Percent escapes must be decoded exactly once");
    }

    #[test]
    fn updates_record_added_and_removed_nodes_and_keep_the_last_change() {
        let info = |nodes: &[&str], error: Option<&str>| SubscriptionInfo {
            skipped: Vec::new(),
            group: "A".into(), url: "u".into(), metadata: Default::default(), last_error: error.map(|e| crate::problem::Failure::new(crate::problem::Code::Failed, e)),
            node_count: nodes.len(), notices: vec![], nodes: nodes.iter().map(|n| n.to_string()).collect(), groups: vec![], rules: None, change: None, template: None,
        };
        let first = vec![info(&["HK", "JP"], None)];
        let mut same = vec![info(&["JP", "HK"], None)];
        mark_changes(&first, &mut same);
        assert_eq!(same[0].change, None);
        let mut changed = vec![info(&["HK", "SG"], None)];
        mark_changes(&same, &mut changed);
        let change = changed[0].change.clone().unwrap();
        assert_eq!((change.added, change.removed), (vec!["SG".to_string()], vec!["JP".to_string()]));
        let mut failed = vec![info(&[], Some("timeout"))];
        mark_changes(&changed, &mut failed);
        assert_eq!(failed[0].change, changed[0].change);
        let mut other_url = vec![SubscriptionInfo { url: "v".into(), ..info(&["X"], None) }];
        mark_changes(&changed, &mut other_url);
        assert_eq!(other_url[0].change, None);
        // A managed source also reports its groups and rule count.
        let managed = |groups: &[&str], rules| SubscriptionInfo { groups: groups.iter().map(|g| g.to_string()).collect(), rules: Some(rules), ..info(&["HK", "SG"], None) };
        let mut later = vec![managed(&["Main", "Video"], 120)];
        mark_changes(&[managed(&["Main", "AI"], 118)], &mut later);
        let change = later[0].change.clone().unwrap();
        assert_eq!((change.groups_added, change.groups_removed, change.rules), (vec!["Video".to_string()], vec!["AI".to_string()], Some((118, 120))));
        assert!(change.added.is_empty());
    }

    #[test]
    fn remote_empty_or_notice_only_responses_are_not_valid_replacements() {
        for body in ["", "   \n", "# temporarily unavailable\n", "剩余流量：0 GB = trojan, notice.example, 443, password=p\n", "[Proxy]\n剩余流量：0 GB = trojan, notice.example, 443, password=p\n"] {
            assert!(validate_download(body, "https://subscription.example/sub").is_err(), "{body:?}");
        }
        for body in ["proxies: []\n", "[Proxy]\n"] {
            assert!(validate_download(body, "https://subscription.example/sub").is_ok(), "{body:?}");
        }
        assert!(validate_download("", "local-source.txt").is_ok());
    }

    #[tokio::test]
    async fn independent_sources_import_only_nodes_unless_groups_are_requested() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-import-groups-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("source"), "[Proxy]\nHK = trojan, hk.example, 443, password=p\n[Proxy Group]\nMain = select, HK, DIRECT\n").unwrap();
        for (flag, count) in [("", 1), (", import-groups=false", 1)] {
            let mut cfg = Config::parse(&format!("[Subscription]\nA = policy-path=source{flag}\n[Proxy Group]\nProxy = select, use=A\n[Rule]\nFINAL,Proxy\n")).unwrap();
            expand(&mut cfg, &dir, true).await.unwrap();
            assert_eq!(cfg.groups.len(), count);
            assert_eq!(cfg.subscription_nodes[0].kind, "trojan");
            assert_eq!(cfg.subscription_nodes[0].server, "hk.example");
            crate::router::Router::new(&cfg).unwrap();
        }
        // Groups and rules come only from a Sluice template.
        let error = Config::parse("[Subscription]\nA = policy-path=source, import-groups=true\n").unwrap_err();
        assert!(format!("{error:#}").contains("go together"), "{error:#}");
        let mut cfg = Config::parse("[Subscription]\nA = policy-path=source, template=true, import-groups=true, import-rules=true\n").unwrap();
        assert!(expand(&mut cfg, &dir, true).await.unwrap_err().to_string().contains("Sluice template"));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn subscription_exclusions_leave_matching_nodes_out() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-exclude-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        std::fs::write(dir.join("source"), "HK 01 = trojan, hk.example, 443, password=p\nHK 过期 = trojan, old.example, 443, password=p\nJP 01 = trojan, jp.example, 443, password=p\n").unwrap();
        let mut cfg = Config::parse("[Subscription]\nA = policy-path=source, policy-regex-filter=HK, policy-regex-exclude=\"过期\"\n[Proxy Group]\nProxy = select, use=A\n[Rule]\nFINAL,Proxy\n").unwrap();
        expand(&mut cfg, &dir, true).await.unwrap();
        assert_eq!(cfg.subscription_nodes.iter().map(|n| n.name.as_str()).collect::<Vec<_>>(), ["HK 01"]);
        assert!(Config::parse("[Subscription]\nA = policy-path=source, policy-regex-exclude=\"[\"\n[Rule]\nFINAL,DIRECT\n").is_err());
    }

    #[test]
    fn source_reference_escapes_delimiters_without_losing_unicode() {
        assert_eq!(node_reference("机场 A", "香港/01,=|%@\n"), "@机场%20A/香港%2F01%2C%3D%7C%25%40%0A");
        assert_ne!(node_reference("A/B", "C"), node_reference("A", "B/C"));
    }

    #[tokio::test]
    async fn multiple_sources_flatten_and_keep_selections_after_other_sources_change() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-source-union-{}", std::process::id())));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("a"), "HK = trojan, a.example, 24431, password=p\nJP = trojan, jp.example, 24433, password=p\n").unwrap();
        std::fs::write(dir.join("b"), "HK = trojan, b.example, 24432, password=p\n").unwrap();
        let text = "[Subscription]\nA = policy-path=a\nB = policy-path=b\n[Proxy Group]\nAuto = url-test, use=A|B, node-filter=^HK$, url=http://127.0.0.1/\nManual = select, @B/HK, use=A|B\n[Rule]\nFINAL,Manual\n";
        let mut first = Config::parse(text).unwrap();
        expand(&mut first, &dir, true).await.unwrap();
        assert_eq!(first.groups[0].options, ["@A/HK", "@B/HK"]);
        assert_eq!(first.groups[1].options, ["@B/HK", "@A/HK", "@A/JP"]); // deduplicated
        assert_eq!(first.subscription_nodes.len(), 3);
        assert!(first.proxies.iter().find(|(id, _)| id == "@B/HK").unwrap().1.to_line("").contains("b.example, 24432"));
        let old = crate::router::Router::new(&first).unwrap();
        old.select("Manual", "@B/HK").unwrap();
        std::fs::write(dir.join("a"), "JP = trojan, jp.example, 24433, password=p\n").unwrap();
        let mut next = Config::parse(text).unwrap();
        next.providers.reverse();
        expand(&mut next, &dir, true).await.unwrap();
        assert_eq!(next.groups[0].options, ["@B/HK"]);
        let router = crate::router::Router::new(&next).unwrap();
        router.inherit_state(&old);
        assert_eq!(router.resolve("Manual").unwrap(), "@B/HK");
        assert!(!serde_json::to_string(&next.subscription_nodes).unwrap().contains("password"));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn removed_explicit_nodes_are_skipped_and_empty_groups_reject() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-source-missing-{}", std::process::id())));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("nodes"), "JP = trojan, jp.example, 443, password=p\n").unwrap();
        let text = "[Subscription]\nA = policy-path=nodes\n[Proxy Group]\nOnlyGone = select, @A/HK\nHasFallback = select, @A/HK, DIRECT\nFiltered = select, use=A, node-filter=^HK$\n[Rule]\nFINAL,HasFallback\n";
        let mut cfg = Config::parse(text).unwrap();
        expand(&mut cfg, &dir, true).await.unwrap();
        assert_eq!(cfg.groups[0].options, ["REJECT"]);
        assert_eq!(cfg.groups[1].options, ["DIRECT"]);
        assert_eq!(cfg.groups[2].options, ["REJECT"]);
        crate::router::Router::new(&cfg).unwrap();
        for member in ["use=Unknown", "@Unknown/HK"] {
            let mut cfg = Config::parse(&format!("[Subscription]\nA = policy-path=nodes\n[Proxy Group]\nG = select, {member}\n")).unwrap();
            assert!(expand(&mut cfg, &dir, true).await.unwrap_err().to_string().contains("unknown subscription"));
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn duplicate_names_inside_a_new_source_are_rejected_instead_of_silently_retargeted() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-source-duplicate-{}", std::process::id())));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("nodes"), "HK = trojan, a.example, 443, password=p\nHK = trojan, b.example, 443, password=p\n").unwrap();
        let mut cfg = Config::parse("[Subscription]\nA = policy-path=nodes\n").unwrap();
        assert!(expand(&mut cfg, &dir, true).await.unwrap_err().to_string().contains("duplicate node name"));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn notices_are_metadata_in_every_subscription_format() {
        let mut ini = String::from("[Proxy]\n");
        let mut yaml = String::from("proxies:\n");
        let mut links = String::new();
        let mut vmess = String::new();
        for (name, server, port) in pseudo_nodes().into_iter().chain([("🇭🇰 Hong Kong丨01", "hk.example.com", 443)]) {
            ini.push_str(&format!("{name} = trojan, {server}, {port}, password=p\n"));
            yaml.push_str(&format!("- {{name: '{name}', type: trojan, server: {server}, port: {port}, password: p}}\n"));
            links.push_str(&format!("trojan://p@{server}:{port}#{name}\n"));
            let json = serde_json::json!({"ps":name, "add":server, "port":port, "id":"test"});
            vmess.push_str(&format!("vmess://{}\n", STANDARD.encode(json.to_string())));
        }
        for body in [ini, yaml, links, vmess] {
            for body in [body.clone(), STANDARD.encode(&body)] {
                let (nodes, skipped, notices) = parse_with_metadata(&body, "https://airport.example/sub");
                assert!(skipped.is_empty(), "{skipped:?}");
                assert_eq!(nodes.iter().map(|n| n.0.as_str()).collect::<Vec<_>>(), ["🇭🇰 Hong Kong丨01"]);
                assert_eq!(notices, NOTICES);
            }
        }
    }

    #[test]
    fn local_subscriptions_keep_loopback_nodes() {
        let mut ini = String::from("[Proxy]\n");
        let mut yaml = String::from("proxies:\n");
        let mut links = String::new();
        let real = ["AnyTLS-A", "AnyTLS-B", "IPv4", "IPv6", "Localhost"];
        for (name, server, port) in pseudo_nodes().into_iter().filter(|(name, _, _)| *name != "Placeholder").chain([
            (real[0], "127.0.0.1", 19460), (real[1], "127.0.0.1", 19461),
            (real[2], "127.42.0.2", 19460), (real[3], "::1", 19460), (real[4], "localhost", 19460),
        ]) {
            ini.push_str(&format!("{name} = anytls, {server}, {port}, password=p\n"));
            yaml.push_str(&format!("- {{name: '{name}', type: anytls, server: '{server}', port: {port}, password: p}}\n"));
            let host = if server.contains(':') { format!("[{server}]") } else { server.into() };
            links.push_str(&format!("anytls://p@{host}:{port}#{name}\n"));
        }
        let expected: Vec<_> = NOTICES.iter().copied().filter(|n| *n != "Placeholder").collect();
        let lines = ini.strip_prefix("[Proxy]\n").unwrap().to_string();
        for body in [yaml, links, ini, lines] {
            for body in [body.clone(), STANDARD.encode(body)] {
                for source in ["http://127.0.0.1:16580/yaml", "http://127.42.0.2/sub", "http://[::1]/sub", "http://LOCALHOST./sub", "/tmp/nodes", "./nodes.yaml", "file:///tmp/nodes"] {
                    let (nodes, skipped, notices) = parse_with_metadata(&body, source);
                    assert!(skipped.is_empty(), "{source}: {skipped:?}");
                    assert_eq!(nodes.iter().map(|n| n.0.as_str()).collect::<Vec<_>>(), real, "{source}");
                    assert_eq!(notices, expected, "{source}");
                }
                for source in ["", "https://airport.example/sub", "http://localhost.example/sub", "http://192.168.1.1/sub"] {
                    let (nodes, skipped, notices) = parse_with_metadata(&body, source);
                    assert!(nodes.is_empty() && skipped.is_empty(), "{source}");
                    assert_eq!(notices, [expected.clone(), real.to_vec()].concat(), "{source}");
                }
                assert!(parse(&body).0.is_empty());
            }
        }
    }

    #[tokio::test]
    async fn file_subscription_expansion_counts_loopback_nodes() {
        let path = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-loopback-sub-{}", std::process::id())));
        let source = url::Url::from_file_path(&path).unwrap();
        std::fs::write(&path, "proxies:\n- {name: AnyTLS-A, type: anytls, server: 127.0.0.1, port: 19460, password: p}\n").unwrap();
        let mut cfg = Config::parse(&format!("[Subscription]\nLocal = policy-path={source}\n")).unwrap();
        expand(&mut cfg, Path::new("/unused"), true).await.unwrap();
        std::fs::remove_file(path).unwrap();
        assert_eq!(cfg.subscription_nodes.iter().map(|n| n.name.as_str()).collect::<Vec<_>>(), ["AnyTLS-A"]);
        assert_eq!(cfg.subscriptions[0].node_count, 1);
        assert!(cfg.subscriptions[0].notices.is_empty());
    }

    #[tokio::test]
    async fn notices_never_become_selections_or_health_check_options() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-notices-{}", std::process::id())));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("nodes"), "剩余流量：254.46 GB = trojan, node.example.com, 443, password=p\nHK = trojan, hk.example.com, 443, password=p\n").unwrap();
        let mut cfg = Config::parse("[Subscription]\nN = policy-path=nodes\n[Proxy Group]\nS = select, use=N\nT = url-test, use=N\n[Rule]\nFINAL,S\n").unwrap();
        expand(&mut cfg, &dir, true).await.unwrap();
        let router = crate::router::Router::new(&cfg).unwrap();
        for group in router.groups() {
            assert_eq!(group.options.iter().map(|o| o.name.as_str()).collect::<Vec<_>>(), ["@N/HK"]);
            assert_eq!(group.selected, "@N/HK");
        }
        for info in cfg.subscriptions { assert_eq!(info.notices, [NOTICES[0]]); }
        std::fs::write(dir.join("nodes"), "套餐到期：长期有效 = trojan, node.example.com, 443, password=p\n").unwrap();
        let mut cfg = Config::parse("[Subscription]\nN = policy-path=nodes\n[Proxy Group]\nS = select, use=N\n").unwrap();
        expand(&mut cfg, &dir, true).await.unwrap();
        assert!(cfg.proxies.is_empty());
        assert_eq!(cfg.groups[0].options, ["REJECT"]);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn expansion_log_redacts_subscription_secrets() {
        let message = expansion_summary("Subscription", 30,
            "https://user:secret@host/api/v1/client/subscribe?token=private-token&format=yaml", "");
        let failure = subscription_failure("Subscription",
            "download https://user:secret@host/api/v1/client/subscribe?token=private-token&format=yaml: TLS handshake timed out");
        assert!(failure.contains("subscription \"Subscription\": download failed:"));
        assert!(failure.contains("TLS handshake timed out"));
        for secret in ["user", "secret", "private-token", "format=yaml"] {
            assert!(!failure.contains(secret), "{failure}");
        }
        assert!(message.starts_with("group Subscription: 30 nodes from https://"));
        assert!(message.contains("/api/v1/client/subscribe?[REDACTED]"));
        for secret in ["user", "secret", "private-token", "format=yaml"] {
            assert!(!message.contains(secret), "{message}");
        }
    }

    #[tokio::test]
    async fn file_url_subscriptions_parse_all_fixture_formats() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-file-sub-{}", std::process::id())));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("节点 # % ?.txt");
        let source = url::Url::from_file_path(&path).unwrap();
        // The local-check fixtures deliberately use placeholder servers; give this
        // format/import test real-looking endpoints without changing those fixtures.
        let links = include_str!("../tests/fixtures/local-check/links.txt").lines().map(|line| {
            if let Some(body) = line.strip_prefix("vmess://") {
                format!("vmess://{}", STANDARD.encode(b64_str(body).unwrap().replace("127.0.0.1", "node.example.com")))
            } else {
                line.replace("127.0.0.1", "node.example.com")
            }
        }).collect::<Vec<_>>().join("\n");
        for (body, count) in [
            (links.to_string(), 8),
            (STANDARD.encode(&links), 8),
            (include_str!("../tests/fixtures/local-check/clash.yaml").replace("127.0.0.1", "node.example.com"), 2),
            (include_str!("../tests/fixtures/local-check/surge.conf").replace("127.0.0.1", "node.example.com"), 2),
        ] {
            std::fs::write(&path, &body).unwrap();
            let expected: Vec<String> = parse(&body).0.into_iter().map(|(name, _)| name).collect();
            assert_eq!(expected.len(), count);
            let mut cfg = Config::parse(&format!("[Subscription]\nLocal = policy-path={source}\n")).unwrap();
            expand(&mut cfg, Path::new("/unused"), true).await.unwrap();
            assert_eq!(cfg.subscription_nodes.iter().map(|n| n.name.clone()).collect::<Vec<_>>(), expected);
            assert_eq!(cfg.subscriptions[0].node_count, count);
            assert!(cfg.subscriptions[0].last_error.is_none());
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn ini_managed_profile_extracts_only_proxies() {
        let body = "[General]\nhttp-listen = 8080\n[Proxy]\n# comment\n; comment\n// comment\n\nDIRECT = direct\nREJECT = reject\nBad = future-protocol, h, 443\nHK = trojan, h, 443, password=p\nJP = ss, h, 8388, encrypt-method=aes-128-gcm, password=p\n[Proxy Group]\nAuto = select, HK, JP\n[Rule]\nFINAL,Auto\n";
        for prefix in ["", "#!MANAGED-CONFIG https://example.invalid/sub interval=86400\n"] {
            let text = format!("{prefix}{body}");
            for text in [text.clone(), STANDARD.encode(text)] {
                let (nodes, skipped) = parse(&text);
                assert_eq!(nodes.iter().map(|(n, _)| n.as_str()).collect::<Vec<_>>(), ["HK", "JP"]);
                assert_eq!(skipped.len(), 1);
                assert!(skipped[0].contains("unsupported proxy type"));
            }
        }
        let (nodes, skipped) = parse("#!MANAGED-CONFIG https://example.invalid\n[Rule]\nFINAL,DIRECT\n");
        assert!(nodes.is_empty() && skipped.is_empty());
    }

    #[tokio::test]
    async fn expansion_tracks_each_group_and_failed_subscription() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-sub-expand-{}", std::process::id())));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("nodes.txt"), "[Proxy]\nHK = trojan, h, 443, password=p\nJP = trojan, h, 443, password=p\n[Rule]\nFINAL,DIRECT\n").unwrap();
        let mut cfg = Config::parse("[Subscription]\nAll = policy-path=nodes.txt\nHKOnly = policy-path=nodes.txt, policy-regex-filter=HK\nMissing = policy-path=missing.txt\n").unwrap();
        expand(&mut cfg, &dir, false).await.unwrap();
        assert_eq!(cfg.subscription_nodes.len(), 3); // All has HK/JP; HKOnly exposes HK.
        assert_eq!(cfg.subscriptions.iter().map(|s| (s.group.as_str(), s.node_count)).collect::<Vec<_>>(), [("All", 2), ("HKOnly", 1), ("Missing", 0)]);
        assert_eq!(cfg.subscriptions[0].url, "nodes.txt");
        assert!(cfg.subscriptions[0].last_error.is_none());
        assert!(cfg.subscriptions[2].last_error.as_ref().unwrap().raw.contains("missing.txt"));
        std::fs::remove_dir_all(dir).unwrap();
    }

    fn assert_link_roundtrip(link: &str, expected: ProxyDef) {
        let (name, actual) = parse_link(link).unwrap_or_else(|e| panic!("{link}: {e:#}"));
        assert_eq!(name.as_deref(), Some("Test node"), "{link}");
        // ProxyDef/Layer lack PartialEq; Debug includes all their fields.
        assert_eq!(format!("{actual:?}"), format!("{expected:?}"), "{link}");
        let line = actual.to_line(name.as_deref().unwrap());
        let (back_name, back) = parse_proxy(&line).unwrap();
        assert_eq!(back_name, "Test node");
        assert_eq!(format!("{back:?}"), format!("{expected:?}"), "{line}");
    }

    /// A share link parses to exactly what the equivalent profile line does, and back.
    fn assert_link_matches_line(link: &str, line: &str) {
        let (_, expected) = parse_proxy(line).unwrap_or_else(|e| panic!("{line}: {e:#}"));
        assert_link_roundtrip(link, expected);
    }

    const WG_PRIVATE: &str = "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=";
    const WG_PUBLIC: &str = "HIgo9xNzJMWLKASShiTqIybxZ0U3wGLiUeJ1PKf8ykw=";

    #[test]
    fn wireguard_share_links_match_profile_lines() {
        let enc = |k: &str| k.replace('+', "%2B").replace('/', "%2F").replace('=', "%3D");
        let line = format!("Test node = wireguard, wg.example, 51820, private-key={WG_PRIVATE}, public-key={WG_PUBLIC}, local-address=10.7.0.2/32|fd00:7::2/128, mtu=1280, keepalive=15, reserved=1|2|3");
        assert_link_matches_line(&format!("wireguard://{}@wg.example:51820?publickey={}&address=10.7.0.2%2F32%2Cfd00%3A7%3A%3A2%2F128&mtu=1280&keepalive=15&reserved=1%2C2%2C3#Test%20node",
            enc(WG_PRIVATE), enc(WG_PUBLIC)), &line);
        // wg://, bare addresses, base64 reserved, key in the query, unencoded base64 and a full tunnel.
        assert_link_matches_line(&format!("wg://wg.example:51820?private_key={WG_PRIVATE}&peer_public_key={WG_PUBLIC}&ip=10.7.0.2,fd00:7::2&mtu=1280&persistent_keepalive=15&reserved=AQID&allowedips=0.0.0.0/0,::/0&flag=JP#Test%20node"), &line);
        let base = format!("wireguard://{}@wg.example:51820?publickey={}&address=10.7.0.2", enc(WG_PRIVATE), enc(WG_PUBLIC));
        for (extra, why) in [("&allowedips=10.0.0.0/8", "narrow allowedips"), ("&reserved=1,2", "two reserved bytes")] {
            assert!(parse_link(&format!("{base}{extra}")).is_err(), "{why}");
        }
        // A parameter the parser does not read is left off and reported.
        assert_eq!(parse_link_reporting(&format!("{base}&dns=1.1.1.1")).unwrap().2, ["dns"]);
        assert!(parse_link(&format!("wireguard://{}@wg.example:51820?address=10.7.0.2", enc(WG_PRIVATE))).is_err(), "no public key");
        assert!(parse_link(&format!("wireguard://{}@wg.example:51820?publickey={}", enc(WG_PRIVATE), enc(WG_PUBLIC))).is_err(), "no address");
    }

    #[test]
    fn ssh_share_links_match_profile_lines() {
        assert_link_matches_line("ssh://root:p%40ss@ssh.example:2222?hk=SHA256:abc#Test%20node",
            "Test node = ssh, ssh.example, 2222, username=root, password=p@ss, host-key=SHA256:abc");
        // A raw OpenSSH host key becomes its SHA256 pin.
        let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";
        let pin = russh::keys::ssh_key::PublicKey::from_openssh(key).unwrap().fingerprint(russh::keys::ssh_key::HashAlg::Sha256).to_string();
        assert_link_matches_line(&format!("ssh://root:pw@ssh.example:22?hk={}#Test%20node", key.replace(' ', "%20")),
            &format!("Test node = ssh, ssh.example, 22, username=root, password=pw, host-key={pin}"));
        assert!(parse_link("ssh://root@ssh.example:22").is_err(), "no password or key");
        assert!(parse_link("ssh://root:pw@ssh.example:22?pk=-----BEGIN").is_err(), "inline private key");
        assert!(parse_link("ssh://root:pw@ssh.example:22?hk=not-a-key").is_err(), "bad host key");
    }

    #[test]
    fn base64_subscriptions_carry_the_new_link_kinds() {
        use base64::engine::general_purpose::STANDARD;
        let enc = |k: &str| k.replace('+', "%2B").replace('/', "%2F").replace('=', "%3D");
        let links = format!("wireguard://{}@wg.example:51820?publickey={}&address=10.7.0.2#WG\nssh://u:p@ssh.example:22#SSH\nsnell://k@snell.example:443?version=4#Snell\nwireguard://broken@h:1#Bad\n",
            enc(WG_PRIVATE), enc(WG_PUBLIC));
        let (nodes, skipped) = parse(&STANDARD.encode(links));
        assert_eq!(nodes.iter().map(|(name, _)| name.as_str()).collect::<Vec<_>>(), ["WG", "SSH", "Snell"]);
        assert_eq!(skipped.len(), 1, "the broken link is reported, not dropped silently: {skipped:?}");
    }

    #[test]
    fn snell_share_links_match_profile_lines() {
        assert_link_matches_line("snell://secret@snell.example:443?version=4&obfs=http&obfs-host=www.bing.com&reuse=true#Test%20node",
            "Test node = snell, snell.example, 443, psk=secret, version=4, obfs=http, obfs-host=www.bing.com, reuse=true");
        assert_link_matches_line("snell://snell.example:443?psk=secret&v=5&udp-port=8443#Test%20node",
            "Test node = snell, snell.example, 443, psk=secret, version=5, udp-port=8443");
        assert!(parse_link("snell://snell.example:443").is_err(), "no psk");
        assert!(parse_link("snell://s@snell.example:443?version=9").is_err(), "bad version");
        assert_eq!(parse_link_reporting("snell://s@snell.example:443?cipher=x").unwrap().2, ["cipher"], "an unknown option is left off and reported");
    }

    #[test]
    fn anytls_share_links_roundtrip() {
        assert_link_roundtrip("anytls://p%40ss%3Aword%25@[::1]:443?sni=tls%2Eexample&insecure=1&alpn=h2%2Chttp%2F1.1&udp=0&tfo=1#Test%20node", ProxyDef::AnyTls {
            client_fingerprint: None,
            padding_scheme: None,
            server: "::1".into(), port: 443, password: "p@ss:word%".into(), sni: Some("tls.example".into()),
            skip_cert_verify: true, tfo: true, alpn: vec!["h2".into(), "http/1.1".into()], udp: false,
        });
        assert_link_roundtrip("anytls://secret@h:8443#Test%20node", ProxyDef::AnyTls {
            client_fingerprint: None,
            padding_scheme: None,
            server: "h".into(), port: 8443, password: "secret".into(), sni: None,
            skip_cert_verify: false, tfo: false, alpn: vec![], udp: true,
        });
        assert!(parse_link("anytls://h:443").is_err());
        assert!(parse_link("anytls://p@:443").is_err());
        let (_, def) = parse_link("anytls://a+b%2Bc@h:443").unwrap();
        assert!(matches!(def, ProxyDef::AnyTls { password, .. } if password == "a+b+c"));
        let (_, def) = parse_link("trojan://a+b@proxy.example:443").unwrap();
        assert!(matches!(def, ProxyDef::Trojan { password, .. } if password == "a+b"), "a literal + in userinfo is a password byte");
        let out = manual_nodes("proxies:\n  - {name: '#HK', type: trojan, server: h.example, port: 443, password: x}\n");
        assert!(out.nodes[0].starts_with("HK = "), "{:?}", out.nodes);
    }

    #[test]
    fn all_stream_proxy_transports_roundtrip() {
        let mut transports = vec![
            ("".to_string(), "tcp", "", None),
            ("&type=tcp".into(), "tcp", "", None),
            ("&type=ws".into(), "ws", "", Some(Layer::Ws(WsOpts { path: "/".into(), host: None, headers: vec![] }))),
            (
                "&type=ws&path=%2Fsocket&host=cdn.example".into(), "ws", "/socket",
                Some(Layer::Ws(WsOpts { path: "/socket".into(), host: Some("cdn.example".into()), headers: vec![] })),
            ),
            ("&type=grpc".into(), "grpc", "", Some(Layer::Grpc { service: String::new() })),
            ("&type=grpc&serviceName=tunnel".into(), "grpc", "tunnel", Some(Layer::Grpc { service: "tunnel".into() })),
            ("&type=xhttp".into(), "xhttp", "", Some(Layer::Xhttp(XhttpOpts::default()))),
        ];
        for net in ["xhttp", "splithttp"] {
            for mode in [XhttpMode::Auto, XhttpMode::PacketUp, XhttpMode::StreamUp, XhttpMode::StreamOne] {
                transports.push((
                    format!("&type={net}&path=%2Fupload&host=cdn.example&mode={}", mode.as_str()), net, "/upload",
                    Some(Layer::Xhttp(XhttpOpts { path: "/upload".into(), host: Some("cdn.example".into()), mode, ..Default::default() })),
                ));
            }
        }
        for (query, net, path, layer) in transports {
            for tls in [false, true] {
                let security = if tls { "tls" } else { "none" };
                let suffix = format!("?security={security}&sni=tls.example&allowInsecure=1{query}#Test%20node");
                assert_link_roundtrip(
                    &format!("vless://test-uuid@proxy.example:443{suffix}"),
                    ProxyDef::Vless {
                        server: "proxy.example".into(), port: 443, uuid: "test-uuid".into(), tls,
                        sni: Some("tls.example".into()), skip_cert_verify: true, layer: layer.clone(), reality: None, flow: None,
                    },
                );
                assert_link_roundtrip(
                    &format!("trojan://p%40ss%3Aword@proxy.example:443{suffix}"),
                    ProxyDef::Trojan {
                        server: "proxy.example".into(), port: 443, password: "p@ss:word".into(),
                        sni: Some("tls.example".into()), skip_cert_verify: true, layer: layer.clone(),
                    },
                );
                let (host, mode) = match &layer {
                    Some(Layer::Ws(w)) => (w.host.as_deref(), "none"),
                    Some(Layer::Xhttp(x)) => (x.host.as_deref(), x.mode.as_str()),
                    _ => (None, "none"),
                };
                let json = serde_json::json!({
                    "ps": "Test node", "add": "proxy.example", "port": 443, "id": "test-uuid", "aid": 0,
                    "scy": "aes-128-gcm", "tls": if tls { "tls" } else { "" }, "sni": "tls.example",
                    "allowInsecure": "true", "net": net, "path": path, "host": host, "type": mode,
                });
                assert_link_roundtrip(
                    &format!("vmess://{}", STANDARD.encode(json.to_string())),
                    ProxyDef::Vmess {
                        server: "proxy.example".into(), port: 443, uuid: "test-uuid".into(), method: "aes-128-gcm".into(),
                        tls, sni: Some("tls.example".into()), skip_cert_verify: true, layer: layer.clone(), alter_id: 0,
                    },
                );
            }
        }
    }

    #[test]
    fn shadowsocks_encodings_and_ipv6_roundtrip() {
        use base64::engine::general_purpose::{STANDARD_NO_PAD, URL_SAFE_NO_PAD};
        let expected = ProxyDef::Shadowsocks {
            server: "::1".into(), port: 8388, method: "aes-256-gcm".into(), password: "p@ss:word".into(), plugin: None,
        };
        for creds in [STANDARD.encode("aes-256-gcm:p@ss:word"), STANDARD_NO_PAD.encode("aes-256-gcm:p@ss:word"), URL_SAFE_NO_PAD.encode("aes-256-gcm:p@ss:word"), "aes-256-gcm:p%40ss%3Aword".into()] {
            assert_link_roundtrip(&format!("ss://{creds}@[::1]:8388#Test%20node"), expected.clone());
        }
        let legacy = STANDARD.encode("aes-256-gcm:p@ss:word@[::1]:8388");
        assert_link_roundtrip(&format!("SS://{legacy}#Test%20node"), expected);
    }

    #[test]
    fn hysteria2_aliases_and_options_roundtrip() {
        for scheme in ["hy2", "hysteria2"] {
            for (query, obfs, ports) in [
                ("", None, None),
                ("&obfs=none", None, None),
                ("&obfs=salamander&obfs-password=mask&mport=443%2C5000-5002", Some("mask".into()), Some("443,5000-5002".into())),
            ] {
                assert_link_roundtrip(
                    &format!("{scheme}://p%40ss@[::1]:8443/?sni=tls.example&insecure=true{query}#Test%20node"),
                    ProxyDef::Hysteria2 {
                        server: "::1".into(), port: 8443, password: "p@ss".into(), sni: Some("tls.example".into()),
                        skip_cert_verify: true, obfs, ports, hop_interval: None, up_mbps: None, down_mbps: None,
                    },
                );
            }
        }
    }

    #[test]
    fn vmess_defaults_numeric_fields_and_security_aliases() {
        for cipher in [None, Some("auto"), Some("none"), Some("zero")] {
            for insecure in [serde_json::json!({"allowInsecure": 1}), serde_json::json!({"verify_cert": "false"})] {
                let mut json = serde_json::json!({"ps": "Test node", "add": "h", "port": "80", "id": "u", "host": "cdn.example"});
                if let Some(cipher) = cipher { json["scy"] = cipher.into(); }
                for (key, value) in insecure.as_object().unwrap() { json[key] = value.clone(); }
                assert_link_roundtrip(
                    &format!("vmess://{}", STANDARD.encode(json.to_string())),
                    ProxyDef::Vmess {
                        server: "h".into(), port: 80, uuid: "u".into(), method: cipher.unwrap_or("auto").into(), tls: false,
                        sni: Some("cdn.example".into()), skip_cert_verify: true, layer: None, alter_id: 0,
                    },
                );
            }
        }
    }

    #[test]
    fn xhttp_padding_forms_and_trojan_peer_alias() {
        for (extra, padding) in [
            ("%7B%22xPaddingBytes%22%3A%2210-20%22%7D", (10, 20)),
            ("%7B%22xPaddingBytes%22%3A16%7D", (16, 16)),
            ("%7B%22xPaddingBytes%22%3A%7B%22from%22%3A10%2C%22to%22%3A20%7D%7D", (10, 20)),
        ] {
            assert_link_roundtrip(
                &format!("trojan://p@h:443?peer=tls.example&type=splithttp&extra={extra}#Test%20node"),
                ProxyDef::Trojan {
                    server: "h".into(), port: 443, password: "p".into(), sni: Some("tls.example".into()), skip_cert_verify: false,
                    layer: Some(Layer::Xhttp(XhttpOpts { padding, ..Default::default() })),
                },
            );
        }
    }

    #[test]
    fn subscription_formats_preserve_nodes_and_skip_errors() {
        use base64::engine::general_purpose::URL_SAFE_NO_PAD;
        let text = "# comment\n\ntrojan://pw@h:443\nunsupported://h:1\nSS = ss, h, 8388, encrypt-method=aes-128-gcm, password=p\nvless://u@h:80#\n";
        let expected = parse(text);
        assert_eq!(expected.0.iter().map(|(name, _)| name.as_str()).collect::<Vec<_>>(), ["node 1", "SS", "node 3"]);
        assert_eq!(expected.1, ["unsupported:// not supported"]);
        for encoded in [STANDARD.encode(text), URL_SAFE_NO_PAD.encode(text)] {
            let wrapped = format!(" {}\n{} \n", &encoded[..20], &encoded[20..]);
            let actual = parse(&wrapped);
            assert_eq!(format!("{actual:?}"), format!("{expected:?}"));
        }
        let yaml = "proxies:\n  - {name: YAML, type: trojan, server: h, port: 443, password: p}\n";
        assert_eq!(format!("{:?}", parse(yaml)), format!("{:?}", crate::yaml_nodes::parse(yaml).unwrap()));
        let (nodes, skipped) = parse("proxies: [");
        assert!(nodes.is_empty());
        assert_eq!(skipped.len(), 1);
        assert!(skipped[0].contains("YAML"));
        assert!(parse("").0.is_empty());
    }

    #[test]
    fn malformed_links_are_rejected() {
        for (link, reason) in [
            ("not a link", "not a link"),
            ("unsupported-protocol://h:1", "not supported"),
            ("ss://not-base64", "bad ss link"),
            ("ss://method@h:1", "bad ss credentials"),
            ("ss://aes-128-gcm:p@h:1?plugin=kcptun", "ss plugin \"kcptun\" not supported"),
            ("vless://h:443", "vless link without uuid"),
            ("trojan://h:443", "trojan link without password"),
            ("hy2://h:443", "hysteria2 link without password"),
            ("trojan://p@h", "missing port"),
            ("trojan://p@[::1:443", "bad host"),
            ("trojan://p@h:65536", "bad port"),
            ("vless://u@h:443?type=kcp", "transport"),
            ("trojan://p@h:443?type=xhttp&mode=unknown", "unknown xhttp mode"),
            ("vless://u@h:443?flow=unsupported", "VLESS flow"),
            ("vless://u@h:443?security=reality", "REALITY link without pbk"),
            ("hy2://p@h:443?obfs=salamander", "salamander without obfs-password"),
            ("hy2://p@h:443?obfs=unknown", "hysteria2 obfs"),
            ("hy2://p@h:443?mport=5-3", "bad port range"),
            ("vmess://!", "bad vmess base64"),
        ] {
            let err = parse_link(link).unwrap_err();
            assert!(format!("{err:#}").contains(reason), "{link}: {err:#}");
        }
        for (json, reason) in [
            (r#"{"add":"h","port":443,"aid":1}"#, "vmess link without id"),
            (r#"{"port":443,"id":"u"}"#, "without address"),
            (r#"{"add":"h","id":"u"}"#, "without port"),
            (r#"{"add":"h","port":443}"#, "without id"),
            (r#"{"add":"h","port":443,"id":"u","net":"kcp"}"#, "transport"),
        ] {
            let err = parse_link(&format!("vmess://{}", STANDARD.encode(json))).unwrap_err();
            assert!(format!("{err:#}").contains(reason), "{json}: {err:#}");
        }
    }

    #[test]
    fn base64_alphabets_padding_whitespace_and_invalid_data() {
        use base64::engine::general_purpose::{STANDARD_NO_PAD, URL_SAFE, URL_SAFE_NO_PAD};
        // These bytes exercise both alphabet-specific characters (+/ and -_).
        let bytes = [0xfb, 0xff];
        for encoded in [STANDARD.encode(bytes), STANDARD_NO_PAD.encode(bytes), URL_SAFE.encode(bytes), URL_SAFE_NO_PAD.encode(bytes)] {
            let wrapped = format!(" \t{}\n{}\r\n", &encoded[..1], &encoded[1..]);
            assert_eq!(b64(&wrapped), Some(bytes.to_vec()));
            assert_eq!(b64_str(&wrapped), None, "decoded bytes are not UTF-8");
        }
        assert_eq!(b64_str(&STANDARD.encode("節點")), Some("節點".into()));
        for invalid in ["!", "a", "a=b", "%%%%"] {
            assert_eq!(b64(invalid), None, "{invalid}");
        }
        for text in ["", " \n\t", "not base64!"] {
            let (nodes, skipped) = parse(text);
            assert!(nodes.is_empty() && skipped.is_empty(), "{text:?}");
        }
    }

    #[test]
    fn link_components_decode_ipv6_credentials_names_and_queries() {
        let link = split_link("p%40ss%3Aword@[2001:db8::1]:65535/?SNI=old&SnI=tls.example&path=%2Fa%3Fb%3Dc&ignored#Test%20node").unwrap();
        assert_eq!(link.user.as_deref(), Some("p@ss:word"));
        assert_eq!((link.host.as_str(), link.port), ("2001:db8::1", 65535));
        assert_eq!(link.name.as_deref(), Some("Test node"));
        assert_eq!(link.query.map.len(), 2);
        assert_eq!(link.query.map["sni"], "tls.example");
        assert_eq!(link.query.map["path"], "/a?b=c");
        for suffix in ["", "#"] {
            let link = split_link(&format!("h:1{suffix}")).unwrap();
            assert!(link.user.is_none() && link.name.is_none() && link.query.map.is_empty());
        }
    }

    #[test]
    fn security_flags_and_empty_optional_values() {
        for (flag, expected) in [("1", true), ("true", true), ("0", false), ("false", false), ("", false)] {
            let (_, def) = parse_link(&format!("VLESS://u@h:443?security=tls&allowInsecure={flag}&sni=&flow=&type=ws&host=")).unwrap();
            assert!(matches!(def, ProxyDef::Vless {
                tls: true, skip_cert_verify, sni: None, flow: None,
                layer: Some(Layer::Ws(WsOpts { host: None, .. })), ..
            } if skip_cert_verify == expected), "{flag}");
            let (_, def) = parse_link(&format!("TROJAN://p@h:443?allowInsecure={flag}")).unwrap();
            assert!(matches!(def, ProxyDef::Trojan { skip_cert_verify, sni: None, layer: None, .. } if skip_cert_verify == expected));
            let (_, def) = parse_link(&format!("HY2://p@h:443?insecure={flag}&sni=&mport=&obfs=")).unwrap();
            assert!(matches!(def, ProxyDef::Hysteria2 {
                skip_cert_verify, sni: None, obfs: None, ports: None, hop_interval: None, ..
            } if skip_cert_verify == expected));
        }
    }

    #[test]
    fn malformed_vmess_fields_and_json_are_rejected() {
        for json in ["not JSON", "null", "[]", "{}",
            r#"{"add":"h","port":-1,"id":"u"}"#,
            r#"{"add":"h","port":65536,"id":"u"}"#,
            r#"{"add":"h","port":"bad","id":"u"}"#,
            r#"{"add":"","port":443,"id":"u"}"#,
            r#"{"add":"h","port":443,"id":""}"#,
            r#"{"add":"h","port":443,"id":"u","net":"xhttp","type":"bad"}"#,
        ] {
            assert!(parse_link(&format!("vmess://{}", STANDARD.encode(json))).is_err(), "{json}");
        }
    }

    #[test]
    fn reality_requires_valid_key_short_id_and_sni() {
        let key = "9I6Pn-IkB7bhN8WjQWdKJhwFS7VS9qGcApt5SmR43G4";
        for (query, reason) in [
            ("pbk=YQ&sni=www.example.com".into(), "must be 32 bytes"),
            (format!("pbk={key}"), "needs sni"),
            (format!("pbk={key}&sni=www.example.com&sid=a"), "even length"),
            (format!("pbk={key}&sni=www.example.com&sid=001122334455667788"), "even length"),
            (format!("pbk={key}&sni=www.example.com&sid=zz"), "bad REALITY short id"),
        ] {
            let err = parse_link(&format!("vless://u@h:443?security=reality&{query}")).unwrap_err();
            assert!(format!("{err:#}").contains(reason), "{query}: {err:#}");
        }
        assert_link_roundtrip(
            &format!("vless://u@h:443?security=reality&pbk={key}&sni=www.example.com#Test%20node"),
            ProxyDef::Vless {
                server: "h".into(), port: 443, uuid: "u".into(), tls: false,
                sni: Some("www.example.com".into()), skip_cert_verify: false, layer: None, flow: None,
                reality: Some(crate::config::RealityDef { public_key: key.into(), short_id: String::new() }),
            },
        );
    }

    #[test]
    fn xhttp_padding_defaults_and_invalid_scalar_ranges() {
        for extra in ["not-json", "{}", r#"{"xPaddingBytes":null}"#] {
            let (_, def) = parse_link(&format!("trojan://p@h:443?type=xhttp&extra={extra}")).unwrap();
            assert!(matches!(def, ProxyDef::Trojan { layer: Some(Layer::Xhttp(x)), .. } if x == XhttpOpts::default()));
        }
        for extra in [r#"{"xPaddingBytes":"20-10"}"#, r#"{"xPaddingBytes":-1}"#, r#"{"xPaddingBytes":4294967296}"#] {
            assert!(parse_link(&format!("vless://u@h:443?type=xhttp&extra={extra}")).is_err(), "{extra}");
        }
    }

    /// Every link parameter the parser does not read is reported, by name only; an empty or
    /// `none` value says nothing and is not. The node is used either way.
    #[test]
    fn link_parameters_that_are_not_read_are_reported() {
        let (_, def, ignored) = parse_link_reporting("vless://11111111-1111-1111-1111-111111111111@h:443?security=tls&sni=a.example&fp=chrome&spx=%2F&headerType=none&encryption=none&type=tcp#N").unwrap();
        assert!(matches!(def, ProxyDef::Vless { tls: true, .. }));
        assert_eq!(ignored, ["fp", "spx"]);
        let json = serde_json::json!({"v": "2", "ps": "N", "add": "h", "port": "443", "id": "11111111-1111-1111-1111-111111111111",
            "aid": "auto", "net": "tcp", "type": "none", "tls": "", "fp": "chrome", "alpn": "h2"});
        let (_, _, ignored) = parse_link_reporting(&format!("vmess://{}", STANDARD.encode(json.to_string()))).unwrap();
        assert_eq!(ignored, ["aid", "alpn", "fp"], "a non-numeric alterId is left at 0 and reported");
        let (_, _, ignored) = parse_link_reporting("trojan://p@h:443?sni=a.example&allowInsecure=0&ed=2048#N").unwrap();
        assert_eq!(ignored, ["ed"]);
        let (_, _, ignored) = crate::config::parse_subscription_proxy("N = trojan, h, 443, password=p, sni=a.example, future-option=1").unwrap();
        assert_eq!(ignored, ["future-option"], "a [Proxy] line's unknown parameter is left off and reported");
    }

    #[test]
    fn invalid_nodes_do_not_hide_neighbors_or_consume_generated_names() {
        let text = "trojan://p@first:443\nss://!\nvless://h:443\nvmess://!\nhy2://p@h:443?mport=0\nBad = trojan, h, 443\ntrojan://p@last:443";
        let (nodes, skipped) = parse(text);
        assert_eq!(nodes.iter().map(|(name, _)| name.as_str()).collect::<Vec<_>>(), ["node 1", "node 2"]);
        assert_eq!(skipped.len(), 5);
        assert!(matches!(&nodes[0].1, ProxyDef::Trojan { server, .. } if server == "first"));
        assert!(matches!(&nodes[1].1, ProxyDef::Trojan { server, .. } if server == "last"));
    }

    #[test]
    fn legacy_shadowsocks_base64_can_contain_slashes() {
        let encoded = STANDARD.encode("aes-128-gcm:pa?@h:8388");
        assert!(encoded.contains('/'));
        assert_link_roundtrip(
            &format!("ss://{encoded}#Test%20node"),
            ProxyDef::Shadowsocks { server: "h".into(), port: 8388, method: "aes-128-gcm".into(), password: "pa?".into(), plugin: None },
        );
    }

    #[test]
    fn xhttp_object_padding_rejects_reversed_and_overflowing_ranges() {
        for extra in [r#"{"xPaddingBytes":{"from":20,"to":10}}"#, r#"{"xPaddingBytes":{"from":4294967296,"to":4294967297}}"#] {
            assert!(parse_link(&format!("vless://u@h:443?type=xhttp&extra={extra}")).is_err(), "invalid padding accepted: {extra}");
        }
    }

    #[test]
    fn to_line_roundtrips() {
        let text = format!(
            "ss://{}@1.2.3.4:8388#A\nvmess://{}\ntrojan://pw@t.example:443?sni=t.example&type=ws&path=%2Fws&host=cdn.example#T\n\
             ss://{ss}@1.2.3.4:8388/?plugin=obfs-local%3Bobfs%3Dtls%3Bobfs-host%3Dbing.com#O\n\
             ss://{ss}@1.2.3.4:443?plugin=v2ray-plugin%3Btls%3Bhost%3Dv.example%3Bpath%3D%2Fws#P\n\
             vless://b831381d-6324-4d53-ad4f-8cda48b30811@u.example:80?type=httpupgrade&path=%2Fup&host=h.example#U\n",
            STANDARD.encode("aes-256-gcm:pw"),
            STANDARD.encode(r#"{"ps":"V","add":"v.example","port":443,"id":"b831381d-6324-4d53-ad4f-8cda48b30811","aid":64,"net":"ws","path":"/r","tls":"tls"}"#),
            ss = STANDARD.encode("aes-256-gcm:pw"),
        );
        let (nodes, skipped) = parse(&text);
        assert!(skipped.is_empty(), "{skipped:?}");
        assert_eq!(nodes.len(), 6);
        assert!(matches!(&nodes[1].1, ProxyDef::Vmess { alter_id: 64, .. }));
        assert!(matches!(&nodes[3].1, ProxyDef::Shadowsocks { plugin: Some(crate::proxy::obfs::SsPlugin::Obfs { tls: true, .. }), .. }));
        assert!(matches!(&nodes[4].1, ProxyDef::Shadowsocks { plugin: Some(crate::proxy::obfs::SsPlugin::V2ray { tls: true, .. }), .. }));
        assert!(matches!(&nodes[5].1, ProxyDef::Vless { layer: Some(Layer::HttpUpgrade(w)), .. } if w.path == "/up"));
        // TCP with HTTP camouflage, as v2rayN writes it in vmess and vless links.
        let vmess = format!("vmess://{}", base64::engine::general_purpose::STANDARD.encode(r#"{"v":"2","ps":"H","add":"proxy.test","port":"80","id":"11111111-1111-1111-1111-111111111111","aid":"0","net":"tcp","type":"http","host":"cdn.test","path":"/video"}"#));
        let (_, def) = parse_link(&vmess).unwrap();
        assert!(matches!(def.underlying(), ProxyDef::Vmess { layer: Some(Layer::HttpHeader(o)), .. } if o.path == "/video" && o.host.as_deref() == Some("cdn.test")));
        let (_, def) = parse_link("vless://11111111-1111-1111-1111-111111111111@proxy.test:80?type=tcp&headerType=http&host=cdn.test&path=%2Fv#V").unwrap();
        assert!(matches!(def.underlying(), ProxyDef::Vless { layer: Some(Layer::HttpHeader(o)), .. } if o.path == "/v"));
        for (name, def) in nodes {
            let line = def.to_line(&name);
            let (back_name, back) = parse_proxy(&line).unwrap();
            assert_eq!((back_name, format!("{back:?}")), (name, format!("{def:?}")), "{line}");
        }
    }

    #[test]
    fn hy2_port_hopping() {
        for (link, spec) in [
            ("hy2://pw@h.example:20000-50000/?sni=h.example#A", "20000-50000"),
            ("hysteria2://pw@[2001:db8::1]:443,8443,20000-30000?obfs=salamander&obfs-password=o#B", "443,8443,20000-30000"),
            ("hy2://pw@h.example:443/?mport=1000-2000#C", "1000-2000"),
        ] {
            let (nodes, skipped) = parse(link);
            assert!(skipped.is_empty(), "{skipped:?}");
            let def = &nodes[0].1;
            assert!(matches!(def, ProxyDef::Hysteria2 { ports: Some(p), .. } if p == spec), "{def:?}");
            let back = parse_proxy(&def.to_line("X")).unwrap().1;
            assert_eq!(format!("{back:?}"), format!("{def:?}"));
        }
        assert!(matches!(&parse("hy2://pw@h.example:8443#D").0[0].1, ProxyDef::Hysteria2 { ports: None, .. }));
        assert!(!parse("hy2://pw@h.example:5-3#E").1.is_empty());
        let (_, def) = parse_proxy("H = hysteria2, h.example, 443, password=x, port-hopping=\"443;5000-6000\", port-hopping-interval=10").unwrap();
        assert!(matches!(def, ProxyDef::Hysteria2 { ports: Some(p), hop_interval: Some(10), .. } if p == "443,5000-6000"));
    }

    #[test]
    fn links() {
        let ss = format!("ss://{}@1.2.3.4:8388#HK%201", STANDARD.encode("aes-256-gcm:pw"));
        let legacy = format!("ss://{}#Legacy", STANDARD.encode("chacha20-ietf-poly1305:p@ss@5.6.7.8:443"));
        let vmess_json = r#"{"v":"2","ps":"JP","add":"jp.example","port":"443","id":"b831381d-6324-4d53-ad4f-8cda48b30811","aid":"0","net":"ws","path":"/ray","host":"cdn.example","tls":"tls"}"#;
        let vmess = format!("vmess://{}", STANDARD.encode(vmess_json));
        let text = format!(
            "{ss}\n{legacy}\n{vmess}\n\
             vless://b831381d-6324-4d53-ad4f-8cda48b30811@v.example:443?security=tls&sni=v.example&type=ws&path=%2Fws#US\n\
             trojan://secret@t.example:443?sni=t.example&allowInsecure=1#TJ\n\
             hy2://hpw@h.example:8443/?sni=h.example&insecure=1#HY\n\
             vless://b831381d-6324-4d53-ad4f-8cda48b30811@r.example:443?security=reality&pbk=x#Reality\n\
             SG = ss, sg.example, 8388, encrypt-method=aes-128-gcm, password=x\n"
        );
        let (nodes, skipped) = parse(&STANDARD.encode(&text));
        let names: Vec<&str> = nodes.iter().map(|(n, _)| n.as_str()).collect();
        assert_eq!(names, ["HK 1", "Legacy", "JP", "US", "TJ", "HY", "SG"]);
        assert_eq!(skipped, ["bad REALITY public key"]);
        let good = "vless://b831381d-6324-4d53-ad4f-8cda48b30811@r.example:443?security=reality&pbk=3iNj5NZvYtWSt7Wf18PGYraEqvZ_tiA6Z3hD92XCOnE&sid=0123abcd&sni=www.microsoft.com#R";
        let (reality_nodes, reality_skipped) = parse(good);
        assert!(reality_skipped.is_empty(), "{reality_skipped:?}");
        match &reality_nodes[0].1 {
            ProxyDef::Vless { reality: Some(r), sni: Some(sni), tls: false, .. } => {
                assert_eq!((r.short_id.as_str(), sni.as_str()), ("0123abcd", "www.microsoft.com"));
                let line = reality_nodes[0].1.to_line("R");
                let back = crate::config::parse_proxy(&line).unwrap().1;
                assert_eq!(format!("{back:?}"), format!("{:?}", reality_nodes[0].1), "{line}");
            }
            other => panic!("{other:?}"),
        }
        for flow in ["xtls-rprx-vision", "xtls-rprx-vision-udp443"] {
            let (n, skipped) = parse(&format!("{}&flow={flow}", good.replace("#R", "")));
            assert!(skipped.is_empty(), "{skipped:?}");
            assert!(matches!(&n[0].1, ProxyDef::Vless { flow: Some(f), .. } if f == flow));
            let back = crate::config::parse_proxy(&n[0].1.to_line("V")).unwrap().1;
            assert_eq!(format!("{back:?}"), format!("{:?}", n[0].1));
        }
        let (_, splice) = parse(&format!("{}&flow=xtls-rprx-splice", good.replace("#R", "")));
        assert_eq!(splice, ["VLESS flow \"xtls-rprx-splice\" not supported"]);
        let (_, bad_skipped) = parse("vless://b831381d-6324-4d53-ad4f-8cda48b30811@r.example:443?security=reality&pbk=x&sni=a.com#Bad");
        assert_eq!(bad_skipped, ["bad REALITY public key"]);
        assert!(matches!(&nodes[1].1, ProxyDef::Shadowsocks { password, port: 443, .. } if password == "p@ss"));
        match &nodes[2].1 {
            ProxyDef::Vmess { tls: true, layer: Some(Layer::Ws(ws)), sni: Some(sni), .. } => {
                assert_eq!((ws.path.as_str(), ws.host.as_deref(), sni.as_str()), ("/ray", Some("cdn.example"), "cdn.example"))
            }
            other => panic!("{other:?}"),
        }
        assert!(matches!(&nodes[3].1, ProxyDef::Vless { tls: true, layer: Some(Layer::Ws(w)), .. } if w.path == "/ws"));
        assert!(matches!(&nodes[4].1, ProxyDef::Trojan { skip_cert_verify: true, .. }));
        assert!(matches!(&nodes[5].1, ProxyDef::Hysteria2 { port: 8443, skip_cert_verify: true, .. }));
    }

    #[test]
    fn xhttp_link() {
        let link = "vless://b831381d-6324-4d53-ad4f-8cda48b30811@x.example:443?security=tls&sni=x.example&type=xhttp&path=%2Fxh&host=cdn.example&mode=stream-up&extra=%7B%22xPaddingBytes%22%3A%2210-20%22%7D#XH";
        let (nodes, skipped) = parse(link);
        assert!(skipped.is_empty(), "{skipped:?}");
        match &nodes[0].1 {
            ProxyDef::Vless { layer: Some(Layer::Xhttp(x)), .. } => {
                assert_eq!((x.path.as_str(), x.host.as_deref(), x.mode, x.padding), ("/xh", Some("cdn.example"), XhttpMode::StreamUp, (10, 20)))
            }
            other => panic!("{other:?}"),
        }
    }

}

