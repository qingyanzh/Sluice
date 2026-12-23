use std::borrow::Cow;
use std::fmt;
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;

use anyhow::{anyhow, bail, Result};

use crate::ruleset::{RuleSet, SetKind};

#[derive(Debug, Clone, Copy)]
pub struct Cidr {
    net: u128,
    prefix: u8,
    v6: bool,
}

fn mask(prefix: u8, max: u8) -> u128 {
    if prefix == 0 {
        0
    } else {
        (u128::MAX << (128 - prefix as u32)) >> (128 - max as u32)
    }
}

/// Normalizes an address to (bits, width, is_v6); IPv4-mapped IPv6 counts as IPv4.
fn ip_bits(ip: IpAddr) -> (u128, u8, bool) {
    match ip {
        IpAddr::V4(v) => (u32::from(v) as u128, 32, false),
        IpAddr::V6(v) => match v.to_ipv4_mapped() {
            Some(v4) => (u32::from(v4) as u128, 32, false),
            None => (u128::from(v), 128, true),
        },
    }
}

impl Cidr {
    pub fn parse(s: &str) -> Result<Self> {
        let (addr, prefix) = s.split_once('/').ok_or_else(|| anyhow!("bad CIDR {s:?}"))?;
        let ip: IpAddr = addr.parse().map_err(|_| anyhow!("bad CIDR address {addr:?}"))?;
        let prefix: u8 = prefix.parse().map_err(|_| anyhow!("bad CIDR prefix in {s:?}"))?;
        let (bits, max, v6) = ip_bits(ip);
        if prefix > max {
            bail!("CIDR prefix too long in {s:?}");
        }
        Ok(Cidr { net: bits & mask(prefix, max), prefix, v6 })
    }

    /// A range, or one address without `/`.
    pub fn parse_or_host(s: &str) -> Result<Self> {
        match s.parse::<IpAddr>() {
            Ok(ip) => Self::parse(&format!("{ip}/{}", if ip.is_ipv4() { 32 } else { 128 })),
            Err(_) => Self::parse(s),
        }
    }

    pub fn contains(&self, ip: IpAddr) -> bool {
        let (bits, max, v6) = ip_bits(ip);
        v6 == self.v6 && bits & mask(self.prefix, max) == self.net
    }
    /// `(network, prefix, is_v6)`, for indexing by prefix length.
    pub(crate) fn parts(&self) -> (u128, u8, bool) {
        (self.net, self.prefix, self.v6)
    }

    /// The network `ip` falls in at `prefix` bits, as [`Cidr::parts`] would name it.
    pub(crate) fn network_of(ip: IpAddr, prefix: u8, v6: bool) -> Option<u128> {
        let (bits, max, is_v6) = ip_bits(ip);
        (is_v6 == v6 && prefix <= max).then(|| bits & mask(prefix, max))
    }
}

/// A port or port range: `443`, `8000-9000`, `>1024`, `<=1023`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PortRange {
    lo: u16,
    hi: u16,
}

impl PortRange {
    pub fn parse(s: &str) -> Result<Self> {
        let num = |v: &str| v.trim().parse::<u16>().map_err(|_| anyhow!("bad port {s:?}"));
        let (lo, hi) = if let Some(v) = s.strip_prefix(">=") {
            (num(v)?, u16::MAX)
        } else if let Some(v) = s.strip_prefix("<=") {
            (0, num(v)?)
        } else if let Some(v) = s.strip_prefix('>') {
            (num(v)?.checked_add(1).ok_or_else(|| anyhow!("bad port {s:?}"))?, u16::MAX)
        } else if let Some(v) = s.strip_prefix('<') {
            (0, num(v)?.checked_sub(1).ok_or_else(|| anyhow!("bad port {s:?}"))?)
        } else if let Some((a, b)) = s.split_once('-') {
            (num(a)?, num(b)?)
        } else {
            let p = num(s)?;
            (p, p)
        };
        if lo > hi {
            bail!("empty port range {s:?}");
        }
        Ok(PortRange { lo, hi })
    }

    pub fn contains(&self, port: u16) -> bool {
        (self.lo..=self.hi).contains(&port)
    }
}

/// What kind of connection is being routed; `PROTOCOL,TCP` also covers HTTP(S), and
/// `PROTOCOL,UDP` covers QUIC.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Proto {
    #[default]
    Tcp,
    Udp,
    Http,
    Https,
    Quic,
    Icmp,
}

impl Proto {
    pub fn parse(s: &str) -> Result<Self> {
        Ok(match s.to_ascii_uppercase().as_str() {
            "TCP" => Proto::Tcp,
            "UDP" => Proto::Udp,
            "HTTP" => Proto::Http,
            "HTTPS" => Proto::Https,
            "QUIC" => Proto::Quic,
            "ICMP" => Proto::Icmp,
            _ => bail!("unknown protocol {s:?} (TCP, UDP, HTTP, HTTPS or QUIC)"),
        })
    }

    pub fn name(self) -> &'static str {
        match self {
            Proto::Tcp => "TCP",
            Proto::Udp => "UDP",
            Proto::Http => "HTTP",
            Proto::Https => "HTTPS",
            Proto::Quic => "QUIC",
            Proto::Icmp => "ICMP",
        }
    }

    /// Whether a connection of kind `actual` satisfies a `PROTOCOL,<self>` rule.
    pub fn covers(self, actual: Proto) -> bool {
        self == actual || (self == Proto::Tcp && matches!(actual, Proto::Http | Proto::Https)) || (self == Proto::Udp && actual == Proto::Quic)
    }
}

