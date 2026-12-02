//! Node tests and the background health checks of automatic groups.
use super::*;

impl Router {
    /// A script requests a background check, owned by this active configuration.
    pub(crate) fn request_script_retest(self: &Arc<Self>, name: &str, runtime: &tokio::runtime::Handle) -> bool {
        if self.group(name).is_none() || self.maintenance.stopped.is_cancelled() { return false; }
        if !self.script_retests.lock().insert(name.to_string()) { return true; }
        struct Pending { router: Arc<Router>, group: String }
        impl Drop for Pending {
            fn drop(&mut self) { self.router.script_retests.lock().remove(&self.group); }
        }
        let pending = Pending { router: self.clone(), group: name.to_string() };
        let maintenance = self.maintenance.clone();
        runtime.spawn(async move {
            maintenance.run(async move {
                let _pending = pending;
                crate::netstate::wait_ready().await;
                _pending.router.check_group_inner(&_pending.group, 4, |_, _| {}, true).await;
            }).await;
        });
        true
    }

    pub fn test_url(&self, name: &str) -> &str {
        let group = self.group(name).or_else(|| self.groups.iter().find(|g| g.kind != GroupKind::Select && g.options.iter().any(|o| o == name)))
            .or_else(|| self.groups.iter().find(|g| g.options.iter().any(|o| o == name)));
        match group {
            // The same target a group test uses for it (`option_probe_url`).
            Some(g) if g.kind == GroupKind::Select && name.eq_ignore_ascii_case("DIRECT") && g.url == crate::config::DEFAULT_TEST_URL => DIRECT_PROBE_URL,
            Some(g) => g.url.as_str(),
            None if name.eq_ignore_ascii_case("DIRECT") => DIRECT_PROBE_URL,
            None => crate::config::DEFAULT_TEST_URL,
        }
    }

    /// Tests one node or group through its current selection: time to open the stream
    /// through it (TCP connect plus the proxy handshake), and time until the test URL's
    /// HTTP status line arrives. Also stored as the option's health-check result.
    ///
    /// `DIRECT_PROBE_URL` stands for "a site any direct connection reaches": the sites in
    /// `DIRECT_PROBE_SITES` are tested at once and the fastest answer counts, so DIRECT reads
    /// its real latency both where Apple's servers are near and where they are far.
    pub async fn test_node(&self, name: &str, url: &str, timeout: Duration) -> Result<NodeTest> {
        if url == DIRECT_PROBE_URL {
            let attempts = DIRECT_PROBE_SITES.iter().map(|site| Box::pin(self.test_node_once(name, site, timeout)));
            return futures_util::future::select_ok(attempts).await.map(|(test, _)| test);
        }
        self.test_node_once(name, url, timeout).await
    }

    pub(super) async fn test_node_once(&self, name: &str, url: &str, timeout: Duration) -> Result<NodeTest> {
        if !self.network_initialized.load(std::sync::atomic::Ordering::Acquire) { self.update_network_environment(false).await; }
        if !self.outbounds.contains_key(name) && self.group(name).is_none() {
            bail!("no such node or group {name:?}");
        }
        let start = Instant::now();
        let mut stage = "connecting to node (DNS, TCP and proxy handshake)";
        let attempt = async {
            let (target, path) = parse_test_url(url)?;
            let outbound = self.resolve(name)?;
            let mut s = self.open_raw(&outbound, &target).await?.ok_or_else(|| anyhow!("rejected by {outbound}"))?;
            if url.starts_with("https://") {
                stage = "establishing HTTPS to test target";
                let (connector, name) = crate::trojan::tls_client(&target.host_str(), None, false)?;
                s = Box::new(connector.connect(name, s).await.context("probe HTTPS handshake")?);
            }
            let connect_ms = start.elapsed().as_millis() as u64;
            stage = "writing test request";
            let req = format!("HEAD {path} HTTP/1.1\r\nHost: {}\r\nConnection: close\r\n\r\n", target.host_str());
            s.write_all(req.as_bytes()).await?;
            s.flush().await?;
            stage = "waiting for HTTP response from test target";
            let mut head = [0u8; 12];
            s.read_exact(&mut head).await?;
            if !head.starts_with(b"HTTP/1.") {
                bail!("not an HTTP response");
            }
            let status = std::str::from_utf8(&head[9..12]).ok().and_then(|c| c.parse().ok()).unwrap_or(0);
            if !(200..300).contains(&status) {
                bail!("probe returned HTTP {status} via {outbound}; redirect, authentication and error responses are not successful latency checks");
            }
            Ok(NodeTest { outbound, connect_ms, latency_ms: start.elapsed().as_millis() as u64, status })
        };
        let r = match tokio::time::timeout(timeout, attempt).await {
            Ok(r) => r,
            Err(_) => Err(anyhow!("timed out after {}ms while {stage}", timeout.as_millis())),
        };
        let health = HealthCheck::from_result(r.as_ref().map(|t| t.latency_ms).map_err(|e| anyhow!("{e:#}")));
        if let Some(error) = &health.error { warn!("health check {name}: {error}"); }
        if self.smart_node(name) { self.quality.lock().record(name, None, health.latency_ms); }
        self.latency.write().insert(name.to_string(), health);
        crate::live::policies_changed();
        r
    }

