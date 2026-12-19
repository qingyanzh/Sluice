//! The guard's two last nets: auditing carried connections and sweeping this Mac's sockets.

use super::*;

impl Guard {
    /// Judges every carried connection again, apart from the decision that let it through, and
    /// closes the ones that do not follow the guard. Returns what it closed.
    pub fn audit(&self, conns: &[Arc<crate::live::LiveConn>], direct: &dyn Fn(&str) -> bool, now: Instant) -> Vec<Violation> {
        let mut found = Vec::new();
        let mut checked = 0;
        for conn in conns {
            let m = &conn.meta;
            if conn.is_closed() || m.client.internal || m.outbound == "REJECT" {
                continue;
            }
            checked += 1;
            let carried = m.guard.as_deref().and_then(|name| self.config.defs.iter().position(|d| d.name == name));
            let expected = self.expected_guard(m, now);
            let Some(index) = carried.or(expected.map(|(i, _)| i)) else { continue };
            let bad_exit = |i: usize| self.exit(i, &m.outbound).is_some_and(|e| matches!(e.state, State::Mismatch | State::Unstable | State::Leak));
            let kind = if carried.is_none() {
                "unguarded"
            } else if direct(&m.outbound) {
                "direct"
            } else if matches!(m.network, "UDP" | "QUIC") && !self.datagram_allows(index, &m.outbound, &m.target) {
                "udp"
            } else if bad_exit(index) || expected.is_some_and(|(i, _)| i != index && bad_exit(i)) {
                "exit"
            } else {
                continue;
            };
            conn.close();
            let why = expected.map_or("guard", |(_, why)| why);
            log::warn!(
                "egress guard {} audit: closed {} via {} from {}: {kind} ({why})",
                self.config.defs[index].name,
                m.target,
                m.outbound,
                m.client.path.as_deref().or(m.process.as_deref()).unwrap_or("unknown")
            );
            found.push(Violation {
                index,
                kind,
                why,
                target: m.target.clone(),
                process: m.process.clone(),
                path: m.client.path.clone(),
                outbound: m.outbound.clone(),
                time_ms: crate::live::now_ms(),
            });
        }
        let mut monitor = self.monitor.lock();
        monitor.audited += checked;
        monitor.carried = checked as usize;
        monitor.violation_total += found.len() as u64;
        monitor.violations.extend(found.iter().cloned());
        let excess = monitor.violations.len().saturating_sub(40);
        monitor.violations.drain(..excess);
        found
    }

    /// The guard a carried connection belongs to, worked out on its own: the same facts as the
    /// routing decision (names, addresses, the program) but not the same code, so a mistake in
    /// one shows up in the other.
    pub(super) fn expected_guard(&self, m: &crate::live::ConnMeta, now: Instant) -> Option<(usize, &'static str)> {
        let (host, port) = split_target(&m.target);
        // In the order `Router::guard_match` judges: the name the connection carries (when it
        // differs from the target), then the target itself.
        let carried = m.name.as_deref().filter(|name| !name.eq_ignore_ascii_case(&host));
        let found = carried.into_iter().chain([host.as_str()]).find_map(|subject| self.expected_for(subject, port, m, now));
        found
    }

