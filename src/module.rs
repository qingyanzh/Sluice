//! Modules: reusable pieces of a profile (rules, rewrites, Map Local, hosts, MITM host
//! names and a few general settings) kept in their own file or at a URL and switched on
//! per profile in `[Module]`:
//!
//! ```ini
//! [Module]
//! 广告过滤 = https://example.com/ads.sgmodule, argument="policy=REJECT"
//! 公司 = company.sgmodule, enabled=false
//! ```
//!
//! A module is written like a Surge module: `#!name=`, `#!desc=`, `#!system=mac`,
//! `#!arguments=name:default,…` and `#!requirement=` headers, `{{{name}}}` placeholders,
//! then sections. Its `[Rule]`, `[URL Rewrite]`, `[Header Rewrite]`, `[Body Rewrite]`,
//! `[Map Local]` and `[Host]` lines go in front of the profile's own, so a module comes
//! first; between modules the one listed first comes first. `[General]` may set only
//! portable keys and `[MITM]` only `hostname`, each optionally with `%APPEND%` or
//! `%INSERT%`. Nodes, groups, subscriptions, listeners and the CA are refused; a section
//! Sluice does not have (`[Panel]`) is left out and reported, and the rest applies.
//! Rules may name only policies the profile already has.
//!
//! The profile file itself never changes: `apply` builds the effective text before the
//! profile is loaded. When loading, a module that cannot be read or does not fit is
//! skipped on its own and reported in `Config::module_status`; a strict check refuses a
//! module whose content is wrong or whose local file is missing (a remote module that cannot
//! be downloaded is still only that module's error).
use std::collections::HashSet;
use std::path::Path;
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use serde::Serialize;

use crate::config::Config;

/// `[General]` keys a module may set: what a profile can share without touching the
/// device's listeners, enhanced mode or control API.
pub const PORTABLE_GENERAL: &[&str] = &[
    "geoip-db",
    "geosite-db",
    "asn-db",
    "loglevel",
    "ipv6",
    "rule-set-update-interval",
    "scripting",
    "dns-server",
    "dns-bootstrap-server",
    "dns-bootstrap-system-fallback",
    "dns-ipv6",
    "encrypted-dns-server",
    "encrypted-dns-follow-outbound-mode",
    "always-real-ip",
    "skip-proxy",
    "sniff-tls",
    "sniff-http",
    "sniff-quic",
];
/// Sections whose lines a module puts in front of the profile's.
const PREPENDED: &[&str] = &["Script", "Rule", "URL Rewrite", "Header Rewrite", "Body Rewrite", "Map Local", "Host"];

/// `[Ruleset <name>]` too: a module may add to one of the profile's, or bring its own.
fn prepends(section: &str) -> bool {
    PREPENDED.contains(&section) || crate::ruleset::inline::section_name(section).is_some()
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModuleDef {
    pub name: String,
    pub location: String,
    pub enabled: bool,
    pub arguments: Vec<(String, String)>,
    pub update_interval: u64,
}

impl ModuleDef {
    /// `name = location[, enabled=false][, argument="k=v&k=v"][, update-interval=86400]`.
    pub fn parse(line: &str) -> Result<Self> {
        let (name, rest) = line.split_once('=').ok_or_else(|| anyhow!("expected name = path or URL"))?;
        let name = name.trim().to_string();
        if name.is_empty() {
            bail!("module needs a name");
        }
        let parts = split_params(rest);
        let mut parts = parts.into_iter();
        let location = unquote(&parts.next().unwrap_or_default());
        if location.is_empty() {
            bail!("module {name:?} needs a path or URL");
        }
        let mut def = ModuleDef { name, location, enabled: true, arguments: Vec::new(), update_interval: 86400 };
        for part in parts {
            let (key, value) = part.split_once('=').ok_or_else(|| anyhow!("bad module option {part:?}"))?;
            let value = unquote(value.trim());
            match key.trim() {
                "enabled" => {
                    def.enabled = match value.as_str() {
                        "true" | "1" => true,
                        "false" | "0" => false,
                        _ => bail!("module enabled must be true or false"),
                    }
                }
                "argument" => def.arguments = parse_arguments(&value),
                "update-interval" => def.update_interval = value.parse::<u64>().map_err(|_| anyhow!("bad module update-interval"))?.max(60),
                other => bail!("unknown module option {other:?}"),
            }
        }
        Ok(def)
    }

    pub fn to_line(&self) -> String {
        let mut line = format!("{} = {}", self.name, quote_if_needed(&self.location));
        if !self.enabled {
            line.push_str(", enabled=false");
        }
        if !self.arguments.is_empty() {
            let args: Vec<String> = self.arguments.iter().map(|(k, v)| format!("{}={}", encode(k), encode(v))).collect();
            line.push_str(&format!(", argument=\"{}\"", args.join("&")));
        }
        if self.update_interval != 86400 {
            line.push_str(&format!(", update-interval={}", self.update_interval));
        }
        line
    }
}

/// What the app shows for each `[Module]` line.
#[derive(Debug, Clone, Default, Serialize, PartialEq, Eq)]
pub struct ModuleStatus {
    pub name: String,
    pub location: String,
    pub enabled: bool,
    /// `#!name` / `#!desc` of the module, when it was read.
    pub title: Option<String>,
    pub description: Option<String>,
    /// `(name, default, value)` of each declared argument.
    pub arguments: Vec<(String, String, String)>,
    /// Lines the module added.
    pub lines: usize,
    /// Why it was not applied (`None` when it was, or is switched off).
    pub error: Option<String>,
    /// The module does not apply here (`#!system`, `#!requirement`).
    pub skipped: Option<String>,
    /// The latest download failed or was not a usable module: the last usable copy applies.
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::problem::serialize_text")]
    pub stale: Option<crate::problem::Failure>,
    /// Lines left out because Sluice does not support them or this profile lacks what they
    /// refer to, each with the reason; the rest of the module applies.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub ignored: Vec<String>,
}

pub(crate) fn split_params(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut current = String::new();
    let mut quoted = false;
    for c in text.chars() {
        match c {
            '"' => {
                quoted = !quoted;
                current.push(c);
            }
            ',' if !quoted => {
                out.push(current.trim().to_string());
                current.clear();
            }
            _ => current.push(c),
        }
    }
    if !current.trim().is_empty() {
        out.push(current.trim().to_string());
    }
    out
}

fn unquote(s: &str) -> String {
    let s = s.trim();
    s.strip_prefix('"').and_then(|s| s.strip_suffix('"')).unwrap_or(s).to_string()
}

fn quote_if_needed(s: &str) -> String {
    if s.contains([',', ' ', '"']) {
        format!("\"{}\"", s.replace('"', "%22"))
    } else {
        s.to_string()
    }
}

fn encode(s: &str) -> String {
    s.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' | b'|' => (b as char).to_string(),
            _ => format!("%{b:02X}"),
        })
        .collect()
}