    /// Time until the test URL's status line arrives, retaining the full failure chain.
    pub(super) async fn probe(&self, option: &str, url: &str) -> HealthCheck {
        // Groups and individual nodes must measure the same request, timeout and
        // response validation. Keep the established REJECT diagnostic unchanged.
        let result = self.test_node(option, url, PROBE_TIMEOUT).await.map(|t| t.latency_ms)
            .map_err(|e| if e.to_string() == "rejected by REJECT" { anyhow!("rejected") } else { e });
        HealthCheck::from_result(result)
    }

    /// Probes every option of a group, updates an automatic group's selection, and
    /// returns each option's latency and error, or `None` for no such group.
    pub async fn check_group(self: &Arc<Self>, name: &str) -> Option<Vec<(String, HealthCheck)>> {
        self.check_group_progress(name, 4, |_, _| {}).await
    }

    /// Manual checks use a bounded worker pool and publish each completed option
    /// immediately. Automatic selection is still evaluated from the full result set.
    pub async fn check_group_progress<F>(self: &Arc<Self>, name: &str, concurrency: usize, progress: F) -> Option<Vec<(String, HealthCheck)>>
    where F: FnMut(&str, &HealthCheck) + Send {
        self.check_group_inner(name, concurrency, progress, false).await
    }

