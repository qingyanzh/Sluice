//! Policy groups: resolving, listing, checking, selecting and restoring selections.

use super::*;

impl Router {
    pub(super) fn group(&self, name: &str) -> Option<&GroupDef> {
        self.groups.iter().find(|g| g.name == name)
    }

    /// Follows group selections down to a concrete outbound name.
    pub fn resolve(&self, policy: &str) -> Result<String> {
        self.resolve_for(policy, None)
    }

    /// The node `policy` leads to now, read without consuming a load-balancer's choice.
    pub(crate) fn preview_leaf(&self, policy: &str) -> Option<String> {
        PREVIEW_ROUTE.sync_scope(true, || self.resolve(policy)).ok()
    }

    pub(super) fn resolve_for(&self, policy: &str, target: Option<&Target>) -> Result<String> {
        Ok(self.resolve_path_for(policy, target)?.pop().unwrap())
    }

    fn resolve_path_for(&self, policy: &str, target: Option<&Target>) -> Result<Vec<String>> {
        self.resolve_path_from(policy, target, None)
    }

    pub(super) fn resolve_path_from(&self, policy: &str, target: Option<&Target>, source: Option<IpAddr>) -> Result<Vec<String>> {
        let selected = self.selected.read();
        let latency = self.latency.read();
        let mut cur = policy.to_string();
        let mut path = Vec::new();
        for _ in 0..16 {
            path.push(cur.clone());
            if cur == REJECT_DROP {
                path.push("REJECT".into());
                return Ok(path);
            }
            if self.outbounds.contains_key(&cur) {
                return Ok(path);
            }
            let g = self.group(&cur).ok_or_else(|| anyhow!("unknown policy {cur:?}"))?;
            if g.options.is_empty() {
                bail!("group {:?} has no options", g.name);
            }
            cur = if let GroupKind::Subnet { default, entries } = &g.kind {
                let network = self.network.read();
                entries.iter().find(|(condition, _)| network.matches(condition)).map_or(default, |(_, policy)| policy).clone()
            } else if let GroupKind::Smart { priorities } = &g.kind {
                let host = target.map(Target::host_str);
                self.quality.lock().candidates(&g.options, &selected[&cur], host.as_deref(), priorities)[0].clone()
            } else if g.kind == GroupKind::LoadBalance {
                if let Some(strategy) = g.strategy {
                    let healthy: Vec<_> = g.options.iter().map(|option| latency.get(option).is_none_or(|value| value.passed())).collect();
                    let mut balance = self.balance.lock();
                    cur = if PREVIEW_ROUTE.try_with(|preview| *preview).unwrap_or(false) {
                        balance.clone().choose(strategy, &g.name, &g.options, &healthy, target, source)
                    } else {
                        balance.choose(strategy, &g.name, &g.options, &healthy, target, source)
                    };
                    continue;
                }
                // Untested options count as healthy; if all failed, try any.
                let healthy: Vec<&String> = g.options.iter().filter(|o| latency.get(*o).is_none_or(|l| l.passed())).collect();
                let pool: Vec<&String> = if healthy.is_empty() { g.options.iter().collect() } else { healthy };
                if let Some(target) = target.filter(|_| g.persistent) {
                    // Stable rendezvous hash: ordering changes do not reshuffle destinations.
                    use sha2::{Digest, Sha256};
                    let host = target.host_str();
                    pool.into_iter()
                        .max_by_key(|node| {
                            let mut hash = Sha256::new();
                            hash.update(host.as_bytes());
                            hash.update([0]);
                            hash.update(node.as_bytes());
                            <[u8; 32]>::from(hash.finalize())
                        })
                        .unwrap()
                        .clone()
                } else {
                    pool[rand::thread_rng().gen_range(0..pool.len())].clone()
                }
            } else {
                selected[&cur].clone()
            };
        }
        bail!("policy group loop involving {policy:?}")
    }