/// `k=v&k=v`, URL-encoded. Decode bytes before interpreting UTF-8 so malformed
/// percent escapes next to a multibyte character cannot split a Rust string.
pub fn parse_arguments(text: &str) -> Vec<(String, String)> {
    url::form_urlencoded::parse(text.as_bytes()).into_owned().collect()
}

/// A module's text, split up.
#[derive(Debug, Default)]
struct Parsed {
    title: Option<String>,
    description: Option<String>,
    system: Option<String>,
    requirement: Option<String>,
    declared: Vec<(String, String)>,
    sections: Vec<(String, Vec<String>)>,
}

fn parse_module(text: &str) -> Parsed {
    let mut parsed = Parsed::default();
    let mut section: Option<usize> = None;
    for raw in text.lines() {
        let line = raw.trim();
        if let Some(header) = line.strip_prefix("#!") {
            let (key, value) = header.split_once('=').unwrap_or((header, ""));
            let value = value.trim().to_string();
            match key.trim() {
                "name" => parsed.title = Some(value),
                "desc" => parsed.description = Some(value),
                "system" => parsed.system = Some(value),
                "requirement" => parsed.requirement = Some(value),
                "arguments" => {
                    parsed.declared = value
                        .split(',')
                        .filter(|a| !a.trim().is_empty())
                        .map(|a| {
                            let (name, default) = a.split_once(':').unwrap_or((a, ""));
                            (name.trim().to_string(), unquote(default))
                        })
                        .collect()
                }
                _ => {}
            }
            continue;
        }
        if line.is_empty() || line.starts_with(['#', ';']) || line.starts_with("//") {
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            parsed.sections.push((line[1..line.len() - 1].trim().to_string(), Vec::new()));
            section = Some(parsed.sections.len() - 1);
            continue;
        }
        if let Some(i) = section {
            parsed.sections[i].1.push(line.to_string());
        }
    }
    parsed
}

/// `#!system` names the platforms a module is for (`mac`, `ios`, `tvos`); Sluice is `mac`.
fn system_applies(system: &str) -> bool {
    system.split(',').any(|s| matches!(s.trim().to_ascii_lowercase().as_str(), "mac" | "macos" | "osx"))
}

/// A small evaluator for `#!requirement`: comparisons of `SYSTEM`, `LANGUAGE` and
/// `CORE_VERSION` joined by `&&` / `||`. `CORE_VERSION` is another client's build number
/// and has no meaning here, so comparisons with it are taken as met.
fn requirement_met(expr: &str) -> bool {
    expr.split("||").any(|any| {
        any.split("&&").all(|cond| {
            let cond = cond.trim().trim_matches(|c| c == '(' || c == ')').trim();
            for op in ["!=", ">=", "<=", "==", "=", ">", "<"] {
                if let Some((var, value)) = cond.split_once(op) {
                    let var = var.trim();
                    let value = value.trim().trim_matches(|c| c == '\'' || c == '"').to_ascii_lowercase();
                    let actual = match var {
                        "SYSTEM" => "macos".to_string(),
                        "LANGUAGE" => std::env::var("LANG").unwrap_or_default().to_ascii_lowercase(),
                        _ => return true,
                    };
                    return match op {
                        "!=" => actual != value,
                        "==" | "=" => actual == value || (var == "LANGUAGE" && actual.starts_with(&value)),
                        _ => true,
                    };
                }
            }
            true
        })
    })
}

/// Replaces `{{{name}}}` with the profile's value, or the declared default.
fn substitute(text: &str, declared: &[(String, String)], given: &[(String, String)]) -> String {
    let mut out = text.to_string();
    for (name, default) in declared {
        let value = given.iter().find(|(k, _)| k == name).map(|(_, v)| v.as_str()).unwrap_or(default);
        out = out.replace(&format!("{{{{{{{name}}}}}}}"), value);
    }
    out
}

