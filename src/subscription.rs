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
    let key = if !key.is_empty() && key.len() <= 48 && key.bytes().all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.')) {
        key
    } else {
        "other"
    };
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
    if joined.contains('"') || crate::util::NameFilter::new(&joined).is_err() {
        return Err("group-filter:unsupported-regex".into());
    }
    Ok(Some(joined))
}

/// One Clash group, or the report key explaining why it cannot be converted
/// without changing which nodes it may use. The list holds degraded options.
fn parse_yaml_group(item: &serde_norway::Value, sources: &GroupSources) -> std::result::Result<(GroupDef, Vec<String>), String> {
    let invalid = || "group:invalid".to_string();
    let value = |key| item.get(key).and_then(serde_norway::Value::as_str);
    let name = value("name").ok_or_else(invalid)?;
    let kind = value("type").ok_or_else(invalid)?;
    if !GROUP_TYPES.contains(&kind) {
        return Err(issue_key("group-type", kind));
    }
    let mut degraded = Vec::new();
    for (key, option) in item.as_mapping().ok_or_else(invalid)? {
        let key = key.as_str().ok_or_else(invalid)?;
        let inactive =
            matches!(option, serde_norway::Value::Bool(false) | serde_norway::Value::Null) || option.as_str() == Some("") || option.as_i64() == Some(0);
        match key {
            "name"
            | "type"
            | "proxies"
            | "url"
            | "interval"
            | "tolerance"
            | "latency-metric"
            | "policy-priority"
            | "strategy"
            | "default-selected"
            | "use"
            | "filter"
            | "exclude-filter"
            | "exclude-type"
            | "sluice-region"
            | "sluice-exclude-regions"
            | "sluice-exclude-region-filter"
            | "include-all"
            | "include-all-proxies"
            | "include-all-providers" => {}
            key if GROUP_COSMETIC.contains(&key) => {}
            key if GROUP_DEGRADABLE.contains(&key) => degraded.push(issue_key("group-degraded", key)),
            // An empty group already rejects; another fallback is approximated the same way.
            "empty-fallback" => {
                if option.as_str() != Some("REJECT") {
                    degraded.push("group-degraded:empty-fallback".into())
                }
            }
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
        if let Some(inline) = &sources.inline {
            wanted.push(inline.clone());
            group.sources_by_name.push(inline.clone());
        }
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
    for source in wanted {
        if !group.sources.contains(&source) {
            group.sources.push(source);
        }
    }
    if group.options.is_empty() && group.sources.is_empty() {
        return Err("group:empty".into());
    }
    if let Some(filter) = item.get("filter") {
        group.node_filter = clash_patterns(filter)?;
    }
    if let Some(filter) = item.get("exclude-filter") {
        group.node_exclude_filter = clash_patterns(filter)?;
    }
    // Sluice templates mark region groups, so a node's confirmed exit decides its region.
    if let Some(region) = item.get("sluice-region") {
        let region = region
            .as_str()
            .map(str::to_ascii_uppercase)
            .filter(|r| r == "OTHER" || (r.len() == 2 && r.bytes().all(|b| b.is_ascii_alphabetic())))
            .ok_or("group-option:sluice-region")?;
        group.node_region = Some(region);
    }
    if let Some(regions) = item.get("sluice-exclude-regions") {
        group.node_exclude_regions = regions
            .as_sequence()
            .ok_or("group-option:sluice-exclude-regions")?
            .iter()
            .map(|r| {
                r.as_str()
                    .map(str::to_ascii_uppercase)
                    .filter(|r| r.len() == 2 && r.bytes().all(|b| b.is_ascii_alphabetic()))
                    .ok_or("group-option:sluice-exclude-regions")
            })
            .collect::<std::result::Result<_, _>>()?;
    }
    if let Some(filter) = item.get("sluice-exclude-region-filter") {
        group.node_exclude_region_filter = clash_patterns(filter)?;
    }
    if group.node_exclude_regions.is_empty() != group.node_exclude_region_filter.is_none() {
        return Err("group-option:sluice-exclude-regions".into());
    }
    if let Some(types) = item.get("exclude-type") {
        let types: Vec<_> =
            types.as_str().ok_or("group-option:exclude-type")?.split('|').map(str::trim).filter(|t| !t.is_empty()).map(str::to_ascii_lowercase).collect();
        if types.iter().any(|t| !t.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')) {
            return Err("group-option:exclude-type".into());
        }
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
    if let Some(url) = value("url") {
        group.url = url.into();
    }
    if let Some(interval) = item.get("interval").and_then(serde_norway::Value::as_u64) {
        group.interval_secs = interval.max(10);
    }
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
    let text = if text.contains("proxy-groups:") || text.contains("[Proxy Group]") { text } else { decoded.as_deref().unwrap_or(text) };
    let mut groups = Vec::new();
    let mut issues = Vec::new();
    if text.lines().any(|l| l.starts_with("proxy-groups:")) {
        let document = crate::yaml_nodes::load(text)?;
        let items = document
            .get("proxy-groups")
            .and_then(serde_norway::Value::as_sequence)
            .ok_or_else(|| anyhow!("subscription {source:?}: proxy-groups must be a list"))?;
        // A node with `dialer-proxy` is used through a relay of the same name.
        let declared: HashSet<&str> = items.iter().filter_map(|i| i.get("name").and_then(serde_norway::Value::as_str)).collect();
        for (node, dialer) in crate::yaml_nodes::dialer_chains(&document) {
            if declared.contains(node.as_str()) {
                issues.push("node:dialer-name-taken".into());
                continue;
            }
            let mut relay = crate::config::parse_group("Chain = relay, REJECT").expect("relay group");
            relay.name = node.clone();
            relay.options = vec![dialer, node_reference(source, &node)];
            groups.push(relay);
        }
        for item in items {
            match parse_yaml_group(item, sources) {
                Ok((group, degraded)) => {
                    groups.push(group);
                    issues.extend(degraded);
                }
                Err(key) => {
                    warn!("subscription {source:?}: group {:?} skipped ({key})", item.get("name").and_then(serde_norway::Value::as_str).unwrap_or_default());
                    issues.push(key);
                }
            }
        }
    } else {
        let mut section = "";
        for line in text.lines().map(str::trim) {
            if line.starts_with('[') && line.ends_with(']') {
                section = line;
                continue;
            }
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
        let keep = if !names.insert(group.name.clone()) {
            issues.push("group:duplicate-name".into());
            false
        } else if group.policy_path.is_some() {
            issues.push("group:nested-source".into());
            false
        } else {
            true
        };
        if !keep {
            warn!("subscription {source:?}: group {:?} skipped", group.name);
        }
        keep
    });
    Ok((groups, issues))
}

pub(crate) fn import_group_defs(cfg: &mut Config, source: &str, groups: Vec<GroupDef>) -> Result<()> {
    let mut names = HashSet::new();
    for group in &groups {
        if !names.insert(group.name.clone()) {
            bail!("subscription {source:?}: duplicate group {:?}", group.name);
        }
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
        if groups.len() == before {
            break;
        }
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
        group.options = group
            .options
            .iter()
            .filter_map(|name| {
                if matches!(name.as_str(), "DIRECT" | "REJECT") {
                    Some(name.clone())
                } else if names.contains(name) {
                    Some(group_reference(source, name))
                } else if nodes.contains(name) {
                    Some(node_reference(source, name))
                }
                // The node inside its own dialer relay is named exactly.
                else if node_ids.contains(name) {
                    Some(name.clone())
                } else {
                    warn!("subscription {source:?}: unavailable member {name:?} skipped");
                    None
                }
            })
            .collect();
        if let crate::config::GroupKind::Subnet { default, entries } = &mut group.kind {
            let remap = |name: &str| -> Result<String> {
                if matches!(name, "DIRECT" | "REJECT") {
                    Ok(name.to_string())
                } else if names.contains(name) {
                    Ok(group_reference(source, name))
                } else if nodes.contains(name) {
                    Ok(node_reference(source, name))
                } else {
                    bail!("subscription subnet group has unavailable policy {name:?}");
                }
            };
            *default = remap(default)?;
            for (_, policy) in entries {
                *policy = remap(policy)?;
            }
        }
        if group.options.is_empty() && group.sources.is_empty() {
            group.options.push("REJECT".into());
        }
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
        let map = query.split('&').filter_map(|kv| kv.split_once('=')).map(|(k, v)| (k.to_ascii_lowercase(), percent_decode(v))).collect();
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
        let mut keys: Vec<String> = self
            .map
            .iter()
            .filter(|(key, value)| !read.contains(key.as_str()) && !value.is_empty() && !value.eq_ignore_ascii_case("none"))
            .map(|(key, _)| key.clone())
            .collect();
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
    if hosts.iter().any(|h| h.contains(['|', '"'])) {
        bail!("h2 host contains | or \"");
    }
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
            if q.map.get("mode").is_some_and(|m| m.eq_ignore_ascii_case("gun")) {
                q.get("mode");
            }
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
                    let get = |k: &str| o.get(k).and_then(|v| v.as_u64()).ok_or_else(|| anyhow!("xhttp padding {k} must be an unsigned integer"));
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
    let expanded = if sip002 {
        main.trim_end_matches('/').to_string()
    } else {
        b64_str(main).or_else(|| main.strip_suffix('/').and_then(b64_str)).ok_or_else(|| anyhow!("bad ss link"))?
    };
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
        }
    };
    let layer = match field("net").as_deref() {
        // v2rayN writes TCP with HTTP camouflage as `net: tcp, type: http`.
        None | Some("tcp") if field("type").as_deref() == Some("http") => Some(Layer::HttpHeader(WsOpts {
            path: field("path").and_then(|p| p.split(',').next().map(str::to_string)).filter(|p| !p.is_empty()).unwrap_or_else(|| "/".into()),
            host: field("host").and_then(|h| h.split(',').next().map(str::to_string)).filter(|h| !h.is_empty()),
            headers: Vec::new(),
        })),
        None | Some("tcp") => None,
        Some("ws") => Some(Layer::Ws(WsOpts { path: field("path").unwrap_or_else(|| "/".into()), host: field("host"), headers: Vec::new() })),
        Some("httpupgrade") => Some(Layer::HttpUpgrade(WsOpts { path: field("path").unwrap_or_else(|| "/".into()), host: field("host"), headers: Vec::new() })),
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
        skip_cert_verify: field("allowInsecure").is_some_and(|v| v == "1" || v == "true") || field("verify_cert").is_some_and(|v| v == "false"),
        layer,
        server,
        alter_id: field("aid").and_then(|a| a.parse().ok()).unwrap_or(0),
    };
    let name = field("ps");
    // An alterId that is not a number is left at 0.
    let bad_aid = field("aid").is_some_and(|a| a.parse::<u16>().is_err());
    let read = read.borrow().clone();
    let mut unread: Vec<String> = json
        .as_object()
        .into_iter()
        .flatten()
        .filter(|(key, value)| {
            !read.contains(key.as_str())
                && !matches!(value, serde_json::Value::Null)
                && value.as_str().is_none_or(|v| !v.is_empty() && !v.eq_ignore_ascii_case("none"))
        })
        .map(|(key, _)| key.clone())
        .collect();
    if bad_aid {
        unread.push("aid".into());
    }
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
    if l.host.is_empty() {
        bail!("anytls link without host");
    }
    let q = &l.query;
    let def = ProxyDef::AnyTls {
        server: l.host,
        port: l.port,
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
    if address.contains('/') {
        bail!("proxy links cannot contain a URL path");
    }
    let port = if scheme == "https" {
        443
    } else if scheme.starts_with("socks") {
        1080
    } else {
        80
    };
    let target = crate::util::Target::parse_authority(address, port)?;
    let (username, password) = match user {
        Some(value) => {
            let (user, password) = if let Some((user, password)) = value.split_once(':') {
                (crate::api::uri_decode(user), crate::api::uri_decode(password))
            } else if scheme.starts_with("socks") {
                let decoded = b64_str(value).ok_or_else(|| anyhow!("SOCKS5 credentials need username:password"))?;
                let (user, password) = decoded.split_once(':').ok_or_else(|| anyhow!("SOCKS5 credentials need username:password"))?;
                (user.to_string(), password.to_string())
            } else {
                (crate::api::uri_decode(value), String::new())
            };
            (Some(user), Some(password))
        }
        None => (None, None),
    };
    let query = Query::parse(query);
    let tls = scheme == "https" || scheme == "socks5-tls" || truthy(query.get("tls"));
    let sni = query.get("sni").or_else(|| query.get("peer")).cloned();
    let skip_cert_verify = truthy(query.get("insecure")) || truthy(query.get("allowinsecure"));
    let server = target.host_str();
    let port = target.port;
    let proxy = if scheme.starts_with("socks") {
        ProxyDef::Socks5 { server, port, username, password, tls, sni, skip_cert_verify }
    } else {
        ProxyDef::HttpConnect { server, port, username, password, tls, sni, skip_cert_verify }
    };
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
            let (uuid, password) = link
                .user
                .as_deref()
                .ok_or_else(|| anyhow!("TUIC link requires userinfo"))?
                .split_once(':')
                .ok_or_else(|| anyhow!("TUIC v5 link requires uuid:password"))?;
            params.insert("uuid".into(), uuid.into());
            params.insert("password".into(), password.into());
            for (key, value) in link.query.pairs() {
                // Panels and mihomo write these with `_` (`udp_relay_mode`) as often as with `-`.
                let target = match key.replace('_', "-").as_str() {
                    name @ ("sni" | "udp-relay-mode" | "disable-sni" | "heartbeat-interval" | "request-timeout") => name.to_string(),
                    "congestion-control" | "congestion-controller" => "congestion-controller".into(),
                    "allow-insecure" | "insecure" => "skip-cert-verify".into(),
                    "alpn" => {
                        link.query.get(&key);
                        params.insert("alpn".into(), value.split(',').collect::<Vec<_>>().join("|"));
                        continue;
                    }
                    _ => continue,
                };
                link.query.get(&key);
                params.insert(target, value);
            }
            let unread = link.query.unread();
            Ok((link.name, ProxyDef::Tuic(crate::proxy::tuic::Tuic::parse(link.host, link.port, &mut params)?), unread))
        }
        "juicity" => {
            let link = split_link(body)?;
            let mut params = std::collections::HashMap::new();
            let (uuid, password) = link
                .user
                .as_deref()
                .ok_or_else(|| anyhow!("juicity link requires uuid:password"))?
                .split_once(':')
                .ok_or_else(|| anyhow!("juicity link requires uuid:password"))?;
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
        }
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
    for key in ["flag", "remarks", "udp"] {
        query.remove(key);
    }
}

/// `wireguard://<private key>@host:port?publickey=…&address=10.0.0.2/32,fd00::2/128` as written
/// by v2rayN, Hiddify and sing-box share links (also `wg://`).
fn parse_wireguard(body: &str) -> Result<LinkNode> {
    let mut l = split_link(body)?;
    let q = &mut l.query;
    drop_cosmetic(q);
    let mut params = HashMap::new();
    let private = l
        .user
        .take()
        .filter(|k| !k.is_empty())
        .or_else(|| take_any(q, &["privatekey", "private_key", "private-key", "secretkey"]))
        .ok_or_else(|| anyhow!("WireGuard link needs the private key"))?;
    params.insert("private-key".into(), private.replace(' ', "+"));
    let public = take_any(q, &["publickey", "public_key", "public-key", "peer_public_key", "peerpublickey", "pubkey"])
        .ok_or_else(|| anyhow!("WireGuard link needs publickey"))?;
    params.insert("public-key".into(), public.replace(' ', "+"));
    if let Some(psk) = take_any(q, &["presharedkey", "preshared_key", "pre_shared_key", "preshared-key", "psk"]) {
        params.insert("preshared-key".into(), psk.replace(' ', "+"));
    }
    let addresses = take_any(q, &["address", "addresses", "ip", "local_address", "local-address"]).ok_or_else(|| anyhow!("WireGuard link needs address"))?;
    // A bare address is that one host.
    let addresses: Vec<String> = addresses
        .split([',', '|'])
        .map(str::trim)
        .filter(|a| !a.is_empty())
        .map(|a| {
            if a.contains('/') {
                a.to_string()
            } else if a.contains(':') {
                format!("{a}/128")
            } else {
                format!("{a}/32")
            }
        })
        .collect();
    params.insert("local-address".into(), addresses.join("|"));
    if let Some(mtu) = take_any(q, &["mtu"]) {
        params.insert("mtu".into(), mtu);
    }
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
        if !all {
            bail!("WireGuard allowedips other than 0.0.0.0/0 and ::/0 are not supported");
        }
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
    if username.is_empty() {
        bail!("SSH link needs user");
    }
    let mut params = HashMap::from([("username".to_string(), username)]);
    if let Some(password) = password.or_else(|| take_any(q, &["password", "pass"])) {
        params.insert("password".into(), password);
    }
    if take_any(q, &["pk", "privatekey", "private_key", "private-key"]).is_some() {
        bail!("SSH links cannot carry a private key; add it to the profile as private-key=<file>");
    }
    if let Some(key) = take_any(q, &["hk", "hostkey", "host_key", "host-key", "fingerprint"]) {
        let key = key.split(',').next().unwrap_or_default().trim().to_string();
        let pin = if key.starts_with("SHA256:") {
            key
        } else {
            russh::keys::ssh_key::PublicKey::from_openssh(&key)
                .map_err(|_| anyhow!("SSH host key must be SHA256:… or an OpenSSH public key"))?
                .fingerprint(russh::keys::ssh_key::HashAlg::Sha256)
                .to_string()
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
    let psk = l.user.take().filter(|p| !p.is_empty()).or_else(|| take_any(q, &["psk"])).ok_or_else(|| anyhow!("Snell link needs psk"))?;
    let mut params = HashMap::from([("psk".to_string(), psk)]);
    for (target, keys) in [
        ("version", &["version", "v"][..]),
        ("obfs", &["obfs", "obfs-mode"][..]),
        ("obfs-host", &["obfs-host", "obfshost", "obfs_host", "host"][..]),
        ("reuse", &["reuse"][..]),
        ("udp-port", &["udp-port", "udpport", "udp_port"][..]),
    ] {
        if let Some(value) = take_any(q, keys) {
            params.insert(target.into(), value);
        }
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
