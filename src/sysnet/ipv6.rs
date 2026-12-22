//! IPv6 while the tunnel is up: taken over, blocked or left alone, following the network in place.

use super::*;

/// The two halves of the IPv6 space: routed into the tunnel while the network has IPv6, held
/// back as blackholes on it while it has none.
pub const HELD_IPV6: [&str; 2] = ["::/1", "8000::/1"];

/// More specific than the normal halves: stay in place throughout a replacement or failure.
pub const IPV6_BARRIER: [&str; 4] = ["::/2", "4000::/2", "8000::/2", "c000::/2"];

/// What enhanced mode does with IPv6. It follows the physical network (`ipv6net`) for as long
/// as enhanced mode runs, both ways and in place: the Mac must never look more IPv6-capable
/// than the network it is on, or apps try IPv6, read the tunnel's refusals as "that server is
/// down" and keep cycling through IPv6 servers (WeChat images that never load).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ipv6Mode {
    /// The network has IPv6: routed into the tunnel, which holds a unique-local address.
    Captured,
    /// The network has none and `block-ipv6-bypass` is on: blackhole routes on the tunnel,
    /// which holds only a link-local address. Apps get "no route to host" at once, as on the
    /// network itself, and IPv6 that turns up later cannot leave around the tunnel before it
    /// is captured. Bound to the tunnel, the routes go with it even when the core and netops
    /// are killed. Measured in the test VM: EHOSTUNREACH in 0 ms for TCP and UDP, getaddrinfo
    /// IPv4 only.
    Held,
    /// The network has none and bypass blocking is off: nothing of Sluice's.
    Off,
}

impl Ipv6Mode {
    /// The mode for the network's settled reach. While a new IPv6 settles, the mode stays.
    /// IPv6 Sluice does not carry (none on the network, or `ipv6 = false`) is held back or left
    /// alone, never routed in to be refused.
    pub fn for_reach(current: Ipv6Mode, reach: crate::ipv6net::Reach, hold: bool, refuse: bool) -> Ipv6Mode {
        match reach {
            crate::ipv6net::Reach::Usable if !refuse => Ipv6Mode::Captured,
            crate::ipv6net::Reach::Settling if !refuse => current,
            _ if hold => Ipv6Mode::Held,
            _ => Ipv6Mode::Off,
        }
    }
    pub(super) fn name(self) -> &'static str {
        match self {
            Ipv6Mode::Captured => "captured",
            Ipv6Mode::Held => "held",
            Ipv6Mode::Off => "off",
        }
    }
}

/// Enhanced mode's IPv6: the mode and everything that mode put in place, to undo it.
pub(super) struct Ipv6Routes {
    pub(super) tun: String,
    pub(super) egress: String,
    pub(super) hold_when_absent: bool,
    pub(super) refuse: bool,
    pub(super) included: Vec<String>,
    pub(super) excluded: Vec<String>,
    pub(super) mode: Ipv6Mode,
    pub(super) tracker: crate::ipv6net::Tracker,
    /// The IPv6 router the captured routes went through.
    pub(super) gateway: Option<String>,
    pub(super) captured: Vec<String>,
    pub(super) excluded_added: Vec<String>,
    /// The egress interface whose scoped IPv6 default route we added (for Sluice's own IPv6).
    pub(super) scoped: Option<String>,
    pub(super) held: Vec<String>,
    pub(super) barrier: Vec<String>,
    pub(super) link_address: bool,
    pub(super) address: Option<&'static str>,
}

pub(super) static IPV6: parking_lot::Mutex<Option<Ipv6Routes>> = parking_lot::Mutex::new(None);

impl Ipv6Routes {
    pub(super) fn new(tun: &str, egress: &str, plan: &RoutePlan) -> Self {
        Ipv6Routes {
            tun: tun.to_string(),
            egress: egress.to_string(),
            hold_when_absent: plan.capture_ipv6,
            refuse: plan.refuse_ipv6,
            included: plan.included6.clone(),
            excluded: plan.excluded6.clone(),
            mode: Ipv6Mode::Off,
            tracker: Default::default(),
            gateway: None,
            captured: Vec::new(),
            excluded_added: Vec::new(),
            scoped: None,
            held: Vec::new(),
            barrier: Vec::new(),
            link_address: false,
            address: None,
        }
    }