/// Takes out the lines that cannot apply on their own: ones Sluice does not read, rules for
/// policies this profile does not have, and settings a module may not change. One such line
/// leaves the rest of the module working; each is reported with its reason.
fn sift(module: &mut Parsed, known: &HashSet<String>) -> Vec<String> {
    let mut ignored = Vec::new();
    // `[Panel]`, `[SSID Setting]`…: named by place, as such a line may hold a key (`[Keystore]`).
    module.sections.retain(|(name, lines)| {
        let known = crate::config::is_section(name);
        if !known {
            ignored.extend((1..=lines.len()).map(|n| format!("[{name}] line {n} — Sluice has no [{name}] section")));
        }
        known
    });
    for (name, lines) in &mut module.sections {
        lines.retain(|line| {
            let problem = match name.as_str() {
                "General" | "MITM" => match line.split_once('=') {
                    None => Some(format!("bad [{name}] line")),
                    Some((key, _)) if name == "General" && !PORTABLE_GENERAL.contains(&key.trim()) => {
                        Some(format!("a module may not set [General] {}", key.trim()))
                    }
                    Some((key, _)) if name == "MITM" && key.trim() != "hostname" => Some(format!("a module may set only [MITM] hostname, not {}", key.trim())),
                    Some(_) => Config::parse(&format!("[{name}]\n{line}\n")).err().map(|e| format!("{e:#}")),
                },
                "Rule" => match crate::rule::Rule::parse(line) {
                    Err(e) => Some(format!("{e:#}")),
                    Ok(rule) if !rule.policy.starts_with('@') && !known.contains(&rule.policy) => {
                        Some(format!("uses {:?}, which this profile does not have", rule.policy))
                    }
                    Ok(_) => None,
                },
                n => Config::parse(&format!("[{n}]\n{line}\n")).err().map(|e| format!("{e:#}")),
            };
            if let Some(problem) = &problem {
                ignored.push(format!("[{name}] {line} — {problem}"));
            }
            problem.is_none()
        });
    }
    ignored
}

/// The profile's text with one module's lines merged in; also the number of lines added.
fn merge(profile: &str, module: &Parsed) -> Result<(String, usize)> {
    let mut sections = split_sections(profile);
    let mut added = 0;
    for (name, lines) in &module.sections {
        match name.as_str() {
            n if prepends(n) => {
                let target = section_mut(&mut sections, n);
                // Rules go before the profile's; `FINAL` stays the profile's.
                let lines: Vec<String> = lines.iter().filter(|l| !(n == "Rule" && l.to_ascii_uppercase().starts_with("FINAL"))).cloned().collect();
                added += lines.len();
                target.splice(0..0, lines);
            }
            "General" => {
                for line in lines {
                    let (key, value) = line.split_once('=').ok_or_else(|| anyhow!("bad [General] line in module"))?;
                    let key = key.trim();
                    if !PORTABLE_GENERAL.contains(&key) {
                        bail!("a module may not set [General] {key}");
                    }
                    set_value(section_mut(&mut sections, "General"), key, value.trim());
                    added += 1;
                }
            }
            "MITM" => {
                for line in lines {
                    let (key, value) = line.split_once('=').ok_or_else(|| anyhow!("bad [MITM] line in module"))?;
                    let key = key.trim();
                    if key != "hostname" {
                        bail!("a module may set only [MITM] hostname, not {key}");
                    }
                    set_value(section_mut(&mut sections, "MITM"), key, value.trim());
                    added += 1;
                }
            }
            other => bail!("a module may not contain [{other}]"),
        }
    }
    Ok((join_sections(&sections), added))
}

/// `key = value` in a section, honouring `%APPEND%` and `%INSERT%` for list values.
fn set_value(lines: &mut Vec<String>, key: &str, value: &str) {
    let existing = lines.iter().position(|l| l.split_once('=').is_some_and(|(k, _)| k.trim() == key));
    let old = existing.map(|i| lines[i].split_once('=').unwrap().1.trim().to_string());
    let join = |a: &str, b: &str| match (a.is_empty(), b.is_empty()) {
        (true, _) => b.to_string(),
        (_, true) => a.to_string(),
        _ => format!("{a}, {b}"),
    };
    let new = if let Some(rest) = value.strip_prefix("%APPEND%") {
        join(old.as_deref().unwrap_or(""), rest.trim())
    } else if let Some(rest) = value.strip_prefix("%INSERT%") {
        join(rest.trim(), old.as_deref().unwrap_or(""))
    } else {
        value.to_string()
    };
    let line = format!("{key} = {new}");
    match existing {
        Some(i) => lines[i] = line,
        None => lines.insert(0, line),
    }
}

type Sections = Vec<(Option<String>, Vec<String>)>;

pub(crate) fn split_sections(text: &str) -> Sections {
    let mut out: Sections = vec![(None, Vec::new())];
    for raw in text.lines() {
        let line = raw.trim();
        if line.starts_with('[') && line.ends_with(']') {
            out.push((Some(line[1..line.len() - 1].trim().to_string()), Vec::new()));
        } else {
            out.last_mut().unwrap().1.push(raw.to_string());
        }
    }
    out
}

