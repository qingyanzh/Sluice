//! Where a client's connection really goes: the one place that turns the destination a
//! client gave (an address, maybe one of Sluice's own fake addresses, plus the name its TLS,
//! HTTP or QUIC hello carried) into the target the rules, the egress guard, MITM and the
//! outbounds work with.
//!
//! Every entry point uses it: the TUN (TCP, UDP, ICMP), the HTTP and SOCKS5 listeners (TCP and
//! UDP), the system extension, and `decide_with`/`dispatch_with`/`route_udp_decision_with`
//! apply it again, so a caller that forgets cannot route a fake address. The last line is
//! [`Router::refuse_fake_dial`]: nothing is ever sent to one of Sluice's fake addresses.
//!
//! The rules (the same for every entry point):
//! 1. One of the running enhanced mode's fake addresses stands for the name it was handed
//!    out for. If the table no longer has it (an answer cached from before), the name the
//!    client sent in its hello is used; with no name the connection is refused, so the app
//!    asks DNS again instead of waiting on an address that leads nowhere.
//! 2. A real address whose hello names something the egress guard covers, or a host MITM
//!    decrypts, goes to that name (resolved through the node, as the guard requires).
//! 3. Anything else goes where the client asked.

use anyhow::{bail, Result};

use super::Router;
use crate::util::{Host, Target};

impl Router {
    /// The target for a client's destination `raw`, given the name its hello carried.
    pub fn destination(&self, raw: &Target, sniffed: Option<&str>) -> Result<Target> {
        let sniffed = sniffed.map(|name| name.trim_end_matches('.')).filter(|name| is_domain(name));
        let Host::Ip(ip) = &raw.host else { return Ok(raw.clone()) };
        if let Some(pool) = crate::fakeip::current().filter(|pool| pool.contains_ip(ip)) {
            let std::net::IpAddr::V4(v4) = ip.to_canonical() else { unreachable!("the pool holds IPv4 only") };
            if let Some(name) = pool.lookup(v4) {
                return Ok(Target::new(&name, raw.port));
            }
            if let Some(name) = sniffed {
                pool.stats().stale_named.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                log::debug!("{raw}: fake address not in the table any more; going by the name it sent, {name}");
                return Ok(Target::new(name, raw.port));
            }
            pool.stats().stale_refused.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            bail!("{raw} is one of Sluice's fake addresses that it no longer knows (an answer cached from before) and the client sent no name; refused so the app asks DNS again");
        }
        if let Some(name) = sniffed {
            if self.guard.names_guarded(name) || self.mitm().is_some_and(|m| m.matches(name, raw.port)) {
                return Ok(Target::new(name, raw.port));
            }
        }
        Ok(raw.clone())
    }

    /// Whether `raw` is a fake address the table no longer has: an entry point must read the
    /// client's first bytes for its name before it can be routed at all.
    pub fn needs_name(&self, raw: &Target) -> bool {
        let Host::Ip(ip) = &raw.host else { return false };
        crate::fakeip::current().is_some_and(|pool| match ip.to_canonical() {
            std::net::IpAddr::V4(v4) => pool.contains(v4) && pool.lookup(v4).is_none(),
            std::net::IpAddr::V6(_) => false,
        })
    }

    /// The last check before anything is sent: never to one of the running enhanced mode's
    /// fake addresses. Reaching it means an entry point skipped [`destination`](Self::destination).
    pub(crate) fn refuse_fake_dial(&self, outbound: &str, target: &Target) -> Result<()> {
        let Host::Ip(ip) = &target.host else { return Ok(()) };
        let Some(pool) = crate::fakeip::current().filter(|pool| pool.contains_ip(ip)) else { return Ok(()) };
        pool.stats().dial_refused.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        log::warn!("refused to send {target} through {outbound}: it is one of Sluice's own fake addresses, which leads nowhere outside this Mac");
        bail!("{target} is one of Sluice's fake addresses")
    }
}

