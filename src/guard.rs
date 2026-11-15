//! Egress guard: the traffic of chosen apps and domains may only leave through nodes whose
//! measured exit address is inside the allowed ranges. Everything else is rejected, so a
//! guarded request is refused rather than ever reaching its service from the real address.
//!
//! ```text
//! [Egress Guard]
//! strict = true
//! recheck = 60
//! chatgpt = apps="com.openai.chat,com.openai.codex", domains="chatgpt.com,openai.com", policy=IPEqual, expect-ip="203.0.113.7/32", probe=https://chatgpt.com/cdn-cgi/trace
//! ```
//!
//! - A guard matches a connection by the client's app (bundle identifier of the outermost
//!   `.app` around the process) or by the target domain (the name itself or any subdomain).
//! - `companions=` are hosts the service's pages and tools also use but that other services
//!   share (analytics, sign-in, bot checks). They are guarded only for a program that reached
//!   one of the guard's domains within the last ten minutes, so a browser on chatgpt.com has
//!   the page's statistics guarded too while other apps using the same hosts are untouched.
//!   A matching connection ignores the rules and the outbound mode: it only goes through
//!   `policy`, and only through a node of it whose exit is verified.
//! - A node is verified by fetching `probe` through it three times, each over a new
//!   connection: every sample must give the same address, inside `expect-ip`, and not one
//!   of this machine's own public addresses. The result is trusted for `recheck` seconds;
//!   past that a new guarded connection waits for a fresh check instead of going ahead.
//! - Unknown, failed, mismatched, rotating and leaking exits are all rejections. A node
//!   that stops being verified has its guarded connections closed.
//! - UDP and ICMP of a guarded connection are rejected unless `udp=allow` (apps fall back to
//!   TCP); IPv6 literals are rejected unless `expect-ip` has an IPv6 range.
//! - `strict` (default true) asks the app to keep a kill switch: guarded traffic must not
//!   bypass Sluice when it is not running. The core only reports it.

use anyhow::{anyhow, bail, Context, Result};
use std::collections::HashMap;
use std::net::IpAddr;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::util::{Host, Target};

/// One `[Egress Guard]` entry.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuardDef {
    pub name: String,
    /// Bundle identifiers, lowercase.
    pub apps: Vec<String>,
    /// Domain suffixes, lowercase, without a leading dot.
    pub domains: Vec<String>,
    pub policy: String,
    pub expect: Vec<ipnet::IpNet>,
    /// An https URL answering with the caller's address (a Cloudflare trace, JSON `{"ip"}` or plain text).
    pub probe: String,
    pub udp: bool,
    /// Destination ports an app match is limited to (empty: every port). Domain matches
    /// ignore it. `ports=80,443` guards a mail app's remote content but not its IMAP/SMTP.
    pub ports: Vec<u16>,
    /// `mode=route`: the guard picks the path itself (its `policy`, any verified node of it).
    /// The default, `mode=watch`, leaves the path to the rules and the outbound mode and only
    /// lets a connection through when the node they chose has a verified exit.
    pub route: bool,
    /// Route mode: where its traffic may go, in order of preference: policy groups (any of
    /// their nodes, current choice first) and single nodes. `policy=` alone means one group.
    pub nodes: Vec<String>,
    /// Shared hosts guarded only for a program that recently used this guard's domains.
    pub companions: Vec<String>,
    /// Address ranges the service owns (Telegram's data centres): a connection to one is the
    /// service's even when no name and no known app tells so.
    pub ips: Vec<ipnet::IpNet>,
}

/// How long after reaching a guarded domain a program's companion hosts stay guarded.
pub const COMPANION_WINDOW: Duration = Duration::from_secs(600);

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuardConfig {
    pub defs: Vec<GuardDef>,
    pub strict: bool,
    pub recheck: Duration,
    /// Guarded names are answered by the fake-IP DNS for every type, never upstream.
    pub local_dns: bool,
    /// Strict mode: apps' own DNS over HTTPS/TLS/QUIC is refused.
    pub block_encrypted_dns: bool,
    /// Strict mode: the app keeps a kill switch (pf on the helper backend). Reported only.
    pub kill_switch: bool,
}

impl Default for GuardConfig {
    fn default() -> Self {
        GuardConfig { defs: Vec::new(), strict: true, recheck: Duration::from_secs(60), local_dns: true, block_encrypted_dns: true, kill_switch: true }
    }
}

fn flag(name: &str, value: &str) -> Result<bool> {
    match value { "true" | "1" => Ok(true), "false" | "0" => Ok(false), _ => bail!("{name} must be true or false") }
}

pub const DEFAULT_PROBE: &str = "https://api.ipify.org/?format=json";
const SAMPLES: usize = 3;
const PROBE_TIMEOUT: Duration = Duration::from_secs(8);
/// How long a guarded connection waits for its node to be checked before it is rejected.
pub const WAIT: Duration = Duration::from_secs(12);

/// Splits on commas outside double quotes.
fn split_quoted(s: &str) -> Vec<&str> {
    let (mut out, mut quoted, mut start) = (Vec::new(), false, 0);
    for (i, c) in s.char_indices() {
        match c {
            '"' => quoted = !quoted,
            ',' if !quoted => { out.push(s[start..i].trim()); start = i + 1; }
            _ => {}
        }
    }
    out.push(s[start..].trim());
    out.into_iter().filter(|p| !p.is_empty()).collect()
}

fn unquote(s: &str) -> &str { s.strip_prefix('"').and_then(|s| s.strip_suffix('"')).unwrap_or(s) }

fn items(v: &str) -> Vec<String> {
    v.split(',').map(|s| s.trim().to_ascii_lowercase()).filter(|s| !s.is_empty()).collect()
}