    pub fn global_policy(&self) -> String {
        self.global_policy.read().clone().unwrap_or_else(|| {
            self.rules
                .iter()
                .find(|r| matches!(r.matcher, Matcher::Final))
                .map_or_else(|| "DIRECT".to_string(), |r| if self.global_candidate(&r.policy) { r.policy.clone() } else { "REJECT".into() })
        })
    }

    fn global_candidate(&self, name: &str) -> bool {
        name == "DIRECT"
            || self.global_nodes.as_ref().is_none_or(|nodes| nodes.contains(name))
            || (self.group(name).is_some() && !self.library_chains.contains(name))
    }

    pub fn global_options(&self) -> Vec<String> {
        let mut names: Vec<String> =
            self.outbounds.keys().filter(|n| !matches!(n.as_str(), "REJECT" | REJECT_DROP) && self.global_candidate(n)).cloned().collect();
        if let Some(scoped) = &self.global_nodes {
            for name in scoped {
                if name != "REJECT" && (self.outbounds.contains_key(name) || self.group(name).is_some()) && !names.contains(name) {
                    names.push(name.clone());
                }
            }
        }
        if let Some(rule) = self.rules.iter().find(|r| matches!(r.matcher, Matcher::Final)) {
            let fallback = if self.global_candidate(&rule.policy) { &rule.policy } else { "REJECT" };
            if !names.iter().any(|name| name == fallback) {
                names.push(fallback.to_string());
            }
        }
        names.sort();
        names
    }

    pub fn select_global(&self, name: &str) -> Result<()> {
        if !self.global_options().iter().any(|option| option == name) {
            bail!("unknown global outbound {name:?}");
        }
        let previous = self.global_policy.write().replace(name.to_string());
        if previous.as_deref() != Some(name) {
            crate::live::policies_changed();
            if self.mode() == Mode::Global {
                self.reroute_guarded("the global outbound changed");
            }
        }
        Ok(())
    }

    pub fn groups(&self) -> Vec<GroupStatus> {
        let selected = self.selected.read();
        let latency = self.latency.read();
        self.groups
            .iter()
            .map(|g| GroupStatus {
                name: g.name.clone(),
                kind: kind_name(&g.kind),
                // Load-balance picks per connection, so there is no single selection.
                selected: if g.kind == GroupKind::LoadBalance {
                    "*".to_string()
                } else if let GroupKind::Subnet { default, entries } = &g.kind {
                    let network = self.network.read();
                    entries.iter().find(|(condition, _)| network.matches(condition)).map_or(default, |(_, policy)| policy).clone()
                } else if let GroupKind::Smart { priorities } = &g.kind {
                    self.quality.lock().candidates(&g.options, &selected[&g.name], None, priorities)[0].clone()
                } else {
                    selected[&g.name].clone()
                },
                options: g.options.iter().map(|o| OptionStatus { name: o.clone(), result: latency.get(o).cloned() }).collect(),
                url: g.url.clone(),
                interval: g.interval_secs,
                note: g.note,
                tolerance: if let GroupKind::UrlTest { tolerance_ms, .. } = g.kind { Some(tolerance_ms) } else { None },
                latency_metric: if let GroupKind::UrlTest { metric, .. } = g.kind { Some(metric) } else { None },
                parameters: match &g.kind {
                    GroupKind::LoadBalance if g.strategy.is_some() => vec![format!("strategy={}", g.strategy.unwrap().name())],
                    GroupKind::Subnet { default, entries } => {
                        std::iter::once(format!("default={default}")).chain(entries.iter().map(|(condition, policy)| format!("{condition}={policy}"))).collect()
                    }
                    GroupKind::Smart { priorities } if !priorities.is_empty() => vec![format!(
                        "policy-priority=\"{}\"",
                        priorities.iter().map(|(pattern, factor)| format!("{pattern}:{factor}")).collect::<Vec<_>>().join(";")
                    )],
                    _ => Vec::new(),
                },
            })
            .collect()
    }

