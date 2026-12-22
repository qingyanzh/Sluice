//! One policy group: its kind and options and the `[Proxy Group]` line that writes it.

use super::*;

#[derive(Debug, Clone, PartialEq)]
pub enum GroupKind {
    Select,
    /// Picks the lowest `metric` reading; only switches when the gain exceeds `tolerance_ms`,
    /// which is in the same reading.
    UrlTest {
        tolerance_ms: u64,
        metric: LatencyMetric,
    },
    /// Picks the first option that passes the health check.
    Fallback,
    /// Spreads connections randomly over healthy options.
    LoadBalance,
    /// Adaptive quality from real connection first responses, tests and failures.
    Smart {
        priorities: Vec<(String, f64)>,
    },
    /// First matching condition of the current outgoing network, otherwise default.
    Subnet {
        default: String,
        entries: Vec<(String, String)>,
    },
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
pub enum BalanceStrategy {
    ConsistentHashing,
    RoundRobin,
    StickySessions,
}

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
    /// The group as its config line: tests write a group and read it back.
    #[cfg(test)]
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
            if !priorities.is_empty() {
                parts.push(format!("policy-priority=\"{}\"", priorities.iter().map(|(re, factor)| format!("{re}:{factor}")).collect::<Vec<_>>().join(";")));
            }
        }
        parts.extend(self.options.iter().cloned());
        if self.persistent {
            parts.push("persistent=true".into());
        }
        if let Some(strategy) = self.strategy {
            parts.push(format!("strategy={}", strategy.name()));
        }
        parts.push(format!("url=\"{}\"", self.url));
        parts.push(format!("interval={}", self.interval_secs));
        if let GroupKind::UrlTest { tolerance_ms, metric } = self.kind {
            // Always both: a tolerance alone means the first response (`LEGACY_TOLERANCE_METRIC`).
            parts.push(format!("tolerance={tolerance_ms}"));
            parts.push(format!("latency-metric={}", metric.name()));
        }
        for (key, value) in [
            ("policy-path", &self.policy_path),
            ("user-agent", &self.user_agent),
            ("policy-regex-filter", &self.policy_filter),
            ("policy-regex-exclude", &self.policy_exclude),
        ] {
            if let Some(value) = value {
                parts.push(format!("{key}=\"{value}\""));
            }
        }
        parts.push(format!("update-interval={}", self.update_interval_secs));
        if !self.sources.is_empty() {
            parts.push(format!("use={}", self.sources.join("|")));
        }
        if !self.sources_by_name.is_empty() {
            parts.push(format!("use-by-name={}", self.sources_by_name.join("|")));
        }
        if let Some(filter) = &self.node_filter {
            parts.push(format!("node-filter=\"{filter}\""));
        }
        if let Some(filter) = &self.node_exclude_filter {
            parts.push(format!("node-exclude-filter=\"{filter}\""));
        }
        if !self.node_exclude_type.is_empty() {
            parts.push(format!("node-exclude-type={}", self.node_exclude_type.join("|")));
        }
        if let Some(region) = &self.node_region {
            parts.push(format!("node-region={region}"));
        }
        if !self.node_exclude_regions.is_empty() {
            parts.push(format!("node-exclude-regions={}", self.node_exclude_regions.join("|")));
        }
        if let Some(filter) = &self.node_exclude_region_filter {
            parts.push(format!("node-exclude-region-filter=\"{filter}\""));
        }
        format!("{} = {}", self.name, parts.join(", "))
    }
}