impl GuardConfig {
    /// One line of the section: `strict = …`, `recheck = …`, or a guard.
    pub fn set(&mut self, line: &str) -> Result<()> {
        let (name, value) = line.split_once('=').ok_or_else(|| anyhow!("expected `name = parameters`"))?;
        let (name, value) = (name.trim(), value.trim());
        match name {
            "strict" => { self.strict = flag(name, value)?; return Ok(()); }
            "local-dns" => { self.local_dns = flag(name, value)?; return Ok(()); }
            "block-encrypted-dns" => { self.block_encrypted_dns = flag(name, value)?; return Ok(()); }
            "kill-switch" => { self.kill_switch = flag(name, value)?; return Ok(()); }
            "recheck" => {
                let secs: u64 = value.parse().map_err(|_| anyhow!("bad recheck {value:?}"))?;
                if !(10..=3600).contains(&secs) { bail!("recheck must be 10 to 3600 seconds"); }
                self.recheck = Duration::from_secs(secs);
                return Ok(());
            }
            _ => {}
        }
        if name.is_empty() || name.contains([',', '"', '=']) { bail!("invalid guard name"); }
        if self.defs.iter().any(|d| d.name == name) { bail!("duplicate guard {name:?}"); }
        let mut params = HashMap::new();
        for part in split_quoted(value) {
            let (k, v) = part.split_once('=').ok_or_else(|| anyhow!("guard {name:?}: expected key=value, got {part:?}"))?;
            if params.insert(k.trim().to_ascii_lowercase(), unquote(v.trim()).to_string()).is_some() {
                bail!("guard {name:?}: duplicate {}", k.trim());
            }
        }
        let supported = ["apps", "domains", "policy", "expect-ip", "probe", "udp", "ports", "mode", "nodes", "companions", "ips"];
        let mut unknown: Vec<&str> = params.keys().map(String::as_str).filter(|k| !supported.contains(k)).collect();
        unknown.sort_unstable();
        if !unknown.is_empty() { bail!("guard {name:?}: unsupported parameter(s): {}", unknown.join(", ")); }
        let apps = params.get("apps").map(|v| items(v)).unwrap_or_default();
        let domains: Vec<String> = params.get("domains").map(|v| items(v)).unwrap_or_default()
            .into_iter().map(|d| d.trim_start_matches("*.").trim_start_matches('.').to_string()).collect();
        if let Some(bad) = domains.iter().find(|d| d.is_empty() || d.contains(['/', ':', ' ', '*'])) { bail!("guard {name:?}: bad domain {bad:?}"); }
        let ips = params.get("ips").map(|v| v.split(',').map(str::trim).filter(|s| !s.is_empty()).map(|s| {
            s.parse::<ipnet::IpNet>().or_else(|_| s.parse::<IpAddr>().map(ipnet::IpNet::from)).map_err(|_| anyhow!("guard {name:?}: bad ips {s:?}"))
        }).collect::<Result<Vec<_>>>()).transpose()?.unwrap_or_default();
        if let Some(net) = ips.iter().find(|n| n.prefix_len() < 8) { bail!("guard {name:?}: ips {net} is too wide"); }
        if apps.is_empty() && domains.is_empty() && ips.is_empty() { bail!("guard {name:?} needs apps=, domains= or ips="); }
        let companions: Vec<String> = params.get("companions").map(|v| items(v)).unwrap_or_default()
            .into_iter().map(|d| d.trim_start_matches("*.").trim_start_matches('.').to_string()).collect();
        if let Some(bad) = companions.iter().find(|d| d.is_empty() || d.contains(['/', ':', ' ', '*'])) { bail!("guard {name:?}: bad companion {bad:?}"); }
        if !companions.is_empty() && domains.is_empty() { bail!("guard {name:?}: companions= follow domains= and need it"); }
        let route = match params.get("mode").map(String::as_str) {
            None | Some("watch") => false, Some("route") => true,
            Some(other) => bail!("guard {name:?}: mode must be watch or route, not {other:?}"),
        };
        let policy = params.get("policy").cloned().unwrap_or_default();
        let mut nodes: Vec<String> = params.get("nodes").map(|v| v.split(',').map(str::trim).filter(|s| !s.is_empty()).map(String::from).collect()).unwrap_or_default();
        if !nodes.is_empty() && !route { bail!("guard {name:?}: nodes= needs mode=route"); }
        if route && nodes.is_empty() && !policy.is_empty() { nodes.push(policy.clone()); }
        if route && nodes.is_empty() { bail!("guard {name:?}: mode=route needs nodes= (policy groups or nodes to use)"); }
        let expect = params.get("expect-ip").map(|v| v.split(',').map(str::trim).filter(|s| !s.is_empty()).map(|s| {
            s.parse::<ipnet::IpNet>().or_else(|_| s.parse::<IpAddr>().map(ipnet::IpNet::from)).map_err(|_| anyhow!("guard {name:?}: bad expect-ip {s:?}"))
        }).collect::<Result<Vec<_>>>()).transpose()?.unwrap_or_default();
        if expect.is_empty() { bail!("guard {name:?} needs expect-ip= (an address or range the exit must be in)"); }
        if let Some(net) = expect.iter().find(|n| n.prefix_len() == 0) { bail!("guard {name:?}: expect-ip {net} allows every address"); }
        let probe = params.get("probe").cloned().unwrap_or_else(|| DEFAULT_PROBE.to_string());
        let uri: http::Uri = probe.parse().with_context(|| format!("guard {name:?}: bad probe URL"))?;
        if uri.scheme_str() != Some("https") || uri.host().is_none() { bail!("guard {name:?}: probe must be an https URL"); }
        let udp = match params.get("udp").map(String::as_str) {
            None | Some("block") => false, Some("allow") => true,
            Some(other) => bail!("guard {name:?}: udp must be block or allow, not {other:?}"),
        };
        let ports = params.get("ports").map(|v| v.split(',').map(str::trim).filter(|s| !s.is_empty())
            .map(|p| p.parse::<u16>().ok().filter(|p| *p > 0).ok_or_else(|| anyhow!("guard {name:?}: bad port {p:?}"))).collect::<Result<Vec<_>>>())
            .transpose()?.unwrap_or_default();
        if !ports.is_empty() && apps.is_empty() { bail!("guard {name:?}: ports= limits apps= and needs it"); }
        self.defs.push(GuardDef { name: name.to_string(), apps, domains, policy, expect, probe, udp, ports, route, nodes, companions, ips });
        Ok(())
    }
}

/// What a check found out about one node's exit for one guard.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    Verified,
    /// The exit is outside the allowed ranges.
    Mismatch,
    /// Samples disagreed: the node rotates its exit.
    Unstable,
    /// The exit is one of this machine's own public addresses.
    Leak,
    /// The check could not complete.
    Failed,
}

impl State {
    pub fn name(self) -> &'static str {
        match self {
            State::Verified => "verified",
            State::Mismatch => "mismatch",
            State::Unstable => "unstable",
            State::Leak => "leak",
            State::Failed => "failed",
        }
    }
}

#[derive(Clone, Debug)]
pub struct Exit {
    pub state: State,
    pub ips: Vec<IpAddr>,
    pub error: Option<String>,
    pub checked: Instant,
    pub checked_ms: u64,
}

/// The verdict for one sample set.
pub fn judge(def: &GuardDef, samples: &[Result<IpAddr, String>], real: &[IpAddr]) -> (State, Vec<IpAddr>, Option<String>) {
    let mut ips: Vec<IpAddr> = samples.iter().filter_map(|s| s.as_ref().ok().copied()).collect();
    let errors: Vec<&String> = samples.iter().filter_map(|s| s.as_ref().err()).collect();
    ips.dedup();
    if ips.iter().any(|ip| real.contains(ip)) { return (State::Leak, ips, None); }
    let successes = samples.iter().filter(|s| s.is_ok()).count();
    // At least two answers: one could be a cached or lucky connection.
    if successes < 2 {
        return (State::Failed, ips, errors.first().map(|e| e.to_string()).or_else(|| Some("no answer".into())));
    }
    let mut unique = ips.clone(); unique.sort(); unique.dedup();
    if unique.len() > 1 { return (State::Unstable, unique, None); }
    let ip = unique[0];
    if !def.expect.iter().any(|net| net.contains(&ip)) { return (State::Mismatch, unique, None); }
    (State::Verified, unique, None)
}

