//! Which outbound a connection takes, and the record of that decision.

use super::*;

/// Stands where a policy and a node would for a request answered on this Mac.
const LOCAL_ANSWER: &str = "LOCAL-ANSWER";

impl Router {
    pub async fn decide(&self, target: &Target) -> Result<Decision> {
        self.decide_with(target, &ConnInfo::default()).await
    }

    /// Like [`decide`](Self::decide), with what is known about the client for
    /// PROCESS-NAME, SRC-IP, IN-PORT, PROTOCOL and URL-REGEX rules.
    pub async fn decide_with(&self, target: &Target, ctx: &ConnInfo) -> Result<Decision> {
        // What the client meant (`destination`): every caller gets the same answer for a fake
        // address or a named one, whether or not its entry point resolved it already.
        let resolved = self.destination(target, ctx.sniffed_domain.as_deref())?;
        let target = &resolved;
        if !self.network_initialized.load(std::sync::atomic::Ordering::Acquire) {
            self.update_network_environment(false).await;
        }
        if let Some(decision) = self.encrypted_dns_decision(target, ctx) {
            return Ok(decision);
        }
        if !self.external_programs.is_empty() && {
            ctx.process().await;
            ctx.known_owner().and_then(|o| o.path.as_deref()).is_some_and(|path| self.external_programs.contains(path))
        } {
            // An external node's program reaching its own server: through a node would loop.
            return Ok(Decision {
                rule: "EXTERNAL-PROGRAM".into(),
                policy: "DIRECT".into(),
                outbound: "DIRECT".into(),
                process: ctx.known_process().map(str::to_string),
                traffic: Default::default(),
                record: 0,
                client: Default::default(),
                timing: Default::default(),
                notes: Vec::new(),
                path: vec!["DIRECT".into()],
                guard: None,
            });
        }
        // The guarded path is boxed: every caller embeds this future, and the checks (probes
        // through a node) are large; the unguarded path stays inline.
        let mut d = if self.guard.is_empty() { self.decide_unguarded(target, ctx).await? } else { Box::pin(self.decide_guarded(target, ctx)).await? };
        self.protect_address_discovery(target, ctx, &mut d);
        Ok(d)
    }

    async fn decide_guarded(&self, target: &Target, ctx: &ConnInfo) -> Result<Decision> {
        let Some(index) = self.guard_match(target, ctx).await else { return Box::pin(self.decide_unguarded(target, ctx)).await };
        // Who asked, for the guard's record of what it refused (looked up once per connection).
        ctx.process().await;
        if let Some(rejected) = self.guard_precheck(index, target, ctx) {
            return Ok(rejected);
        }
        // Route mode picks the path itself; watch mode (the default) lets the rules and the
        // outbound mode pick it and only checks the node they chose.
        if self.guard.config.defs[index].route {
            return Ok(Box::pin(self.guard_route(index, target, ctx)).await);
        }
        let chosen = Box::pin(self.decide_unguarded(target, ctx)).await?;
        Ok(Box::pin(self.guard_watch(index, target, ctx, chosen)).await)
    }

