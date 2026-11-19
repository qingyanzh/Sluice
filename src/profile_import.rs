//! Import a whole INI/YAML profile as a local profile the user owns.
//!
//! Nodes stay live: the source becomes a nodes-only `[Subscription]`. Policy groups
//! and rules are copied once as ordinary local groups and rules, so the result
//! behaves exactly like a profile the user wrote and can be edited freely.
use std::{collections::HashSet, path::Path};
use anyhow::{anyhow, bail, Result};
use base64::Engine;
use crate::config::{Config, GroupDef, GroupKind};
use crate::rule::Rule;
use crate::subscription::{group_reference, node_reference};

fn decoded(text: &str) -> String {
    let text = text.trim_start_matches('\u{feff}');
    if text.contains('[') || text.contains("proxies:") || text.contains(',') || text.contains("://") { return text.into(); }
    let compact: String = text.chars().filter(|c| !c.is_whitespace()).collect();
    base64::engine::general_purpose::STANDARD.decode(&compact).or_else(|_| base64::engine::general_purpose::STANDARD_NO_PAD.decode(compact.trim_end_matches('=')))
        .ok().and_then(|b| String::from_utf8(b).ok()).unwrap_or_else(|| text.into())
}

fn section(text: &str, wanted: &str) -> Vec<String> {
    let mut current = "";
    text.lines().filter_map(|raw| {
        let line = raw.trim();
        if line.starts_with('[') && line.ends_with(']') { current = line; return None; }
        (current == wanted && !line.is_empty() && !line.starts_with(['#', ';']) && !line.starts_with("//")).then(|| line.into())
    }).collect()
}

const PORTABLE_GENERAL: &[&str] = &[
    "geoip-db", "geosite-db", "asn-db", "loglevel", "ipv6", "rule-set-update-interval",
    "dns-server", "dns-bootstrap-server", "dns-bootstrap-system-fallback", "dns-ipv6", "encrypted-dns-server", "encrypted-dns-follow-outbound-mode", "always-real-ip",
];

/// Keep sections understood by the importer. Unknown sections are reported in the
/// generated profile and do not prevent importing independent supported sections.
fn reject_unimported_sections(text: &str) -> Result<Vec<String>> {
    let mut section = "";
    let mut skipped = Vec::new();
    for raw in text.lines() {
        let line = raw.trim();
        if line.starts_with('[') && line.ends_with(']') {
            section = line;
            continue;
        }
        if line.is_empty() || line.starts_with(['#', ';']) || line.starts_with("//") { continue; }
        if !matches!(section, "[General]" | "[Proxy]" | "[Proxy Group]" | "[Rule]" |
            "[Host]" | "[Network DNS]" | "[DNS Rule]" | "[DNS Fallback]" | "[MITM]" | "[URL Rewrite]" | "[Header Rewrite]" | "[Body Rewrite]" | "[Map Local]") {
            let label = if section.is_empty() { "outside-section" } else { section.trim_matches(['[', ']']) };
            skipped.push(format!("section:{label}"));
        }
    }
    Ok(skipped)
}

pub(crate) fn replace_general(lines: &mut Vec<String>, key: &str, value: &str) -> Result<()> {
    // Validate the translated setting before it reaches disk.
    Config::parse(&format!("[General]\n{key} = {value}\n"))?;
    let line = format!("{key} = {value}");
    if let Some(index) = lines.iter().position(|l| l.split_once('=').is_some_and(|(k, _)| k.trim() == key)) {
        lines[index] = line;
    } else { lines.push(line); }
    Ok(())
}

fn portable_settings(body: &str, source: &str, yaml: Option<&serde_yaml::Value>, lines: &mut Vec<String>, dns_rules: &mut Vec<crate::dns::RuleConfig>, fallback: &mut Option<crate::dns::FallbackConfig>, issues: &mut Vec<String>) -> Result<Vec<String>> {
    let mut hosts = Vec::new();
    if let Some(yaml) = yaml {
        let map = yaml.as_mapping().ok_or_else(|| anyhow!("YAML profile must be a mapping"))?;
        // Device listeners/controller/UI stay local; all other active features
        // must either be translated below or explicitly rejected.
        for key in map.keys() {
            let key = key.as_str().ok_or_else(|| anyhow!("YAML keys must be text"))?;
            if key.starts_with("cfw-") { continue; }
            if !matches!(key, "proxies" | "proxy-groups" | "rules" | "rule-providers" | "dns" | "hosts" | "ipv6" | "log-level" |
                "port" | "socks-port" | "mixed-port" | "redir-port" | "tproxy-port" | "allow-lan" | "bind-address" |
                "external-controller" | "external-ui" | "secret" | "tun" |
                "mode" | "unified-delay" | "tcp-concurrent" | "find-process-mode" | "profile" |
                "sniffer" | "geodata-mode" | "geo-auto-update" | "geo-update-interval" | "geox-url" | "skip-proxy" | "udp") {
                issues.push(format!("setting:{key}"));
            }
        }
        if yaml.get("udp").is_some_and(|udp| udp.as_bool() != Some(true)) { issues.push("setting:udp".into()); }
        if yaml.get("mode").and_then(serde_yaml::Value::as_str).is_some_and(|mode| mode != "rule") { issues.push("setting:mode".into()); }
        if let Some(sniffer) = yaml.get("sniffer").filter(|s| s.get("enable").and_then(serde_yaml::Value::as_bool) == Some(true)) {
            if sniffer.get("override-destination").and_then(serde_yaml::Value::as_bool) == Some(true) {
                issues.push("sniffer:override-destination".into());
            }
            if let Some(protocols) = sniffer.get("sniff").and_then(serde_yaml::Value::as_mapping) {
                for (protocol, options) in protocols {
                    let key = match protocol.as_str() {
                        Some("TLS") => "sniff-tls", Some("HTTP") => "sniff-http", Some("QUIC") => "sniff-quic",
                        _ => { issues.push("sniffer:protocol".into()); continue; },
                    };
                    if options.get("override-destination").and_then(serde_yaml::Value::as_bool) == Some(true) {
                        issues.push("sniffer:override-destination".into());
                        continue;
                    }
                    let Some(ports) = options.get("ports").and_then(serde_yaml::Value::as_sequence) else {
                        issues.push("sniffer:ports".into());
                        continue;
                    };
                    let ports = ports.iter().filter_map(|v| v.as_u64().map(|p| p.to_string()).or_else(|| v.as_str().map(str::to_owned))).collect::<Vec<_>>();
                    if ports.is_empty() { issues.push("sniffer:ports".into()); continue; }
                    replace_general(lines, key, &ports.join(","))?;
                }
            }
        }
        if let Some(geox) = yaml.get("geox-url") {
            if let Some(url) = geox.get("geosite").and_then(serde_yaml::Value::as_str) {
                replace_general(lines, "geosite-db", &absolute_reference(source, url)?)?;
            }
        }
        if let Some(ipv6) = yaml.get("ipv6") { replace_general(lines, "ipv6", if ipv6.as_bool().ok_or_else(|| anyhow!("ipv6 must be true or false"))? { "true" } else { "false" })?; }
        if let Some(level) = yaml.get("log-level").and_then(serde_yaml::Value::as_str) { replace_general(lines, "loglevel", match level { "warning" => "warn", "silent" => "off", _ => level })?; }
        if let Some(dns) = yaml.get("dns") {
            let dns_map = dns.as_mapping().ok_or_else(|| anyhow!("YAML dns must be a mapping"))?;
            for key in dns_map.keys() {
                let key = key.as_str().ok_or_else(|| anyhow!("DNS keys must be text"))?;
                if !matches!(key, "enable" | "listen" | "ipv6" | "nameserver" | "fake-ip-filter" | "respect-rules" | "use-hosts" |
                    "enhanced-mode" | "fake-ip-range" | "default-nameserver" | "proxy-server-nameserver" | "nameserver-policy" |
                    "fallback" | "fallback-filter") {
                    issues.push(format!("dns:{key}"));
                }
            }
            if dns.get("use-hosts").is_some_and(|value| value.as_bool() != Some(true)) { issues.push("dns:use-hosts".into()); }
            if dns.get("enable").and_then(serde_yaml::Value::as_bool) == Some(false) { issues.push("dns:enable".into()); }
            let yaml_servers = |value: &serde_yaml::Value| -> Result<Vec<String>> {
                let values = value.as_sequence().map_or_else(|| vec![value], |items| items.iter().collect());
                let mut servers = Vec::new();
                for value in values {
                    let server = value.as_str().ok_or_else(|| anyhow!("DNS server must be text"))?;
                    crate::dns::Server::parse(server)?;
                    servers.push(server.to_string());
                }
                if servers.is_empty() { bail!("DNS server list is empty"); }
                Ok(servers)
            };
            if let Some(servers) = dns.get("fallback").filter(|value| !value.as_sequence().is_some_and(Vec::is_empty)) {
                let mut config = crate::dns::FallbackConfig {
                    servers: yaml_servers(servers)?, geoip: true, geoip_code: "CN".into(),
                    ipcidr: Vec::new(), domains: Vec::new(), geosite: Vec::new(),
                };
                if let Some(filter) = dns.get("fallback-filter") {
                    let filter = filter.as_mapping().ok_or_else(|| anyhow!("fallback-filter must be a mapping"))?;
                    for (key, value) in filter {
                        match key.as_str() {
                            Some("geoip") => config.geoip = value.as_bool().ok_or_else(|| anyhow!("fallback-filter.geoip must be true or false"))?,
                            Some("geoip-code") => config.geoip_code = value.as_str().ok_or_else(|| anyhow!("fallback-filter.geoip-code must be text"))?.into(),
                            Some(key @ ("ipcidr" | "domain" | "geosite")) => {
                                let values = value.as_sequence().ok_or_else(|| anyhow!("fallback-filter.{key} must be a list"))?.iter()
                                    .map(|value| value.as_str().map(String::from).ok_or_else(|| anyhow!("fallback-filter.{key} entries must be text")))
                                    .collect::<Result<Vec<_>>>()?;
                                match key { "ipcidr" => config.ipcidr = values, "domain" => config.domains = values, _ => config.geosite = values }
                            }
                            _ => issues.push("dns:fallback-filter".into()),
                        }
                    }
                }
                *fallback = Some(config);
            }
            if let Some(mode) = dns.get("enhanced-mode") {
                if mode != "fake-ip" { issues.push("dns:enhanced-mode".into()); }
            }
            if let Some(range) = dns.get("fake-ip-range") {
                replace_general(lines, "fake-ip-range", range.as_str().ok_or_else(|| anyhow!("fake-ip-range must be text"))?)?;
            }
            if let Some(values) = dns.get("proxy-server-nameserver").or_else(|| dns.get("default-nameserver")) {
                replace_general(lines, "dns-bootstrap-server", &yaml_servers(values)?.join(", "))?;
                replace_general(lines, "dns-bootstrap-system-fallback", "true")?;
            }
            if let Some(policy) = dns.get("nameserver-policy") {
                for (condition, values) in policy.as_mapping().ok_or_else(|| anyhow!("nameserver-policy must be a mapping"))? {
                    let condition = condition.as_str().ok_or_else(|| anyhow!("DNS policy key must be text"))?;
                    if let Some(tags) = condition.strip_prefix("geosite:") {
                        for tag in tags.split(',').map(str::trim) {
                            dns_rules.push(crate::dns::RuleConfig {
                                matcher: format!("GEOSITE,{}", crate::geosite::normalize_tag(tag)?),
                                servers: yaml_servers(values)?,
                                outbound: None,
                            });
                        }
                    } else {
                        let matcher = crate::dns::clash_domain_rule(condition)?;
                        dns_rules.push(crate::dns::RuleConfig { matcher, servers: yaml_servers(values)?, outbound: None });
                    }
                }
            }
            if let Some(values) = dns.get("nameserver") {
                dns_rules.push(crate::dns::RuleConfig { matcher: "FINAL".into(), servers: yaml_servers(values)?, outbound: None });
            }
            if let Some(values) = dns.get("fake-ip-filter") {
                let values = values.as_sequence().ok_or_else(|| anyhow!("fake-ip-filter must be a list"))?.iter()
                    .map(|v| v.as_str().ok_or_else(|| anyhow!("fake-ip-filter entries must be text"))).collect::<Result<Vec<_>>>()?;
                let values = values.into_iter().flat_map(|pattern| match pattern.strip_prefix("+.") {
                    Some(domain) => vec![domain.to_string(), format!("*.{domain}")],
                    None => vec![pattern.to_string()],
                }).collect::<Vec<_>>();
                replace_general(lines, "always-real-ip", &values.join(", "))?;
            }
            if let Some(value) = dns.get("respect-rules") { replace_general(lines, "encrypted-dns-follow-outbound-mode", if value.as_bool().ok_or_else(|| anyhow!("respect-rules must be true or false"))? { "true" } else { "false" })?; }
            if let Some(value) = dns.get("ipv6") { replace_general(lines, "dns-ipv6", if value.as_bool().ok_or_else(|| anyhow!("dns.ipv6 must be true or false"))? { "true" } else { "false" })?; }
        }
        if let Some(values) = yaml.get("hosts") {
            for (name, value) in values.as_mapping().ok_or_else(|| anyhow!("hosts must be a mapping"))? {
                let name = name.as_str().ok_or_else(|| anyhow!("Host name must be text"))?;
                let values = if let Some(value) = value.as_str() { vec![value] } else {
                    value.as_sequence().ok_or_else(|| anyhow!("Host value must be text or a list"))?.iter()
                        .map(|v| v.as_str().ok_or_else(|| anyhow!("Host address must be text"))).collect::<Result<Vec<_>>>()?
                };
                hosts.push(format!("{name} = {}", values.join(", ")));
            }
        }
    } else {
        for line in section(body, "[General]") {
            let (key, value) = line.split_once('=').ok_or_else(|| anyhow!("General entries require key=value"))?;
            let (key, value) = (key.trim(), value.trim());
            if PORTABLE_GENERAL.contains(&key) { replace_general(lines, key, value)?; }
            else if !matches!(key, "http-listen" | "socks5-listen" | "api-listen" | "enhanced-mode" | "enhanced-backend" |
                "tun-mtu" | "fake-ip-range" | "hijack-dns" | "tun-included-routes" | "tun-excluded-routes" |
                "http-port" | "socks-port" | "allow-wifi-access" | "wifi-access-http-port" | "wifi-access-socks5-port" |
                "external-controller-access" | "external-controller-tls") {
                        issues.push(format!("setting:{key}"));
            }
        }
    }
    Ok(hosts)
}

