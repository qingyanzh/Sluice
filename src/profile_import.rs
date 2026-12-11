//! Import a whole INI/YAML profile as a local profile the user owns.
//!
//! Nodes stay live: the source becomes a nodes-only `[Subscription]`. Policy groups
//! and rules are copied once as ordinary local groups and rules, so the result
//! behaves exactly like a profile the user wrote and can be edited freely.
use std::collections::HashSet;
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

/// The source's nodes as the subscription catalog that group import checks members against.
fn topology_of(source_name: &str, node_names: &HashSet<&str>) -> Config {
    Config { subscription_nodes: node_names.iter().map(|name| crate::subscription::SubscriptionNode {
        id: node_reference(source_name, name), name: name.to_string(), source: source_name.into(),
        kind: String::new(), server: String::new(), port: 0, udp: true,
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
    for provider in config.providers.iter().filter(|p| p.template) {
        let body = decoded(sources.get(&provider.name).ok_or_else(|| anyhow!("template {:?} has not been downloaded yet", provider.name))?);
        let body = rebase_resources(&body, &provider.path)?;
        let yaml = if crate::yaml_nodes::looks_like(&body) { Some(crate::yaml_nodes::load(&body)?) } else { None };
        let mut issues = Vec::new();
        let (parsed, _, notices) = crate::subscription::parse_with_metadata(&body, &provider.path);
        let node_list: Vec<String> = parsed.into_iter().filter(|(name, def)| crate::router::build_outbound(name, def).is_ok()).map(|(name, _)| name).collect();
        let node_names: HashSet<&str> = node_list.iter().map(String::as_str).collect();
        let notice_names: HashSet<&str> = notices.iter().map(String::as_str).collect();
        // A template's "all providers" is every node, as at load time (`use=*`).
        let sources = crate::subscription::GroupSources { inline: Some(provider.name.clone()),
            providers: vec![(crate::subscription::ALL_NODES.to_string(), crate::subscription::ALL_NODES.to_string())] };
        let group_defs = crate::subscription::parse_group_defs_report(&provider.name, &body, &sources)?.0;
        let skip: HashSet<String> = config.rule_imports.iter().filter(|(_, name, _)| name == &provider.name).flat_map(|(_, _, skip)| skip.iter().cloned()).collect();
        let options = CopyOptions { taken: taken.clone(), skip, has_final: true };
        let copied = copied_topology(&body, yaml.as_ref(), &provider.path, &provider.name, &node_names, &notice_names, group_defs, None, &options, &mut issues)?;
        taken.extend(copied.owned.values().cloned());
        let overridden: HashSet<&str> = config.groups.iter().map(|g| g.name.as_str()).filter(|n| copied.owned.contains_key(*n)).collect();
        let group_lines: Vec<&str> = copied.groups.iter().filter(|(reference, _)| !overridden.contains(reference.as_str())).map(|(_, line)| line.as_str()).collect();
        let end = copied.rules.iter().position(|r| r.starts_with("FINAL,")).unwrap_or(copied.rules.len());
        text = detach_text(&text, &provider.name, &group_lines, &copied.rules[..end].iter().collect::<Vec<_>>(), copied.rules.get(end))?;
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
fn detach_text(text: &str, name: &str, groups: &[&str], rules: &[&String], final_rule: Option<&String>) -> Result<String> {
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
            "[Subscription]" if trimmed.split_once('=').is_some_and(|(n, _)| n.trim() == name) => {},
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
    if let GroupKind::UrlTest { tolerance_ms, metric } = group.kind {
        parts.push(format!("tolerance={tolerance_ms}"));
        if metric != crate::config::DEFAULT_LATENCY_METRIC { parts.push(format!("latency-metric={}", metric.name())); }
    }
    if !group.sources.is_empty() { parts.push(format!("use={}", group.sources.join("|"))); }
    if !group.sources_by_name.is_empty() { parts.push(format!("use-by-name={}", group.sources_by_name.join("|"))); }
    if let Some(filter) = &group.node_filter { parts.push(format!("node-filter=\"{filter}\"")); }
    if let Some(filter) = &group.node_exclude_filter { parts.push(format!("node-exclude-filter=\"{filter}\"")); }
    if !group.node_exclude_type.is_empty() { parts.push(format!("node-exclude-type={}", group.node_exclude_type.join("|"))); }
    if let Some(region) = &group.node_region { parts.push(format!("node-region={region}")); }
    if !group.node_exclude_regions.is_empty() { parts.push(format!("node-exclude-regions={}", group.node_exclude_regions.join("|"))); }
    if let Some(filter) = &group.node_exclude_region_filter { parts.push(format!("node-exclude-region-filter=\"{filter}\"")); }
    format!("{} = {}", local(&group.name), parts.join(", "))
}

#[cfg(test)]
mod tests {
    use super::*;

    const BASE: &str = "[General]\napi-listen = 127.0.0.1:6170\nenhanced-mode = false\n[Rule]\nFINAL,DIRECT\n";

    #[tokio::test]
    async fn cancelling_management_of_a_smart_profile_leaves_its_rules_on_every_node() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-detach-smart-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        std::fs::write(dir.join("a.yaml"), "proxies:\n  - {name: 香港 01, type: trojan, server: a.example, port: 443, password: x}\n  - {name: 美国 01, type: trojan, server: b.example, port: 443, password: x}\n").unwrap();
        std::fs::write(dir.join(crate::subscription::NODE_LIBRARY_FILE), "[Subscription]\nA = policy-path=a.yaml\n").unwrap();
        let smart = smart_profile(BASE, "smart-cn", &[]).unwrap();
        let sources = [(SMART_TEMPLATE_NAME.to_string(), crate::ruleset::builtin_template("sluice:template/smart-cn").unwrap().to_string())].into_iter().collect();
        let detached = detach_reserving(&smart, &sources, &HashSet::new()).unwrap().text;
        assert!(!detached.contains("template=true") && !detached.contains("SUBSCRIPTION-RULES"), "{detached}");
        let mut cfg = Config::parse(&detached).unwrap();
        crate::subscription::merge_node_library(&mut cfg, &dir).unwrap();
        crate::subscription::expand(&mut cfg, &dir, true).await.unwrap();
        let members = |name: &str| cfg.groups.iter().find(|g| g.name == name).map(|g| g.options.clone()).unwrap_or_default();
        assert_eq!(members("香港"), ["@A/香港%2001"]);
        assert_eq!(members("美国"), ["@A/美国%2001"]);
        crate::router::Router::new(&cfg).unwrap();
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
            std::fs::write(&file, if list.is_empty() { "proxies: []\n".to_string() } else { format!("proxies:\n{list}") }).unwrap();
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
    async fn service_templates_offer_only_region_eligible_nodes_and_reject_unsafe_selections() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-service-regions-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        for variant in ["smart-cn", "smart-global"] {
            let (cfg, router) = smart(&dir, variant, &[("A", &["香港 01", "中国 回国", "美国 01", "日本 2x"])]).await;
            for service in ["AI", "TikTok"] {
                let automatic = format!("{service} 自动");
                assert_eq!(members(&cfg, &automatic), ["美国 01"]);
                assert_eq!(members(&cfg, service), [automatic.as_str(), "美国 01"]);
                let group = group_reference(SMART_TEMPLATE_NAME, service);
                assert!(router.select(&group, &group_reference(SMART_TEMPLATE_NAME, "默认出口")).is_err());
                assert!(router.select(&group, &group_reference(SMART_TEMPLATE_NAME, "全部节点")).is_err());
                assert!(router.select(&group, "@A/香港%2001").is_err());
                router.restore_selections(&[(group.clone(), "@A/香港%2001".to_string())].into());
                assert_ne!(router.resolve(&group).unwrap(), "@A/香港%2001");
                assert!(router.select(&group, "@A/美国%2001").is_ok());
            }
            assert!(members(&cfg, "流媒体").contains(&"香港".to_string()));
        }
    }

    #[tokio::test]
    async fn service_region_exclusions_prefer_confirmed_exits_over_names() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-service-proof-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        for variant in ["smart-cn", "smart-global"] {
            let (cfg, _) = smart_with_regions(&dir, variant,
                &[("A", &["香港 01", "美国 01", "中国 回国", "日本 2x", "New Zealand"])],
                &[(0, 0, "US"), (0, 1, "HK"), (0, 2, "JP"), (0, 3, "US")]).await;
            for service in ["AI", "TikTok"] {
                assert_eq!(members(&cfg, &format!("{service} 自动")), ["香港 01", "中国 回国", "New Zealand"]);
                let def = cfg.groups.iter().find(|g| g.name == group_reference(SMART_TEMPLATE_NAME, service)).unwrap();
                let line = group_line(def, &str::to_owned);
                let reparsed = crate::config::parse_group(&line).unwrap();
                assert_eq!(reparsed.node_exclude_regions, ["CN", "HK"]);
                assert_eq!(reparsed.node_exclude_region_filter, def.node_exclude_region_filter);
            }
        }
    }

    #[tokio::test]
    async fn service_templates_with_no_eligible_nodes_do_not_fall_back_to_default_exit() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-service-empty-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        for variant in ["smart-cn", "smart-global"] {
            for nodes in [&["香港 01", "中国 回国"][..], &[][..]] {
                let (cfg, router) = smart(&dir, variant, &[("A", nodes)]).await;
                for service in ["AI", "TikTok"] {
                    let group = group_reference(SMART_TEMPLATE_NAME, service);
                    assert_eq!(members(&cfg, service), ["REJECT"]);
                    assert!(router.select(&group, "DIRECT").is_err());
                    assert!(router.select(&group, &group_reference(SMART_TEMPLATE_NAME, "默认出口")).is_err());
                    assert_eq!(router.resolve(&group).unwrap(), "REJECT");
                }
            }
        }
    }

    #[tokio::test]
    async fn detached_service_templates_keep_region_filters_on_dynamic_sources() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-service-detach-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        for variant in ["smart-cn", "smart-global"] {
            let (original, _) = smart_with_regions(&dir, variant, &[("A", &["香港 01", "美国 01", "日本 01"])], &[(0, 0, "US"), (0, 1, "HK")]).await;
            let sources = [(SMART_TEMPLATE_NAME.to_string(), crate::ruleset::builtin_template(&format!("sluice:template/{variant}")).unwrap().to_string())].into();
            let subs = [("A".to_string(), url::Url::from_file_path(dir.join("A.yaml")).unwrap().to_string())];
            let detached = detach_reserving(&smart_profile(BASE, variant, &subs).unwrap(), &sources, &HashSet::new()).unwrap();
            let mut cfg = Config::parse(&detached.text).unwrap();
            cfg.node_regions = original.node_regions;
            crate::subscription::expand(&mut cfg, &dir, true).await.unwrap();
            let router = crate::router::Router::new(&cfg).unwrap();
            for service in ["AI", "TikTok"] {
                let def = cfg.groups.iter().find(|g| g.name == service).unwrap();
                assert_eq!(def.node_exclude_regions, ["CN", "HK"]);
                assert!(def.options.contains(&"@A/香港%2001".to_string()));
                assert!(!def.options.contains(&"@A/美国%2001".to_string()));
                assert!(router.select(service, "@A/美国%2001").is_err());
            }
        }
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
        assert_eq!(members(&cfg, "AI"), ["AI 自动", "节点 1"]);
        let note = |cfg: &Config, name: &str| cfg.groups.iter().find(|g| g.name == group_reference(SMART_TEMPLATE_NAME, name)).unwrap().note;
        assert_eq!(note(&cfg, "AI"), None, "an unknown region still leaves AI a region to pick");
        // Without eligible nodes the service rejects; general groups still offer HK.
        let (cfg, router) = smart(&dir, "smart-cn", &[("香港机场", &["🇭🇰 香港 01", "HK 02", "香港 03 x2"])]).await;
        assert_eq!(members(&cfg, "AI"), ["REJECT"]);
        assert_eq!(note(&cfg, "AI"), None);
        assert!(cfg.groups.iter().filter(|g| !g.name.ends_with("/AI")).all(|g| g.note.is_none()));
        let ai = router.groups().into_iter().find(|g| g.name == group_reference(SMART_TEMPLATE_NAME, "AI")).unwrap();
        assert_eq!(ai.note, None);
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
            let detached = detach_reserving(&smart_profile(BASE, variant, &[]).unwrap(), &sources, &HashSet::new()).unwrap();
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
    fn template_rules_expand_sub_rules_inline_providers_and_mrs_sets() {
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
        let yaml = crate::yaml_nodes::load(source).unwrap();
        let mut issues = Vec::new();
        let rules: Vec<String> = convert_rules_with_ids(source, Some(&yaml), "https://example.test/profile", &|p| Some(p.to_string()), &mut issues)
            .unwrap().into_iter().map(|(_, line)| line).collect();
        assert_eq!(rules, [
            "DOMAIN-SUFFIX,ads.example,REJECT", "DOMAIN,exact.example,REJECT", r"DOMAIN-REGEX,^[^.]+\.one\.example$,REJECT",
            "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve", "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
            "PROCESS-NAME,curl,Main", "DOMAIN-KEYWORD,tracker,Main",
            "MRS-SET,https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/cn.mrs,DIRECT",
            "MRS-SET,https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geoip/jp.mrs,Main,no-resolve",
            "MRS-SET,https://rules.example/own.mrs,Main",
            "AND,((NETWORK,tcp),(DOMAIN-SUFFIX,google.com)),Main", "AND,((NETWORK,tcp)),DIRECT", "FINAL,Main",
        ]);
        assert!(issues.is_empty(), "{issues:?}");
        for line in &rules { crate::rule::Rule::parse(line).unwrap_or_else(|e| panic!("{line}: {e:#}")); }
    }
}