/// Reads an address from a probe answer: `ip=…` lines (Cloudflare trace), JSON `"ip"`, or the body itself.
pub fn parse_answer(body: &[u8]) -> Result<IpAddr> {
    let text = std::str::from_utf8(body).context("probe answer is not text")?;
    if let Some(line) = text.lines().find_map(|l| l.trim().strip_prefix("ip=")) { return line.trim().parse().context("bad ip= in probe answer"); }
    if let Ok(value) = serde_json::from_str::<serde_json::Value>(text) {
        if let Some(ip) = value["ip"].as_str() { return ip.parse().context("bad ip in probe answer"); }
    }
    text.trim().parse().map_err(|_| anyhow!("probe answer has no address"))
}

/// One rejected request, for the guard's card.
#[derive(Clone, Debug)]
pub struct Block {
    pub time_ms: u64,
    pub target: String,
    pub node: Option<String>,
    /// The node's exit as last checked, if any.
    pub ips: Vec<IpAddr>,
    pub reason: String,
    /// The app that made the request, to find where it came from.
    pub process: Option<String>,
    pub process_path: Option<String>,
    pub pid: Option<i32>,
    /// TCP, UDP, HTTP, HTTPS or QUIC.
    pub network: &'static str,
    /// The recent-request record of the refused connection (`/v1/requests` id), once logged.
    pub request: Option<u64>,
}

const RECENT_BLOCKS: usize = 40;

fn config_len_queues(config: &GuardConfig) -> Vec<std::collections::VecDeque<Block>> {
    config.defs.iter().map(|_| std::collections::VecDeque::with_capacity(RECENT_BLOCKS)).collect()
}

/// (guard index, node name).
type NodeKey = (usize, String);

pub type ProbeFn = Arc<dyn Fn(String, String) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<IpAddr>> + Send>> + Send + Sync>;

/// Runtime state of the configured guards.
pub struct Guard {
    pub config: GuardConfig,
    exits: Mutex<HashMap<(usize, String), Exit>>,
    locks: Mutex<HashMap<NodeKey, Arc<tokio::sync::Mutex<()>>>>,
    real: Mutex<Option<(Vec<IpAddr>, Instant)>>,
    real_lock: tokio::sync::Mutex<()>,
    bundles: Mutex<HashMap<String, Option<String>>>,
    /// (program path, guard index) -> when that program last reached the guard's domains.
    visits: Mutex<HashMap<(String, usize), Instant>>,
    blocked: Vec<std::sync::atomic::AtomicU64>,
    /// Nodes guarded traffic went through lately, kept checked in the background.
    used: Mutex<HashMap<NodeKey, Instant>>,
    /// The latest rejected requests per guard, newest last.
    recent: Mutex<Vec<std::collections::VecDeque<Block>>>,
    /// Replaces the network probe in tests: (node, url) -> address.
    pub(crate) probe: Option<ProbeFn>,
}

impl Guard {
    pub fn new(config: GuardConfig) -> Self {
        let blocked = config.defs.iter().map(|_| Default::default()).collect();
        let recent = Mutex::new(config_len_queues(&config));
        Guard { config, exits: Default::default(), locks: Default::default(), real: Default::default(),
                real_lock: Default::default(), bundles: Default::default(), visits: Default::default(), blocked, used: Default::default(),
                recent, probe: None }
    }

    pub fn is_empty(&self) -> bool { self.config.defs.is_empty() }
    /// Whether a name read from a connection (TLS, QUIC or HTTP) concerns any guard: one of
    /// its domains or companion hosts. The tunnel then routes the connection by that name.
    pub fn names_guarded(&self, name: &str) -> bool {
        let name = name.trim_end_matches('.').to_ascii_lowercase();
        let under = |s: &String| name == *s || name.ends_with(&format!(".{s}"));
        self.config.defs.iter().any(|d| d.domains.iter().any(under) || d.companions.iter().any(under))
    }

    /// Whether matching needs to know which program made the connection.
    pub fn uses_apps(&self) -> bool { self.config.defs.iter().any(|d| !d.apps.is_empty() || !d.companions.is_empty()) }

    /// Whether a name is one of the guarded domains (or below one).
    pub fn domain_guard(&self, name: &str) -> Option<usize> {
        let name = name.trim_end_matches('.').to_ascii_lowercase();
        self.config.defs.iter().position(|d| d.domains.iter().any(|s| name == *s || name.ends_with(&format!(".{s}"))))
    }

    /// The guard for a connection to `target` from a process at `path`, if any.
    pub fn matches(&self, target: &Target, path: Option<&str>) -> Option<usize> {
        self.matches_at(target, path, Instant::now())
    }

    /// Like `matches`, also knowing the process: a script run by an interpreter (node, python…)
    /// matches `apps=` entries naming it (`npm:@google/gemini-cli`, `script:name`), since the
    /// interpreter alone says nothing about which tool it is.
    pub fn matches_process(&self, target: &Target, path: Option<&str>, pid: Option<i32>) -> Option<usize> {
        if let Some(index) = self.matches(target, path) { return Some(index); }
        let (path, pid) = (path?, pid?);
        let script = script_identity(path, pid)?;
        self.config.defs.iter().position(|d| d.apps.contains(&script) && (d.ports.is_empty() || d.ports.contains(&target.port)))
    }

    pub(crate) fn matches_at(&self, target: &Target, path: Option<&str>, now: Instant) -> Option<usize> {
        if let Host::Domain(name) = &target.host {
            if let Some(index) = self.domain_guard(name) {
                if let Some(path) = path { self.visited(path, index, now); }
                return Some(index);
            }
        }
        if let Host::Ip(ip) = &target.host {
            if let Some(index) = self.config.defs.iter().position(|d| d.ips.iter().any(|net| net.contains(ip))) { return Some(index); }
        }
        if let Some(bundle) = path.and_then(|p| self.bundle_of(p)) {
            let app = self.config.defs.iter().position(|d| d.apps.contains(&bundle) && (d.ports.is_empty() || d.ports.contains(&target.port)));
            if app.is_some() { return app; }
        }
        // A shared host is guarded only for the program that was just using the service.
        let (Host::Domain(name), Some(path)) = (&target.host, path) else { return None };
        let name = name.trim_end_matches('.').to_ascii_lowercase();
        let visits = self.visits.lock().unwrap();
        self.config.defs.iter().enumerate().position(|(index, d)| {
            d.companions.iter().any(|s| name == *s || name.ends_with(&format!(".{s}")))
                && visits.get(&(path.to_string(), index)).is_some_and(|at| now.saturating_duration_since(*at) < COMPANION_WINDOW)
        })
    }

    fn visited(&self, path: &str, index: usize, now: Instant) {
        if self.config.defs[index].companions.is_empty() { return; }
        let mut visits = self.visits.lock().unwrap();
        if visits.len() > 1024 { visits.retain(|_, at| now.saturating_duration_since(*at) < COMPANION_WINDOW); }
        visits.insert((path.to_string(), index), now);
    }