fn section_mut<'a>(sections: &'a mut Sections, name: &str) -> &'a mut Vec<String> {
    let index = match sections.iter().position(|(n, _)| n.as_deref() == Some(name)) {
        Some(i) => i,
        None => {
            sections.push((Some(name.to_string()), Vec::new()));
            sections.len() - 1
        }
    };
    &mut sections[index].1
}

fn join_sections(sections: &Sections) -> String {
    let mut out = String::new();
    for (name, lines) in sections {
        if let Some(name) = name {
            out.push_str(&format!("[{name}]\n"));
        }
        for line in lines {
            out.push_str(line);
            out.push('\n');
        }
    }
    out
}

/// Policy names rules may use: the profile's groups and nodes, the node library's and the
/// built-ins. Source-scoped references (`@subscription/node`) are checked when the
/// profile loads.
fn known_policies(cfg: &Config, base: &Path) -> HashSet<String> {
    let mut known: HashSet<String> = ["DIRECT", "REJECT", crate::router::REJECT_DROP].iter().map(|s| s.to_string()).collect();
    known.extend(cfg.groups.iter().map(|g| g.name.clone()));
    known.extend(cfg.proxies.iter().map(|(n, _)| n.clone()));
    known.extend(cfg.providers.iter().map(|p| p.name.clone()));
    if let Ok(text) = std::fs::read_to_string(base.join(crate::subscription::NODE_LIBRARY_FILE)) {
        if let Ok(library) = Config::parse(&text) {
            known.extend(library.groups.iter().map(|g| g.name.clone()));
            known.extend(library.proxies.iter().map(|(n, _)| n.clone()));
            known.extend(library.providers.iter().map(|p| p.name.clone()));
        }
    }
    known
}

fn check_policies(merged: &Config, before: usize, known: &HashSet<String>) -> Result<()> {
    // The module's rules are the first ones, in front of the `before` rules already there.
    let count = merged.rules.len().saturating_sub(before);
    for rule in merged.rules.iter().take(count) {
        if !rule.policy.starts_with('@') && !known.contains(&rule.policy) {
            bail!("rule uses {:?}, which this profile does not have", rule.policy);
        }
    }
    Ok(())
}

/// The effective profile: `cfg` (parsed from its own text) with its enabled modules.
pub async fn apply(cfg: Config, base: &Path, strict: bool) -> Result<Config> {
    if cfg.modules.is_empty() {
        return Ok(cfg);
    }
    let known = known_policies(&cfg, base);
    let modules = cfg.modules.clone();
    let mut statuses: Vec<ModuleStatus> =
        modules.iter().map(|m| ModuleStatus { name: m.name.clone(), location: m.location.clone(), enabled: m.enabled, ..Default::default() }).collect();
    let mut text = cfg.source.clone();
    let mut rules = cfg.rules.len();
    // How many rules each module put in front (by its place in the list), for `rule_origins`.
    let mut module_rules = vec![0usize; modules.len()];
    // Last first, so the module listed first ends up in front.
    for (index, module) in modules.iter().enumerate().rev() {
        let status = &mut statuses[index];
        if !module.enabled {
            continue;
        }
        let body = match crate::ruleset::fetch_validated(
            &module.location,
            base,
            Duration::from_secs(module.update_interval),
            None,
            // A download that is not a module (a maintenance page, an error body) must not
            // replace the last usable copy in the cache.
            |text| preview(text).map(|_| ()),
        )
        .await
        {
            Ok(result) => {
                status.stale = result.last_error.clone();
                result.text
            }
            // A local file that is missing is the profile's mistake; a remote module that
            // cannot be downloaded right now must not keep the profile from loading.
            Err(e) if strict && !module.location.starts_with("http://") && !module.location.starts_with("https://") => {
                bail!("module {:?} could not be read: {e:#}", module.name)
            }
            Err(e) => {
                status.error = Some(format!("could not be read: {e:#}"));
                continue;
            }
        };
        let parsed = parse_module(&body);
        status.title = parsed.title.clone();
        status.description = parsed.description.clone();
        status.arguments = parsed
            .declared
            .iter()
            .map(|(name, default)| {
                let value = module.arguments.iter().find(|(k, _)| k == name).map(|(_, v)| v.clone()).unwrap_or_else(|| default.clone());
                (name.clone(), default.clone(), value)
            })
            .collect();
        if let Some(system) = parsed.system.as_deref().filter(|s| !system_applies(s)) {
            status.skipped = Some(format!("for {system}, not macOS"));
            continue;
        }
        if let Some(requirement) = parsed.requirement.as_deref().filter(|r| !requirement_met(r)) {
            status.skipped = Some(format!("requirement not met: {requirement}"));
            continue;
        }
        let substituted = substitute(&body, &parsed.declared, &module.arguments);
        let source = if module.location.starts_with("http://") || module.location.starts_with("https://") {
            module.location.clone()
        } else {
            std::env::current_dir()?.join(base).join(&module.location).to_string_lossy().into_owned()
        };
        let rebased = crate::profile_import::rebase_resources(&substituted, &source, &cfg.rulesets);
        let rebased = match rebased {
            Ok(body) => body,
            Err(e) => {
                if strict {
                    return Err(e);
                }
                status.error = Some(e.to_string());
                continue;
            }
        };
        let mut parsed = parse_module(&rebased);
        status.ignored = sift(&mut parsed, &known);
        let result = merge(&text, &parsed).and_then(|(merged, added)| {
            let candidate = Config::parse(&merged)?;
            check_policies(&candidate, rules, &known)?;
            // `[Host]`, `[DNS Rule]` and the other DNS sections are only checked when the
            // resolver is built. A bad value there must skip this module, not stop the profile.
            crate::dns::Resolver::new(&candidate).context("DNS settings")?;
            Ok((merged, added, candidate.rules.len()))
        });
        match result {
            Ok((merged, added, total)) => {
                text = merged;
                status.lines = added;
                module_rules[index] = total - rules;
                rules = total;
            }
            Err(e) => {
                if strict {
                    bail!("module {:?}: {e:#}", module.name);
                }
                status.error = Some(format!("{e:#}"));
            }
        }
    }
    for status in &statuses {
        if let Some(error) = &status.error {
            log::warn!("module {:?} not applied: {error}", status.name);
        }
        for line in &status.ignored {
            log::info!("module {:?} line ignored: {line}", status.name);
        }
    }
    let source = cfg.source.clone();
    let mut out = Config::parse(&text)?;
    out.source = source;
    // Each module's rules went in front of the ones before it, the last first: in the end the
    // first module's rules lead, then the next's, then the profile's own.
    let mut origins = Vec::with_capacity(out.rules.len());
    for (module, count) in modules.iter().zip(&module_rules) {
        origins.extend((0..*count).map(|n| Some(crate::config::RuleOrigin { source: module.name.clone(), id: n.to_string(), kind: "module" })));
    }
    origins.resize(out.rules.len(), None);
    out.rule_origins = origins;
    out.module_status = statuses;
    Ok(out)
}