    /// Rejects a group that can reach itself through any branch it may take on its own.
    /// Automatic groups (url-test, fallback, load-balance, smart) and subnet groups choose at
    /// request time, so every one of their options counts; a select group follows its current
    /// choice, which `select` checks again when it changes. Resolving one sample path (no
    /// target) misses a cycle that only some destinations hash to.
    pub(super) fn validate_group_cycles(&self) -> Result<()> {
        let selected = self.selected.read();
        let edges = |name: &str| -> Vec<&str> {
            let Some(g) = self.group(name) else { return Vec::new() };
            match &g.kind {
                GroupKind::Select => selected.get(name).map(String::as_str).into_iter().collect(),
                GroupKind::Subnet { default, entries } => std::iter::once(default.as_str()).chain(entries.iter().map(|(_, p)| p.as_str())).collect(),
                GroupKind::Relay => Vec::new(),
                _ => g.options.iter().map(String::as_str).collect(),
            }
        };
        // 1 = on the current path, 2 = finished. Iterative, so a long chain cannot overflow.
        let mut state: HashMap<&str, u8> = HashMap::new();
        for root in &self.groups {
            if state.contains_key(root.name.as_str()) {
                continue;
            }
            let mut stack: Vec<(&str, Vec<&str>, usize)> = vec![(root.name.as_str(), edges(&root.name), 0)];
            state.insert(root.name.as_str(), 1);
            while let Some(top) = stack.last_mut() {
                let name = top.0;
                let Some(&child) = top.1.get(top.2) else {
                    state.insert(name, 2);
                    stack.pop();
                    continue;
                };
                top.2 += 1;
                if self.group(child).is_none() {
                    continue;
                }
                match state.get(child) {
                    Some(1) => bail!("policy loop: group {child:?} can reach itself through {name:?}"),
                    Some(_) => {}
                    None => {
                        state.insert(child, 1);
                        stack.push((child, edges(child), 0));
                    }
                }
            }
        }
        Ok(())
    }