    fn bundle_of(&self, path: &str) -> Option<String> {
        if let Some(cached) = self.bundles.lock().unwrap().get(path) { return cached.clone(); }
        let found = bundle_identifier(path);
        let mut bundles = self.bundles.lock().unwrap();
        if bundles.len() > 512 { bundles.clear(); }
        bundles.insert(path.to_string(), found.clone());
        found
    }

    pub fn exit(&self, index: usize, node: &str) -> Option<Exit> {
        self.exits.lock().unwrap().get(&(index, node.to_string())).cloned()
    }

    /// Verified and still within the recheck interval.
    pub fn allows(&self, index: usize, node: &str) -> bool {
        self.exit(index, node).is_some_and(|e| e.state == State::Verified && e.checked.elapsed() < self.config.recheck)
    }

    /// Verified, but past half the interval: worth checking again in the background.
    pub fn wants_refresh(&self, index: usize, node: &str) -> bool {
        self.exit(index, node).is_some_and(|e| e.state == State::Verified && e.checked.elapsed() >= self.config.recheck / 2)
    }

    /// A connection through `node` failed: check it again soon, still trusting it meanwhile.
    pub fn mark_stale(&self, index: usize, node: &str) {
        if let Some(e) = self.exits.lock().unwrap().get_mut(&(index, node.to_string())) {
            if let Some(earlier) = Instant::now().checked_sub(self.config.recheck / 2) { e.checked = e.checked.min(earlier); }
        }
    }

    pub fn note_use(&self, index: usize, node: &str) {
        let mut used = self.used.lock().unwrap();
        used.insert((index, node.to_string()), Instant::now());
        used.retain(|_, at| at.elapsed() < Duration::from_secs(1800));
    }

    /// Nodes of guard `index` used in the last ten minutes.
    pub fn recently_used(&self, index: usize) -> Vec<String> {
        self.used.lock().unwrap().iter().filter(|((i, _), at)| *i == index && at.elapsed() < Duration::from_secs(600))
            .map(|((_, node), _)| node.clone()).collect()
    }

    pub fn count_block(&self, index: usize) {
        if let Some(c) = self.blocked.get(index) { c.fetch_add(1, std::sync::atomic::Ordering::Relaxed); }
    }

    /// Counts a rejection and keeps it among the latest for this guard.
    pub fn record_block(&self, index: usize, target: &Target, node: Option<&str>, reason: &str, owner: Option<&crate::process::Owner>, network: &'static str) {
        self.count_block(index);
        let ips = node.and_then(|n| self.exit(index, n)).map(|e| e.ips).unwrap_or_default();
        let mut recent = self.recent.lock().unwrap();
        let Some(queue) = recent.get_mut(index) else { return };
        if queue.len() == RECENT_BLOCKS { queue.pop_front(); }
        queue.push_back(Block { time_ms: crate::live::now_ms(), target: target.to_string(), node: node.map(String::from), ips, reason: reason.to_string(),
                                process: owner.map(|o| o.name.clone()), process_path: owner.and_then(|o| o.path.clone()),
                                pid: owner.map(|o| o.pid).filter(|p| *p > 0), network, request: None });
    }

    /// Ties the newest unlinked block for `target` to the request record it was logged as.
    pub fn link_block(&self, index: usize, target: &str, request: u64) {
        let mut recent = self.recent.lock().unwrap();
        let Some(queue) = recent.get_mut(index) else { return };
        if let Some(block) = queue.iter_mut().rev().find(|b| b.request.is_none() && b.target == target) { block.request = Some(request); }
    }

    /// Forgets every result, after a network change: exits and the real address may differ now.
    pub fn invalidate_all(&self) {
        let nodes: Vec<(usize, String)> = self.exits.lock().unwrap().drain().map(|(k, _)| k).collect();
        *self.real.lock().unwrap() = None;
        for (index, node) in nodes { self.close_guarded(index, &node); }
    }

    /// Forgets one node's result (its connection just failed).
    pub fn invalidate(&self, index: usize, node: &str) {
        if self.exits.lock().unwrap().remove(&(index, node.to_string())).is_some_and(|e| e.state == State::Verified) {
            self.close_guarded(index, node);
        }
    }

    /// Keeps results of nodes whose definition did not change across a reload.
    pub fn inherit(&self, old: &Guard, unchanged: &dyn Fn(&str) -> bool) {
        let old_exits = old.exits.lock().unwrap();
        let mut exits = self.exits.lock().unwrap();
        for ((index, node), exit) in old_exits.iter() {
            let Some(def) = old.config.defs.get(*index) else { continue };
            let Some(new_index) = self.config.defs.iter().position(|d| d == def) else { continue };
            if unchanged(node) { exits.insert((new_index, node.clone()), exit.clone()); }
        }
        *self.real.lock().unwrap() = old.real.lock().unwrap().clone();
    }

    fn lock_for(&self, index: usize, node: &str) -> Arc<tokio::sync::Mutex<()>> {
        self.locks.lock().unwrap().entry((index, node.to_string())).or_default().clone()
    }

    fn record(&self, index: usize, node: &str, exit: Exit) {
        let was = self.exits.lock().unwrap().insert((index, node.to_string()), exit.clone());
        let def = &self.config.defs[index];
        let ips: Vec<String> = exit.ips.iter().map(ToString::to_string).collect();
        let changed = was.as_ref().map(|w| (w.state, w.ips.clone())) != Some((exit.state, exit.ips.clone()));
        if changed {
            match exit.state {
                State::Verified => log::info!("egress guard {}: {node} exit {} verified", def.name, ips.join(", ")),
                State::Failed => log::warn!("egress guard {}: could not check {node}: {}", def.name, exit.error.as_deref().unwrap_or("")),
                state => log::warn!("egress guard {}: {node} exit {} is {}; its requests are rejected", def.name, ips.join(", "), state.name()),
            }
            crate::live::publish("guard", &format!("{{\"guard\":{},\"node\":{},\"state\":\"{}\"}}",
                crate::live::json_str(&def.name), crate::live::json_str(node), exit.state.name()));
        }
        if exit.state != State::Verified && was.is_some_and(|w| w.state == State::Verified) { self.close_guarded(index, node); }
    }

    /// Closes open connections that this guard sent through `node`.
    fn close_guarded(&self, index: usize, node: &str) {
        let rule = rule_name(&self.config.defs[index].name);
        let mut closed = 0;
        for c in crate::live::active() {
            if c.meta.rule == rule && c.meta.outbound == node && crate::live::close(c.id) { closed += 1; }
        }
        if closed > 0 { log::warn!("egress guard {}: closed {closed} connection(s) through {node}", self.config.defs[index].name); }
    }

    /// Checks `node` for guard `index` unless a fresh result exists (or another task is checking it).
    pub async fn verify(&self, router: &crate::router::Router, index: usize, node: &str) { self.check(router, index, node, false).await }

