//! DNS servers of the current network: DHCP's, followed as the network changes.

use super::*;

/// Checks the network enhanced mode pinned against the current one, and re-points the scoped
/// default route at the new gateway when only the gateway moved. None outside enhanced mode.
/// The fake-IP range (network, mask) while Sluice's own DNS upstream follows the network's
/// DHCP-provided servers. Set only when, at startup, the system's servers were exactly those
/// (no `dns-server`, no manual DNS, no VPN-pushed DNS): a manual choice is never replaced.
pub(super) static FOLLOWED_DNS: parking_lot::Mutex<Option<(u32, u32)>> = parking_lot::Mutex::new(None);

/// The DNS servers `ipconfig getpacket` shows for the interface's DHCP lease, in order.
pub(crate) fn parse_dhcp_dns(packet: &str) -> Vec<IpAddr> {
    packet
        .lines()
        .find_map(|line| {
            let (key, value) = line.split_once(':')?;
            (key.trim_start().starts_with("domain_name_server"))
                .then(|| value.trim().trim_start_matches('{').trim_end_matches('}').split(',').filter_map(|ip| ip.trim().parse().ok()).collect())
        })
        .unwrap_or_default()
}

/// The interface's DHCP DNS servers (port 53). Readable while Sluice has replaced the
/// system's DNS with its own fake DNS, which hides them from the dynamic store.
pub fn dhcp_dns(iface: &str) -> Vec<SocketAddr> {
    sh("ipconfig", &["getpacket", iface])
        .map(|t| parse_dhcp_dns(&t))
        .unwrap_or_default()
        .into_iter()
        .filter(|ip| !ip.is_loopback())
        .map(|ip| SocketAddr::new(ip, 53))
        .collect()
}

/// Whether the upstream chosen at startup is the network's own DHCP DNS (same servers, any order).
pub(crate) fn same_servers(a: &[SocketAddr], b: &[SocketAddr]) -> bool {
    !a.is_empty() && a.len() == b.len() && a.iter().all(|s| b.contains(s))
}

/// Called once enhanced mode picked its upstream from the system (no `dns-server`): from then
/// on a same-interface network change (another Wi-Fi, a new DHCP lease) re-reads it.
pub fn follow_dhcp_dns(iface: &str, upstream: &[SocketAddr], net: std::net::Ipv4Addr, prefix: u8) {
    let follows = same_servers(upstream, &dhcp_dns(iface));
    let mask = if prefix == 0 { 0 } else { u32::MAX << (32 - prefix as u32) };
    *FOLLOWED_DNS.lock() = follows.then_some((u32::from(net) & mask, mask));
    if follows {
        info!("upstream DNS follows the DHCP servers of {iface}");
    }
    crate::capability::set(
        "dns-upstream",
        if follows { "follows-dhcp" } else { "fixed" },
        format!("{iface}: {}", upstream.iter().map(|a| a.ip().to_string()).collect::<Vec<_>>().join(", ")),
    );
}

/// The servers to use after a same-interface change: the dynamic store's (when it is not our
/// fake DNS), else the new DHCP lease's. None keeps the current ones.
pub(crate) fn followed_dns(store: &[IpAddr], dhcp: &[SocketAddr], fake: (u32, u32)) -> Option<Vec<SocketAddr>> {
    let ours = |ip: &IpAddr| matches!(ip, IpAddr::V4(v4) if u32::from(*v4) & fake.1 == fake.0);
    let mut servers: Vec<SocketAddr> = Vec::new();
    for ip in store.iter().filter(|ip| !ours(ip) && !ip.is_loopback()) {
        let addr = SocketAddr::new(*ip, 53);
        if !servers.contains(&addr) {
            servers.push(addr);
        }
    }
    if servers.is_empty() {
        servers = dhcp.to_vec();
    }
    (!servers.is_empty()).then_some(servers)
}

pub(super) fn refresh_followed_dns(iface: &str, store: &[IpAddr]) {
    let Some(fake) = *FOLLOWED_DNS.lock() else { return };
    let Some(servers) = followed_dns(store, &dhcp_dns(iface), fake) else { return };
    if servers != crate::util::egress_dns() {
        info!("network changed on {iface}: upstream DNS now {servers:?}");
        crate::capability::set(
            "dns-upstream",
            "follows-dhcp",
            format!("{iface}: {}", servers.iter().map(|a| a.ip().to_string()).collect::<Vec<_>>().join(", ")),
        );
        crate::util::set_egress_dns(servers);
        crate::dns::flush_cache();
    }
}
