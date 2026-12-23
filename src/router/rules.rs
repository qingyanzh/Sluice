//! Rule matching: the first rule that matches a target, with the plain-rule fast path and index.
use super::*;

/// The first address of each family a name has. A range is compared with its own family's: which
/// family answers first differs from one lookup to the next, and the rule must not.
#[derive(Clone, Copy, Default, PartialEq, Eq, Hash)]
pub(super) struct Addresses {
    v4: Option<IpAddr>,
    v6: Option<IpAddr>,
}

impl FromIterator<IpAddr> for Addresses {
    fn from_iter<T: IntoIterator<Item = IpAddr>>(addresses: T) -> Self {
        let mut found = Addresses::default();
        for ip in addresses {
            let slot = if ip.is_ipv4() { &mut found.v4 } else { &mut found.v6 };
            slot.get_or_insert(ip);
        }
        found
    }
}

impl Addresses {
    /// IPv4 when there is one: the family databases cover best, and always the same one.
    fn first(&self) -> Option<IpAddr> {
        self.v4.or(self.v6)
    }

    fn any(&self, matches: impl Fn(IpAddr) -> bool) -> bool {
        self.v4.is_some_and(&matches) || self.v6.is_some_and(&matches)
    }

    fn within(&self, cidr: &crate::rule::Cidr) -> bool {
        self.any(|ip| cidr.contains(ip))
    }
}

/// Answers that hold for every rule one connection is compared with.
#[derive(Default)]
pub(super) struct Seen {
    scripts: HashMap<(String, bool), bool>,
    /// By the section (its address), whether it may look names up, and the addresses known on the way in: a
    /// section several lines lead to is compared once, not once per path.
    sections: HashMap<(usize, bool, Option<Addresses>), bool>,
}

impl Router {
    /// The target's addresses for the rules that need them, looked up at most once.
    pub(super) async fn addresses_of(target: &Target, no_resolve: bool, cache: &mut Option<Addresses>) -> Addresses {
        match &target.host {
            Host::Ip(ip) => Addresses::from_iter([*ip]),
            Host::Domain(_) if no_resolve => Addresses::default(),
            Host::Domain(d) => match cache {
                Some(found) => *found,
                None => *cache.insert(crate::util::resolve_both(d, target.port).await.into_iter().collect()),
            },
        }
    }

    pub(super) async fn ip_of(target: &Target, no_resolve: bool, cache: &mut Option<Addresses>) -> Option<IpAddr> {
        Self::addresses_of(target, no_resolve, cache).await.first()
    }

    /// The rule that decides `target`. Outside a preview (`/v1/route`, `/v1/trace`), the rule
    /// sets of that rule are credited with a hit: a hit means "a rule using this set decided a
    /// connection", so a set inside a rule that did not decide, or under `NOT`, never counts.
    pub(super) async fn match_rule(&self, target: &Target, ctx: &ConnInfo) -> &Rule {
        let rule = self.first_matching_rule(target, ctx).await;
        if !PREVIEW_ROUTE.try_with(|preview| *preview).unwrap_or(false) {
            rule.matcher.credit_rule_sets();
            self.credit_rule(rule);
        }
        rule
    }

    async fn first_matching_rule(&self, target: &Target, ctx: &ConnInfo) -> &Rule {
        let mut resolved = None;
        let mut seen = Seen::default();
        let domain = ctx.sniffed_domain.as_deref().or(match &target.host {
            Host::Domain(name) => Some(name.as_str()),
            Host::Ip(_) => None,
        });
        let ip = match &target.host {
            Host::Ip(ip) => Some(*ip),
            Host::Domain(_) => None,
        };
        // The earliest DOMAIN, DOMAIN-SUFFIX or IP-CIDR rule that matches; only the other
        // rules in front of it are checked one by one.
        let first = self.rule_index.first(domain, ip);
        for &i in self.rule_index.scan(ip.is_some()) {
            if first.is_some_and(|first| i > first) {
                break;
            }
            let rule = &self.rules[i];
            // Most of these are plain comparisons too: decided here, without the boxed future
            // `eval` needs for the rules that may wait (DNS, process lookup, scripts).
            let hit = match Self::eval_plain(&rule.matcher, target, ctx, domain, resolved) {
                Some(hit) => hit,
                None => {
                    crate::dns::privacy::using(
                        self.dns(),
                        crate::dns::privacy::Cause::new("rule_match", format!("{rule},{}", rule.policy)),
                        self.eval(&rule.matcher, target, ctx, &mut resolved, &mut seen),
                    )
                    .await
                }
            };
            if hit {
                return rule;
            }
        }
        match first {
            Some(i) => &self.rules[i],
            None => self.rules.last().expect("FINAL rule validated"),
        }
    }