/// Facts about a connection beyond its destination, used by the non-destination rules.
#[derive(Debug, Default)]
pub struct ConnInfo {
    pub proto: Proto,
    /// The client's address: the peer of an inbound connection, or the source of a TUN flow.
    pub src: Option<SocketAddr>,
    /// Local port of the inbound listener the connection arrived on (none for TUN).
    pub in_port: Option<u16>,
    /// The request URL for plain HTTP, or `https://host/` for a CONNECT tunnel.
    pub url: Option<String>,
    pub sniffed_domain: Option<String>,
    /// Remote port of the client's own socket, to find it among the system's sockets:
    /// the listener port for an inbound, the destination port for TUN.
    pub app_remote_port: u16,
    /// A request decrypted by MITM (its `url` is the full https URL).
    pub mitm: bool,
    pub internal: bool,
    /// UDP whose first datagram is a STUN request (`guard::is_stun_request`).
    pub stun: bool,
    process: tokio::sync::OnceCell<Option<crate::process::Owner>>,
}

impl ConnInfo {
    pub fn new(proto: Proto, src: Option<SocketAddr>, in_port: Option<u16>, app_remote_port: u16) -> Self {
        ConnInfo { proto, src, in_port, app_remote_port, ..Default::default() }
    }

    pub fn with_url(mut self, url: String) -> Self {
        self.url = Some(url);
        self
    }

    /// Same client, for one request inside this connection (keeps a looked-up process).
    pub fn child(&self, proto: Proto) -> ConnInfo {
        ConnInfo {
            proto,
            src: self.src,
            in_port: self.in_port,
            url: None,
            sniffed_domain: self.sniffed_domain.clone(),
            app_remote_port: self.app_remote_port,
            mitm: false,
            internal: self.internal,
            stun: false,
            process: self.process.clone(),
        }
    }

    /// Presets the owning process (tests and `/v1/route?process=`), skipping the lookup.
    pub fn with_process(self, name: &str) -> Self {
        let _ = self.process.set(Some(crate::process::Owner { pid: 0, name: name.to_string(), path: None }));
        self
    }

    #[cfg(test)]
    pub fn with_owner(self, owner: crate::process::Owner) -> Self {
        let _ = self.process.set(Some(owner));
        self
    }

    /// Sluice's own requests (subscription and rule-set downloads, probes): no client
    /// socket, no listener and no process.
    pub fn is_internal(&self) -> bool {
        self.src.is_none() && self.in_port.is_none() && self.known_owner().is_none()
    }

    /// The looked-up owner, once `process()` has run.
    pub fn known_owner(&self) -> Option<&crate::process::Owner> {
        self.process.get().and_then(|p| p.as_ref())
    }

    /// Name of the process that owns the client socket, looked up once on first use.
    pub async fn process(&self) -> Option<&str> {
        self.process
            .get_or_init(|| async {
                let src = self.src?;
                // IPv4-mapped (or IPv4-compatible) loopback clients also arrive on dual-stack listeners.
                let ip = crate::process::canonical(src.ip());
                // Only local clients can be identified.
                if !(ip.is_loopback() || self.in_port.is_none()) {
                    return None;
                }
                let (udp, remote) = (matches!(self.proto, Proto::Udp | Proto::Quic), self.app_remote_port);
                if let Some(owner) = crate::process::early_owner(udp, src, remote) {
                    return Some(owner);
                }
                let asked = std::time::Instant::now();
                let found = tokio::task::spawn_blocking(move || crate::process::lookup_owner_asked(udp, src, remote, asked)).await.ok().flatten();
                // Gone already: the lookup started when it was accepted may have caught it.
                found.or_else(|| crate::process::early_owner(udp, src, remote))
            })
            .await
            .as_ref()
            .map(|o| o.name.as_str())
    }

    /// A client on this Mac (loopback, or the tunnel) rather than another device.
    pub fn is_local_client(&self) -> bool {
        let Some(src) = self.src else { return false };
        let ip = match src.ip() {
            IpAddr::V6(ip) => ip.to_ipv4_mapped().map(IpAddr::V4).unwrap_or(IpAddr::V6(ip)),
            ip => ip,
        };
        ip.is_loopback() || self.in_port.is_none()
    }

    /// The process name if a rule already looked it up.
    pub fn known_process(&self) -> Option<&str> {
        self.known_owner().map(|o| o.name.as_str())
    }
}

#[derive(Debug, Clone)]
pub enum Matcher {
    Script {
        name: String,
        requires_resolve: bool,
    },
    Domain(String),
    DomainSuffix(String),
    DomainKeyword(String),
    DomainRegex(regex::Regex),
    /// Clash `DOMAIN-WILDCARD`: `*` is any run of characters (dots included), `?` one character.
    DomainWildcard {
        pattern: String,
        regex: regex::Regex,
    },
    IpCidr {
        cidr: Cidr,
        raw: String,
        no_resolve: bool,
    },
    GeoIp {
        country: String,
        no_resolve: bool,
    },
    GeoSite {
        tag: String,
        set: Arc<RuleSet>,
    },
    IpAsn {
        asn: u32,
        no_resolve: bool,
    },
    /// Contents are filled in by `ruleset::load` after parsing.
    RuleSet {
        set: Arc<RuleSet>,
        no_resolve: bool,
    },
    DstPort {
        range: PortRange,
        raw: String,
    },
    InPort {
        range: PortRange,
        raw: String,
    },
    SrcPort {
        range: PortRange,
        raw: String,
    },
    SrcIp {
        cidr: Cidr,
        raw: String,
    },
    Protocol(Proto),
    /// `PROTOCOL,STUN`: UDP whose first datagram is a STUN request.
    Stun,
    HostnameType(HostnameType),
    /// A condition on the outgoing network, as in a `subnet` group (`SSID:Home`, `TYPE:WIRED`).
    Subnet(String),
    OutboundMode(crate::router::Mode),
    /// Executable name, compared case-insensitively.
    ProcessName(String),
    ProcessNameRegex(regex::Regex),
    /// `PROCESS-NAME` with `*` or `?`, or with a path: `/usr/bin/ssh`, `/Applications/*/ssh`, and
    /// `/Applications/Dash.app/` for everything inside it.
    ProcessPattern {
        raw: String,
        regex: regex::Regex,
        by_path: bool,
    },
    /// Full executable path, as the kernel reports it.
    ProcessPath(String),
    ProcessPathRegex(regex::Regex),
    /// The app a client belongs to, by bundle identifier (lowercased): its helper processes
    /// and tools inside the bundle count too.
    ProcessBundle(String),
    UrlRegex(regex::Regex),
    And(Vec<Matcher>),
    Or(Vec<Matcher>),
    Not(Box<Matcher>),
    Final,
}