    /// The rules and the outbound mode, without any egress guard.
    pub(super) async fn decide_unguarded(&self, target: &Target, ctx: &ConnInfo) -> Result<Decision> {
        let mode = self.mode();
        let explicit_mode = self.rules.iter().any(|rule| matches!(rule.matcher, Matcher::OutboundMode(value) if value == mode));
        match mode {
            Mode::Direct if !explicit_mode => {
                return Ok(Decision {
                    rule: "DIRECT-MODE".into(),
                    policy: "DIRECT".into(),
                    outbound: "DIRECT".into(),
                    process: None,
                    traffic: Default::default(),
                    record: 0,
                    client: Default::default(),
                    timing: Default::default(),
                    notes: Vec::new(),
                    path: vec!["DIRECT".into()],
                    guard: None,
                })
            }
            Mode::Global if !explicit_mode => {
                let policy = self.global_policy();
                let path = self.resolve_path_from(&policy, Some(target), ctx.src.map(|address| address.ip()))?;
                return Ok(Decision {
                    rule: "GLOBAL-MODE".into(),
                    outbound: path.last().unwrap().clone(),
                    policy,
                    process: None,
                    traffic: Default::default(),
                    record: 0,
                    client: Default::default(),
                    timing: Default::default(),
                    notes: Vec::new(),
                    path,
                    guard: None,
                });
            }
            _ => {}
        }
        let rule = self.match_rule(target, ctx).await;
        let policy = if matches!(rule.matcher, Matcher::OutboundMode(Mode::Global)) {
            self.global_policy.read().clone().unwrap_or_else(|| rule.policy.clone())
        } else {
            rule.policy.clone()
        };
        let path = self.resolve_path_from(&policy, Some(target), ctx.src.map(|address| address.ip()))?;
        Ok(Decision {
            rule: rule.to_string(),
            policy,
            outbound: path.last().unwrap().clone(),
            path,
            process: ctx.known_process().map(str::to_string),
            traffic: Default::default(),
            record: 0,
            client: Default::default(),
            timing: Default::default(),
            notes: Vec::new(),
            guard: None,
        })
    }

    pub async fn decide_logged(&self, target: &Target, ctx: &ConnInfo) -> Result<Decision> {
        let resolved = self.destination(target, ctx.sniffed_domain.as_deref())?;
        let target = &resolved;
        let started = std::time::Instant::now();
        let mut d = self.decide_with(target, ctx).await?;
        d.timing.rule_ms = Some(started.elapsed().as_millis() as u64);
        d.notes.push(crate::conns::Note::new("rule").node(&d.outbound).detail(d.rule.clone()));
        self.log_decision(target, ctx, &mut d).await;
        Ok(d)
    }

    /// Lists a request that a rewrite or a local file answered: nothing was dialled, so no rule and
    /// no node had a say in it. Returns its id.
    pub(crate) async fn log_answered(&self, target: &Target, ctx: &ConnInfo, section: &str) -> u64 {
        let mut d = Decision {
            rule: section.into(),
            policy: LOCAL_ANSWER.into(),
            outbound: LOCAL_ANSWER.into(),
            process: None,
            traffic: Default::default(),
            record: 0,
            client: Default::default(),
            timing: Default::default(),
            notes: Vec::new(),
            path: vec![LOCAL_ANSWER.into()],
            guard: None,
        };
        self.log_decision(target, ctx, &mut d).await;
        d.traffic.end();
        d.record
    }

    fn protect_address_discovery(&self, target: &Target, ctx: &ConnInfo, d: &mut Decision) {
        if self.webrtc_would_leak(target, ctx, &d.outbound) {
            warn!("refused {} {target} DIRECT: WebRTC address discovery would reveal the real IP (block-webrtc-leak)", ctx.proto.name());
            d.notes.push(crate::conns::Note::new("rejected").detail(format!("{} would have gone DIRECT; WebRTC would learn the real IP from it", d.rule)));
            d.rule = "WEBRTC".into();
            d.policy = "REJECT".into();
            d.outbound = "REJECT".into();
            d.path = vec!["REJECT".into()];
        }
    }

