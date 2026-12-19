//! First-match lookup for the plain rules that make up most large profiles.
//!
//! `DOMAIN` and `DOMAIN-SUFFIX` rules are found by hashing the name and each of its parent
//! domains; `IP-CIDR` rules by hashing the address masked at each prefix length in use. The
//! lookup returns the earliest such rule that matches; the router then checks, in order, only
//! the other rules in front of it. The first matching rule is the same as checking every rule
//! in order, which `Router::match_rule` did before (and the tests compare against).
use std::collections::HashMap;
use std::net::IpAddr;

use crate::rule::{Matcher, Rule};

#[derive(Default)]
pub(crate) struct RuleIndex {
    exact: HashMap<String, usize>,
    suffix: HashMap<String, usize>,
    /// One table per (prefix length, family): network → earliest rule.
    cidr: Vec<(u8, bool, HashMap<u128, usize>)>,
    /// Rules left to check in order, for a target that is an address and for a domain.
    scan_ip: Vec<usize>,
    scan_domain: Vec<usize>,
}

impl RuleIndex {
    pub fn build(rules: &[Rule]) -> Self {
        let mut index = RuleIndex::default();
        for (i, rule) in rules.iter().enumerate() {
            match &rule.matcher {
                Matcher::Domain(d) => {
                    index.exact.entry(d.clone()).or_insert(i);
                }
                // An empty suffix only matches names ending in a dot; leave it to the scan.
                Matcher::DomainSuffix(s) if !s.is_empty() => {
                    index.suffix.entry(s.clone()).or_insert(i);
                }
                Matcher::IpCidr { cidr, no_resolve, .. } => {
                    let (net, prefix, v6) = cidr.parts();
                    let table = match index.cidr.iter_mut().position(|(p, f, _)| *p == prefix && *f == v6) {
                        Some(at) => &mut index.cidr[at].2,
                        None => {
                            index.cidr.push((prefix, v6, HashMap::new()));
                            &mut index.cidr.last_mut().unwrap().2
                        }
                    };
                    table.entry(net).or_insert(i);
                    // For a domain, a rule that may resolve it is checked in order (the lookup
                    // happens there); with `no-resolve` it never matches a domain.
                    if !*no_resolve {
                        index.scan_domain.push(i);
                    }
                }
                _ => {
                    index.scan_ip.push(i);
                    index.scan_domain.push(i);
                }
            }
        }
        index
    }

    /// The earliest indexed rule matching `domain` (the target's or the sniffed name) or the
    /// target address `ip`.
    pub fn first(&self, domain: Option<&str>, ip: Option<IpAddr>) -> Option<usize> {
        let mut best: Option<usize> = None;
        let mut keep = |i: Option<&usize>| {
            if let Some(&i) = i {
                best = Some(best.map_or(i, |b| b.min(i)));
            }
        };
        if let Some(name) = domain {
            keep(self.exact.get(name));
            keep(self.suffix.get(name));
            for (at, byte) in name.bytes().enumerate() {
                if byte == b'.' && at + 1 < name.len() {
                    keep(self.suffix.get(&name[at + 1..]));
                }
            }
        }
        if let Some(ip) = ip {
            for (prefix, v6, table) in &self.cidr {
                if let Some(net) = crate::rule::Cidr::network_of(ip, *prefix, *v6) {
                    keep(table.get(&net));
                }
            }
        }
        best
    }

    /// The rules to check one by one, in order, for this kind of target.
    pub fn scan(&self, target_is_ip: bool) -> &[usize] {
        if target_is_ip {
            &self.scan_ip
        } else {
            &self.scan_domain
        }
    }
}