    /// Takes in a reading of the physical network and moves to the mode it calls for. Returns
    /// the new mode when it changed (or the IPv6 router moved under a captured network).
    pub(super) fn follow(
        &mut self,
        physical: &crate::policy::PhysicalNetwork,
        usable: bool,
        now: std::time::Instant,
        run: &mut Run,
    ) -> Result<Option<Ipv6Mode>> {
        let on_egress = physical.interface == self.egress;
        let reach = self.tracker.observe(on_egress && usable, now);
        let target = Ipv6Mode::for_reach(self.mode, reach, self.hold_when_absent, self.refuse);
        let gateway = if on_egress { physical.router6.clone() } else { None };
        if target == self.mode
            && self.barrier.is_empty()
            && !(target == Ipv6Mode::Off && self.link_address)
            && (target != Ipv6Mode::Captured || gateway.is_none() || gateway == self.gateway)
        {
            return Ok(None);
        }
        if target != self.mode {
            info!(
                "IPv6 {} -> {}: the network on {} {}",
                self.mode.name(),
                target.name(),
                self.egress,
                if target == Ipv6Mode::Captured {
                    "has IPv6"
                } else if self.refuse && reach != crate::ipv6net::Reach::Absent {
                    "has IPv6, but the profile turns it off"
                } else {
                    "has no usable IPv6 (no router, or no address beyond link-local)"
                }
            );
        } else {
            info!("IPv6 router on {} is now {}", self.egress, gateway.as_deref().unwrap_or("-"));
        }
        self.enter(target, gateway, run)?;
        Ok(Some(target))
    }

    /// Change only under a complete barrier. If any operation fails, keep the barrier and
    /// the unfinished ownership records: the next maintenance round retries safely.
    pub(super) fn enter(&mut self, mode: Ipv6Mode, gateway: Option<String>, run: &mut Run) -> Result<()> {
        let result = (|| -> Result<()> {
            let unfinished_off = mode == Ipv6Mode::Off
                && (!self.captured.is_empty() || !self.held.is_empty() || !self.excluded_added.is_empty() || self.scoped.is_some() || self.address.is_some());
            let same = !unfinished_off && mode == self.mode && (mode != Ipv6Mode::Captured || gateway == self.gateway);
            if !same {
                if mode != Ipv6Mode::Off {
                    if !self.link_address {
                        run("ifconfig", &[&self.tun, "inet6", TUN_LINK6, "prefixlen", "64"])?;
                        self.link_address = true;
                    }
                    for net in IPV6_BARRIER {
                        if !self.barrier.iter().any(|n| n == net) {
                            run("route", &["-n", "add", "-inet6", "-net", net, "-interface", &self.tun, "-blackhole"])?;
                            self.barrier.push(net.to_string());
                        }
                    }
                }
                self.mode = Ipv6Mode::Off;
                self.clear_mode(run)?;
                match mode {
                    Ipv6Mode::Captured => {
                        let gateway = gateway.as_ref().ok_or_else(|| anyhow!("IPv6 is usable but has no router"))?;
                        run("ifconfig", &[&self.tun, "inet6", TUN_ADDR6, "prefixlen", "64"])?;
                        self.address = Some(TUN_ADDR6);
                        if scoped_default6(&self.egress, gateway, &mut *run)? == ScopedRouteChange::Added {
                            self.scoped = Some(self.egress.clone());
                        }
                        for net in HELD_IPV6.iter().map(|n| n.to_string()).chain(self.included.clone()) {
                            run("route", &["-n", "add", "-inet6", "-net", &net, "-interface", &self.tun])?;
                            self.captured.push(net);
                        }
                        for net in self.excluded.clone() {
                            run("route", &["-n", "add", "-inet6", "-net", &net, gateway])?;
                            self.excluded_added.push(net);
                        }
                    }
                    Ipv6Mode::Held => {
                        for net in HELD_IPV6 {
                            run("route", &["-n", "add", "-inet6", "-net", net, "-interface", &self.tun, "-blackhole"])?;
                            self.held.push(net.to_string());
                        }
                    }
                    Ipv6Mode::Off => {}
                }
                self.mode = mode;
                self.gateway = if mode == Ipv6Mode::Captured { gateway } else { None };
            }
            while let Some(net) = self.barrier.last() {
                run("route", &["-n", "delete", "-inet6", "-net", net, "-interface", &self.tun])?;
                self.barrier.pop();
            }
            if mode == Ipv6Mode::Off && self.link_address {
                run("ifconfig", &[&self.tun, "inet6", TUN_LINK6, "delete"])?;
                self.link_address = false;
            }
            Ok(())
        })();
        match result {
            Ok(()) => {
                crate::capability::set(
                    "ipv6",
                    mode.name(),
                    match mode {
                        Ipv6Mode::Captured => format!("{} via {}", self.egress, self.gateway.as_deref().unwrap_or("-")),
                        Ipv6Mode::Held if self.refuse => "the profile turns IPv6 off; held back so apps use IPv4".to_string(),
                        Ipv6Mode::Held => format!("{} has no usable IPv6; held back so apps use IPv4", self.egress),
                        Ipv6Mode::Off => format!("{} has no usable IPv6", self.egress),
                    },
                );
                Ok(())
            }
            Err(error) => {
                crate::capability::set("ipv6", "error", format!("IPv6 replacement failed; existing protection retained: {error:#}"));
                Err(error.context(format!("IPv6 {}", mode.name())))
            }
        }
    }