    /// The guard for a connection to `subject` (a name or an address) on `port`, judged
    /// independently of `matches_full`.
    fn expected_for(&self, subject: &str, port: u16, m: &crate::live::ConnMeta, now: Instant) -> Option<(usize, &'static str)> {
        let subject = subject.trim_end_matches('.').to_ascii_lowercase();
        let ip = subject.parse::<IpAddr>().ok();
        let under = |name: &str, suffix: &str| {
            let s = suffix.trim_start_matches('.').to_ascii_lowercase();
            name == s || name.ends_with(&format!(".{s}"))
        };
        match ip {
            None => {
                if let Some(i) = self.config.defs.iter().position(|d| d.domains.iter().any(|s| under(&subject, s))) {
                    return Some((i, "domain"));
                }
            }
            Some(ip) => {
                if let Some(i) = self.config.defs.iter().position(|d| d.ips.iter().any(|net| net.contains(&ip))) {
                    return Some((i, "address"));
                }
            }
        }
        let path = m.client.path.as_deref()?;
        let exe = format!("exe:{}", path.rsplit('/').next().unwrap_or(path).to_ascii_lowercase());
        let bundle = self.bundle_of(path);
        let script = m.client.pid.and_then(|pid| script_identity(path, pid));
        let team = if self.config.defs.iter().any(|d| !d.teams.is_empty()) { self.team_of(path) } else { None };
        for (i, d) in self.config.defs.iter().enumerate() {
            if !d.ports.is_empty() && !d.ports.contains(&port) {
                continue;
            }
            let named = d.apps.iter().any(|a| Some(a) == bundle.as_ref() || Some(a) == script.as_ref() || *a == exe)
                || team.as_ref().is_some_and(|t| d.teams.contains(t));
            if named {
                return Some((i, "app"));
            }
        }
        let key = bundle.clone().or_else(|| script.clone()).unwrap_or_else(|| path.to_string());
        if let Some(s) = self.suspects.lock().get(&key) {
            if now.saturating_duration_since(s.last) < SUSPECT_WINDOW {
                return Some((s.index, "suspect"));
            }
        }
        if ip.is_some() {
            return None;
        }
        let visits = self.visits.lock();
        for (i, d) in self.config.defs.iter().enumerate() {
            let recent = visits.get(&(path.to_string(), i)).is_some_and(|at| now.saturating_duration_since(*at) < COMPANION_WINDOW);
            if recent && d.companions.iter().any(|s| under(&subject, s)) {
                return Some((i, "companion"));
            }
        }
        None
    }

