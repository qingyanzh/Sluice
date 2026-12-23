//! The `[Host]` section: static addresses and per-domain servers.

use super::*;

#[derive(Debug, Clone, PartialEq)]
pub enum HostValue {
    Script(String),
    /// Answered locally with these addresses.
    Static(Vec<IpAddr>),
    /// Asked of these servers instead of the default ones.
    Server(Vec<Server>),
    /// Answered with another name's addresses, from these servers or else that name's usual ones.
    Alias(String, Vec<Server>),
}

/// The `[Host]` section: exact names win over wildcard patterns, which apply in order.
#[derive(Debug, Default)]
pub struct Hosts {
    pub(super) exact: HashMap<String, HostValue>,
    pub(super) patterns: Vec<(String, HostValue)>,
}

/// Glob match with `*` (any run of characters) and `?` (one character).
pub(super) fn glob(pat: &[u8], s: &[u8]) -> bool {
    // Only the latest star needs retrying: extending an earlier star cannot help
    // after a later star has already matched. No recursion or exponential branches.
    let (mut p, mut i) = (0, 0);
    let mut star = None;
    let mut retry = 0;
    while i < s.len() {
        if pat.get(p) == Some(&b'*') {
            // Adjacent stars have the same meaning as a single star.
            while pat.get(p) == Some(&b'*') {
                p += 1;
            }
            star = Some(p);
            retry = i;
        } else if pat.get(p).is_some_and(|c| *c == b'?' || *c == s[i]) {
            p += 1;
            i += 1;
        } else if let Some(next) = star {
            retry += 1;
            i = retry;
            p = next;
        } else {
            return false;
        }
    }
    while pat.get(p) == Some(&b'*') {
        p += 1;
    }
    p == pat.len()
}

/// `other.example[, server:<dns>…]`.
fn alias(value: &str) -> Result<HostValue> {
    let (name, servers) = value.split_once(',').map_or((value, None), |(name, rest)| (name.trim(), Some(rest.trim())));
    // A top-level domain starts with a letter: an address with a mistake in it is not a name.
    let last = name.rsplit('.').next().unwrap_or_default();
    if name.is_empty() || !name.chars().all(|c| c.is_alphanumeric() || matches!(c, '.' | '-' | '_')) || !last.starts_with(char::is_alphabetic) {
        bail!("not a host name");
    }
    let servers = match servers.map(|servers| servers.strip_prefix("server:")) {
        None => Vec::new(),
        Some(Some(servers)) => servers.split(',').map(Server::parse).collect::<Result<_>>()?,
        Some(None) => bail!("only server:<dns> follows another name"),
    };
    Ok(HostValue::Alias(name.to_ascii_lowercase(), servers))
}

/// Whether a line can be for `name`. One with a port, a path or a rule set it cannot read is left
/// out with a notice (`problem::of_config`): the rest of the profile works without it.
pub fn is_host_name(name: &str) -> bool {
    !name.contains([':', '/'])
}

impl Hosts {
    pub fn parse(entries: &[(String, String)]) -> Result<Self> {
        let mut hosts = Hosts::default();
        for (name, value) in entries {
            let name = name.trim().trim_end_matches('.').to_ascii_lowercase();
            let value = value.trim();
            if !is_host_name(&name) {
                continue;
            }
            let v = if let Some(script) = value.strip_prefix("script:") {
                anyhow::ensure!(!script.is_empty(), "DNS script name is empty");
                HostValue::Script(script.into())
            } else if let Some(servers) = value.strip_prefix("server:") {
                HostValue::Server(servers.split(',').map(Server::parse).collect::<Result<_>>()?)
            } else {
                match value.split(',').map(|ip| ip.trim().parse::<IpAddr>()).collect::<Result<Vec<_>, _>>() {
                    Ok(ips) => HostValue::Static(ips),
                    Err(_) => alias(value).with_context(|| format!("[Host] {name}: expected IP addresses, another name or server:<dns>, got {value:?}"))?,
                }
            };
            if name.contains(['*', '?']) {
                hosts.patterns.push((name, v));
            } else {
                // The first definition wins, as for patterns: modules are put in front of the
                // profile's own lines so that the module listed first takes precedence.
                hosts.exact.entry(name).or_insert(v);
            }
        }
        Ok(hosts)
    }

    pub fn lookup(&self, name: &str) -> Option<&HostValue> {
        let name = name.trim_end_matches('.');
        self.exact.get(name).or_else(|| self.patterns.iter().find(|(p, _)| glob(p.as_bytes(), name.as_bytes())).map(|(_, v)| v))
    }

    pub fn is_empty(&self) -> bool {
        self.exact.is_empty() && self.patterns.is_empty()
    }
}

// ---------------------------------------------------------------- cache