    /// Checks `node` again now, whatever the last result.
    pub async fn recheck_now(&self, router: &crate::router::Router, index: usize, node: &str) {
        self.check(router, index, node, true).await
    }

    /// Finds this machine's own address again on the next check.
    pub fn forget_real(&self) { *self.real.lock().unwrap() = None; }

    async fn check(&self, router: &crate::router::Router, index: usize, node: &str, force: bool) {
        let lock = self.lock_for(index, node);
        let _held = lock.lock().await;
        if !force && self.allows(index, node) && !self.wants_refresh(index, node) { return; }
        let def = self.config.defs[index].clone();
        let real = self.real_addresses(router).await;
        let mut samples = Vec::with_capacity(SAMPLES);
        for _ in 0..SAMPLES {
            let sample = tokio::time::timeout(PROBE_TIMEOUT, self.sample(router, node, &def.probe)).await
                .map_err(|_| "probe timed out".to_string()).and_then(|r| r.map_err(|e| crate::diag::redact(&format!("{e:#}"))));
            let stop = sample.is_err();
            samples.push(sample);
            // Two failures cannot become a pass; stop early.
            if stop && samples.iter().filter(|s| s.is_err()).count() > SAMPLES - 2 { break; }
        }
        let (state, ips, error) = judge(&def, &samples, &real);
        self.record(index, node, Exit { state, ips, error, checked: Instant::now(), checked_ms: crate::live::now_ms() });
    }

    /// One node's exit as a general IP service sees it, for filling in allowed exits.
    pub async fn measure(&self, router: &crate::router::Router, node: &str) -> Result<IpAddr> {
        tokio::time::timeout(PROBE_TIMEOUT, self.sample(router, node, DEFAULT_PROBE)).await.map_err(|_| anyhow!("timed out"))?
    }

    async fn sample(&self, router: &crate::router::Router, node: &str, url: &str) -> Result<IpAddr> {
        if let Some(probe) = &self.probe { return probe(node.to_string(), url.to_string()).await; }
        let uri: http::Uri = url.parse()?;
        let host = uri.host().ok_or_else(|| anyhow!("probe URL has no host"))?;
        let path = uri.path_and_query().map_or("/", |p| p.as_str());
        let body = crate::ip_info::fetch_via(router, node, host, uri.port_u16().unwrap_or(443), path).await?;
        parse_answer(&body)
    }

    /// This machine's own public addresses, found over DIRECT and kept until the network changes.
    pub async fn real_addresses(&self, router: &crate::router::Router) -> Vec<IpAddr> {
        if let Some((ips, at)) = self.real.lock().unwrap().clone() {
            if at.elapsed() < Duration::from_secs(600) { return ips; }
        }
        let _held = self.real_lock.lock().await;
        if let Some((ips, at)) = self.real.lock().unwrap().clone() {
            if at.elapsed() < Duration::from_secs(600) { return ips; }
        }
        let mut ips = Vec::new();
        if self.probe.is_some() {
            for url in ["https://api.ipify.org/?format=json", "https://api6.ipify.org/?format=json"] {
                if let Ok(Ok(ip)) = tokio::time::timeout(PROBE_TIMEOUT, self.sample(router, "DIRECT", url)).await { if !ips.contains(&ip) { ips.push(ip); } }
            }
        } else {
            // Two services per family, both families at once: one blocked service never hides it.
            let (v4, v6) = tokio::join!(crate::ip_info::detect_ip(router, "DIRECT", 4), crate::ip_info::detect_ip(router, "DIRECT", 6));
            ips.extend([v4, v6].into_iter().filter_map(|r| r.ok().map(|(ip, _)| ip)));
        }
        // Not knowing the real address only drops the extra leak test; ranges still apply.
        if !ips.is_empty() { *self.real.lock().unwrap() = Some((ips.clone(), Instant::now())); }
        ips
    }

    pub fn known_real(&self) -> Vec<IpAddr> { self.real.lock().unwrap().as_ref().map(|r| r.0.clone()).unwrap_or_default() }

    pub fn status_json(&self, nodes: &dyn Fn(&str) -> Vec<String>) -> String {
        use crate::live::json_str;
        let exits = self.exits.lock().unwrap();
        let guards: Vec<String> = self.config.defs.iter().enumerate().map(|(index, d)| {
            let sources: Vec<&String> = if d.route { d.nodes.iter().collect() } else { (!d.policy.is_empty()).then_some(&d.policy).into_iter().collect() };
            let mut shown: Vec<String> = Vec::new();
            for source in sources { for node in nodes(source) { if !shown.contains(&node) { shown.push(node); } } }
            let mut seen: Vec<String> = exits.keys().filter(|(i, _)| *i == index).map(|(_, n)| n.clone()).collect();
            seen.sort();
            for node in seen { if !shown.contains(&node) { shown.push(node); } }
            let node_items: Vec<String> = shown.iter().map(|node| {
                let exit = exits.get(&(index, node.clone()));
                let fresh = exit.is_some_and(|e| e.state == State::Verified && e.checked.elapsed() < self.config.recheck);
                format!("{{\"node\":{},\"state\":{},\"allowed\":{fresh},\"ips\":[{}],\"checked_ms\":{},\"error\":{}}}",
                    json_str(node),
                    exit.map_or("null".into(), |e| format!("\"{}\"", e.state.name())),
                    exit.map_or(String::new(), |e| e.ips.iter().map(|ip| json_str(&ip.to_string())).collect::<Vec<_>>().join(",")),
                    exit.map_or("null".into(), |e| e.checked_ms.to_string()),
                    exit.and_then(|e| e.error.as_deref()).map_or("null".into(), json_str))
            }).collect();
            let recent: Vec<String> = self.recent.lock().unwrap().get(index).map(|q| q.iter().rev().map(|b| format!(
                "{{\"time_ms\":{},\"target\":{},\"node\":{},\"ips\":[{}],\"reason\":{},\"process\":{},\"process_path\":{},\"pid\":{},\"network\":\"{}\",\"request_id\":{}}}",
                b.time_ms, json_str(&b.target), b.node.as_deref().map_or("null".into(), json_str),
                b.ips.iter().map(|ip| json_str(&ip.to_string())).collect::<Vec<_>>().join(","), json_str(&b.reason),
                b.process.as_deref().map_or("null".into(), json_str), b.process_path.as_deref().map_or("null".into(), json_str),
                b.pid.map_or("null".into(), |p| p.to_string()), b.network, b.request.map_or("null".into(), |r| r.to_string()))).collect()).unwrap_or_default();
            format!("{{\"name\":{},\"mode\":\"{}\",\"recent\":[{}],\"apps\":[{}],\"domains\":[{}],\"policy\":{},\"expect\":[{}],\"probe\":{},\"udp\":{},\"blocked\":{},\"nodes\":[{}]}}",
                json_str(&d.name), if d.route { "route" } else { "watch" }, recent.join(","),
                d.apps.iter().map(|a| json_str(a)).collect::<Vec<_>>().join(","),
                d.domains.iter().map(|a| json_str(a)).collect::<Vec<_>>().join(","),
                json_str(&d.policy),
                d.expect.iter().map(|n| json_str(&n.to_string())).collect::<Vec<_>>().join(","),
                json_str(&d.probe), d.udp,
                self.blocked[index].load(std::sync::atomic::Ordering::Relaxed),
                node_items.join(","))
        }).collect();
        format!("{{\"strict\":{},\"recheck\":{},\"local_dns\":{},\"block_encrypted_dns\":{},\"kill_switch\":{},\"real\":[{}],\"guards\":[{}]}}",
            self.config.strict, self.config.recheck.as_secs(), self.config.local_dns, self.config.block_encrypted_dns, self.config.kill_switch,
            self.known_real().iter().map(|ip| json_str(&ip.to_string())).collect::<Vec<_>>().join(","), guards.join(","))
    }
}