/// The form of a connection's destination, before any lookup.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostnameType {
    Ipv4,
    Ipv6,
    Domain,
    /// A name without a dot (`localhost`, a machine on the local network).
    Simple,
}

impl HostnameType {
    fn parse(s: &str) -> Result<Self> {
        Ok(match s.to_ascii_uppercase().as_str() {
            "IPV4" => Self::Ipv4,
            "IPV6" => Self::Ipv6,
            "DOMAIN" => Self::Domain,
            "SIMPLE" => Self::Simple,
            _ => bail!("unknown hostname type {s:?} (IPv4, IPv6, DOMAIN or SIMPLE)"),
        })
    }

    fn name(self) -> &'static str {
        match self {
            Self::Ipv4 => "IPv4",
            Self::Ipv6 => "IPv6",
            Self::Domain => "DOMAIN",
            Self::Simple => "SIMPLE",
        }
    }

    pub fn of(host: &crate::util::Host) -> Self {
        match host {
            crate::util::Host::Ip(ip) if ip.is_ipv4() => Self::Ipv4,
            crate::util::Host::Ip(_) => Self::Ipv6,
            crate::util::Host::Domain(name) if name.trim_end_matches('.').contains('.') => Self::Domain,
            crate::util::Host::Domain(_) => Self::Simple,
        }
    }
}

/// The parentheses and commas of `s` outside quoted values (`URL-REGEX,"a,(b",P`), with where
/// they are. A value is quoted only from its first character, and a quote that is never closed
/// is part of the text, not around a value.
fn structure(s: &str) -> Vec<(usize, char)> {
    marks(s, true).or_else(|| marks(s, false)).unwrap_or_default()
}

/// `None` when a quote is never closed.
fn marks(s: &str, quotes: bool) -> Option<Vec<(usize, char)>> {
    let mut out = Vec::new();
    let mut quote = None;
    let (mut escaped, mut at_start) = (false, true);
    for (i, c) in s.char_indices() {
        if let Some(open) = quote {
            if escaped {
                escaped = false;
            } else if c == '\\' && open == '"' {
                escaped = true;
            } else if c == open {
                quote = None;
            }
            continue;
        }
        if quotes && at_start && matches!(c, '"' | '\'') {
            quote = Some(c);
            at_start = false;
            continue;
        }
        at_start = matches!(c, ',' | '(') || (at_start && c.is_whitespace());
        if matches!(c, '(' | ')' | ',') {
            out.push((i, c));
        }
    }
    quote.is_none().then_some(out)
}

/// Splits on commas that are not inside parentheses or a quoted value.
pub fn split_top(s: &str) -> Vec<&str> {
    let (mut out, mut depth, mut start) = (Vec::new(), 0i32, 0);
    for (i, c) in structure(s) {
        match c {
            '(' => depth += 1,
            ')' => depth -= 1,
            _ if depth == 0 => {
                out.push(s[start..i].trim());
                start = i + 1;
            }
            _ => {}
        }
    }
    out.push(s[start..].trim());
    out
}

/// A pattern as a line writes it: in quotes when a comma would end the field.
fn written(pattern: &str) -> Cow<'_, str> {
    if split_top(pattern).len() == 1 {
        return Cow::Borrowed(pattern);
    }
    Cow::Owned(format!("\"{}\"", pattern.replace("\\\\", "\\\\\\\\").replace('"', "\\\"")))
}

/// A value without the quotes around it; `\"` and `\\` inside double quotes stand for themselves.
fn unquoted(value: &str) -> Cow<'_, str> {
    let inside = |quote: char| (value.len() > 1).then(|| value.strip_prefix(quote)?.strip_suffix(quote)).flatten();
    match (inside('"'), inside('\'')) {
        (Some(text), _) => Cow::Owned(text.replace("\\\\", "\0").replace("\\\"", "\"").replace('\0', "\\")),
        (_, Some(text)) => Cow::Borrowed(text),
        _ => Cow::Borrowed(value),
    }
}

/// `*` is any run of characters, `?` one.
fn wildcard(pattern: &str) -> String {
    let body: String = pattern
        .chars()
        .map(|c| match c {
            '*' => ".*".to_string(),
            '?' => ".".to_string(),
            c => regex::escape(&c.to_string()),
        })
        .collect();
    format!("^{body}$")
}

/// Strips one pair of enclosing parentheses, if `s` is wrapped in a matching pair.
fn unwrap_parens(s: &str) -> Option<&str> {
    let inner = s.strip_prefix('(')?.strip_suffix(')')?;
    let mut depth = 0;
    for (_, c) in structure(inner) {
        match c {
            '(' => depth += 1,
            ')' if depth == 0 => return None,
            ')' => depth -= 1,
            _ => {}
        }
    }
    (depth == 0).then_some(inner)
}

impl Matcher {
    /// Parses `TYPE`, `VALUE` and trailing options such as `no-resolve`. `nested` is set for
    /// sub-rules of AND/OR/NOT and lines of a RULE-SET, where RULE-SET/DOMAIN-SET cannot appear.
    pub fn parse(kind: &str, value: &str, opts: &[&str], nested: bool) -> Result<Self> {
        Self::parse_at_depth(kind, value, opts, nested, 0)
    }