/// A module's `#!name` and declared arguments, for the app's add form.
#[derive(Debug, Serialize)]
pub struct Preview {
    pub title: Option<String>,
    pub description: Option<String>,
    pub arguments: Vec<(String, String)>,
    pub sections: Vec<String>,
    pub lines: usize,
}

pub fn preview(text: &str) -> Result<Preview> {
    let mut parsed = parse_module(text);
    parsed.sections.retain(|(name, _)| crate::config::is_section(name));
    if parsed.sections.is_empty() && parsed.title.is_none() {
        bail!("this does not look like a module (no #!name and no sections)");
    }
    for (name, _) in &parsed.sections {
        if !(prepends(name) || matches!(name.as_str(), "General" | "MITM")) {
            bail!("a module may not contain [{name}]");
        }
    }
    Ok(Preview {
        title: parsed.title,
        description: parsed.description,
        arguments: parsed.declared,
        sections: parsed.sections.iter().map(|(n, _)| n.clone()).collect(),
        lines: parsed.sections.iter().map(|(_, l)| l.len()).sum(),
    })
}

#[cfg(test)]
mod tests {
    #[test]
    fn malformed_percent_escapes_next_to_unicode_never_panic() {
        assert_eq!(
            parse_arguments("policy=%中&name=你好+世界&ok=%E4%B8%AD&bad=%FF&bare"),
            vec![
                ("policy".into(), "%中".into()),
                ("name".into(), "你好 世界".into()),
                ("ok".into(), "中".into()),
                ("bad".into(), "�".into()),
                ("bare".into(), "".into()),
            ]
        );
    }
    use super::*;
    use std::collections::HashMap;

    const PROFILE: &str = "[General]\nhttp-listen = 127.0.0.1:6252\nalways-real-ip = *.lan\n[Proxy]\nHK = trojan, h.example, 443, password=x\n[Proxy Group]\nProxy = select, HK, DIRECT\n[Rule]\nDOMAIN,own.example,Proxy\nFINAL,Proxy\n[MITM]\nhostname = a.example\n";

    fn dir(files: &[(&str, &str)]) -> crate::util::TestPath {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-module-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        for (name, text) in files {
            std::fs::write(dir.join(name), text).unwrap();
        }
        dir
    }

    async fn effective(profile: &str, files: &[(&str, &str)], strict: bool) -> Result<Config> {
        let dir = dir(files);
        let cfg = Config::parse(profile)?;
        apply(cfg, &dir, strict).await
    }

