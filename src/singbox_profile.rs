//! Convert sing-box routing and DNS around the same node decoder used for subscriptions.
use std::collections::{HashMap, HashSet};

use anyhow::{anyhow, bail, ensure, Context, Result};
use serde_json::{Map, Value};

use crate::{config::Config, dns::RuleConfig, profile_import, subscription::node_reference};

type Object = Map<String, Value>;

fn object<'a>(value: &'a Value, path: &str) -> Result<&'a Object> {
    value
        .as_object()
        .ok_or_else(|| anyhow!("{path} must be an object"))
}

fn fields(value: &Object, allowed: &[&str], path: &str) -> Result<()> {
    for key in value.keys() {
        ensure!(
            allowed.contains(&key.as_str()),
            "unsupported sing-box {path}.{key}"
        );
    }
    Ok(())
}

fn text<'a>(value: &'a Object, key: &str) -> Result<&'a str> {
    value
        .get(key)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow!("sing-box {key} requires nonempty text"))
}

fn optional_list<'a>(value: &'a Object, key: &str) -> Result<&'a [Value]> {
    value.get(key).map_or(Ok(&[]), |v| {
        v.as_array()
            .map(Vec::as_slice)
            .ok_or_else(|| anyhow!("{key} must be a list"))
    })
}

fn list(value: &Value) -> &[Value] {
    value
        .as_array()
        .map_or_else(|| std::slice::from_ref(value), Vec::as_slice)
}

fn rule_value(value: &Value) -> Result<&str> {
    let value = value
        .as_str()
        .ok_or_else(|| anyhow!("rule value must be text"))?;
    ensure!(
        !value.is_empty() && !value.contains([',', '\n', '\r']),
        "invalid delimiter in rule value"
    );
    Ok(value)
}

fn combine(kind: &str, rules: Vec<String>) -> Option<String> {
    match rules.len() {
        0 => None,
        1 => rules.into_iter().next(),
        _ => Some(format!(
            "{kind},({})",
            rules
                .iter()
                .map(|rule| format!("({rule})"))
                .collect::<Vec<_>>()
                .join(",")
        )),
    }
}

fn duration(value: &Value) -> Result<u64> {
    let mut value = value
        .as_str()
        .ok_or_else(|| anyhow!("duration must be text"))?;
    let mut seconds = 0u64;
    while !value.is_empty() {
        let boundary = value
            .find(|c: char| !c.is_ascii_digit())
            .ok_or_else(|| anyhow!("duration requires a unit"))?;
        let count: u64 = value[..boundary].parse()?;
        let unit = value.as_bytes()[boundary];
        let multiplier = match unit {
            b'h' => 3600,
            b'm' => 60,
            b's' => 1,
            _ => bail!("unsupported duration unit"),
        };
        seconds = seconds
            .checked_add(
                count
                    .checked_mul(multiplier)
                    .ok_or_else(|| anyhow!("duration overflow"))?,
            )
            .ok_or_else(|| anyhow!("duration overflow"))?;
        value = &value[boundary + 1..];
    }
    Ok(seconds)
}

