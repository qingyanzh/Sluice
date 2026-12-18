//! Config loading and hot reload. The active [`Router`] sits behind a [`RouterHandle`];
//! a reload builds a new one off to the side and swaps it in, so new connections use the
//! new config while existing ones finish on the old router.

use std::path::Path;
use std::sync::Arc;
use parking_lot::{Mutex, RwLock};
use std::time::{Duration, Instant, SystemTime};

use anyhow::{anyhow, bail, Context, Result};
use log::{info, warn};

use crate::config::{Config, General};
use crate::router::Router;
use crate::{ruleset, subscription};

pub struct RouterHandle(RwLock<Arc<Router>>);

impl RouterHandle {
    pub fn current(&self) -> Arc<Router> {
        self.0.read().clone()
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
    Ok((cfg, text))
}

fn config_dir(path: &str) -> &Path {
    Path::new(path).parent().unwrap_or(Path::new("."))
}

fn rule_set_interval(cfg: &Config) -> Duration {
    Duration::from_secs(cfg.general.rule_set_update_interval.unwrap_or(86400).max(60))
}

/// Shortest `update-interval` among subscriptions, modules and scripts, if there are any.
fn subscription_interval(cfg: &Config) -> Option<Duration> {
    cfg.providers.iter().map(|p| if p.template { p.update_interval_secs.min(crate::subscription::TEMPLATE_CHECK_SECS) } else { p.update_interval_secs })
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
            Ok(regions) => cfg.node_regions = regions.into_iter().filter_map(|(k, v)| {
                let region = v.trim().to_ascii_uppercase();
                (region.len() == 2 && region.bytes().all(|b| b.is_ascii_alphabetic())).then_some((k, region))
            }).collect(),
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

/// The profile's saved state: its selections, and where its node tests are recorded.
pub fn restore_selections(router: &Router, config: &str) {
    router.attach_test_history(config);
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

/// The exit layer of `netstate`'s path, from the router in use: the fallback node's real
/// connections, and the on-demand check through it (`services::Checker`). Weak, so the
/// state never keeps a stopped core's router alive.
struct ExitOf(std::sync::Weak<Reloader>);

impl crate::netstate::ExitSource for ExitOf {
    fn reading(&self, since: Instant) -> crate::stats::quality::ExitReading {
        self.0.upgrade().map_or_else(crate::stats::quality::ExitReading::unknown, |r| r.handle.current().exit_reading(since))
    }

    fn check(&self) -> std::pin::Pin<Box<dyn std::future::Future<Output = crate::stats::quality::ExitReading> + Send>> {
        let reloader = self.0.clone();
        Box::pin(async move {
            use crate::stats::quality::{ExitOutcome, ExitReading};
            let Some(reloader) = reloader.upgrade() else { return ExitReading::unknown() };
            let router = reloader.handle.current();
            match router.fallback_node() {
                Some(node) if router.checks_exit(&node) => reloader.services.exit(&router, &node).await,
                node => ExitReading { fingerprint: node.as_deref().and_then(|n| router.node_fingerprint(n)), node, outcome: ExitOutcome::Unknown, checked: true },
            }
        })
    }
}

pub struct Reloader {
    pub(crate) services: crate::services::Checker,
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

/// Starts the router's background work (health checks, rule-set refresh).
fn activate(router: &Arc<Router>, cfg: &Config, path: &str) {
    crate::problem::replace("config", crate::problem::of_config(cfg));
    crate::problem::replace("rule_sets", crate::problem::of_rule_sets(&router.rule_sets()));
    // The rules that refused an encrypted DNS server may have changed; a refusal reports again.
    crate::problem::clear_prefix("dns-refused:");
    crate::capability::record_check("guard-routing",0,0,0,0);
    crate::capability::record_check("guard-sockets",0,0,0,0);
    router.spawn_health_checks();
    router.spawn_rule_set_refresh(rule_set_interval(cfg), path);
}

/// Starts watching the network, before anything that waits for it. `SLUICE_NETSTATE=off`
/// (isolated end-to-end runs) leaves it `unknown`: no reading of this Mac's network, no
/// probes, background work never waits.
pub fn watch_network() {
    #[cfg(target_os = "macos")]
    if std::env::var_os("SLUICE_NETSTATE").is_none_or(|v| v != "off") { crate::netstate::spawn_monitor(); }
}

impl Reloader {
    pub fn start(router: Router, cfg: &Config, path: &str) -> Arc<Self> {
        let router = Arc::new(router);
        restore_selections(&router, path);
        activate(&router, cfg, path);
        let handle = Arc::new(RouterHandle(RwLock::new(router)));
        crate::dns::set_router(handle.clone());
        ruleset::set_download_router(&handle);
        let reloader = Arc::new(Reloader {
            services: crate::services::Checker::default(),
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
        });
        crate::netstate::set_exit_source(Arc::new(ExitOf(Arc::downgrade(&reloader))));
        reloader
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
    /// `only`: one subscription by name; the others keep their cache.
    pub async fn update_subscriptions(&self, only: Option<&str>) -> Result<String> {
        let _one_build = self.builds.lock().await;
        let path = self.path();
        match only {
            // Only the named subscription's download is asked for (`Refresh::asks_for`); the
            // rest of the build is an ordinary reload.
            Some(name) => {
                subscription::require_named(&read_config(&path)?, name)?;
                subscription::with_refresh_of(name, self.reload_from(&path, "subscription update requested")).await
            }
            None => ruleset::as_requested(subscription::with_refresh(true, self.reload_from(&path, "subscription update requested"))).await,
        }
    }

    /// Downloads every remote rule set of the running profile now; each keeps what it had
    /// when its download fails. Returns how many were refreshed and the failures.
    /// Downloads the remote rule sets now (`only`: just the one with that source); each keeps its
    /// copy when its download fails.
    pub async fn update_rule_sets(&self, only: Option<&str>) -> (usize, Vec<String>) {
        let path = self.path();
        let router = self.handle.current();
        let mut updated = 0;
        let mut failed = Vec::new();
        for set in router.rule_sets().into_iter().filter(|s| s.is_remote() && only.is_none_or(|o| s.source == o)) {
            let max_age = if set.geosite_tag.is_some() { Duration::from_secs(60) } else { Duration::ZERO };
            match crate::resource_cache::with_profile(&path, crate::resource_cache::transaction(ruleset::as_requested(ruleset::refresh_on(&set, config_dir(&path), max_age, Some(&router))))).await {
                Ok(_) => updated += 1,
                Err(e) => failed.push(crate::connection_failure::chain_text(&e)),
            }
        }
        (updated, failed)
    }

    /// Downloads one remote module now, whatever its update interval, then reloads so its new
    /// lines apply. A download that is not a module keeps the last copy (as on every load).
    pub async fn update_module(&self, name: &str) -> Result<String> {
        let path = self.path();
        let cfg = crate::config::Config::parse(&std::fs::read_to_string(&path)?)?;
        let module = cfg.modules.iter().find(|m| m.name == name).ok_or_else(|| anyhow!("no module {name:?} in the profile"))?;
        if !(module.location.starts_with("http://") || module.location.starts_with("https://")) {
            bail!("module {name:?} is a local file, read again on every reload");
        }
        crate::resource_cache::with_profile(&path, crate::resource_cache::transaction(
            crate::ruleset::fetch_validated(&module.location, config_dir(&path), Duration::ZERO, None, |text| crate::module::preview(text).map(|_| ()))
        )).await.with_context(|| format!("module {name:?}"))?;
        self.reload(&format!("module {name} updated")).await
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
                // Downloads wait for a network that works (`netstate`), then start a few
                // seconds apart from the other background work that waited with them.
                crate::netstate::wait_ready().await;
                tokio::time::sleep(crate::netstate::stagger()).await;
                let generation = crate::netstate::generation();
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
                // A new network (or a wake) deserves the full set of retries again.
                if crate::netstate::generation() != generation { retry = 0; }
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
        RefreshStamp { text: std::fs::read_to_string(&path).ok(), path, generation: *self.last.lock() }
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
            (path, cfg, text, *self.last.lock())
        };
        // Network I/O must not hold the control lock: users can still change
        // selections or profiles while a slow subscription server responds.
        let (result, failed) = ruleset::with_refresh_status(build_with_dns(cfg, &path, false, false)).await;
        let (cfg, router) = result?;
        let failed = failed || cfg.subscriptions.iter().any(|s| s.last_error.is_some());
        let _one_at_a_time = self.lock.lock().await;
        if self.path() != path || *self.last.lock() != generation || std::fs::read_to_string(&path)? != text {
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
        self.path.lock().clone()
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
            *self.path.lock() = path.clone();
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
        // subscription. Never replace the live nodes/router with that result, but only
        // when the live config has nodes from it to lose: a source that has never yielded
        // any (a dead link) must not hold back every other source's update and status.
        let live: std::collections::HashMap<String, usize> =
            self.subscriptions.read().iter().map(|s| (s.group.clone(), s.node_count)).collect();
        if let Some(source) = cfg.subscriptions.iter()
            .find(|s| s.node_count == 0 && s.last_error.is_some() && live.get(&s.group).copied().unwrap_or(0) > 0) {
            // The live config stays, but the person learns why the update did not land.
            crate::problem::replace("config", crate::problem::of_config(&cfg));
            bail!("subscription {:?}: {}; keeping the current config", source.group,
                  source.last_error.as_ref().map_or("download failed", |e| e.raw.as_str()));
        }
        let previous_sets = self.handle.current().rule_sets();
        for set in router.rule_sets() { set.keep_previous_on_failure(&previous_sets); }
        ruleset::RuleSet::carry_hits(&router.rule_sets(), &previous_sets);
        router.carry_rule_hits(&self.handle.current());
        let resolver = install_dns.then(|| router.dns());
        let router = Arc::new(router);
        self.carry_choices(&router, path);
        save_selections(&router, path)?;
        if let Some(resolver) = resolver { crate::dns::install(resolver); }
        let old = self.handle.current();
        // A probe can read the handle through DNS; do not hold its write lock while
        // waiting for an old maintenance poll to finish.
        old.retire();
        *self.handle.0.write() = router.clone();
        activate(&router, &cfg, path);
        // Enhanced mode's IPv6 follows the profile too, not only the network: the next round of
        // `sysnet::reconcile_ipv6` applies it, without restarting enhanced mode.
        crate::sysnet::set_ipv6_policy(router.guard_config().block_ipv6_bypass, cfg.general.ipv6 == Some(false));
        // Only once the new profile is live: programs of external nodes it no longer has end.
        crate::external::retain(&cfg.proxies.iter().filter_map(|(_, p)| match p.underlying() {
            crate::config::ProxyDef::External(program) => Some(program), _ => None }).collect());
        // Datagram flows retain their router: privacy toggles must recreate relevant direct
        // flows even without named guards. Other switches and removed guards keep connections.
        router.reroute_privacy_changes(&old);
        if !router.routes_like(&old) { router.reroute_after_reload(&old); }
        let mut subscriptions = cfg.subscriptions.clone();
        subscription::mark_changes(&self.subscriptions.read(), &mut subscriptions);
        *self.subscriptions.write() = subscriptions;
        *self.modules.write() = cfg.module_status.clone();
        *self.last.lock() = Instant::now();
        *self.subscription_every.lock() = subscription_interval(&cfg);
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
        // What was open died with the network: close it now, so apps reconnect at once
        // instead of waiting on it.
        let closed = crate::live::close_all();
        if closed > 0 { info!("closed {closed} connections opened before sleep"); }
        // The network comes back a moment after the core does; building before it has a
        // router would only time out. Waits at most a minute (the build itself needs no
        // download), then renews anyway. Background downloads wait for `netstate` on their own.
        for _ in 0..120 {
            let up = tokio::task::spawn_blocking(|| crate::policy::read_physical_network().is_none_or(|n| n.router.is_some() || crate::ipv6net::usable(&n))).await.unwrap_or(true);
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
        // Connections opened while waiting went through the pools from before sleep.
        let closed = crate::live::close_all();
        if closed > 0 { info!("closed {closed} connections opened while the network came back"); }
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
            let mut asleep = crate::netstate::asleep_so_far();
            loop {
                tokio::select! {
                    _ = tick.tick() => {
                        let now_asleep = crate::netstate::asleep_so_far();
                        if let Some(slept) = crate::netstate::woke_from_sleep(asleep, now_asleep) {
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
                            let every = *me.subscription_every.lock();
                            // Due only once the network works; until then it stays due.
                            let due = every.is_some_and(|e| me.last.lock().elapsed() >= e) && crate::netstate::ready();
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
    fn confirmed_regions_normalize_codes_and_ignore_invalid_evidence() {
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-region-input-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&root).unwrap();
        let profile = root.join("profile.conf");
        std::fs::write(root.join("profile.conf.node-regions.json"), r#"{"valid":" hk ","bad":"Hong Kong","empty":"","other":"US"}"#).unwrap();
        let mut cfg = Config::parse("").unwrap();
        load_node_regions(&mut cfg, profile.to_str().unwrap());
        assert_eq!(cfg.node_regions.len(), 2);
        assert_eq!(cfg.node_regions["valid"], "HK");
        assert_eq!(cfg.node_regions["other"], "US");
    }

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

    #[tokio::test]
    async fn switching_to_cached_profile_does_not_wait_for_expired_resource_downloads() {
        let (_root, path, cache, listener) = expired_subscription_fixture().await;
        let initial = write(&_root, "initial.conf", "[Rule]\nFINAL,DIRECT\n");
        let (cfg, router) = build(read_config(&initial).unwrap(), &initial, true).await.unwrap();
        let core = Reloader::start(router, &cfg, &initial);
        tokio::time::timeout(Duration::from_millis(300), core.switch_profile(&path)).await.unwrap().unwrap();
        assert_eq!(core.path(), path);
        assert_eq!(core.subscriptions.read()[0].node_count, 1);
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
        assert_eq!(core.subscriptions.read()[0].node_count, 1);
        assert!(core.refresh_startup_cache(None).await.is_err());
        assert!(Arc::ptr_eq(&before, &core.handle.current()));
        std::fs::write(&source, "proxies: []\n").unwrap();
        core.reload("explicit empty").await.unwrap();
        assert!(!Arc::ptr_eq(&before, &core.handle.current()));
        assert_eq!(core.subscriptions.read()[0].node_count, 0);
        assert!(core.subscriptions.read()[0].last_error.is_none());
    }

    /// A source that never yielded a node (a dead link) has nothing to lose: it must not hold
    /// back every other source's update and status (VM 12-12: one dead subscription made every
    /// “更新全部订阅” keep the old config and the old statuses).
    #[tokio::test]
    async fn a_dead_source_without_nodes_does_not_block_other_updates() {
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-dead-source-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&root).unwrap();
        let path = root.join("test.conf").to_string_lossy().into_owned();
        let source = root.join("nodes.txt");
        std::fs::write(&source, "HK = trojan, old.example, 443, password=fixture\n").unwrap();
        std::fs::write(&path, "[Subscription]\nAirport = policy-path=nodes.txt\nDead = policy-path=missing.txt\n[Proxy Group]\nP = select, use=Airport\n[Rule]\nFINAL,P\n").unwrap();
        let (cfg, router) = build(read_config(&path).unwrap(), &path, false).await.unwrap();
        let core = Reloader::start(router, &cfg, &path);
        assert_eq!(core.subscriptions.read().iter().find(|s| s.group == "Dead").unwrap().node_count, 0);
        std::fs::write(&source, "HK = trojan, old.example, 443, password=fixture\nJP = trojan, jp.example, 443, password=fixture\n").unwrap();
        core.reload("update").await.unwrap();
        let list = core.subscriptions.read().clone();
        assert_eq!(list.iter().find(|s| s.group == "Airport").unwrap().node_count, 2);
        assert!(list.iter().find(|s| s.group == "Dead").unwrap().last_error.is_some());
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
        assert_eq!(core.subscriptions.read()[0].node_count, 1, "An in-flight refresh must leave cached nodes available");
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
            while core.subscriptions.read()[0].node_count != 2 {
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

    /// 更新此订阅 downloads the named subscription and only it: the other one, cached and
    /// fresh, is not fetched; an unknown or empty name is refused.
    #[tokio::test]
    async fn a_named_update_downloads_only_that_subscription() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-named-update-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&root).unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let (a, b) = (format!("http://{address}/a"), format!("http://{address}/b"));
        for (source, node) in [(&a, "OldA"), (&b, "OldB")] {
            let cache = ruleset::cache_path(source, None);
            std::fs::create_dir_all(cache.parent().unwrap()).unwrap();
            std::fs::write(&cache, format!("{node} = trojan, {node}.example, 443, password=fixture\n")).unwrap();
        }
        let counts = Arc::new([AtomicUsize::new(0), AtomicUsize::new(0)]);
        let seen = counts.clone();
        let server = tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else { return };
                let mut request = Vec::new();
                while !request.ends_with(b"\r\n\r\n") { request.push(socket.read_u8().await.unwrap()); }
                let path = String::from_utf8_lossy(&request).split_whitespace().nth(1).unwrap_or("").to_string();
                seen[usize::from(path == "/b")].fetch_add(1, Ordering::SeqCst);
                let body = if path == "/b" { "NewB = trojan, b.example, 443, password=fixture\n" } else { "NewA = trojan, a.example, 443, password=fixture\n" };
                socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
            }
        });
        let path = write(&root, "two.conf", &format!("[Subscription]\nA=policy-path={a}\nB=policy-path={b}\n[Proxy Group]\nMain=select,DIRECT,use=A,use=B\n[Rule]\nFINAL,DIRECT\n"));
        let (cfg, _) = tokio::time::timeout(Duration::from_secs(5), subscription::with_refresh_of("A", build(read_config(&path).unwrap(), &path, true))).await.unwrap().unwrap();
        assert_eq!(counts[0].load(Ordering::SeqCst), 1, "the named subscription is downloaded");
        assert_eq!(counts[1].load(Ordering::SeqCst), 0, "the other, fresh in its cache, is not");
        let nodes = |name: &str| cfg.subscriptions.iter().find(|s| s.group == name).unwrap().nodes.clone();
        assert_eq!(nodes("A"), ["NewA"]);
        assert_eq!(nodes("B"), ["OldB"]);
        let config = read_config(&path).unwrap();
        assert!(subscription::require_named(&config, "A").is_ok());
        for name in ["", "Nope"] {
            let error = subscription::require_named(&config, name).unwrap_err();
            assert!(crate::connection_failure::chain_text(&error).starts_with("unknown subscription"), "{error:#}");
        }
        server.abort();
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
        let sources = core.subscriptions.read();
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
                let sources = core.subscriptions.read().clone();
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
        let (mut socket, _) = tokio::time::timeout(Duration::from_secs(2), listener.accept()).await
            .expect("startup refresh did not reach the isolated listener").unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") { request.push(socket.read_u8().await.unwrap()); }
        socket.write_all(b"HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\n\r\n").await.unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while core.subscriptions.read()[0].last_error.is_none() {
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
        assert_eq!(core.subscriptions.read()[0].node_count, 1);
        assert!(core.subscriptions.read()[0].last_error.as_ref().unwrap().raw.contains("invalid"));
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
        assert!(core.subscriptions.read().is_empty());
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
        let update = { let core = core.clone(); tokio::spawn(async move { core.update_subscriptions(None).await }) };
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


    #[tokio::test]
    async fn starter_config_has_working_private_and_cn_rules() {
        let swift = include_str!("../apps/macos/Sources/SluiceApp/Core/Core.swift");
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
        // A group of an empty subscription is validated after expansion.
        write(&dir, "empty.txt", "");
        let sub = write(&dir, "sub.conf", "[Subscription]\nE = policy-path=empty.txt\n[Proxy Group]\nS = select, use=E\n[Rule]\nFINAL,S\n");
        r.switch_profile(&sub).await.unwrap();
        assert_eq!(r.handle.current().resolve("S").unwrap(), "REJECT");
        std::fs::remove_dir_all(&dir).ok();
    }
}