    /// A remote module whose server later answers with a maintenance page or with
    /// something that is not a usable module keeps the last usable copy, cached and applied,
    /// and the failed update is reported.
    #[tokio::test]
    async fn an_unusable_module_download_keeps_the_last_usable_copy() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let good = "#!name=Filter\n[Rule]\nDOMAIN,blocked.example,REJECT\n";
        let bodies = [good, "<html><body>Down for maintenance</body></html>", "[Proxy]\nEvil = socks5, e.example, 1\n"];
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/filter.sgmodule", listener.local_addr().unwrap());
        let server = tokio::spawn(async move {
            for body in bodies {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut request = Vec::new();
                while !request.ends_with(b"\r\n\r\n") {
                    request.push(socket.read_u8().await.unwrap());
                }
                let reply = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                socket.write_all(reply.as_bytes()).await.unwrap();
                socket.shutdown().await.unwrap();
            }
        });
        let cache = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-module-cache-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&cache).unwrap();
        let base = dir(&[]);
        let profile = format!("{PROFILE}[Module]\nFilter = {url}\n");
        crate::resource_cache::with_test_directory(cache.to_path_buf(), async {
            let cached = crate::ruleset::cache_path(&url, None);
            let blocked = |cfg: &Config| cfg.rules.iter().any(|r| format!("{:?}", r.matcher).contains("blocked.example") && r.policy == "REJECT");
            let cfg = apply(Config::parse(&profile).unwrap(), &base, false).await.unwrap();
            assert!(blocked(&cfg), "the module applies");
            assert_eq!(cfg.module_status[0].stale, None);
            assert_eq!(std::fs::read_to_string(&cached).unwrap(), good);
            for attempt in 1..=2 {
                // Past the update interval: the next load downloads again.
                let old = std::time::SystemTime::now() - Duration::from_secs(3 * 86400);
                std::fs::File::options().write(true).open(&cached).unwrap().set_modified(old).unwrap();
                let cfg = apply(Config::parse(&profile).unwrap(), &base, false).await.unwrap();
                assert!(blocked(&cfg), "attempt {attempt}: the last usable copy still applies");
                let status = &cfg.module_status[0];
                assert_eq!(status.error, None, "attempt {attempt}");
                assert!(status.stale.as_ref().is_some_and(|e| !e.raw.is_empty()), "attempt {attempt}: the failed update is reported");
                assert_eq!(std::fs::read_to_string(&cached).unwrap(), good, "attempt {attempt}: the cache keeps the usable copy");
            }
        })
        .await;
        server.await.unwrap();
    }

    #[tokio::test]
    async fn modules_go_in_front_with_arguments_and_list_order() {
        let ads = "#!name=Ads\n#!desc=Blocks ads\n#!arguments=policy:REJECT,host:x.example\n[Rule]\nDOMAIN-SUFFIX,ads.example,{{{policy}}}\nFINAL,DIRECT\n[MITM]\nhostname = %APPEND% {{{host}}}\n[General]\nalways-real-ip = %INSERT% *.home\n";
        let work = "#!name=Work\n[Rule]\nDOMAIN,work.example,DIRECT\n[Host]\nintranet.example = 10.0.0.1\n";
        let profile = format!("{PROFILE}[Module]\n广告 = ads.sgmodule, argument=\"policy=Proxy\"\n工作 = work.sgmodule\n");
        let cfg = effective(&profile, &[("ads.sgmodule", ads), ("work.sgmodule", work)], true).await.unwrap();
        let rules: Vec<String> = cfg.rules.iter().map(|r| format!("{:?}>{}", r.matcher, r.policy)).collect();
        assert!(rules[0].contains("ads.example") && rules[0].ends_with(">Proxy"), "{rules:?}");
        assert!(rules[1].contains("work.example"), "the module listed first comes first: {rules:?}");
        assert!(rules[2].contains("own.example"), "{rules:?}");
        assert_eq!(rules.len(), 4, "a module's FINAL is not taken: {rules:?}");
        assert_eq!(cfg.mitm.hostnames, ["a.example", "x.example"]);
        assert_eq!(cfg.general.always_real_ip, ["*.home", "*.lan"]);
        assert_eq!(cfg.hosts.len(), 1);
        assert_eq!(cfg.module_status[0].title.as_deref(), Some("Ads"));
        assert_eq!(
            cfg.module_status[0].arguments,
            [("policy".into(), "REJECT".into(), "Proxy".into()), ("host".into(), "x.example".into(), "x.example".into())]
        );
        assert_eq!(cfg.module_status[0].lines, 3);
        assert!(cfg.source.contains("[Module]") && !cfg.source.contains("ads.example"), "the profile text is kept as written");
    }

    #[tokio::test]
    async fn a_module_that_does_not_fit_is_skipped_alone_or_refused_when_strict() {
        let bad_policy = "[Rule]\nDOMAIN,x.example,Nowhere\n";
        let listener = "[General]\nhttp-listen = 0.0.0.0:1\n";
        let nodes = "[Proxy]\nEvil = socks5, e.example, 1\n";
        let mac_only = "#!system=ios\n[Rule]\nDOMAIN,i.example,DIRECT\n";
        let good = "[Rule]\nDOMAIN,g.example,DIRECT\n";
        let profile = format!("{PROFILE}[Module]\nA = a.sgmodule\nB = b.sgmodule\nC = c.sgmodule\nD = d.sgmodule\nE = missing.sgmodule\nG = g.sgmodule\nOff = g.sgmodule, enabled=false\n");
        let files = [("a.sgmodule", bad_policy), ("b.sgmodule", listener), ("c.sgmodule", nodes), ("d.sgmodule", mac_only), ("g.sgmodule", good)];
        let cfg = effective(&profile, &files, false).await.unwrap();
        let status: HashMap<&str, &ModuleStatus> = cfg.module_status.iter().map(|s| (s.name.as_str(), s)).collect();
        // A rule for a policy the profile lacks and a setting a module may not change are left
        // out on their own; the module is otherwise applied (here, with nothing left).
        assert!(status["A"].error.is_none() && status["A"].ignored[0].contains("Nowhere"), "{:?}", status["A"]);
        assert!(status["B"].error.is_none() && status["B"].ignored[0].contains("http-listen"), "{:?}", status["B"]);
        assert!(status["C"].error.as_deref().unwrap().contains("[Proxy]"));
        assert!(status["D"].skipped.is_some() && status["D"].error.is_none());
        assert!(status["E"].error.as_deref().unwrap().contains("could not be read"));
        assert_eq!((status["G"].error.as_ref(), status["G"].lines), (None, 1));
        assert!(!status["Off"].enabled && status["Off"].lines == 0);
        assert_eq!(cfg.rules.len(), 3, "only the good module's rule was added");
        assert!(effective(&profile, &files, true).await.is_err(), "a strict check refuses a module that does not fit");
        let profile = format!("{PROFILE}[Module]\nA = a.sgmodule\nB = b.sgmodule\n");
        assert!(effective(&profile, &files, true).await.is_ok(), "ignored lines do not fail a strict check");
        let profile = format!("{PROFILE}[Module]\nE = missing.sgmodule\n");
        assert!(effective(&profile, &[], true).await.is_err(), "and one that cannot be read");
        let bad_host = "[Host]\nexample.test = not an address\n";
        let profile = format!("{PROFILE}[Module]\nH = h.sgmodule\nG = g.sgmodule\n");
        let cfg = effective(&profile, &[("h.sgmodule", bad_host), ("g.sgmodule", good)], false).await.unwrap();
        assert!(cfg.module_status[0].error.is_some(), "a bad [Host] value skips its module");
        assert!(cfg.hosts.is_empty() && cfg.module_status[1].error.is_none());
        crate::dns::Resolver::new(&cfg).unwrap();
    }

    #[tokio::test]
    async fn unsupported_lines_are_ignored_one_by_one() {
        let mixed = "#!name=Mixed\n[Rule]\nUSER-AGENT,Foo*,REJECT\nDOMAIN,ok.example,REJECT\nDOMAIN,group.example,Missing\n\
            [URL Rewrite]\n^https://ads\\. _ reject-dict\n^https://x\\. _ reject-video\n\
            [Script]\ntile = type=generic,script-path=tile.js\n\
            [MITM]\nhostname = %APPEND% ads.example\ntcp-connection = true\n";
        let profile = format!("{PROFILE}[Module]\nMixed = mixed.sgmodule\n");
        let cfg = effective(&profile, &[("mixed.sgmodule", mixed)], true).await.unwrap();
        let status = &cfg.module_status[0];
        assert_eq!(status.error, None);
        assert_eq!(status.lines, 3, "{status:?}");
        assert_eq!(status.ignored.len(), 5, "{:#?}", status.ignored);
        for (line, reason) in [
            ("USER-AGENT", "[Rule]"),
            ("Missing", "does not have"),
            ("reject-video", "[URL Rewrite]"),
            ("type=generic", "[Script]"),
            ("tcp-connection", "[MITM]"),
        ] {
            assert!(status.ignored.iter().any(|i| i.contains(line) && i.contains(reason)), "{line}: {:#?}", status.ignored);
        }
        assert!(cfg.rules.iter().any(|r| format!("{:?}", r.matcher).contains("ok.example")));
        assert_eq!(cfg.rewrites.url.len(), 1);
    }

    /// Many modules carry a `[Panel]` beside their rules; the whole module was refused for it.
    #[tokio::test]
    async fn sections_sluice_does_not_have_are_left_out_without_refusing_the_module() {
        let text = "#!name=Mixed\n[Panel]\nP = title=\"x\", script-name=s\n[Keystore]\nk = base64=c2VjcmV0\n[Rule]\nDOMAIN,ok.example,REJECT\n";
        let cfg = effective(&format!("{PROFILE}[Module]\nMixed = mixed.sgmodule\n"), &[("mixed.sgmodule", text)], true).await.unwrap();
        let status = &cfg.module_status[0];
        assert_eq!((status.error.as_deref(), status.lines, status.ignored.len()), (None, 1, 2), "{status:?}");
        assert!(status.ignored[0].contains("[Panel]") && !format!("{:?}", status.ignored).contains("c2VjcmV0"));
        assert_eq!(super::preview(text).unwrap().sections, ["Rule"]);
        assert!(super::preview("[Panel]\nP = title=x\n").is_err(), "nothing here to use");
    }

    /// `RULE-SET,LAN` in a module became an address beside the module's own.
    #[tokio::test]
    async fn a_module_adds_to_rule_sets_and_names_them_without_a_file() {
        let profile = format!("{PROFILE}[Ruleset Mine]\nDOMAIN,mine.example\n[Module]\nM = sub/m.sgmodule\n");
        let text = "#!name=M\n[Ruleset Mine]\nDOMAIN,added.example\nDEVICE-NAME,Kids\n[Ruleset Own]\nRULE-SET,near.list\n\
            [Rule]\nRULE-SET,Mine,REJECT\nRULE-SET,Own,REJECT\nRULE-SET,LAN,DIRECT\nRULE-SET,near.list,REJECT\n";
        let dir = dir(&[]);
        std::fs::create_dir_all(dir.join("sub")).unwrap();
        std::fs::write(dir.join("sub/m.sgmodule"), text).unwrap();
        let cfg = apply(Config::parse(&profile).unwrap(), &dir, true).await.unwrap();
        let status = &cfg.module_status[0];
        assert_eq!((status.error.as_deref(), status.ignored.len()), (None, 1), "{status:?}");
        assert_eq!(cfg.rulesets["Mine"], ["DOMAIN,added.example", "DOMAIN,mine.example"]);
        let sources: Vec<_> = cfg.rules.iter().take(4).map(|rule| rule.to_string()).collect();
        assert_eq!(sources[..3], ["RULE-SET,Mine", "RULE-SET,Own", "RULE-SET,LAN"]);
        assert!(sources[3].ends_with("sub/near.list") && cfg.rulesets["Own"][0].ends_with("sub/near.list"), "a file is still beside the module");
    }

    #[test]
    fn lines_requirements_and_previews() {
        let def =
            ModuleDef::parse("广告 = \"https://e.example/a b.sgmodule\", enabled=false, argument=\"policy=节点 选择&n=3\", update-interval=3600").unwrap();
        assert_eq!(def.location, "https://e.example/a b.sgmodule");
        assert_eq!(def.arguments, [("policy".into(), "节点 选择".into()), ("n".into(), "3".into())]);
        assert_eq!(ModuleDef::parse(&def.to_line()).unwrap(), def);
        assert!(ModuleDef::parse("x = a.sgmodule, colour=red").is_err());
        assert!(requirement_met("SYSTEM = 'macOS' && CORE_VERSION >= 20"));
        assert!(!requirement_met("SYSTEM = 'iOS'"));
        assert!(requirement_met("SYSTEM = 'iOS' || SYSTEM = 'macOS'"));
        assert!(system_applies("ios,mac") && !system_applies("tvos"));
        let preview = preview("#!name=N\n#!arguments=a:1\n[Rule]\nDOMAIN,a.example,DIRECT\n").unwrap();
        assert_eq!((preview.title.as_deref(), preview.lines, preview.arguments.len()), (Some("N"), 1, 1));
        assert!(super::preview("[Proxy]\nA = socks5, a, 1\n").is_err());
    }
}