fn conditions(
    value: &Object,
    sets: &HashMap<String, String>,
    depth: usize,
) -> Result<Option<String>> {
    ensure!(depth <= 32, "sing-box logical rules are nested too deeply");
    if value.get("type") == Some(&Value::from("logical")) {
        fields(
            value,
            &[
                "type", "mode", "rules", "invert", "action", "outbound", "server",
            ],
            "logical rule",
        )?;
        let kind = match text(value, "mode")? {
            "and" => "AND",
            "or" => "OR",
            _ => bail!("invalid logical mode"),
        };
        let mut parts = Vec::new();
        for child in optional_list(value, "rules")? {
            let child = object(child, "logical rule")?;
            ensure!(
                !child.contains_key("action")
                    && !child.contains_key("outbound")
                    && !child.contains_key("server"),
                "nested rule cannot assign a policy"
            );
            parts.push(
                conditions(child, sets, depth + 1)?
                    .ok_or_else(|| anyhow!("logical rule has an empty condition"))?,
            );
        }
        let result =
            combine(kind, parts).ok_or_else(|| anyhow!("logical rule needs conditions"))?;
        return Ok(Some(if value.get("invert") == Some(&Value::Bool(true)) {
            format!("NOT,(({result}))")
        } else {
            result
        }));
    }
    let mut groups = Vec::new();
    let mut destination = Vec::new();
    let mut ports = Vec::new();
    let mut ip = Vec::new();
    let mut source = Vec::new();
    for (key, value) in value {
        let items = list(value);
        let target = match key.as_str() {
            "domain" | "domain_suffix" | "domain_keyword" | "domain_regex" => &mut destination,
            "ip_cidr" | "ip_is_private" => &mut ip,
            "source_ip_cidr" | "source_ip_is_private" => &mut source,
            "port" | "port_range" => &mut ports,
            _ => &mut groups,
        };
        let mut alternatives = Vec::new();
        match key.as_str() {
            "domain" | "domain_suffix" | "domain_keyword" | "domain_regex" | "process_name"
            | "network" | "protocol" | "source_ip_cidr" | "ip_cidr" => {
                let kind = match key.as_str() {
                    "domain" => "DOMAIN",
                    "domain_suffix" => "DOMAIN-SUFFIX",
                    "domain_keyword" => "DOMAIN-KEYWORD",
                    "domain_regex" => "DOMAIN-REGEX",
                    "process_name" => "PROCESS-NAME",
                    "network" | "protocol" => "PROTOCOL",
                    "source_ip_cidr" => "SRC-IP",
                    _ => "IP-CIDR",
                };
                for item in items {
                    let raw = rule_value(item)?;
                    let mut raw = raw.to_string();
                    if key == "protocol" && raw.eq_ignore_ascii_case("tls") { raw = "HTTPS".into(); }
                    if matches!(key.as_str(), "ip_cidr" | "source_ip_cidr") && !raw.contains('/') {
                        let ip: std::net::IpAddr = raw.parse()?;
                        raw.push_str(if ip.is_ipv4() { "/32" } else { "/128" });
                    }
                    if key == "domain_suffix" && raw.starts_with('.') {
                        let suffix = regex::escape(raw.trim_start_matches('.'));
                        alternatives.push(format!("DOMAIN-REGEX,\\.{suffix}$"));
                    } else {
                        alternatives.push(format!("{kind},{raw}"));
                    }
                }
            }
            "ip_is_private" | "source_ip_is_private" => {
                if value
                    .as_bool()
                    .ok_or_else(|| anyhow!("{key} must be boolean"))?
                {
                    let kind = if key == "ip_is_private" {
                        "IP-CIDR"
                    } else {
                        "SRC-IP"
                    };
                    for cidr in [
                        "10.0.0.0/8",
                        "172.16.0.0/12",
                        "192.168.0.0/16",
                        "127.0.0.0/8",
                        "169.254.0.0/16",
                        "::1/128",
                        "fc00::/7",
                        "fe80::/10",
                    ] {
                        alternatives.push(format!("{kind},{cidr}"));
                    }
                }
            }
            "port" => {
                for item in items {
                    let port = item
                        .as_u64()
                        .filter(|port| *port <= 65535)
                        .ok_or_else(|| anyhow!("invalid sing-box port"))?;
                    alternatives.push(format!("DST-PORT,{port}"));
                }
            }
            "port_range" => {
                for item in items {
                    let (start, end) = rule_value(item)?
                        .split_once(':')
                        .ok_or_else(|| anyhow!("expected start:end port range"))?;
                    let start = if start.is_empty() { "0" } else { start };
                    let end = if end.is_empty() { "65535" } else { end };
                    alternatives.push(format!("DST-PORT,{start}-{end}"));
                }
            }
            "rule_set" => {
                for item in items {
                    let tag = rule_value(item)?;
                    alternatives.push(
                        sets.get(tag)
                            .ok_or_else(|| anyhow!("unknown sing-box rule set {tag:?}"))?
                            .clone(),
                    );
                }
            }
            "rules" => bail!("nested rules require type=logical"),
            "clash_mode" => bail!("nested or DNS clash_mode rules cannot be represented"),
            "type" | "mode" | "invert" | "action" | "outbound" | "server" => {
                continue
            }
            other => bail!("unsupported sing-box rule condition {other:?}"),
        }
        if let Some(rule) = combine("OR", alternatives) {
            target.push(rule);
        }
    }
    // sing-box ORs domain and destination-IP matchers within a default rule.
    destination.extend(ip);
    for category in [destination, ports, source] {
        if let Some(rule) = combine("OR", category) {
            groups.push(rule);
        }
    }
    let matcher = combine("AND", groups);
    if value.get("invert") == Some(&Value::Bool(true)) {
        return Ok(Some(format!(
            "NOT,(({}))",
            matcher.ok_or_else(|| anyhow!("inverted rule has no conditions"))?
        )));
    }
    Ok(matcher)
}