    pub(super) async fn log_decision(&self, target: &Target, ctx: &ConnInfo, d: &mut Decision) {
        d.process = ctx.process().await.map(str::to_string);
        d.client = crate::conns::Client {
            pid: ctx.known_owner().map(|o| o.pid).filter(|pid| *pid > 0),
            path: ctx.known_owner().and_then(|o| o.path.clone()),
            internal: ctx.is_internal(),
            hidden_owner: ctx.known_owner().is_none() && ctx.is_local_client() && !crate::process::sees_all_processes(),
        };
        *d.traffic.failure_stage.lock() = self.failure_stage(&d.outbound);
        let remote = self.remote_of(&d.outbound, target);
        let proc_note = d.process.as_deref().map_or(String::new(), |p| format!(" ({p})"));
        info!("{} {target}{proc_note} -> {} [{}] via {}", ctx.proto.name(), d.policy, d.rule, d.outbound);
        d.record = crate::conns::record(crate::conns::ConnRecord {
            id: 0,
            time_ms: 0,
            network: ctx.proto.name(),
            target: target.to_string(),
            src: ctx.src.map(|s| s.to_string()),
            rule: d.rule.clone(),
            policy: d.policy.clone(),
            outbound: d.outbound.clone(),
            process: d.process.clone(),
            url: ctx.url.clone(),
            mitm: ctx.mitm,
            traffic: d.traffic.clone(),
            client: d.client.clone(),
            remote,
            timing: d.timing.clone(),
            notes: d.notes.clone(),
        });
        if let (Some(index), "REJECT") = (d.guard, d.outbound.as_str()) {
            self.guard.link_block(index, &target.to_string(), d.record);
        }
    }

    /// Where `outbound` sends a connection to `target`: the node's server, or the target
    /// itself for DIRECT, with its country and network when it is an address.
    fn remote_of(&self, outbound: &str, target: &Target) -> crate::conns::Remote {
        let address = match self.outbounds.get(outbound) {
            Some(Outbound::Direct) => Some(target.clone()),
            Some(Outbound::Reject) | None => None,
            _ => self.proxy_defs.iter().find(|(name, _)| name == outbound).map(|(_, def)| def.endpoint()).filter(|t| t.port != 0),
        };
        let ip = address.as_ref().and_then(|t| match &t.host {
            Host::Ip(ip) => Some(*ip),
            Host::Domain(_) => None,
        });
        crate::conns::Remote { address: address.map(|t| t.to_string()), country: ip.and_then(|ip| self.country(ip)), asn: ip.and_then(|ip| self.asn_of(ip)) }
    }

    /// The groups followed from `policy` down to `outbound`, `outbound` last. Load-balance
    /// groups pick per connection, so the walk takes the option that leads to `outbound`.
    pub fn chain(&self, policy: &str, outbound: &str) -> Vec<String> {
        let selected = self.selected.read();
        let mut out = vec![policy.to_string()];
        let mut cur = policy.to_string();
        while cur != outbound && out.len() < 16 {
            let Some(g) = self.group(&cur) else { break };
            if let GroupKind::Subnet { default, entries } = &g.kind {
                let network = self.network.read();
                cur = entries.iter().find(|(condition, _)| network.matches(condition)).map_or(default, |(_, policy)| policy).clone();
                out.push(cur.clone());
                continue;
            }
            cur = match selected.get(&cur) {
                Some(s) if !matches!(g.kind, GroupKind::LoadBalance | GroupKind::Smart { .. } | GroupKind::Subnet { .. }) => s.clone(),
                _ => g.options.iter().find(|o| *o == outbound).unwrap_or(&outbound.to_string()).clone(),
            };
            out.push(cur.clone());
        }
        if matches!(self.outbounds.get(outbound), Some(Outbound::Relay)) {
            if let Ok(nodes) = self.relay_nodes(outbound, &mut Vec::new()) {
                out.extend(nodes);
            }
            return out;
        }
        if out.last().map(String::as_str) != Some(outbound) {
            out.push(outbound.to_string());
        }
        out
    }

    pub(super) fn decision_chain(&self, decision: &Decision) -> Vec<String> {
        let mut path = decision.path.clone();
        if matches!(self.outbounds.get(&decision.outbound), Some(Outbound::Relay)) {
            if let Ok(nodes) = self.relay_nodes(&decision.outbound, &mut Vec::new()) {
                path.extend(nodes);
            }
        }
        path
    }
}