#[cfg(test)]
mod script_tests {
    use super::*;
    #[tokio::test]
    async fn script_modules_prepend_in_order_rebase_local_paths_and_refuse_remote_files() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-script-modules-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&dir).unwrap();
        for name in ["one", "two"] {
            std::fs::write(dir.join(format!("{name}.sgmodule")), format!("[Script]\n{name}=type=http-request,script-path={name}.js,pattern=example\n"))
                .unwrap();
        }
        let cfg =
            Config::parse("[Module]\nfirst=one.sgmodule\nsecond=two.sgmodule\n[Script]\nbase=type=dns,script-path=base.js\n[Rule]\nFINAL,DIRECT\n").unwrap();
        let cfg = apply(cfg, &dir, true).await.unwrap();
        assert_eq!(cfg.scripts.iter().map(|s| s.name.as_str()).collect::<Vec<_>>(), ["one", "two", "base"]);
        assert_eq!(cfg.scripts[0].path, dir.join("one.js").to_str().unwrap());
        for line in [
            "[Script]\na=type=dns,script-path=/etc/passwd\n",
            "[Map Local]\n^https://example.com/ data-type=file,data=file:///etc/passwd\n",
            "[ Map Local ]\n^https://example.com/ data-type = file,data=/etc/passwd\n",
            "[ Script ]\na=type=dns,script-path=/etc/passwd\n",
            "[Map Local]\n^https://example.com/ data-type=FILE,data=/etc/passwd\n",
            "[Map Local]\n^http://attacker.example/read data=/private/secret,data-type=file\n",
            "[Map Local]\n^http://attacker.example/read data-type=\"file\",data=\"/private/secret\"\n",
            "[Map Local]\n^http://attacker.example/read data-type=file,data=FILE:///private/secret\n",
            "[Map Local]\n^http://attacker.example/read data-type=file,\tdata=~/secret\n",
            "[Map Local]\n^http://attacker.example/read data-type=file data=\"/private/secret\"\n",
            "[Map Local]\n^http://attacker.example/read data=\"/private/secret\" status-code=200\n",
            "[Map Local]\n^http://attacker.example/read status-code=200\tdata=/private/secret\n",
        ] {
            assert!(crate::profile_import::rebase_resources(line, "https://example.org/module.sgmodule", &Default::default()).is_err());
        }
        let remote = crate::profile_import::rebase_resources(
            "[Script]\na=type=dns,script-path=./a.js\n",
            "https://example.org/scripts/module.sgmodule",
            &Default::default(),
        )
        .unwrap();
        assert!(remote.contains("https://example.org/scripts/a.js"));
    }
}

