//! Egress guard decisions in the router: which nodes a guard allows, watching and rerouting.
use super::*;

impl Router {
    pub fn guard(&self) -> &crate::guard::Guard {
        &self.guard
    }

    /// Whether `name` is a proxy node (not a group, DIRECT or REJECT).
    pub fn is_proxy(&self, name: &str) -> bool {
        !matches!(self.outbounds.get(name), None | Some(Outbound::Direct | Outbound::BoundDirect(_) | Outbound::Reject))
    }

    /// Each guard's policy must exist and reach only proxy nodes: a guard never sends direct.
    pub(super) fn validate_guards(&self) -> Result<()> {
        let known = |name: &str| self.outbounds.contains_key(name) || self.group(name).is_some();
        for def in &self.guard.config.defs {
            // Watch mode never routes by its policy (it is only checked ahead), so DIRECT in it is harmless.
            if !def.policy.is_empty() && !known(&def.policy) {
                bail!("egress guard {:?} refers to unknown policy {:?}", def.name, def.policy);
            }
            if !def.route {
                continue;
            }
            let mut usable = false;
            for entry in &def.nodes {
                if !known(entry) {
                    bail!("egress guard {:?} refers to unknown node or group {entry:?}", def.name);
                }
                let leaves = self.guard_policy_nodes(entry);
                if let Some(direct) = leaves.iter().find(|n| matches!(self.outbounds.get(*n), Some(Outbound::Direct | Outbound::BoundDirect(_)))) {
                    bail!("egress guard {:?}: {entry:?} can reach {direct:?}, which connects directly; use proxy nodes only", def.name);
                }
                usable |= leaves.iter().any(|n| !matches!(self.outbounds.get(n), Some(Outbound::Reject)));
            }
            if !usable {
                bail!("egress guard {:?}: has no proxy node among its exit nodes", def.name);
            }
        }
        Ok(())
    }

    /// Every node `policy` can lead to, in option order.
    /// Every node a guard can send traffic through: its fixed exit nodes in route mode, the
    /// nodes of its policy otherwise (the same list `/v1/guard` shows).
    pub fn guard_def_nodes(&self, index: usize) -> Vec<String> {
        let Some(def) = self.guard.config.defs.get(index) else { return Vec::new() };
        let sources: Vec<&String> = if def.route { def.nodes.iter().collect() } else { (!def.policy.is_empty()).then_some(&def.policy).into_iter().collect() };
        let mut out: Vec<String> = Vec::new();
        for source in sources {
            for node in self.guard_policy_nodes(source) {
                if !out.contains(&node) {
                    out.push(node);
                }
            }
        }
        out.retain(|n| !matches!(self.outbounds.get(n), Some(Outbound::Reject) | None));
        out
    }

    /// Manual checks also follow the current rule for watch-only guards without a policy.
    pub async fn guard_check_nodes(&self, index: usize) -> Vec<String> {
        let Some(def) = self.guard.config.defs.get(index) else { return Vec::new() };
        if def.route || !def.policy.is_empty() {
            return self.guard_def_nodes(index);
        }
        let mut nodes = Vec::new();
        for domain in &def.domains {
            let target = Target::new(domain, 443);
            if let Ok(decision) = preview_route(self.decide_unguarded(&target, &ConnInfo::default())).await {
                if !matches!(self.outbounds.get(&decision.outbound), Some(Outbound::Direct | Outbound::BoundDirect(_) | Outbound::Reject) | None)
                    && !nodes.contains(&decision.outbound)
                {
                    nodes.push(decision.outbound);
                }
            }
        }
        for node in self.guard.recently_used(index) {
            if !nodes.contains(&node) {
                nodes.push(node);
            }
        }
        nodes
    }

    pub fn guard_policy_nodes(&self, policy: &str) -> Vec<String> {
        // Each group is expanded once: shared subgraphs (many groups listing the same automatic
        // groups) would otherwise be walked once per path, exponentially in the nesting depth.
        // An explicit stack keeps deep configurations off the call stack; cycles end at `seen`.
        let mut out = Vec::new();
        let mut seen = std::collections::HashSet::new();
        let mut stack = vec![policy];
        while let Some(name) = stack.pop() {
            if !seen.insert(name) {
                continue;
            }
            if self.outbounds.contains_key(name) {
                out.push(name.to_string());
            } else if let Some(group) = self.group(name) {
                // Reversed so the first option is visited first, as before.
                stack.extend(group.options.iter().rev().map(String::as_str));
            }
        }
        out
    }