/// A name a hello can carry: letters, digits, `-`, `_`, `.`, not an address.
fn is_domain(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 253
        && name.parse::<std::net::IpAddr>().is_err()
        && name.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::*;

    fn router(extra: &str) -> Router {
        Router::new(&crate::config::Config::parse(&format!("[Rule]\nFINAL,DIRECT\n{extra}")).unwrap()).unwrap()
    }

    #[test]
    fn every_kind_of_destination_resolves_by_the_same_rules() {
        let r = router("[Egress Guard]\ngemini = domains=gemini.google.com, companions=accounts.google.com, expect-ip=203.0.113.0/28\n");
        let pool = Arc::new(crate::fakeip::Pool::new("198.18.0.0".parse().unwrap(), 15));
        let _installed = crate::fakeip::install(pool.clone());
        let known = pool.alloc("gemini.google.com");
        let go = |raw: &str, sniffed: Option<&str>| r.destination(&Target::parse_authority(raw, 443).unwrap(), sniffed).map(|t| t.to_string());
        // 1. A fake address: the name it stands for, whatever the hello says.
        assert_eq!(go(&format!("{known}:443"), None).unwrap(), "gemini.google.com:443");
        assert_eq!(go(&format!("{known}:443"), Some("other.example")).unwrap(), "gemini.google.com:443");
        assert_eq!(go(&format!("[::ffff:{known}]:443"), None).unwrap(), "gemini.google.com:443", "IPv4-mapped too");
        // ...one the table lost: the hello's name, else refused.
        assert!(r.needs_name(&Target::new("198.18.0.200", 443)));
        assert_eq!(go("198.18.0.200:443", Some("accounts.google.com.")).unwrap(), "accounts.google.com:443");
        let refused = go("198.18.0.200:443", None).unwrap_err().to_string();
        assert!(refused.contains("fake addresses"), "{refused}");
        assert_eq!(go("198.18.0.200:443", Some("203.0.113.9")).unwrap_err().to_string(), refused, "an address in the hello is no name");
        assert_eq!(pool.stats().stale_named.load(std::sync::atomic::Ordering::Relaxed), 1);
        assert_eq!(pool.stats().stale_refused.load(std::sync::atomic::Ordering::Relaxed), 2);
        // 2. A real address: the name only when the guard covers it.
        assert_eq!(go("203.0.113.9:443", Some("gemini.google.com")).unwrap(), "gemini.google.com:443");
        assert_eq!(go("203.0.113.9:443", Some("accounts.google.com")).unwrap(), "accounts.google.com:443", "companions too");
        assert_eq!(go("203.0.113.9:443", Some("unrelated.example")).unwrap(), "203.0.113.9:443");
        // 3. A name goes where it was going.
        assert_eq!(go("chatgpt.com:443", Some("gemini.google.com")).unwrap(), "chatgpt.com:443");
        assert!(!r.needs_name(&Target::new("203.0.113.9", 443)) && !r.needs_name(&Target::new(&known.to_string(), 443)));
    }

    /// With no enhanced mode running the range may be another app's TUN: its addresses pass.
    #[test]
    fn without_enhanced_mode_the_range_is_left_alone() {
        let r = router("");
        assert!(crate::fakeip::current().is_none());
        assert_eq!(r.destination(&Target::new("198.18.0.200", 443), None).unwrap().to_string(), "198.18.0.200:443");
        assert!(!r.needs_name(&Target::new("198.18.0.200", 443)));
        assert!(r.refuse_fake_dial("DIRECT", &Target::new("198.18.0.200", 443)).is_ok());
    }

    /// Whatever slipped past, nothing is sent to a fake address: not through `dispatch_with`,
    /// not through `connect`, not over UDP.
    #[tokio::test]
    async fn nothing_is_ever_sent_to_a_fake_address() {
        let r = Arc::new(router("[Proxy]\nNode = socks5, 127.0.0.1, 9\n"));
        r.set_network_environment(Default::default());
        let pool = Arc::new(crate::fakeip::Pool::new("198.18.0.0".parse().unwrap(), 15));
        let _installed = crate::fakeip::install(pool.clone());
        let fake = Target::new("198.18.0.77", 443);
        let ctx = crate::rule::ConnInfo::default();
        assert!(r.dispatch_with(&fake, &ctx).await.is_err(), "refused by the gate at the router's door");
        for outbound in ["DIRECT", "Node"] {
            let error = r.connect(outbound, &fake).await.err().map(|e| format!("{e:#}")).unwrap();
            assert!(error.contains("fake addresses"), "{outbound}: {error}");
            let error = r.open_udp(outbound, &fake).await.err().map(|e| format!("{e:#}")).unwrap();
            assert!(error.contains("fake addresses"), "{outbound} UDP: {error}");
        }
        assert_eq!(pool.stats().dial_refused.load(std::sync::atomic::Ordering::Relaxed), 4);
        // A known one is routed by its name instead, never dialled as the address.
        let known = pool.alloc("example.com");
        let d = r.decide_with(&Target::new(&known.to_string(), 443), &ctx).await.unwrap();
        assert_eq!(d.outbound, "DIRECT");
    }

    /// The egress guard judges a fake address by its name at every door of the router, so a
    /// guarded service reached through one is held to its exit like the name itself.
    #[tokio::test]
    async fn the_guard_sees_the_name_behind_a_fake_address() {
        let r = router("[Egress Guard]\nchatgpt = domains=chatgpt.com, expect-ip=203.0.113.0/28\n");
        r.set_network_environment(Default::default());
        let pool = Arc::new(crate::fakeip::Pool::new("198.18.0.0".parse().unwrap(), 15));
        let _installed = crate::fakeip::install(pool.clone());
        let fake = Target::new(&pool.alloc("api.chatgpt.com").to_string(), 443);
        let ctx = crate::rule::ConnInfo::default();
        let by_name = r.decide_with(&Target::new("api.chatgpt.com", 443), &ctx).await.unwrap();
        let by_fake = r.decide_with(&fake, &ctx).await.unwrap();
        assert_eq!((by_fake.rule.as_str(), by_fake.outbound.as_str(), by_fake.guard), (by_name.rule.as_str(), by_name.outbound.as_str(), by_name.guard));
        assert_eq!(by_fake.rule, "GUARD,chatgpt", "the rules send it DIRECT; the guard refuses that");
        let udp = r.route_udp_decision_with(&fake, &crate::rule::ConnInfo::new(crate::rule::Proto::Quic, None, None, 443)).await.unwrap();
        assert!(udp.is_none(), "over UDP too");
    }
}
