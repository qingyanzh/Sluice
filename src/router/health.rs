//! Node tests and the background health checks of automatic groups.
use super::*;

/// How often the guard looks at every connected socket on this Mac, when looking is quick.
const SWEEP_EVERY: Duration = Duration::from_secs(4);

/// The wait after a look that took `took`: longer after a slow one, so that it takes a twentieth
/// of one CPU core, but never so long that the guard's own view goes stale
/// (`Guard::sees_for_itself`).
fn sweep_pause(took: Duration) -> Duration {
    (took * 20).clamp(SWEEP_EVERY, Duration::from_secs(10))
}

#[test]
fn a_slow_look_at_the_sockets_waits_longer_before_the_next() {
    assert_eq!(sweep_pause(Duration::from_millis(30)), SWEEP_EVERY);
    assert_eq!(sweep_pause(Duration::from_millis(400)), Duration::from_secs(8));
    assert_eq!(sweep_pause(Duration::from_secs(3)), Duration::from_secs(10));
}

impl Router {
    /// A script requests a background check, owned by this active configuration.
    pub(crate) fn request_script_retest(self: &Arc<Self>, name: &str, runtime: &tokio::runtime::Handle) -> bool {
        if self.group(name).is_none() || self.maintenance.stopped.is_cancelled() {
            return false;
        }
        if !self.script_retests.lock().insert(name.to_string()) {
            return true;
        }
        struct Pending {
            router: Arc<Router>,
            group: String,
        }
        impl Drop for Pending {
            fn drop(&mut self) {
                self.router.script_retests.lock().remove(&self.group);
            }
        }
        let pending = Pending { router: self.clone(), group: name.to_string() };
        let maintenance = self.maintenance.clone();
        runtime.spawn(async move {
            maintenance
                .run(async move {
                    let _pending = pending;
                    crate::netstate::wait_ready().await;
                    _pending.router.check_group_inner(&_pending.group, 4, |_, _, _| {}, crate::stats::node_tests::Source::Script).await;
                })
                .await;
        });
        true
    }

    pub fn test_url(&self, name: &str) -> &str {
        let group = self
            .group(name)
            .or_else(|| self.groups.iter().find(|g| g.kind != GroupKind::Select && g.options.iter().any(|o| o == name)))
            .or_else(|| self.groups.iter().find(|g| g.options.iter().any(|o| o == name)));
        match group {
            // The same target a group test uses for it (`option_probe_url`).
            Some(g) if g.kind == GroupKind::Select && name.eq_ignore_ascii_case("DIRECT") && g.url == crate::config::DEFAULT_TEST_URL => DIRECT_PROBE_URL,
            Some(g) => g.url.as_str(),
            None if name.eq_ignore_ascii_case("DIRECT") => DIRECT_PROBE_URL,
            None => crate::config::DEFAULT_TEST_URL,
        }
    }

    /// Tests one node or group through its current selection, and records the outcome: as the
    /// option's health-check result, and in the test history (`stats::node_tests`) as asked by
    /// `source`. Every entry point (manual, background, script, API, CLI) comes through here.
    ///
    /// Three readings (`Readings`): the proxy tunnel open, the first response's status line, and
    /// the round trip of a second request on the same connection. A test fails, or times out, on
    /// the first request alone; the second only adds the round trip or says why there is none.
    ///
    /// `DIRECT_PROBE_URL` stands for "a site any direct connection reaches": the sites in
    /// `DIRECT_PROBE_SITES` are tested at once and the first to pass counts,
    /// so DIRECT reads its real latency both where Apple's servers are near and where they are far.
    pub async fn test_node(&self, name: &str, url: &str, timeout: Duration, source: crate::stats::node_tests::Source) -> Result<NodeTest> {
        let r =
            if url == DIRECT_PROBE_URL { self.measure_direct_sites(name, &DIRECT_PROBE_SITES, timeout).await } else { self.measure(name, url, timeout).await };
        if let Err(e) = &r {
            if e.to_string().starts_with("no such node or group") {
                return r;
            }
        }
        let health = HealthCheck::from_result(r.as_ref().map(|t| t.readings.clone()).map_err(|e| anyhow!("{e:#}")));
        if let Some(error) = &health.error {
            warn!("health check {name}: {error}");
        }
        // Smart groups model real connections' first responses; a test's first response is the same figure.
        if self.smart_node(name) {
            self.quality.lock().record(name, None, health.readings.as_ref().map(|r| r.first_response_ms));
        }
        let readings = health.readings.clone();
        let history = self.test_history();
        history.record(crate::stats::node_tests::Record {
            time_ms: history.now_ms(),
            node: name.to_string(),
            identity: self.node_identity(name),
            source,
            test_url: r.as_ref().map_or(url, |t| t.url.as_str()).to_string(),
            outbound: r.as_ref().ok().map(|t| t.outbound.clone()).or_else(|| self.resolve(name).ok()),
            ok: readings.is_some(),
            connect_ms: readings.as_ref().map(|r| r.connect_ms),
            first_response_ms: readings.as_ref().map(|r| r.first_response_ms),
            rtt_ms: readings.as_ref().and_then(|r| r.rtt_ms),
            rtt_unavailable: readings.as_ref().and_then(|r| r.rtt_unavailable.clone()),
            error: health.error.as_deref().map(short_health_error),
        });
        self.latency.write().insert(name.to_string(), health);
        crate::live::policies_changed();
        r
    }

