//! The policy groups a source's Clash YAML defines: reading them and importing them into a profile.

use super::*;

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
pub(super) fn parse_yaml_group(item: &serde_norway::Value, sources: &GroupSources) -> std::result::Result<(GroupDef, Vec<String>), String> {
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