    fn parse_at_depth(kind: &str, value: &str, opts: &[&str], nested: bool, depth: usize) -> Result<Self> {
        if depth >= 64 {
            bail!("logical rule nesting exceeds 64 levels");
        }
        let kind = kind.to_ascii_uppercase();
        let value = &*unquoted(value);
        if value.is_empty() {
            bail!("{kind} needs a value");
        }
        let no_resolve = opts.iter().any(|p| p.eq_ignore_ascii_case("no-resolve"));
        Ok(match kind.as_str() {
            "SCRIPT" => {
                if opts.iter().any(|o| *o != "requires-resolve") {
                    bail!("SCRIPT only accepts requires-resolve");
                }
                Matcher::Script { name: value.to_string(), requires_resolve: opts.contains(&"requires-resolve") }
            }
            "DOMAIN" => Matcher::Domain(value.to_ascii_lowercase()),
            "DOMAIN-SUFFIX" => Matcher::DomainSuffix(value.trim_start_matches('.').to_ascii_lowercase()),
            "DOMAIN-KEYWORD" => Matcher::DomainKeyword(value.to_ascii_lowercase()),
            "DOMAIN-REGEX" => Matcher::DomainRegex(regex::Regex::new(value)?),
            "DOMAIN-WILDCARD" => {
                let pattern = value.to_ascii_lowercase();
                Matcher::DomainWildcard { regex: regex::Regex::new(&wildcard(&pattern))?, pattern }
            }
            "IP-CIDR" | "IP-CIDR6" => Matcher::IpCidr { cidr: Cidr::parse_or_host(value)?, raw: value.to_string(), no_resolve },
            "GEOIP" => Matcher::GeoIp { country: value.to_ascii_uppercase(), no_resolve },
            "GEOSITE" => {
                let tag = crate::geosite::normalize_tag(value)?;
                Matcher::GeoSite { set: RuleSet::geosite(&tag, crate::geosite::DEFAULT_DATABASE), tag }
            }
            "IP-ASN" => {
                let n = value.trim_start_matches(['A', 'S', 'a', 's']);
                Matcher::IpAsn { asn: n.parse().map_err(|_| anyhow!("bad ASN {value:?}"))?, no_resolve }
            }
            "DST-PORT" | "DEST-PORT" => Matcher::DstPort { range: PortRange::parse(value)?, raw: value.to_string() },
            "IN-PORT" => Matcher::InPort { range: PortRange::parse(value)?, raw: value.to_string() },
            "SRC-PORT" => Matcher::SrcPort { range: PortRange::parse(value)?, raw: value.to_string() },
            "SRC-IP" | "SRC-IP-CIDR" => {
                Matcher::SrcIp { cidr: Cidr::parse_or_host(value).map_err(|_| anyhow!("bad SRC-IP {value:?}"))?, raw: value.to_string() }
            }
            "PROTOCOL" if value.eq_ignore_ascii_case("STUN") => Matcher::Stun,
            "HOSTNAME-TYPE" => Matcher::HostnameType(HostnameType::parse(value)?),
            "SUBNET" => {
                crate::policy::validate_condition(value)?;
                Matcher::Subnet(value.to_string())
            }
            "PROTOCOL" | "NETWORK" => Matcher::Protocol(Proto::parse(value)?),
            "OUTBOUND-MODE" => Matcher::OutboundMode(crate::router::Mode::parse(&value.to_ascii_lowercase()).ok_or_else(|| anyhow!("invalid outbound mode"))?),
            "PROCESS-NAME" if value.starts_with('/') || value.contains(['*', '?']) => {
                let by_path = value.starts_with('/');
                let pattern = if by_path && value.ends_with('/') { format!("{value}*") } else { value.to_string() };
                // A name is compared without regard to case, as a plain one is; a path exactly.
                let regex = regex::RegexBuilder::new(&wildcard(&pattern)).case_insensitive(!by_path).build()?;
                Matcher::ProcessPattern { raw: value.to_string(), regex, by_path }
            }
            "PROCESS-NAME" => Matcher::ProcessName(value.to_string()),
            "PROCESS-NAME-REGEX" => Matcher::ProcessNameRegex(regex::Regex::new(value).map_err(|e| anyhow!("bad PROCESS-NAME-REGEX: {e}"))?),
            "PROCESS-PATH" => Matcher::ProcessPath(value.to_string()),
            "PROCESS-PATH-REGEX" => Matcher::ProcessPathRegex(regex::Regex::new(value).map_err(|e| anyhow!("bad PROCESS-PATH-REGEX: {e}"))?),
            "PROCESS-BUNDLE" => Matcher::ProcessBundle(value.to_ascii_lowercase()),
            "URL-REGEX" => Matcher::UrlRegex(regex::Regex::new(value).map_err(|e| anyhow!("bad URL-REGEX: {e}"))?),
            "AND" | "OR" | "NOT" => {
                let inner = unwrap_parens(value).ok_or_else(|| anyhow!("{kind} needs ((RULE),(RULE)...)"))?;
                let subs = split_top(inner)
                    .into_iter()
                    .map(|sub| {
                        let body = unwrap_parens(sub).ok_or_else(|| anyhow!("sub-rule {sub:?} must be in parentheses"))?;
                        let p = split_top(body);
                        // Sets may appear inside a profile's logical rule, not inside a set's own lines.
                        Matcher::parse_at_depth(p[0], p.get(1).copied().unwrap_or(""), p.get(2..).unwrap_or(&[]), nested, depth + 1)
                    })
                    .collect::<Result<Vec<_>>>()?;
                match kind.as_str() {
                    "AND" if !subs.is_empty() => Matcher::And(subs),
                    "OR" if !subs.is_empty() => Matcher::Or(subs),
                    "NOT" if subs.len() == 1 => Matcher::Not(Box::new(subs.into_iter().next().unwrap())),
                    "NOT" => bail!("NOT takes exactly one sub-rule"),
                    _ => bail!("{kind} needs at least one sub-rule"),
                }
            }
            "RULE-SET" | "DOMAIN-SET" if nested => bail!("{kind} cannot be nested"),
            "RULE-SET" => Matcher::RuleSet { set: RuleSet::new(value, SetKind::Rules), no_resolve },
            "CIDR-SET" if !nested => Matcher::RuleSet { set: RuleSet::new(value, SetKind::IpCidrs), no_resolve },
            "GEOIP-DAT" => Matcher::RuleSet { set: RuleSet::new(value, SetKind::GeoIpDat), no_resolve },
            "SRS-SET" => Matcher::RuleSet { set: RuleSet::new(value, SetKind::SingBoxBinary), no_resolve },
            "MRS-SET" => Matcher::RuleSet { set: RuleSet::new(value, SetKind::MihomoBinary), no_resolve },
            "DOMAIN-SET" => Matcher::RuleSet { set: RuleSet::new(value, SetKind::Domains), no_resolve },
            _ => bail!("unsupported rule type {kind}"),
        })
    }