    /// Races the DIRECT sites: the first to pass counts, round trip or not (the nearer site
    /// answers first; waiting for one with a round trip would report a far site, or a blocked
    /// one's full timeout). When all fail, the last failure.
    pub(super) async fn measure_direct_sites(&self, name: &str, sites: &[&str], timeout: Duration) -> Result<NodeTest> {
        let attempts = sites.iter().map(|site| Box::pin(self.measure(name, site, timeout)));
        futures_util::future::select_ok(attempts).await.map(|(test, _)| test)
    }

    /// One test against `url`, recording nothing. The whole test, both requests, fits in `timeout`.
    pub(super) async fn measure(&self, name: &str, url: &str, timeout: Duration) -> Result<NodeTest> {
        if !self.network_initialized.load(std::sync::atomic::Ordering::Acquire) {
            self.update_network_environment(false).await;
        }
        if !self.outbounds.contains_key(name) && self.group(name).is_none() {
            bail!("no such node or group {name:?}");
        }
        let start = tokio::time::Instant::now();
        let deadline = start + timeout;
        let elapsed = || start.elapsed().as_millis() as u64;
        let mut stage = "connecting to node (DNS, TCP and proxy handshake)";
        let first = async {
            let (target, path) = parse_test_url(url)?;
            let outbound = self.resolve(name)?;
            let mut s = self.open_raw(&outbound, &target).await?.ok_or_else(|| anyhow!("rejected by {outbound}"))?;
            let connect_ms = elapsed();
            if url.starts_with("https://") {
                stage = "establishing HTTPS to test target";
                #[cfg(test)]
                let trust_any = self.test_trust_probe_certificates.load(std::sync::atomic::Ordering::Relaxed);
                #[cfg(not(test))]
                let trust_any = false;
                let (connector, name) = crate::proxy::trojan::tls_client(&target.host_str(), None, trust_any)?;
                s = Box::new(connector.connect(name, s).await.context("probe HTTPS handshake")?);
            }
            stage = "writing test request";
            let host = target.host_str();
            // HTTP/1.1 keeps the connection open unless either side says otherwise.
            s.write_all(format!("HEAD {path} HTTP/1.1\r\nHost: {host}\r\n\r\n").as_bytes()).await?;
            s.flush().await?;
            stage = "waiting for HTTP response from test target";
            let mut buffer = Vec::new();
            let status = read_status_line(&mut s, &mut buffer).await?;
            let first_response_ms = elapsed();
            if !(200..300).contains(&status) {
                bail!("probe returned HTTP {status} via {outbound}; redirect, authentication and error responses are not successful latency checks");
            }
            Ok((outbound, s, buffer, path, host, connect_ms, first_response_ms, status))
        };
        let (outbound, mut s, mut buffer, path, host, connect_ms, first_response_ms, status) = match tokio::time::timeout_at(deadline, first).await {
            Ok(r) => r?,
            Err(_) => bail!("timed out after {}ms while {stage}", timeout.as_millis()),
        };
        // The test has passed. The rest of the head and the second request get a budget of their
        // own, short against the first response (a round trip takes less than the whole first
        // request), so a server that holds the connection does not keep a group test waiting for
        // the full timeout. Running out only means no round trip.
        let budget = Duration::from_millis(first_response_ms.saturating_mul(2)).max(SECOND_REQUEST_FLOOR);
        let second_deadline = deadline.min(tokio::time::Instant::now() + budget);
        let second = async {
            let head = response_head(&mut s, &mut buffer).await?;
            if let Some(refusal) = reuse_refusal(&head) {
                return Err(refusal);
            }
            let sent = tokio::time::Instant::now();
            let closed = |e: std::io::Error| format!("the server closed the connection before a second request ({e})");
            s.write_all(format!("HEAD {path} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n").as_bytes()).await.map_err(closed)?;
            s.flush().await.map_err(closed)?;
            let status = read_status_line(&mut s, &mut buffer).await.map_err(|e| {
                if e.downcast_ref::<std::io::Error>().is_some_and(|e| e.kind() == std::io::ErrorKind::UnexpectedEof) {
                    "the server closed the connection instead of answering a second request".to_string()
                } else {
                    format!("the second request failed: {e:#}")
                }
            })?;
            let ms = sent.elapsed().as_millis() as u64;
            if !(200..300).contains(&status) {
                return Err(format!("the second request was answered HTTP {status}"));
            }
            Ok(ms)
        };
        let (rtt_ms, rtt_unavailable) = match tokio::time::timeout_at(second_deadline, second).await {
            Ok(Ok(ms)) => (Some(ms), None),
            Ok(Err(reason)) => (None, Some(reason)),
            Err(_) => (
                None,
                Some(format!(
                    "the rest of the first response and a second one took longer than {}ms",
                    (second_deadline - (start + Duration::from_millis(first_response_ms))).as_millis()
                )),
            ),
        };
        Ok(NodeTest { outbound, readings: Readings { connect_ms, first_response_ms, rtt_ms, rtt_unavailable }, status, url: url.to_string() })
    }