    /// Every rule in order, as before the index: the reference the index is tested against.
    #[cfg(test)]
    pub(super) async fn match_rule_in_order(&self, target: &Target, ctx: &ConnInfo) -> &Rule {
        let mut resolved = None;
        let mut seen = Seen::default();
        for rule in &self.rules {
            if self.eval(&rule.matcher, target, ctx, &mut resolved, &mut seen).await {
                return rule;
            }
        }
        self.rules.last().expect("FINAL rule validated")
    }

    /// `Some(hit)` for a matcher decided without waiting for anything; `None` sends it to `eval`.
    /// Must agree with `eval` exactly.
    pub(super) fn eval_plain(m: &Matcher, target: &Target, ctx: &ConnInfo, domain: Option<&str>, resolved: Option<Addresses>) -> Option<bool> {
        Some(match m {
            Matcher::Final => true,
            Matcher::Domain(_) | Matcher::DomainSuffix(_) | Matcher::DomainKeyword(_) | Matcher::DomainRegex(_) | Matcher::DomainWildcard { .. } => {
                domain.is_some_and(|name| m.match_domain(name))
            }
            Matcher::IpCidr { cidr, no_resolve, .. } => match (&target.host, resolved) {
                (Host::Ip(ip), _) => cidr.contains(*ip),
                (Host::Domain(_), _) if *no_resolve => false,
                (Host::Domain(_), Some(found)) => found.within(cidr),
                (Host::Domain(_), None) => return None,
            },
            Matcher::DstPort { range, .. } => range.contains(target.port),
            Matcher::InPort { range, .. } => ctx.in_port.is_some_and(|p| range.contains(p)),
            Matcher::SrcPort { range, .. } => ctx.src.is_some_and(|s| range.contains(s.port())),
            Matcher::SrcIp { cidr, .. } => ctx.src.is_some_and(|s| cidr.contains(s.ip())),
            Matcher::Protocol(p) => p.covers(ctx.proto),
            Matcher::Stun => ctx.stun,
            Matcher::HostnameType(kind) => crate::rule::HostnameType::of(&target.host) == *kind,
            Matcher::UrlRegex(re) => ctx.url.as_deref().is_some_and(|u| re.is_match(u)),
            _ => return None,
        })
    }