    /// Candidate nodes for a guarded connection: the policy's current choice first, then the
    /// rest of its nodes; REJECT is never a candidate.
    pub(super) fn guard_nodes(&self, policy: &str, target: &Target) -> Vec<String> {
        self.guard_nodes_from(policy, target, None)
    }

    pub(super) fn guard_nodes_from(&self, policy: &str, target: &Target, source: Option<IpAddr>) -> Vec<String> {
        let mut out: Vec<String> = self.resolve_path_from(policy, Some(target), source).ok().and_then(|p| p.last().cloned()).into_iter().collect();
        for node in self.guard_policy_nodes(policy) {
            if !out.contains(&node) {
                out.push(node);
            }
        }
        out.retain(|n| !matches!(self.outbounds.get(n), Some(Outbound::Reject) | None));
        out
    }

    /// Whether UDP flows should be looked at for STUN before they are routed.
    pub fn blocks_webrtc_leak(&self) -> bool {
        self.guard.config.block_webrtc_leak
    }

    /// Associations are cached, but their later datagrams can change protocol. Check every
    /// packet before sending: a harmless first packet must not make later STUN go DIRECT.
    pub(crate) fn stun_datagram_would_leak(&self, outbound: &str, data: &[u8]) -> bool {
        self.guard.config.block_webrtc_leak
            && crate::guard::is_stun_request(data)
            && matches!(self.outbounds.get(outbound), Some(Outbound::Direct | Outbound::BoundDirect(_)))
    }

    /// Address discovery is unsafe on DIRECT regardless of the process, or whether TURN
    /// uses TCP. Unknown owners must not disable protection. Internal lookups and remote
    /// proxy clients are outside this local-client protection.
    pub(super) fn webrtc_would_leak(&self, target: &Target, ctx: &ConnInfo, outbound: &str) -> bool {
        self.guard.config.block_webrtc_leak
            && matches!(ctx.proto, crate::rule::Proto::Tcp | crate::rule::Proto::Https | crate::rule::Proto::Udp | crate::rule::Proto::Quic)
            && !ctx.internal
            && !ctx.is_internal()
            && ctx.src.is_some()
            && ctx.is_local_client()
            && (ctx.stun || crate::guard::is_webrtc_discovery(target.port))
            && matches!(self.outbounds.get(outbound), Some(Outbound::Direct | Outbound::BoundDirect(_)))
    }

    /// Strict egress guard: an app's own encrypted DNS is refused (Sluice's own lookups have
    /// no client and are not affected).
    pub(super) fn encrypted_dns_decision(&self, target: &Target, ctx: &ConnInfo) -> Option<Decision> {
        if self.guard.is_empty() || !self.guard.config.strict || !self.guard.config.block_encrypted_dns || ctx.src.is_none() {
            return None;
        }
        let what = crate::guard::encrypted_dns(target)?;
        warn!("egress guard: rejected {target}: {what}, which would hide guarded names");
        Some(Decision {
            rule: "GUARD-DNS".into(),
            policy: "REJECT".into(),
            outbound: "REJECT".into(),
            process: ctx.known_process().map(str::to_string),
            traffic: Default::default(),
            record: 0,
            client: Default::default(),
            timing: Default::default(),
            notes: vec![crate::conns::Note::new("guard").detail(format!("{what} is blocked in strict mode; the app uses the system DNS instead"))],
            path: vec!["REJECT".into()],
            guard: None,
        })
    }

    /// Whether `outbound` connects to addresses, so a name has to be resolved before it.
    pub(super) fn resolves_locally(&self, outbound: &str) -> bool {
        match self.outbounds.get(outbound) {
            Some(Outbound::WireGuard(_) | Outbound::Masque(_)) => true,
            Some(Outbound::Relay) => self
                .relay_nodes(outbound, &mut Vec::new())
                .ok()
                .and_then(|nodes| nodes.last().cloned())
                .is_some_and(|last| matches!(self.outbounds.get(&last), Some(Outbound::WireGuard(_) | Outbound::Masque(_)))),
            _ => false,
        }
    }

    /// The `[Egress Guard]` entry covering a connection, if any.
    pub(super) async fn guard_match(&self, target: &Target, ctx: &ConnInfo) -> Option<usize> {
        if self.guard.is_empty() {
            return None;
        }
        let (path, pid) = if self.guard.uses_apps() {
            ctx.process().await;
            ctx.known_owner().map_or((None, None), |o| (o.path.clone(), Some(o.pid)))
        } else {
            (None, None)
        };
        // A connection is judged by the name it carries too (TLS server name, HTTP Host): an
        // address that names a guarded service, or a domain that names another one.
        if let Some(name) = ctx.sniffed_domain.as_deref().filter(|name| !name.eq_ignore_ascii_case(&target.host_str())) {
            if let Some(index) = self.guard.matches_process(&Target::new(name, target.port), path.as_deref(), pid) {
                return Some(index);
            }
        }
        self.guard.matches_process(target, path.as_deref(), pid)
    }