    pub(super) async fn check_group_inner<F>(self: &Arc<Self>, name: &str, concurrency: usize, mut progress: F, background: bool) -> Option<Vec<(String, HealthCheck)>>
    where F: FnMut(&str, &HealthCheck) + Send {
        let g = self.group(name).cloned()?;
        if matches!(g.kind, GroupKind::Relay | GroupKind::Subnet { .. }) {
            let result = self.probe(name, &g.url).await;
            progress(name, &result);
            return Some(vec![(name.to_string(), result)]);
        }
        let mut set = tokio::task::JoinSet::<(usize, HealthCheck)>::new();
        let mut results = vec![HealthCheck::from_result(Err(anyhow!("health check task did not complete"))); g.options.len()];
        for (i, o) in g.options.iter().enumerate() {
            if set.len() >= concurrency.clamp(1, 16) {
                match set.join_next().await {
                    Some(Ok((i, result))) => {
                        progress(&g.options[i], &result);
                        results[i] = result;
                    },
                    Some(Err(error)) => warn!("health check {name}: task failed: {error}"),
                    None => {}
                }
            }
            let (me, o, url) = (self.clone(), o.clone(), option_probe_url(&g.kind, o, &g.url));
            set.spawn(async move {
                let result = if background {
                    // JoinSet workers are separately polled tasks; they need the same
                    // cancellation barrier as their maintenance parent.
                    me.maintenance.run(me.probe(&o, &url)).await
                        .unwrap_or_else(|| HealthCheck::from_result(Err(anyhow!("router retired"))))
                } else { me.probe(&o, &url).await };
                (i, result)
            });
        }
        while let Some(joined) = set.join_next().await {
            match joined {
                Ok((i, r)) => {
                    progress(&g.options[i], &r);
                    results[i] = r;
                },
                Err(e) => warn!("health check {name}: task failed: {e}"),
            }
        }
        for (option, r) in g.options.iter().zip(&results) {
            if let Some(error) = &r.error { warn!("health check {name}: {option}: {error}"); }
        }
        {
            let mut latency = self.latency.write();
            for (o, r) in g.options.iter().zip(&results) {
                latency.insert(o.clone(), r.clone());
            }
        }
        crate::live::policies_changed();
        let current = self.selected.read()[name].clone();
        let pick = match g.kind {
            GroupKind::UrlTest { tolerance_ms } => {
                let best = g.options.iter().zip(&results).filter_map(|(o, r)| r.latency_ms.map(|ms| (o, ms))).min_by_key(|(_, ms)| *ms);
                let cur_ms = g.options.iter().position(|o| *o == current).and_then(|i| results[i].latency_ms);
                match (best, cur_ms) {
                    (Some((o, ms)), Some(cur)) if ms.saturating_add(tolerance_ms) < cur => Some(o.clone()),
                    (Some((o, _)), None) => Some(o.clone()),
                    _ => None,
                }
            }
            GroupKind::Smart { ref priorities } => self.quality.lock().candidates(&g.options, &current, None, priorities).first().cloned(),
            GroupKind::Fallback => g.options.iter().zip(&results).find(|(_, r)| r.latency_ms.is_some()).map(|(o, _)| o.clone()),
            _ => None,
        };
        let summary: Vec<String> = g
            .options
            .iter()
            .zip(&results)
            .map(|(o, r)| format!("{o}={}", r.latency_ms.map_or_else(|| format!("fail({})", short_health_error(r.error.as_deref().unwrap_or("unknown error"))), |ms| format!("{ms}ms"))))
            .collect();
        info!("health check {name}: {}", summary.join(", "));
        if let Some(p) = pick.filter(|p| *p != current) {
            info!("group {name}: {current} -> {p}");
            self.selected.write().insert(name.to_string(), p);
            self.reroute_guarded("an automatic group switched nodes");
        }
        Some(g.options.into_iter().zip(results).collect())
    }

    /// Groups needed by the active routing mode. Manual groups follow their current
    /// selection; automatic groups need all candidates to make their next choice.
    pub fn required_groups(&self) -> std::collections::HashSet<String> {
        let mut pending: Vec<String> = match self.mode() {
            Mode::Direct => Vec::new(),
            Mode::Global => vec![self.global_policy()],
            Mode::Rule => self.rules.iter().map(|r| r.policy.clone()).collect(),
        };
        let selected = self.selected.read();
        let mut required = std::collections::HashSet::new();
        while let Some(name) = pending.pop() {
            let Some(group) = self.group(&name) else { continue };
            if !required.insert(name.clone()) { continue; }
            if let GroupKind::Subnet { default, entries } = &group.kind {
                let network = self.network.read();
                pending.push(entries.iter().find(|(condition, _)| network.matches(condition)).map_or(default, |(_, policy)| policy).clone());
            } else if group.kind == GroupKind::Select {
                if let Some(option) = selected.get(&name) { pending.push(option.clone()); }
            } else { pending.extend(group.options.iter().cloned()); }
        }
        required
    }