    /// One option's check, as groups run it: same request, timeout and validation as a node test.
    pub(super) async fn probe(&self, option: &str, url: &str, source: crate::stats::node_tests::Source) -> HealthCheck {
        // Keep the established REJECT diagnostic unchanged.
        let result = self.test_node(option, url, PROBE_TIMEOUT, source).await.map(|t| t.readings).map_err(|e| {
            if e.to_string() == "rejected by REJECT" {
                anyhow!("rejected")
            } else {
                e
            }
        });
        HealthCheck::from_result(result)
    }

    /// Probes every option of a group, updates an automatic group's selection, and
    /// returns each option's readings and error, or `None` for no such group.
    pub async fn check_group(self: &Arc<Self>, name: &str, source: crate::stats::node_tests::Source) -> Option<Vec<(String, HealthCheck)>> {
        self.check_group_progress(name, 4, source, |_, _, _| {}).await
    }

    /// Manual checks use a bounded worker pool and publish each completed option
    /// immediately, with how many of the group's options are done (`GroupProgress`).
    /// Automatic selection is still evaluated from the full result set.
    pub async fn check_group_progress<F>(
        self: &Arc<Self>,
        name: &str,
        concurrency: usize,
        source: crate::stats::node_tests::Source,
        progress: F,
    ) -> Option<Vec<(String, HealthCheck)>>
    where
        F: FnMut(&str, &HealthCheck, GroupProgress) + Send,
    {
        self.check_group_inner(name, concurrency, progress, source).await
    }