    pub(super) fn guard_reject(&self, index: usize, target: &Target, ctx: &ConnInfo, policy: &str, node: Option<&str>, reason: String) -> Decision {
        let def = &self.guard.config.defs[index];
        // A service check or a route preview is Sluice's own look, not an app refused: the guard's
        // count, its recent list and the activity page's refused apps stay the apps' (VM round 21:
        // each service check of a guarded ChatGPT added one to “本次拦截”).
        if super::previewing() {
            debug!("egress guard {}: preview of {target} would be refused: {reason}", def.name);
        } else {
            self.guard.record_block(index, target, node, &reason, ctx.known_owner(), ctx.proto.name());
            warn!("egress guard {}: rejected {target}: {reason}", def.name);
        }
        Decision {
            rule: crate::guard::rule_name(&def.name),
            policy: policy.to_string(),
            outbound: "REJECT".into(),
            process: ctx.known_process().map(str::to_string),
            traffic: Default::default(),
            record: 0,
            client: Default::default(),
            timing: Default::default(),
            notes: vec![crate::conns::Note::new("guard").detail(reason)],
            path: vec![policy.to_string(), "REJECT".into()],
            guard: Some(index),
        }
    }

    /// What no node can carry for a guard: UDP (unless allowed), ICMP, IPv6 without an IPv6 range.
    pub(super) fn guard_precheck(&self, index: usize, target: &Target, ctx: &ConnInfo) -> Option<Decision> {
        let def = &self.guard.config.defs[index];
        // An ECH outer name must never silently substitute another guard for the
        // fake-IP origin when both services have distinct protection requirements.
        if self.guard.config.ech {
            let original = self.guard.domain_guard(&target.host_str());
            let outer = ctx.sniffed_domain.as_deref().and_then(|name| self.guard.domain_guard(name));
            if original.zip(outer).is_some_and(|(a, b)| a != b) {
                return Some(self.guard_reject(index, target, ctx, &def.policy, None, "conflicting guarded origin and outer server names".into()));
            }
        }
        let reason = if matches!(ctx.proto, crate::rule::Proto::Udp | crate::rule::Proto::Quic) && !def.udp {
            "guarded UDP is blocked; the app falls back to TCP"
        } else if matches!(ctx.proto, crate::rule::Proto::Udp | crate::rule::Proto::Quic) && def.quic_only && target.port != 443 {
            "guarded UDP permits only QUIC on port 443"
        } else if ctx.proto == crate::rule::Proto::Icmp {
            "guarded ICMP is blocked"
        } else if matches!(target.host, Host::Ip(IpAddr::V6(_))) && !def.expect.iter().any(|n| matches!(n, ipnet::IpNet::V6(_))) {
            "guarded IPv6 is blocked: no IPv6 exit is allowed"
        } else {
            return None;
        };
        Some(self.guard_reject(index, target, ctx, &def.policy, None, reason.into()))
    }

    /// Checks `node` now if it has no fresh result (waiting at most `WAIT`).
    pub(super) async fn guard_ensure(&self, index: usize, node: &str) -> bool {
        if !self.guard.allows(index, node) {
            let _ = tokio::time::timeout(crate::guard::WAIT, Box::pin(self.guard.verify(self, index, node))).await;
        }
        self.guard.allows(index, node)
    }

    pub(super) fn guard_verified_note(&self, index: usize, node: &str) -> crate::conns::Note {
        let ips = self.guard.exit(index, node).map(|e| e.ips.iter().map(ToString::to_string).collect::<Vec<_>>().join(", ")).unwrap_or_default();
        crate::conns::Note::new("guard").node(node).detail(format!("exit {ips} verified"))
    }