/// Public DNS-over-HTTPS, -TLS and -QUIC services apps and browsers use on their own.
/// Names match with their subdomains.
const ENCRYPTED_DNS_NAMES: &[&str] = &[
    "dns.google", "dns.google.com", "cloudflare-dns.com", "one.one.one.one", "dns.quad9.net", "quad9.net",
    "doh.opendns.com", "doh.familyshield.opendns.com", "nextdns.io", "adguard-dns.com", "doh.cleanbrowsing.org",
    "dns.alidns.com", "doh.pub", "dot.pub", "doh.360.cn", "dns.twnic.tw", "dns.sb", "doh.dns.sb", "dns.mullvad.net",
    "controld.com", "dns0.eu", "doh.applied-privacy.net",
];
const ENCRYPTED_DNS_ADDRESSES: &[&str] = &[
    "1.1.1.1", "1.0.0.1", "1.1.1.2", "1.0.0.2", "1.1.1.3", "1.0.0.3", "8.8.8.8", "8.8.4.4", "9.9.9.9", "149.112.112.112",
    "9.9.9.10", "9.9.9.11", "208.67.222.222", "208.67.220.220", "94.140.14.14", "94.140.15.15", "223.5.5.5", "223.6.6.6",
    "1.12.12.12", "120.53.53.53", "119.29.29.29", "185.222.222.222", "45.11.45.11",
    "2606:4700:4700::1111", "2606:4700:4700::1001", "2001:4860:4860::8888", "2001:4860:4860::8844", "2620:fe::fe", "2620:fe::9",
];

/// Why a client connection is an app's own encrypted DNS, which strict mode refuses: a
/// private resolver would hide guarded names from the fake-IP DNS (and, with ECH, from TLS).
/// The app falls back to the system resolver, which is Sluice's.
pub fn encrypted_dns(target: &Target) -> Option<&'static str> {
    if target.port == 853 { return Some("DNS over TLS/QUIC (port 853)"); }
    if target.port != 443 { return None; }
    match &target.host {
        Host::Domain(name) => {
            let name = name.trim_end_matches('.').to_ascii_lowercase();
            ENCRYPTED_DNS_NAMES.iter().any(|s| name == *s || name.ends_with(&format!(".{s}"))).then_some("a public DNS-over-HTTPS service")
        }
        Host::Ip(ip) => ENCRYPTED_DNS_ADDRESSES.iter().any(|a| a.parse::<IpAddr>().ok() == Some(*ip)).then_some("a public DNS-over-HTTPS address"),
    }
}

/// Resolves `name` with DNS over HTTPS through `node` (Google's resolver, reached by address),
/// for nodes that connect to addresses. The query leaves from the node, like the connection.
pub async fn resolve_through(router: &crate::router::Router, node: &str, name: &str) -> Result<IpAddr> {
    let path = format!("/resolve?name={}&type=A", name.trim_end_matches('.'));
    let body = crate::ip_info::fetch_at(router, node, &Target::new("8.8.8.8", 443), "dns.google", &path).await?;
    let value: serde_json::Value = serde_json::from_slice(&body).context("DNS answer is not JSON")?;
    value["Answer"].as_array().into_iter().flatten()
        .filter(|a| a["type"] == 1)
        .find_map(|a| a["data"].as_str().and_then(|d| d.parse::<IpAddr>().ok()))
        .ok_or_else(|| anyhow!("no address for {name}"))
}

/// The rule name a guarded decision carries.
pub fn rule_name(guard: &str) -> String { format!("GUARD,{guard}") }

/// The bundle identifier of the outermost `.app` around `path`, or of the outermost `.xpc`
/// service when there is no app: WebKit's network process (`com.apple.WebKit.Networking`),
/// which loads web content for Safari and Mail, lives in a framework.
/// [`bundle_identifier`], remembered per executable path (PROCESS-BUNDLE rules ask per connection).
pub fn cached_bundle_identifier(path: &str) -> Option<String> {
    static CACHE: std::sync::OnceLock<Mutex<HashMap<String, Option<String>>>> = std::sync::OnceLock::new();
    let cache = CACHE.get_or_init(Default::default);
    if let Some(hit) = cache.lock().unwrap().get(path) { return hit.clone(); }
    let found = bundle_identifier(path);
    let mut cache = cache.lock().unwrap();
    if cache.len() > 1024 { cache.clear(); }
    cache.insert(path.to_string(), found.clone());
    found
}

/// Programs that run a script named in their arguments.
const INTERPRETERS: &[&str] = &["node", "python", "python3", "ruby", "bun", "deno", "perl", "java", "php"];

/// What an interpreter process runs, as a guard names it: `npm:<package>` for a script
/// inside node_modules, else `script:<file name without extension>`. None for anything else.
pub fn script_identity(path: &str, pid: i32) -> Option<String> {
    let exe = path.rsplit('/').next()?.to_ascii_lowercase();
    if !INTERPRETERS.contains(&exe.as_str()) { return None; }
    script_from_arguments(&process_arguments(pid)?)
}

pub fn script_from_arguments(args: &[String]) -> Option<String> {
    let file = args.iter().skip(1).find(|a| !a.starts_with('-') && (a.contains('/') || a.contains('.')))?;
    let parts: Vec<&str> = file.split('/').filter(|p| !p.is_empty()).collect();
    if let Some(modules) = parts.iter().rposition(|p| *p == "node_modules") {
        let scope = parts.get(modules + 1)?;
        let package = if scope.starts_with('@') { format!("{scope}/{}", parts.get(modules + 2)?) } else { scope.to_string() };
        return Some(format!("npm:{}", package.to_ascii_lowercase()));
    }
    let name = parts.last()?;
    Some(format!("script:{}", name.split('.').next().unwrap_or(name).to_ascii_lowercase()))
}