    pub(super) async fn check_group_inner<F>(
        self: &Arc<Self>,
        name: &str,
        concurrency: usize,
        mut progress: F,
        source: crate::stats::node_tests::Source,
    ) -> Option<Vec<(String, HealthCheck)>>
    where
        F: FnMut(&str, &HealthCheck, GroupProgress) + Send,
    {
        use crate::stats::node_tests::Source;
        let background = matches!(source, Source::Background | Source::Script);
        let g = self.group(name).cloned()?;
        if matches!(g.kind, GroupKind::Relay | GroupKind::Subnet { .. }) {
            let result = self.probe(name, &g.url, source).await;
            progress(name, &result, GroupProgress { done: 1, total: 1 });
            return Some(vec![(name.to_string(), result)]);
        }
        let mut set = tokio::task::JoinSet::<(usize, HealthCheck)>::new();
        let mut results = vec![HealthCheck::from_result(Err(anyhow!("health check task did not complete"))); g.options.len()];
        let total = g.options.len();
        let mut done = 0;
        for (i, o) in g.options.iter().enumerate() {
            if set.len() >= concurrency.clamp(1, 16) {
                match set.join_next().await {
                    Some(Ok((i, result))) => {
                        done += 1;
                        progress(&g.options[i], &result, GroupProgress { done, total });
                        results[i] = result;
                    }
                    Some(Err(error)) => warn!("health check {name}: task failed: {error}"),
                    None => {}
                }
            }
            let (me, o, url) = (self.clone(), o.clone(), option_probe_url(&g.kind, o, &g.url));
            set.spawn(async move {
                let result = if background {
                    // JoinSet workers are separately polled tasks; they need the same
                    // cancellation barrier as their maintenance parent.
                    me.maintenance.run(me.probe(&o, &url, source)).await.unwrap_or_else(|| HealthCheck::from_result(Err(anyhow!("router retired"))))
                } else {
                    me.probe(&o, &url, source).await
                };
                (i, result)
            });
        }
        while let Some(joined) = set.join_next().await {
            match joined {
                Ok((i, r)) => {
                    done += 1;
                    progress(&g.options[i], &r, GroupProgress { done, total });
                    results[i] = r;
                }
                Err(e) => warn!("health check {name}: task failed: {e}"),
            }
        }
        for (option, r) in g.options.iter().zip(&results) {
            if let Some(error) = &r.error {
                warn!("health check {name}: {option}: {error}");
            }
        }
        {
            let mut latency = self.latency.write();
            for (o, r) in g.options.iter().zip(&results) {
                latency.insert(o.clone(), r.clone());
            }
        }
        crate::live::policies_changed();
        let current = self.selected.read()[name].clone();
        // The reading the summary shows: what a url-test group compares, else the first response.
        let mut shown = crate::config::LatencyMetric::FirstResponse;
        let pick = match g.kind {
            GroupKind::UrlTest { tolerance_ms, metric } => {
                shown = url_test_metric(metric, &results);
                url_test_pick(&g.options, &results, &current, tolerance_ms, shown)
            }
            GroupKind::Smart { ref priorities } => self.quality.lock().candidates(&g.options, &current, None, priorities).first().cloned(),
            GroupKind::Fallback => g.options.iter().zip(&results).find(|(_, r)| r.passed()).map(|(o, _)| o.clone()),
            _ => None,
        };
        let summary: Vec<String> = g
            .options
            .iter()
            .zip(&results)
            .map(|(o, r)| {
                format!(
                    "{o}={}",
                    match (&r.readings, r.reading(shown)) {
                        (None, _) => format!("fail({})", short_health_error(r.error.as_deref().unwrap_or("unknown error"))),
                        (Some(_), Some(ms)) => format!("{ms}ms"),
                        (Some(readings), None) => format!("{}ms first response, no round trip", readings.first_response_ms),
                    }
                )
            })
            .collect();
        info!("health check {name} ({}): {}", shown.name(), summary.join(", "));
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
            if !required.insert(name.clone()) {
                continue;
            }
            if let GroupKind::Subnet { default, entries } = &group.kind {
                let network = self.network.read();
                pending.push(entries.iter().find(|(condition, _)| network.matches(condition)).map_or(default, |(_, policy)| policy).clone());
            } else if group.kind == GroupKind::Select {
                if let Some(option) = selected.get(&name) {
                    pending.push(option.clone());
                }
            } else {
                pending.extend(group.options.iter().cloned());
            }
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
                        let mut nodes: Vec<String> = preview_route(async {
                            if def.route {
                                router.guard_route_nodes(index, &probe_target).into_iter().take(1).map(|(n, _)| n).collect()
                            } else if !def.policy.is_empty() {
                                router.guard_nodes(&def.policy, &probe_target).into_iter().take(1).collect()
                            } else if !def.domains.is_empty() {
                                // Watch mode: whatever the rules would pick for the service right now.
                                router.decide_unguarded(&probe_target, &ConnInfo::default()).await.ok().map(|d| d.outbound).into_iter().collect()
                            } else {
                                Vec::new()
                            }
                        })
                        .await;
                        for node in router.guard.recently_used(index) {
                            if !nodes.contains(&node) {
                                nodes.push(node);
                            }
                        }
                        let direct = |n: &String| matches!(router.outbounds.get(n), Some(Outbound::Direct | Outbound::BoundDirect(_) | Outbound::Reject));
                        for node in nodes.iter().filter(|n| !direct(n)) {
                            let due = match router.guard.exit(index, node) {
                                None => true,
                                Some(e) if e.state == crate::guard::State::Verified => e.age() >= recheck / 2,
                                Some(e) => e.age() >= Duration::from_secs(15),
                            };
                            if due {
                                router.guard.verify(&router, index, node).await;
                            }
                            // Warm the independently measured UDP exit without delaying the
                            // first HTTP/3 attempt. This shares the foreground check's lock.
                            if def.udp && router.is_proxy(node) && router.udp_capability(node, 443) == "supported" && router.guard.allows(index, node) {
                                router.guard.refresh_datagram(&router, index, node).await;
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
                let mut pause = SWEEP_EVERY;
                loop {
                    tokio::time::sleep(pause).await;
                    let Some(router) = weak.upgrade() else { break };
                    // First what Sluice carries: each connection checked again, independently of
                    // the decision that let it through (`Guard::audit`).
                    let live = crate::live::active();
                    let direct = |name: &str| matches!(router.outbounds.get(name), Some(Outbound::Direct | Outbound::BoundDirect(_)));
                    let violations = router.guard.audit(&live, &direct, Instant::now());
                    crate::capability::record_check("guard-routing", live.len(), violations.len(), 0, 0);
                    if !violations.is_empty() {
                        crate::live::publish("guard", "{\"audit\":true}");
                    }
                    let began = Instant::now();
                    let Ok(flows) = tokio::task::spawn_blocking(crate::process::flows).await else { continue };
                    pause = sweep_pause(began.elapsed());
                    // Inside the system extension's sandbox the core sees only itself; the app,
                    // which sees this user's programs, sends their sockets instead (`/v1/guard/flows`).
                    let processes = flows.iter().map(|f| f.pid).collect::<std::collections::HashSet<_>>().len();
                    // The core itself, which `flows` leaves out, counts as one it saw.
                    router.guard.note_own_view(processes + 1, Instant::now());
                    let blind = flows.iter().all(|f| f.pid == own);
                    if blind && router.guard.fed_recently(Instant::now()) {
                        crate::capability::record_check("guard-sockets", flows.len(), 0, 1, 0);
                        continue;
                    }
                    let fake = router.guard.fake_range;
                    if let Ok(elsewhere) = tokio::task::spawn_blocking(move || crate::sysnet::tunnel_addresses_held_elsewhere(fake)).await {
                        router.guard.note_tunnel_addresses_elsewhere(elsewhere);
                    }
                    let carried = crate::live::carried_ports();
                    let leaks = router.guard.sweep(&flows, &carried, own, crate::process::sees_all_processes(), &crate::process::path_of, Instant::now());
                    crate::capability::record_check("guard-sockets", flows.len(), leaks.len(), usize::from(!crate::process::sees_all_processes()), 0);
                    if !leaks.is_empty() {
                        crate::live::publish("guard", "{\"bypass\":true}");
                    }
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
                    let Some(router) = weak.upgrade() else {
                        break;
                    };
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
                        let _ = tokio::task::spawn_blocking(crate::sysnet::reconcile_owned_settings).await;
                    }
                    // IPv6 follows the network both ways (`sysnet::reconcile_ipv6`): a router that
                    // starts or stops handing out addresses changes no interface or router, so it
                    // is read every round, not only after a change.
                    let _ = tokio::task::spawn_blocking(crate::sysnet::reconcile_ipv6).await;
                    // Another VPN may lay its routes over enhanced mode's: take them back every
                    // few seconds, and say who it was.
                    if changed || rounds.is_multiple_of(2) {
                        reclaim_tunnel_routes().await;
                    }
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
                    if let Ok(name) = result {
                        running.remove(&name);
                    }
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
                for group in router
                    .groups
                    .iter()
                    .filter(|g| !matches!(g.kind, GroupKind::Select | GroupKind::Relay | GroupKind::Subnet { .. }) && needed.contains(&g.name))
                {
                    if running.contains(&group.name) || checked.get(&group.name).is_some_and(|last| last.elapsed().as_secs() < group.interval_secs) {
                        continue;
                    }
                    let (name, owner) = (group.name.clone(), router.clone());
                    let maintenance = router.maintenance.clone();
                    checked.insert(name.clone(), Instant::now());
                    running.insert(name.clone());
                    tasks.spawn(async move {
                        maintenance.run(owner.check_group_inner(&name, 4, |_, _, _| {}, crate::stats::node_tests::Source::Background)).await;
                        name
                    });
                }
                drop(router);
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
        });
    }
}

