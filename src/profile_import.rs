//! Import a whole INI/YAML profile as a local profile the user owns.
//!
//! Nodes stay live: the source becomes a nodes-only `[Subscription]`. Policy groups
//! and rules are copied once as ordinary local groups and rules, so the result
//! behaves exactly like a profile the user wrote and can be edited freely.
use std::collections::HashSet;
#[cfg(test)]
use std::path::Path;
use anyhow::{anyhow, bail, ensure, Result};
use base64::Engine;
use crate::config::{Config, GroupDef, GroupKind};
use crate::rule::Rule;
use crate::subscription::{group_reference, issue_key, node_reference};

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

#[cfg(test)]
const PORTABLE_GENERAL: &[&str] = &[
    "geoip-db", "geosite-db", "asn-db", "loglevel", "ipv6", "rule-set-update-interval",
    "scripting", "dns-server", "dns-bootstrap-server", "dns-bootstrap-system-fallback", "dns-ipv6", "encrypted-dns-server", "encrypted-dns-follow-outbound-mode", "always-real-ip",
];

#[cfg(test)]
/// Sections the importer does not convert, as report keys. They do not prevent
/// importing the other sections.
fn unimported_sections(text: &str) -> Vec<String> {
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
            "[Script]" | "[Host]" | "[Network DNS]" | "[DNS Rule]" | "[DNS Fallback]" | "[MITM]" | "[URL Rewrite]" | "[Header Rewrite]" | "[Body Rewrite]" | "[Map Local]") {
            let label = if section.is_empty() { "outside-section" } else { section.trim_matches(['[', ']']) };
            skipped.push(format!("section:{label}"));
        }
    }
    skipped
}

#[cfg(test)]
pub(crate) fn replace_general(lines: &mut Vec<String>, key: &str, value: &str) -> Result<()> {
    // Validate the translated setting before it reaches disk.
    Config::parse(&format!("[General]\n{key} = {value}\n"))?;
    let line = format!("{key} = {value}");
    if let Some(index) = lines.iter().position(|l| l.split_once('=').is_some_and(|(k, _)| k.trim() == key)) {
        lines[index] = line;
    } else { lines.push(line); }
    Ok(())
}