    pub fn match_domain(&self, domain: &str) -> bool {
        match self {
            Matcher::Domain(d) => domain == d,
            Matcher::DomainSuffix(s) => {
                domain == s || (domain.len() > s.len() && domain.ends_with(s.as_str()) && domain.as_bytes()[domain.len() - s.len() - 1] == b'.')
            }
            Matcher::DomainKeyword(k) => domain.contains(k.as_str()),
            Matcher::DomainRegex(regex) => regex.is_match(domain),
            Matcher::DomainWildcard { regex, .. } => regex.is_match(domain),
            _ => false,
        }
    }

    pub(crate) fn collect_rule_sets(&self, sets: &mut Vec<Arc<RuleSet>>) {
        match self {
            Matcher::RuleSet { set, .. } | Matcher::GeoSite { set, .. } => {
                if sets.iter().any(|other| Arc::ptr_eq(other, set)) {
                    return;
                }
                sets.push(set.clone());
                // Only a set written in the profile may name others.
                if set.inline.is_some() {
                    let rules = set.data.read().others();
                    rules.iter().for_each(|rule| rule.collect_rule_sets(sets));
                }
            }
            Matcher::And(rules) | Matcher::Or(rules) => {
                for rule in rules {
                    rule.collect_rule_sets(sets);
                }
            }
            Matcher::Not(rule) => rule.collect_rule_sets(sets),
            _ => {}
        }
    }

    /// Counts a hit on each rule set this matcher uses, except under `NOT` (the rule matched
    /// because the set did not). Called once for the rule that decided a connection.
    pub(crate) fn credit_rule_sets(&self) {
        match self {
            Matcher::RuleSet { set, .. } | Matcher::GeoSite { set, .. } => set.hit(),
            Matcher::And(rules) | Matcher::Or(rules) => {
                for rule in rules {
                    rule.credit_rule_sets();
                }
            }
            _ => {}
        }
    }

    pub fn needs_external_data(&self) -> bool {
        match self {
            Matcher::RuleSet { .. } | Matcher::GeoSite { .. } => true,
            Matcher::And(v) | Matcher::Or(v) => v.iter().any(Matcher::needs_external_data),
            Matcher::Not(m) => m.needs_external_data(),
            _ => false,
        }
    }

    /// Whether matching it reads the outgoing network, which then has to be watched.
    pub(crate) fn needs_network(&self) -> bool {
        fn itself(matcher: &Matcher) -> bool {
            match matcher {
                Matcher::Subnet(_) => true,
                Matcher::And(v) | Matcher::Or(v) => v.iter().any(itself),
                Matcher::Not(m) => itself(m),
                _ => false,
            }
        }
        let mut sets = Vec::new();
        self.collect_rule_sets(&mut sets);
        itself(self) || sets.iter().any(|set| set.data.read().others().iter().any(itself))
    }

    /// Display omits matching flags; reload comparisons must include them, even
    /// inside logical rules, without comparing mutable rule-set counters/data.
    fn same_definition(&self, other: &Self) -> bool {
        if self.to_string() != other.to_string() {
            return false;
        }
        match (self, other) {
            (Self::Script { requires_resolve: a, .. }, Self::Script { requires_resolve: b, .. }) => a == b,
            (Self::IpCidr { no_resolve: a, .. }, Self::IpCidr { no_resolve: b, .. })
            | (Self::GeoIp { no_resolve: a, .. }, Self::GeoIp { no_resolve: b, .. })
            | (Self::IpAsn { no_resolve: a, .. }, Self::IpAsn { no_resolve: b, .. }) => a == b,
            (Self::RuleSet { no_resolve: a, set: x }, Self::RuleSet { no_resolve: b, set: y }) => a == b && x.inline == y.inline,
            (Self::And(a), Self::And(b)) | (Self::Or(a), Self::Or(b)) => a.len() == b.len() && a.iter().zip(b).all(|(a, b)| a.same_definition(b)),
            (Self::Not(a), Self::Not(b)) => a.same_definition(b),
            _ => std::mem::discriminant(self) == std::mem::discriminant(other),
        }
    }
}

#[derive(Debug, Clone)]
pub struct Rule {
    pub matcher: Matcher,
    pub policy: String,
    /// Options after the policy that Sluice does not read (`pre-matching`, a misspelt
    /// `no-resolve`), as written: the rule works without them, and the person is told.
    pub ignored: Vec<String>,
}

/// Options that ask for what Sluice does anyway: a name that cannot be resolved goes on to the
/// next rule and so to FINAL (`dns-failed`), and domain rules also see the sniffed name.
const ALWAYS_ON: [&str; 2] = ["dns-failed", "extended-matching"];