    /// Unlike shutdown, a replacement must retain every failed deletion for the next retry.
    pub(super) fn clear_mode(&mut self, run: &mut Run) -> Result<()> {
        for routes in [&mut self.captured, &mut self.held] {
            while let Some(net) = routes.last() {
                run("route", &["-n", "delete", "-inet6", "-net", net, "-interface", &self.tun])?;
                routes.pop();
            }
        }
        while let Some(net) = self.excluded_added.last() {
            run("route", &["-n", "delete", "-inet6", "-net", net])?;
            self.excluded_added.pop();
        }
        if let Some(iface) = &self.scoped {
            run("route", &["-n", "delete", "-inet6", "-ifscope", iface, "-net", "default"])?;
            self.scoped = None;
        }
        if let Some(address) = self.address {
            run("ifconfig", &[&self.tun, "inet6", address, "delete"])?;
            self.address = None;
        }
        Ok(())
    }

    /// The `route` arguments that remove every route the current mode added.
    pub(super) fn route_deletes(&mut self) -> Vec<Vec<String>> {
        let mut commands = Vec::new();
        let own = |net: String, tun: &str| vec!["-n".into(), "delete".into(), "-inet6".into(), "-net".into(), net, "-interface".into(), tun.to_string()];
        for net in self.captured.drain(..).chain(self.held.drain(..)).chain(self.barrier.drain(..)) {
            commands.push(own(net, &self.tun));
        }
        for net in self.excluded_added.drain(..) {
            commands.push(vec!["-n".into(), "delete".into(), "-inet6".into(), "-net".into(), net]);
        }
        if let Some(iface) = self.scoped.take() {
            commands.push(vec!["-n".into(), "delete".into(), "-inet6".into(), "-ifscope".into(), iface, "-net".into(), "default".into()]);
        }
        commands
    }
}

/// Puts enhanced mode's IPv6 in the mode the network calls for now (the first reading counts at
/// once), then keeps it there (`reconcile_ipv6`).
pub(super) fn start_ipv6(tun: &str, egress: &str, plan: &RoutePlan) -> Result<()> {
    let mut state = Ipv6Routes::new(tun, egress, plan);
    let physical = crate::policy::physical_network();
    let usable = crate::ipv6net::usable(&physical);
    let mut run = |program: &str, args: &[&str]| -> Result<String> {
        check_startup()?;
        sh(program, args)
    };
    let outcome = state.follow(&physical, usable, std::time::Instant::now(), &mut run);
    if outcome.is_ok() && state.mode == Ipv6Mode::Off {
        crate::capability::set("ipv6", "off", format!("{egress} has no usable IPv6"));
    }
    // Keep what was done even on a failure: `SystemGuard`'s drop undoes it.
    *IPV6.lock() = Some(state);
    outcome.map(|_| ())
}

/// Moves enhanced mode's IPv6 to what the physical network calls for now. Called after every
/// network change and every few seconds (`health`), so a network that gains or loses IPv6 is
/// followed within seconds, in place. Nothing outside enhanced mode.
pub fn reconcile_ipv6() -> Option<Ipv6Mode> {
    if IPV6.lock().is_none() {
        return None;
    }
    let physical = crate::policy::physical_network();
    let usable = crate::ipv6net::usable(&physical);
    let mut guard = IPV6.lock();
    let state = guard.as_mut()?;
    match state.follow(&physical, usable, std::time::Instant::now(), &mut sh) {
        Ok(changed) => changed,
        Err(error) => {
            warn!("could not follow the network's IPv6: {error:#}");
            None
        }
    }
}

/// A reloaded profile's IPv6 settings (`block-ipv6-bypass`, `ipv6 = false`). Stored only: the
/// next `reconcile_ipv6` (every two seconds) moves IPv6 to what they now call for, so a change
/// takes effect while enhanced mode runs, never by a restart.
pub fn set_ipv6_policy(hold_when_absent: bool, refuse: bool) {
    if let Some(state) = IPV6.lock().as_mut() {
        if (state.hold_when_absent, state.refuse) != (hold_when_absent, refuse) {
            info!("IPv6 settings changed: hold back when not carried {hold_when_absent}, profile turns IPv6 off {refuse}");
            state.hold_when_absent = hold_when_absent;
            state.refuse = refuse;
        }
    }
}

/// The IPv6 routes enhanced mode has routed into its tunnel now (for `reclaim_routes`).
pub(super) fn owned_ipv6(state: Option<&Ipv6Routes>) -> Vec<(String, bool)> {
    state
        .map(|s| s.captured.iter().cloned().map(|net| (net, false)).chain(s.held.iter().chain(&s.barrier).cloned().map(|net| (net, true))).collect())
        .unwrap_or_default()
}