#[cfg(test)]
fn portable_settings(body: &str, source: &str, yaml: Option<&serde_norway::Value>, lines: &mut Vec<String>, dns_rules: &mut Vec<crate::dns::RuleConfig>, fallback: &mut Option<crate::dns::FallbackConfig>, issues: &mut Vec<String>) -> Result<Vec<String>> {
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
                "sniffer" | "geodata-mode" | "geo-auto-update" | "geo-update-interval" | "geox-url" | "skip-proxy" | "udp" |
                "proxy-providers" | "external-ui-url" | "external-ui-name" | "external-controller-cors" | "external-controller-tls" |
                "external-controller-unix" | "external-controller-pipe" | "external-doh-server" | "authentication" | "skip-auth-prefixes" |
                "lan-allowed-ips" | "lan-disallowed-ips" | "inbound-tfo" | "inbound-mptcp" | "keep-alive-interval" | "keep-alive-idle" |
                "disable-keep-alive" | "global-ua" | "etag-support" | "clash-for-android" | "tls" | "sub-rules" | "experimental") {
                issues.push(format!("setting:{key}"));
            }
        }
        if yaml.get("udp").is_some_and(|udp| udp.as_bool() != Some(true)) { issues.push("setting:udp".into()); }
        if yaml.get("mode").and_then(serde_norway::Value::as_str).is_some_and(|mode| mode != "rule") { issues.push("setting:mode".into()); }
        if let Some(sniffer) = yaml.get("sniffer").filter(|s| s.get("enable").and_then(serde_norway::Value::as_bool) == Some(true)) {
            if sniffer.get("override-destination").and_then(serde_norway::Value::as_bool) == Some(true) {
                issues.push("sniffer:override-destination".into());
            }
            if let Some(protocols) = sniffer.get("sniff").and_then(serde_norway::Value::as_mapping) {
                for (protocol, options) in protocols {
                    let key = match protocol.as_str() {
                        Some("TLS") => "sniff-tls", Some("HTTP") => "sniff-http", Some("QUIC") => "sniff-quic",
                        _ => { issues.push("sniffer:protocol".into()); continue; },
                    };
                    if options.get("override-destination").and_then(serde_norway::Value::as_bool) == Some(true) {
                        issues.push("sniffer:override-destination".into());
                        continue;
                    }
                    let Some(ports) = options.get("ports").and_then(serde_norway::Value::as_sequence) else {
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
            if let Some(url) = geox.get("geosite").and_then(serde_norway::Value::as_str) {
                replace_general(lines, "geosite-db", &absolute_reference(source, url)?)?;
            }
        }
        if let Some(ipv6) = yaml.get("ipv6") { replace_general(lines, "ipv6", if ipv6.as_bool().ok_or_else(|| anyhow!("ipv6 must be true or false"))? { "true" } else { "false" })?; }
        if let Some(level) = yaml.get("log-level").and_then(serde_norway::Value::as_str) { replace_general(lines, "loglevel", match level { "warning" => "warn", "silent" => "off", _ => level })?; }
        if let Some(dns) = yaml.get("dns") {
            let dns_map = dns.as_mapping().ok_or_else(|| anyhow!("YAML dns must be a mapping"))?;
            for key in dns_map.keys() {
                let key = key.as_str().ok_or_else(|| anyhow!("DNS keys must be text"))?;
                if !matches!(key, "enable" | "listen" | "ipv6" | "nameserver" | "fake-ip-filter" | "respect-rules" | "use-hosts" |
                    "enhanced-mode" | "fake-ip-range" | "default-nameserver" | "proxy-server-nameserver" | "nameserver-policy" |
                    "fallback" | "fallback-filter" | "cache-algorithm" | "prefer-h3" | "fake-ip-ttl" | "use-system-hosts" | "fake-ip-filter-mode") {
                    issues.push(format!("dns:{key}"));
                }
            }
            if dns.get("use-hosts").is_some_and(|value| value.as_bool() != Some(true)) { issues.push("dns:use-hosts".into()); }
            if dns.get("fake-ip-filter-mode").is_some_and(|value| value.as_str() != Some("blacklist")) { issues.push("dns:fake-ip-filter-mode".into()); }
            if dns.get("enable").and_then(serde_norway::Value::as_bool) == Some(false) { issues.push("dns:enable".into()); }
            let yaml_servers = |value: &serde_norway::Value| -> Result<Vec<String>> {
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
    if reference.starts_with("builtin:") { return Ok(reference.into()); }
    // Judged on the parsed, normalized reference: `FILE:///x` is a file URL as much as
    // `file:///x` is, and the source's scheme is case-insensitive too.
    let remote_source = url::Url::parse(source).is_ok_and(|u| matches!(u.scheme(), "http" | "https"));
    let local = || anyhow!("remote resource may not reference a local file");
    if reference.starts_with("~/") { return if remote_source { Err(local()) } else { Ok(reference.into()) }; }
    if remote_source && std::path::Path::new(reference).is_absolute() { return Err(local()); }
    let reference = absolute_reference(source, reference)?;
    if let Ok(url) = url::Url::parse(&reference) {
        if url.scheme() == "file" {
            if remote_source { return Err(local()); }
            return Ok(url.to_file_path().map_err(|_| anyhow!("invalid local resource URL"))?.to_string_lossy().into_owned());
        }
        if !remote { bail!("a certificate/key resource is remote; import a local profile with its referenced files, or embed the CA as ca-p12"); }
    }
    Ok(reference)
}

/// References remain relative to the source profile, rather than silently
/// changing meaning when the app saves it into its own profiles directory.
pub(crate) fn rebase_resources(body: &str, source: &str) -> Result<String> {
    let options = regex::Regex::new(r#"(?P<prefix>(?:^|,)\s*(?:private-key|known-hosts|client-cert|client-key|ca-cert)\s*=\s*)(?:"(?P<quoted>[^"]*)"|(?P<plain>[^,]*))"#)?;
    let identity_options = regex::Regex::new(r#"(?P<prefix>(?:^|,)\s*(?:client-cert|client-key|ca-cert)\s*=\s*)(?:"(?P<quoted>[^"]*)"|(?P<plain>[^,]*))"#)?;
    let map_data = regex::Regex::new(r#"(?P<prefix>(?:^|,)\s*data\s*=\s*)(?:"(?P<quoted>[^"]*)"|(?P<plain>[^,]*))"#)?;
    let script_path = regex::Regex::new(r#"(?P<prefix>\bscript-path\s*=\s*)(?:"(?P<quoted>[^"]*)"|(?P<plain>[^,]*))"#)?;
    let policy_path = regex::Regex::new(r#"(?P<prefix>\bpolicy-path\s*=\s*)(?:"(?P<quoted>[^"]*)"|(?P<plain>[^,]*))"#)?;
    // Headings are normalized the way `Config::parse` and the module parser read them
    // (`[ Map Local ]` is `[Map Local]`), so no spelling of a section escapes rebasing.
    let mut heading = String::new();
    let mut output = Vec::new();
    for raw in body.split('\n') {
        let line = raw.trim();
        if line.starts_with('[') && line.ends_with(']') { heading = format!("[{}]", line[1..line.len() - 1].trim()); }
        let current = heading.as_str();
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
        } else if current == "[Map Local]" {
            rewritten = rebase_map_local(line, source)?;
        } else if matches!(current, "[Script]" | "[Proxy]" | "[Subscription]" | "[Proxy Group]") {
            let ssh = line.split_once('=').is_some_and(|(_, value)| value.split(',').next().is_some_and(|kind| kind.trim().eq_ignore_ascii_case("ssh")));
            let regex = match current {
                "[Script]" => &script_path,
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

/// A `[Map Local]` line with its file `data` rebased, read with the grammar of
/// `MapLocal::parse` (options after the first whitespace, comma separated, quotes keep commas,
/// keys and values trimmed, quotes around values dropped), so no spelling or order of the
/// options keeps a file reference from being checked.
fn rebase_map_local(line: &str, source: &str) -> Result<String> {
    let Some((pattern, rest)) = line.split_once(char::is_whitespace) else { return Ok(line.into()) };
    let mut parts = Vec::new();
    let (mut quoted, mut start) = (false, 0);
    for (index, c) in rest.char_indices() {
        if c == '"' { quoted = !quoted; }
        if c == ',' && !quoted { parts.push(&rest[start..index]); start = index + 1; }
    }
    parts.push(&rest[start..]);
    let option = |part: &str| part.trim().split_once('=').map(|(k, v)| (k.trim().to_string(), v.trim().trim_matches('"').to_string()));
    let file = parts.iter().filter_map(|p| option(p)).any(|(k, v)| k.eq_ignore_ascii_case("data-type") && v.eq_ignore_ascii_case("file"));
    if !file { return Ok(line.into()); }
    let mut out = Vec::new();
    for part in parts {
        match option(part) {
            Some((key, value)) if key == "data" => out.push(format!("data=\"{}\"", resource_reference(source, &value, true)?)),
            _ => out.push(part.trim().to_string()),
        }
    }
    Ok(format!("{pattern} {}", out.join(",")))
}

pub(crate) fn local_general(local: &str) -> Vec<String> {
    let general = section(local, "[General]");
    if general.is_empty() {
        vec!["http-listen = 127.0.0.1:6252".into(), "socks5-listen = 127.0.0.1:6253".into(), "api-listen = 127.0.0.1:6170".into()]
    } else { general }
}

#[cfg(test)]
pub(crate) fn append_section(output: &mut String, name: &str, lines: &[String]) {
    if !lines.is_empty() {
        output.push_str(&format!("\n[{name}]\n{}\n", lines.join("\n")));
    }
}

#[cfg(test)]
pub(crate) fn append_dns_rules(output: &mut String, rules: &[crate::dns::RuleConfig]) -> Result<()> {
    let lines = rules.iter().map(serde_json::to_string).collect::<Result<Vec<_>, _>>()?;
    append_section(output, "DNS Rule", &lines);
    Ok(())
}

#[cfg(test)]
/// Full profile import is no longer offered; this builds old-style profiles for tests.
#[cfg(test)]
pub fn convert(body: &str, source: &str, local: &str) -> Result<String> {
    convert_named(body, source, local, "导入来源")
}

/// Explicit subscription import: only nodes are portable. Foreign DNS, listeners,
/// rules and groups are not silently treated as equivalent local settings.
/// Full profile import is no longer offered; this builds old-style profiles for tests.
#[cfg(test)]
pub fn convert_nodes_named(body: &str, source: &str, local: &str, base: &Path, name: &str) -> Result<String> {
    validate_source(source, name)?;
    let (parsed_nodes, skipped, _) = crate::subscription::parse_with_metadata(&decoded(body), source);
    let mut nodes = Vec::new();
    let mut node_names = HashSet::new();
    let mut invalid_count = skipped.len();
    for (node_name, def) in parsed_nodes {
        if !node_names.insert(node_name.clone()) { invalid_count += 1; continue; }
        let mut candidate = vec![(node_name.clone(), def.clone())];
        if crate::subscription::resolve_source_paths(&mut candidate, source, base).is_err()
            || crate::router::build_outbound(&candidate[0].0, &candidate[0].1).is_err() {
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

/// A Clash `proxy-providers` entry imported as a subscription of the new profile.
#[derive(Debug, Clone)]
pub(crate) struct ProviderSubscription {
    pub clash: String,
    pub name: String,
    pub line: String,
}

/// A subscription name made from a Clash provider name: delimiters removed, and
/// unique against `taken`. The same source always yields the same names, so a
/// managed profile can find them again on every update.
fn subscription_name(raw: &str, taken: &mut HashSet<String>) -> String {
    let cleaned: String = raw.chars().map(|c| if matches!(c, '|' | ',' | '=' | '"' | '/' | '@' | '#' | ';' | '[') || c.is_control() { ' ' } else { c }).collect();
    let mut base = cleaned.split_whitespace().collect::<Vec<_>>().join(" ");
    if base.is_empty() || matches!(base.as_str(), "DIRECT" | "REJECT") { base = "订阅".into(); }
    let mut name = base.clone();
    let mut i = 2;
    while !taken.insert(name.clone()) { name = format!("{base} {i}"); i += 1; }
    name
}

/// `proxy-providers` of a Clash profile as subscriptions named after them.
/// Providers that would change their nodes in ways Sluice cannot repeat are left out.
/// `skipped` gets `(provider name, issue key)` for each provider that cannot be used.
pub(crate) fn provider_subscriptions(yaml: &serde_norway::Value, source: &str, source_name: &str, issues: &mut Vec<String>, skipped: &mut Vec<(String, String)>) -> Vec<ProviderSubscription> {
    let Some(map) = yaml.get("proxy-providers").and_then(serde_norway::Value::as_mapping) else { return Vec::new() };
    let mut taken: HashSet<String> = [source_name.to_string(), "默认出口".into()].into_iter().collect();
    let mut out = Vec::new();
    for (clash, provider) in map {
        let Some(clash) = clash.as_str() else {
            issues.push("provider:invalid".into());
            skipped.push(("proxy-providers".into(), "provider:invalid".into()));
            continue
        };
        let text = |key: &str| provider.get(key).and_then(serde_norway::Value::as_str);
        let mut skip = None;
        let mut user_agent = None;
        for (key, value) in provider.as_mapping().map(|m| m.iter()).into_iter().flatten() {
            match key.as_str().unwrap_or_default() {
                "type" | "url" | "path" | "interval" | "filter" => {}
                // Health checks run per group in Sluice; downloads follow the active rules.
                key @ ("health-check" | "proxy" | "size-limit" | "exclude-type") => issues.push(issue_key("provider-degraded", key)),
                "exclude-filter" => {}
                "override" if value.as_mapping().is_none_or(|m| m.is_empty()) => {}
                "header" => for (name, values) in value.as_mapping().map(|m| m.iter()).into_iter().flatten() {
                    let first = values.as_sequence().and_then(|v| v.first()).or(Some(values)).and_then(serde_norway::Value::as_str);
                    match (name.as_str(), first) {
                        (Some(name), Some(agent)) if name.eq_ignore_ascii_case("user-agent") && !agent.contains(['"', '\r', '\n']) => user_agent = Some(agent.to_string()),
                        _ => skip = Some("provider-option:header".to_string()),
                    }
                },
                key => skip = Some(issue_key("provider-option", key)),
            }
        }
        let location = match text("type") {
            Some("http") => text("url").map(String::from),
            Some("file") => text("path").and_then(|path| absolute_reference(source, path).ok()),
            Some(kind) => { skip.get_or_insert(issue_key("provider-type", kind)); None }
            None => None,
        };
        let mut patterns = |key: &str| match provider.get(key).map(crate::subscription::clash_patterns) {
            Some(Ok(filter)) => filter,
            Some(Err(issue)) => { skip.get_or_insert(issue); None }
            None => None,
        };
        let filter = patterns("filter");
        let exclude = patterns("exclude-filter");
        let location = location.filter(|l| !l.contains(['"', '\r', '\n']));
        if let Some(key) = skip.or_else(|| location.is_none().then(|| "provider:invalid".to_string())) {
            skipped.push((clash.to_string(), key.clone()));
            issues.push(key);
            continue;
        }
        let name = subscription_name(clash, &mut taken);
        let mut line = format!("{name} = policy-path=\"{}\"", location.unwrap_or_default());
        if let Some(interval) = provider.get("interval").and_then(serde_norway::Value::as_u64) { line.push_str(&format!(", update-interval={}", interval.max(60))); }
        if let Some(filter) = filter { line.push_str(&format!(", policy-regex-filter=\"{filter}\"")); }
        if let Some(exclude) = exclude { line.push_str(&format!(", policy-regex-exclude=\"{exclude}\"")); }
        if let Some(agent) = user_agent { line.push_str(&format!(", user-agent=\"{agent}\"")); }
        out.push(ProviderSubscription { clash: clash.to_string(), name, line });
    }
    out
}

/// Rule policies a Clash profile spells differently.
fn rule_policy(policy: &str) -> &str {
    match policy { "REJECT-DROP" | "REJECT-TINYGIF" => "REJECT", "COMPATIBLE" => "DIRECT", other => other }
}

/// Mihomo `SUB-RULE,(condition),name`: the rules under `sub-rules: name`, each
/// combined with the condition. When none of them matches, matching goes on with
/// the next rule, as in mihomo.
fn expand_sub_rule(fields: &[String], yaml: Option<&serde_norway::Value>, depth: usize) -> std::result::Result<Vec<String>, String> {
    let condition = fields.get(1).and_then(|c| c.strip_prefix('(')?.strip_suffix(')')).ok_or("rule:invalid")?;
    let name = fields.get(2).ok_or("rule:invalid")?;
    let lines = yaml.and_then(|y| y.get("sub-rules")).and_then(|s| s.get(name.as_str())).and_then(serde_norway::Value::as_sequence)
        .ok_or("rule:missing-sub-rules")?;
    if depth > 4 { return Err("rule:sub-rule-depth".into()); }
    let mut out = Vec::new();
    for line in lines {
        let parts: Vec<String> = crate::rule::split_top(line.as_str().ok_or("rule:invalid-entry")?).into_iter().map(String::from).collect();
        match parts.first().map(|k| k.to_ascii_uppercase()).as_deref() {
            Some("SUB-RULE") => for inner in expand_sub_rule(&parts, yaml, depth + 1)? {
                let parts: Vec<String> = crate::rule::split_top(&inner).into_iter().map(String::from).collect();
                let policy = parts.last().cloned().unwrap_or_default();
                out.push(format!("AND,(({condition}),({})),{policy}", parts[..parts.len() - 1].join(",")));
            },
            Some("MATCH" | "FINAL") => out.push(format!("AND,(({condition})),{}", parts.get(1).ok_or("rule:invalid")?)),
            Some(_) if parts.len() >= 3 => {
                let mut matcher = vec![parts[0].clone(), parts[1].clone()];
                matcher.extend(parts[3..].iter().cloned());
                out.push(format!("AND,(({condition}),({})),{}", matcher.join(","), parts[2]));
            }
            _ => return Err("rule:invalid".into()),
        }
    }
    Ok(out)
}

/// Rule lines for an inline provider's `payload`, each sent to `policy`.
fn inline_rules(provider: &serde_norway::Value, behavior: &str, policy: &str, options: &[String]) -> std::result::Result<Vec<String>, String> {
    let payload = provider.get("payload").and_then(serde_norway::Value::as_sequence).ok_or("rule-provider:payload")?;
    let suffix = if options.is_empty() { String::new() } else { format!(",{}", options.join(",")) };
    payload.iter().map(|entry| {
        let entry = entry.as_str().ok_or("rule-provider:payload")?.trim();
        Ok(match behavior {
            "domain" => match entry.strip_prefix("+.").filter(|rest| !rest.contains('*')) {
                Some(rest) => format!("DOMAIN-SUFFIX,{rest},{policy}"),
                None => format!("{},{policy}", crate::dns::clash_domain_rule(entry).map_err(|_| "rule-provider:payload")?),
            },
            "ipcidr" => format!("IP-CIDR,{entry},{policy}{suffix}"),
            _ => {
                let parts: Vec<&str> = crate::rule::split_top(entry);
                let mut line = vec![parts[0].to_string(), parts.get(1).copied().unwrap_or_default().to_string(), policy.to_string()];
                line.extend(parts.iter().skip(2).map(|p| p.to_string()));
                line.join(",")
            }
        })
    }).collect()
}

/// The native set rule for a remote or file rule provider: its type and source.
fn provider_set(provider: &serde_norway::Value, source: &str) -> std::result::Result<(String, String), String> {
    let kind = match provider.get("behavior").and_then(serde_norway::Value::as_str).unwrap_or("classical") {
        "domain" => "DOMAIN-SET", "ipcidr" => "CIDR-SET", "classical" => "RULE-SET", _ => return Err("rule-provider:behavior".into()),
    };
    let Some(reference) = provider.get("url").or_else(|| provider.get("path")).and_then(serde_norway::Value::as_str) else {
        return Err(issue_key("rule-provider-type", provider.get("type").and_then(serde_norway::Value::as_str).unwrap_or_default()));
    };
    let reference = absolute_reference(source, reference).map_err(|_| "rule-provider:reference".to_string())?;
    match provider.get("format").and_then(serde_norway::Value::as_str) {
        None | Some("yaml" | "text") => Ok((kind.into(), reference)),
        Some("mrs") => Ok(("MRS-SET".into(), reference)),
        Some(format) => Err(issue_key("rule-provider-format", format)),
    }
}

/// `((RULE-SET,name),(DST-PORT,443))`: providers named inside AND/OR/NOT become their sets.
fn logical_sets(value: &str, yaml: Option<&serde_norway::Value>, source: &str) -> std::result::Result<String, String> {
    let inner = value.strip_prefix('(').and_then(|v| v.strip_suffix(')')).ok_or("rule:invalid")?;
    let mut parts = Vec::new();
    for sub in crate::rule::split_top(inner) {
        let body = sub.strip_prefix('(').and_then(|v| v.strip_suffix(')')).ok_or("rule:invalid")?;
        let mut fields: Vec<String> = crate::rule::split_top(body).into_iter().map(String::from).collect();
        match fields[0].to_ascii_uppercase().as_str() {
            "RULE-SET" if fields.len() > 1 => {
                let provider = yaml.and_then(|v| v.get("rule-providers")).and_then(|v| v.get(&fields[1])).ok_or("rule:missing-provider")?;
                if provider.get("type").and_then(serde_norway::Value::as_str) == Some("inline") { return Err("rule-provider:inline-nested".into()); }
                let (kind, set) = provider_set(provider, source)?;
                fields[0] = kind;
                fields[1] = set;
            }
            "AND" | "OR" | "NOT" if fields.len() > 1 => fields[1] = logical_sets(&fields[1], yaml, source)?,
            _ => {}
        }
        parts.push(format!("({})", fields.join(",")));
    }
    Ok(format!("({})", parts.join(",")))
}

#[cfg(test)]
/// Converts the rules of a YAML or INI source. `resolve` maps a source policy name
/// to a local policy, or `None` when it is unavailable. Used both when a profile is
/// imported and, for managed profiles, each time the source is loaded.
pub(crate) fn convert_rules(body: &str, yaml: Option<&serde_norway::Value>, source: &str, resolve: &dyn Fn(&str) -> Option<String>, issues: &mut Vec<String>) -> Result<Vec<String>> {
    Ok(convert_rules_with_ids(body, yaml, source, resolve, issues)?.into_iter().map(|(_, line)| line).collect())
}

/// A source rule's stable ID: the same rule text always has the same ID, whatever
/// Sluice converts it to, so a local "skip this rule" survives updates and upgrades.
pub(crate) fn rule_id(source_line: &str) -> String {
    use blake2::Digest;
    let digest = blake2::Blake2s256::digest(source_line.trim().as_bytes());
    digest.iter().take(6).map(|b| format!("{b:02x}")).collect()
}

/// [`convert_rules`], each converted rule with the ID of the source rule it came from.
pub(crate) fn convert_rules_with_ids(body: &str, yaml: Option<&serde_norway::Value>, source: &str, resolve: &dyn Fn(&str) -> Option<String>, issues: &mut Vec<String>) -> Result<Vec<(String, String)>> {
    let rules: Vec<String> = if yaml.and_then(|value| value.get("mode")).and_then(serde_norway::Value::as_str).is_some_and(|mode| mode != "rule") {
        Vec::new()
    } else if let Some(yaml) = yaml {
        yaml.get("rules").and_then(serde_norway::Value::as_sequence).map(|items| items.iter().filter_map(|value| {
            match value.as_str() {
                Some(rule) => Some(rule.to_string()),
                None => { issues.push("rule:invalid-entry".into()); None }
            }
        }).collect()).unwrap_or_default()
    } else { section(body, "[Rule]") };
    let mut lines = Vec::new();
    for line in rules {
        let id = rule_id(&line);
        let fields: Vec<String> = crate::rule::split_top(&line).into_iter().map(String::from).collect();
        if fields[0].eq_ignore_ascii_case("SUB-RULE") {
            match expand_sub_rule(&fields, yaml, 0) {
                Ok(expanded) => lines.extend(expanded.into_iter().map(|rule| (id.clone(), rule))),
                Err(key) => issues.push(key),
            }
        } else { lines.push((id, line)); }
    }
    let mut converted = Vec::new();
    for (id, line) in lines {
        let mut fields: Vec<String> = crate::rule::split_top(&line).into_iter().map(String::from).collect();
        if fields.first().is_some_and(|v| v.eq_ignore_ascii_case("MATCH")) { fields[0] = "FINAL".into(); }
        if yaml.is_some() && fields[0].eq_ignore_ascii_case("SCRIPT") { issues.push("rule-type:SCRIPT".into()); continue; }
        let is_final = fields[0].eq_ignore_ascii_case("FINAL");
        let index = if is_final { 1 } else { 2 };
        if let Some(policy) = fields.get_mut(index) { *policy = rule_policy(policy).to_string(); }
        // A truncated `RULE-SET` (no name or no policy) is left to `Rule::parse`, which reports it.
        let provider = (fields[0] == "RULE-SET" && fields.len() > 2).then(|| yaml.and_then(|v| v.get("rule-providers")).and_then(|v| v.get(&fields[1]))).flatten();
        // Provider names are not rule values; check the policy and options alone.
        let probe = if provider.is_some() { format!("DOMAIN,provider.invalid,{}", fields[2..].join(",")) } else { fields.join(",") };
        let parsed = match Rule::parse(&probe) {
            Ok(rule) => rule,
            Err(error) if error.to_string().starts_with("unsupported rule type") => { issues.push(issue_key("rule-type", &fields[0].to_ascii_uppercase())); continue; }
            Err(_) => { issues.push("rule:invalid".into()); continue; }
        };
        fields[index] = match parsed.policy.as_str() {
            "DIRECT" | "REJECT" => parsed.policy.clone(),
            name => match resolve(name) {
                Some(policy) => policy,
                None => { issues.push("rule:missing-policy".into()); continue; }
            },
        };
        if fields[0].eq_ignore_ascii_case("GEOIP") {
            if let Some(db) = yaml.and_then(|yaml| yaml.get("geox-url")).and_then(|geo| geo.get("geoip")).and_then(serde_norway::Value::as_str) {
                fields[0] = "GEOIP-DAT".into();
                fields[1] = format!("{}|{}", absolute_reference(source, db)?, fields[1]);
            }
        }
        if let Some(provider) = provider {
            if provider.get("type").and_then(serde_norway::Value::as_str) == Some("inline") {
                let behavior = provider.get("behavior").and_then(serde_norway::Value::as_str).unwrap_or("classical");
                match inline_rules(provider, behavior, &fields[2], &fields[3..]) {
                    Ok(rules) => converted.extend(rules.into_iter().map(|rule| (id.clone(), rule))),
                    Err(key) => issues.push(key),
                }
                continue;
            }
            match provider_set(provider, source) {
                Ok((kind, value)) => { fields[0] = kind; fields[1] = value; }
                Err(key) => { issues.push(key); continue; }
            }
        } else if matches!(fields[0].as_str(), "AND" | "OR" | "NOT") && fields.len() > 1 {
            match logical_sets(&fields[1], yaml, source) {
                Ok(value) => fields[1] = value,
                Err(key) => { issues.push(key); continue; }
            }
        } else if matches!(fields[0].as_str(), "RULE-SET" | "DOMAIN-SET" | "CIDR-SET") {
            fields[1] = absolute_reference(source, &fields[1])?;
        }
        converted.push((id, fields.join(",")));
        if is_final { break; }
    }
    Ok(converted)
}

/// Whether traffic sent to `policy` can reach a node: some member, followed through
/// groups, is a node, `DIRECT`, or a subscription the group draws nodes from.
fn reaches_a_node(config: &Config, policy: &str, seen: &mut HashSet<String>) -> bool {
    if policy == "DIRECT" { return true; }
    if policy == "REJECT" || !seen.insert(policy.to_string()) { return false; }
    let Some(group) = config.groups.iter().find(|g| g.name == policy) else { return true };
    if !group.sources.is_empty() || group.policy_path.is_some() { return true; }
    match &group.kind {
        GroupKind::Subnet { default, entries } => std::iter::once(default).chain(entries.iter().map(|(_, p)| p)).any(|p| reaches_a_node(config, p, seen)),
        _ => group.options.iter().any(|option| reaches_a_node(config, option, seen)),
    }
}

/// The source's default route must still lead somewhere. An import that would send
/// all unmatched traffic to REJECT is refused instead of shown as a usable profile.
fn check_default_route(config: &Config, source_final: Option<&str>) -> Result<()> {
    let Some(last) = config.rules.last() else { return Ok(()) };
    if source_final == Some("REJECT") || reaches_a_node(config, &last.policy, &mut HashSet::new()) { return Ok(()); }
    bail!("导入后默认出口「{}」没有可用节点，所有未匹配的流量都会被拒绝。来源中的节点或策略组可能都不受支持", last.policy)
}

#[cfg(test)]
fn source_format(body: &str) -> &'static str {
    if crate::yaml_nodes::looks_like(body) { "clash" }
    else if body.lines().any(|line| { let line = line.trim(); line.starts_with('[') && line.ends_with(']') }) { "surge" }
    else { "links" }
}

#[cfg(test)]
/// The policy of the source's own FINAL rule, as written there.
fn source_final(body: &str, yaml: Option<&serde_norway::Value>, source: &str) -> Option<String> {
    let rules = convert_rules(body, yaml, source, &|name| Some(name.to_string()), &mut Vec::new()).ok()?;
    rules.last()?.strip_prefix("FINAL,").map(|rest| rest.split(',').next().unwrap_or_default().to_string())
}

#[cfg(test)]
/// Surge's `#!MANAGED-CONFIG <url> interval=<seconds> strict=<bool>` first line.
fn managed_interval(body: &str) -> Option<u64> {
    let header = body.lines().next()?.trim().strip_prefix("#!MANAGED-CONFIG")?;
    header.split_whitespace().find_map(|part| part.strip_prefix("interval=")?.parse().ok())
}

#[cfg(test)]
/// Full profile import is no longer offered; this builds old-style profiles for tests.
#[cfg(test)]
pub fn convert_named(body: &str, source: &str, local: &str, source_name: &str) -> Result<String> {
    convert_profile(body, source, local, source_name, false)
}

/// Imports a whole profile. A managed import keeps policy groups and rules with the
/// source, refreshed on every update; otherwise they are copied once as local entries.
/// Full profile import is no longer offered; this builds old-style profiles for tests.
#[cfg(test)]
pub fn convert_profile(body: &str, source: &str, local: &str, source_name: &str, managed: bool) -> Result<String> {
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
    validate_source(source, source_name)?;
    let format = source_format(&body);
    let mut issues = Vec::new();
    if format == "surge" { issues.extend(unimported_sections(&body)); }
    let yaml = if format == "clash" { Some(crate::yaml_nodes::load(&body)?) } else { None };
    let providers = yaml.as_ref().map(|yaml| provider_subscriptions(yaml, source, source_name, &mut issues, &mut Vec::new())).unwrap_or_default();

    let (parsed_nodes, skipped, notices) = crate::subscription::parse_with_metadata(&body, source);
    let notice_names: HashSet<_> = notices.iter().map(String::as_str).collect();
    match yaml.as_ref().and_then(|yaml| yaml.get("proxies")).and_then(serde_norway::Value::as_sequence) {
        Some(items) => for item in items {
            if crate::yaml_nodes::proxy(item).is_err() {
                if item.get("name").and_then(serde_norway::Value::as_str).is_some_and(|name| notice_names.contains(name)) { continue; }
                let (family, key) = crate::yaml_nodes::issue_key(item);
                issues.push(issue_key(family, &key));
            } else {
                issues.extend(crate::yaml_nodes::degraded_options(item).iter().map(|key| issue_key("node-degraded", key)));
            }
        },
        None => issues.extend(skipped.iter().map(|_| "node:unsupported".to_string())),
    }
    let mut checked_names = HashSet::new();
    let mut nodes = Vec::new();
    for (name, def) in parsed_nodes {
        if !checked_names.insert(name.clone()) {
            issues.push("node:duplicate-name".into());
            continue;
        }
        let mut candidate = vec![(name.clone(), def.clone())];
        if crate::subscription::resolve_source_paths(&mut candidate, source, Path::new(".")).is_err()
            || crate::router::build_outbound(&candidate[0].0, &candidate[0].1).is_err() {
            issues.push("node:invalid".into());
            continue;
        }
        nodes.push((name, def));
    }
    let node_names: HashSet<_> = nodes.iter().map(|(name, _)| name.as_str()).collect();
    let sources = crate::subscription::GroupSources {
        inline: Some(source_name.to_string()),
        providers: providers.iter().map(|p| (p.clash.clone(), p.name.clone())).collect(),
    };
    let (group_defs, group_issues) = match crate::subscription::parse_group_defs_report(source_name, &body, &sources) {
        Ok(result) => result,
        Err(_) => (Vec::new(), vec!["group:invalid".to_string()]),
    };
    issues.extend(group_issues);
    if nodes.is_empty() && providers.is_empty() && group_defs.is_empty() { bail!("source has no supported nodes or policy groups"); }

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
            issues.push("setting:invalid".into());
            Vec::new()
        }
    };
    // Keys that only hold `&anchors` for other entries are not settings.
    let anchors = crate::yaml_nodes::anchor_holders(&body);
    issues.retain(|issue| !issue.strip_prefix("setting:").is_some_and(|key| anchors.contains(key)));

    let mut subscriptions = vec![format!("{source_name} = policy-path=\"{source}\"")];
    if let Some(interval) = managed_interval(&body) { subscriptions[0].push_str(&format!(", update-interval={}", interval.max(60))); }
    subscriptions.extend(providers.iter().map(|p| p.line.clone()));
    let source_final = source_final(&body, yaml.as_ref(), source);
    let (groups, converted, group_count, rule_count) = if managed {
        subscriptions[0].push_str(", import-groups=true, import-rules=true");
        // Checked the way each load will read it: groups under the source, rules after them.
        let mut topology = topology_of(source_name, &node_names);
        crate::subscription::import_group_defs(&mut topology, source_name, group_defs)?;
        let group_ids: HashSet<String> = topology.groups.iter().map(|g| g.name.clone()).collect();
        let resolve = |name: &str| {
            let group = group_reference(source_name, name);
            if group_ids.contains(&group) { Some(group) } else { node_names.contains(name).then(|| node_reference(source_name, name)) }
        };
        let rules = convert_rules(&body, yaml.as_ref(), source, &resolve, &mut issues)?;
        let counts = (topology.groups.len(), rules.len());
        // The local FINAL only carries traffic while the source has never loaded.
        let fallback = format!("默认出口 = select, use={source_name}");
        topology.rules = rules.iter().map(|line| Rule::parse(line)).collect::<Result<_>>()?;
        if !rules.last().is_some_and(|line| line.starts_with("FINAL,")) { topology.rules.push(Rule::parse("FINAL,默认出口")?); }
        topology.groups.push(crate::config::parse_group(&fallback)?);
        check_default_route(&topology, source_final.as_deref())?;
        (vec![fallback], vec![format!("SUBSCRIPTION-RULES,{source_name}"), "FINAL,默认出口".into()], counts.0, counts.1)
    } else {
        let copied = copied_topology(&body, yaml.as_ref(), source, source_name, &node_names, &notice_names, group_defs, source_final.as_deref(), &CopyOptions::default(), &mut issues)?;
        let groups: Vec<String> = copied.groups.into_iter().map(|(_, line)| line).collect();
        (groups.clone(), copied.rules.clone(), groups.len(), copied.rules.len())
    };

    let general = general.join("\n");
    let header = if managed { "# Managed profile: policy groups and rules follow the source; local device settings retained." }
        else { "# Imported profile: local device settings retained; groups and rules copied as editable local entries." };
    let mut output = format!("{header}\n[General]\n{general}\n\n[Subscription]\n{}\n", subscriptions.join("\n"));
    if !groups.is_empty() { output.push_str(&format!("\n[Proxy Group]\n{}\n", groups.join("\n"))); }
    output.push_str(&format!("\n[Rule]\n{}\n", converted.join("\n")));
    if !hosts.is_empty() { output.push_str(&format!("\n[Host]\n{}\n", hosts.join("\n"))); }
    append_dns_rules(&mut output, &dns_rules)?;
    if let Some(fallback) = fallback { append_section(&mut output, "DNS Fallback", &[serde_json::to_string(&fallback)?]); }
    for name in ["Script", "Host", "Network DNS", "DNS Rule", "DNS Fallback", "MITM", "URL Rewrite", "Header Rewrite", "Body Rewrite", "Map Local"] {
        // HTTPS decryption from a remote source needs the user's own decision.
        if name == "MITM" && !source.starts_with("file:") && !section(&body, "[MITM]").is_empty() { issues.push("section:MITM".into()); continue; }
        let lines = section(&body, &format!("[{name}]"));
        if !lines.is_empty() { output.push_str(&format!("\n[{name}]\n{}\n", lines.join("\n"))); }
    }
    let mut counts = std::collections::BTreeMap::<String, usize>::new();
    for issue in issues {
        let (family, key) = issue.split_once(':').unwrap_or(("other", "unsupported"));
        *counts.entry(issue_key(family, key)).or_default() += 1;
    }
    counts.insert(issue_key("format", format), 1);
    counts.insert("count:nodes".into(), nodes.len());
    counts.insert("count:groups".into(), group_count);
    counts.insert("count:rules".into(), rule_count);
    output.push_str(&format!("\n# sluice-import-issues: {}\n", serde_json::to_string(&counts)?));
    let checked = Config::parse(&output)?;
    validate_imported_fallback(&checked)?;
    Ok(output)
}

/// The source's nodes as the subscription catalog that group import checks members against.
fn topology_of(source_name: &str, node_names: &HashSet<&str>) -> Config {
    Config { subscription_nodes: node_names.iter().map(|name| crate::subscription::SubscriptionNode {
        id: node_reference(source_name, name), name: name.to_string(), source: source_name.into(),
        kind: String::new(), server: String::new(), port: 0, aliases: Vec::new(), udp: true,
    }).collect(), ..Config::default() }
}

/// Groups and rules copied once as local entries named after the source's own.
/// How a source's groups and rules are copied into a profile.
#[derive(Default)]
struct CopyOptions {
    /// Local names already used in the profile.
    taken: HashSet<String>,
    /// Source rules left out, by [`rule_id`].
    skip: HashSet<String>,
    /// The profile has its own FINAL: none is added when the source lacks one.
    has_final: bool,
}

/// A source's groups (with the reference each replaces) and rules as local entries.
struct Copied {
    groups: Vec<(String, String)>,
    rules: Vec<String>,
    /// `@Source/group/Name` → its local name.
    owned: std::collections::HashMap<String, String>,
}

#[allow(clippy::too_many_arguments)]
fn copied_topology(body: &str, yaml: Option<&serde_norway::Value>, source: &str, source_name: &str, node_names: &HashSet<&str>,
    notice_names: &HashSet<&str>, group_defs: Vec<GroupDef>, source_final: Option<&str>, options: &CopyOptions, issues: &mut Vec<String>) -> Result<Copied> {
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
        let had_members = !group.options.is_empty();
        group.options.retain(|member| {
            let valid = matches!(member.as_str(), "DIRECT" | "REJECT") || node_names.contains(member.as_str()) || usable_groups.contains(member)
                || member.strip_prefix(&node_reference(source_name, "")).is_some_and(|node| node_names.contains(unescape(node).as_str()));
            if !valid && !notice_names.contains(member.as_str()) { issues.push("group:missing-member".into()); }
            valid
        });
        if had_members && group.options.is_empty() && group.sources.is_empty() { issues.push("group:emptied".into()); }
        Some(group)
    }).collect::<Vec<_>>();
    let mut topology = topology_of(source_name, node_names);
    crate::subscription::import_group_defs(&mut topology, source_name, group_defs)?;
    // Imported groups become local groups under their upstream names.
    let owned = owned_names(&topology.groups, source_name, &options.taken);
    let group_ids: HashSet<_> = owned.values().cloned().collect();
    let own = |reference: &str| owned.get(reference).cloned().unwrap_or_else(|| reference.to_string());
    let resolve = |name: &str| {
        let local = own(&group_reference(source_name, name));
        if group_ids.contains(&local) { Some(local) } else { node_names.contains(name).then(|| node_reference(source_name, name)) }
    };
    let mut converted: Vec<String> = convert_rules_with_ids(body, yaml, source, &resolve, issues)?.into_iter()
        .filter(|(id, _)| !options.skip.contains(id)).map(|(_, line)| line).collect();
    let mut groups: Vec<(String, String)> = topology.groups.iter().map(|g| (g.name.clone(), group_line(g, &own))).collect();
    let mut check = Config { groups: topology.groups.iter().map(|g| {
        let mut g = g.clone();
        g.name = own(&g.name);
        g.options = g.options.iter().map(|o| own(o)).collect();
        if let GroupKind::Subnet { default, entries } = &mut g.kind {
            *default = own(default);
            for (_, policy) in entries.iter_mut() { *policy = own(policy); }
        }
        g
    }).collect(), ..Config::default() };
    if !converted.last().is_some_and(|line| line.starts_with("FINAL,")) {
        if options.has_final { return Ok(Copied { groups, rules: converted, owned }); }
        let group = topology.groups.first().map_or_else(|| format!("默认出口 = select, use={source_name}"), |g| format!("默认出口 = select, {}", own(&g.name)));
        check.groups.push(crate::config::parse_group(&group)?);
        groups.push(("默认出口".into(), group));
        converted.push("FINAL,默认出口".into());
    }
    check.rules = vec![Rule::parse(converted.last().expect("FINAL rule"))?];
    check_default_route(&check, source_final)?;
    Ok(Copied { groups, rules: converted, owned })
}

/// The subscription a smart profile's groups and rules come from.
pub const SMART_TEMPLATE_NAME: &str = "Sluice 模板";

/// A smart profile: nodes from `subscriptions` (name, address), groups and rules from
/// a Sluice template (`sluice:template/smart-cn` or `smart-global`), followed on every
/// update. Device settings come from `local`. The local default only carries traffic
/// until the template has loaded once, which for a built-in template is never needed.
pub fn smart_profile(local: &str, variant: &str, subscriptions: &[(String, String)]) -> Result<String> {
    ensure!(matches!(variant, "smart-cn" | "smart-global"), "unknown smart template {variant:?}");
    let mut names = HashSet::new();
    let mut lines = Vec::new();
    for (name, source) in subscriptions {
        validate_source(source, name)?;
        ensure!(name != SMART_TEMPLATE_NAME && names.insert(name.as_str()), "subscription name {name:?} is used twice");
        lines.push(format!("{name} = policy-path=\"{source}\""));
    }
    lines.push(format!("{SMART_TEMPLATE_NAME} = policy-path=\"sluice:template/{variant}\", template=true, import-groups=true, import-rules=true"));
    // Nodes come from the node library (and any subscriptions named here, for the CLI);
    // the default exit takes every node.
    let output = format!("# Smart profile: groups and rules follow the Sluice template; nodes come from the node library.\n[General]\n{}\n\n[Subscription]\n{}\n\n[Proxy Group]\n默认出口 = select, use=*\n\n[Rule]\nSUBSCRIPTION-RULES,{SMART_TEMPLATE_NAME}\nFINAL,默认出口\n",
        local_general(local).join("\n"), lines.join("\n"));
    Config::parse(&output)?;
    Ok(output)
}

/// A managed profile turned into an ordinary local one.
#[derive(Debug, serde::Serialize)]
pub struct Detached {
    pub text: String,
    /// Upstream group references and the local names they became, for saved selections.
    pub renames: std::collections::BTreeMap<String, String>,
}

/// Replaces `from` with `to` where it stands as a whole policy reference.
/// [`replace_reference`] applied only to the lines of the named sections.
fn replace_in_sections(text: &str, sections: &[&str], from: &str, to: &str) -> String {
    let mut current = String::new();
    let mut out = Vec::new();
    for line in text.split('\n') {
        let trimmed = line.trim();
        if trimmed.starts_with('[') && trimmed.ends_with(']') {
            current = trimmed[1..trimmed.len() - 1].trim().to_string();
            out.push(line.to_string());
        } else if sections.contains(&current.as_str()) {
            out.push(replace_reference(line, from, to));
        } else {
            out.push(line.to_string());
        }
    }
    out.join("\n")
}

fn replace_reference(text: &str, from: &str, to: &str) -> String {
    let boundary = |c: Option<char>| c.is_none_or(|c| c.is_whitespace() || matches!(c, ',' | '=' | '"' | '|' | '(' | ')' | ':'));
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(at) = rest.find(from) {
        out.push_str(&rest[..at]);
        let before = out.chars().last();
        let after = rest[at + from.len()..].chars().next();
        out.push_str(if boundary(before) && boundary(after) { to } else { from });
        rest = &rest[at + from.len()..];
    }
    out.push_str(rest);
    out
}

/// Stops following the sources of a managed profile: their groups and rules become
/// local entries where they were loaded, local overrides and skipped rules are kept,
/// and every reference moves to the local names. `sources` holds each managed
/// subscription's text, as last downloaded.
pub fn detach(local: &str, sources: &std::collections::HashMap<String, String>) -> Result<Detached> {
    detach_reserving(local, sources, &HashSet::new())
}

/// [`detach`], where `reserved` are names the detached groups must not take: the shared node
/// library's subscriptions, nodes and chains, which this profile's text does not list.
pub fn detach_reserving(local: &str, sources: &std::collections::HashMap<String, String>, reserved: &HashSet<String>) -> Result<Detached> {
    let config = Config::parse(local)?;
    let mut text = local.to_string();
    let mut renames = std::collections::BTreeMap::new();
    // A detached group takes a name no group, node or subscription has, here or in the library.
    let mut taken: HashSet<String> = config.groups.iter().map(|g| g.name.clone()).filter(|n| !n.starts_with('@'))
        .chain(config.proxies.iter().map(|(n, _)| n.clone()))
        .chain(config.providers.iter().map(|p| p.name.clone()))
        .chain(reserved.iter().cloned()).collect();
    for provider in config.providers.iter().filter(|p| p.import_groups || p.import_rules) {
        let body = decoded(sources.get(&provider.name).ok_or_else(|| anyhow!("subscription {:?} has not been downloaded yet", provider.name))?);
        ensure!(!crate::singbox_nodes::looks_like(&body), "subscription {:?} is a sing-box profile, which is not managed", provider.name);
        let body = rebase_resources(&body, &provider.path)?;
        let yaml = if crate::yaml_nodes::looks_like(&body) { Some(crate::yaml_nodes::load(&body)?) } else { None };
        let mut issues = Vec::new();
        let (parsed, _, notices) = crate::subscription::parse_with_metadata(&body, &provider.path);
        let node_list: Vec<String> = parsed.into_iter().filter(|(name, def)| crate::router::build_outbound(name, def).is_ok()).map(|(name, _)| name).collect();
        let node_names: HashSet<&str> = node_list.iter().map(String::as_str).collect();
        let notice_names: HashSet<&str> = notices.iter().map(String::as_str).collect();
        let group_defs = if provider.import_groups {
            // A template draws on the profile's own node subscriptions, as when it is loaded.
            // A template's "all providers" is every node, as at load time (`use=*`).
            let subs = if provider.template {
                vec![(crate::subscription::ALL_NODES.to_string(), crate::subscription::ALL_NODES.to_string())]
            } else {
                yaml.as_ref().map(|y| provider_subscriptions(y, &provider.path, &provider.name, &mut Vec::new(), &mut Vec::new())).unwrap_or_default()
                    .into_iter().filter(|p| config.providers.iter().any(|known| known.name == p.name)).map(|p| (p.clash, p.name)).collect()
            };
            let sources = crate::subscription::GroupSources { inline: Some(provider.name.clone()), providers: subs };
            crate::subscription::parse_group_defs_report(&provider.name, &body, &sources)?.0
        } else { Vec::new() };
        let skip: HashSet<String> = config.rule_imports.iter().filter(|(_, name, _)| name == &provider.name).flat_map(|(_, _, skip)| skip.iter().cloned()).collect();
        let options = CopyOptions { taken: taken.clone(), skip, has_final: true };
        let copied = copied_topology(&body, yaml.as_ref(), &provider.path, &provider.name, &node_names, &notice_names, group_defs, None, &options, &mut issues)?;
        taken.extend(copied.owned.values().cloned());
        let overridden: HashSet<&str> = config.groups.iter().map(|g| g.name.as_str()).filter(|n| copied.owned.contains_key(*n)).collect();
        let group_lines: Vec<&str> = copied.groups.iter().filter(|(reference, _)| !overridden.contains(reference.as_str())).map(|(_, line)| line.as_str()).collect();
        let (rules, final_rule): (Vec<&String>, Option<&String>) = if provider.import_rules {
            let end = copied.rules.iter().position(|r| r.starts_with("FINAL,")).unwrap_or(copied.rules.len());
            (copied.rules[..end].iter().collect(), copied.rules.get(end))
        } else { (Vec::new(), None) };
        text = detach_text(&text, &provider.name, provider.template, &group_lines, &rules, final_rule)?;
        renames.extend(copied.owned);
    }
    // Only where policies are named: a password or a response body that happens to read
    // `@S/group/Main` is data and stays as written.
    for (from, to) in &renames { text = replace_in_sections(&text, &["Proxy Group", "Rule", "Egress Guard", "DNS Rule", "Node Scope", "General"], from, to); }
    Config::parse(&text)?;
    Ok(Detached { text, renames })
}

/// One subscription's part of [`detach`], as a text edit that keeps the rest as written.
/// A template's line goes entirely (it only ever provided groups and rules); another
/// source keeps its line as a plain node subscription.
fn detach_text(text: &str, name: &str, template: bool, groups: &[&str], rules: &[&String], final_rule: Option<&String>) -> Result<String> {
    let flags = regex::Regex::new(r",\s*import-(?:groups|rules)\s*=\s*true")?;
    let mut out: Vec<String> = Vec::new();
    let mut section = String::new();
    let mut groups_written = false;
    let last_final = {
        let mut current = String::new();
        let mut index = None;
        for (i, line) in text.lines().enumerate() {
            let trimmed = line.trim();
            if trimmed.starts_with('[') && trimmed.ends_with(']') { current = trimmed.to_string(); }
            else if current == "[Rule]" && trimmed.to_ascii_uppercase().starts_with("FINAL,") { index = Some(i); }
        }
        index
    };
    let lines: Vec<&str> = text.lines().collect();
    for (i, line) in lines.iter().enumerate() {
        let trimmed = line.trim();
        if trimmed.starts_with('[') && trimmed.ends_with(']') {
            if section == "[Proxy Group]" && !groups_written { out.extend(groups.iter().map(|g| g.to_string())); groups_written = true; }
            section = trimmed.to_string();
            out.push(line.to_string());
            continue;
        }
        match section.as_str() {
            "[Subscription]" if trimmed.split_once('=').is_some_and(|(n, _)| n.trim() == name) => if !template { out.push(flags.replace_all(line, "").into_owned()) },
            "[Rule]" if trimmed.split(',').next().is_some_and(|k| k.trim().eq_ignore_ascii_case("SUBSCRIPTION-RULES"))
                && trimmed.split(',').nth(1).is_some_and(|n| n.trim() == name) => out.extend(rules.iter().map(|r| r.to_string())),
            "[Rule]" if Some(i) == last_final && final_rule.is_some() => out.push(final_rule.expect("checked").clone()),
            _ => out.push(line.to_string()),
        }
    }
    if section == "[Proxy Group]" && !groups_written { out.extend(groups.iter().map(|g| g.to_string())); groups_written = true; }
    if !groups_written && !groups.is_empty() {
        // Groups go before [Rule], where a profile written by the importer has them.
        let at = out.iter().position(|l| l.trim() == "[Rule]").unwrap_or(out.len());
        let mut block = vec!["[Proxy Group]".to_string()];
        block.extend(groups.iter().map(|g| g.to_string()));
        block.push(String::new());
        out.splice(at..at, block);
    }
    Ok(out.join("\n") + "\n")
}

#[cfg(test)]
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
fn owned_names(groups: &[GroupDef], source: &str, local: &HashSet<String>) -> std::collections::HashMap<String, String> {
    let prefix = group_reference(source, "");
    let mut taken: HashSet<String> = ["DIRECT", "REJECT", "默认出口"].into_iter().map(String::from).chain(local.iter().cloned()).collect();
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
pub(crate) fn unescape(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        // Hex digits from the bytes themselves: slicing the string could cut a character.
        let hex = |b: u8| (b as char).to_digit(16);
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(high), Some(low)) = (hex(bytes[i + 1]), hex(bytes[i + 2])) { out.push((high * 16 + low) as u8); i += 3; continue; }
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
    if !group.sources.is_empty() { parts.push(format!("use={}", group.sources.join("|"))); }
    if !group.sources_by_name.is_empty() { parts.push(format!("use-by-name={}", group.sources_by_name.join("|"))); }
    if let Some(filter) = &group.node_filter { parts.push(format!("node-filter=\"{filter}\"")); }
    if let Some(filter) = &group.node_exclude_filter { parts.push(format!("node-exclude-filter=\"{filter}\"")); }
    if !group.node_exclude_type.is_empty() { parts.push(format!("node-exclude-type={}", group.node_exclude_type.join("|"))); }
    if let Some(region) = &group.node_region { parts.push(format!("node-region={region}")); }
    format!("{} = {}", local(&group.name), parts.join(", "))
}

#[cfg(test)]
mod tests {
    use super::*;
    fn issues(profile: &str) -> std::collections::BTreeMap<String, usize> {
        profile.lines().find_map(|line| line.strip_prefix("# sluice-import-issues: "))
            .map(|json| serde_json::from_str(json).unwrap()).unwrap_or_default()
    }

    /// Whether the import reports a node, group, rule or setting it left out.
    fn has_lost(profile: &str) -> bool {
        issues(profile).keys().any(|key| {
            let family = key.split(':').next().unwrap_or_default();
            !matches!(family, "format" | "count") && !family.ends_with("-degraded")
        })
    }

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
    fn malformed_rules_and_escapes_are_reported_not_panicked_on() {
        assert_eq!(unescape("%中"), "%中");
        assert_eq!(unescape("a%2Fb%"), "a/b%");
        let yaml: serde_norway::Value = serde_norway::from_str("rule-providers: {}\nrules: [\"RULE-SET\", \"RULE-SET,x\", \"MATCH,DIRECT\"]\n").unwrap();
        let mut issues = Vec::new();
        let rules = convert_rules("", Some(&yaml), "https://example.org/c.yaml", &|p| Some(p.to_string()), &mut issues).unwrap();
        assert_eq!(rules, ["FINAL,DIRECT"], "issues: {issues:?}");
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
        let remote = convert(source, "https://example.test/config", BASE).unwrap();
        // HTTPS decryption is only taken from a file the user picked.
        assert!(Config::parse(&remote).unwrap().mitm.ca_p12.is_none());
        assert_eq!(issues(&remote).get("section:MITM"), Some(&1));
        let imported = convert(source, "file:///tmp/source/config.conf", BASE).unwrap();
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
            assert!(has_lost(&imported), "{unsupported}");
        }
        for option in ["dialer-proxy: Other", "smux: {enabled: true, protocol: yamux}", "interface-name: en1", "routing-mark: 42"] {
            let unsupported = SOURCE.replace("password: fixture", &format!("password: fixture, {option}"))
                .replace("proxy-groups:", "  - {name: Good, type: trojan, server: good.example, port: 443, password: fixture}\nproxy-groups:");
            assert!(has_lost(&convert(&unsupported, "https://example.test/profile", BASE).unwrap()));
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
    fn imports_script_sections_and_rebases_their_paths() {
        let source = "[Proxy]\nP = trojan, host, 443, password=x\n[Rule]\nFINAL,P\n[Script]\ncron = type=cron,script-path=test.js,cronexp=\"0 * * * *\"\n";
        let imported = convert(source, "https://example.test/profile", BASE).unwrap();
        assert!(!has_lost(&imported));
        assert!(imported.contains("FINAL,@导入来源/P"));
        assert!(imported.contains("script-path=\"https://example.test/test.js\""));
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

    const MIHOMO: &str = r#"base: &base {type: select, proxies: [A, DIRECT]}
proxies:
  - {name: A, type: ss, server: a.example, port: 8388, cipher: aes-128-gcm, password: fixture, tfo: true}
  - {name: B, type: ss, server: b.example, port: 8388, cipher: aes-128-gcm, password: fixture}
proxy-providers:
  air: {type: file, path: ./air.yaml, interval: 3600, exclude-filter: "过期", health-check: {enable: true, url: 'https://probe.example/'}}
proxy-groups:
  - {name: G1, <<: *base}
  - {name: G2, type: select, proxies: [B], icon: 'https://icons.example/g2.png', hidden: false}
  - {name: G3, type: select, include-all: true, filter: "B`P", exclude-filter: "expired"}
  - {name: G4, type: url-test, use: [air], lazy: true, timeout: 3000}
  - {name: Final, type: select, proxies: [G1, G2, G3, G4, REJECT-DROP]}
rules:
  - DOMAIN-WILDCARD,*.foo.example,G1
  - SRC-IP-CIDR,10.0.0.0/8,DIRECT
  - PROCESS-PATH,/usr/bin/curl,DIRECT
  - DOMAIN-SUFFIX,bar.example,G2
  - MATCH,Final
"#;

    #[test]
    fn mihomo_merge_keys_providers_and_group_filters_convert_without_losing_groups() {
        let imported = convert_named(MIHOMO, "file:///tmp/source/config.yaml", BASE, "Fixture").unwrap();
        assert!(!has_lost(&imported), "{imported}");
        let counts = issues(&imported);
        assert_eq!(counts["node-degraded:tfo"], 1);
        assert_eq!(counts["provider-degraded:health-check"], 1);
        assert_eq!(counts["group-degraded:lazy"], 1);
        assert_eq!((counts["format:clash"], counts["count:groups"], counts["count:rules"]), (1, 5, 5));
        assert!(imported.contains("air = policy-path=\"file:///tmp/source/air.yaml\", update-interval=3600, policy-regex-exclude=\"过期\""), "{imported}");
        let cfg = Config::parse(&imported).unwrap();
        let group = |name: &str| cfg.groups.iter().find(|g| g.name == name).unwrap();
        assert_eq!(group("G1").options, ["@Fixture/A", "DIRECT"]);
        assert_eq!(group("G3").sources, ["Fixture", "air"]);
        assert_eq!(group("G3").sources_by_name, ["Fixture"], "include-all lists the config's own proxies by name, as mihomo");
        assert!(group("G4").sources_by_name.is_empty());
        assert_eq!(group("G3").node_filter.as_deref(), Some("(?:B)|(?:P)"));
        assert_eq!(group("G3").node_exclude_filter.as_deref(), Some("expired"));
        assert_eq!(group("G4").sources, ["air"]);
        assert_eq!(group("Final").options, ["G1", "G2", "G3", "G4", "REJECT"]);
        assert_eq!(cfg.rules[0].matcher.to_string(), "DOMAIN-WILDCARD,*.foo.example");
        assert!(cfg.rules[0].matcher.match_domain("a.b.foo.example"));
        assert_eq!(cfg.rules[1].matcher.to_string(), "SRC-IP,10.0.0.0/8");
        assert_eq!(cfg.rules[2].matcher.to_string(), "PROCESS-PATH,/usr/bin/curl");
    }

    /// mihomo's `include-all`: explicit proxies, then the config's proxies sorted by name, then
    /// every provider sorted by provider name (whatever `use:` says); a provider keeps its order.
    #[tokio::test]
    async fn include_all_orders_nodes_as_mihomo_does() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-include-all-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        std::fs::write(dir.join("zeta.yaml"), "proxies:\n  - {name: Z2, type: trojan, server: z2.example, port: 443, password: x}\n  - {name: Z1, type: trojan, server: z1.example, port: 443, password: x}\n").unwrap();
        std::fs::write(dir.join("alpha.yaml"), "proxies:\n  - {name: A2, type: trojan, server: a2.example, port: 443, password: x}\n  - {name: A1, type: trojan, server: a1.example, port: 443, password: x}\n").unwrap();
        let source = format!(r#"proxies:
  - {{name: b, type: trojan, server: b.example, port: 443, password: x}}
  - {{name: C, type: trojan, server: c.example, port: 443, password: x}}
  - {{name: a, type: trojan, server: a.example, port: 443, password: x}}
proxy-providers:
  zeta: {{type: file, path: {}}}
  alpha: {{type: file, path: {}}}
proxy-groups:
  - {{name: All, type: select, proxies: [DIRECT], include-all: true, use: [zeta]}}
rules:
  - MATCH,All
"#, dir.join("zeta.yaml").display(), dir.join("alpha.yaml").display());
        std::fs::write(dir.join("config.yaml"), &source).unwrap();
        let url = url::Url::from_file_path(dir.join("config.yaml")).unwrap().to_string();
        let imported = convert_named(&source, &url, BASE, "Mine").unwrap();
        let mut cfg = Config::parse(&imported).unwrap();
        crate::subscription::expand(&mut cfg, &dir, true).await.unwrap();
        let all = cfg.groups.iter().find(|g| g.name == "All").unwrap();
        let names: Vec<&str> = all.options.iter().map(|o| o.rsplit('/').next().unwrap()).collect();
        assert_eq!(names, ["DIRECT", "C", "a", "b", "A2", "A1", "Z2", "Z1"], "{imported}");
    }

    #[test]
    fn sub_rules_inline_providers_and_mrs_sets_convert() {
        let source = r#"proxies:
  - {name: HK, type: trojan, server: hk.example, port: 443, password: fixture}
proxy-groups:
  - {name: Main, type: select, proxies: [HK, DIRECT]}
rule-providers:
  ads: {type: inline, behavior: domain, payload: ['+.ads.example', 'exact.example', '*.one.example']}
  lan: {type: inline, behavior: ipcidr, payload: ['10.0.0.0/8', '192.168.0.0/16']}
  apps: {type: inline, behavior: classical, payload: ['PROCESS-NAME,curl', 'DOMAIN-KEYWORD,tracker']}
  cn: {type: http, behavior: domain, format: mrs, url: 'https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/cn.mrs'}
  jp: {type: http, behavior: ipcidr, format: mrs, url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geoip/jp.mrs'}
  own: {type: http, behavior: domain, format: mrs, url: 'https://rules.example/own.mrs'}
sub-rules:
  web:
    - DOMAIN-SUFFIX,google.com,Main
    - MATCH,DIRECT
rules:
  - RULE-SET,ads,REJECT
  - RULE-SET,lan,DIRECT,no-resolve
  - RULE-SET,apps,Main
  - RULE-SET,cn,DIRECT
  - RULE-SET,jp,Main,no-resolve
  - RULE-SET,own,Main
  - SUB-RULE,(NETWORK,tcp),web
  - MATCH,Main
"#;
        let imported = convert(source, "https://example.test/profile", BASE).unwrap();
        let cfg = Config::parse(&imported).unwrap();
        let rules: Vec<String> = cfg.rules.iter().map(|r| format!("{},{}", r.matcher, r.policy)).collect();
        assert_eq!(rules[..10], [
            "DOMAIN-SUFFIX,ads.example,REJECT".to_string(), "DOMAIN,exact.example,REJECT".into(), r"DOMAIN-REGEX,^[^.]+\.one\.example$,REJECT".into(),
            "IP-CIDR,10.0.0.0/8,DIRECT".into(), "IP-CIDR,192.168.0.0/16,DIRECT".into(),
            "PROCESS-NAME,curl,Main".into(), "DOMAIN-KEYWORD,tracker,Main".into(),
            "MRS-SET,https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/cn.mrs,DIRECT".into(),
            "MRS-SET,https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geoip/jp.mrs,Main".into(),
            "MRS-SET,https://rules.example/own.mrs,Main".into(),
        ], "{imported}");
        assert_eq!(rules[10], "AND,((PROTOCOL,TCP),(DOMAIN-SUFFIX,google.com)),Main");
        assert_eq!(rules[11], "AND,((PROTOCOL,TCP)),DIRECT");
        assert_eq!(rules.len(), 13);
        assert!(matches!(&cfg.rules[3].matcher, crate::rule::Matcher::IpCidr { no_resolve: true, .. }));
        assert!(matches!(&cfg.rules[8].matcher, crate::rule::Matcher::RuleSet { no_resolve: true, .. }));
        assert!(!has_lost(&imported), "{imported}");
    }

    #[tokio::test]
    async fn provider_only_profiles_lookaround_filters_and_dialer_chains_match_mihomo() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-provider-only-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        std::fs::write(dir.join("nodes.yaml"), "proxies:\n  - {name: 🇭🇰 香港 01, type: ss, server: 203.0.113.1, port: 443, cipher: aes-128-gcm, password: x}\n  - {name: HK-02 x2, type: trojan, server: 203.0.113.2, port: 443, password: x}\n  - {name: 日本 01, type: ss, server: 203.0.113.3, port: 443, cipher: aes-128-gcm, password: x}\n  - {name: Broken, type: vless, server: 203.0.113.4, port: 443, uuid: not-a-uuid-and-longer-than-thirty-bytes}\n").unwrap();
        // No `proxies:` of its own, mihomo-style filters, empty-fallback and a chained landing node.
        let source = r#"proxy-providers:
  air: {type: file, path: ./nodes.yaml}
x-hk: &hk "^(?i)(?=.*(香港|(?<![a-zA-Z])hk(?![a-zA-Z])))(?!.*(x2)).*$"
proxy-groups:
  - {name: 香港, type: url-test, include-all: true, filter: *hk, empty-fallback: REJECT}
  - {name: 全部, type: select, include-all: true}
  - {name: 链路, type: select, proxies: [落地]}
rules: ['AND,((RULE-SET,ads),(NETWORK,UDP)),REJECT', 'MATCH,全部']
rule-providers:
  ads: {type: file, behavior: domain, path: ./ads.list}
"#.replace("proxy-providers:", "proxies:\n  - {name: 落地, type: trojan, server: 203.0.113.9, port: 443, password: x, dialer-proxy: 香港}\nproxy-providers:");
        std::fs::write(dir.join("ads.list"), "ads.example\n").unwrap();
        std::fs::write(dir.join("config.yaml"), &source).unwrap();
        let url = url::Url::from_file_path(dir.join("config.yaml")).unwrap();
        for managed in [false, true] {
            let text = convert_profile(&source, url.as_str(), BASE, "Fixture", managed).unwrap();
            assert!(!has_lost(&text), "{text}");
            let mut cfg = Config::parse(&text).unwrap();
            cfg.allow_followed_sources = managed;
            crate::subscription::expand(&mut cfg, &dir, true).await.unwrap();
            let members = |name: &str| cfg.groups.iter().find(|g| g.name == name || g.name == group_reference("Fixture", name))
                .unwrap().options.iter().map(|o| local_name(o)).collect::<Vec<_>>();
            assert_eq!(members("香港"), ["🇭🇰 香港 01"], "managed={managed}");
            // The landing node is offered as its relay, except inside the dialer's own path.
            assert_eq!(members("全部"), ["落地", "🇭🇰 香港 01", "HK-02 x2", "日本 01"], "managed={managed}");
            assert_eq!(members("落地"), ["香港", "落地"]);
            assert!(!cfg.subscription_nodes.iter().any(|n| n.name == "Broken"), "a node that cannot be built is skipped");
            assert_eq!(cfg.rules[0].matcher.to_string().split(',').next(), Some("AND"));
            crate::router::Router::new(&cfg).unwrap();
        }
    }

    fn local_name(reference: &str) -> String {
        reference.strip_prefix('@').and_then(|r| r.split_once('/')).map_or_else(|| reference.to_string(), |(_, rest)| unescape(rest.strip_prefix("group/").unwrap_or(rest)))
    }

    #[tokio::test]
    async fn cancelling_management_of_a_smart_profile_leaves_its_rules_on_every_node() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-detach-smart-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        std::fs::write(dir.join("a.yaml"), "proxies:\n  - {name: 香港 01, type: trojan, server: a.example, port: 443, password: x}\n  - {name: 美国 01, type: trojan, server: b.example, port: 443, password: x}\n").unwrap();
        std::fs::write(dir.join(crate::subscription::NODE_LIBRARY_FILE), "[Subscription]\nA = policy-path=a.yaml\n").unwrap();
        let smart = smart_profile(BASE, "smart-cn", &[]).unwrap();
        let sources = [(SMART_TEMPLATE_NAME.to_string(), crate::ruleset::builtin_template("sluice:template/smart-cn").unwrap().to_string())].into_iter().collect();
        let detached = detach(&smart, &sources).unwrap().text;
        assert!(!detached.contains("template=true") && !detached.contains("SUBSCRIPTION-RULES"), "{detached}");
        let mut cfg = Config::parse(&detached).unwrap();
        crate::subscription::merge_node_library(&mut cfg, &dir).unwrap();
        crate::subscription::expand(&mut cfg, &dir, true).await.unwrap();
        let members = |name: &str| cfg.groups.iter().find(|g| g.name == name).map(|g| g.options.clone()).unwrap_or_default();
        assert_eq!(members("香港"), ["@A/香港%2001"]);
        assert_eq!(members("美国"), ["@A/美国%2001"]);
        crate::router::Router::new(&cfg).unwrap();
    }

    #[tokio::test]
    async fn detaching_a_managed_profile_keeps_overrides_skips_and_routes() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-detach-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        std::fs::write(dir.join("air.yaml"), "proxies:\n  - {name: P1, type: trojan, server: p1.example, port: 443, password: fixture}\n").unwrap();
        std::fs::write(dir.join("config.yaml"), MIHOMO).unwrap();
        let url = url::Url::from_file_path(dir.join("config.yaml")).unwrap();
        let managed = convert_profile(MIHOMO, url.as_str(), BASE, "Fixture", true).unwrap();
        // The user's own rule, a skipped source rule and a local version of G2.
        let skipped = rule_id("DOMAIN-SUFFIX,bar.example,G2");
        let local = managed
            .replace("[Rule]\nSUBSCRIPTION-RULES,Fixture", &format!("[Rule]\nDOMAIN,mine.example,DIRECT\nSUBSCRIPTION-RULES,Fixture,skip={skipped}"))
            .replace("[Proxy Group]\n", "[Proxy Group]\n@Fixture/group/G2 = select, DIRECT, @Fixture/B\n");
        let load = |text: String| { let dir = &dir; async move {
            let mut cfg = Config::parse(&text).unwrap();
            // The profile as it was, following its source, is the routing to keep.
            cfg.allow_followed_sources = true;
            crate::subscription::expand(&mut cfg, dir, true).await.unwrap();
            (crate::router::Router::new(&cfg).unwrap(), cfg)
        } };
        let (before, cfg) = load(local.clone()).await;
        assert!(cfg.rule_origins.iter().flatten().all(|(_, id)| id != &skipped));
        let sources = std::collections::HashMap::from([("Fixture".to_string(), MIHOMO.to_string())]);
        let detached = detach(&local, &sources).unwrap();
        assert!(!detached.text.contains("import-rules") && !detached.text.contains("SUBSCRIPTION-RULES"), "{}", detached.text);
        assert_eq!(detached.renames["@Fixture/group/G2"], "G2");
        assert!(detached.text.contains("G2 = select, DIRECT, @Fixture/B"), "the local version replaces the upstream G2");
        let (after, cfg) = load(detached.text.clone()).await;
        assert_eq!(cfg.rules[0].matcher.to_string(), "DOMAIN,mine.example");
        assert_eq!(cfg.rules.last().unwrap().policy, "Final");
        for host in ["mine.example", "a.foo.example", "x.bar.example", "other.example"] {
            let (a, b) = (route(&before, host).await, route(&after, host).await);
            assert_eq!(a, b, "{host}");
        }
    }

    #[test]
    fn detaching_leaves_data_alone_and_does_not_take_a_node_name() {
        // A password that reads like a group reference, and a manual node named like a group.
        let with_data = "[Proxy]\nG2 = trojan, n.example, 443, password=\"@Fixture/group/G1\"\n";
        let local = convert_profile(MIHOMO, "https://example.org/config.yaml", BASE, "Fixture", true).unwrap()
            .replacen("[Proxy Group]", &format!("{with_data}[Proxy Group]"), 1);
        let sources = std::collections::HashMap::from([("Fixture".to_string(), MIHOMO.to_string())]);
        let detached = detach(&local, &sources).unwrap();
        assert!(detached.text.contains("password=\"@Fixture/group/G1\""), "credentials are not rewritten: {}", detached.text);
        assert_ne!(detached.renames.get("@Fixture/group/G2").map(String::as_str), Some("G2"), "G2 is a node's name");
        let reserved = HashSet::from(["G1".to_string()]);
        let detached = detach_reserving(&local, &sources, &reserved).unwrap();
        assert_ne!(detached.renames.get("@Fixture/group/G1").map(String::as_str), Some("G1"), "G1 is a library name");
    }

    async fn smart(dir: &std::path::Path, variant: &str, subscriptions: &[(&str, &[&str])]) -> (Config, crate::router::Router) {
        smart_with_regions(dir, variant, subscriptions, &[]).await
    }

    /// `regions`: (subscription index, node index, confirmed exit region).
    async fn smart_with_regions(dir: &std::path::Path, variant: &str, subscriptions: &[(&str, &[&str])], regions: &[(usize, usize, &str)]) -> (Config, crate::router::Router) {
        let mut subs = Vec::new();
        for (index, (name, nodes)) in subscriptions.iter().enumerate() {
            let file = dir.join(format!("{name}.yaml"));
            let list: String = nodes.iter().enumerate().map(|(i, n)| format!("  - {{name: \"{n}\", type: trojan, server: n{i}.s{index}.example, port: 443, password: x}}\n")).collect();
            std::fs::write(&file, format!("proxies:\n{list}")).unwrap();
            subs.push((name.to_string(), url::Url::from_file_path(&file).unwrap().to_string()));
        }
        let text = smart_profile(BASE, variant, &subs).unwrap();
        let mut cfg = Config::parse(&text).unwrap();
        cfg.node_regions = regions.iter().map(|(sub, node, region)| (format!("trojan|n{node}.s{sub}.example|443"), region.to_string())).collect();
        crate::subscription::expand(&mut cfg, dir, true).await.unwrap();
        let router = crate::router::Router::new(&cfg).unwrap();
        (cfg, router)
    }

    fn group_names(cfg: &Config) -> Vec<String> {
        let prefix = group_reference(SMART_TEMPLATE_NAME, "");
        cfg.groups.iter().filter_map(|g| g.name.strip_prefix(&prefix).map(unescape)).collect()
    }

    fn members(cfg: &Config, name: &str) -> Vec<String> {
        let reference = group_reference(SMART_TEMPLATE_NAME, name);
        cfg.groups.iter().find(|g| g.name == reference).unwrap().options.iter()
            .map(|o| o.strip_prefix('@').and_then(|r| r.split_once('/')).map_or_else(|| o.clone(), |(_, rest)| unescape(rest.strip_prefix("group/").unwrap_or(rest)))).collect()
    }

    #[tokio::test]
    async fn smart_profiles_show_only_regions_that_have_nodes_and_leave_out_high_rates() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-smart-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        let (cfg, router) = smart(&dir, "smart-cn", &[
            ("机场A", &["🇭🇰 香港 01", "HK-02 x2", "香港 家宽 0.5x", "🇯🇵 日本 东京 01", "US-SJC 01", "Frankfurt 01"]),
            ("机场B", &["🇸🇬 新加坡 01", "美国 高倍率 10x"]),
        ]).await;
        let groups = group_names(&cfg);
        assert!(!groups.contains(&"台湾".to_string()) && !groups.contains(&"韩国".to_string()), "{groups:?}");
        assert_eq!(members(&cfg, "香港"), ["🇭🇰 香港 01", "香港 家宽 0.5x"]);
        assert_eq!(members(&cfg, "美国"), ["US-SJC 01"]);
        assert_eq!(members(&cfg, "其他地区"), ["Frankfurt 01"]);
        assert_eq!(members(&cfg, "全部节点").len(), 8);
        assert!(!members(&cfg, "自动选择").iter().any(|n| n.contains("x2") || n.contains("10x")));
        assert_eq!(members(&cfg, "默认出口"), ["自动选择", "香港", "日本", "新加坡", "美国", "其他地区", "全部节点", "DIRECT"]);
        // AI never defaults to Hong Kong: its first choice keeps one non-HK, normal-rate exit per site.
        assert_eq!(members(&cfg, "AI")[0], "AI 自动");
        assert_eq!(members(&cfg, "AI 自动"), ["🇯🇵 日本 东京 01", "US-SJC 01", "Frankfurt 01", "🇸🇬 新加坡 01"]);
        // GeoSite data is not loaded in tests; the rules themselves are checked.
        let rules: Vec<String> = cfg.rules.iter().map(|r| format!("{},{}", r.matcher, r.policy)).collect();
        assert!(rules.contains(&"GEOSITE,cn,DIRECT".to_string()) && rules.contains(&"GEOIP,CN,DIRECT".to_string()));
        assert!(rules.contains(&format!("GEOSITE,openai,{}", group_reference(SMART_TEMPLATE_NAME, "AI"))));
        router.resolve(&group_reference(SMART_TEMPLATE_NAME, "AI")).unwrap();
        assert_eq!(cfg.rules.last().unwrap().policy, group_reference(SMART_TEMPLATE_NAME, "默认出口"));
    }

    /// Every rule of both templates converts (none dropped as unsupported), the loaded template
    /// reports its version and source, and a choice saved for a group the template folded into
    /// another (Telegram → 社交) carries over.
    #[tokio::test]
    async fn both_templates_load_every_rule_report_their_version_and_carry_renamed_choices() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-smart-all-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        for variant in ["smart-cn", "smart-global"] {
            let (cfg, router) = smart(&dir, variant, &[("机场", &["🇭🇰 香港 01", "🇺🇸 美国 01", "🇯🇵 日本 01"])]).await;
            let text = crate::ruleset::builtin_template(&format!("sluice:template/{variant}")).unwrap();
            let written = text.lines().skip_while(|l| *l != "rules:").filter(|l| l.starts_with("  - ")).count();
            let info = cfg.subscriptions.iter().find(|s| s.group == SMART_TEMPLATE_NAME).unwrap();
            assert_eq!(info.rules, Some(written), "{variant}: every template rule converts");
            assert_eq!(info.template, Some(crate::subscription::TemplateStatus { version: crate::ruleset::template_version(text), from: "builtin".into(), renamed_overrides: Vec::new() }));
            let social = group_reference(SMART_TEMPLATE_NAME, "社交");
            let hong_kong = group_reference(SMART_TEMPLATE_NAME, "香港");
            router.restore_selections(&[(group_reference(SMART_TEMPLATE_NAME, "Telegram"), hong_kong.clone())].into());
            let selected = |name: &str| router.groups().into_iter().find(|g| g.name == name).unwrap().selected;
            assert_eq!(selected(&social), hong_kong, "{variant}");
            // A choice of 社交 itself wins over the folded group's.
            router.restore_selections(&[(group_reference(SMART_TEMPLATE_NAME, "Telegram"), hong_kong.clone()),
                (social.clone(), group_reference(SMART_TEMPLATE_NAME, "默认出口"))].into());
            assert_eq!(selected(&social), group_reference(SMART_TEMPLATE_NAME, "默认出口"));
        }
    }

    /// A local version of a group the template renamed (Telegram → 社交) overrides nothing any
    /// more; the template reports it so the app can rename it. A local 社交 of its own, or a
    /// local Telegram while the template still has Telegram, is not reported.
    #[tokio::test]
    async fn a_local_override_of_a_renamed_template_group_is_reported() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-smart-override-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        let file = dir.join("机场.yaml");
        std::fs::write(&file, "proxies:\n  - {name: \"🇭🇰 香港 01\", type: trojan, server: a.example, port: 443, password: x}\n").unwrap();
        let subs = vec![("机场".to_string(), url::Url::from_file_path(&file).unwrap().to_string())];
        let base = smart_profile(BASE, "smart-global", &subs).unwrap();
        let telegram = group_reference(SMART_TEMPLATE_NAME, "Telegram");
        let social = group_reference(SMART_TEMPLATE_NAME, "社交");
        let with_groups = |groups: &[&str]| {
            let lines: String = groups.iter().map(|g| format!("{g} = select, DIRECT\n")).collect();
            if base.contains("[Proxy Group]\n") { base.replacen("[Proxy Group]\n", &format!("[Proxy Group]\n{lines}"), 1) } else { format!("{base}\n[Proxy Group]\n{lines}") }
        };
        let load = |text: String| { let dir = dir.to_path_buf(); async move {
            let mut cfg = Config::parse(&text).unwrap();
            crate::subscription::expand(&mut cfg, &dir, true).await.unwrap();
            cfg.subscriptions.iter().find(|s| s.group == SMART_TEMPLATE_NAME).unwrap().template.clone().unwrap().renamed_overrides
        }};
        assert_eq!(load(with_groups(&[&telegram])).await, [crate::subscription::RenamedOverride { from: telegram.clone(), to: social.clone() }]);
        assert!(load(with_groups(&[&telegram, &social])).await.is_empty(), "社交 already has a local version");
        assert!(load(base.clone()).await.is_empty());
    }

    #[tokio::test]
    async fn confirmed_exit_regions_place_nodes_whatever_their_names_say() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-smart-regions-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        // "香港 01" actually exits in Japan; "Node X" in Germany; "HK-02 x2" really is in Hong Kong.
        let (cfg, _) = smart_with_regions(&dir, "smart-cn", &[("机场", &["香港 01", "Node X", "HK-02 x2", "香港 03"])],
            &[(0, 0, "JP"), (0, 1, "DE"), (0, 2, "HK")]).await;
        assert_eq!(members(&cfg, "日本"), ["香港 01"]);
        assert_eq!(members(&cfg, "香港"), ["香港 03"], "a high-rate node stays out even when its exit is confirmed");
        assert_eq!(members(&cfg, "其他地区"), ["Node X"]);
        assert!(members(&cfg, "默认出口").contains(&"日本".to_string()));
    }

    #[tokio::test]
    async fn smart_profiles_list_the_subscription_entries_they_cannot_use() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-smart-skip-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        let yaml = dir.join("机场.yaml");
        std::fs::write(&yaml, concat!(
            "proxies:\n",
            "  - {name: 🇭🇰 香港 01, type: trojan, server: a.example, port: 443, password: x}\n",
            "  - {name: 🇭🇰 香港 Sudoku, type: sudoku, server: b.example, port: 443, key: secret-auth}\n",
            "  - {name: 🇯🇵 日本 smux, type: ss, server: c.example, port: 443, cipher: aes-128-gcm, password: secret-pw, smux: {enabled: true, protocol: yamux}}\n",
            "  - {name: 🇺🇸 美国 mieru, type: mieru, server: d.example, port: 2999, transport: UDP, username: u, password: secret-pw}\n",
            "  - {name: 🇸🇬 新加坡 坏, type: vless, server: e.example, port: 443, uuid: not-a-uuid-and-longer-than-thirty-bytes}\n",
            "  - {name: 🇯🇵 排除, type: juicity, server: f.example, port: 443, uuid: x, password: x}\n",
        )).unwrap();
        let links = dir.join("links.txt");
        std::fs::write(&links, "trojan://x@g.example:443#%E6%97%A5%E6%9C%AC%2002\nsudoku://h.example:443?key=secret#%E9%A6%99%E6%B8%AF%20Ju\nss://bad#坏链接\n").unwrap();
        let subs = vec![("机场".to_string(), url::Url::from_file_path(&yaml).unwrap().to_string()),
                        ("链接".to_string(), url::Url::from_file_path(&links).unwrap().to_string())];
        let text = smart_profile(BASE, "smart-cn", &subs).unwrap()
            .replace(&format!("机场 = policy-path=\"{}\"", subs[0].1), &format!("机场 = policy-path=\"{}\", policy-regex-exclude=\"排除\"", subs[0].1));
        let mut cfg = Config::parse(&text).unwrap();
        crate::subscription::expand(&mut cfg, &dir, true).await.unwrap();
        let info = |name: &str| cfg.subscriptions.iter().find(|s| s.group == name).unwrap().clone();
        let airport = info("机场");
        assert_eq!(airport.node_count, 1);
        let mut entries: Vec<_> = airport.skipped.iter().map(|n| (n.name.as_str(), n.key.as_str(), n.kept)).collect();
        entries.sort();
        assert_eq!(entries, [("🇭🇰 香港 Sudoku", "node-type:sudoku", false), ("🇯🇵 日本 smux", "node-option:smux.protocol", false),
                             ("🇸🇬 新加坡 坏", "node:invalid", false), ("🇺🇸 美国 mieru", "node-option:transport", false)],
                   "a filtered-out entry is not listed");
        let links = info("链接");
        assert_eq!(links.node_count, 1);
        let entries: Vec<_> = links.skipped.iter().map(|n| (n.name.as_str(), n.key.as_str())).collect();
        assert_eq!(entries, [("香港 Ju", "node-type:sudoku"), ("坏链接", "node:invalid")]);
        // The API shows names and reasons locally; report keys never carry values.
        let json = serde_json::to_string(&airport).unwrap();
        assert!(json.contains("\"skipped\":[{\"name\":\"🇭🇰 香港 Sudoku\""), "{json}");
        assert!(cfg.subscriptions.iter().flat_map(|s| &s.skipped).all(|n| !n.key.contains("secret") && !n.key.contains("example")));
    }

    #[tokio::test]
    async fn smart_profiles_hold_up_with_one_node_unknown_names_and_many_nodes() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-smart-edge-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        let (cfg, _) = smart(&dir, "smart-cn", &[("单个", &["节点 1"])]).await;
        assert_eq!(group_names(&cfg).iter().filter(|g| ["香港", "日本", "美国"].contains(&g.as_str())).count(), 0);
        assert_eq!(members(&cfg, "其他地区"), ["节点 1"]);
        assert_eq!(members(&cfg, "AI"), ["AI 自动", "其他地区", "默认出口"]);
        let note = |cfg: &Config, name: &str| cfg.groups.iter().find(|g| g.name == group_reference(SMART_TEMPLATE_NAME, name)).unwrap().note;
        assert_eq!(note(&cfg, "AI"), None, "an unknown region still leaves AI a region to pick");
        // Every node in Hong Kong: AI keeps only the default egress and says so; the
        // groups that still reach a region (社交 via 香港) carry no note.
        let (cfg, router) = smart(&dir, "smart-cn", &[("香港机场", &["🇭🇰 香港 01", "HK 02", "香港 03 x2"])]).await;
        assert_eq!(members(&cfg, "AI"), ["默认出口"]);
        assert_eq!(note(&cfg, "AI"), Some("regions-unavailable"));
        assert!(cfg.groups.iter().filter(|g| !g.name.ends_with("/AI")).all(|g| g.note.is_none()));
        let ai = router.groups().into_iter().find(|g| g.name == group_reference(SMART_TEMPLATE_NAME, "AI")).unwrap();
        assert_eq!(ai.note, Some("regions-unavailable"));
        let many: Vec<String> = (0..1000).map(|i| format!("{} {i:03}", ["香港", "日本", "美国", "Node"][i % 4])).collect();
        let many: Vec<&str> = many.iter().map(String::as_str).collect();
        let (cfg, router) = smart(&dir, "smart-global", &[("大机场", &many)]).await;
        assert_eq!(members(&cfg, "全部节点").len(), 1000);
        assert_eq!(members(&cfg, "香港").len(), 250);
        // Abroad, mainland sites go to 回国 (direct by default, or a mainland node), never DIRECT outright.
        let mainland: Vec<_> = cfg.rules.iter().filter(|r| ["GEOIP,CN", "GEOSITE,cn"].contains(&r.matcher.to_string().as_str())).map(|r| r.policy.clone()).collect();
        assert_eq!(mainland, [group_reference(SMART_TEMPLATE_NAME, "回国"), group_reference(SMART_TEMPLATE_NAME, "回国")]);
        assert_eq!(members(&cfg, "回国"), ["DIRECT"], "no mainland nodes: the 中国 group is left out");
        router.resolve(&group_reference(SMART_TEMPLATE_NAME, "默认出口")).unwrap();
        assert!(smart_profile(BASE, "smart-moon", &[("A".into(), "https://a.example".into())]).is_err());
        assert!(smart_profile(BASE, "smart-cn", &[]).is_ok(), "nodes can all come from the node library");
    }

    /// A custom profile started from Sluice's rules before any node exists: its `AI 自动`
    /// smart group has no nodes yet and holds the REJECT placeholder like the other groups,
    /// which must still load (a written `smart, REJECT` stays an error, see router tests).
    #[tokio::test]
    async fn rules_copied_from_a_template_load_before_any_node_exists() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-smart-empty-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        for variant in ["smart-cn", "smart-global"] {
            let sources = [(SMART_TEMPLATE_NAME.to_string(), crate::ruleset::builtin_template(&format!("sluice:template/{variant}")).unwrap().to_string())].into_iter().collect();
            let detached = detach(&smart_profile(BASE, variant, &[]).unwrap(), &sources).unwrap();
            let mut cfg = Config::parse(&detached.text).unwrap();
            crate::subscription::expand(&mut cfg, &dir, true).await.unwrap();
            let smart = cfg.groups.iter().find(|g| g.name == "AI 自动").unwrap();
            assert!(smart.empty && smart.options == ["REJECT"], "{variant}: {:?}", smart.options);
            crate::router::Router::new(&cfg).unwrap();
        }
    }

    #[test]
    fn references_are_renamed_only_where_they_stand_alone() {
        assert_eq!(replace_reference("A = select, @S/group/X, @S/group/XY\nOR,((DOMAIN,a)),@S/group/X", "@S/group/X", "X"),
            "A = select, X, @S/group/XY\nOR,((DOMAIN,a)),X");
    }

    #[test]
    fn an_import_whose_default_route_reaches_no_node_is_refused() {
        let source = "proxies:\n  - {name: A, type: mieru, server: a.example, port: 443}\n  - {name: B, type: trojan, server: b.example, port: 443, password: fixture}\nproxy-groups:\n  - {name: Main, type: select, proxies: [A]}\n  - {name: Other, type: select, proxies: [B]}\nrules: ['DOMAIN,b.example,Other', 'MATCH,Main']\n";
        let error = convert(source, "https://example.test/profile", BASE).unwrap_err().to_string();
        assert!(error.contains("没有可用节点"), "{error}");
        assert!(convert_profile(source, "https://example.test/profile", BASE, "Fixture", true).is_err());
        // A source that rejects unmatched traffic on purpose keeps doing so.
        let rejecting = source.replace("MATCH,Main", "MATCH,REJECT");
        assert!(convert(&rejecting, "https://example.test/profile", BASE).is_ok());
    }

    #[test]
    fn surge_managed_header_sets_the_update_interval() {
        let source = "#!MANAGED-CONFIG https://example.test/surge.conf interval=43200 strict=true\n[Proxy]\nHK = trojan, hk.example, 443, password=fixture\n[Proxy Group]\nMain = select, HK\n[Rule]\nFINAL,Main\n";
        for managed in [false, true] {
            let imported = convert_profile(source, "https://example.test/surge.conf", BASE, "Fixture", managed).unwrap();
            assert_eq!(Config::parse(&imported).unwrap().providers[0].update_interval_secs, 43200);
            assert_eq!(issues(&imported)["format:surge"], 1);
        }
    }

    async fn route(router: &crate::router::Router, host: &str) -> String {
        router.decide(&crate::util::Target::new(host, 443)).await.unwrap().outbound
    }

    #[test]
    fn imported_issue_keys_cannot_contain_source_values() {
        let source = format!("{SOURCE}\nsecret.example/credential: true\n");
        let imported = convert(&source, "https://example.test/profile", BASE).unwrap();
        let issue_line = imported.lines().find(|line| line.starts_with("# sluice-import-issues:")).unwrap();
        assert!(issue_line.contains("setting:other"));
        assert!(!issue_line.contains("secret.example"));
        assert_eq!(issue_key("setting", "experimental"), "setting:experimental");
    }

    #[test]
    fn client_wrapper_metadata_does_not_create_compatibility_notices() {
        let source = format!("{SOURCE}\ncfw-a: true\ncfw-b: example\n");
        let imported = convert(&source, "https://example.test/profile", BASE).unwrap();
        assert!(!has_lost(&imported));
    }

    #[test]
    fn native_profiles_keep_their_own_rules_and_settings() {
        assert_eq!(convert(BASE, "file:///tmp/original.conf", "").unwrap(), BASE);
        let invalid = SOURCE.replace("DOMAIN-SUFFIX,office.test,Main", "UNSUPPORTED,office.test,Main");
        assert!(has_lost(&convert(&invalid, "https://example.test/config", BASE).unwrap()));
        let missing = SOURCE.replace("MATCH,Main", "MATCH,Unknown");
        assert!(has_lost(&convert(&missing, "https://example.test/config", BASE).unwrap()));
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
        assert!(has_lost(&convert(source,"https://subscription.example/anytls",BASE).unwrap()));
        assert!(convert_nodes_named(&source.replace("password: secret","password: secret, shadow-tls-opts: {password: x}"),"https://subscription.example/anytls",BASE,Path::new("."),"测试订阅").is_err());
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
        assert!(has_lost(&imported));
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
            assert!(has_lost(&imported), "full={full}");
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
            let body = format!("proxies: [{{name: Node, type: vmess, server: proxy.test, port: 443, uuid: 11111111-1111-1111-1111-111111111111, {options}}}, {{name: Good, type: trojan, server: good.example, port: 443, password: fixture}}]\nproxy-groups: [{{name: Main, type: select, proxies: [Node, Good]}}]\nrules: ['MATCH,Main']\n");
            for full in [false, true] {
                let result = if full { convert(&body, "https://example.test/tls.yaml", BASE) }
                    else { convert_nodes_named(&body, "https://example.test/tls.yaml", BASE, Path::new("."), "Fixture") };
                assert!(has_lost(&result.unwrap()), "full={full}, {options}");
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
            assert!(has_lost(&imported), "{filter}");
        }
        for condition in ["bad.*label.test", "bad.test.", "bad domain.test"] {
            let body = format!("{SOURCE}\ndns:\n  nameserver-policy:\n    '{condition}': 192.0.2.53\n");
            assert!(has_lost(&convert(&body, "https://example.test/dns.yaml", BASE).unwrap()), "{condition}");
        }
    }

    #[test]
    fn maps_domain_rule_providers_and_resolves_relative_sources() {
        let yaml = SOURCE.replace("  - MATCH,Main", "  - RULE-SET,Office,Main\n  - MATCH,Main\nrule-providers:\n  Office: {type: http, behavior: domain, url: ./office.list}");
        let imported = convert(&yaml, "https://example.test/profiles/config", BASE).unwrap();
        assert!(imported.contains("DOMAIN-SET,https://example.test/profiles/office.list,Main"));
    }
}

#[cfg(test)]
mod script_tests {
    use super::*;
    #[test]
    fn script_surge_import_keeps_hooks_rules_hosts_and_rebases_paths() {
        let text="[Proxy]\nP=trojan,example.org,443,password=test\n[Rule]\nSCRIPT,check,P,requires-resolve\nFINAL,P\n[Host]\na.example=script:lookup\n[Script]\ncheck=type=rule,script-path=./check.js\nlookup=type=dns,script-path=./lookup.js\n";
        let imported=convert(text,"https://example.org/config/profile.conf","").unwrap();let cfg=Config::parse(&imported).unwrap();
        crate::script::validate_references(&cfg).unwrap();assert_eq!(cfg.scripts[0].path,"https://example.org/config/check.js");
        assert!(imported.contains("SCRIPT,check,@"));assert_eq!(cfg.hosts[0].1,"script:lookup");
        for option in ["type=generic","type=dns,engine=webview","type=dns,policy-descriptor=bad"] {assert!(Config::parse(&format!("[Script]\na={option},script-path=a.js\n")).is_err());}
    }
}