fn ignored_options(kind: &str, options: &[&str]) -> Vec<String> {
    let read = |option: &str| match kind.to_ascii_uppercase().as_str() {
        "SCRIPT" => option == "requires-resolve",
        _ => option.eq_ignore_ascii_case("no-resolve") || ALWAYS_ON.iter().any(|known| option.eq_ignore_ascii_case(known)),
    };
    options.iter().filter(|option| !option.is_empty() && !read(option)).map(|option| option.to_string()).collect()
}

impl Rule {
    pub(crate) fn same_definition(&self, other: &Self) -> bool {
        self.policy == other.policy && self.matcher.same_definition(&other.matcher)
    }
    /// Parses a INI-style rule line, e.g. `DOMAIN-SUFFIX,google.com,Proxy` or
    /// `AND,((DOMAIN,a.com),(DST-PORT,443)),Proxy`.
    pub fn parse(line: &str) -> Result<Self> {
        let parts = split_top(crate::config::without_comment(line));
        if parts[0].eq_ignore_ascii_case("FINAL") {
            let policy = parts.get(1).filter(|p| !p.is_empty()).ok_or_else(|| anyhow!("FINAL needs a policy"))?;
            return Ok(Rule { matcher: Matcher::Final, policy: policy_name(policy), ignored: ignored_options("FINAL", &parts[2..]) });
        }
        if parts.len() < 3 || parts[1].is_empty() || parts[2].is_empty() {
            bail!("rule needs TYPE,VALUE,POLICY");
        }
        Ok(Rule {
            matcher: Matcher::parse(parts[0], parts[1], &parts[3..], false)?,
            policy: policy_name(parts[2]),
            ignored: ignored_options(parts[0], &parts[3..]),
        })
    }
}

/// The names other profiles and modules give REJECT. `REJECT-DROP` is its own policy; Sluice never
/// turns a REJECT into one by itself, which is all `REJECT-NO-DROP` asks; and a rule cannot answer
/// an encrypted request with an image.
/// (To answer with an empty response, use a URL rewrite `reject-200|img|dict|array`.)
pub(crate) fn policy_name(policy: &str) -> String {
    let policy = &*unquoted(policy);
    if policy.eq_ignore_ascii_case(crate::router::REJECT_DROP) {
        crate::router::REJECT_DROP.into()
    } else if ["REJECT-TINYGIF", "REJECT-NO-DROP"].iter().any(|v| policy.eq_ignore_ascii_case(v)) {
        "REJECT".into()
    } else {
        policy.to_string()
    }
}

impl fmt::Display for Matcher {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let list = |f: &mut fmt::Formatter<'_>, kind: &str, v: &[Matcher]| {
            let subs: Vec<String> = v.iter().map(|m| format!("({m})")).collect();
            write!(f, "{kind},({})", subs.join(","))
        };
        match self {
            Matcher::Script { name, .. } => write!(f, "SCRIPT,{name}"),
            Matcher::Domain(v) => write!(f, "DOMAIN,{v}"),
            Matcher::DomainSuffix(v) => write!(f, "DOMAIN-SUFFIX,{v}"),
            Matcher::DomainKeyword(v) => write!(f, "DOMAIN-KEYWORD,{v}"),
            Matcher::DomainRegex(regex) => write!(f, "DOMAIN-REGEX,{}", written(regex.as_str())),
            Matcher::DomainWildcard { pattern, .. } => write!(f, "DOMAIN-WILDCARD,{pattern}"),
            Matcher::IpCidr { raw, .. } if raw.contains(':') => write!(f, "IP-CIDR6,{raw}"),
            Matcher::IpCidr { raw, .. } => write!(f, "IP-CIDR,{raw}"),
            Matcher::GeoIp { country, .. } => write!(f, "GEOIP,{country}"),
            Matcher::GeoSite { tag, .. } => write!(f, "GEOSITE,{tag}"),
            Matcher::IpAsn { asn, .. } => write!(f, "IP-ASN,{asn}"),
            Matcher::RuleSet { set, .. } => {
                let kind = match set.kind {
                    SetKind::Rules => "RULE-SET",
                    SetKind::Domains => "DOMAIN-SET",
                    SetKind::IpCidrs => "CIDR-SET",
                    SetKind::SingBoxBinary => "SRS-SET",
                    SetKind::MihomoBinary => "MRS-SET",
                    SetKind::GeoIpDat => "GEOIP-DAT",
                };
                write!(f, "{kind},{}", set.source)?;
                if let Some(value) = set.download_via.as_ref().or(set.geoip_tag.as_ref()) {
                    write!(f, "|{value}")?;
                }
                Ok(())
            }
            Matcher::DstPort { raw, .. } => write!(f, "DST-PORT,{raw}"),
            Matcher::InPort { raw, .. } => write!(f, "IN-PORT,{raw}"),
            Matcher::SrcPort { raw, .. } => write!(f, "SRC-PORT,{raw}"),
            Matcher::SrcIp { raw, .. } => write!(f, "SRC-IP,{raw}"),
            Matcher::Protocol(p) => write!(f, "PROTOCOL,{}", p.name()),
            Matcher::Stun => write!(f, "PROTOCOL,STUN"),
            Matcher::HostnameType(kind) => write!(f, "HOSTNAME-TYPE,{}", kind.name()),
            Matcher::Subnet(condition) => write!(f, "SUBNET,{condition}"),
            Matcher::ProcessPattern { raw, .. } => write!(f, "PROCESS-NAME,{raw}"),
            Matcher::OutboundMode(mode) => write!(f, "OUTBOUND-MODE,{}", mode.name()),
            Matcher::ProcessName(v) => write!(f, "PROCESS-NAME,{v}"),
            Matcher::ProcessNameRegex(r) => write!(f, "PROCESS-NAME-REGEX,{}", written(r.as_str())),
            Matcher::ProcessPath(v) => write!(f, "PROCESS-PATH,{v}"),
            Matcher::ProcessPathRegex(r) => write!(f, "PROCESS-PATH-REGEX,{}", written(r.as_str())),
            Matcher::ProcessBundle(v) => write!(f, "PROCESS-BUNDLE,{v}"),
            Matcher::UrlRegex(r) => write!(f, "URL-REGEX,{}", written(r.as_str())),
            Matcher::And(v) => list(f, "AND", v),
            Matcher::Or(v) => list(f, "OR", v),
            Matcher::Not(m) => list(f, "NOT", std::slice::from_ref(m)),
            Matcher::Final => write!(f, "FINAL"),
        }
    }
}