/// argv of a process (KERN_PROCARGS2), when this process may read it.
#[cfg(target_os = "macos")]
fn process_arguments(pid: i32) -> Option<Vec<String>> {
    let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid];
    let mut size: libc::size_t = 0;
    // SAFETY: a size query with a null buffer, then a read into a buffer of that size.
    unsafe {
        if libc::sysctl(mib.as_mut_ptr(), 3, std::ptr::null_mut(), &mut size, std::ptr::null_mut(), 0) != 0 || size < 4 { return None; }
        let mut buffer = vec![0u8; size];
        if libc::sysctl(mib.as_mut_ptr(), 3, buffer.as_mut_ptr().cast(), &mut size, std::ptr::null_mut(), 0) != 0 { return None; }
        buffer.truncate(size);
        let argc = i32::from_ne_bytes(buffer.get(..4)?.try_into().ok()?) as usize;
        let mut rest = &buffer[4..];
        let skip = rest.iter().position(|b| *b == 0)?;              // the executable path
        rest = &rest[skip..];
        let start = rest.iter().position(|b| *b != 0)?;             // its padding
        rest = &rest[start..];
        Some(rest.split(|b| *b == 0).take(argc).map(|a| String::from_utf8_lossy(a).into_owned()).collect())
    }
}

#[cfg(not(target_os = "macos"))]
fn process_arguments(_pid: i32) -> Option<Vec<String>> { None }