    /// One sweep of every connected socket on this Mac. `carried` holds the local ports
    /// (TCP or UDP) of the connections Sluice carries; `paths` names a process.
    pub fn sweep(
        &self,
        flows: &[crate::process::Flow],
        carried: &std::collections::HashSet<(bool, u16)>,
        own_pid: i32,
        sees_all: bool,
        paths: &dyn Fn(i32) -> Option<String>,
        now: Instant,
    ) -> Vec<Bypass> {
        let mut monitor = self.monitor.lock();
        monitor.sweeps += 1;
        monitor.sees_all = sees_all;
        monitor.processes = flows.iter().map(|f| f.pid).collect::<std::collections::HashSet<_>>().len();
        let live: std::collections::HashSet<_> = flows.iter().copied().collect();
        monitor.pending.retain(|f, _| live.contains(f));
        monitor.counted.retain(|f, _| live.contains(f));
        let now_ms = crate::live::now_ms();
        let elsewhere = self.tunnel_addresses_elsewhere.lock().clone();
        let mut found = Vec::new();
        for flow in flows {
            // A socket bound to the tunnel's address can only leave through Sluice: one this
            // core does not carry was opened through a core before a restart and is dead.
            // Not when another interface holds the same address (another app's TUN on
            // 198.18.0.1): then only what Sluice carries is Sluice's.
            let ours = in_tunnel(flow.local.ip(), self.fake_range) && !elsewhere.contains(&crate::process::canonical(flow.local.ip()));
            if flow.pid == own_pid || !leaves_for_internet(flow.remote.ip(), self.fake_range) || ours || carried.contains(&(flow.udp, flow.local.port())) {
                monitor.pending.remove(flow);
                continue;
            }
            let first = *monitor.pending.entry(*flow).or_insert(now);
            if now.saturating_duration_since(first) < BYPASS_GRACE {
                continue;
            }
            // Judged before and nothing could have changed the verdict: no need to look up the
            // program again (its identity can cost a sysctl and a path resolution per socket).
            let epoch = self.suspect_epoch.load(std::sync::atomic::Ordering::Acquire);
            if monitor.counted.get(flow).is_some_and(|(index, at)| index.is_some() || *at == epoch) {
                continue;
            }
            let path = paths(flow.pid);
            // Sluice's own app and helpers reach the internet for themselves.
            if path.as_deref().is_some_and(|p| p.contains("/Sluice.app/") || p.contains("/SluiceHelper")) {
                continue;
            }
            let index = self.leak_guard(flow, path.as_deref(), now);
            if monitor.counted.insert(*flow, (index, epoch)).map(|(before, _)| before) == Some(index) {
                continue;
            }
            let process = path.as_deref().map_or_else(|| format!("pid {}", flow.pid), |p| p.rsplit('/').next().unwrap_or(p).to_string());
            let bypass =
                Bypass { index, process, path: path.clone(), pid: flow.pid, remote: flow.remote, udp: flow.udp, first_ms: now_ms, last_ms: now_ms, count: 1 };
            match index {
                Some(index) => {
                    log::warn!(
                        "egress guard {}: {} (pid {}) reached {} {} without passing through Sluice",
                        self.config.defs[index].name,
                        bypass.process,
                        flow.pid,
                        if flow.udp { "udp" } else { "tcp" },
                        flow.remote
                    );
                    if let Some(known) = monitor.leaks.iter_mut().find(|b| b.index == Some(index) && b.path == path && b.remote.ip() == flow.remote.ip()) {
                        known.last_ms = now_ms;
                        known.count += 1;
                    } else {
                        monitor.leaks.push(bypass.clone());
                        if monitor.leaks.len() > 40 {
                            monitor.leaks.remove(0);
                        }
                    }
                    found.push(bypass);
                }
                None => {
                    let key = path.clone().unwrap_or_else(|| bypass.process.clone());
                    let entry = monitor.others.entry(key).or_insert(bypass);
                    entry.last_ms = now_ms;
                    entry.remote = flow.remote;
                    if entry.first_ms != now_ms {
                        entry.count += 1;
                    }
                    if monitor.others.len() > 200 {
                        if let Some(oldest) = monitor.others.iter().min_by_key(|(_, b)| b.last_ms).map(|(k, _)| k.clone()) {
                            monitor.others.remove(&oldest);
                        }
                    }
                }
            }
        }
        found
    }

    /// The sockets the app sees, swept like the core's own (`POST /v1/guard/flows`): `{"flows":
    /// [{"udp":false,"local":"ip:port","remote":"ip:port","pid":1,"path":"/…"}]}`.
    pub fn sweep_fed(&self, body: &str, now: Instant) -> anyhow::Result<Vec<Bypass>> {
        #[derive(serde::Deserialize)]
        struct Fed {
            udp: bool,
            local: SocketAddr,
            remote: SocketAddr,
            pid: i32,
            path: Option<String>,
        }
        #[derive(serde::Deserialize)]
        struct Body {
            flows: Vec<Fed>,
        }
        let body: Body = serde_json::from_str(body)?;
        // The core sees for itself: the app's list is not needed, and would hide its own view.
        if self.sees_for_itself(now) {
            return Ok(Vec::new());
        }
        let paths: HashMap<i32, String> = body.flows.iter().filter_map(|f| Some((f.pid, f.path.clone()?))).collect();
        let flows: Vec<crate::process::Flow> = body
            .flows
            .iter()
            .map(|f| {
                // `::ffff:a.b.c.d` is an IPv4 peer, judged as one (the core's own sweep does the same).
                let plain = |a: SocketAddr| SocketAddr::new(crate::process::canonical(a.ip()), a.port());
                crate::process::Flow { udp: f.udp, local: plain(f.local), remote: plain(f.remote), pid: f.pid }
            })
            .collect();
        *self.fed.lock() = Some(now);
        Ok(self.sweep(&flows, &crate::live::carried_ports(), std::process::id() as i32, false, &|pid| paths.get(&pid).cloned(), now))
    }

