//! Whether the physical network carries IPv6: the one answer enhanced mode's tunnel, the
//! system extension, Sluice's own connections and the network state all go by.
//!
//! Apps decide to use IPv6 from the addresses this Mac holds (WeChat even resolves its servers
//! through its own HTTP DNS, so no DNS answer of Sluice's can steer it). So Sluice must never
//! make the Mac look more IPv6-capable than the network it is on: a tunnel with an IPv6
//! address of its own on a network without IPv6 makes every app try IPv6, and the refusals it
//! gets read as "that server is down", so the app cycles through its IPv6 servers instead of
//! falling back to IPv4 (WeChat images that never load).
//!
//! Each part used to judge this for itself, by different signs: enhanced mode by whether an
//! IPv6 default route existed when it started (a router that advertises a route but hands out
//! no prefix has one), the direct connections by the interface's addresses, and only the change
//! from "none" to "some" was ever acted on. Here the answer has one definition (`usable`):
//! the physical interface has an IPv6 router **and** an address beyond link-local. `Tracker`
//! turns the readings into a settled answer: losing IPv6 counts at once, gaining it only after
//! it has held for `SETTLE`, so an address that comes and goes does not flip the tunnel back
//! and forth. `the_ipv6_answer_has_one_source` (below) keeps other code from
//! judging IPv6 by a router alone again.

use std::net::Ipv6Addr;
use std::num::NonZeroU32;
use std::time::{Duration, Instant};

use crate::policy::PhysicalNetwork;

/// How long a network must have kept usable IPv6 before it counts: long enough for an address
/// that is still being checked for duplicates, or a router flapping its advertisements, to
/// settle; short enough that a network that really has IPv6 gets it captured within moments.
pub const SETTLE: Duration = Duration::from_secs(10);

/// The physical network's IPv6 as apps would find it without Sluice.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reach {
    /// No IPv6 router, or no address beyond link-local: apps get "no route to host".
    Absent,
    /// Usable now, but not yet for `SETTLE`: whatever was decided before stays.
    Settling,
    /// Usable, and has been for `SETTLE`.
    Usable,
}

/// The settled answer over successive readings.
#[derive(Clone, Debug, Default)]
pub struct Tracker {
    /// Since when the readings have said "usable".
    since: Option<Instant>,
    started: bool,
}

impl Tracker {
    /// Records a reading. The first one counts at once: when enhanced mode starts there is no
    /// earlier decision to hold on to.
    pub fn observe(&mut self, usable: bool, now: Instant) -> Reach {
        let first = !std::mem::replace(&mut self.started, true);
        if !usable {
            self.since = None;
            return Reach::Absent;
        }
        let since = *self.since.get_or_insert(if first { now.checked_sub(SETTLE).unwrap_or(now) } else { now });
        if now.duration_since(since) >= SETTLE || first {
            Reach::Usable
        } else {
            Reach::Settling
        }
    }
}

/// Whether the physical network carries IPv6 now (unsettled; see `Tracker`).
pub fn usable(network: &PhysicalNetwork) -> bool {
    usable_with(network, |interface| crate::sysnet::if_index(interface).map(addresses))
}

/// `usable` with the interface's addresses supplied (`None`: no such interface).
pub fn usable_with(network: &PhysicalNetwork, addresses_of: impl FnOnce(&str) -> Option<Vec<Ipv6Addr>>) -> bool {
    if network.interface.is_empty() || network.router6.is_none() {
        return false;
    }
    addresses_of(&network.interface).is_some_and(|list| list.iter().any(needs_routable_source))
}

/// The settled reach of the physical network for this process, for the system extension,
/// which has no enhanced-mode state of its own in the core (`tunnel_ffi::sluice_ipv6_reach`).
pub fn settled_now() -> Reach {
    static TRACKER: parking_lot::Mutex<Tracker> = parking_lot::Mutex::new(Tracker { since: None, started: false });
    let usable = usable(&crate::policy::physical_network());
    TRACKER.lock().observe(usable, Instant::now())
}

/// A destination only a global or unique-local source can reach (not link-local, loopback or
/// an IPv4-mapped address, which leaves as IPv4). Also what counts as a usable address.
pub(crate) fn needs_routable_source(ip: &Ipv6Addr) -> bool {
    !(ip.is_loopback() || ip.is_unspecified() || ip.is_unicast_link_local() || ip.is_multicast() || ip.to_ipv4_mapped().is_some())
}

/// Whether the interface holds an IPv6 address beyond link-local (global or unique-local),
/// rechecked every two seconds so an address that arrives later is used at once. An interface
/// that cannot be read counts as having one, so Sluice's own connections are tried as before.
pub(crate) fn interface_has_address(index: NonZeroU32) -> bool {
    use std::collections::HashMap;
    static SEEN: parking_lot::Mutex<Option<HashMap<u32, (Instant, bool)>>> = parking_lot::Mutex::new(None);
    let mut seen = SEEN.lock();
    let cache = seen.get_or_insert_with(HashMap::new);
    if let Some((at, routable)) = cache.get(&index.get()) {
        if at.elapsed() < Duration::from_secs(2) {
            return *routable;
        }
    }
    let routable = addresses(index).iter().any(needs_routable_source);
    cache.insert(index.get(), (Instant::now(), routable));
    routable
}

