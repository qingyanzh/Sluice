//! Config loading and hot reload. The active [`Router`] sits behind a [`RouterHandle`];
//! a reload builds a new one off to the side and swaps it in, so new connections use the
//! new config while existing ones finish on the old router.

use std::path::Path;
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant, SystemTime};

use anyhow::{bail, Context, Result};
use log::{info, warn};

use crate::config::{Config, General};
use crate::router::Router;
use crate::{ruleset, subscription};

pub struct RouterHandle(RwLock<Arc<Router>>);

impl RouterHandle {
    pub fn current(&self) -> Arc<Router> {
        self.0.read().unwrap().clone()
    }
}

pub fn read_config(path: &str) -> Result<Config> {
    Ok(read_config_snapshot(path)?.0)
}

fn read_config_snapshot(path: &str) -> Result<(Config, String)> {
    let text = std::fs::read_to_string(path).map_err(|e| match e.kind() {
        std::io::ErrorKind::NotFound => anyhow::Error::new(crate::problem::Cause::new(crate::problem::Code::ConfigMissing, format!("read {path}")).wrapping(e)),
        _ => anyhow::Error::new(e).context(format!("read {path}")),
    })?;
    let cfg = Config::parse(&text)?;
    if let Some(migrated) = migrate_app_config(&text, &cfg) {
        let cfg = Config::parse(&migrated)?;
        std::fs::write(path, &migrated).with_context(|| format!("migrate {path}"))?;
        info!("migrated app config {path}: listener ports 6152/6153 -> 6252/6253 and default direct rules");
        return Ok((cfg, migrated));
    }
    Ok((cfg, text))
}

const APP_DIRECT_RULES: &[&str] = &[
    "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,172.16.0.0/12,DIRECT,no-resolve",
    "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
    "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,169.254.0.0/16,DIRECT,no-resolve",
    "IP-CIDR6,fc00::/7,DIRECT,no-resolve",
    "IP-CIDR6,fe80::/10,DIRECT,no-resolve",
    "GEOIP,CN,DIRECT",
];

/// Only the app's old port pair identifies this migration; custom profiles stay intact.
fn migrate_app_config(text: &str, cfg: &Config) -> Option<String> {
    let old_port = |value: &Option<String>, port: u16| {
        value.as_deref().is_some_and(|v| v.parse::<std::net::SocketAddr>().is_ok_and(|a| a.port() == port))
    };
    if !text.lines().any(|l| l.trim().starts_with("# Sluice config created by the app"))
        || !old_port(&cfg.general.http_listen, 6152) || !old_port(&cfg.general.socks5_listen, 6153) {
        return None;
    }
    let mut section = String::new();
    let mut out = String::new();
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with('[') && trimmed.ends_with(']') {
            section = trimmed.to_ascii_lowercase();
        }
        if section == "[general]" {
            if let Some((key, _)) = line.split_once('=') {
                let port = match key.trim().to_ascii_lowercase().as_str() {
                    "http-listen" => Some(6252),
                    "socks5-listen" => Some(6253),
                    _ => None,
                };
                if let Some(port) = port {
                    let current = if port == 6252 { &cfg.general.http_listen } else { &cfg.general.socks5_listen };
                    let mut addr: std::net::SocketAddr = current.as_deref()?.parse().ok()?;
                    addr.set_port(port);
                    out.push_str(&format!("{key}= {addr}\n"));
                    continue;
                }
            }
        }
        if section == "[rule]" && trimmed.split(',').next().is_some_and(|v| v.trim().eq_ignore_ascii_case("FINAL")) {
            for rule in APP_DIRECT_RULES {
                if !cfg.rules.iter().any(|r| format!("{r},{}", r.policy).eq_ignore_ascii_case(rule.trim_end_matches(",no-resolve"))) {
                    out.push_str(rule);
                    out.push('\n');
                }
            }
        }
        out.push_str(line);
        out.push('\n');
        if trimmed.eq_ignore_ascii_case("[General]") && cfg.general.geoip_db.is_none() {
            out.push_str("geoip-db = builtin:cn\n");
        }
    }
    Some(out)
}

fn config_dir(path: &str) -> &Path {
    Path::new(path).parent().unwrap_or(Path::new("."))
}

fn rule_set_interval(cfg: &Config) -> Duration {
    Duration::from_secs(cfg.general.rule_set_update_interval.unwrap_or(86400).max(60))
}

/// Shortest `update-interval` among subscription groups, if there are any.
fn subscription_interval(cfg: &Config) -> Option<Duration> {
    cfg.groups.iter().filter(|g| g.policy_path.is_some()).map(|g| g.update_interval_secs)
        .chain(cfg.providers.iter().map(|p| if p.template { p.update_interval_secs.min(crate::subscription::TEMPLATE_CHECK_SECS) } else { p.update_interval_secs }))
        .chain(cfg.modules.iter().filter(|m| m.enabled && m.location.starts_with("http")).map(|m| m.update_interval))
        .chain(cfg.scripts.iter().filter(|s| s.enabled && s.path.starts_with("http")).map(|s| s.update_interval.max(60))).min().map(Duration::from_secs)
}

/// Expands subscriptions, builds the router and fills rule sets. With `strict` off,
/// unreachable subscriptions and rule sets only warn.
pub async fn build(cfg: Config, path: &str, strict: bool) -> Result<(Config, Router)> {
    build_with_dns(cfg, path, strict, true).await
}

async fn build_with_dns(cfg: Config, path: &str, strict: bool, install_dns: bool) -> Result<(Config, Router)> {
    crate::resource_cache::with_profile(path, crate::resource_cache::transaction(Box::pin(build_inner(cfg, path, strict, install_dns)))).await
}

async fn build_inner(cfg: Config, path: &str, strict: bool, install_dns: bool) -> Result<(Config, Router)> {
    let mut cfg = crate::module::apply(cfg, config_dir(path), strict).await?;
    for map in &mut cfg.rewrites.local { map.load(config_dir(path)).await?; }
    load_node_regions(&mut cfg, path);
    subscription::merge_node_library(&mut cfg, config_dir(path))?;
    subscription::expand(&mut cfg, config_dir(path), strict).await?;
    for (_, proxy) in &mut cfg.proxies {
        match proxy.underlying_mut() {
            crate::config::ProxyDef::Ssh(config) => config.resolve_paths(config_dir(path)),
            crate::config::ProxyDef::Masque(config) => config.resolve_paths(config_dir(path)),
            _ => {},
        }
    }
    crate::script::load(&mut cfg, config_dir(path), strict).await?;
    let router = Router::new(&cfg)?;
    if install_dns { crate::dns::install(router.dns()); }
    for set in router.rule_sets() {
        if let Err(e) = crate::dns::bootstrap_with(router.dns(), ruleset::load_on(&set, config_dir(path), rule_set_interval(&cfg), Some(&router))).await {
            if strict {
                return Err(e);
            }
            warn!("{e:#}; continuing with it empty");
        }
    }
    Ok((cfg, router))
}

/// Start immediately from cached remote resources, even when expired. Only this
/// build gets that policy; a ready core refreshes expired resources off to the side.
pub async fn build_for_startup(cfg: Config, path: &str) -> Result<(Config, Router, bool)> {
    let (result, refresh) = ruleset::with_startup_cache(build(cfg, path, false)).await;
    let (cfg, router) = result?;
    Ok((cfg, router, refresh))
}

/// `<profile>.node-regions.json`: exit regions the app confirmed through each node, by
/// node identity. Only an aid for region groups; a missing or bad file changes nothing.
pub fn load_node_regions(cfg: &mut Config, config: &str) {
    let mut name = std::path::PathBuf::from(config).into_os_string();
    name.push(".node-regions.json");
    if let Ok(data) = std::fs::read(std::path::PathBuf::from(name)) {
        match serde_json::from_slice::<std::collections::HashMap<String, String>>(&data) {
            Ok(regions) => cfg.node_regions = regions.into_iter().map(|(k, v)| (k, v.to_ascii_uppercase())).collect(),
            Err(e) => warn!("invalid node regions for {config}: {e}"),
        }
    }
}

/// A sibling file is shared by user and helper cores, independent of HOME/uid.
fn selection_path(path: &str) -> std::path::PathBuf {
    let mut name = std::path::PathBuf::from(path).into_os_string();
    name.push(".selections.json");
    name.into()
}

fn selections(router: &Router) -> std::collections::BTreeMap<String, String> {
    router.groups().into_iter().filter(|g| g.kind == "select").map(|g| (g.name, g.selected)).collect()
}