    pub(super) fn validate_subnet_paths(&self) -> Result<()> {
        // Returns how many groups the longest path from `name` passes through. Heights are
        // memoized, so a subgraph shared by many groups is walked once instead of once per
        // path (exponential in the nesting); a memoized group still counts towards the limit
        // of 16 groups along the path that reaches it.
        fn height<'a>(
            router: &'a Router,
            selected: &'a HashMap<String, String>,
            name: &'a str,
            stack: &mut Vec<&'a str>,
            memo: &mut HashMap<&'a str, usize>,
        ) -> Result<usize> {
            let Some(group) = router.group(name) else { return Ok(0) };
            let fail = || anyhow!("subnet policy path contains a loop or exceeds 16 groups at {name:?}");
            if let Some(&h) = memo.get(name) {
                return if stack.len() + h > 16 { Err(fail()) } else { Ok(h) };
            }
            if stack.len() >= 16 || stack.contains(&name) {
                return Err(fail());
            }
            stack.push(name);
            let mut below = 0;
            if group.kind == GroupKind::Select {
                below = height(router, selected, &selected[name], stack, memo)?;
            } else {
                for option in &group.options {
                    below = below.max(height(router, selected, option, stack, memo)?);
                }
            }
            stack.pop();
            memo.insert(name, below + 1);
            Ok(below + 1)
        }
        let selected = self.selected.read();
        let mut memo = HashMap::new();
        for group in self.groups.iter().filter(|g| matches!(g.kind, GroupKind::Subnet { .. })) {
            height(self, &selected, &group.name, &mut Vec::new(), &mut memo)?;
        }
        Ok(())
    }

    /// Install saved choices together: applying them one at a time can temporarily
    /// form a cycle with a default choice even when the complete saved graph is valid.
    pub(super) fn selections_valid(&self) -> bool {
        self.groups
            .iter()
            .all(|group| self.resolve(&group.name).is_ok() && (group.kind != GroupKind::Relay || self.relay_nodes(&group.name, &mut Vec::new()).is_ok()))
            && self.validate_subnet_paths().is_ok()
            && self.validate_group_cycles().is_ok()
    }

    /// Which server a node is, apart from its name: protocol, host and port. Providers
    /// rename nodes ("HK 01" → "🇭🇰 香港 01") far more often than they move them.
    pub fn node_identity(&self, name: &str) -> Option<String> {
        let (_, def) = self.proxy_defs.iter().find(|(n, _)| n == name)?;
        let kind = def.to_line("n").split_once('=')?.1.split(',').next()?.trim().to_string();
        let endpoint = def.endpoint();
        (endpoint.port != 0).then(|| format!("{kind}|{}|{}", endpoint.host_str().to_ascii_lowercase(), endpoint.port))
    }

    pub fn restore_selections(&self, saved: &std::collections::BTreeMap<String, String>) {
        self.restore_selections_by_identity(saved, &Default::default());
    }

    /// Saved choices with a template's renamed groups under their new names: a choice saved
    /// for a group that was folded into another becomes that group's choice, unless it has
    /// one of its own (the first old group listed wins), and a choice of a renamed group
    /// points at its new name.
    fn follow_renames(&self, saved: &std::collections::BTreeMap<String, String>) -> std::collections::BTreeMap<String, String> {
        let mut out = saved.clone();
        if self.group_renames.is_empty() {
            return out;
        }
        let renamed = |name: &String| self.group_renames.iter().find(|(old, _)| old == name).map_or_else(|| name.clone(), |(_, new)| new.clone());
        for value in out.values_mut() {
            *value = renamed(value);
        }
        for (old, new) in &self.group_renames {
            if out.contains_key(new) || self.groups.iter().any(|g| &g.name == old) {
                continue;
            }
            if let Some(choice) = saved.get(old) {
                out.insert(new.clone(), renamed(choice));
            }
        }
        out
    }

    /// Restores saved choices. A chosen node that is gone under its old name is found
    /// again by identity when exactly one option of the group is that server.
    pub fn restore_selections_by_identity(&self, saved: &std::collections::BTreeMap<String, String>, identities: &std::collections::BTreeMap<String, String>) {
        let previous = self.selected.read().clone();
        let saved = &self.follow_renames(saved);
        {
            let mut selected = self.selected.write();
            for group in self.groups.iter().filter(|g| g.kind == GroupKind::Select) {
                let Some(option) = saved.get(&group.name) else { continue };
                if group.options.contains(option) {
                    selected.insert(group.name.clone(), option.clone());
                } else if let Some(identity) = identities.get(option) {
                    let same: Vec<_> = group.options.iter().filter(|o| self.node_identity(o).as_ref() == Some(identity)).collect();
                    if let [renamed] = same.as_slice() {
                        log::info!("group {:?}: {option:?} is now {renamed:?}", group.name);
                        selected.insert(group.name.clone(), (*renamed).clone());
                    }
                }
            }
        }
        if !self.selections_valid() {
            *self.selected.write() = previous;
            log::warn!("saved selections contain an invalid policy path; keeping prior choices");
        }
    }

    pub fn select(&self, group: &str, option: &str) -> Result<()> {
        let g = self.group(group).ok_or_else(|| anyhow!("no such group {group:?}"))?;
        if g.kind != GroupKind::Select {
            bail!("{group:?} is a {} group and picks its option automatically", kind_name(&g.kind));
        }
        if !g.options.iter().any(|o| o == option) {
            bail!("{option:?} is not an option of group {group:?}");
        }
        let previous = self.selected.write().insert(group.to_string(), option.to_string());
        let validated = self.resolve(group).and_then(|_| {
            self.validate_subnet_paths()?;
            self.validate_group_cycles()?;
            for relay in self.groups.iter().filter(|g| g.kind == GroupKind::Relay) {
                self.relay_nodes(&relay.name, &mut Vec::new())?;
            }
            Ok(())
        });
        if let Err(e) = validated {
            self.selected.write().insert(group.to_string(), previous.unwrap());
            return Err(e);
        }
        info!("group {group} -> {option}");
        if previous.as_deref() != Some(option) {
            crate::live::policies_changed();
            self.reroute_guarded("a group switched nodes");
        }
        Ok(())
    }
}