/// The reading a url-test group compares this round: its own, unless fewer than half of the
/// options that passed have it (a test target that does not keep connections open, or a round in
/// which second requests ran out of time), then the first response for all. Readings are never
/// mixed within one comparison.
pub(super) fn url_test_metric(metric: crate::config::LatencyMetric, results: &[HealthCheck]) -> crate::config::LatencyMetric {
    let passed = results.iter().filter(|r| r.passed()).count();
    let comparable = results.iter().filter(|r| r.reading(metric).is_some()).count();
    if comparable > 0 && comparable * 2 >= passed {
        metric
    } else {
        crate::config::LatencyMetric::FirstResponse
    }
}

/// The lowest reading wins, but the current option is kept unless the winner is better by more
/// than `tolerance_ms` in that same reading. A current option that passed without this reading is
/// kept too: one round without a round trip is no reason to leave it. Only a current option that
/// failed (or is gone) gives way to the best compared one.
pub(super) fn url_test_pick(
    options: &[String],
    results: &[HealthCheck],
    current: &str,
    tolerance_ms: u64,
    metric: crate::config::LatencyMetric,
) -> Option<String> {
    let best = options.iter().zip(results).filter_map(|(o, r)| r.reading(metric).map(|ms| (o, ms))).min_by_key(|(_, ms)| *ms);
    let current = options.iter().position(|o| o == current).map(|i| &results[i]);
    match (best, current) {
        (Some((o, ms)), Some(cur)) => match cur.reading(metric) {
            Some(cur_ms) if ms.saturating_add(tolerance_ms) < cur_ms => Some(o.clone()),
            None if !cur.passed() => Some(o.clone()),
            _ => None,
        },
        (Some((o, _)), None) => Some(o.clone()),
        _ => None,
    }
}