pub fn bundle_identifier(path: &str) -> Option<String> {
    let components: Vec<&str> = path.split('/').collect();
    let end = components.iter().position(|c| c.ends_with(".app"))
        .or_else(|| components.iter().position(|c| c.ends_with(".xpc")))?;
    let bundle = components[..=end].join("/");
    let value = plist::Value::from_file(format!("{bundle}/Contents/Info.plist")).ok()?;
    value.as_dictionary()?.get("CFBundleIdentifier")?.as_string().map(str::to_ascii_lowercase)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn def() -> GuardDef {
        let mut c = GuardConfig::default();
        c.set(r#"chatgpt = apps="com.openai.chat", domains="chatgpt.com,*.openai.com", policy=IPEqual, expect-ip="203.0.113.0/28,2001:db8::/64""#).unwrap();
        c.defs.remove(0)
    }

    #[test]
    fn parses_guards_and_section_settings() {
        let d = def();
        assert_eq!(d.domains, ["chatgpt.com", "openai.com"]);
        assert_eq!(d.apps, ["com.openai.chat"]);
        assert_eq!(d.expect.len(), 2);
        assert_eq!(d.probe, DEFAULT_PROBE);
        assert!(!d.udp, "UDP is blocked unless allowed");
        let mut c = GuardConfig::default();
        assert!(c.strict, "strict is the default");
        c.set("strict = false").unwrap(); c.set("recheck = 30").unwrap();
        assert!(!c.strict); assert_eq!(c.recheck, Duration::from_secs(30));
        for bad in [
            "a = policy=P, expect-ip=1.2.3.4",                       // nothing to match
            "a = domains=x.com, mode=route, expect-ip=1.2.3.4",      // route mode without a policy
            "a = domains=x.com, mode=steer, expect-ip=1.2.3.4",
            "a = domains=x.com, policy=P",                            // no expected exit
            "a = domains=x.com, policy=P, expect-ip=0.0.0.0/0",       // allows everything
            "a = domains=x.com, policy=P, expect-ip=nonsense",
            "a = domains=x.com, policy=P, expect-ip=1.2.3.4, probe=http://plain.test/",
            "a = domains=x.com, policy=P, expect-ip=1.2.3.4, udp=maybe",
            "a = domains=x.com, policy=P, expect-ip=1.2.3.4, color=red",
            "recheck = 1",
        ] { assert!(GuardConfig::default().set(bad).is_err(), "{bad}"); }
        let mut twice = GuardConfig::default();
        twice.set("a = domains=x.com, policy=P, expect-ip=1.2.3.4").unwrap();
        assert!(twice.set("a = domains=y.com, policy=P, expect-ip=1.2.3.4").is_err());
    }

    #[test]
    fn matches_domains_and_their_subdomains_only() {
        let g = Guard::new(GuardConfig { defs: vec![def()], ..Default::default() });
        for name in ["chatgpt.com", "ab.chatgpt.com", "api.openai.com", "OPENAI.COM."] {
            assert_eq!(g.matches(&Target::new(name, 443), None), Some(0), "{name}");
        }
        for name in ["notchatgpt.com", "chatgpt.com.evil.test", "example.com"] {
            assert_eq!(g.matches(&Target::new(name, 443), None), None, "{name}");
        }
    }

    #[test]
    fn companion_hosts_follow_the_program_that_used_the_service() {
        let mut c = GuardConfig::default();
        c.set(r#"chatgpt = domains="chatgpt.com", companions="browser-intake-datadoghq.com,events.statsigapi.net", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let g = Guard::new(c);
        let (browser, other) = (Some("/Applications/Browser.app/Contents/MacOS/Browser"), Some("/Applications/Other.app/Contents/MacOS/Other"));
        let intake = Target::new("rum.browser-intake-datadoghq.com", 443);
        let t0 = Instant::now();
        assert_eq!(g.matches_at(&intake, browser, t0), None, "a shared host alone is not the service");
        assert_eq!(g.matches_at(&Target::new("chatgpt.com", 443), browser, t0), Some(0));
        assert_eq!(g.matches_at(&intake, browser, t0 + Duration::from_secs(5)), Some(0), "the page's statistics are guarded too");
        assert_eq!(g.matches_at(&Target::new("events.statsigapi.net", 443), browser, t0 + Duration::from_secs(5)), Some(0));
        assert_eq!(g.matches_at(&intake, other, t0 + Duration::from_secs(5)), None, "another program using the host is untouched");
        assert_eq!(g.matches_at(&intake, None, t0 + Duration::from_secs(5)), None, "an unknown program is not assumed");
        assert_eq!(g.matches_at(&intake, browser, t0 + COMPANION_WINDOW + Duration::from_secs(1)), None, "the window lapses");
        assert!(GuardConfig::default().set(r#"x = apps=com.a.b, companions=a.example, policy=P, expect-ip=203.0.113.1"#).is_err(),
                "companions follow domains");
    }

    #[test]
    fn scripts_run_by_an_interpreter_are_named_by_their_package() {
        let args = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(script_from_arguments(&args(&["node", "--no-warnings", "/opt/homebrew/lib/node_modules/@google/gemini-cli/bundle/gemini.js"])),
                   Some("npm:@google/gemini-cli".into()));
        assert_eq!(script_from_arguments(&args(&["node", "/usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js"])), Some("npm:@anthropic-ai/claude-code".into()));
        assert_eq!(script_from_arguments(&args(&["python3", "-u", "/Users/x/tools/fetch.py"])), Some("script:fetch".into()));
        assert_eq!(script_from_arguments(&args(&["node"])), None, "a REPL runs no script");
        assert_eq!(script_identity("/usr/bin/curl", 1), None, "only interpreters");
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn reads_this_process_arguments() {
        let own = process_arguments(std::process::id() as i32).expect("own argv");
        assert_eq!(own.first().map(|a| a.rsplit('/').next().unwrap_or(a).to_string()), std::env::current_exe().ok().and_then(|p| p.file_name().map(|n| n.to_string_lossy().into_owned())));
    }

    #[test]
    fn address_ranges_and_read_names_are_guarded() {
        let mut c = GuardConfig::default();
        c.set(r#"telegram = apps=org.telegram.desktop, ips="91.108.4.0/22,2001:b28:f23d::/48", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        c.set(r#"chatgpt = domains=chatgpt.com, companions=statsigapi.net, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let g = Guard::new(c);
        assert_eq!(g.matches(&Target::new("91.108.4.17", 443), None), Some(0), "a Telegram address from any program");
        assert_eq!(g.matches(&Target::new("2001:b28:f23d::a", 443), None), Some(0));
        assert_eq!(g.matches(&Target::new("91.108.9.1", 443), None), None);
        assert!(g.names_guarded("chatgpt.com") && g.names_guarded("ab.chatgpt.com") && g.names_guarded("events.statsigapi.net"));
        assert!(!g.names_guarded("example.com"));
        assert!(GuardConfig::default().set(r#"x = ips=0.0.0.0/4, policy=P, expect-ip=203.0.113.1"#).is_err(), "too wide");
        assert!(GuardConfig::default().set(r#"x = ips=91.108.4.0/22, policy=P, expect-ip=203.0.113.1"#).is_ok(), "ranges alone are enough");
    }

    #[test]
    fn judges_every_way_an_exit_can_be_wrong() {
        let d = def();
        let ok: IpAddr = "203.0.113.7".parse().unwrap();
        let other: IpAddr = "198.51.100.4".parse().unwrap();
        let real: IpAddr = "192.0.2.50".parse().unwrap();
        assert_eq!(judge(&d, &[Ok(ok), Ok(ok), Ok(ok)], &[real]).0, State::Verified);
        assert_eq!(judge(&d, &[Ok(other), Ok(other), Ok(other)], &[real]).0, State::Mismatch);
        assert_eq!(judge(&d, &[Ok(ok), Ok("203.0.113.8".parse().unwrap()), Ok(ok)], &[real]).0, State::Unstable,
                   "two allowed addresses still mean the exit rotates");
        assert_eq!(judge(&d, &[Ok(real), Ok(real), Ok(real)], &[real]).0, State::Leak);
        assert_eq!(judge(&d, &[Ok(ok), Ok(real), Ok(ok)], &[real]).0, State::Leak, "one leaking sample is a leak");
        assert_eq!(judge(&d, &[Err("x".into()), Err("y".into())], &[]).0, State::Failed);
        assert_eq!(judge(&d, &[Ok(ok), Err("y".into()), Err("z".into())], &[]).0, State::Failed, "one answer is not enough");
        assert_eq!(judge(&d, &[Ok(ok), Ok(ok), Err("z".into())], &[]).0, State::Verified);
        assert_eq!(judge(&d, &vec![Ok("2001:db8::9".parse().unwrap()); 3], &[]).0, State::Verified);
    }

    #[test]
    fn reads_trace_json_and_plain_answers() {
        assert_eq!(parse_answer(b"fl=1\nh=chatgpt.com\nip=203.0.113.7\nts=1\nloc=US\n").unwrap().to_string(), "203.0.113.7");
        assert_eq!(parse_answer(br#"{"ip":"2001:db8::1"}"#).unwrap().to_string(), "2001:db8::1");
        assert_eq!(parse_answer(b"198.51.100.4\n").unwrap().to_string(), "198.51.100.4");
        assert!(parse_answer(b"<html>blocked</html>").is_err());
    }

    #[test]
    fn recognises_apps_own_encrypted_dns() {
        for (host, port) in [("dns.google", 443), ("chrome.cloudflare-dns.com", 443), ("abc123.dns.nextdns.io", 443), ("1.1.1.1", 443),
                             ("2606:4700:4700::1111", 443), ("dns.example", 853), ("203.0.113.9", 853)] {
            let target = Target::parse_authority(&format!("{}:{port}", if host.contains(':') { format!("[{host}]") } else { host.into() }), port).unwrap();
            assert!(encrypted_dns(&target).is_some(), "{host}:{port}");
        }
        for (host, port) in [("dns.google", 53), ("chatgpt.com", 443), ("1.1.1.1", 80), ("notcloudflare-dns.com", 443)] {
            assert!(encrypted_dns(&Target::new(host, port)).is_none(), "{host}:{port}");
        }
    }

    #[test]
    fn ports_limit_app_matches_only() {
        let mut c = GuardConfig::default();
        c.set("mail = apps=com.apple.webkit.networking, domains=openai.com, ports=\"80,443\", policy=P, expect-ip=203.0.113.7").unwrap();
        assert_eq!(c.defs[0].ports, [80, 443]);
        assert!(GuardConfig::default().set("m = domains=x.com, ports=443, policy=P, expect-ip=1.2.3.4").is_err(), "ports needs apps");
        assert!(GuardConfig::default().set("m = apps=a, ports=0, policy=P, expect-ip=1.2.3.4").is_err());
        let g = Guard::new(c);
        g.bundles.lock().unwrap().insert("/x/WebKit.Networking".into(), Some("com.apple.webkit.networking".into()));
        assert_eq!(g.matches(&Target::new("pixel.mailer.example", 443), Some("/x/WebKit.Networking")), Some(0));
        assert_eq!(g.matches(&Target::new("imap.mail.example", 993), Some("/x/WebKit.Networking")), None, "IMAP stays out");
        assert_eq!(g.matches(&Target::new("openai.com", 993), None), Some(0), "domains match on any port");
    }

    #[test]
    fn finds_the_outer_bundle_identifier() {
        let root = std::env::temp_dir().join(format!("sluice-guard-{}", std::process::id()));
        let helper = root.join("Outer.app/Contents/Frameworks/Inner Helper.app/Contents/MacOS");
        std::fs::create_dir_all(&helper).unwrap();
        let mut dict = plist::Dictionary::new();
        dict.insert("CFBundleIdentifier".into(), "Test.Outer.App".into());
        plist::Value::Dictionary(dict).to_file_binary(root.join("Outer.app/Contents/Info.plist")).unwrap();
        let path = helper.join("Inner Helper");
        assert_eq!(bundle_identifier(path.to_str().unwrap()).as_deref(), Some("test.outer.app"));
        assert_eq!(bundle_identifier("/usr/bin/curl"), None);
        let xpc = root.join("WebKit.framework/XPCServices/Net.xpc/Contents/MacOS");
        std::fs::create_dir_all(&xpc).unwrap();
        let mut dict = plist::Dictionary::new();
        dict.insert("CFBundleIdentifier".into(), "com.apple.WebKit.Networking".into());
        plist::Value::Dictionary(dict).to_file_xml(root.join("WebKit.framework/XPCServices/Net.xpc/Contents/Info.plist")).unwrap();
        assert_eq!(bundle_identifier(xpc.join("Net").to_str().unwrap()).as_deref(), Some("com.apple.webkit.networking"),
                   "an XPC service outside any app: the WebKit network process for Safari and Mail");
        std::fs::remove_dir_all(root).ok();
    }
}