/// The IPv6 addresses the interface holds. When the interface can't be read the answer is
/// "unknown", reported as a routable address.
fn addresses(index: NonZeroU32) -> Vec<Ipv6Addr> {
    let mut out = Vec::new();
    let mut found = false;
    unsafe {
        let mut list: *mut libc::ifaddrs = std::ptr::null_mut();
        if libc::getifaddrs(&mut list) != 0 {
            return vec![Ipv6Addr::from(1u128 << 125)];
        }
        let mut cursor = list;
        while !cursor.is_null() {
            let entry = &*cursor;
            cursor = entry.ifa_next;
            if libc::if_nametoindex(entry.ifa_name) != index.get() {
                continue;
            }
            found = true;
            if entry.ifa_addr.is_null() || i32::from((*entry.ifa_addr).sa_family) != libc::AF_INET6 {
                continue;
            }
            let sin6 = &*(entry.ifa_addr as *const libc::sockaddr_in6);
            out.push(Ipv6Addr::from(sin6.sin6_addr.s6_addr));
        }
        libc::freeifaddrs(list);
    }
    if !found {
        out.push(Ipv6Addr::from(1u128 << 125));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn network(router6: Option<&str>) -> PhysicalNetwork {
        PhysicalNetwork { interface: "en0".into(), router: Some("10.152.0.1".parse().unwrap()), router6: router6.map(String::from), dns: Vec::new() }
    }
    fn ips(list: &[&str]) -> Option<Vec<Ipv6Addr>> {
        Some(list.iter().map(|ip| ip.parse().unwrap()).collect())
    }

    #[test]
    fn only_global_and_unique_local_ipv6_need_a_routable_source() {
        for (ip, needs) in
            [("2409:8c20:6ed1:121:3e::1c", true), ("fd00::1", true), ("fe80::1", false), ("::1", false), ("::ffff:1.2.3.4", false), ("ff02::1", false)]
        {
            assert_eq!(needs_routable_source(&ip.parse().unwrap()), needs, "{ip}");
        }
    }

    /// The networks met so far. The second is the one WeChat failed on: a router that
    /// advertises an IPv6 default route but hands out no prefix, so the Mac has a route and only
    /// a link-local address. Without Sluice apps there get "no route to host" at once.
    #[test]
    fn usable_ipv6_needs_a_router_and_an_address_beyond_link_local() {
        let global = &["fe80::8f9:2cd5:ff73:8068", "2409:8a00:1:2::5"];
        assert!(usable_with(&network(Some("fe80::434:cfff:fe2f:2964%en0")), |_| ips(global)), "router and a global address");
        assert!(!usable_with(&network(Some("fe80::434:cfff:fe2f:2964%en0")), |_| ips(&["fe80::8f9:2cd5:ff73:8068"])), "router advertisement without a prefix");
        assert!(!usable_with(&network(None), |_| ips(global)), "an address but no router");
        assert!(!usable_with(&network(None), |_| ips(&[])), "no IPv6 at all");
        assert!(usable_with(&network(Some("fe80::1%en0")), |_| ips(&["fd12:3456::9"])), "unique-local counts, as it does for apps");
        assert!(!usable_with(&network(Some("fe80::1%en0")), |_| None), "the interface is gone");
        let none = PhysicalNetwork { interface: String::new(), ..network(Some("fe80::1")) };
        assert!(!usable_with(&none, |_| ips(global)), "no physical interface");
    }

    /// Losing IPv6 counts at once; gaining it only after `SETTLE` of unbroken readings; the
    /// first reading counts at once.
    #[test]
    fn the_tracker_drops_ipv6_at_once_and_takes_it_only_once_it_holds() {
        let t0 = Instant::now();
        let at = |s: u64| t0 + Duration::from_secs(s);
        let mut tracker = Tracker::default();
        assert_eq!(tracker.observe(true, at(0)), Reach::Usable, "the first reading decides at once");
        assert_eq!(tracker.observe(false, at(2)), Reach::Absent, "lost: at once");
        assert_eq!(tracker.observe(true, at(4)), Reach::Settling);
        assert_eq!(tracker.observe(true, at(10)), Reach::Settling);
        assert_eq!(tracker.observe(false, at(12)), Reach::Absent, "a flap restarts the wait");
        assert_eq!(tracker.observe(true, at(14)), Reach::Settling);
        assert_eq!(tracker.observe(true, at(14 + SETTLE.as_secs())), Reach::Usable);
        assert_eq!(tracker.observe(true, at(60)), Reach::Usable);
        let mut fresh = Tracker::default();
        assert_eq!(fresh.observe(false, at(0)), Reach::Absent);
        assert_eq!(fresh.observe(true, at(1)), Reach::Settling, "after the first reading, gaining IPv6 waits");
    }

    /// Whether IPv6 is usable is judged here and nowhere else: no other source reads the IPv6
    /// router alone as "the network has IPv6" or keeps its own copy of the address check.
    #[test]
    fn the_ipv6_answer_has_one_source() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let mut offenders = Vec::new();
        let mut stack = vec![root.clone()];
        while let Some(dir) = stack.pop() {
            for entry in std::fs::read_dir(&dir).unwrap().flatten() {
                let path = entry.path();
                if path.is_dir() {
                    stack.push(path);
                    continue;
                }
                if path.extension().is_none_or(|e| e != "rs") || path.ends_with("ipv6net.rs") {
                    continue;
                }
                let text = std::fs::read_to_string(&path).unwrap();
                for (number, line) in text.lines().enumerate() {
                    let code = line.split("//").next().unwrap_or("");
                    let judged = [
                        "router6.is_some()",
                        "router6.is_none()",
                        "default_gateway6().is_some()",
                        "fn has_routable_ipv6",
                        "fn interface_ipv6",
                        "fn needs_routable_source",
                    ]
                    .iter()
                    .any(|p| code.contains(p));
                    if judged {
                        offenders.push(format!("{}:{}: {}", path.strip_prefix(&root).unwrap().display(), number + 1, line.trim()));
                    }
                }
            }
        }
        assert!(offenders.is_empty(), "judge IPv6 with ipv6net::usable / Tracker instead:\n{}", offenders.join("\n"));
    }
}