/// Reads until the status line is in `buffer` and returns its code. `buffer` keeps every byte
/// read, the rest of the head included.
async fn read_status_line(s: &mut BoxStream, buffer: &mut Vec<u8>) -> Result<u16> {
    buffer.clear();
    while buffer.len() < 12 {
        let mut chunk = [0u8; 1024];
        let n = s.read(&mut chunk).await?;
        if n == 0 {
            return Err(std::io::Error::from(std::io::ErrorKind::UnexpectedEof).into());
        }
        buffer.extend_from_slice(&chunk[..n]);
    }
    if !buffer.starts_with(b"HTTP/1.") {
        bail!("not an HTTP response");
    }
    Ok(std::str::from_utf8(&buffer[9..12]).ok().and_then(|c| c.parse().ok()).unwrap_or(0))
}

/// Reads the rest of a response head (a HEAD response has no body) and returns it. Bytes after
/// the head would belong to no request and make the connection unusable for another.
pub(super) async fn response_head(s: &mut BoxStream, buffer: &mut Vec<u8>) -> std::result::Result<String, String> {
    const LIMIT: usize = 16 * 1024;
    loop {
        if let Some(end) = buffer.windows(4).position(|w| w == b"\r\n\r\n") {
            if end + 4 != buffer.len() {
                return Err("the server sent more than the response head".into());
            }
            return Ok(String::from_utf8_lossy(&buffer[..end]).into_owned());
        }
        if buffer.len() > LIMIT {
            return Err("the response head is longer than 16 KiB".into());
        }
        let mut chunk = [0u8; 1024];
        match s.read(&mut chunk).await {
            Ok(0) => return Err("the server closed the connection after the first response".into()),
            Ok(n) => buffer.extend_from_slice(&chunk[..n]),
            Err(e) => return Err(format!("reading the first response failed ({e})")),
        }
    }
}

/// Why a connection cannot take a second request after this response head, if it cannot.
pub(super) fn reuse_refusal(head: &str) -> Option<String> {
    let connection: Vec<String> = head
        .lines()
        .skip(1)
        .filter_map(|line| line.split_once(':'))
        .filter(|(name, _)| name.trim().eq_ignore_ascii_case("connection"))
        .flat_map(|(_, value)| value.split(',').map(|v| v.trim().to_ascii_lowercase()).collect::<Vec<_>>())
        .collect();
    if connection.iter().any(|v| v == "close") {
        return Some("the server closes the connection after each response (Connection: close)".into());
    }
    if head.starts_with("HTTP/1.0") && !connection.iter().any(|v| v == "keep-alive") {
        return Some("the server answers HTTP/1.0 without keep-alive".into());
    }
    None
}

/// The least time the rest of the first response and the second request get after a first response.
const SECOND_REQUEST_FLOOR: Duration = Duration::from_millis(500);