fn rule_sets(
    route: &Object,
    source: &str,
    policy: impl Fn(&str) -> Result<String>,
) -> Result<(HashMap<String, String>, Option<u64>)> {
    let mut sets = HashMap::new();
    let mut intervals = HashSet::new();
    for value in optional_list(route, "rule_set")? {
        let set = object(value, "route.rule_set")?;
        fields(
            set,
            &[
                "tag",
                "type",
                "format",
                "url",
                "path",
                "download_detour",
                "update_interval",
            ],
            "route.rule_set",
        )?;
        let tag = text(set, "tag")?;
        let url = match text(set, "type")? {
            "remote" => {
                let interval = set.get("update_interval").map(duration).transpose()?.unwrap_or(86400);
                ensure!(interval > 0, "rule-set update_interval must be positive");
                intervals.insert(interval);
                profile_import::absolute_reference(source, text(set, "url")?)?
            }
            "local" => profile_import::absolute_reference(source, text(set, "path")?)?,
            other => bail!("unsupported sing-box rule set type {other:?}"),
        };
        ensure!(
            set.get("format")
                .map_or(url.ends_with(".srs"), |f| f == "binary"),
            "sing-box rule set {tag:?} must use binary format"
        );
        ensure!(
            !url.contains([',', '(', ')', '\r', '\n']),
            "invalid rule set URL"
        );
        let url = if let Some(detour) = set.get("download_detour") {
            format!("{url}|{}", policy(rule_value(detour)?)?)
        } else {
            url
        };
        ensure!(
            sets.insert(tag.into(), format!("SRS-SET,{url}")).is_none(),
            "duplicate sing-box rule set tag {tag:?}"
        );
    }
    ensure!(intervals.len() <= 1, "different sing-box rule-set update intervals cannot share one Sluice refresh schedule");
    Ok((sets, intervals.into_iter().next()))
}

fn dns_servers(dns: &Object) -> Result<HashMap<String, (String, Option<String>)>> {
    let mut servers = HashMap::new();
    for item in optional_list(dns, "servers")? {
        let item = object(item, "dns.servers")?;
        fields(
            item,
            &[
                "tag",
                "type",
                "server",
                "server_port",
                "detour",
                "path",
                "domain_resolver",
                "tls",
                "address",
            ],
            "dns.servers",
        )?;
        let tag = text(item, "tag")?;
        let server = if let Some(legacy) = item.get("address").and_then(Value::as_str) {
            if legacy == "local" { "system".into() } else { legacy.to_string() }
        } else {
            let kind = text(item, "type")?;
            if kind == "local" {
                "system".into()
            } else {
                let server = text(item, "server")?;
                let host = if server.parse::<std::net::Ipv6Addr>().is_ok() {
                    format!("[{server}]")
                } else {
                    server.into()
                };
                let port = item
                    .get("server_port")
                    .map(|v| {
                        v.as_u64()
                            .filter(|p| *p > 0 && *p <= 65535)
                            .ok_or_else(|| anyhow!("invalid DNS server port"))
                    })
                    .transpose()?;
                let authority = port.map_or_else(|| host.clone(), |port| format!("{host}:{port}"));
                match kind {
                    "udp" => authority,
                    "https" => format!(
                        "https://{authority}{}",
                        item.get("path")
                            .and_then(Value::as_str)
                            .unwrap_or("/dns-query")
                    ),
                    "tls" | "quic" => format!("{kind}://{authority}"),
                    other => bail!("unsupported sing-box DNS server type {other:?}"),
                }
            }
        };
        ensure!(
            !item.contains_key("tls") && !item.contains_key("domain_resolver"),
            "custom sing-box DNS server TLS and resolver options are unsupported"
        );
        crate::dns::Server::parse(&server)?;
        ensure!(
            servers
                .insert(
                    tag.into(),
                    (
                        server,
                        item.get("detour")
                            .and_then(Value::as_str)
                            .map(str::to_owned)
                    )
                )
                .is_none(),
            "duplicate DNS tag {tag:?}"
        );
    }
    Ok(servers)
}