    /// Whether `m` matches; boxed because logical rules recurse.
    pub(super) fn eval<'a>(
        &'a self,
        m: &'a Matcher,
        target: &'a Target,
        ctx: &'a ConnInfo,
        resolved: &'a mut Option<Addresses>,
        seen: &'a mut Seen,
    ) -> Pin<Box<dyn Future<Output = bool> + Send + 'a>> {
        Box::pin(async move {
            let domain = ctx.sniffed_domain.as_deref().or(match &target.host {
                Host::Domain(name) => Some(name.as_str()),
                Host::Ip(_) => None,
            });
            match m {
                Matcher::Script { name, requires_resolve } => {
                    if ctx.internal || crate::script::internal() {
                        return false;
                    }
                    let key = (name.clone(), *requires_resolve);
                    if let Some(value) = seen.scripts.get(&key) {
                        return *value;
                    }
                    let ip = if *requires_resolve { Self::ip_of(target, false, resolved).await } else { resolved.and_then(|found| found.first()) };
                    ctx.process().await;
                    let request = serde_json::json!({"hostname":domain,"destPort":target.port,
                        "sourceIP":ctx.src.map(|s| s.ip().to_string()),"sourcePort":ctx.src.map(|s| s.port()),
                        "listenPort":ctx.in_port,"protocol":ctx.proto.name(),"processPath":ctx.known_owner().and_then(|o| o.path.as_deref()),
                        "userAgent":null,"url":ctx.url,"dnsResult":ip.map(|ip| ip.to_string())});
                    let result = self.scripts.run_named(name, "rule", serde_json::json!({"$request":request})).await.value["matched"].as_bool() == Some(true);
                    seen.scripts.insert(key, result);
                    result
                }
                Matcher::Final => true,
                Matcher::Domain(_) | Matcher::DomainSuffix(_) | Matcher::DomainKeyword(_) | Matcher::DomainRegex(_) | Matcher::DomainWildcard { .. } => {
                    domain.is_some_and(|name| m.match_domain(name))
                }
                Matcher::IpCidr { cidr, no_resolve, .. } => Self::addresses_of(target, *no_resolve, resolved).await.within(cidr),
                Matcher::GeoIp { country, no_resolve } => match Self::ip_of(target, *no_resolve, resolved).await {
                    Some(ip) => self.country(ip).as_deref() == Some(country.as_str()),
                    None => false,
                },
                Matcher::GeoSite { tag, set } => {
                    let data = set.data.read();
                    data.geosite_loaded && domain.is_some_and(|name| data.match_domain(name) != tag.starts_with('!'))
                }
                Matcher::IpAsn { asn, no_resolve } => match Self::ip_of(target, *no_resolve, resolved).await {
                    Some(ip) => self.asn_of(ip) == Some(*asn),
                    None => false,
                },
                Matcher::DstPort { range, .. } => range.contains(target.port),
                Matcher::InPort { range, .. } => ctx.in_port.is_some_and(|p| range.contains(p)),
                Matcher::SrcPort { range, .. } => ctx.src.is_some_and(|s| range.contains(s.port())),
                Matcher::SrcIp { cidr, .. } => ctx.src.is_some_and(|s| cidr.contains(s.ip())),
                Matcher::Protocol(p) => p.covers(ctx.proto),
                Matcher::Stun => ctx.stun,
                Matcher::HostnameType(kind) => crate::rule::HostnameType::of(&target.host) == *kind,
                Matcher::Subnet(condition) => self.network.read().matches(condition),
                Matcher::OutboundMode(mode) => self.mode() == *mode,
                Matcher::UrlRegex(re) => ctx.url.as_deref().is_some_and(|u| re.is_match(u)),
                Matcher::ProcessName(name) => ctx.process().await.is_some_and(|p| p.eq_ignore_ascii_case(name)),
                Matcher::ProcessNameRegex(re) => ctx.process().await.is_some_and(|p| re.is_match(p)),
                Matcher::ProcessPattern { regex, by_path, .. } => {
                    let name = ctx.process().await;
                    let subject = if *by_path { ctx.known_owner().and_then(|o| o.path.as_deref()) } else { name };
                    subject.is_some_and(|text| regex.is_match(text))
                }
                Matcher::ProcessPath(path) => {
                    ctx.process().await;
                    ctx.known_owner().and_then(|o| o.path.as_deref()) == Some(path.as_str())
                }
                Matcher::ProcessPathRegex(re) => {
                    ctx.process().await;
                    ctx.known_owner().and_then(|o| o.path.as_deref()).is_some_and(|p| re.is_match(p))
                }
                Matcher::ProcessBundle(id) => {
                    ctx.process().await;
                    ctx.known_owner().and_then(|o| o.path.as_deref()).and_then(crate::guard::cached_bundle_identifier).as_deref() == Some(id.as_str())
                }
                Matcher::And(v) => {
                    for sub in v {
                        if !self.eval(sub, target, ctx, &mut *resolved, seen).await {
                            return false;
                        }
                    }
                    true
                }
                Matcher::Or(v) => {
                    for sub in v {
                        if self.eval(sub, target, ctx, &mut *resolved, seen).await {
                            return true;
                        }
                    }
                    false
                }
                Matcher::Not(sub) => !self.eval(sub, target, ctx, resolved, seen).await,
                Matcher::RuleSet { set, no_resolve } => {
                    let key = (Arc::as_ptr(set) as usize, *no_resolve, *resolved);
                    if let Some(hit) = set.inline.and_then(|_| seen.sections.get(&key)) {
                        return *hit;
                    }
                    let (domain_hit, has_ip, others) = {
                        let data = set.data.read();
                        (domain.is_some_and(|name| data.match_domain(name)), data.has_ip_rules(), data.others())
                    };
                    if domain_hit || (has_ip && Self::addresses_of(target, *no_resolve, &mut *resolved).await.any(|ip| set.data.read().match_ip(ip))) {
                        return true;
                    }
                    // `no-resolve` on the set holds for every line: with "no addresses" already the
                    // answer, a GEOIP line or a set inside looks nothing up.
                    let mut unresolved = resolved.or(Some(Addresses::default()));
                    let resolved = if *no_resolve { &mut unresolved } else { resolved };
                    let mut hit = false;
                    for sub in others.iter() {
                        hit = self.eval(sub, target, ctx, &mut *resolved, seen).await;
                        if hit {
                            break;
                        }
                    }
                    if set.inline.is_some() {
                        seen.sections.insert(key, hit);
                    }
                    hit
                }
            }
        })
    }
}