pub(crate) fn absolute_reference(source: &str, reference: &str) -> Result<String> {
    if url::Url::parse(reference).is_ok() || std::path::Path::new(reference).is_absolute() { return Ok(reference.into()); }
    let origin = url::Url::parse(source).or_else(|_| url::Url::from_file_path(source).map_err(|_| url::ParseError::RelativeUrlWithoutBase))?;
    Ok(origin.join(reference)?.to_string())
}

fn resource_reference(source: &str, reference: &str, remote: bool) -> Result<String> {
    if reference.starts_with("builtin:") || reference.starts_with("~/") { return Ok(reference.into()); }
    let reference = absolute_reference(source, reference)?;
    if let Ok(url) = url::Url::parse(&reference) {
        if url.scheme() == "file" { return Ok(url.to_file_path().map_err(|_| anyhow!("invalid local resource URL"))?.to_string_lossy().into_owned()); }
        if !remote { bail!("a certificate/key resource is remote; import a local profile with its referenced files, or embed the CA as ca-p12"); }
    }
    Ok(reference)
}

/// References remain relative to the source profile, rather than silently
/// changing meaning when the app saves it into its own profiles directory.
fn rebase_resources(body: &str, source: &str) -> Result<String> {
    let options = regex::Regex::new(r#"(?P<prefix>(?:^|,)\s*(?:private-key|known-hosts|client-cert|client-key|ca-cert)\s*=\s*)(?:"(?P<quoted>[^"]*)"|(?P<plain>[^,]*))"#)?;
    let identity_options = regex::Regex::new(r#"(?P<prefix>(?:^|,)\s*(?:client-cert|client-key|ca-cert)\s*=\s*)(?:"(?P<quoted>[^"]*)"|(?P<plain>[^,]*))"#)?;
    let map_data = regex::Regex::new(r#"(?P<prefix>(?:^|,)\s*data\s*=\s*)(?:"(?P<quoted>[^"]*)"|(?P<plain>[^,]*))"#)?;
    let policy_path = regex::Regex::new(r#"(?P<prefix>\bpolicy-path\s*=\s*)(?:"(?P<quoted>[^"]*)"|(?P<plain>[^,]*))"#)?;
    let mut current = "";
    let mut output = Vec::new();
    for raw in body.split('\n') {
        let line = raw.trim();
        if line.starts_with('[') && line.ends_with(']') { current = line; }
        if line.is_empty() || line.starts_with(['#', ';']) || line.starts_with("//") { output.push(raw.to_string()); continue; }
        let mut rewritten = raw.to_string();
        if matches!(current, "[General]" | "[MITM]") {
            if let Some((key, value)) = line.split_once('=') {
                let (key, value) = (key.trim(), value.trim());
                let binary_db = current == "[General]" && matches!(key, "geoip-db" | "geosite-db" | "asn-db");
                let certificate = current == "[MITM]" && (matches!(key, "ca-cert" | "ca-key") || (key == "ca-p12" && base64::engine::general_purpose::STANDARD.decode(value).is_err()));
                if binary_db || certificate { rewritten = format!("{key} = {}", resource_reference(source, value, binary_db)?); }
            }
        } else if current == "[Rule]" {
            let mut fields: Vec<String> = crate::rule::split_top(line).into_iter().map(String::from).collect();
            if fields.len() > 1 && matches!(fields[0].as_str(), "RULE-SET" | "DOMAIN-SET") {
                fields[1] = resource_reference(source, &fields[1], true)?;
                rewritten = fields.join(",");
            }
        } else if matches!(current, "[Proxy]" | "[Subscription]" | "[Proxy Group]") || (current == "[Map Local]" && line.replace(' ', "").contains("data-type=file")) {
            let ssh = line.split_once('=').is_some_and(|(_, value)| value.split(',').next().is_some_and(|kind| kind.trim().eq_ignore_ascii_case("ssh")));
            let regex = match current {
                "[Proxy]" => if ssh { &options } else { &identity_options },
                "[Subscription]" | "[Proxy Group]" => &policy_path,
                _ => &map_data,
            };
            let mut error = None;
            rewritten = regex.replace_all(raw, |capture: &regex::Captures<'_>| {
                let value = capture.name("quoted").or_else(|| capture.name("plain")).unwrap().as_str().trim();
                match resource_reference(source, value, current != "[Proxy]") {
                    Ok(value) => format!("{}\"{value}\"", &capture["prefix"]),
                    Err(e) => { error = Some(e); capture[0].to_string() }
                }
            }).into_owned();
            if let Some(error) = error { return Err(error); }
        }
        output.push(rewritten);
    }
    Ok(output.join("\n"))
}

pub(crate) fn local_general(local: &str) -> Vec<String> {
    let general = section(local, "[General]");
    if general.is_empty() {
        vec!["http-listen = 127.0.0.1:6252".into(), "socks5-listen = 127.0.0.1:6253".into(), "api-listen = 127.0.0.1:6170".into()]
    } else { general }
}

pub(crate) fn append_section(output: &mut String, name: &str, lines: &[String]) {
    if !lines.is_empty() {
        output.push_str(&format!("\n[{name}]\n{}\n", lines.join("\n")));
    }
}

pub(crate) fn append_dns_rules(output: &mut String, rules: &[crate::dns::RuleConfig]) -> Result<()> {
    let lines = rules.iter().map(serde_json::to_string).collect::<Result<Vec<_>, _>>()?;
    append_section(output, "DNS Rule", &lines);
    Ok(())
}

pub fn convert(body: &str, source: &str, local: &str) -> Result<String> {
    convert_named(body, source, local, "导入来源")
}

/// Explicit subscription import: only nodes are portable. Foreign DNS, listeners,
/// rules and groups are not silently treated as equivalent local settings.
pub fn convert_nodes_named(body: &str, source: &str, local: &str, base: &Path, name: &str) -> Result<String> {
    if name.trim().is_empty() || name != name.trim() || name.contains(['|', ',', '=', '"', '\r', '\n'])
        || name.starts_with(['#', ';', '[', '@']) || name.starts_with("//") || matches!(name, "DIRECT" | "REJECT") {
        bail!("invalid subscription name");
    }
    if source.contains(['"', '\r', '\n']) { bail!("source address contains unsupported quotes or newlines"); }
    let (parsed_nodes, skipped, _) = crate::subscription::parse_with_metadata(&decoded(body), source);
    let mut nodes = Vec::new();
    let mut node_names = HashSet::new();
    let mut invalid_count = skipped.len();
    for (node_name, def) in parsed_nodes {
        if !node_names.insert(node_name.clone()) { invalid_count += 1; continue; }
        let mut candidate = vec![(node_name.clone(), def.clone())];
        if crate::subscription::resolve_source_paths(&mut candidate, source, base).is_err()
            || crate::router::Router::new(&Config { proxies: candidate, rules: vec![Rule::parse("FINAL,REJECT")?], ..Config::default() }).is_err() {
            invalid_count += 1;
            continue;
        }
        nodes.push((node_name, def));
    }
    if nodes.is_empty() { bail!("source has no supported nodes"); }
    let config = Config { proxies: nodes, rules: vec![Rule::parse("FINAL,REJECT")?], ..Config::default() };
    crate::router::Router::new(&config)?;
    let general = local_general(local);
    let mut output = format!("# Node subscription import\n[General]\n{}\n", general.join("\n"));
    for name in ["[Host]", "[Network DNS]", "[DNS Fallback]"] {
        let lines = section(local, name);
        if !lines.is_empty() {
            output.push_str(&format!("\n{name}\n{}\n", lines.join("\n")));
        }
    }
    let mut dns_rules = section(local, "[DNS Rule]").iter()
        .map(|line| serde_json::from_str::<crate::dns::RuleConfig>(line))
        .collect::<Result<Vec<_>, _>>()?;
    for rule in &mut dns_rules {
        if let Some(outbound) = rule.outbound.as_mut().filter(|p| !matches!(p.as_str(), "DIRECT" | "REJECT")) {
            *outbound = "默认出口".into();
        }
    }
    append_dns_rules(&mut output, &dns_rules)?;
    output.push_str(&format!("\n[Subscription]\n{name} = policy-path=\"{source}\"\n\n[Proxy Group]\n默认出口 = select, use={name}\n\n[Rule]\nFINAL,默认出口\n"));
    let checked = Config::parse(&output)?;
    validate_imported_fallback(&checked)?;
    if invalid_count > 0 {
        let mut counts = std::collections::BTreeMap::new();
        counts.insert("node:unsupported", invalid_count);
        output.push_str(&format!("\n# sluice-import-issues: {}\n", serde_json::to_string(&counts)?));
    }
    Ok(output)
}

fn validate_source(source: &str, source_name: &str) -> Result<()> {
    if source.contains(['"', '\r', '\n']) { bail!("source address contains unsupported quotes or newlines"); }
    if source_name.trim().is_empty() || source_name != source_name.trim() || source_name.contains(['|', ',', '=', '"', '\r', '\n'])
        || source_name.starts_with(['#', ';', '[', '@']) || source_name.starts_with("//") || matches!(source_name, "DIRECT" | "REJECT") {
        bail!("invalid subscription name");
    }
    Ok(())
}

fn safe_issue_key(family: &str, key: &str) -> String {
    let key = if !key.is_empty() && key.len() <= 48 && key.bytes().all(|byte|
        byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_')) { key } else { "other" };
    format!("{family}:{key}")
}

pub fn convert_named(body: &str, source: &str, local: &str, source_name: &str) -> Result<String> {
    let body = decoded(body);
    if crate::singbox_nodes::looks_like(&body) {
        validate_source(source, source_name)?;
        return crate::singbox_profile::convert(&body, source, local, source_name);
    }
    let body = rebase_resources(&body, source)?;
    if body.lines().any(|line| line.trim() == "[Subscription]") || section(&body, "[General]").iter().any(|l| l.split('=').next().is_some_and(|k| k.trim() == "api-listen")) {
        Config::parse(&body)?;
        return Ok(body);
    }
    let mut issues = Vec::new();
    if !crate::yaml_nodes::looks_like(&body) && body.lines().any(|line| {
        let line = line.trim(); line.starts_with('[') && line.ends_with(']')
    }) { issues.extend(reject_unimported_sections(&body)?); }
    validate_source(source, source_name)?;
    let (parsed_nodes, skipped, notices) = crate::subscription::parse_with_metadata(&body, source);
    let notice_names: HashSet<_> = notices.iter().map(String::as_str).collect();
    issues.extend(skipped.iter().map(|_| "node:unsupported".to_string()));
    let group_defs = match crate::subscription::parse_group_defs_report(source_name, &body, true) {
        Ok((groups, skipped)) => {
            for _ in 0..skipped { issues.push("group:unsupported".into()); }
            groups
        }
        Err(_) => { issues.push("groups:unsupported".into()); Vec::new() }
    };
    let mut checked_names = HashSet::new();
    let mut nodes = Vec::new();
    for (name, def) in parsed_nodes {
        if !checked_names.insert(name.clone()) {
            issues.push("node:duplicate-name".into());
            continue;
        }
        let mut candidate = vec![(name.clone(), def.clone())];
        if crate::subscription::resolve_source_paths(&mut candidate, source, Path::new(".")).is_err()
            || crate::router::Router::new(&Config { proxies: candidate, rules: vec![Rule::parse("FINAL,REJECT")?], ..Config::default() }).is_err() {
            issues.push("node:invalid".into());
            continue;
        }
        nodes.push((name, def));
    }
    let node_names: HashSet<_> = nodes.iter().map(|(name, _)| name.as_str()).collect();
    if node_names.len() != nodes.len() { bail!("profile contains duplicate node names"); }
    let mut unique_groups = HashSet::new();
    let group_defs = group_defs.into_iter().filter(|group| {
        let unique = unique_groups.insert(group.name.clone());
        if !unique { issues.push("group:duplicate-name".into()); }
        unique
    }).collect::<Vec<_>>();
    let group_defs = group_defs.into_iter().filter(|group| {
        let portable = group.policy_path.is_none() && group.sources.is_empty();
        if !portable { issues.push("group:nested-source".into()); }
        portable
    }).collect::<Vec<_>>();
    let mut usable_groups: HashSet<String> = group_defs.iter().map(|group| group.name.clone()).collect();
    loop {
        let before = usable_groups.len();
        let available = usable_groups.clone();
        usable_groups.retain(|name| group_defs.iter().find(|group| &group.name == name).is_some_and(|group| {
            let valid = |member: &str| matches!(member, "DIRECT" | "REJECT") || node_names.contains(member) || available.contains(member);
            match &group.kind {
                GroupKind::Subnet { default, entries } => valid(default) && entries.iter().all(|(_, policy)| valid(policy)),
                _ => true,
            }
        }));
        if usable_groups.len() == before { break; }
    }
    if usable_groups.len() != group_defs.len() { issues.push("group:missing-member".into()); }
    let group_defs = group_defs.into_iter().filter_map(|mut group| {
        if !usable_groups.contains(&group.name) { return None; }
        group.options.retain(|member| {
            let valid = matches!(member.as_str(), "DIRECT" | "REJECT") || node_names.contains(member.as_str()) || usable_groups.contains(member);
            if !valid && !notice_names.contains(member.as_str()) { issues.push("group:missing-member".into()); }
            valid
        });
        Some(group)
    }).collect::<Vec<_>>();
    let mut topology = Config { subscription_nodes: nodes.iter().map(|(name, def)| crate::subscription::SubscriptionNode {
        id: node_reference(source_name, name), name: name.clone(), source: source_name.into(),
        kind: String::new(), server: String::new(), port: 0, aliases: Vec::new(), udp: def.udp_enabled(),
    }).collect(), ..Config::default() };
    crate::subscription::import_group_defs(&mut topology, source_name, group_defs)?;
    if nodes.is_empty() && topology.groups.is_empty() { bail!("source has no supported nodes or policy groups"); }
    // Imported groups become local groups under their upstream names.
    let owned = owned_names(&topology.groups, source_name);
    let group_ids: HashSet<_> = owned.values().cloned().collect();
    let own = |reference: &str| owned.get(reference).cloned().unwrap_or_else(|| reference.to_string());
    let yaml: Option<serde_yaml::Value> = if crate::yaml_nodes::looks_like(&body) { Some(serde_yaml::from_str(&body)?) } else { None };
    let rules: Vec<String> = if yaml.as_ref().and_then(|value| value.get("mode")).and_then(serde_yaml::Value::as_str).is_some_and(|mode| mode != "rule") {
        Vec::new()
    } else if let Some(yaml) = &yaml {
        yaml.get("rules").and_then(serde_yaml::Value::as_sequence).map(|items| items.iter().filter_map(|value| {
            match value.as_str() {
                Some(rule) => Some(rule.to_string()),
                None => { issues.push("rule:invalid-entry".into()); None }
            }
        }).collect()).unwrap_or_default()
    } else { section(&body, "[Rule]") };
    let mut converted = Vec::new();
    let mut has_final = false;
    for line in rules {
        let mut fields: Vec<String> = crate::rule::split_top(&line).into_iter().map(String::from).collect();
        if fields.first().is_some_and(|v| v.eq_ignore_ascii_case("MATCH")) { fields[0] = "FINAL".into(); }
        let parsed = match Rule::parse(&fields.join(",")) {
            Ok(rule) => rule,
            Err(_) => { issues.push("rule:unsupported".into()); continue; }
        };
        let is_final = fields[0].eq_ignore_ascii_case("FINAL");
        let index = if is_final { 1 } else { 2 };
        fields[index] = match parsed.policy.as_str() {
            "DIRECT" | "REJECT" => parsed.policy.clone(),
            name if group_ids.contains(&own(&group_reference(source_name, name))) => own(&group_reference(source_name, name)),
            name if node_names.contains(name) => node_reference(source_name, name),
            _ => { issues.push("rule:missing-policy".into()); continue; }
        };
        has_final |= is_final;
        if fields[0].eq_ignore_ascii_case("GEOIP") {
            if let Some(db) = yaml.as_ref().and_then(|yaml| yaml.get("geox-url")).and_then(|geo| geo.get("geoip")).and_then(serde_yaml::Value::as_str) {
                fields[0] = "GEOIP-DAT".into();
                fields[1] = format!("{}|{}", absolute_reference(source, db)?, fields[1]);
            }
        }
        if matches!(fields[0].as_str(), "RULE-SET" | "DOMAIN-SET" | "CIDR-SET") {
            if let Some(provider) = yaml.as_ref().and_then(|v| v.get("rule-providers")).and_then(|v| v.get(&fields[1])) {
                let behavior = provider.get("behavior").and_then(serde_yaml::Value::as_str).unwrap_or("classical");
                match behavior { "domain" => fields[0] = "DOMAIN-SET".into(), "ipcidr" => fields[0] = "CIDR-SET".into(), "classical" => {}, _ => { issues.push("rule-provider:behavior".into()); continue; } }
                let Some(reference) = provider.get("url").or_else(|| provider.get("path")).and_then(serde_yaml::Value::as_str) else {
                    issues.push("rule-provider:reference".into());
                    continue;
                };
                fields[1] = absolute_reference(source, reference)?;
            } else { fields[1] = absolute_reference(source, &fields[1])?; }
        }
        converted.push(fields.join(","));
    }
    let mut general = local_general(local);
    let mut dns_rules = Vec::new();
    let mut fallback = None;
    let mut imported_general = general.clone();
    let mut imported_dns_rules = dns_rules.clone();
    let mut imported_fallback = fallback.clone();
    let hosts = match portable_settings(&body, source, yaml.as_ref(), &mut imported_general, &mut imported_dns_rules, &mut imported_fallback, &mut issues) {
        Ok(hosts) => {
            if imported_fallback.as_ref().is_some_and(|value| {
                crate::dns::validate_fallback_config(value).is_err() ||
                    (value.geoip && !value.geoip_code.eq_ignore_ascii_case("CN") &&
                        !imported_general.iter().any(|line| line.split_once('=').is_some_and(|(key, db)|
                            key.trim() == "geoip-db" && db.trim() != "builtin:cn")))
            }) {
                issues.push("dns:fallback-invalid".into());
                imported_fallback = None;
            }
            general = imported_general;
            dns_rules = imported_dns_rules;
            fallback = imported_fallback;
            hosts
        }
        Err(_) => {
            issues.push("settings:invalid".into());
            Vec::new()
        }
    };
    if yaml.is_some() && general.iter().all(|line| !line.starts_with("geoip-db")) && converted.iter().any(|line| line.starts_with("GEOIP,CN,")) {
        replace_general(&mut general, "geoip-db", "builtin:cn")?;
    }
    let general = general.join("\n");
    let mut output = format!("# Imported profile: local device settings retained; groups and rules copied as editable local entries.\n[General]\n{general}\n\n[Subscription]\n{source_name} = policy-path=\"{source}\"\n");
    let mut groups: Vec<String> = topology.groups.iter().map(|g| group_line(g, &own)).collect();
    if !has_final {
        let group = topology.groups.first().map_or_else(|| format!("默认出口 = select, use={source_name}"), |g| format!("默认出口 = select, {}", own(&g.name)));
        groups.push(group);
        converted.push("FINAL,默认出口".into());
    }
    if !groups.is_empty() { output.push_str(&format!("\n[Proxy Group]\n{}\n", groups.join("\n"))); }
    output.push_str(&format!("\n[Rule]\n{}\n", converted.join("\n")));
    if !hosts.is_empty() { output.push_str(&format!("\n[Host]\n{}\n", hosts.join("\n"))); }
    append_dns_rules(&mut output, &dns_rules)?;
    if let Some(fallback) = fallback { append_section(&mut output, "DNS Fallback", &[serde_json::to_string(&fallback)?]); }
    for name in ["Host", "Network DNS", "DNS Rule", "DNS Fallback", "MITM", "URL Rewrite", "Header Rewrite", "Body Rewrite", "Map Local"] {
        let lines = section(&body, &format!("[{name}]"));
        if !lines.is_empty() { output.push_str(&format!("\n[{name}]\n{}\n", lines.join("\n"))); }
    }
    if !issues.is_empty() {
        let mut counts = std::collections::BTreeMap::<String, usize>::new();
        for issue in issues {
            let category = match issue.split_once(':') {
                Some(("group", "missing-member")) => "group:missing-member".to_string(),
                Some(("group", "duplicate-name")) => "group:duplicate-name".to_string(),
                Some(("group", "nested-source")) => "group:unsupported".to_string(),
                Some(("rule", "missing-policy")) => "rule:missing-policy".to_string(),
                Some(("rule-provider", _)) => "rule-provider:unsupported".to_string(),
                Some(("setting", key)) => safe_issue_key("setting", key),
                Some(("dns", key)) => safe_issue_key("dns", key),
                Some(("section", key)) => safe_issue_key("section", key),
                Some(("settings", _)) => "setting:invalid".to_string(),
                Some(("sniffer", _)) => "sniffer:unsupported".to_string(),
                Some(("node", _)) => "node:unsupported".to_string(),
                Some(("group", _)) | Some(("groups", _)) => "group:unsupported".to_string(),
                Some(("rule", _)) => "rule:unsupported".to_string(),
                _ => "other:unsupported".to_string(),
            };
            *counts.entry(category).or_default() += 1;
        }
        let encoded = serde_json::to_string(&counts)?;
        output.push_str(&format!("\n# sluice-import-issues: {encoded}\n"));
    }
    let checked = Config::parse(&output)?;
    validate_imported_fallback(&checked)?;
    Ok(output)
}

fn validate_imported_fallback(config: &Config) -> Result<()> {
    if let Some(fallback) = &config.dns_fallback {
        crate::dns::validate_fallback_config(fallback)?;
        if fallback.geoip && !fallback.geoip_code.eq_ignore_ascii_case("CN")
            && config.general.geoip_db.as_deref().is_none_or(|path| path == "builtin:cn") {
            bail!("DNS fallback geoip_code {} requires a full geoip-db", fallback.geoip_code);
        }
    }
    Ok(())
}

/// `@Source/group/Name` → `Name`, made unique against built-ins and each other.
fn owned_names(groups: &[GroupDef], source: &str) -> std::collections::HashMap<String, String> {
    let prefix = group_reference(source, "");
    let mut taken: HashSet<String> = ["DIRECT", "REJECT", "默认出口"].into_iter().map(String::from).collect();
    groups.iter().map(|g| {
        let base = g.name.strip_prefix(&prefix).map(unescape)
            .unwrap_or_else(|| g.name.clone()).replace([',', '=', '"', '\r', '\n'], " ");
        let mut name = base.trim().to_string();
        if name.is_empty() || name.starts_with('@') { name = format!("策略组 {}", taken.len()); }
        let mut unique = name.clone();
        let mut i = 2;
        while !taken.insert(unique.clone()) { unique = format!("{name} {i}"); i += 1; }
        (g.name.clone(), unique)
    }).collect()
}

/// Undoes the `%XX` escaping of reference components.
fn unescape(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(b) = u8::from_str_radix(&value[i + 1..i + 3], 16) { out.push(b); i += 3; continue; }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// A local `[Proxy Group]` line; members that are imported groups use their local names.
fn group_line(group: &GroupDef, local: &dyn Fn(&str) -> String) -> String {
    if let GroupKind::Subnet { default, entries } = &group.kind {
        let mut parts = vec!["subnet".to_string(), format!("default={}", local(default))];
        parts.extend(entries.iter().map(|(condition, policy)| format!("{condition}={}", local(policy))));
        return format!("{} = {}", local(&group.name), parts.join(", "));
    }
    let mut parts = vec![match group.kind {
        GroupKind::Select => "select", GroupKind::UrlTest { .. } => "url-test",
        GroupKind::Fallback => "fallback", GroupKind::LoadBalance => "load-balance", GroupKind::Relay => "relay",
        GroupKind::Smart { .. } => "smart", GroupKind::Subnet { .. } => unreachable!(),
    }.to_string()];
    parts.extend(group.options.iter().map(|o| local(o)));
    if let GroupKind::Smart { priorities } = &group.kind {
        if !priorities.is_empty() { parts.push(format!("policy-priority=\"{}\"", priorities.iter().map(|(pattern, factor)| format!("{pattern}:{factor}")).collect::<Vec<_>>().join(";"))); }
    }
    if group.persistent { parts.push("persistent=true".into()); }
    if let Some(strategy) = group.strategy { parts.push(format!("strategy={}", strategy.name())); }
    if !matches!(group.kind, GroupKind::Select) || group.url != crate::config::DEFAULT_TEST_URL {
        parts.push(format!("url=\"{}\"", group.url));
    }
    if !matches!(group.kind, GroupKind::Select) {
        parts.push(format!("interval={}", group.interval_secs));
    }
    if let GroupKind::UrlTest { tolerance_ms } = group.kind { parts.push(format!("tolerance={tolerance_ms}")); }
    format!("{} = {}", local(&group.name), parts.join(", "))
}

#[cfg(test)]
mod tests {
    use super::*;
    const BASE: &str = "[General]\napi-listen = 127.0.0.1:6170\nenhanced-mode = false\n[Rule]\nFINAL,DIRECT\n";
    const SOURCE: &str = "proxies:\n  - {name: HK, type: trojan, server: hk.example, port: 443, password: fixture}\nproxy-groups:\n  - {name: Main, type: select, proxies: [HK, DIRECT]}\nrules:\n  - DOMAIN-SUFFIX,office.test,Main\n  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve\n  - MATCH,Main\n";

    #[tokio::test]
    async fn imported_live_local_source_keeps_ssh_and_mtls_assets_relative_to_that_source() {
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-import-assets-{}", rand::random::<u64>())));
        let source_dir = root.join("source");
        let profiles = root.join("profiles");
        std::fs::create_dir_all(&source_dir).unwrap();
        std::fs::create_dir_all(&profiles).unwrap();
        std::fs::create_dir_all(source_dir.join("keys")).unwrap();
        let key = rcgen::KeyPair::generate().unwrap();
        let cert = rcgen::CertificateParams::new(vec!["localhost".into()]).unwrap().self_signed(&key).unwrap();
        std::fs::write(source_dir.join("keys/client.pem"), cert.pem()).unwrap();
        std::fs::write(source_dir.join("keys/client.key"), key.serialize_pem()).unwrap();
        std::fs::write(source_dir.join("keys/ca.pem"), cert.pem()).unwrap();
        let body = "[Proxy]\nSSH = ssh,127.0.0.1,22,username=user,private-key=keys/id,known-hosts=keys/known_hosts\nMasque = masque,127.0.0.1,443,local-address=auto,client-cert=keys/client.pem,client-key=keys/client.key,ca-cert=keys/ca.pem\n[Proxy Group]\nMain = select,SSH,Masque\n[Rule]\nFINAL,Main\n";
        let source = source_dir.join("original.conf");
        std::fs::write(&source, body).unwrap();
        let source = url::Url::from_file_path(source).unwrap();
        let converted = convert(body, source.as_str(), BASE).unwrap();
        let target = profiles.join("imported.conf");
        std::fs::write(&target, &converted).unwrap();
        let (cfg, _) = crate::reload::build(Config::parse(&converted).unwrap(), target.to_str().unwrap(), false).await.unwrap();
        for (name, proxy) in &cfg.proxies {
            let line = proxy.to_line(name);
            assert!(line.contains(source_dir.to_str().unwrap()), "{line}");
            assert!(!line.contains(profiles.to_str().unwrap()), "{line}");
        }
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn whole_profile_keeps_smart_priority_and_ordered_subnet_mappings() {
        let source = "[Proxy]\nHK = trojan,hk.example,443,password=fixture\nJP = trojan,jp.example,443,password=fixture\n[Proxy Group]\nSmart = smart,HK,JP,policy-priority=\"^HK$:0.8\"\nNetwork = subnet,SSID:Office-*=Smart,TYPE:WIFI=JP,default=DIRECT\n[Rule]\nFINAL,Network\n";
        let converted = convert(source, "https://example.test/profile", BASE).unwrap();
        let cfg = Config::parse(&converted).unwrap();
        let smart = cfg.groups.iter().find(|g| g.name == "Smart").unwrap();
        assert!(matches!(&smart.kind, GroupKind::Smart { priorities } if priorities == &vec![("^HK$".into(), 0.8)]));
        let network = cfg.groups.iter().find(|g| g.name == "Network").unwrap();
        let GroupKind::Subnet { default, entries } = &network.kind else { panic!() };
        assert_eq!(default, "DIRECT");
        assert_eq!(entries[0], ("SSID:Office-*".into(), "Smart".into()));
        assert!(entries[1].1.ends_with("/JP"));
    }

    #[test]
    fn preserves_ini_dns_host_mitm_and_rewrites_in_whole_profile() {
        let source = "[General]\ndns-server = 1.1.1.1\nipv6 = false\nhttp-port = 9999\n[Proxy]\nHK = trojan, hk.example, 443, password=fixture\n[Proxy Group]\nMain = select, HK, DIRECT\n[Host]\ninternal.example = 10.0.0.1\n[MITM]\nhostname = *.example.com\nca-p12 = Zml4dHVyZQ==\nh2 = true\n[URL Rewrite]\n^https://example.com/old https://example.com/new 302\n[Header Rewrite]\nhttp-request ^https://example.com/ header-add X-Test yes\n[Body Rewrite]\nhttp-response ^https://example.com/ old new\n[Map Local]\n^https://example.com/local data-type=text, data=fixture\n[Rule]\nFINAL,Main\n";
        let imported = convert(source, "https://example.test/config", BASE).unwrap();
        let cfg = Config::parse(&imported).unwrap();
        assert_eq!(cfg.general.dns_server, ["1.1.1.1"]);
        assert_eq!(cfg.general.ipv6, Some(false));
        assert_eq!(cfg.general.api_listen.as_deref(), Some("127.0.0.1:6170"));
        assert_eq!(cfg.hosts, [("internal.example".into(), "10.0.0.1".into())]);
        assert_eq!(cfg.mitm.ca_p12.as_deref(), Some("Zml4dHVyZQ=="));
        assert_eq!(cfg.rewrites.url.len(), 1);
        assert_eq!(cfg.rewrites.header.len(), 1);
        assert_eq!(cfg.rewrites.body.len(), 1);
        assert_eq!(cfg.rewrites.local.len(), 1);
        assert!(!imported.contains("http-port = 9999"));
    }

    #[test]
    fn preserves_yaml_dns_hosts_and_reports_untranslated_active_features() {
        let source = format!("{SOURCE}\nipv6: false\nlog-level: warning\nhosts:\n  internal.example: 10.0.0.1\ndns:\n  enable: true\n  nameserver: [1.1.1.1, 'https://dns.example/query']\n  fake-ip-filter: ['*.local']\n  respect-rules: true\n");
        let cfg = Config::parse(&convert(&source, "https://example.test/profile", BASE).unwrap()).unwrap();
        assert_eq!(cfg.dns_rules[0].servers, ["1.1.1.1", "https://dns.example/query"]);
        assert_eq!(cfg.dns_rules[0].matcher, "FINAL");
        assert!(cfg.general.encrypted_dns_follow_outbound_mode);
        assert_eq!(cfg.general.always_real_ip, ["*.local"]);
        assert_eq!(cfg.general.ipv6, Some(false));
        assert_eq!(cfg.hosts.len(), 1);
        for unsupported in [format!("{SOURCE}\nscript: {{code: 'something'}}\n"),
            format!("{SOURCE}\ndns: {{unsupported-setting: {{}}}}\n"),
            SOURCE.replace("proxies: [HK, DIRECT]", "proxies: [HK, Missing]"),
            SOURCE.replace("type: trojan", "type: unsupported") ] {
            let imported = convert(&unsupported, "https://example.test/profile", BASE).unwrap();
            assert!(imported.contains("sluice-import-issues"), "{unsupported}");
        }
        for option in ["dialer-proxy: Other", "smux: {enabled: true}", "interface-name: en1", "routing-mark: 42"] {
            let unsupported = SOURCE.replace("password: fixture", &format!("password: fixture, {option}"))
                .replace("proxy-groups:", "  - {name: Good, type: trojan, server: good.example, port: 443, password: fixture}\nproxy-groups:");
            assert!(convert(&unsupported, "https://example.test/profile", BASE).unwrap().contains("sluice-import-issues"));
        }
    }

    #[test]
    fn native_import_rebases_resources_without_modifying_wireguard_inline_keys() {
        let text = format!("{BASE}[General]\ngeosite-db = ./geo.dat\n[Subscription]\nAir = policy-path=../subs/nodes.txt\n[MITM]\nca-cert = ./ca.crt\nca-key = ./ca.key\n[Map Local]\n^https://example.com/ data-type=file, data=assets/body.bin\n[Proxy]\nWG=wireguard,wg.example,51820,private-key=BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc=,public-key=CQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQk=,local-address=10.7.0.2/32\n");
        let imported = convert(&text, "file:///tmp/source/config.conf", "").unwrap();
        assert!(imported.contains("geosite-db = /tmp/source/geo.dat"));
        assert!(imported.contains("policy-path=\"/tmp/subs/nodes.txt\""));
        assert!(imported.contains("ca-cert = /tmp/source/ca.crt"));
        assert!(imported.contains("data=\"/tmp/source/assets/body.bin\""));
        assert!(imported.contains("private-key=BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc="));
    }

    #[test]
    fn imports_ini_sections_independently_and_reports_unconverted_sections() {
        let source = "[Proxy]\nP = trojan, host, 443, password=x\n[Rule]\nFINAL,P\n[Script]\ncron = type=cron,script-path=test.js\n";
        let imported = convert(source, "https://example.test/profile", BASE).unwrap();
        assert!(imported.contains("sluice-import-issues"));
        assert!(imported.contains("FINAL,@导入来源/P"));
        assert!(!imported.contains("script-path"));
    }

    #[test]
    fn imports_source_rules_as_a_separate_profile_and_preserves_options_and_device_settings() {
        let imported = convert(SOURCE, "https://example.test/config", BASE).unwrap();
        let cfg = Config::parse(&imported).unwrap();
        assert_eq!(cfg.providers.len(), 1);
        assert_eq!(cfg.general.api_listen.as_deref(), Some("127.0.0.1:6170"));
        assert!(!cfg.general.enhanced_mode);
        assert_eq!(cfg.rules[0].policy, "Main");
        assert_eq!(cfg.rules[2].policy, "Main");
        assert_eq!(cfg.groups[0].name, "Main");
        assert_eq!(cfg.groups[0].options, ["@导入来源/HK", "DIRECT"]);
        assert!(!cfg.providers[0].import_groups);
        assert!(!imported.contains("@导入来源/group/"));
        assert!(imported.contains("IP-CIDR,10.0.0.0/8,DIRECT,no-resolve"));
        assert!(!imported.contains("FINAL,DIRECT"));
        assert!(BASE.contains("FINAL,DIRECT"));
    }

    #[test]
    fn profile_name_becomes_the_converted_subscription_identity() {
        let imported = convert_named(SOURCE, "https://example.test/config", BASE, "工作 A").unwrap();
        let cfg = Config::parse(&imported).unwrap();
        assert_eq!(cfg.providers[0].name, "工作 A");
        assert_eq!(cfg.groups[0].options, ["@工作%20A/HK", "DIRECT"]);
        assert_eq!(cfg.rules[0].policy, "Main");
        for invalid in ["", "A|B", "A,B", "#comment", "DIRECT"] {
            assert!(convert_named(SOURCE, "https://example.test/config", BASE, invalid).is_err());
        }
        assert_eq!(convert_named(BASE, "file:///tmp/original.conf", "", "工作 A").unwrap(), BASE);
    }

    #[test]
    fn preserves_manual_groups_test_url_and_explicit_direct_only_members() {
        let source = SOURCE.replace("{name: Main, type: select, proxies: [HK, DIRECT]}",
            "{name: Main, type: select, proxies: [HK, DIRECT], url: 'https://probe.example/check'}\n  - {name: Vietnam, type: select, proxies: [DIRECT]}");
        let cfg = Config::parse(&convert(&source, "https://example.test/config", BASE).unwrap()).unwrap();
        assert_eq!(cfg.groups[0].url, "https://probe.example/check");
        assert_eq!(cfg.groups[1].options, ["DIRECT"]);
        assert_eq!(cfg.groups[1].name, "Vietnam");
    }

    #[test]
    fn metadata_members_do_not_remove_their_groups_or_rules() {
        let source = "proxies:\n  - {name: HK, type: trojan, server: hk.example, port: 443, password: fixture}\n  - {name: Notice, type: trojan, server: 1.1.1.1, port: 443, password: fixture}\nproxy-groups:\n  - {name: Main, type: select, proxies: [HK, Notice, DIRECT]}\nrules: ['DOMAIN-SUFFIX,office.test,Main', 'MATCH,Main']\n";
        let imported = convert(source, "https://example.test/profile", BASE).unwrap();
        let config = Config::parse(&imported).unwrap();
        assert_eq!(config.groups[0].options, ["@导入来源/HK", "DIRECT"]);
        assert_eq!(config.rules.len(), 2);
        assert!(!imported.contains("group:missing-member"));
    }

    #[test]
    fn imported_issue_keys_cannot_contain_source_values() {
        let source = format!("{SOURCE}\nsecret.example/credential: true\n");
        let imported = convert(&source, "https://example.test/profile", BASE).unwrap();
        let issue_line = imported.lines().find(|line| line.starts_with("# sluice-import-issues:")).unwrap();
        assert!(issue_line.contains("setting:other"));
        assert!(!issue_line.contains("secret.example"));
        assert_eq!(safe_issue_key("setting", "experimental"), "setting:experimental");
    }

    #[test]
    fn client_wrapper_metadata_does_not_create_compatibility_notices() {
        let source = format!("{SOURCE}\ncfw-a: true\ncfw-b: example\n");
        let imported = convert(&source, "https://example.test/profile", BASE).unwrap();
        assert!(!imported.contains("sluice-import-issues"));
    }

    #[test]
    fn native_profiles_keep_their_own_rules_and_settings() {
        assert_eq!(convert(BASE, "file:///tmp/original.conf", "").unwrap(), BASE);
        let invalid = SOURCE.replace("DOMAIN-SUFFIX,office.test,Main", "UNSUPPORTED,office.test,Main");
        assert!(convert(&invalid, "https://example.test/config", BASE).unwrap().contains("sluice-import-issues"));
        let missing = SOURCE.replace("MATCH,Main", "MATCH,Unknown");
        assert!(convert(&missing, "https://example.test/config", BASE).unwrap().contains("sluice-import-issues"));
    }

    #[test]
    fn imports_native_geosite_without_rewriting_or_dropping_rules() {
        let source = SOURCE.replace("  - MATCH,Main", "  - GEOSITE,category-ads-all,REJECT\n  - GEOSITE,google@cn,Main\n  - MATCH,Main");
        let imported = convert_named(&source, "https://example.test/config", BASE, "工作").unwrap();
        assert!(imported.contains("GEOSITE,category-ads-all,REJECT\n"));
        assert!(imported.contains("GEOSITE,google@cn,Main\n"));
        let cfg = Config::parse(&imported).unwrap();
        assert_eq!(cfg.rules.len(), 5);
        assert!(matches!(&cfg.rules[2].matcher, crate::rule::Matcher::GeoSite { tag, .. } if tag == "category-ads-all"));
        assert_eq!(cfg.rules[2].policy, "REJECT");
    }

    #[test]
    fn yaml_network_conditions_import_as_protocol_matches() {
        let source = SOURCE.replace("  - MATCH,Main", "  - AND,((NETWORK,udp),(DST-PORT,443)),REJECT\n  - MATCH,Main");
        let imported = convert(&source, "https://example.test/config", BASE).unwrap();
        assert!(imported.contains("AND,((NETWORK,udp),(DST-PORT,443)),REJECT"));
        let cfg = Config::parse(&imported).unwrap();
        assert_eq!(cfg.rules[2].matcher.to_string(), "AND,((PROTOCOL,UDP),(DST-PORT,443))");
    }

    #[test]
    fn creates_an_explicit_default_for_a_node_only_subscription() {
        let text = "HK = trojan, hk.example, 443, password=fixture\n";
        let imported = convert(text, "https://example.test/nodes", BASE).unwrap();
        let cfg = Config::parse(&imported).unwrap();
        assert_eq!(cfg.groups[0].sources, ["导入来源"]);
        assert_eq!(cfg.rules.last().unwrap().policy, "默认出口");
    }

    #[test]
    fn explicit_node_import_keeps_local_dns_and_reports_unsupported_nodes() {
        let source = "proxies:\n- {name: Node, type: anytls, server: test.example, port: 443, password: secret, padding-scheme: 'stop=2\\n0=18-18\\n1=100-200'}\ndns: {nameserver-policy: {geosite: invalid}}\nrules: [MATCH,Unknown]\n";
        let local = format!("{BASE}\n[Host]\nlocal.test = 192.0.2.1\n[Network DNS]\nSSID:Office = 192.0.2.53\n");
        let imported = convert_nodes_named(source, "https://subscription.example/anytls", &local, Path::new("."), "测试订阅").unwrap();
        let cfg=Config::parse(&imported).unwrap();
        assert_eq!(cfg.general.api_listen.as_deref(), Some("127.0.0.1:6170"));
        assert_eq!(cfg.hosts, [("local.test".into(), "192.0.2.1".into())]);
        assert_eq!(cfg.network_dns, [("SSID:Office".into(), "192.0.2.53".into())]);
        assert_eq!(cfg.rules.len(),1); assert_eq!(cfg.rules[0].policy,"默认出口");
        assert!(!imported.contains("Unknown")); assert!(!imported.contains("nameserver-policy"));
        assert!(convert(source,"https://subscription.example/anytls",BASE).unwrap().contains("sluice-import-issues"));
        assert!(convert_nodes_named(&source.replace("password: secret","password: secret, multiplex: true"),"https://subscription.example/anytls",BASE,Path::new("."),"测试订阅").is_err());
    }

    #[test]
    fn singbox_node_and_profile_import_share_the_live_source_and_keep_distinct_routes() {
        let source = r#"{"outbounds":[{"type":"anytls","tag":"Node","server":"test.example","server_port":443,"password":"secret","tls":{"enabled":true}}],"route":{"final":"Node"},"dns":{"servers":[]}}"#;
        let imported=convert_nodes_named(source,"https://subscription.example/?type=singbox",BASE,Path::new("."),"测试订阅").unwrap();
        let cfg=Config::parse(&imported).unwrap();
        assert_eq!(cfg.providers[0].path,"https://subscription.example/?type=singbox");
        assert_eq!(cfg.groups[0].sources,["测试订阅"]);
        let profile = convert(source, "https://subscription.example/?type=singbox", BASE).unwrap();
        let cfg = Config::parse(&profile).unwrap();
        assert_eq!(cfg.rules[0].policy, node_reference("导入来源", "Node"));
    }

    #[tokio::test]
    async fn singbox_wireguard_endpoint_builds_in_both_import_modes() {
        let body = r#"{
            "endpoints":[{"type":"wireguard","tag":"Tunnel","address":["10.7.0.2/32"],
              "private_key":"BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc=",
              "peers":[{"address":"proxy.test","port":51820,
                "public_key":"CQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQk=",
                "allowed_ips":["0.0.0.0/0"]}]}],
            "route":{"final":"Tunnel"}
        }"#;
        let path = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-import-{}.json", rand::random::<u64>())));
        std::fs::write(&path, body).unwrap();
        let source = url::Url::from_file_path(&*path).unwrap();
        let base = path.parent().unwrap();
        for full in [false, true] {
            let text = if full { convert_named(body, source.as_str(), BASE, "Fixture") }
                else { convert_nodes_named(body, source.as_str(), BASE, base, "Fixture") }.unwrap();
            let mut cfg = Config::parse(&text).unwrap();
            crate::subscription::expand(&mut cfg, base, true).await.unwrap();
            assert_eq!(cfg.subscription_nodes.len(), 1);
            let router = crate::router::Router::new(&cfg).unwrap();
            let decision = router.decide(&crate::util::Target::new("example.test", 443)).await.unwrap();
            assert_eq!(decision.outbound, node_reference("Fixture", "Tunnel"));
        }
    }

    #[tokio::test]
    async fn every_yaml_proxy_kind_builds_in_node_and_complete_profile_imports() {
        let fixture = r#"proxies:
  - {name: socks, type: socks5, server: proxy.test, port: 1080}
  - {name: sockstls, type: socks5, server: proxy.test, port: 443, tls: true, udp: false, servername: tls.test, alpn: [h2, http/1.1], client-fingerprint: chrome}
  - {name: http, type: http, server: proxy.test, port: 8080}
  - {name: https, type: https, server: proxy.test, port: 443, username: user, password: fixture, servername: tls.test, alpn: [h2, http/1.1], client-fingerprint: chrome}
  - {name: http2, type: http2, server: proxy.test, port: 443, servername: tls.test, alpn: [h2, http/1.1], client-fingerprint: chrome}
  - {name: ssh, type: ssh, server: proxy.test, port: 22, username: user, password: fixture, host-key: 'SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'}
  - {name: ss, type: ss, server: proxy.test, port: 443, cipher: aes-256-gcm, password: fixture, udp: false, udp-over-tcp: false, plugin: obfs, plugin-opts: {mode: tls, host: cover.test}}
  - {name: ssr, type: ssr, server: proxy.test, port: 443, cipher: aes-256-cfb, password: fixture, protocol: origin, obfs: plain}
  - {name: trojan, type: trojan, server: proxy.test, port: 443, password: fixture, udp: false, network: ws, ws-opts: {path: /tunnel, headers: {Host: cover.test}}, servername: tls.test, alpn: [h2, http/1.1], client-fingerprint: chrome}
  - {name: anytls, type: anytls, server: proxy.test, port: 443, password: fixture, udp: false, servername: tls.test, alpn: [h2, http/1.1], client-fingerprint: chrome}
  - {name: vless, type: vless, server: proxy.test, port: 443, uuid: 11111111-1111-1111-1111-111111111111, encryption: '', packet-encoding: xudp, tls: true, udp: false, network: grpc, grpc-opts: {grpc-service-name: tunnel}, servername: tls.test, alpn: [h2, http/1.1], client-fingerprint: chrome}
  - {name: vmess, type: vmess, server: proxy.test, port: 443, uuid: 11111111-1111-1111-1111-111111111111, cipher: aes-128-gcm, packet-encoding: xudp, global-padding: false, authenticated-length: false, tls: true, udp: false, network: xhttp, xhttp-opts: {path: /upload, mode: stream-one}, servername: tls.test, alpn: [h2, http/1.1], client-fingerprint: chrome}
  - {name: hysteria2, type: hysteria2, server: proxy.test, port: 443, password: fixture, udp: false, obfs: salamander, obfs-password: mask, ports: '443,8443-8445', hop-interval: 15}
  - {name: tuic, type: tuic, server: proxy.test, port: 443, uuid: 11111111-1111-1111-1111-111111111111, password: fixture, udp: false, udp-relay-mode: quic, congestion-controller: bbr, alpn: [h3], heartbeat-interval: 10000, request-timeout: 8000}
  - {name: wireguard, type: wireguard, server: proxy.test, port: 51820, private-key: BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc=, public-key: CQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQk=, ip: 10.7.0.2, ipv6: 'fd00::2', mtu: 1380, persistent-keepalive: 30, reserved: [1, 2, 3], allowed-ips: ['0.0.0.0/0', '::/0']}
  - {name: snell, type: snell, server: proxy.test, port: 443, psk: fixture, version: 4}
  - {name: trust-tunnel, type: trust-tunnel, server: proxy.test, port: 443, username: user, password: fixture}
  - {name: masque, type: masque, server: proxy.test, port: 443, local-address: auto}
proxy-groups:
  - {name: Proxy, type: select, proxies: [wireguard, masque, anytls]}
rules: ['DOMAIN-SUFFIX,local.test,DIRECT', 'MATCH,Proxy']
"#;
        let body = fixture.replace("server: proxy.test,", "server: proxy.test, ip-version: dual, tfo: false, mptcp: false, smux: {enabled: false, protocol: h2mux}, interface-name: '', routing-mark: 0, dialer-proxy: '',");
        let path = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-import-{}.yaml", rand::random::<u64>())));
        std::fs::write(&path, &body).unwrap();
        let source = url::Url::from_file_path(&*path).unwrap();
        let base = path.parent().unwrap();
        for full in [false, true] {
            let text = if full { convert_named(&body, source.as_str(), BASE, "Fixture") }
                else { convert_nodes_named(&body, source.as_str(), BASE, base, "Fixture") }.unwrap();
            let mut cfg = Config::parse(&text).unwrap();
            crate::subscription::expand(&mut cfg, base, true).await.unwrap();
            assert_eq!(cfg.subscription_nodes.len(), 18);
            for name in ["sockstls", "https", "http2", "trojan", "vless", "vmess"] {
                let reference = node_reference("Fixture", name);
                let proxy = &cfg.proxies.iter().find(|(name, _)| name == &reference).unwrap().1;
                let options = proxy.tls_options();
                assert_eq!(options.alpn, Some(vec!["h2".into(), "http/1.1".into()]), "{reference}");
                assert_eq!(options.client_fingerprint.as_deref(), Some("chrome"), "{reference}");
                let (_, restored) = crate::config::parse_proxy(&proxy.to_line(&reference)).unwrap();
                assert_eq!(restored.tls_options(), options, "{reference}");
                assert_eq!(restored.udp_enabled(), proxy.udp_enabled(), "{reference}");
            }
            for name in ["sockstls", "ss", "trojan", "anytls", "vless", "vmess", "hysteria2", "tuic"] {
                let reference = node_reference("Fixture", name);
                let proxy = &cfg.proxies.iter().find(|(name, _)| name == &reference).unwrap().1;
                assert!(!proxy.udp_enabled(), "{reference}");
            }
            let router = crate::router::Router::new(&cfg).unwrap();
            let decision = router.decide(&crate::util::Target::new("internal.local.test", 443)).await.unwrap();
            assert_eq!(decision.outbound, if full { "DIRECT".to_owned() } else { node_reference("Fixture", "socks") });
        }
    }

    #[tokio::test]
    async fn imports_clash_obfs_nodes_and_preserves_group_intent() {
        let body = r#"proxies:
  - {name: A, type: ss, server: a.example, port: 443, cipher: chacha20-ietf-poly1305, password: fixture, udp: false, client-fingerprint: chrome, plugin: obfs, plugin-opts: {mode: tls, host: cover.example}}
  - {name: B, type: ss, server: b.example, port: 443, cipher: chacha20-ietf-poly1305, password: fixture, client-fingerprint: firefox}
proxy-groups:
  - {name: Pool, type: load-balance, proxies: [A, B], strategy: consistent-hashing}
  - {name: Main, type: select, proxies: [DIRECT, Pool, A], default-selected: Pool}
rules: ['MATCH,Main']
"#;
        let path = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-clash-import-{}.yaml", rand::random::<u64>())));
        std::fs::write(&path, body).unwrap();
        let source = url::Url::from_file_path(&*path).unwrap();
        let base = path.parent().unwrap();
        let full = convert_named(body, source.as_str(), BASE, "Fixture").unwrap();
        let nodes_only = convert_nodes_named(body, source.as_str(), BASE, base, "Fixture").unwrap();
        for text in [&full, &nodes_only] {
            let mut cfg = Config::parse(text).unwrap();
            crate::subscription::expand(&mut cfg, base, true).await.unwrap();
            assert_eq!(cfg.subscription_nodes.len(), 2);
            let proxy = &cfg.proxies.iter().find(|(name, _)| name == "@Fixture/A").unwrap().1;
            assert!(!proxy.udp_enabled());
            assert!(matches!(proxy.underlying(), crate::config::ProxyDef::Shadowsocks {
                plugin: Some(crate::obfs::SsPlugin::Obfs { tls: true, host, .. }), ..
            } if host == "cover.example"));
            let router = crate::router::Router::new(&cfg).unwrap();
            if text == &full {
                let pool = cfg.groups.iter().find(|group| group.name == "Pool").unwrap();
                assert_eq!(pool.strategy, Some(crate::config::BalanceStrategy::ConsistentHashing));
                let main = cfg.groups.iter().find(|group| group.name == "Main").unwrap();
                assert_eq!(main.options, ["Pool", "DIRECT", "@Fixture/A"]);
                assert_eq!(router.groups().iter().find(|group| group.name == "Main").unwrap().selected, "Pool");
            } else {
                assert_eq!(cfg.groups.len(), 1);
                assert_eq!(cfg.rules[0].policy, "默认出口");
            }
        }
    }

    #[test]
    fn full_yaml_import_keeps_compatible_items_and_reports_incompatibilities() {
        let body = r#"proxies:
  - {name: A, type: ss, server: a.example, port: 443, cipher: aes-256-gcm, password: fixture, client-fingerprint: chrome, plugin: shadow-tls}
  - {name: B, type: ss, server: b.example, port: 443, cipher: aes-256-gcm, password: fixture, udp-over-tcp: true, routing-mark: 42}
  - {name: Good, type: trojan, server: good.example, port: 443, password: fixture}
proxy-groups:
  - {name: Pool, type: load-balance, proxies: [A, B], strategy: unknown}
  - {name: Main, type: select, proxies: [Pool, DIRECT], default-selected: Missing}
rules: ['MATCH,Main']
"#;
        let imported = convert(body, "https://example.test/clash.yaml", BASE).unwrap();
        assert!(imported.contains("[Subscription]"));
        assert!(imported.contains("sluice-import-issues"));
        assert!(!imported.contains("private-fixture"));
    }

    #[test]
    fn mixed_mainstream_node_errors_keep_valid_nodes_in_both_import_modes() {
        let body = r#"proxies:
  - {name: Good, type: ss, server: proxy.test, port: 443, cipher: aes-256-gcm, password: private-fixture}
  - {name: MissingUUID, type: vmess, server: proxy.test, port: 443}
  - {name: InvalidTransport, type: vless, server: proxy.test, port: 443, uuid: 11111111-1111-1111-1111-111111111111, network: kcp}
  - {name: InvalidObfs, type: hysteria2, server: proxy.test, port: 443, password: private-fixture, obfs: salamander}
  - {name: ActiveRouting, type: socks5, server: proxy.test, port: 1080, routing-mark: 42}
proxy-groups:
  - {name: Main, type: select, proxies: [Good, DIRECT]}
rules: ['MATCH,Main']
"#;
        for full in [false, true] {
            let imported = if full { convert(body, "https://example.test/mainstream.yaml", BASE) }
                else { convert_nodes_named(body, "https://example.test/mainstream.yaml", BASE, Path::new("."), "Fixture") }
                .unwrap();
            assert!(imported.contains("[Subscription]"), "full={full}");
            assert!(imported.contains("sluice-import-issues"), "full={full}");
            assert!(!imported.contains("private-fixture"), "{imported}");
        }
    }

    #[test]
    fn invalid_tls_nodes_are_skipped_when_other_nodes_are_usable() {
        for options in [
            "tls: true, client-fingerprint: firefox",
            "tls: false, alpn: [h2]",
            "tls: true, network: grpc, alpn: [http/1.1]",
            "tls: true, alpn: [17]",
            "tls: true, alpn: ['']",
        ] {
            let body = format!("proxies: [{{name: Node, type: vmess, server: proxy.test, port: 443, uuid: 11111111-1111-1111-1111-111111111111, {options}}}, {{name: Good, type: trojan, server: good.example, port: 443, password: fixture}}]\nproxy-groups: [{{name: Main, type: select, proxies: [Node]}}]\nrules: ['MATCH,Main']\n");
            for full in [false, true] {
                let result = if full { convert(&body, "https://example.test/tls.yaml", BASE) }
                    else { convert_nodes_named(&body, "https://example.test/tls.yaml", BASE, Path::new("."), "Fixture") };
                assert!(result.unwrap().contains("sluice-import-issues"), "full={full}, {options}");
            }
        }
    }

    #[test]
    fn clash_dns_fallback_filters_and_policy_patterns_survive_native_roundtrip() {
        let body = format!(r#"{SOURCE}
dns:
  enable: true
  nameserver: [192.0.2.53]
  fallback: ['https://dns.example/dns-query', 198.51.100.53]
  fallback-filter:
    geoip: false
    geoip-code: CN
    ipcidr: ['240.0.0.0/4', '2001:db8::/32']
    domain: ['+.fallback.test', '*.blocked.test', '.subdomains.test']
  nameserver-policy:
    '+.office.test': [192.0.2.54]
    '*.one-label.test': 192.0.2.55
    '.subdomains.test': 192.0.2.56
    exact.test: 192.0.2.57
"#);
        let imported = convert(&body, "https://example.test/dns.yaml", BASE).unwrap();
        let cfg = Config::parse(&imported).unwrap();
        let fallback = cfg.dns_fallback.as_ref().unwrap();
        assert_eq!(fallback.servers, ["https://dns.example/dns-query", "198.51.100.53"]);
        assert!(!fallback.geoip);
        assert_eq!(fallback.geoip_code, "CN");
        assert_eq!(fallback.ipcidr, ["240.0.0.0/4", "2001:db8::/32"]);
        assert_eq!(fallback.domains, ["+.fallback.test", "*.blocked.test", ".subdomains.test"]);
        assert_eq!(cfg.dns_rules.len(), 5);
        for (index, (pattern, hits, misses)) in [
            ("+.office.test", vec!["office.test", "a.office.test", "a.b.office.test"], vec!["notoffice.test"]),
            ("*.one-label.test", vec!["a.one-label.test"], vec!["one-label.test", "a.b.one-label.test"]),
            (".subdomains.test", vec!["a.subdomains.test", "a.b.subdomains.test"], vec!["subdomains.test"]),
            ("exact.test", vec!["exact.test"], vec!["a.exact.test"]),
        ].into_iter().enumerate() {
            let matcher = &cfg.dns_rules[index].matcher;
            assert_eq!(*matcher, crate::dns::clash_domain_rule(pattern).unwrap());
            let matches = |name: &str| match matcher.strip_prefix("DOMAIN-REGEX,") {
                Some(regex) => regex::Regex::new(regex).unwrap().is_match(name),
                None => matcher.strip_prefix("DOMAIN,") == Some(name),
            };
            for name in hits { assert!(matches(name), "{pattern}: {name}"); }
            for name in misses { assert!(!matches(name), "{pattern}: {name}"); }
        }
        assert_eq!(cfg.dns_rules[4].matcher, "FINAL");
        assert_eq!(cfg.dns_rules[4].servers, ["192.0.2.53"]);
        let native = convert(&imported, "file:///tmp/imported.conf", "").unwrap();
        let restored = Config::parse(&native).unwrap();
        assert_eq!(serde_json::to_value(restored.dns_fallback).unwrap(), serde_json::to_value(&cfg.dns_fallback).unwrap());
        let nodes = convert_nodes_named(SOURCE, "https://example.test/nodes.yaml", &imported, Path::new("."), "Fixture").unwrap();
        let nodes_cfg = Config::parse(&nodes).unwrap();
        assert_eq!(serde_json::to_value(nodes_cfg.dns_fallback).unwrap(), serde_json::to_value(cfg.dns_fallback).unwrap());
    }

    #[test]
    fn dns_fallback_defaults_and_invalid_filters_are_checked_during_import() {
        let default = format!("{SOURCE}\ndns:\n  nameserver: [192.0.2.53]\n  fallback: [198.51.100.53]\n");
        let cfg = Config::parse(&convert(&default, "https://example.test/dns.yaml", BASE).unwrap()).unwrap();
        let fallback = cfg.dns_fallback.unwrap();
        assert!(fallback.geoip);
        assert_eq!(fallback.geoip_code, "CN");
        for filter in [
            "geoip: false, ipcidr: [not-a-cidr]",
            "geoip: false, domain: ['bad.*label.test']",
            "geoip: false, domain: ['bad.test.']",
            "geoip: false, geoip-code: invalid",
            "geoip: true, geoip-code: US",
            "geoip: false, unknown-filter: true",
        ] {
            let body = format!("{default}  fallback-filter: {{{filter}}}\n");
            let imported = convert(&body, "https://example.test/dns.yaml", BASE).unwrap();
            assert!(imported.contains("sluice-import-issues"), "{filter}");
        }
        for condition in ["bad.*label.test", "bad.test.", "bad domain.test"] {
            let body = format!("{SOURCE}\ndns:\n  nameserver-policy:\n    '{condition}': 192.0.2.53\n");
            assert!(convert(&body, "https://example.test/dns.yaml", BASE).unwrap().contains("sluice-import-issues"), "{condition}");
        }
    }

    #[test]
    fn maps_domain_rule_providers_and_resolves_relative_sources() {
        let yaml = SOURCE.replace("  - MATCH,Main", "  - RULE-SET,Office,Main\n  - MATCH,Main\nrule-providers:\n  Office: {type: http, behavior: domain, url: ./office.list}");
        let imported = convert(&yaml, "https://example.test/profiles/config", BASE).unwrap();
        assert!(imported.contains("DOMAIN-SET,https://example.test/profiles/office.list,Main"));
    }
}