pub(super) fn convert(body: &str, source: &str, local: &str, source_name: &str) -> Result<String> {
    let document: Value = serde_json::from_str(body)?;
    let doc = object(&document, "profile")?;
    fields(
        doc,
        &["log", "dns", "inbounds", "outbounds", "route", "endpoints"],
        "profile",
    )?;
    let (parsed, skipped, _) = crate::subscription::parse_with_metadata(body, source);
    // Unsupported nodes are left out one by one; groups and rules lose only them.
    let mut issues: Vec<String> = skipped.iter().map(|_| "node:unsupported".to_string()).collect();
    let mut nodes = Vec::new();
    for (name, def) in parsed {
        let mut candidate = vec![(name.clone(), def.clone())];
        let builds = crate::subscription::resolve_source_paths(&mut candidate, source, std::path::Path::new(".")).is_ok()
            && crate::router::build_outbound(&candidate[0].0, &candidate[0].1).is_ok();
        if builds { nodes.push((name, def)); } else { issues.push("node:invalid".into()); }
    }
    let skipped_tags: HashSet<String> = optional_list(doc, "outbounds")?.iter().chain(optional_list(doc, "endpoints")?)
        .filter(|o| !matches!(o.get("type").and_then(Value::as_str), Some("direct" | "block" | "selector" | "urltest" | "dns")))
        .filter_map(|o| o.get("tag").and_then(Value::as_str))
        .filter(|tag| !nodes.iter().any(|(name, _)| name == tag))
        .map(String::from).collect();
    let mut policies: HashMap<String, String> = nodes
        .iter()
        .map(|(name, _)| (name.clone(), node_reference(source_name, name)))
        .collect();
    ensure!(
        policies.len() == nodes.len(),
        "duplicate sing-box node names"
    );
    let outbounds = optional_list(doc, "outbounds")?;
    let mut groups = Vec::new();
    let mut taken = HashSet::from(["DIRECT".to_string(), "REJECT".to_string()]);
    for value in outbounds {
        let item = object(value, "outbound")?;
        let kind = text(item, "type")?;
        let tag = text(item, "tag")?;
        let policy = match kind {
            "direct" | "block" => {
                fields(item, &["type", "tag"], "outbound")?;
                if kind == "direct" {
                    "DIRECT".into()
                } else {
                    "REJECT".into()
                }
            }
            "selector" | "urltest" => {
                let label = tag.replace([',', '=', '\r', '\n'], " ");
                let label = label.trim();
                ensure!(
                    !label.is_empty()
                        && !label.starts_with(['@', '[', '#', ';'])
                        && !label.starts_with("//"),
                    "invalid sing-box policy name"
                );
                let mut name = label.to_string();
                let mut suffix = 2;
                while !taken.insert(name.clone()) {
                    name = format!("{label} {suffix}");
                    suffix += 1;
                }
                groups.push((item, kind, name.clone()));
                name
            }
            _ => continue,
        };
        ensure!(
            policies.insert(tag.into(), policy).is_none(),
            "duplicate sing-box policy tag {tag:?}"
        );
    }
    // Groups whose members were all left out are left out too, until nothing changes.
    let mut empty: HashSet<String> = HashSet::new();
    loop {
        let before = empty.len();
        for (group, _, name) in &groups {
            let alive = optional_list(group, "outbounds")?.iter().filter_map(|m| m.as_str()).any(|tag| {
                policies.get(tag).is_some_and(|p| !empty.contains(p))
            });
            if !alive { empty.insert(name.clone()); }
        }
        if empty.len() == before { break; }
    }
    for name in &empty { issues.push("group:emptied".into()); policies.retain(|_, p| p != name); }
    let policy = |tag: &str| {
        policies
            .get(tag)
            .cloned()
            .ok_or_else(|| anyhow!("unknown sing-box policy {tag:?}"))
    };
    let missing = |tag: &str| skipped_tags.contains(tag) || !policies.contains_key(tag);
    let mut group_lines = Vec::new();
    for (group, kind, name) in groups {
        if empty.contains(&name) { continue; }
        let allowed: &[&str] = if kind == "selector" {
            &["type", "tag", "outbounds", "default"]
        } else {
            &[
                "type",
                "tag",
                "outbounds",
                "url",
                "interval",
                "tolerance",
                "idle_timeout",
            ]
        };
        fields(group, allowed, "policy group")?;
        let mut members = Vec::new();
        for member in optional_list(group, "outbounds")? {
            let tag = rule_value(member)?;
            if missing(tag) { issues.push("group:missing-member".into()); continue; }
            members.push(policy(tag)?);
        }
        ensure!(
            !members.is_empty(),
            "sing-box group {name:?} has no members"
        );
        if let Some(default) = group.get("default").map(rule_value).transpose()?.filter(|tag| !missing(tag)) {
            let default = policy(default)?;
            let index = members
                .iter()
                .position(|member| *member == default)
                .ok_or_else(|| anyhow!("sing-box selector default is not a member"))?;
            members[..=index].rotate_right(1);
        }
        let kind = if kind == "selector" {
            "select"
        } else {
            "url-test"
        };
        let mut line = format!("{name} = {kind}, {}", members.join(", "));
        if let Some(url) = group.get("url") {
            line.push_str(&format!(", url={}", rule_value(url)?));
        }
        if let Some(value) = group.get("interval") {
            line.push_str(&format!(", interval={}", duration(value)?));
        }
        if let Some(value) = group.get("tolerance") {
            line.push_str(&format!(
                ", tolerance={}",
                value
                    .as_u64()
                    .ok_or_else(|| anyhow!("invalid urltest tolerance"))?
            ));
        }
        group_lines.push(line);
    }

    let empty = Object::new();
    let route = doc
        .get("route")
        .map(|v| object(v, "route"))
        .transpose()?
        .unwrap_or(&empty);
    fields(
        route,
        &[
            "rules",
            "rule_set",
            "final",
            "auto_detect_interface",
            "default_domain_resolver",
        ],
        "route",
    )?;
    let (sets, refresh_interval) = rule_sets(route, source, policy)?;
    let final_policy = if let Some(tag) = route.get("final") {
        policy(rule_value(tag)?).context("sing-box route.final has no usable node")?
    } else if let Some(first) = outbounds
        .first()
        .and_then(|o| o.get("tag"))
        .and_then(Value::as_str)
    {
        policy(first)?
    } else {
        "DIRECT".into()
    };
    let mut routes = Vec::new();
    let mut hijack = false;
    let mut sniff = false;
    for (index, value) in optional_list(route, "rules")?.iter().enumerate() {
        let value = object(value, "route.rules")?;
        let action = value
            .get("action")
            .and_then(Value::as_str)
            .unwrap_or("route");
        if action == "sniff" && value.len() == 1 {
            sniff = true;
            continue;
        } // Sluice sniffs in its interception path.
        if action == "hijack-dns"
            && value.len() == 2
            && value.get("protocol") == Some(&Value::from("dns"))
        {
            hijack = true;
            continue;
        }
        let outbound = match action {
            "route" if missing(text(value, "outbound")?) => { issues.push("rule:missing-policy".into()); continue; }
            "route" => policy(text(value, "outbound")?)?,
            "reject" => "REJECT".into(),
            other => bail!("unsupported sing-box routing action {other:?}"),
        };
        if let Some(mode) = value.get("clash_mode") {
            ensure!(
                value.keys().all(|key| matches!(key.as_str(), "clash_mode" | "action" | "outbound"))
                    && matches!(mode.as_str(), Some("Direct" | "Global" | "Rule")),
                "unsupported sing-box clash_mode conditions"
            );
            routes.push(format!("OUTBOUND-MODE,{},{outbound}", rule_value(mode)?));
            continue;
        }
        let matcher = conditions(value, &sets, 0)
            .with_context(|| format!("sing-box route rule {}", index + 1))?
            .unwrap_or_else(|| "FINAL".into());
        routes.push(format!("{matcher},{outbound}"));
    }
    routes.push(format!("FINAL,{final_policy}"));

    let mut general = profile_import::local_general(local);
    if let Some(interval) = refresh_interval {
        profile_import::replace_general(&mut general, "rule-set-update-interval", &interval.to_string())?;
    }
    if route.contains_key("default_domain_resolver") && !doc.contains_key("dns") {
        bail!("default_domain_resolver requires its named DNS server");
    }
    if sniff {
        for key in ["sniff-tls", "sniff-http", "sniff-quic"] {
            profile_import::replace_general(&mut general, key, "1-65535")?;
        }
    }
    if hijack {
        profile_import::replace_general(&mut general, "hijack-dns", "*:53")?;
    }
    if let Some(log) = doc.get("log") {
        let log = object(log, "log")?;
        fields(log, &["level", "timestamp", "disabled"], "log")?;
        if log.get("disabled") == Some(&Value::Bool(true)) {
            profile_import::replace_general(&mut general, "loglevel", "off")?;
        } else if let Some(level) = log.get("level") {
            profile_import::replace_general(&mut general, "loglevel", rule_value(level)?)?;
        }
    }
    let mut dns_rules = Vec::new();
    if let Some(dns) = doc.get("dns") {
        let dns = object(dns, "dns")?;
        fields(
            dns,
            &["servers", "rules", "final", "strategy", "independent_cache"],
            "dns",
        )?;
        if let Some(strategy) = dns.get("strategy") {
            match strategy.as_str() {
                Some("ipv4_only") => {
                    profile_import::replace_general(&mut general, "dns-ipv6", "false")?
                }
                Some("as_is") => profile_import::replace_general(&mut general, "dns-ipv6", "true")?,
                _ => bail!("unsupported sing-box DNS strategy"),
            }
        }
        let servers = dns_servers(dns)?;
        let make_rule = |matcher: String, tag: &str| -> Result<RuleConfig> {
            let (server, detour) = servers
                .get(tag)
                .ok_or_else(|| anyhow!("unknown sing-box DNS server {tag:?}"))?;
            let outbound = detour
                .as_deref()
                .map(policy)
                .transpose()?
                .or_else(|| Some("DIRECT".into()));
            Ok(RuleConfig {
                matcher,
                servers: vec![server.clone()],
                outbound,
            })
        };
        for item in optional_list(dns, "rules")? {
            let item = object(item, "dns.rules")?;
            ensure!(
                item.get("action").is_none_or(|v| v == "route"),
                "unsupported sing-box DNS action"
            );
            let matcher = conditions(item, &sets, 0)?.unwrap_or_else(|| "FINAL".into());
            dns_rules.push(make_rule(matcher, text(item, "server")?)?);
        }
        if let Some(tag) = dns.get("final").or_else(|| {
            dns.get("servers")
                .and_then(Value::as_array)
                .and_then(|items| items.first())
                .and_then(|item| item.get("tag"))
        }) {
            dns_rules.push(make_rule("FINAL".into(), rule_value(tag)?)?);
        }
        if let Some(value) = route.get("default_domain_resolver") {
            if let Some(options) = value.as_object() {
                fields(options, &["server"], "route.default_domain_resolver")?;
            }
            let tag = value
                .as_str()
                .or_else(|| value.get("server").and_then(Value::as_str))
                .ok_or_else(|| anyhow!("invalid default_domain_resolver"))?;
            let (server, detour) = servers
                .get(tag)
                .ok_or_else(|| anyhow!("unknown bootstrap DNS server {tag:?}"))?;
            ensure!(detour.is_none(), "bootstrap DNS cannot use a proxy");
            profile_import::replace_general(&mut general, "dns-bootstrap-server", server)?;
            profile_import::replace_general(&mut general, "dns-bootstrap-system-fallback", "true")?;
        }
    }
    let mut output = format!("[General]\n{}\n", general.join("\n"));
    if !nodes.is_empty() {
        output.push_str(&format!(
            "\n[Subscription]\n{source_name} = policy-path=\"{source}\"\n"
        ));
    }
    profile_import::append_section(&mut output, "Proxy Group", &group_lines);
    profile_import::append_section(&mut output, "Rule", &routes);
    profile_import::append_dns_rules(&mut output, &dns_rules)?;
    let mut counts = std::collections::BTreeMap::<String, usize>::new();
    for issue in issues { *counts.entry(issue).or_default() += 1; }
    counts.insert("format:singbox".into(), 1);
    counts.insert("count:nodes".into(), nodes.len());
    counts.insert("count:groups".into(), group_lines.len());
    counts.insert("count:rules".into(), routes.len());
    output.push_str(&format!("\n# sluice-import-issues: {}\n", serde_json::to_string(&counts)?));
    Config::parse(&output)?;
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn domains_and_destination_ips_share_or_semantics_with_a_port_condition() {
        let source = serde_json::json!({"outbounds": [
            {"type": "direct", "tag": "direct"}, {"type": "block", "tag": "block"}],
            "route": {"final": "direct", "rules": [{"domain": ["example.test"], "ip_cidr": ["192.0.2.0/24"],
                "port": [443], "outbound": "block"}]}});
        let imported = convert(&source.to_string(), "https://example.test/profile", "", "Fixture").unwrap();
        let config = Config::parse(&imported).unwrap();
        let router = crate::router::Router::new(&config).unwrap();
        for (host, port, expected) in [("example.test", 443, "REJECT"), ("192.0.2.3", 443, "REJECT"),
            ("192.0.2.3", 80, "DIRECT"), ("198.51.100.2", 443, "DIRECT")] {
            let decision = router.decide(&crate::util::Target::new(host, port)).await.unwrap();
            assert_eq!(decision.outbound, expected, "{host}:{port}");
        }
    }

    #[test]
    fn explicit_mode_actions_and_unconditional_routes_keep_their_order() {
        let source = serde_json::json!({"outbounds": [
            {"type": "direct", "tag": "direct"}, {"type": "block", "tag": "block"}],
            "route": {"final": "direct", "rules": [
                {"clash_mode": "Global", "action": "route", "outbound": "block"},
                {"outbound": "block"}]}});
        let imported = convert(&source.to_string(), "https://example.test/profile", "", "Fixture").unwrap();
        assert!(imported.contains("OUTBOUND-MODE,Global,REJECT\nFINAL,REJECT\nFINAL,DIRECT"));
        Config::parse(&imported).unwrap();
    }

    #[test]
    fn rule_set_refresh_and_unconditional_dns_routes_are_preserved() {
        let source = serde_json::json!({"outbounds": [{"type": "direct", "tag": "direct"}],
            "route": {"rule_set": [{"tag": "office", "type": "remote", "format": "binary",
                "url": "https://example.test/office.srs", "update_interval": "2h"}],
                "rules": [{"rule_set": ["office"], "outbound": "direct"}]},
            "dns": {"servers": [{"tag": "plain", "type": "udp", "server": "1.1.1.1"}],
                "rules": [{"server": "plain"}]}});
        let imported = convert(&source.to_string(), "https://example.test/profile", "", "Fixture").unwrap();
        let config = Config::parse(&imported).unwrap();
        assert_eq!(config.general.rule_set_update_interval, Some(7200));
        assert_eq!(config.dns_rules[0].matcher, "FINAL");
        assert_eq!(config.dns_rules[0].servers, ["1.1.1.1"]);
    }

    #[test]
    fn unsupported_outbounds_are_left_out_without_failing_the_profile() {
        let source = serde_json::json!({"outbounds": [
            {"type": "anytls", "tag": "Good", "server": "good.example", "server_port": 443, "password": "fixture", "tls": {"enabled": true}},
            {"type": "naive", "tag": "Naive", "server": "naive.example", "server_port": 443},
            {"type": "selector", "tag": "Only", "outbounds": ["Naive"]},
            {"type": "selector", "tag": "Main", "outbounds": ["Naive", "Only", "Good"], "default": "Naive"}],
            "route": {"final": "Main", "rules": [{"domain_suffix": ["only.example"], "outbound": "Only"}]}});
        let imported = convert(&source.to_string(), "https://example.test/profile", "", "Fixture").unwrap();
        let config = Config::parse(&imported).unwrap();
        assert_eq!(config.groups.len(), 1);
        assert_eq!(config.groups[0].options, [node_reference("Fixture", "Good")]);
        assert_eq!(config.rules.len(), 1);
        for key in ["\"node:unsupported\":1", "\"group:emptied\":1", "\"rule:missing-policy\":1", "\"format:singbox\":1"] {
            assert!(imported.contains(key), "{key}: {imported}");
        }
        let unusable = serde_json::json!({"outbounds": [{"type": "naive", "tag": "Naive", "server": "n.example", "server_port": 443}],
            "route": {"final": "Naive"}});
        assert!(convert(&unusable.to_string(), "https://example.test/profile", "", "Fixture").is_err());
    }

    #[test]
    fn default_resolver_options_are_checked_before_conversion() {
        let source = serde_json::json!({"outbounds": [{"type": "direct", "tag": "direct"}],
            "route": {"default_domain_resolver": {"server": "plain", "strategy": "ipv6_only"}},
            "dns": {"servers": [{"tag": "plain", "type": "udp", "server": "1.1.1.1"}]}});
        assert!(convert(&source.to_string(), "https://example.test/profile", "", "Fixture")
            .unwrap_err().to_string().contains("default_domain_resolver.strategy"));
    }
}