    /// What `sysnet::tunnel_addresses_held_elsewhere` found before this sweep.
    pub fn note_tunnel_addresses_elsewhere(&self, addresses: std::collections::HashSet<IpAddr>) {
        *self.tunnel_addresses_elsewhere.lock() = addresses;
    }

    /// Notes the core's own look at the sockets (how many programs it could see).
    pub fn note_own_view(&self, processes: usize, now: Instant) {
        *self.own_view.lock() = Some((now, processes));
    }

    /// The core's own sweep saw other programs just now.
    pub fn sees_for_itself(&self, now: Instant) -> bool {
        self.own_view.lock().is_some_and(|(at, n)| n > 1 && now.saturating_duration_since(at) < Duration::from_secs(15))
    }

    /// The app sent its sockets within the last few sweeps.
    pub fn fed_recently(&self, now: Instant) -> bool {
        self.fed.lock().is_some_and(|at| now.saturating_duration_since(at) < Duration::from_secs(15))
    }

    /// The guard a bypassing socket leaks for: its address is a guard's, or its program is
    /// one a guard names or suspects.
    fn leak_guard(&self, flow: &crate::process::Flow, path: Option<&str>, now: Instant) -> Option<usize> {
        let ip = flow.remote.ip();
        if let Some(index) = self.config.defs.iter().position(|d| d.ips.iter().any(|net| net.contains(&ip))) {
            return Some(index);
        }
        let path = path?;
        let id = self.identity(path, Some(flow.pid));
        if let Some(index) = self.app_match(&id, Some(flow.remote.port())) {
            return Some(index);
        }
        let suspects = self.suspects.lock();
        suspects.get(&identity_key(&id, path)).filter(|s| now.saturating_duration_since(s.last) < SUSPECT_WINDOW).map(|s| s.index)
    }

    pub(super) fn monitor_json(&self) -> String {
        use crate::live::json_str;
        let monitor = self.monitor.lock();
        let item = |b: &Bypass| {
            format!(
                "{{\"guard\":{},\"process\":{},\"path\":{},\"pid\":{},\"remote\":{},\"network\":\"{}\",\"first_ms\":{},\"last_ms\":{},\"count\":{}}}",
                b.index.map_or("null".into(), |i| json_str(&self.config.defs[i].name)),
                json_str(&b.process),
                b.path.as_deref().map_or("null".into(), json_str),
                b.pid,
                json_str(&b.remote.to_string()),
                if b.udp { "udp" } else { "tcp" },
                b.first_ms,
                b.last_ms,
                b.count
            )
        };
        let mut others: Vec<&Bypass> = monitor.others.values().collect();
        others.sort_by_key(|b| std::cmp::Reverse(b.last_ms));
        let violations: Vec<String> = monitor
            .violations
            .iter()
            .map(|v| {
                format!(
                    "{{\"guard\":{},\"kind\":\"{}\",\"why\":\"{}\",\"target\":{},\"process\":{},\"path\":{},\"outbound\":{},\"time_ms\":{}}}",
                    json_str(&self.config.defs[v.index].name),
                    v.kind,
                    v.why,
                    json_str(&v.target),
                    v.process.as_deref().map_or("null".into(), json_str),
                    v.path.as_deref().map_or("null".into(), json_str),
                    json_str(&v.outbound),
                    v.time_ms
                )
            })
            .collect();
        format!("{{\"audited\":{},\"carried\":{},\"violation_total\":{},\"violations\":[{}],\"sweeps\":{},\"sees_all\":{},\"processes\":{},\"own_processes\":{},\"fed\":{},\"leaks\":[{}],\"others\":[{}]}}",
                monitor.audited, monitor.carried, monitor.violation_total, violations.join(","), monitor.sweeps, monitor.sees_all, monitor.processes,
                self.own_view.lock().map_or(0, |(_, n)| n), self.fed_recently(Instant::now()),
                monitor.leaks.iter().map(item).collect::<Vec<_>>().join(","), others.iter().take(30).map(|b| item(b)).collect::<Vec<_>>().join(","))
    }

