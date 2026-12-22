//! The routes the tunnel owns: checked against the system, and taken back when another program has them.

use super::*;

/// The tunnel routes enhanced mode installed, while it runs.
pub(super) struct OwnedRoutes {
    pub(super) tun: String,
    pub(super) v4: Vec<String>,
    pub(super) reclaim_cancelled: Arc<AtomicBool>,
}

pub(super) static ROUTE_RECLAIM: parking_lot::Mutex<()> = parking_lot::Mutex::new(());

pub(super) static OWNED_ROUTES: parking_lot::Mutex<Option<OwnedRoutes>> = parking_lot::Mutex::new(None);

/// One of enhanced mode's tunnel routes found pointing at another interface.
#[derive(Debug, Clone, PartialEq)]
pub struct RouteTakeover {
    pub net: String,
    /// Where it pointed: another program's tunnel, usually.
    pub interface: String,
    /// Whether it points at Sluice's tunnel again. Not when the other program's route is more
    /// specific than Sluice's (it wins whatever Sluice's own route says).
    pub restored: bool,
}

/// The utun of the running enhanced mode, if any.
pub fn own_tunnel() -> Option<String> {
    OWNED_ROUTES.lock().as_ref().map(|o| o.tun.clone())
}

/// An address inside `net` away from its edges, to ask the routing table which interface the
/// range uses now: the middle of the range plus one.
pub(super) fn route_probe(net: &str) -> Option<IpAddr> {
    let net: IpNet = net.parse().ok()?;
    let bits = if net.addr().is_ipv4() { 32 } else { 128 };
    let host_bits = bits - u32::from(net.prefix_len());
    let offset: u128 = if host_bits >= 2 { (1u128 << (host_bits - 1)) + 1 } else { 0 };
    Some(match net.network() {
        IpAddr::V4(a) => IpAddr::V4(std::net::Ipv4Addr::from(u32::from(a).wrapping_add(offset as u32))),
        IpAddr::V6(a) => IpAddr::V6(std::net::Ipv6Addr::from(u128::from(a).wrapping_add(offset))),
    })
}

pub(super) fn parse_route_interface(out: &str) -> Option<String> {
    out.lines().find_map(|l| l.trim().strip_prefix("interface:").map(|s| s.trim().to_string()))
}

/// Puts enhanced mode's tunnel routes back where another program moved them (another VPN
/// adding the same /1 routes over Sluice's), and lists what it found. Nothing outside
/// enhanced mode. The kill switch keeps traffic in meanwhile; this keeps Sluice working.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct RouteObservation {
    pub(super) interface: String,
    pub(super) blackhole: bool,
    pub(super) reject: bool,
}

impl RouteObservation {
    pub(super) fn matches(&self, tun: &str, blackhole: bool) -> bool {
        self.interface == tun && self.blackhole == blackhole && !self.reject
    }
}

pub(super) fn observe_route(output: &str) -> Option<RouteObservation> {
    let interface = parse_route_interface(output)?;
    let flags = output.lines().find_map(|line| line.trim().strip_prefix("flags:"))?;
    let has = |wanted: &str| flags.split(|c: char| !c.is_ascii_alphabetic()).any(|flag| flag == wanted);
    Some(RouteObservation { interface, blackhole: has("BLACKHOLE"), reject: has("REJECT") })
}

/// The route owner supplies expectations; this routine only compares, repairs and
/// confirms. A failed query is unknown, never successful evidence.
pub(super) fn audit_routes(tun: &str, nets: &[(String, bool)], cancelled: &AtomicBool, commands: &mut Run) -> (Vec<RouteTakeover>, usize, usize, usize) {
    // Stop may arrive while one external command is running. Every subsequent
    // query and mutation is refused, so cleanup waits at most that one command,
    // not a whole N-routes round. The existing tool runner bounds it to two seconds.
    let mut guarded = |program: &str, args: &[&str]| -> Result<String> {
        if cancelled.load(Ordering::Acquire) {
            bail!("route audit cancelled");
        }
        commands(program, args)
    };
    let run: &mut Run<'_> = &mut guarded;
    let mut found = Vec::new();
    let (mut failed, mut unknown, mut repaired) = (0, 0, 0);
    for (net, blackhole) in nets {
        if cancelled.load(Ordering::Acquire) {
            break;
        }
        let Some(probe) = route_probe(net) else {
            unknown += 1;
            continue;
        };
        let family = if probe.is_ipv6() { "-inet6" } else { "-inet" };
        let read = |run: &mut Run| run("route", &["-n", "get", family, &probe.to_string()]).ok().and_then(|out| observe_route(&out));
        let Some(before) = read(run) else {
            // An absent route may have no fallback to query. Reassert only the
            // exact already-owned route, without deleting unknown system state.
            let mut add = vec!["-n", "add", family, "-net", net.as_str(), "-interface", tun];
            if *blackhole {
                add.push("-blackhole");
            }
            let _ = run("route", &add);
            match read(run) {
                Some(after) if after.matches(tun, *blackhole) => repaired += 1,
                Some(_) => failed += 1,
                None => unknown += 1,
            }
            continue;
        };
        if before.matches(tun, *blackhole) {
            continue;
        }
        // Add first: `route change` can otherwise match the fallback default
        // when the exact route vanished, and mutate a route we never owned.
        let mut args = vec!["-n", "add", family, "-net", net.as_str(), "-interface", tun];
        if *blackhole {
            args.push("-blackhole");
        }
        if run("route", &args).is_err() {
            args[1] = "change";
            let _ = run("route", &args);
        }
        let restored = match read(run) {
            Some(after) => after.matches(tun, *blackhole),
            None => {
                unknown += 1;
                false
            }
        };
        if restored {
            repaired += 1;
        } else {
            failed += 1;
        }
        if before.interface != tun {
            found.push(RouteTakeover { net: net.clone(), interface: before.interface, restored });
        }
    }
    (found, failed, unknown, repaired)
}

pub fn reclaim_routes() -> Vec<RouteTakeover> {
    let _turn = ROUTE_RECLAIM.lock();
    // Keep the expected IPv6 mode fixed through confirmation. A concurrent
    // Held/Captured switch must not be repaired back to an obsolete snapshot.
    let ipv6 = IPV6.lock();
    let Some((tun, nets, cancelled)) = OWNED_ROUTES
        .lock()
        .as_ref()
        .map(|o| (o.tun.clone(), o.v4.iter().cloned().map(|n| (n, false)).chain(owned_ipv6(ipv6.as_ref())).collect::<Vec<_>>(), o.reclaim_cancelled.clone()))
    else {
        crate::capability::record_check("tunnel-routes", 0, 0, 0, 0);
        return Vec::new();
    };
    let (found, failed, unknown, repaired) = audit_routes(&tun, &nets, &cancelled, &mut sh);
    if cancelled.load(Ordering::Acquire) {
        return Vec::new();
    }
    crate::capability::record_check("tunnel-routes", nets.len(), failed, unknown, repaired);
    found
}