    /// Only reachable automatic groups probe in the background. A newly selected
    /// group is checked on the next tick instead of waiting a full probe interval.
    pub fn spawn_health_checks(self: &Arc<Self>) {
        self.scripts.bind(self);
        self.scripts.start_cron(&self.maintenance.stopped);
        if !self.guard.is_empty() {
            // Keeps each guard's selected node checked, and refreshes verified nodes before
            // they expire, so guarded requests rarely wait for a check.
            let weak = Arc::downgrade(self);
            self.maintenance.spawn(async move {
                loop {
                    // Exits are measured only on a network that works (`netstate`): a check
                    // that cannot reach anything says nothing about the exit.
                    if !crate::netstate::ready() {
                        tokio::time::sleep(Duration::from_secs(1)).await;
                        continue;
                    }
                    let Some(router) = weak.upgrade() else { break };
                    let recheck = router.guard.config.recheck;
                    for index in 0..router.guard.config.defs.len() {
                        let def = &router.guard.config.defs[index];
                        let probe_target = Target::new(def.domains.first().map_or("guard.invalid", String::as_str), 443);
                        let mut nodes: Vec<String> = preview_route(async { if def.route {
                            router.guard_route_nodes(index, &probe_target).into_iter().take(1).map(|(n, _)| n).collect()
                        } else if !def.policy.is_empty() {
                            router.guard_nodes(&def.policy, &probe_target).into_iter().take(1).collect()
                        } else if !def.domains.is_empty() {
                            // Watch mode: whatever the rules would pick for the service right now.
                            router.decide_unguarded(&probe_target, &ConnInfo::default()).await.ok().map(|d| d.outbound).into_iter().collect()
                        } else { Vec::new() } }).await;
                        for node in router.guard.recently_used(index) { if !nodes.contains(&node) { nodes.push(node); } }
                        let direct = |n: &String| matches!(router.outbounds.get(n), Some(Outbound::Direct | Outbound::BoundDirect(_) | Outbound::Reject));
                        for node in nodes.iter().filter(|n| !direct(n)) {
                            let due = match router.guard.exit(index, node) {
                                None => true,
                                Some(e) if e.state == crate::guard::State::Verified => e.age() >= recheck / 2,
                                Some(e) => e.age() >= Duration::from_secs(15),
                            };
                            if due { router.guard.verify(&router, index, node).await; }
                            // Warm the independently measured UDP exit without delaying the
                            // first HTTP/3 attempt. This shares the foreground check's lock.
                            if def.udp && router.is_proxy(node) && router.udp_capability(node,443) == "supported"
                                && router.guard.allows(index,node) {
                                router.guard.refresh_datagram(&router,index,node).await;
                            }
                        }
                    }
                    drop(router);
                    tokio::time::sleep(Duration::from_secs(2)).await;
                }
            });
        }
        if !self.guard.is_empty() {
            // The last net: every connected socket on this Mac, checked for ones Sluice is not
            // carrying (`Guard::sweep`).
            let weak = Arc::downgrade(self);
            self.maintenance.spawn(async move {
                let own = std::process::id() as i32;
                loop {
                    tokio::time::sleep(Duration::from_secs(4)).await;
                    let Some(router) = weak.upgrade() else { break };
                    // First what Sluice carries: each connection checked again, independently of
                    // the decision that let it through (`Guard::audit`).
                    let live = crate::live::active();
                    let direct = |name: &str| matches!(router.outbounds.get(name), Some(Outbound::Direct | Outbound::BoundDirect(_)));
                    let violations = router.guard.audit(&live, &direct, Instant::now());
                    crate::capability::record_check("guard-routing",live.len(),violations.len(),0,0);
                    if !violations.is_empty() { crate::live::publish("guard", "{\"audit\":true}"); }
                    let Ok(flows) = tokio::task::spawn_blocking(crate::process::flows).await else { continue };
                    // Inside the system extension's sandbox the core sees only itself; the app,
                    // which sees this user's programs, sends their sockets instead (`/v1/guard/flows`).
                    let processes = flows.iter().map(|f| f.pid).collect::<std::collections::HashSet<_>>().len();
                    router.guard.note_own_view(processes, Instant::now());
                    let blind = flows.iter().all(|f| f.pid == own);
                    if blind && router.guard.fed_recently(Instant::now()) {
                        crate::capability::record_check("guard-sockets",flows.len(),0,1,0);
                        continue;
                    }
                    let fake = router.guard.fake_range;
                    if let Ok(elsewhere) = tokio::task::spawn_blocking(move || crate::sysnet::tunnel_addresses_held_elsewhere(fake)).await {
                        router.guard.note_tunnel_addresses_elsewhere(elsewhere);
                    }
                    let carried = crate::live::carried_ports();
                    let leaks = router.guard.sweep(&flows, &carried, own, crate::process::sees_all_processes(), &crate::process::path_of, Instant::now());
                    crate::capability::record_check("guard-sockets",flows.len(),leaks.len(),usize::from(!crate::process::sees_all_processes()),0);
                    if !leaks.is_empty() { crate::live::publish("guard", "{\"bypass\":true}"); }
                }
            });
        }
        // Always running: reading the network environment is for the features that need it
        // (`watches_network`), but enhanced mode's own upkeep below must not depend on them.
        // It once did: a profile without guards, scripts, subnet groups or DNS that follows the
        // network never had its scoped route repaired or its IPv6 followed.
        {
            let weak = Arc::downgrade(self);
            self.maintenance.spawn(async move {
                let mut rounds = 0u32;
                loop {
                    let Some(router) = weak.upgrade() else { break; };
                    let changed = if router.watches_network() { router.refresh_network_environment_changed().await } else { false };
                    drop(router);
                    rounds = rounds.wrapping_add(1);
                    if crate::sysnet::own_tunnel().is_none() {
                        tokio::time::sleep(Duration::from_secs(2)).await;
                        continue;
                    }
                    // Enhanced mode keeps its own connections on a default route scoped to the
                    // physical interface. Wi-Fi going down takes that route with it, and nothing
                    // puts it back when the network returns: every proxy connection then fails
                    // with "Network is unreachable" until someone asks. Check it after each
                    // change, and every 30 s in case a drop was too short to show as one.
                    if changed || rounds.is_multiple_of(15) {
                        repair_pinned_route().await;
                        let _=tokio::task::spawn_blocking(crate::sysnet::reconcile_owned_settings).await;
                    }
                    // IPv6 follows the network both ways (`sysnet::reconcile_ipv6`): a router that
                    // starts or stops handing out addresses changes no interface or router, so it
                    // is read every round, not only after a change.
                    let _ = tokio::task::spawn_blocking(crate::sysnet::reconcile_ipv6).await;
                    // Another VPN may lay its routes over enhanced mode's: take them back every
                    // few seconds, and say who it was.
                    if changed || rounds.is_multiple_of(2) { reclaim_tunnel_routes().await; }
                    tokio::time::sleep(Duration::from_secs(2)).await;
                }
            });
        }
        let weak = Arc::downgrade(self);
        self.maintenance.spawn(async move {
            let mut checked = HashMap::<String, Instant>::new();
            let mut running = std::collections::HashSet::new();
            let mut tasks = tokio::task::JoinSet::new();
            loop {
                while let Some(result) = tasks.try_join_next() {
                    if let Ok(name) = result { running.remove(&name); }
                }
                // Latency tests wait for a network that works: on one that does not, every
                // node would fail and the automatic groups would pick from noise.
                if !crate::netstate::ready() {
                    tokio::time::sleep(Duration::from_secs(1)).await;
                    continue;
                }
                let Some(router) = weak.upgrade() else { break };
                let needed = router.required_groups();
                checked.retain(|name, _| needed.contains(name));
                for group in router.groups.iter().filter(|g| !matches!(g.kind, GroupKind::Select | GroupKind::Relay | GroupKind::Subnet { .. }) && needed.contains(&g.name)) {
                    if running.contains(&group.name) || checked.get(&group.name).is_some_and(|last| last.elapsed().as_secs() < group.interval_secs) { continue; }
                    let (name, owner) = (group.name.clone(), router.clone());
                    let maintenance = router.maintenance.clone();
                    checked.insert(name.clone(), Instant::now()); running.insert(name.clone());
                    tasks.spawn(async move {
                        maintenance.run(owner.check_group_inner(&name, 4, |_, _| {}, true)).await;
                        name
                    });
                }
                drop(router);
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
        });
    }
}