    /// Stops treating a program as the service's (the person said it is not).
    pub fn dismiss_suspect(&self, key: &str) -> bool {
        self.dismissed.lock().insert(key.to_string());
        self.suspect_epoch.fetch_add(1, std::sync::atomic::Ordering::AcqRel);
        self.suspects.lock().remove(key).is_some()
    }

    /// A suspect some guard now names (it was added to the guard): no longer a suspect.
    pub(super) fn named(&self, s: &Suspect) -> bool {
        let ids = [Some(s.app_id()), s.bundle.clone(), s.script.clone()];
        self.config.defs.iter().any(|d| ids.iter().flatten().any(|id| d.apps.contains(id)) || s.team.as_ref().is_some_and(|t| d.teams.contains(t)))
    }

    pub fn suspects(&self) -> Vec<(String, Suspect)> {
        let mut out: Vec<_> = self.suspects.lock().iter().filter(|(_, s)| !self.named(s)).map(|(k, s)| (k.clone(), s.clone())).collect();
        out.sort_by_key(|(_, s)| s.since_ms);
        out
    }

    /// Records a visit; true when it starts a new companion window (none was running).
    pub(super) fn visited(&self, path: &str, index: usize, now: Instant) -> bool {
        if self.config.defs[index].companions.is_empty() {
            return false;
        }
        let mut visits = self.visits.lock();
        if visits.len() > 1024 {
            visits.retain(|_, at| now.saturating_duration_since(*at) < COMPANION_WINDOW);
        }
        visits.insert((path.to_string(), index), now).is_none_or(|at| now.saturating_duration_since(at) >= COMPANION_WINDOW)
    }

    /// Closes `path`'s open connections to guard `index`'s companion hosts that did not go
    /// through the guard, so they reconnect through it.
    pub(super) fn close_unguarded_companions(&self, path: &str, index: usize) -> usize {
        let mut closed = 0;
        for conn in crate::live::active() {
            let m = &conn.meta;
            if m.client.path.as_deref() != Some(path) || conn.is_closed() || !self.unguarded_companion_of(m, index) {
                continue;
            }
            conn.close();
            closed += 1;
        }
        closed
    }

    /// A connection to guard `index`'s companion hosts that did not go through the guard.
    fn unguarded_companion_of(&self, m: &crate::live::ConnMeta, index: usize) -> bool {
        if m.client.internal || m.guard.is_some() || m.outbound == "REJECT" {
            return false;
        }
        let under = |name: &str, suffix: &str| {
            let name = name.trim_end_matches('.').to_ascii_lowercase();
            name == *suffix || name.ends_with(&format!(".{suffix}"))
        };
        let names = [Some(split_target(&m.target).0), m.name.clone()];
        names.iter().flatten().any(|n| self.config.defs[index].companions.iter().any(|s| under(n, s)))
    }

    /// A just-listed connection to companion hosts made outside the guard although its program
    /// has reached the service within the window: routed before the visit, listed after the
    /// visit's sweep. The guard to close it for.
    pub fn missed_companion(&self, m: &crate::live::ConnMeta, now: Instant) -> Option<usize> {
        let path = m.client.path.as_deref()?;
        let visits = self.visits.lock();
        (0..self.config.defs.len()).find(|&index| {
            visits.get(&(path.to_string(), index)).is_some_and(|at| now.saturating_duration_since(*at) < COMPANION_WINDOW)
                && self.unguarded_companion_of(m, index)
        })
    }

    pub(super) fn bundle_of(&self, path: &str) -> Option<String> {
        if let Some(cached) = self.bundles.lock().get(path) {
            return cached.clone();
        }
        let found = bundle_identifier(path);
        let mut bundles = self.bundles.lock();
        if bundles.len() > 512 {
            bundles.clear();
        }
        bundles.insert(path.to_string(), found.clone());
        found
    }
}