impl fmt::Display for Rule {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.matcher.fmt(f)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deeply_nested_rules_are_rejected_without_exhausting_the_stack() {
        let mut body = "DOMAIN,a.test".to_string();
        for _ in 0..63 {
            body = format!("NOT,(({body}))");
        }
        assert!(Rule::parse(&format!("{body},DIRECT")).is_ok());
        for _ in 0..1000 {
            body = format!("NOT,(({body}))");
        }
        let error = Rule::parse(&format!("{body},DIRECT")).unwrap_err();
        assert!(error.to_string().contains("nesting exceeds"));
    }

    #[test]
    fn reload_identity_includes_policies_and_nested_matching_flags() {
        for (before, after) in [
            ("DOMAIN,a.test,DIRECT", "DOMAIN,a.test,REJECT"),
            ("IP-CIDR,10.0.0.0/8,DIRECT", "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve"),
            ("AND,((GEOIP,CN)),DIRECT", "AND,((GEOIP,CN,no-resolve)),DIRECT"),
            ("NOT,((SCRIPT,test)),DIRECT", "NOT,((SCRIPT,test,requires-resolve)),DIRECT"),
        ] {
            let before = Rule::parse(before).unwrap();
            let after = Rule::parse(after).unwrap();
            assert!(before.same_definition(&before));
            assert!(!before.same_definition(&after));
        }
    }

    #[test]
    fn cidr() {
        let c = Cidr::parse("192.168.0.0/16").unwrap();
        assert!(c.contains("192.168.3.4".parse().unwrap()));
        assert!(c.contains("::ffff:192.168.3.4".parse().unwrap()));
        assert!(!c.contains("192.169.0.1".parse().unwrap()));
        let c = Cidr::parse("2001:db8::/32").unwrap();
        assert!(c.contains("2001:db8::1".parse().unwrap()));
        assert!(!c.contains("2001:db9::1".parse().unwrap()));
        assert!(Cidr::parse("0.0.0.0/0").unwrap().contains("8.8.8.8".parse().unwrap()));
        assert!(Cidr::parse("1.2.3.4/33").is_err());
    }

    #[test]
    fn domain_rules() {
        let r = Rule::parse("DOMAIN-SUFFIX,google.com,Proxy").unwrap();
        assert!(r.matcher.match_domain("google.com"));
        assert!(r.matcher.match_domain("www.google.com"));
        assert!(!r.matcher.match_domain("notgoogle.com"));
        for variant in ["REJECT-TINYGIF", "reject-no-drop"] {
            assert_eq!(Rule::parse(&format!("DOMAIN,ads.test,{variant}")).unwrap().policy, "REJECT");
        }
        assert_eq!(Rule::parse("FINAL,reject-drop").unwrap().policy, "REJECT-DROP");
        let r = Rule::parse("domain-keyword,ads,REJECT").unwrap();
        assert!(r.matcher.match_domain("x.ads.example"));
        assert!(Rule::parse("DOMAIN,foo").is_err());
        assert!(Rule::parse("USER-AGENT,foo,DIRECT").is_err());
    }

    #[test]
    fn extended_parsing() {
        let r = Rule::parse("AND,((DOMAIN,a.com),(DST-PORT,443)),Proxy").unwrap();
        assert_eq!(r.policy, "Proxy");
        assert!(matches!(&r.matcher, Matcher::And(v) if v.len() == 2));
        assert_eq!(r.to_string(), "AND,((DOMAIN,a.com),(DST-PORT,443))");
        let r = Rule::parse("OR,((NOT,((PROTOCOL,UDP))),(IP-CIDR,10.0.0.0/8,no-resolve)),REJECT").unwrap();
        match &r.matcher {
            Matcher::Or(v) => {
                assert!(matches!(&v[0], Matcher::Not(m) if matches!(**m, Matcher::Protocol(Proto::Udp))));
                assert!(matches!(&v[1], Matcher::IpCidr { no_resolve: true, .. }));
            }
            m => panic!("{m:?}"),
        }
        assert!(Rule::parse("NOT,((DOMAIN,a.com),(DOMAIN,b.com)),DIRECT").is_err());
        assert!(Rule::parse("AND,(DOMAIN,a.com),DIRECT").is_err());
        // A profile's logical rule may name a set (mihomo does); a set's own lines may not.
        let rule = Rule::parse("AND,((RULE-SET,x.list),(DST-PORT,443),(PROTOCOL,UDP)),REJECT").unwrap();
        let mut sets = Vec::new();
        rule.matcher.collect_rule_sets(&mut sets);
        assert_eq!(sets.len(), 1);
        assert_eq!(crate::ruleset::SetData::parse("AND,((RULE-SET,x.list)),DIRECT\n", crate::ruleset::SetKind::Rules).1, 1);
        assert!(Rule::parse("URL-REGEX,^http://(a|b)\\.com/,REJECT").is_ok());
        assert!(matches!(Rule::parse("IP-ASN,AS13335,DIRECT,no-resolve").unwrap().matcher, Matcher::IpAsn { asn: 13335, no_resolve: true }));
        assert!(matches!(Rule::parse("SRC-IP,192.168.1.5,DIRECT").unwrap().matcher, Matcher::SrcIp { .. }));
        assert!(Rule::parse("PROTOCOL,SCTP,DIRECT").is_err());
        assert_eq!(Rule::parse("IP-CIDR6,2001:db8::/32,DIRECT").unwrap().to_string(), "IP-CIDR6,2001:db8::/32");
        assert!(matches!(Rule::parse("PROCESS-NAME,curl,REJECT").unwrap().matcher, Matcher::ProcessName(_)));
        let wildcard = Rule::parse("DOMAIN-WILDCARD,*.Example.com,REJECT").unwrap().matcher;
        for (domain, hit) in [("a.example.com", true), ("a.b.example.com", true), ("example.com", false), ("aexample.com", false)] {
            assert_eq!(wildcard.match_domain(domain), hit, "{domain}");
        }
        assert!(Rule::parse("DOMAIN-WILDCARD,api?.example.com,REJECT").unwrap().matcher.match_domain("api2.example.com"));
        for line in [
            "SRC-PORT,1000-2000",
            "PROCESS-PATH,/usr/bin/curl",
            "PROCESS-PATH-REGEX,^/Applications/",
            "PROCESS-NAME-REGEX,^curl$",
            "DOMAIN-WILDCARD,*.example.com",
        ] {
            assert_eq!(Rule::parse(&format!("{line},REJECT")).unwrap().matcher.to_string(), line);
        }
        let bundle = Rule::parse("PROCESS-BUNDLE,com.Tencent.Meeting,DIRECT").unwrap();
        assert!(matches!(&bundle.matcher, Matcher::ProcessBundle(id) if id == "com.tencent.meeting"));
        assert_eq!(bundle.matcher.to_string(), "PROCESS-BUNDLE,com.tencent.meeting");
    }