/// Beside the selections: the identity of each chosen node, so a renamed node is
/// still chosen after an update (see [`Router::restore_selections_by_identity`]).
fn identity_path(path: &str) -> std::path::PathBuf {
    let mut name = std::path::PathBuf::from(path).into_os_string();
    name.push(".selection-nodes.json");
    name.into()
}

pub fn restore_selections(router: &Router, config: &str) {
    let path = selection_path(config);
    let identities: std::collections::BTreeMap<String, String> = std::fs::read(identity_path(config)).ok()
        .and_then(|data| serde_json::from_slice(&data).ok()).unwrap_or_default();
    match std::fs::read(&path) {
        Ok(data) => {
            match serde_json::from_slice::<std::collections::BTreeMap<String, String>>(&data) {
                Ok(saved) => router.restore_selections_by_identity(&saved, &identities),
                Err(e) => warn!("invalid selections {}: {e}", path.display()),
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => warn!("read selections {}: {e}", path.display()),
    }
}

fn save_selections(router: &Router, config: &str) -> Result<()> {
    let selections = selections(router);
    let identities: std::collections::BTreeMap<String, String> = selections.values()
        .filter_map(|option| router.node_identity(option).map(|identity| (option.clone(), identity))).collect();
    write_shared(config, &selection_path(config), &serde_json::to_vec(&selections)?)?;
    // Only an aid for renamed nodes; selections work without it.
    if let Err(e) = write_shared(config, &identity_path(config), &serde_json::to_vec(&identities)?) { warn!("{e:#}"); }
    Ok(())
}

/// Writes a file beside the config atomically, owned by the config's user even from the root core.
fn write_shared(config: &str, path: &std::path::Path, bytes: &[u8]) -> Result<()> {
    use std::io::Write;
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    let path = path.to_path_buf();
    let tmp = path.with_extension(format!("tmp-{}-{}", std::process::id(), rand::random::<u64>()));
    let result = (|| -> Result<()> {
        let mut file = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o644).open(&tmp)?;
        // A root-created file must remain writable by the config's user as well.
        if crate::sysnet::is_root() {
            use std::os::fd::AsRawFd;
            let owner = std::fs::metadata(config)?;
            if unsafe { libc::fchown(file.as_raw_fd(), owner.uid(), owner.gid()) } != 0 {
                return Err(std::io::Error::last_os_error().into());
            }
        }
        file.write_all(bytes)?;
        file.sync_all()?;
        std::fs::rename(&tmp, &path)?;
        Ok(())
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(tmp);
    }
    result.with_context(|| format!("persist selections {}", path.display()))
}

/// Settings only read at startup; changing them needs a restart.
#[derive(PartialEq)]
struct Fixed {
    listen: [Option<String>; 3],
    backend: Option<String>,
    enhanced: bool,
    mtu: Option<u16>,
    fake_range: Option<String>,
    dns: Vec<String>,
    included: Vec<String>,
    excluded: Vec<String>,
    /// IP forwarding and the LAN DNS listener are set up only when enhanced mode starts.
    gateway: bool,
}

impl Fixed {
    fn of(g: &General) -> Self {
        Fixed {
            listen: [g.http_listen.clone(), g.socks5_listen.clone(), g.api_listen.clone()],
            backend: g.enhanced_backend.clone(),
            enhanced: g.enhanced_mode, mtu: g.tun_mtu, fake_range: g.fake_ip_range.clone(),
            dns: g.dns_server.clone(), included: g.tun_included_routes.clone(), excluded: g.tun_excluded_routes.clone(),
            gateway: g.gateway_mode,
        }
    }
}

/// Other config files next to `path` (`.conf`), sorted, for a profile picker.
pub fn sibling_profiles(path: &str) -> Vec<String> {
    let Ok(dir) = std::fs::read_dir(config_dir(path)) else {
        return Vec::new();
    };
    let mut out: Vec<String> = dir
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().is_some_and(|x| x == "conf") && p.is_file())
        .map(|p| p.to_string_lossy().into_owned())
        .collect();
    out.sort();
    out
}

pub struct Reloader {
    pub handle: Arc<RouterHandle>,
    pub subscriptions: RwLock<Vec<subscription::SubscriptionInfo>>,
    /// What loading each `[Module]` line did.
    pub modules: RwLock<Vec<crate::module::ModuleStatus>>,
    /// The active config file; `switch_profile` changes it.
    path: Mutex<String>,
    fixed: Fixed,
    ready: std::sync::atomic::AtomicBool,
    /// The control lock: held only while reading or swapping live state (a selection,
    /// installing a built router). Never held across network I/O.
    lock: tokio::sync::Mutex<()>,
    /// One reload, subscription update or profile switch at a time. They download
    /// subscriptions and rule sets, so they queue here instead of on `lock`, and a
    /// selection made meanwhile is applied at once and carried into the new router.
    builds: tokio::sync::Mutex<()>,
    last: Mutex<Instant>,
    subscription_every: Mutex<Option<Duration>>,
}

/// Identifies the exact configuration a deferred refresh belongs to. A manual
/// reload, file edit or profile switch cancels its remaining retries.
#[derive(Debug, PartialEq)]
struct RefreshStamp {
    path: String,
    generation: Instant,
    text: Option<String>,
}

const STARTUP_RETRY_DELAYS: [Duration; 5] = [
    Duration::from_secs(5), Duration::from_secs(15), Duration::from_secs(30),
    Duration::from_secs(60), Duration::from_secs(120),
];

/// A sleep at least this long renews the outbound and DNS connections on wake.
const WAKE_RENEWAL: Duration = Duration::from_secs(20);

/// Time this machine has spent asleep since boot. `Instant` (and every timeout built on it)
/// stops while the Mac sleeps, so pooled sessions, DoH connections and cached answers look
/// as fresh after a night asleep as they were at bedtime; this clock tells the two apart.
fn asleep_so_far() -> Duration {
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    {
        let read = |clock| {
            let mut t = libc::timespec { tv_sec: 0, tv_nsec: 0 };
            unsafe { libc::clock_gettime(clock, &mut t) };
            Duration::new(t.tv_sec as u64, t.tv_nsec as u32)
        };
        // macOS: CLOCK_MONOTONIC_RAW keeps counting through sleep, CLOCK_UPTIME_RAW does not.
        #[cfg(target_os = "macos")]
        let (with_sleep, without) = (libc::CLOCK_MONOTONIC_RAW, libc::CLOCK_UPTIME_RAW);
        #[cfg(target_os = "linux")]
        let (with_sleep, without) = (libc::CLOCK_BOOTTIME, libc::CLOCK_MONOTONIC);
        // Read the clock without sleep first, so a tick between the two never goes negative.
        let awake = read(without);
        read(with_sleep).saturating_sub(awake)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    { Duration::ZERO }
}

/// Whether the time asleep grew enough between two readings to renew connections.
fn woke_from_sleep(before: Duration, now: Duration) -> Option<Duration> {
    let slept = now.saturating_sub(before);
    (slept >= WAKE_RENEWAL).then_some(slept)
}

/// Starts the router's background work (health checks, rule-set refresh).
fn activate(router: &Arc<Router>, cfg: &Config, path: &str) {
    crate::problem::replace("config", crate::problem::of_config(cfg));
    crate::problem::replace("rule_sets", crate::problem::of_rule_sets(&router.rule_sets()));
    // The rules that refused an encrypted DNS server may have changed; a refusal reports again.
    crate::problem::clear_prefix("dns-refused:");
    router.spawn_health_checks();
    ruleset::spawn_refresh(router.rule_sets(), rule_set_interval(cfg), path);
}

impl Reloader {
    pub fn start(router: Router, cfg: &Config, path: &str) -> Arc<Self> {
        let router = Arc::new(router);
        restore_selections(&router, path);
        activate(&router, cfg, path);
        let handle = Arc::new(RouterHandle(RwLock::new(router)));
        crate::dns::set_router(handle.clone());
        ruleset::set_download_router(&handle);
        Arc::new(Reloader {
            handle,
            subscriptions: RwLock::new(cfg.subscriptions.clone()),
            modules: RwLock::new(cfg.module_status.clone()),
            path: Mutex::new(path.to_string()),
            fixed: Fixed::of(&cfg.general),
            ready: std::sync::atomic::AtomicBool::new(false),
            lock: tokio::sync::Mutex::new(()),
            builds: tokio::sync::Mutex::new(()),
            last: Mutex::new(Instant::now()),
            subscription_every: Mutex::new(subscription_interval(cfg)),
        })
    }

    /// Serialized with the moment a reload swaps routers in, not with its downloads, so
    /// the acknowledged state is durable and a switch never waits for a slow server.
    pub async fn select(&self, group: &str, option: &str) -> Result<()> {
        let _one_at_a_time = self.lock.lock().await;
        let router = self.handle.current();
        let previous = selections(&router);
        router.select(group, option)?;
        if let Err(e) = save_selections(&router, &self.path()) {
            router.restore_selections(&previous);
            return Err(e);
        }
        Ok(())
    }

    /// Rebuilds from the config file and swaps the new router in; on error the
    /// current one stays. Returns a short summary.
    pub async fn reload(&self, reason: &str) -> Result<String> {
        let _one_build = self.builds.lock().await;
        let path = self.path();
        self.reload_from(&path, reason).await
    }

    /// Downloads every subscription now, ignoring cache age, and reloads.
    pub async fn update_subscriptions(&self) -> Result<String> {
        let _one_build = self.builds.lock().await;
        let path = self.path();
        subscription::with_refresh(true, self.reload_from(&path, "subscription update requested")).await
    }

    /// Downloads every remote rule set of the running profile now; each keeps what it had
    /// when its download fails. Returns how many were refreshed and the failures.
    pub async fn update_rule_sets(&self) -> (usize, Vec<String>) {
        let path = self.path();
        let router = self.handle.current();
        let mut updated = 0;
        let mut failed = Vec::new();
        for set in router.rule_sets().into_iter().filter(|s| s.is_remote()) {
            let max_age = if set.geosite_tag.is_some() { Duration::from_secs(60) } else { Duration::ZERO };
            match crate::resource_cache::with_profile(&path, crate::resource_cache::transaction(ruleset::refresh_on(&set, config_dir(&path), max_age, Some(&router)))).await {
                Ok(_) => updated += 1,
                Err(e) => failed.push(format!("{e:#}")),
            }
        }
        (updated, failed)
    }

    pub fn mark_ready(&self) {
        if !self.ready.swap(true, std::sync::atomic::Ordering::AcqRel) { self.handle.current().scripts.fire_event("engine-started",serde_json::json!({})); }
    }

    /// The CLI and Packet Tunnel call this after listeners/TUN are ready, so
    /// downloads use the active outbound and cannot delay initial readiness.
    pub fn spawn_startup_refresh(self: &Arc<Self>) {
        self.spawn_startup_refresh_with_delays(&STARTUP_RETRY_DELAYS);
    }

    fn spawn_startup_refresh_with_delays(self: &Arc<Self>, delays: &[Duration]) {
        let weak = Arc::downgrade(self);
        let delays = delays.to_vec();
        let initial = self.refresh_stamp();
        tokio::spawn(async move {
            loop {
                let Some(me) = weak.upgrade() else { return };
                if me.ready() { break; }
                drop(me);
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            let mut retry = 0;
            let mut expected = initial;
            loop {
                let Some(me) = weak.upgrade() else { return };
                let pending = match me.refresh_startup_cache(Some(&expected)).await {
                    Ok(pending) => pending,
                    Err(error) => {
                        warn!("startup cache refresh failed, keeping the current config: {error:#}");
                        Some(expected)
                    }
                };
                let Some(next) = pending else { return };
                expected = next;
                let Some(delay) = delays.get(retry).copied() else {
                    warn!("startup cache refresh retries exhausted; normal scheduled updates remain active");
                    return;
                };
                retry += 1;
                drop(me); // A retry must not keep a stopped core alive.
                tokio::time::sleep(delay).await;
            }
        });
    }

    pub fn ready(&self) -> bool { self.ready.load(std::sync::atomic::Ordering::Acquire) }

    fn refresh_stamp(&self) -> RefreshStamp {
        let path = self.path();
        RefreshStamp { text: std::fs::read_to_string(&path).ok(), path, generation: *self.last.lock().unwrap() }
    }

    async fn refresh_startup_cache(&self, expected: Option<&RefreshStamp>) -> Result<Option<RefreshStamp>> {
        crate::resource_cache::transaction(Box::pin(self.refresh_startup_cache_inner(expected))).await
    }

    async fn refresh_startup_cache_inner(&self, expected: Option<&RefreshStamp>) -> Result<Option<RefreshStamp>> {
        let (path, cfg, text, generation) = {
            let _one_at_a_time = self.lock.lock().await;
            if expected.is_some_and(|stamp| *stamp != self.refresh_stamp()) { return Ok(None); }
            let path = self.path();
            let (cfg, text) = read_config_snapshot(&path)?;
            if Fixed::of(&cfg.general) != self.fixed {
                bail!("listen or enhanced-mode settings changed; restart required");
            }
            (path, cfg, text, *self.last.lock().unwrap())
        };
        // Network I/O must not hold the control lock: users can still change
        // selections or profiles while a slow subscription server responds.
        let (result, failed) = ruleset::with_refresh_status(build_with_dns(cfg, &path, false, false)).await;
        let (cfg, router) = result?;
        let failed = failed || cfg.subscriptions.iter().any(|s| s.last_error.is_some());
        let _one_at_a_time = self.lock.lock().await;
        if self.path() != path || *self.last.lock().unwrap() != generation || std::fs::read_to_string(&path)? != text {
            info!("startup cache refresh superseded by a newer configuration; ignoring its router");
            crate::resource_cache::discard_pending();
            return Ok(None);
        }
        self.install(cfg, router, &path, "startup cache refresh", true)?;
        Ok(failed.then(|| self.refresh_stamp()))
    }

    pub fn enhanced_mode(&self) -> bool {
        self.fixed.enhanced
    }

    /// The config file this reloader reads (it changes with `switch_profile`).
    pub fn path(&self) -> String {
        self.path.lock().unwrap().clone()
    }

    /// Makes `path` the active config file and loads it. The file is parsed and its
    /// router built before anything changes; on any error the current file and config stay.
    pub async fn switch_profile(self: &Arc<Self>, path: &str) -> Result<String> {
        let one_build = self.builds.lock().await;
        let path = std::fs::canonicalize(path).with_context(|| format!("profile {path}"))?.to_string_lossy().into_owned();
        let cfg = read_config(&path)?;
        if Fixed::of(&cfg.general) != self.fixed { bail!("listen or enhanced-mode settings changed; restart required"); }
        let (summary, refresh) = crate::resource_cache::transaction(async {
            let (result, refresh) = ruleset::with_startup_cache(build_with_dns(cfg, &path, false, false)).await;
            let (cfg, router) = result?;
            let _one_at_a_time = self.lock.lock().await;
            let summary = self.install(cfg, router, &path, "profile switch", true)?;
            *self.path.lock().unwrap() = path.clone();
            Ok((summary, refresh))
        }).await.with_context(|| format!("profile {path}"))?;
        drop(one_build);
        if refresh { self.spawn_startup_refresh(); }
        Ok(summary)
    }

    async fn reload_from(&self, path: &str, reason: &str) -> Result<String> {
        crate::resource_cache::transaction(Box::pin(self.reload_from_inner(path, reason))).await
    }

    async fn reload_from_inner(&self, path: &str, reason: &str) -> Result<String> {
        let cfg = read_config(path)?;
        if Fixed::of(&cfg.general) != self.fixed {
            bail!("listen or enhanced-mode settings changed; restart required");
        }
        let (cfg, router) = build_with_dns(cfg, path, false, false).await?;
        // Selections, the outbound mode and the global exit changed during the build
        // are on the live router; `install` carries them over under the control lock.
        let _one_at_a_time = self.lock.lock().await;
        self.install(cfg, router, path, reason, true)
    }

    fn install(&self, cfg: Config, router: Router, path: &str, reason: &str, install_dns: bool) -> Result<String> {
        // A failed source without a cached body is not an intentional empty
        // subscription. Never replace the live nodes/router with that result.
        if let Some(source) = cfg.subscriptions.iter().find(|s| s.node_count == 0 && s.last_error.is_some()) {
            // The live config stays, but the person learns why the update did not land.
            crate::problem::replace("config", crate::problem::of_config(&cfg));
            bail!("subscription {:?}: {}; keeping the current config", source.group,
                  source.last_error.as_ref().map_or("download failed", |e| e.raw.as_str()));
        }
        let previous_sets = self.handle.current().rule_sets();
        for set in router.rule_sets() { set.keep_previous_on_failure(&previous_sets); }
        ruleset::RuleSet::carry_hits(&router.rule_sets(), &previous_sets);
        let resolver = install_dns.then(|| router.dns());
        let router = Arc::new(router);
        self.carry_choices(&router, path);
        save_selections(&router, path)?;
        if let Some(resolver) = resolver { crate::dns::install(resolver); }
        let old = self.handle.current();
        // A probe can read the handle through DNS; do not hold its write lock while
        // waiting for an old maintenance poll to finish.
        old.retire();
        *self.handle.0.write().unwrap() = router.clone();
        activate(&router, &cfg, path);
        // Only when a guarded connection's path could differ now (guards, rules, groups or
        // nodes changed): toggling a guard's switches or other settings interrupts nothing, and
        // removing a guard leaves the connections it covered running.
        if !router.routes_like(&old) { router.reroute_after_reload(&old); }
        let mut subscriptions = cfg.subscriptions.clone();
        subscription::mark_changes(&self.subscriptions.read().unwrap(), &mut subscriptions);
        *self.subscriptions.write().unwrap() = subscriptions;
        *self.modules.write().unwrap() = cfg.module_status.clone();
        *self.last.lock().unwrap() = Instant::now();
        *self.subscription_every.lock().unwrap() = subscription_interval(&cfg);
        let summary = format!("{} proxies, {} groups, {} rules", cfg.proxies.len(), cfg.groups.len(), cfg.rules.len());
        for script in &router.scripts.scripts {
            if old.scripts.scripts.iter().any(|s| s.name==script.name && s.path==script.path && s.hash.is_some() && script.hash.is_some() && s.hash!=script.hash) {
                crate::live::publish("script_updated",&serde_json::json!({"name":script.name,"hash":script.hash}).to_string());
                info!("script {} source hash changed",script.name);
            }
        }
        router.scripts.fire_event("profile-reloaded",serde_json::json!({"reason":reason}));
        info!("config reloaded ({reason}): {summary}");
        Ok(summary)
    }

    /// Reloading the same profile keeps the live choices and health state; switching
    /// to another profile restores that profile's own saved choices instead, even
    /// when group or node names overlap.
    fn carry_choices(&self, router: &Router, path: &str) {
        let canonical = |p: &str| std::fs::canonicalize(p).unwrap_or_else(|_| p.into());
        if canonical(&self.path()) == canonical(path) {
            router.inherit_state(&self.handle.current());
        } else {
            restore_selections(router, path);
        }
    }

    /// After the Mac slept: what it held open is gone. Proxy sessions and DoH/DoT connections
    /// died with the network while their idle timers stood still, so every new request would
    /// wait on a dead session until it timed out — the "no network until the proxy is turned
    /// off and on" that a restart cures. Renew those here instead, without touching the
    /// listeners, the TUN or its routes: rebuild the router from the cached config (fresh
    /// outbound pools and resolver, selections and health carried over), re-point a changed
    /// gateway, and close the connections that were open, so apps reconnect at once.
    pub async fn renew_after_sleep(self: &Arc<Self>, slept: Duration) {
        info!("woke after {}s asleep; renewing proxy and DNS connections", slept.as_secs());
        // The network comes back a moment after the core does; building before it has a
        // gateway would only time out. Waits at most 20 s, then renews anyway.
        for _ in 0..40 {
            let up = tokio::task::spawn_blocking(|| crate::policy::physical_network().router.is_some()).await.unwrap_or(true);
            if up { break; }
            tokio::time::sleep(Duration::from_millis(500)).await;
        }
        if self.enhanced_mode() {
            if let Ok(Some(crate::sysnet::NetworkVerdict::Restart)) = tokio::task::spawn_blocking(crate::sysnet::refresh_pinned).await {
                warn!("after wake the pinned interface is gone; the app restarts enhanced mode");
                crate::problem::set("interface", Some(crate::problem::Problem::new(crate::problem::Code::TunInterfaceGone)));
            }
        }
        self.handle.current().refresh_network_environment().await;
        match self.rebuild_from_cache("system woke from sleep").await {
            Ok(_) => {}
            Err(e) => {
                // The old router stays; at least its cached answers must not outlive the sleep.
                warn!("renewing after wake failed, keeping the current config: {e:#}");
                crate::dns::flush_cache();
            }
        }
        let closed = crate::live::close_all();
        if closed > 0 { info!("closed {closed} connections opened before sleep"); }
        crate::live::publish("network", "{\"woke\":true}");
    }

    /// Rebuilds the active profile like a reload, but from cached subscriptions and rule
    /// sets (refreshed afterwards in the background), so it needs no download.
    async fn rebuild_from_cache(self: &Arc<Self>, reason: &str) -> Result<String> {
        let one_build = self.builds.lock().await;
        let path = self.path();
        let cfg = read_config(&path)?;
        if Fixed::of(&cfg.general) != self.fixed { bail!("listen or enhanced-mode settings changed; restart required"); }
        let (summary, refresh) = crate::resource_cache::transaction(async {
            let (result, refresh) = ruleset::with_startup_cache(build_with_dns(cfg, &path, false, false)).await;
            let (cfg, router) = result?;
            let _one_at_a_time = self.lock.lock().await;
            Ok((self.install(cfg, router, &path, reason, true)?, refresh))
        }).await?;
        drop(one_build);
        if refresh { self.spawn_startup_refresh(); }
        Ok(summary)
    }

    async fn try_reload(&self, reason: &str) {
        if let Err(e) = self.reload(reason).await {
            warn!("reload ({reason}) failed, keeping the current config: {e:#}");
        }
    }

    /// Reloads when the config file changes and when subscriptions are due.
    /// SIGHUP, like SIGTERM/SIGINT, is handled by the lifecycle supervisor.
    pub fn spawn_triggers(self: &Arc<Self>) -> Result<()> {
        let me = self.clone();
        let mtime = |p: &str| std::fs::metadata(p).and_then(|m| m.modified()).ok();
        tokio::spawn(async move {
            let mut watched = me.path();
            let mut seen: Option<SystemTime> = mtime(&watched);
            let mut tick = tokio::time::interval(Duration::from_secs(2));
            let mut asleep = asleep_so_far();
            loop {
                tokio::select! {
                    _ = tick.tick() => {
                        let now_asleep = asleep_so_far();
                        if let Some(slept) = woke_from_sleep(asleep, now_asleep) {
                            asleep = now_asleep;
                            me.renew_after_sleep(slept).await;
                            continue;
                        }
                        asleep = now_asleep;
                        if me.path() != watched {
                            // Switched profiles; the switch already loaded the new file.
                            watched = me.path();
                            seen = mtime(&watched);
                            continue;
                        }
                        let now = mtime(&watched);
                        if now != seen {
                            // Let an editor finish writing before reading.
                            tokio::time::sleep(Duration::from_millis(300)).await;
                            seen = mtime(&watched);
                            me.try_reload("config file changed").await;
                        } else {
                            let every = *me.subscription_every.lock().unwrap();
                            let due = every.is_some_and(|e| me.last.lock().unwrap().elapsed() >= e);
                            if due {
                                crate::ruleset::as_scheduled_refresh(me.try_reload("subscription update")).await;
                            }
                        }
                    }
                }
            }
        });
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gateway_mode_needs_a_restart_like_the_other_startup_settings() {
        let plain = Config::parse("[General]\nallow-lan = true\n").unwrap();
        let gateway = Config::parse("[General]\nallow-lan = true\ngateway-mode = true\n").unwrap();
        assert!(Fixed::of(&plain.general) != Fixed::of(&gateway.general), "forwarding and the LAN DNS listener start with enhanced mode");
        assert!(Fixed::of(&plain.general) == Fixed::of(&Config::parse("[General]\nallow-lan = true\n").unwrap().general));
    }

    #[tokio::test]
    async fn reload_retires_the_old_routers_audit_without_closing_its_connections() {
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-retired-audit-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&root).unwrap();
        let text = "[Proxy]\nNode = trojan, 203.0.113.1, 443, password=fixture\n\
            [Egress Guard]\nretired = domains=retired-audit.invalid, policy=Node, expect-ip=198.51.100.1\n\
            [Rule]\nFINAL,DIRECT\n";
        let path = write(&root, "test.conf", text);
        let cfg = Config::parse(text).unwrap();
        let mut router = Router::new(&cfg).unwrap();
        router.set_guard_probe(Arc::new(|node, _| Box::pin(async move {
            Ok(if node == "DIRECT" { "192.0.2.1" } else { "198.51.100.1" }.parse().unwrap())
        })));
        let core = Reloader::start(router, &cfg, &path);
        let old = core.handle.current(); // A long-lived relay can retain this owner.
        let open = |guard: Option<&str>| crate::live::register(crate::live::ConnMeta {
            network: "tcp", target: "retired-audit.invalid:443".into(),
            outbound: if guard.is_some() { "Node" } else { "DIRECT" }.into(),
            guard: guard.map(Into::into), ..Default::default()
        });
        let before = open(None);
        let direct = |_: &str| false;
        assert_eq!(old.guard().audit(std::slice::from_ref(&before), &direct, Instant::now()).len(), 1,
                   "the old guard would close an unguarded connection to this domain");
        crate::live::unregister(before.id);
        // No connection marked with the removed guard is registered: tests run in parallel
        // and share the live list, and another test's Router would audit (and close) it.
        let next = Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
        let replacement = Router::new(&next).unwrap();
        core.install(next, replacement, &path, "remove guard", false).unwrap();
        assert!(!Arc::ptr_eq(&old, &core.handle.current()));
        let after = open(None);
        let monitor = old.guard().status_json(&|_| Vec::new());
        // Cross the real audit/sweep tick while the retired Router remains strongly owned.
        tokio::time::sleep(Duration::from_millis(4250)).await;
        assert!(!after.is_closed(), "the retired audit must not enforce a removed guard on new connections");
        assert_eq!(old.guard().status_json(&|_| Vec::new()), monitor, "retired maintenance does not audit or sweep again");
        assert_eq!(old.decide(&crate::util::Target::new("unrelated.invalid", 443)).await.unwrap().outbound, "DIRECT");
        crate::live::unregister(after.id);
    }

    #[test]
    fn only_a_real_sleep_renews_connections() {
        let a = asleep_so_far();
        // Two clocks read one after the other differ by a few nanoseconds either way.
        assert!(asleep_so_far() + Duration::from_millis(1) >= a, "time asleep never goes back");
        assert_eq!(woke_from_sleep(Duration::from_secs(100), Duration::from_secs(100)), None);
        assert_eq!(woke_from_sleep(Duration::from_secs(100), Duration::from_secs(105)), None);
        assert_eq!(woke_from_sleep(Duration::from_secs(100), Duration::from_secs(3700)), Some(Duration::from_secs(3600)));
        assert_eq!(woke_from_sleep(Duration::from_secs(100), Duration::from_secs(50)), None);
    }

    #[tokio::test]
    async fn switching_to_cached_profile_does_not_wait_for_expired_resource_downloads() {
        let (_root, path, cache, listener) = expired_subscription_fixture().await;
        let initial = write(&_root, "initial.conf", "[Rule]\nFINAL,DIRECT\n");
        let (cfg, router) = build(read_config(&initial).unwrap(), &initial, true).await.unwrap();
        let core = Reloader::start(router, &cfg, &initial);
        tokio::time::timeout(Duration::from_millis(300), core.switch_profile(&path)).await.unwrap().unwrap();
        assert_eq!(core.path(), path);
        assert_eq!(core.subscriptions.read().unwrap()[0].node_count, 1);
        assert!(tokio::time::timeout(Duration::from_millis(60), listener.accept()).await.is_err());
        std::fs::remove_file(cache).unwrap();
    }

    #[tokio::test]
    async fn failed_source_without_cache_keeps_live_router_and_explicit_empty_can_replace_it() {
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-failed-reload-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&root).unwrap();
        let path = root.join("test.conf").to_string_lossy().into_owned();
        let source = root.join("nodes.txt");
        std::fs::write(&source, "HK = trojan, old.example, 443, password=fixture\n").unwrap();
        std::fs::write(&path, "[Subscription]\nAirport = policy-path=nodes.txt\n[Proxy Group]\nP = select, use=Airport\n[Rule]\nFINAL,P\n").unwrap();
        let (cfg, router) = build(read_config(&path).unwrap(), &path, true).await.unwrap();
        let core = Reloader::start(router, &cfg, &path);
        let before = core.handle.current();
        std::fs::remove_file(&source).unwrap();
        assert!(core.reload("test failure").await.unwrap_err().to_string().contains("keeping the current config"));
        assert!(Arc::ptr_eq(&before, &core.handle.current()));
        assert_eq!(core.subscriptions.read().unwrap()[0].node_count, 1);
        assert!(core.refresh_startup_cache(None).await.is_err());
        assert!(Arc::ptr_eq(&before, &core.handle.current()));
        std::fs::write(&source, "proxies: []\n").unwrap();
        core.reload("explicit empty").await.unwrap();
        assert!(!Arc::ptr_eq(&before, &core.handle.current()));
        assert_eq!(core.subscriptions.read().unwrap()[0].node_count, 0);
        assert!(core.subscriptions.read().unwrap()[0].last_error.is_none());
    }

    #[tokio::test]
    async fn expired_cache_serves_traffic_before_background_subscription_and_rule_refresh() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-startup-refresh-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&root).unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let sub = format!("{origin}/sub");
        let rules = format!("{origin}/rules");
        let sub_cache = ruleset::cache_path(&sub, None);
        let rules_cache = ruleset::cache_path(&rules, None);
        std::fs::create_dir_all(sub_cache.parent().unwrap()).unwrap();
        std::fs::write(&sub_cache, "Old = trojan, old.example, 443, password=fixture\n").unwrap();
        std::fs::write(&rules_cache, "cached.example\n").unwrap();
        for path in [&sub_cache, &rules_cache] {
            std::fs::File::open(path).unwrap().set_modified(SystemTime::UNIX_EPOCH).unwrap();
        }
        let path = write(&root, "start.conf", &format!("[Subscription]\nAir = policy-path={sub}\n[Proxy Group]\nMain = select, DIRECT, REJECT, use=Air\n[Rule]\nDOMAIN-SET,{rules},REJECT\nFINAL,DIRECT\n"));
        let (request_tx, mut request_rx) = tokio::sync::oneshot::channel();
        let (release_tx, release_rx) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") { request.push(socket.read_u8().await.unwrap()); }
            assert!(request.starts_with(b"GET /sub "));
            request_tx.send(()).unwrap();
            release_rx.await.unwrap();
            let body = "Old = trojan, old.example, 443, password=fixture\nNew = trojan, new.example, 443, password=fixture\n";
            socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
            let (mut socket, _) = listener.accept().await.unwrap();
            request.clear();
            while !request.ends_with(b"\r\n\r\n") { request.push(socket.read_u8().await.unwrap()); }
            assert!(request.starts_with(b"GET /rules "));
            let body = "updated.example\n";
            socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
        });
        let (cfg, router, refresh) = tokio::time::timeout(Duration::from_millis(500), build_for_startup(read_config(&path).unwrap(), &path)).await.unwrap().unwrap();
        assert!(refresh);
        assert_eq!(cfg.subscriptions[0].node_count, 1);
        assert!(cfg.subscriptions[0].last_error.is_none());
        let core = Reloader::start(router, &cfg, &path);
        core.select("Main", "REJECT").await.unwrap();
        core.spawn_startup_refresh();
        assert!(tokio::time::timeout(Duration::from_millis(80), &mut request_rx).await.is_err(), "Refresh must wait for readiness");
        core.mark_ready();
        tokio::time::timeout(Duration::from_secs(2), request_rx).await.unwrap().unwrap();
        assert!(core.ready());
        assert_eq!(core.subscriptions.read().unwrap()[0].node_count, 1, "An in-flight refresh must leave cached nodes available");
        tokio::time::timeout(Duration::from_millis(200), core.select("Main", "DIRECT")).await.unwrap().unwrap();
        tokio::time::timeout(Duration::from_millis(200), core.select("Main", "REJECT")).await.unwrap().unwrap();
        let target = crate::util::Target::new("cached.example", 443);
        assert_eq!(core.handle.current().decide(&target).await.unwrap().policy, "REJECT");
        // The control API must stay responsive while a download is deliberately stalled.
        let api_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let api_address = api_listener.local_addr().unwrap();
        let api = tokio::spawn(crate::api::serve_listener(api_listener, core.clone()));
        let mut client = tokio::net::TcpStream::connect(api_address).await.unwrap();
        client.write_all(b"GET /v1/status HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n").await.unwrap();
        let mut response = String::new();
        tokio::time::timeout(Duration::from_millis(500), client.read_to_string(&mut response)).await.unwrap().unwrap();
        assert!(response.contains("\"ready\":true"), "{response}");
        release_tx.send(()).unwrap();
        server.await.unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while core.subscriptions.read().unwrap()[0].node_count != 2 {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        }).await.unwrap();
        assert_eq!(core.handle.current().resolve("Main").unwrap(), "REJECT", "Refresh must preserve the user's selection");
        assert_eq!(core.handle.current().decide(&crate::util::Target::new("updated.example", 443)).await.unwrap().policy, "REJECT");
        assert_eq!(core.handle.current().decide(&target).await.unwrap().policy, "DIRECT");
        api.abort();
        for path in [&sub_cache, &rules_cache] {
            let _ = std::fs::remove_file(path);
            let _ = std::fs::remove_file(path.with_extension("meta.json"));
        }
        std::fs::remove_dir_all(root).unwrap();
    }

    fn write(dir: &Path, name: &str, text: &str) -> String {
        let p = dir.join(name);
        std::fs::write(&p, text).unwrap();
        std::fs::canonicalize(p).unwrap().to_string_lossy().into_owned()
    }

    async fn expired_subscription_fixture() -> (crate::util::TestPath, String, std::path::PathBuf, tokio::net::TcpListener) {
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-refresh-failure-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&root).unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let source = format!("http://{}/sub", listener.local_addr().unwrap());
        let cache = ruleset::cache_path(&source, None);
        std::fs::create_dir_all(cache.parent().unwrap()).unwrap();
        std::fs::write(&cache, "Old = trojan, old.example, 443, password=fixture\n").unwrap();
        std::fs::File::open(&cache).unwrap().set_modified(SystemTime::UNIX_EPOCH).unwrap();
        let path = write(&root, "start.conf", &format!("[Subscription]\nAir=policy-path={source}\n[Proxy Group]\nMain=select,DIRECT,use=Air\n[Rule]\nFINAL,DIRECT\n"));
        (root, path, cache, listener)
    }

    #[tokio::test]
    async fn manual_refresh_policy_cannot_be_consumed_by_a_concurrent_cached_build() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let (root, path, cache, listener) = expired_subscription_fixture().await;
        std::fs::File::open(&cache).unwrap().set_modified(SystemTime::now()).unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") { request.push(socket.read_u8().await.unwrap()); }
            let body = "New = trojan, new.example, 443, password=fixture\n";
            socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
        });
        subscription::with_refresh(true, async {
            let background_path = path.clone();
            let (cached, _) = tokio::time::timeout(Duration::from_secs(2), tokio::spawn(async move {
                build(read_config(&background_path).unwrap(), &background_path, true).await.unwrap()
            })).await.unwrap().unwrap();
            assert_eq!(cached.subscriptions[0].nodes, ["Old"]);
            let (updated, _) = tokio::time::timeout(Duration::from_secs(2), build(read_config(&path).unwrap(), &path, true)).await.unwrap().unwrap();
            assert_eq!(updated.subscriptions[0].nodes, ["New"]);
        }).await;
        server.await.unwrap();
        let _ = std::fs::remove_file(cache.with_extension("meta.json"));
        std::fs::remove_file(cache).unwrap();
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn failed_background_update_keeps_cached_nodes_and_exposes_the_failure() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let (root, path, cache, listener) = expired_subscription_fixture().await;
        let original = std::fs::read(&cache).unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") { request.push(socket.read_u8().await.unwrap()); }
            socket.write_all(b"HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\n\r\n").await.unwrap();
        });
        let (cfg, router, refresh) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
        assert!(refresh);
        let core = Reloader::start(router, &cfg, &path);
        core.mark_ready();
        core.refresh_startup_cache(None).await.unwrap();
        server.await.unwrap();
        let sources = core.subscriptions.read().unwrap();
        assert_eq!(sources[0].node_count, 1);
        assert!(sources[0].last_error.as_ref().unwrap().raw.contains("503"));
        assert!(core.ready());
        assert_eq!(std::fs::read(&cache).unwrap(), original);
        std::fs::remove_file(cache).unwrap();
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn background_refresh_retries_stale_fallback_and_recovers_without_waiting_for_daily_update() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let (root, path, cache, listener) = expired_subscription_fixture().await;
        let server = tokio::spawn(async move {
            for success in [false, true] {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut request = Vec::new();
                while !request.ends_with(b"\r\n\r\n") { request.push(socket.read_u8().await.unwrap()); }
                if success {
                    let body = "New = trojan, new.example, 443, password=fixture\n";
                    socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
                } else {
                    socket.write_all(b"HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\n\r\n").await.unwrap();
                }
            }
        });
        let (cfg, router, _) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
        let core = Reloader::start(router, &cfg, &path);
        core.mark_ready();
        core.spawn_startup_refresh_with_delays(&[Duration::from_millis(30)]);
        tokio::time::timeout(Duration::from_secs(3), async {
            loop {
                let sources = core.subscriptions.read().unwrap().clone();
                if sources[0].last_error.is_none() && sources[0].nodes == ["New"] { break; }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        }).await.unwrap();
        server.await.unwrap();
        assert!(core.ready());
        assert!(std::fs::read_to_string(&cache).unwrap().starts_with("New ="));
        let _ = std::fs::remove_file(cache.with_extension("meta.json"));
        std::fs::remove_file(cache).unwrap();
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn profile_switch_cancels_pending_startup_retry() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let (root, path, cache, listener) = expired_subscription_fixture().await;
        let (cfg, router, _) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
        let core = Reloader::start(router, &cfg, &path);
        core.mark_ready();
        core.spawn_startup_refresh_with_delays(&[Duration::from_millis(200)]);
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") { request.push(socket.read_u8().await.unwrap()); }
        socket.write_all(b"HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\n\r\n").await.unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while core.subscriptions.read().unwrap()[0].last_error.is_none() {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        }).await.unwrap();
        let next = write(&root, "next.conf", "[Rule]\nFINAL,REJECT\n");
        core.switch_profile(&next).await.unwrap();
        assert!(tokio::time::timeout(Duration::from_millis(400), listener.accept()).await.is_err());
        assert_eq!(core.path(), next);
        std::fs::remove_file(cache).unwrap();
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn profile_switch_before_readiness_cancels_the_original_startup_refresh() {
        let (root, path, cache, listener) = expired_subscription_fixture().await;
        let (cfg, router, _) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
        let core = Reloader::start(router, &cfg, &path);
        core.spawn_startup_refresh_with_delays(&[Duration::from_millis(20)]);
        let next = write(&root, "next.conf", "[Rule]\nFINAL,REJECT\n");
        core.switch_profile(&next).await.unwrap();
        let installed = core.handle.current();
        core.mark_ready();
        assert!(tokio::time::timeout(Duration::from_millis(150), listener.accept()).await.is_err());
        assert!(Arc::ptr_eq(&installed, &core.handle.current()), "Old startup work must not rebuild the newly selected profile");
        std::fs::remove_file(cache).unwrap();
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn rule_only_refresh_retries_stale_fallback_and_stops_at_limit() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-rule-retry-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&root).unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let source = format!("http://{}/rules", listener.local_addr().unwrap());
        let cache = ruleset::cache_path(&source, None);
        std::fs::create_dir_all(cache.parent().unwrap()).unwrap();
        std::fs::write(&cache, "cached.example\n").unwrap();
        std::fs::File::open(&cache).unwrap().set_modified(SystemTime::UNIX_EPOCH).unwrap();
        let path = write(&root, "rules.conf", &format!("[Rule]\nDOMAIN-SET,{source},REJECT\nFINAL,DIRECT\n"));
        let (cfg, router, refresh) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
        assert!(refresh);
        assert!(cfg.subscriptions.is_empty());
        let core = Reloader::start(router, &cfg, &path);
        core.mark_ready();
        core.spawn_startup_refresh_with_delays(&[Duration::from_millis(20)]);
        for _ in 0..2 {
            let (mut socket, _) = tokio::time::timeout(Duration::from_secs(2), listener.accept()).await.unwrap().unwrap();
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") { request.push(socket.read_u8().await.unwrap()); }
            socket.write_all(b"HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\n\r\n").await.unwrap();
        }
        assert!(tokio::time::timeout(Duration::from_millis(150), listener.accept()).await.is_err());
        let decision = core.handle.current().decide(&crate::util::Target::new("cached.example", 443)).await.unwrap();
        assert_eq!(decision.policy, "REJECT");
        assert_eq!(std::fs::read_to_string(&cache).unwrap(), "cached.example\n");
        std::fs::remove_file(cache).unwrap();
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn downloaded_nodes_do_not_replace_cache_until_router_validation_succeeds() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let (_root, path, cache, listener) = expired_subscription_fixture().await;
        let original = std::fs::read(&cache).unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") { request.push(socket.read_u8().await.unwrap()); }
            let body = "New = trojan, new.example, 443, password=fixture\n";
            socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
        });
        let mut cfg = read_config(&path).unwrap();
        cfg.groups[0].options.push("Missing".into());
        assert!(build(cfg, &path, true).await.is_err());
        server.await.unwrap();
        assert_eq!(std::fs::read(&cache).unwrap(), original);
        assert!(!cache.with_extension("meta.json").exists());
        std::fs::remove_file(cache).unwrap();
    }

    #[tokio::test]
    async fn invalid_http_200_subscription_does_not_replace_cached_nodes_or_bytes() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let (root, path, cache, listener) = expired_subscription_fixture().await;
        let original = std::fs::read(&cache).unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") { request.push(socket.read_u8().await.unwrap()); }
            let body = "<html>Captive portal login</html>";
            socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
        });
        let (cfg, router, refresh) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
        assert!(refresh);
        let core = Reloader::start(router, &cfg, &path);
        core.mark_ready();
        core.refresh_startup_cache(None).await.unwrap();
        server.await.unwrap();
        assert_eq!(core.subscriptions.read().unwrap()[0].node_count, 1);
        assert!(core.subscriptions.read().unwrap()[0].last_error.as_ref().unwrap().raw.contains("invalid"));
        assert_eq!(std::fs::read(&cache).unwrap(), original);
        assert!(core.ready());
        std::fs::remove_file(cache).unwrap();
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn startup_refresh_rejects_changed_listener_or_tun_settings_before_downloading() {
        let (root, path, cache, listener) = expired_subscription_fixture().await;
        let original = std::fs::read_to_string(&path).unwrap();
        let (cfg, router, _) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
        let core = Reloader::start(router, &cfg, &path);
        let previous = core.handle.current();
        core.mark_ready();
        for setting in ["api-listen=127.0.0.1:44001", "enhanced-mode=true"] {
            std::fs::write(&path, format!("[General]\n{setting}\n{original}")).unwrap();
            let error = tokio::time::timeout(Duration::from_millis(200), core.refresh_startup_cache(None)).await.unwrap().unwrap_err();
            assert!(error.to_string().contains("restart required"));
            assert!(Arc::ptr_eq(&core.handle.current(), &previous));
        }
        assert!(tokio::time::timeout(Duration::from_millis(30), listener.accept()).await.is_err());
        std::fs::remove_file(cache).unwrap();
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn background_refresh_cannot_overwrite_a_profile_selected_during_download() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let (root, path, cache, listener) = expired_subscription_fixture().await;
        let (request_tx, request_rx) = tokio::sync::oneshot::channel();
        let (release_tx, release_rx) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") { request.push(socket.read_u8().await.unwrap()); }
            request_tx.send(()).unwrap();
            release_rx.await.unwrap();
            let body = "New = trojan, new.example, 443, password=fixture\n";
            socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
        });
        let (cfg, router, _) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
        let core = Reloader::start(router, &cfg, &path);
        core.mark_ready();
        let worker = { let core = core.clone(); tokio::spawn(async move { core.refresh_startup_cache(None).await }) };
        tokio::time::timeout(Duration::from_secs(2), request_rx).await.unwrap().unwrap();
        let next = write(&root, "next.conf", "[Rule]\nFINAL,REJECT\n");
        tokio::time::timeout(Duration::from_millis(500), core.switch_profile(&next)).await.unwrap().unwrap();
        let selected = core.handle.current();
        release_tx.send(()).unwrap();
        worker.await.unwrap().unwrap();
        server.await.unwrap();
        assert_eq!(core.path(), next);
        assert!(Arc::ptr_eq(&core.handle.current(), &selected));
        assert!(core.subscriptions.read().unwrap().is_empty());
        assert!(std::fs::read_to_string(&cache).unwrap().starts_with("Old ="));
        assert!(!cache.with_extension("meta.json").exists(), "Superseded downloads must not publish metadata either");
        std::fs::remove_file(cache).unwrap();
        std::fs::remove_dir_all(root).unwrap();
    }

    /// A subscription update holds only the build lock while it downloads, so a node
    /// switch is acknowledged at once and the choice survives into the rebuilt router.
    #[tokio::test]
    async fn selection_is_not_delayed_by_a_subscription_download_and_survives_it() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let (root, path, cache, listener) = expired_subscription_fixture().await;
        let (request_tx, request_rx) = tokio::sync::oneshot::channel();
        let (release_tx, release_rx) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") { request.push(socket.read_u8().await.unwrap()); }
            request_tx.send(()).unwrap();
            release_rx.await.unwrap();
            let body = "Old = trojan, old.example, 443, password=fixture\nNew = trojan, new.example, 443, password=fixture\n";
            socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
        });
        let (cfg, router, _) = build_for_startup(read_config(&path).unwrap(), &path).await.unwrap();
        let core = Reloader::start(router, &cfg, &path);
        core.mark_ready();
        let main = core.handle.current().groups().into_iter().find(|g| g.name == "Main").unwrap();
        assert_eq!(main.selected, "DIRECT");
        // Subscription nodes carry their source in the option name.
        let old = main.options.iter().map(|o| o.name.clone()).find(|n| n.contains("Old")).expect("cached node");
        let update = { let core = core.clone(); tokio::spawn(async move { core.update_subscriptions().await }) };
        tokio::time::timeout(Duration::from_secs(2), request_rx).await.unwrap().unwrap();
        // The download is in flight and will not finish until released.
        tokio::time::timeout(Duration::from_millis(500), core.select("Main", &old)).await
            .expect("a selection must not wait for the download").unwrap();
        assert_eq!(core.handle.current().groups().into_iter().find(|g| g.name == "Main").unwrap().selected, old);
        release_tx.send(()).unwrap();
        update.await.unwrap().unwrap();
        server.await.unwrap();
        let main = core.handle.current().groups().into_iter().find(|g| g.name == "Main").unwrap();
        assert!(main.options.iter().any(|o| o.name.contains("New")), "the update must have installed the new nodes");
        assert_eq!(main.selected, old, "the choice made during the download is carried into the new router");
        let _ = std::fs::remove_file(&cache);
        let _ = std::fs::remove_file(cache.with_extension("meta.json"));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn app_config_migration_is_persisted_and_scoped() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-migrate-{}", std::process::id())));
        std::fs::create_dir_all(&dir).unwrap();
        let body = "[General]\nhttp-listen = 6152\nsocks5-listen = 127.0.0.1:6153\napi-listen = 127.0.0.1:6170\n[Proxy Group]\nProxy = select, DIRECT\n[Rule]\nDOMAIN-SUFFIX,local,DIRECT\nIP-CIDR,10.0.0.0/8,DIRECT,no-resolve\nFINAL,Proxy\n";
        let app = format!("# Sluice config created by the app. Edit it, then press Reload.\n{body}");
        let path = write(&dir, "app.conf", &app);
        let cfg = read_config(&path).unwrap();
        assert_eq!(cfg.general.http_listen.as_deref(), Some("127.0.0.1:6252"));
        assert_eq!(cfg.general.socks5_listen.as_deref(), Some("127.0.0.1:6253"));
        assert_eq!(cfg.general.api_listen.as_deref(), Some("127.0.0.1:6170"));
        assert_eq!(cfg.general.geoip_db.as_deref(), Some("builtin:cn"));
        let migrated = std::fs::read_to_string(&path).unwrap();
        for rule in APP_DIRECT_RULES {
            assert_eq!(migrated.matches(rule).count(), 1, "{rule}: {migrated}");
            assert!(migrated.find(rule).unwrap() < migrated.find("FINAL,Proxy").unwrap());
        }
        let router = Router::new(&cfg).unwrap();
        assert!(router.groups().iter().any(|g| g.name == "Proxy"));
        read_config(&path).unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), migrated);
        for (i, text) in [body.to_string(), app.replace("6153", "7000"), app.replace("6152", "6252").replace("6153", "6253")].into_iter().enumerate() {
            let path = write(&dir, &format!("custom{i}.conf"), &text);
            read_config(&path).unwrap();
            assert_eq!(std::fs::read_to_string(path).unwrap(), text);
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn starter_config_has_working_private_and_cn_rules() {
        let swift = include_str!("../apps/macos/Sources/SluiceApp/Core.swift");
        let text = swift.split("static let starterConfig = \"\"\"").nth(1).unwrap().split("\"\"\"").next().unwrap();
        let cfg = Config::parse(text).unwrap();
        let router = Router::new(&cfg).unwrap();
        for ip in ["10.1.2.3:80", "172.16.1.1:80", "192.168.1.1:80", "127.0.0.1:80", "169.254.1.1:80", "[fc00::1]:80", "[fe80::1]:80", "114.114.114.114:80", "[240e::1]:80"] {
            let d = router.decide(&crate::util::Target::parse_authority(ip, 80).unwrap()).await.unwrap();
            assert_eq!(d.policy, "DIRECT", "{ip}");
            assert_ne!(d.rule, "FINAL", "{ip}");
        }
        let d = router.decide(&crate::util::Target::parse_authority("8.8.8.8:80", 80).unwrap()).await.unwrap();
        assert_eq!(d.rule, "FINAL");
        assert_eq!(d.policy, "Proxy");
        assert!(text.contains("# RULE-SET,"));
    }

    #[test]
    fn restores_saved_selection_graph_atomically() {
        let cfg = Config::parse("[Proxy Group]\nA = select, DIRECT, B\nB = select, A, DIRECT\n[Rule]\nFINAL,A\n").unwrap();
        let router = Router::new(&cfg).unwrap();
        let saved = [("A".into(), "B".into()), ("B".into(), "DIRECT".into())].into_iter().collect();
        router.restore_selections(&saved);
        assert_eq!(selections(&router), saved);
        let cycle = [("A".into(), "B".into()), ("B".into(), "A".into())].into_iter().collect();
        router.restore_selections(&cycle);
        assert_eq!(selections(&router), saved);
    }

    #[test]
    fn a_renamed_node_stays_chosen_by_its_server() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-identity-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        let config = dir.join("p.conf");
        let config = config.to_str().unwrap();
        let profile = |hk: &str| Config::parse(&format!("[Proxy]\n{hk} = trojan, hk.example, 443, password=x\nJP 01 = trojan, jp.example, 443, password=x\nSG 01 = trojan, jp.example, 8443, password=x\n[Proxy Group]\nMain = select, JP 01, {hk}, SG 01\n[Rule]\nFINAL,Main\n")).unwrap();
        let first = Router::new(&profile("HK 01")).unwrap();
        first.select("Main", "HK 01").unwrap();
        save_selections(&first, config).unwrap();
        // The provider renames the node but keeps the server.
        let renamed = Router::new(&profile("🇭🇰 香港 01")).unwrap();
        restore_selections(&renamed, config);
        assert_eq!(selections(&renamed)["Main"], "🇭🇰 香港 01");
        // Another server is never taken for it.
        let moved = Router::new(&Config::parse("[Proxy]\nHK 02 = trojan, hk2.example, 443, password=x\nJP 01 = trojan, jp.example, 443, password=x\n[Proxy Group]\nMain = select, JP 01, HK 02\n[Rule]\nFINAL,Main\n").unwrap()).unwrap();
        restore_selections(&moved, config);
        assert_eq!(selections(&moved)["Main"], "JP 01");
    }

    #[tokio::test]
    async fn selections_survive_new_cores_and_ignore_stale_entries() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-selection-test-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&dir).unwrap();
        let path = write(&dir, "a.conf", "[Proxy Group]\nProxy = select, DIRECT, REJECT\n[Rule]\nFINAL,Proxy\n");
        let cfg = read_config(&path).unwrap();
        let first = Reloader::start(Router::new(&cfg).unwrap(), &cfg, &path);
        first.select("Proxy", "REJECT").await.unwrap();
        let second = Reloader::start(Router::new(&cfg).unwrap(), &cfg, &path);
        assert_eq!(second.handle.current().groups()[0].selected, "REJECT");
        // A root/user mode switch uses exactly the same sibling state file.
        let mut enabled = read_config(&path).unwrap();
        enabled.general.enhanced_mode = true;
        let third = Reloader::start(Router::new(&enabled).unwrap(), &enabled, &path);
        assert_eq!(third.handle.current().groups()[0].selected, "REJECT");
        std::fs::write(selection_path(&path), br#"{"Proxy":"removed", "OldGroup":"DIRECT"}"#).unwrap();
        let stale = Reloader::start(Router::new(&cfg).unwrap(), &cfg, &path);
        assert_eq!(stale.handle.current().groups()[0].selected, "DIRECT");
        std::fs::write(&path, "[General]\nenhanced-mode = true\n[Rule]\nFINAL,DIRECT\n").unwrap();
        assert!(first.reload("test").await.unwrap_err().to_string().contains("restart required"));
        assert!(!first.enhanced_mode());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn switching_profiles_restores_the_target_choices_without_inheriting_same_named_groups() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-profile-choices-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&dir).unwrap();
        let text = "[Proxy Group]\nProxy = select, DIRECT, REJECT\n[Rule]\nFINAL,Proxy\n";
        let a = write(&dir, "a.conf", text);
        let b = write(&dir, "b.conf", text);
        let cfg = read_config(&a).unwrap();
        let core = Reloader::start(Router::new(&cfg).unwrap(), &cfg, &a);
        core.select("Proxy", "REJECT").await.unwrap();
        core.switch_profile(&b).await.unwrap();
        assert_eq!(core.handle.current().resolve("Proxy").unwrap(), "DIRECT");
        core.select("Proxy", "DIRECT").await.unwrap();
        core.switch_profile(&a).await.unwrap();
        assert_eq!(core.handle.current().resolve("Proxy").unwrap(), "REJECT");
        core.reload("same profile").await.unwrap();
        assert_eq!(core.handle.current().resolve("Proxy").unwrap(), "REJECT");
        core.switch_profile(&b).await.unwrap();
        assert_eq!(core.handle.current().resolve("Proxy").unwrap(), "DIRECT");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn profile_switch_expands_imported_groups_nodes_and_dynamic_sources_before_validation() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-profile-import-switch-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&dir).unwrap();
        let a = write(&dir, "a.conf", "[Rule]\nFINAL,DIRECT\n");
        let source = "[Proxy]\nHK = trojan, hk.example, 443, password=fixture\n[Proxy Group]\n节点选择 = select, 自动选择, DIRECT\n自动选择 = select, HK\n[Rule]\nDOMAIN-KEYWORD,mojie,自动选择\nFINAL,节点选择\n";
        let source_path = write(&dir, "source.txt", source);
        let source_url = url::Url::from_file_path(&source_path).unwrap();
        let imported = crate::profile_import::convert(source, source_url.as_str(), "").unwrap();
        // Match the device settings of the currently running fixture.
        let imported = imported.lines().filter(|line| !line.contains("-listen =")).collect::<Vec<_>>().join("\n");
        let b = write(&dir, "b.conf", &imported);
        let cfg = read_config(&a).unwrap();
        let core = Reloader::start(Router::new(&cfg).unwrap(), &cfg, &a);
        core.switch_profile(&b).await.unwrap();
        assert_eq!(core.path(), b);
        let router = core.handle.current();
        assert_eq!(router.resolve("节点选择").unwrap(), "@导入来源/HK");
        let decision = router.decide(&crate::util::Target::parse_authority("mojie.example:443", 443).unwrap()).await.unwrap();
        assert_eq!(decision.policy, "自动选择");
        assert_eq!(std::fs::read_to_string(&b).unwrap(), imported);
        for (name, group) in [("dynamic", "Own = select, use=Airport"), ("pinned", "Own = select, @Airport/HK")] {
            let text = format!("[Subscription]\nAirport = policy-path=\"{source_url}\", import-groups=false\n[Proxy Group]\n{group}\n[Rule]\nFINAL,Own\n");
            let path = write(&dir, &format!("{name}.conf"), &text);
            core.switch_profile(&path).await.unwrap();
            assert_eq!(core.handle.current().resolve("Own").unwrap(), "@Airport/HK");
        }
        let invalid = write(&dir, "invalid.conf", &imported.replace("mojie,自动选择", "mojie,Missing"));
        let previous_path = core.path();
        let previous = core.handle.current();
        assert!(core.switch_profile(&invalid).await.is_err());
        assert_eq!(core.path(), previous_path);
        assert!(Arc::ptr_eq(&core.handle.current(), &previous));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn profile_switch_validates_and_keeps_old_on_error() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-profile-test-{}", std::process::id())));
        std::fs::create_dir_all(&dir).unwrap();
        let a = write(&dir, "a.conf", "[Rule]\nFINAL,DIRECT\n");
        let b = write(&dir, "b.conf", "[Proxy Group]\nG = select, DIRECT, REJECT\n[Rule]\nFINAL,G\n");
        let bad = write(&dir, "bad.conf", "[Rule]\nFINAL,NoSuchPolicy\n");
        let garbage = write(&dir, "garbage.conf", "[Proxy]\nA = vless, h, 1\n");
        assert_eq!(sibling_profiles(&a), vec![a.clone(), b.clone(), bad.clone(), garbage.clone()]);

        let cfg = read_config(&a).unwrap();
        let r = Reloader::start(Router::new(&cfg).unwrap(), &cfg, &a);
        for path in [&bad, &garbage, &dir.join("missing.conf").to_string_lossy().into_owned()] {
            let previous = r.handle.current();
            assert!(r.switch_profile(path).await.is_err());
            assert_eq!(r.path(), a);
            assert!(Arc::ptr_eq(&r.handle.current(), &previous));
        }
        r.switch_profile(&b).await.unwrap();
        assert_eq!(r.path(), b);
        assert_eq!(r.handle.current().groups()[0].name, "G");
        // A subscription group with no inline members is validated after expansion.
        write(&dir, "empty.txt", "");
        let sub = write(&dir, "sub.conf", "[Proxy Group]\nS = select, policy-path=empty.txt\n[Rule]\nFINAL,S\n");
        r.switch_profile(&sub).await.unwrap();
        assert_eq!(r.handle.current().resolve("S").unwrap(), "REJECT");
        std::fs::remove_dir_all(&dir).ok();
    }
}