    pub(super) fn guard_reason(&self, index: usize, node: &str) -> String {
        let ranges = self.guard.config.defs[index].expect.iter().map(ToString::to_string).collect::<Vec<_>>().join(", ");
        match self.guard.exit(index, node) {
            None => format!("the exit of {node} is not checked yet"),
            Some(e) => {
                let ips = e.ips.iter().map(ToString::to_string).collect::<Vec<_>>().join(", ");
                let def = &self.guard.config.defs[index];
                match e.state {
                    _ if crate::guard::dual_stack(def, &e) => format!("{node} leaves over both IPv4 and IPv6 ({ips}); allowed: {ranges}"),
                    crate::guard::State::Mismatch => format!("exit {ips} of {node} is outside {ranges}"),
                    crate::guard::State::Unstable => format!("{node} rotates its exit ({ips})"),
                    crate::guard::State::Leak => format!("{node} exits from this machine's own address"),
                    crate::guard::State::Failed => format!("could not check the exit of {node}: {}", e.error.as_deref().unwrap_or("")),
                    crate::guard::State::Verified => format!("the check of {node} expired"),
                }
            }
        }
    }

    /// Watch mode: the path the rules chose, if its node has a verified exit; otherwise REJECT.
    /// It never sends the connection anywhere else.
    pub(super) async fn guard_watch(&self, index: usize, target: &Target, ctx: &ConnInfo, mut chosen: Decision) -> Decision {
        let node = chosen.outbound.clone();
        match self.outbounds.get(&node) {
            Some(Outbound::Reject) => {
                chosen.guard = Some(index);
                return chosen;
            }
            Some(Outbound::Direct | Outbound::BoundDirect(_)) => {
                let reason = format!("{} sends it directly (rule {})", chosen.policy, chosen.rule);
                return self.guard_reject(index, target, ctx, &chosen.policy, None, reason);
            }
            _ => {}
        }
        if matches!(ctx.proto, crate::rule::Proto::Udp | crate::rule::Proto::Quic) {
            let capability = self.udp_capability(&node, target.port);
            if capability != "supported" {
                return self.guard_reject(index, target, ctx, &chosen.policy, Some(&node), format!("UDP transport {capability}; use TCP"));
            }
        }
        if self.guard_ensure(index, &node).await {
            self.guard.note_use(index, &node);
            chosen.notes.push(self.guard_verified_note(index, &node));
            chosen.guard = Some(index);
            return chosen;
        }
        let reason = self.guard_reason(index, &node);
        self.guard_reject(index, target, ctx, &chosen.policy, Some(&node), reason)
    }

    /// Route mode: a verified node of the guard's policy (its current choice first), or REJECT.
    /// A route-mode guard's candidates: each entry's nodes in order (a group's current choice first).
    pub(super) fn guard_route_nodes(&self, index: usize, target: &Target) -> Vec<(String, String)> {
        self.guard_route_nodes_from(index, target, None)
    }

    pub(super) fn guard_route_nodes_from(&self, index: usize, target: &Target, source: Option<IpAddr>) -> Vec<(String, String)> {
        let mut out: Vec<(String, String)> = Vec::new();
        for entry in &self.guard.config.defs[index].nodes {
            for node in self.guard_nodes_from(entry, target, source) {
                if !out.iter().any(|(n, _)| *n == node) {
                    out.push((node, entry.clone()));
                }
            }
        }
        out
    }

    pub(super) async fn guard_route(&self, index: usize, target: &Target, ctx: &ConnInfo) -> Decision {
        let label = self.guard.config.defs[index].nodes.join(", ");
        let source = ctx.src.map(|address| address.ip());
        let mut nodes = self.guard_route_nodes_from(index, target, source);
        if matches!(ctx.proto, crate::rule::Proto::Udp | crate::rule::Proto::Quic) {
            nodes.retain(|(node, _)| self.udp_capability(node, target.port) == "supported");
        }
        let Some((current, _)) = nodes.first() else { return self.guard_reject(index, target, ctx, &label, None, format!("policy {label} has no node")) };
        self.guard_ensure(index, current).await;
        let def = &self.guard.config.defs[index];
        match nodes.iter().find(|(n, _)| self.guard.allows(index, n)) {
            Some((node, entry)) => {
                self.guard.note_use(index, node);
                let mut path = PREVIEW_ROUTE.sync_scope(true, || self.resolve_path_from(entry, Some(target), source)).unwrap_or_default();
                if path.last() != Some(node) {
                    path = if entry == node { vec![node.clone()] } else { vec![entry.clone(), node.clone()] };
                }
                Decision {
                    rule: crate::guard::rule_name(&def.name),
                    policy: entry.clone(),
                    outbound: node.clone(),
                    process: ctx.known_process().map(str::to_string),
                    traffic: Default::default(),
                    record: 0,
                    client: Default::default(),
                    timing: Default::default(),
                    notes: vec![self.guard_verified_note(index, node)],
                    path,
                    guard: Some(index),
                }
            }
            None => {
                let reason = self.guard_reason(index, current);
                self.guard_reject(index, target, ctx, &label, Some(current), reason)
            }
        }
    }
}
