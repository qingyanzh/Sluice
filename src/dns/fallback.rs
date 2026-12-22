//! Clash-style fallback servers: when their answer is taken instead.

use super::*;

/// Clash's response-based primary/fallback selection, separate from DNS policy rules.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FallbackConfig {
    pub servers: Vec<String>,
    #[serde(default = "fallback_geoip_default")]
    pub geoip: bool,
    #[serde(default = "fallback_country_default")]
    pub geoip_code: String,
    #[serde(default)]
    pub ipcidr: Vec<String>,
    #[serde(default)]
    pub domains: Vec<String>,
    #[serde(default)]
    pub geosite: Vec<String>,
}

pub(super) fn fallback_geoip_default() -> bool {
    true
}

pub(super) fn fallback_country_default() -> String {
    "CN".into()
}

/// Validate imported fields before remote databases have been materialized locally.
pub fn validate_fallback_config(config: &FallbackConfig) -> Result<()> {
    if config.servers.is_empty() {
        bail!("DNS fallback requires at least one server");
    }
    for server in &config.servers {
        Server::parse(server)?;
    }
    if config.geoip_code.len() != 2 || !config.geoip_code.bytes().all(|b| b.is_ascii_alphabetic()) {
        bail!("DNS fallback geoip_code requires a two-letter country code");
    }
    for cidr in &config.ipcidr {
        crate::rule::Cidr::parse(cidr)?;
    }
    for domain in &config.domains {
        clash_domain_rule(domain)?;
    }
    for tag in &config.geosite {
        crate::geosite::normalize_tag(tag)?;
    }
    Ok(())
}

pub(super) struct Fallback {
    pub(super) servers: Vec<Arc<Upstream>>,
    pub(super) country: String,
    pub(super) geoip: Option<maxminddb::Reader<Vec<u8>>>,
    pub(super) blocked: Vec<crate::rule::Cidr>,
    pub(super) domains: Vec<crate::rule::Matcher>,
}

/// DomainTrie patterns: `*` spans one label; `.` spans subdomains; `+.` includes the apex.
pub(crate) fn clash_domain_rule(pattern: &str) -> Result<String> {
    if pattern.is_empty() || pattern.ends_with('.') || pattern.contains([',', '\r', '\n']) || pattern.chars().any(char::is_whitespace) {
        bail!("invalid Clash DNS domain pattern {pattern:?}");
    }
    let pattern = pattern.to_ascii_lowercase();
    let (prefix, rest) = if let Some(rest) = pattern.strip_prefix("+.") {
        ("(?:[^.]+\\.)*", rest)
    } else if let Some(rest) = pattern.strip_prefix('.') {
        ("(?:[^.]+\\.)+", rest)
    } else {
        ("", pattern.as_str())
    };
    let mut labels = Vec::new();
    for label in rest.split('.') {
        if label.is_empty() || label.contains('+') || (label.contains('*') && label != "*") {
            bail!("invalid Clash DNS wildcard {pattern:?}");
        }
        labels.push(if label == "*" { "[^.]+".into() } else { regex::escape(label) });
    }
    if prefix.is_empty() && !rest.contains('*') {
        return Ok(format!("DOMAIN,{rest}"));
    }
    Ok(format!("DOMAIN-REGEX,^{prefix}{}$", labels.join("\\.")))
}

impl Fallback {
    pub(super) fn new(config: &FallbackConfig, cfg: &Config) -> Result<Self> {
        validate_fallback_config(config)?;
        let country = config.geoip_code.to_ascii_uppercase();
        if country.len() != 2 || !country.bytes().all(|b| b.is_ascii_alphabetic()) {
            bail!("DNS fallback geoip_code requires a two-letter country code");
        }
        let geoip = if config.geoip {
            let path = cfg.general.geoip_db.as_deref().unwrap_or("builtin:cn");
            if path == "builtin:cn" {
                if country != "CN" {
                    bail!("DNS fallback geoip_code {country} requires a full geoip-db");
                }
                Some(maxminddb::Reader::from_source(include_bytes!("../../resources/geoip-cn.mmdb").to_vec())?)
            } else {
                Some(maxminddb::Reader::open_readfile(path).with_context(|| format!("DNS fallback geoip-db {path}"))?)
            }
        } else {
            None
        };
        let mut rules =
            config.domains.iter().map(|domain| crate::rule::Rule::parse(&format!("{},DIRECT", clash_domain_rule(domain)?))).collect::<Result<Vec<_>>>()?;
        for tag in &config.geosite {
            rules.push(crate::rule::Rule::parse(&format!("GEOSITE,{},DIRECT", crate::geosite::normalize_tag(tag)?))?);
        }
        let domains = crate::geosite::configure_rules(&rules, cfg.general.geosite_db.as_deref()).into_iter().map(|rule| rule.matcher).collect();
        Ok(Self {
            servers: config.servers.iter().map(|server| Server::parse(server).map(Upstream::new)).collect::<Result<_>>()?,
            blocked: config.ipcidr.iter().map(|cidr| crate::rule::Cidr::parse(cidr)).collect::<Result<_>>()?,
            country,
            geoip,
            domains,
        })
    }

    pub(super) fn only_fallback(&self, name: &str) -> Result<bool> {
        for rule in &self.domains {
            match domain_rule_matches(rule, name) {
                Some(true) => return Ok(true),
                Some(false) => {}
                None => bail!("DNS fallback domain database is not loaded"),
            }
        }
        Ok(false)
    }

    pub(super) fn accepts(&self, response: &[u8]) -> bool {
        if response.get(3).is_none_or(|flags| flags & 0x0f != 0) {
            return false;
        }
        let ips = answer_ips(response);
        !ips.is_empty()
            && ips.into_iter().all(|ip| {
                !self.blocked.iter().any(|cidr| cidr.contains(ip))
                    && self.geoip.as_ref().is_none_or(|reader| {
                        reader
                            .lookup(ip)
                            .ok()
                            .and_then(|found| found.decode::<maxminddb::geoip2::Country>().ok().flatten())
                            .and_then(|result| result.country.iso_code)
                            == Some(self.country.as_str())
                    })
            })
    }
}

/// Poll both groups concurrently, but a fast fallback never outraces a valid primary.
pub(super) async fn select_fallback(
    filter: &Fallback,
    only_fallback: bool,
    primary: impl std::future::Future<Output = Result<Vec<u8>>>,
    fallback: impl std::future::Future<Output = Result<Vec<u8>>>,
) -> Result<Vec<u8>> {
    if only_fallback {
        return fallback.await;
    }
    tokio::pin!(primary, fallback);
    let (answer, backup) = tokio::select! {
        result = &mut primary => (result, None),
        result = &mut fallback => (primary.await, Some(result)),
    };
    if answer.as_ref().is_ok_and(|answer| filter.accepts(answer)) {
        return answer;
    }
    match backup {
        Some(answer) => answer,
        None => fallback.await,
    }
}