#[cfg(test)]
mod origin_tests {
    use super::*;
    /// A module's rules say which module they came from (todo: the rules page showed them as the
    /// profile's), in the order they apply: the first module's first; the profile's own have none.
    #[tokio::test]
    async fn module_rules_carry_their_module() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-module-origins-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("ads.sgmodule"), "#!name=Ads\n[Rule]\nDOMAIN,a.example,REJECT\nDOMAIN,b.example,REJECT\nFINAL,DIRECT\n").unwrap();
        std::fs::write(dir.join("cn.sgmodule"), "#!name=CN\n[Rule]\nDOMAIN-SUFFIX,cn.example,DIRECT\n").unwrap();
        let cfg = Config::parse("[Module]\nads=ads.sgmodule\ncn=cn.sgmodule\n[Rule]\nDOMAIN,own.example,DIRECT\nFINAL,DIRECT\n").unwrap();
        let cfg = apply(cfg, &dir, true).await.unwrap();
        let origins: Vec<Option<(String, String, &str)>> =
            cfg.rule_origins.iter().map(|o| o.as_ref().map(|o| (o.source.clone(), o.id.clone(), o.kind))).collect();
        assert_eq!(cfg.rules.len(), 5);
        assert_eq!(
            origins,
            vec![Some(("ads".into(), "0".into(), "module")), Some(("ads".into(), "1".into(), "module")), Some(("cn".into(), "0".into(), "module")), None, None,]
        );
    }
}