pub(crate) fn parse_group(line: &str) -> Result<GroupDef> {
    let (name, rest) = split_kv(line)?;
    let mut quoted = false;
    let mut parts = rest
        .split(|c| {
            if c == '"' {
                quoted = !quoted;
            }
            c == ',' && !quoted
        })
        .map(str::trim)
        .filter(|p| !p.is_empty());
    let kind = parts.next().ok_or_else(|| anyhow!("empty group"))?.to_ascii_lowercase();
    if kind == "subnet" {
        let mut default = None;
        let mut entries = Vec::new();
        for part in parts {
            let (condition, policy) = part.split_once('=').ok_or_else(|| anyhow!("subnet entries require condition=policy"))?;
            let (condition, policy) = (condition.trim(), unquote(policy.trim()));
            if policy.is_empty() {
                bail!("empty subnet policy");
            }
            if condition.eq_ignore_ascii_case("default") {
                if default.replace(policy.to_string()).is_some() {
                    bail!("duplicate subnet default");
                }
            } else {
                crate::policy::validate_condition(condition)?;
                entries.push((condition.to_string(), policy.to_string()));
            }
        }
        let default = default.ok_or_else(|| anyhow!("subnet requires default=policy"))?;
        let mut group = parse_group(&format!("{name} = select, {default}"))?;
        for (_, policy) in &entries {
            if !group.options.contains(policy) {
                group.options.push(policy.clone());
            }
        }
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
    let num = |k: &str, default: u64| -> Result<u64> { params.get(k).map_or(Ok(default), |v| v.parse().map_err(|_| anyhow!("bad {k} {v:?}"))) };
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
                    if !factor.is_finite() || factor <= 0.0 {
                        bail!("policy-priority factor must be positive and finite");
                    }
                    priorities.push((pattern.to_string(), factor));
                }
            }
            GroupKind::Smart { priorities }
        }
        other => bail!("unsupported group type {other:?} (supported: select, url-test, fallback, load-balance, relay, smart, subnet)"),
    };
    let policy_path = params.get("policy-path").cloned();
    let list = |key: &str| -> Vec<String> {
        params.get(key).map(|v| v.split('|').map(str::trim).filter(|s| !s.is_empty()).map(String::from).collect()).unwrap_or_default()
    };
    let sources = list("use");
    // Only a source the group uses; one an editor removed from `use=` but left here is ignored.
    let sources_by_name: Vec<String> = list("use-by-name").into_iter().filter(|s| sources.contains(s)).collect();
    let node_filter = params.get("node-filter").cloned();
    if let Some(filter) = &node_filter {
        crate::util::NameFilter::new(filter).context("bad node-filter")?;
    }
    let node_exclude_filter = params.get("node-exclude-filter").cloned();
    if let Some(filter) = &node_exclude_filter {
        crate::util::NameFilter::new(filter).context("bad node-exclude-filter")?;
    }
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
    let node_exclude_type: Vec<String> = params
        .get("node-exclude-type")
        .map(|v| v.split('|').map(str::trim).filter(|s| !s.is_empty()).map(str::to_ascii_lowercase).collect())
        .unwrap_or_default();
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
    let supported = [
        "policy-path",
        "policy-regex-exclude",
        "use",
        "use-by-name",
        "node-filter",
        "node-exclude-filter",
        "node-exclude-type",
        "node-region",
        "node-exclude-regions",
        "node-exclude-region-filter",
        "user-agent",
        "policy-regex-filter",
        "url",
        "interval",
        "update-interval",
        "import-groups",
        "import-rules",
        "template",
        "tolerance",
        "latency-metric",
        "persistent",
        "policy-priority",
        "strategy",
    ];
    let mut unknown: Vec<_> = params.keys().filter(|key| !supported.contains(&key.as_str())).map(String::as_str).collect();
    unknown.sort_unstable();
    if !unknown.is_empty() {
        bail!("unsupported group parameter(s): {}", unknown.join(", "));
    }
    let persistent = match params.get("persistent").map(String::as_str) {
        None | Some("false" | "0") => false,
        Some("true" | "1") => true,
        _ => bail!("persistent must be true or false"),
    };
    if params.contains_key("policy-priority") && !matches!(kind, GroupKind::Smart { .. }) {
        bail!("policy-priority requires a smart group");
    }
    // Only url-test compares test readings: fallback takes the first option that passes, load-balance
    // only whether one passes, smart its own model of real first responses.
    if params.contains_key("latency-metric") && !matches!(kind, GroupKind::UrlTest { .. }) {
        bail!("latency-metric requires a url-test group (fallback, load-balance and smart do not compare test readings)");
    }
    if persistent && kind != GroupKind::LoadBalance {
        bail!("persistent requires a load-balance group");
    }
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