    /// Lines as profiles, modules and lists for Surge write them.
    #[test]
    fn surge_spellings_mean_the_same_here() {
        let quoted = Rule::parse(r#"URL-REGEX,"^http://a\.example/(x|y),z",Proxy"#).unwrap();
        assert_eq!(quoted.policy, "Proxy");
        assert!(matches!(&quoted.matcher, Matcher::UrlRegex(re) if re.is_match("http://a.example/y,z")));
        assert_eq!(Rule::parse(&format!("{quoted},Proxy")).unwrap().to_string(), quoted.to_string(), "what is shown can be written back");
        let nested = Rule::parse(r#"AND,((URL-REGEX,"a,\(b"),(DEST-PORT,80)),"HK, 1""#).unwrap();
        assert_eq!(nested.policy, "HK, 1");
        assert!(matches!(&nested.matcher, Matcher::And(v) if v.len() == 2));
        assert_eq!(Rule::parse(r#"URL-REGEX,"unclosed,Proxy"#).unwrap().policy, "Proxy");
        assert_eq!(unquoted(r#""a\"b\\c\d""#), r#"a"b\c\d"#);

        let comment = Rule::parse("IP-CIDR,10.0.0.0/8,DIRECT,no-resolve // office").unwrap();
        assert!(comment.ignored.is_empty() && matches!(comment.matcher, Matcher::IpCidr { no_resolve: true, .. }));
        assert_eq!(Rule::parse("FINAL,HK #1,dns-failed // rest").unwrap().policy, "HK #1");

        assert!(matches!(Rule::parse("IP-CIDR,8.8.8.8,A").unwrap().matcher, Matcher::IpCidr { cidr, .. }
            if cidr.contains("8.8.8.8".parse().unwrap()) && !cidr.contains("8.8.8.9".parse().unwrap())));
        assert!(Rule::parse("IP-CIDR6,2404:6800::,A").is_ok() && Rule::parse("IP-CIDR,8.8.8,A").is_err());
        for line in ["PROTOCOL,STUN", "HOSTNAME-TYPE,IPv4", "HOSTNAME-TYPE,SIMPLE", "SUBNET,SSID:Office-*", "PROCESS-NAME,/Applications/Dash.app/"] {
            assert_eq!(Rule::parse(&format!("{line},A")).unwrap().to_string(), line);
        }
        assert!(Rule::parse("SUBNET,Office,A").is_err() && Rule::parse("HOSTNAME-TYPE,other,A").is_err());
    }

    /// They were dropped without a word, so a misspelt `no-resolve` kept looking names up.
    #[test]
    fn options_no_rule_reads_are_kept_for_the_report() {
        let ignored = |line: &str| Rule::parse(line).unwrap().ignored;
        assert_eq!(ignored("IP-CIDR,10.0.0.0/8,DIRECT,no-reslove"), ["no-reslove"]);
        assert_eq!(ignored("DOMAIN,ads.test,REJECT,pre-matching,notification-text=hit"), ["pre-matching", "notification-text=hit"]);
        for line in ["GEOIP,CN,DIRECT,no-resolve", "DOMAIN,a.test,DIRECT,extended-matching", "FINAL,A,dns-failed", "SCRIPT,s,A,requires-resolve"] {
            assert!(ignored(line).is_empty(), "{line}");
        }
    }

    #[test]
    fn ports_and_protocols() {
        let p = |s| PortRange::parse(s).unwrap();
        assert!(p("443").contains(443) && !p("443").contains(444));
        assert!(p("8000-9000").contains(8080) && !p("8000-9000").contains(9001));
        assert!(p(">1024").contains(1025) && !p(">1024").contains(1024));
        assert!(p("<=1023").contains(80) && !p("<=1023").contains(1024));
        assert!(PortRange::parse("9-1").is_err() && PortRange::parse("x").is_err());
        assert!(Proto::Tcp.covers(Proto::Https) && Proto::Udp.covers(Proto::Quic));
        assert!(!Proto::Http.covers(Proto::Tcp) && !Proto::Tcp.covers(Proto::Udp));
    }
}
