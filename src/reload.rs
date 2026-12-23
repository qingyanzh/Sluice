//! Config loading and hot reload. The active [`Router`] sits behind a [`RouterHandle`];
//! a reload builds a new one off to the side and swaps it in, so new connections use the
//! new config while existing ones finish on the old router.

use parking_lot::{Mutex, RwLock};
use std::net::IpAddr;
use std::path::Path;
use std::sync::Arc;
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

/// Where the profile's relative paths and its node library are.
pub fn config_dir(path: &str) -> &Path {
    Path::new(path).parent().unwrap_or(Path::new("."))
}

fn rule_set_interval(cfg: &Config) -> Duration {
    Duration::from_secs(cfg.general.rule_set_update_interval.unwrap_or(86400).max(60))
}

/// Shortest `update-interval` among subscriptions, modules, scripts and mapped files, if there are any.
fn subscription_interval(cfg: &Config) -> Option<Duration> {
    cfg.providers
        .iter()
        .map(|p| if p.template { p.update_interval_secs.min(crate::subscription::TEMPLATE_CHECK_SECS) } else { p.update_interval_secs })
        .chain(cfg.modules.iter().filter(|m| m.enabled && m.location.starts_with("http")).map(|m| m.update_interval))
        .chain(cfg.scripts.iter().filter(|s| s.enabled && s.path.starts_with("http")).map(|s| s.update_interval.max(60)))
        .chain(
            cfg.rewrites.local.iter().filter(|m| m.is_remote()).filter_map(|m| m.refresh).filter(|every| *every != Duration::MAX).map(|every| every.as_secs()),
        )
        .min()
        .map(Duration::from_secs)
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
    for map in &mut cfg.rewrites.local {
        map.load(config_dir(path)).await?;
    }
    load_node_regions(&mut cfg, path);
    subscription::merge_node_library(&mut cfg, config_dir(path))?;
    subscription::expand(&mut cfg, config_dir(path), strict).await?;
    for (_, proxy) in &mut cfg.proxies {
        match proxy.underlying_mut() {
            crate::config::ProxyDef::Ssh(config) => config.resolve_paths(config_dir(path)),
            crate::config::ProxyDef::Masque(config) => config.resolve_paths(config_dir(path)),
            _ => {}
        }
    }
    crate::script::load(&mut cfg, config_dir(path), strict).await?;
    let router = Router::new(&cfg)?;
    if install_dns {
        crate::dns::install(router.dns());
    }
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
            Ok(regions) => {
                cfg.node_regions = regions
                    .into_iter()
                    .filter_map(|(k, v)| {
                        let region = v.trim().to_ascii_uppercase();
                        (region.len() == 2 && region.bytes().all(|b| b.is_ascii_alphabetic())).then_some((k, region))
                    })
                    .collect()
            }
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
    let identities: std::collections::BTreeMap<String, String> =
        std::fs::read(identity_path(config)).ok().and_then(|data| serde_json::from_slice(&data).ok()).unwrap_or_default();
    match std::fs::read(&path) {
        Ok(data) => match serde_json::from_slice::<std::collections::BTreeMap<String, String>>(&data) {
            Ok(saved) => router.restore_selections_by_identity(&saved, &identities),
            Err(e) => warn!("invalid selections {}: {e}", path.display()),
        },
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => warn!("read selections {}: {e}", path.display()),
    }
}

fn save_selections(router: &Router, config: &str) -> Result<()> {
    let selections = selections(router);
    let identities: std::collections::BTreeMap<String, String> =
        selections.values().filter_map(|option| router.node_identity(option).map(|identity| (option.clone(), identity))).collect();
    write_shared(config, &selection_path(config), &serde_json::to_vec(&selections)?)?;
    // Only an aid for renamed nodes; selections work without it.
    if let Err(e) = write_shared(config, &identity_path(config), &serde_json::to_vec(&identities)?) {
        warn!("{e:#}");
    }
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
            enhanced: g.enhanced_mode,
            mtu: g.tun_mtu,
            fake_range: g.fake_ip_range.clone(),
            dns: g.dns_server.clone(),
            included: g.tun_included_routes.clone(),
            excluded: g.tun_excluded_routes.clone(),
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
                node => {
                    ExitReading { fingerprint: node.as_deref().and_then(|n| router.node_fingerprint(n)), node, outcome: ExitOutcome::Unknown, checked: true }
                }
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
    /// The last scheduled update that failed.
    update_failed: Mutex<Option<Instant>>,
    /// The physical interface and its addresses when sessions were last renewed.
    own_addresses: Mutex<(String, Vec<IpAddr>)>,
}

/// Identifies the exact configuration a deferred refresh belongs to. A manual
/// reload, file edit or profile switch cancels its remaining retries.
#[derive(Debug, PartialEq)]
struct RefreshStamp {
    path: String,
    generation: Instant,
    text: Option<String>,
}

/// How long a scheduled update that failed waits before the next try. The update stays due: tried
/// again on the next tick, a refused subscription was downloaded every two seconds.
const UPDATE_RETRY: Duration = Duration::from_secs(600);

/// How long a network has to stay as it is before sessions are renewed on it: DHCP and a weak
/// Wi-Fi show several within a second or two.
const NETWORK_SETTLED: Duration = Duration::from_secs(3);
/// How long connections from a lost address wait for the new sessions before they are closed.
const RENEWAL_WAIT: Duration = Duration::from_secs(5);

const STARTUP_RETRY_DELAYS: [Duration; 5] =
    [Duration::from_secs(5), Duration::from_secs(15), Duration::from_secs(30), Duration::from_secs(60), Duration::from_secs(120)];

/// Starts the router's background work (health checks, rule-set refresh).
fn activate(router: &Arc<Router>, cfg: &Config, path: &str) {
    crate::problem::replace("config", crate::problem::of_config(cfg));
    crate::problem::replace("rule_sets", crate::problem::of_rule_sets(&router.rule_sets()));
    // The rules that refused an encrypted DNS server may have changed; a refusal reports again.
    crate::problem::clear_prefix("dns-refused:");
    crate::capability::record_check("guard-routing", 0, 0, 0, 0);
    crate::capability::record_check("guard-sockets", 0, 0, 0, 0);
    router.spawn_health_checks();
    router.spawn_rule_set_refresh(rule_set_interval(cfg), path);
}

/// Starts watching the network, before anything that waits for it. `SLUICE_NETSTATE=off`
/// (isolated end-to-end runs) leaves it `unknown`: no reading of this Mac's network, no
/// probes, background work never waits.
pub fn watch_network() {
    #[cfg(target_os = "macos")]
    if std::env::var_os("SLUICE_NETSTATE").is_none_or(|v| v != "off") {
        crate::netstate::spawn_monitor();
    }
}

/// The physical interface and the addresses it holds.
async fn physical_addresses() -> (String, Vec<IpAddr>) {
    let read = || {
        let interface = crate::policy::read_physical_network()?.interface;
        let addresses = crate::sysconfig::interface_addresses(&interface)?;
        Some((interface, addresses))
    };
    tokio::task::spawn_blocking(read).await.ok().flatten().unwrap_or_default()
}

/// Whether none of the IPv4 addresses held before is held now.
fn address_gone(before: &[IpAddr], now: &[IpAddr]) -> bool {
    let mut before = before.iter().filter(|ip| ip.is_ipv4()).peekable();
    before.peek().is_some() && before.all(|ip| !now.contains(ip))
}

/// Closes what may still leave from an address this Mac lost: everything but direct connections
/// opened since it joined the new network at `joined_ms`. One through a node may be on a session
/// the node's pool opened before that.
fn close_left_behind(joined_ms: u64) -> usize {
    let left: Vec<_> = crate::live::active().into_iter().filter(|conn| conn.start_ms < joined_ms || conn.meta.outbound != "DIRECT").collect();
    left.iter().filter(|conn| crate::live::close(conn.id)).count()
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
            update_failed: Mutex::new(None),
            own_addresses: Mutex::default(),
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

    /// Changes the router in use (its mode, the global exit), not one a reload is replacing:
    /// what a reload carries over is read and swapped in under the same lock.
    pub async fn on_live<T>(&self, change: impl FnOnce(&Router) -> T) -> T {
        let _one_at_a_time = self.lock.lock().await;
        change(&self.handle.current())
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
            match crate::resource_cache::with_profile(
                &path,
                crate::resource_cache::transaction(ruleset::as_requested(ruleset::refresh_on(&set, config_dir(&path), max_age, Some(&router)))),
            )
            .await
            {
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
        crate::resource_cache::with_profile(
            &path,
            crate::resource_cache::transaction(crate::ruleset::fetch_validated(&module.location, config_dir(&path), Duration::ZERO, None, |text| {
                crate::module::preview(text).map(|_| ())
            })),
        )
        .await
        .with_context(|| format!("module {name:?}"))?;
        self.reload(&format!("module {name} updated")).await
    }

    pub fn mark_ready(&self) {
        if !self.ready.swap(true, std::sync::atomic::Ordering::AcqRel) {
            self.handle.current().scripts.fire_event("engine-started", serde_json::json!({}));
        }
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
                if me.ready() {
                    break;
                }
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
                if crate::netstate::generation() != generation {
                    retry = 0;
                }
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

    pub fn ready(&self) -> bool {
        self.ready.load(std::sync::atomic::Ordering::Acquire)
    }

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
            if expected.is_some_and(|stamp| *stamp != self.refresh_stamp()) {
                return Ok(None);
            }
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
        if Fixed::of(&cfg.general) != self.fixed {
            bail!("listen or enhanced-mode settings changed; restart required");
        }
        let (summary, refresh) = crate::resource_cache::transaction(async {
            let (result, refresh) = ruleset::with_startup_cache(build_with_dns(cfg, &path, false, false)).await;
            let (cfg, router) = result?;
            let _one_at_a_time = self.lock.lock().await;
            let summary = self.install(cfg, router, &path, "profile switch", true)?;
            *self.path.lock() = path.clone();
            Ok((summary, refresh))
        })
        .await
        .with_context(|| format!("profile {path}"))?;
        drop(one_build);
        if refresh {
            self.spawn_startup_refresh();
        }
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
        let live: std::collections::HashMap<String, usize> = self.subscriptions.read().iter().map(|s| (s.group.clone(), s.node_count)).collect();
        if let Some(source) = cfg.subscriptions.iter().find(|s| s.node_count == 0 && s.last_error.is_some() && live.get(&s.group).copied().unwrap_or(0) > 0) {
            // The live config stays, but the person learns why the update did not land.
            crate::problem::replace("config", crate::problem::of_config(&cfg));
            bail!("subscription {:?}: {}; keeping the current config", source.group, source.last_error.as_ref().map_or("download failed", |e| e.raw.as_str()));
        }
        let previous_sets = self.handle.current().rule_sets();
        for set in router.rule_sets() {
            set.keep_previous_on_failure(&previous_sets);
        }
        ruleset::RuleSet::carry_hits(&router.rule_sets(), &previous_sets);
        router.carry_rule_hits(&self.handle.current());
        let resolver = install_dns.then(|| router.dns());
        let router = Arc::new(router);
        self.carry_choices(&router, path);
        save_selections(&router, path)?;
        if let Some(resolver) = resolver {
            crate::dns::install(resolver);
        }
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
        crate::external::retain(
            &cfg.proxies
                .iter()
                .filter_map(|(_, p)| match p.underlying() {
                    crate::config::ProxyDef::External(program) => Some(program),
                    _ => None,
                })
                .collect(),
        );
        // Datagram flows retain their router: privacy toggles must recreate relevant direct
        // flows even without named guards. Other switches and removed guards keep connections.
        router.reroute_privacy_changes(&old);
        if !router.routes_like(&old) {
            router.reroute_after_reload(&old);
        }
        let mut subscriptions = cfg.subscriptions.clone();
        subscription::mark_changes(&self.subscriptions.read(), &mut subscriptions);
        *self.subscriptions.write() = subscriptions;
        *self.modules.write() = cfg.module_status.clone();
        *self.last.lock() = Instant::now();
        *self.subscription_every.lock() = subscription_interval(&cfg);
        let summary = format!("{} proxies, {} groups, {} rules", cfg.proxies.len(), cfg.groups.len(), cfg.rules.len());
        for script in &router.scripts.scripts {
            if old
                .scripts
                .scripts
                .iter()
                .any(|s| s.name == script.name && s.path == script.path && s.hash.is_some() && script.hash.is_some() && s.hash != script.hash)
            {
                crate::live::publish("script_updated", &serde_json::json!({"name":script.name,"hash":script.hash}).to_string());
                info!("script {} source hash changed", script.name);
            }
        }
        router.scripts.fire_event("profile-reloaded", serde_json::json!({"reason":reason}));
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
        if closed > 0 {
            info!("closed {closed} connections opened before sleep");
        }
        // The network comes back a moment after the core does; building before it has a
        // router would only time out. Waits at most a minute (the build itself needs no
        // download), then renews anyway. Background downloads wait for `netstate` on their own.
        for _ in 0..120 {
            let up = tokio::task::spawn_blocking(|| crate::policy::read_physical_network().is_none_or(|n| n.router.is_some() || crate::ipv6net::usable(&n)))
                .await
                .unwrap_or(true);
            if up {
                break;
            }
            tokio::time::sleep(Duration::from_millis(500)).await;
        }
        self.follow_interface().await;
        self.renew_sessions("system woke from sleep").await;
        // Connections opened while waiting went through the pools from before sleep.
        let closed = crate::live::close_all();
        if closed > 0 {
            info!("closed {closed} connections opened while the network came back");
        }
        crate::live::publish("network", "{\"woke\":true}");
    }

    /// Enhanced mode's own route, right away. False when another interface carries the traffic
    /// now: the app starts enhanced mode again on it.
    async fn follow_interface(&self) -> bool {
        if !self.enhanced_mode() {
            return true;
        }
        let verdict = tokio::task::spawn_blocking(crate::sysnet::refresh_pinned).await;
        if !matches!(verdict, Ok(Some(crate::sysnet::NetworkVerdict::Restart))) {
            return true;
        }
        warn!("the interface enhanced mode is pinned to is gone; the app restarts enhanced mode");
        crate::problem::set("interface", Some(crate::problem::Problem::new(crate::problem::Code::TunInterfaceGone)));
        false
    }

    /// Fresh outbound pools, resolver and automatic group choices, with everything else kept.
    async fn renew_sessions(self: &Arc<Self>, reason: &str) {
        self.handle.current().refresh_network_environment().await;
        if let Err(e) = self.rebuild_from_cache(reason).await {
            // The old router stays; at least its answers must not outlive the network they are from.
            warn!("renewing sessions ({reason}) failed, keeping the current config: {e:#}");
            crate::dns::flush_cache();
        }
    }

    /// This Mac joined a network while awake (`netstate::joins`): another Wi-Fi, a cable, or the
    /// same one after an outage. Pooled sessions, DoH connections and cached answers belong to the
    /// link before it, and automatic groups were measured there. New requests waited on dead
    /// sessions until they timed out; renew as after a wake. Open connections are closed only when
    /// the address they leave from is gone: otherwise they still work, and finish.
    ///
    /// They are closed once the new sessions are in place: an app reconnects the moment it is cut
    /// off, and would be back on a session from the old address. `joined_ms`: when the network was
    /// joined, on the clock of `LiveConn::start_ms`.
    async fn renew_on_network(self: &Arc<Self>, own: (String, Vec<IpAddr>), joined_ms: u64, held: impl Fn(&str) -> Option<Vec<IpAddr>>) {
        let before = std::mem::replace(&mut *self.own_addresses.lock(), own);
        let moved = held(&before.0).is_some_and(|now| address_gone(&before.1, &now));
        let renewal = async {
            if self.follow_interface().await {
                self.renew_sessions("network changed").await;
            }
        };
        tokio::pin!(renewal);
        // Behind another build it may take long; what is open is dead, and its app should know.
        let late = tokio::time::timeout(RENEWAL_WAIT, &mut renewal).await.is_err();
        if late {
            if moved {
                close_left_behind(joined_ms);
            }
            renewal.await;
        }
        if moved {
            let closed = close_left_behind(joined_ms);
            info!("this Mac's address changed; closed {closed} connections that left from the old one");
        }
        crate::live::publish("network", "{\"joined\":true}");
    }

    /// Rebuilds the active profile like a reload, but from cached subscriptions and rule
    /// sets (refreshed afterwards in the background), so it needs no download.
    async fn rebuild_from_cache(self: &Arc<Self>, reason: &str) -> Result<String> {
        let one_build = self.builds.lock().await;
        let path = self.path();
        let cfg = read_config(&path)?;
        if Fixed::of(&cfg.general) != self.fixed {
            bail!("listen or enhanced-mode settings changed; restart required");
        }
        let (summary, refresh) = crate::resource_cache::transaction(async {
            let (result, refresh) = ruleset::with_startup_cache(build_with_dns(cfg, &path, false, false)).await;
            let (cfg, router) = result?;
            let _one_at_a_time = self.lock.lock().await;
            Ok((self.install(cfg, router, &path, reason, true)?, refresh))
        })
        .await?;
        drop(one_build);
        if refresh {
            self.spawn_startup_refresh();
        }
        Ok(summary)
    }

    async fn try_reload(&self, reason: &str) -> bool {
        let result = self.reload(reason).await;
        if let Err(e) = &result {
            warn!("reload ({reason}) failed, keeping the current config: {e:#}");
        }
        result.is_ok()
    }

    /// Downloads what is due (subscriptions, modules, scripts). Returns whether it tried.
    async fn update_when_due(&self) -> bool {
        let every = *self.subscription_every.lock();
        let waits = self.update_failed.lock().is_some_and(|failed| failed.elapsed() < UPDATE_RETRY);
        // Due only once the network works; until then it stays due.
        let due = every.is_some_and(|every| self.last.lock().elapsed() >= every) && !waits && crate::netstate::ready();
        if due {
            let updated = crate::ruleset::as_scheduled_refresh(self.try_reload("subscription update")).await;
            *self.update_failed.lock() = (!updated).then(Instant::now);
        }
        due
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
            let mut joined = crate::netstate::joins().0;
            *me.own_addresses.lock() = physical_addresses().await;
            loop {
                tokio::select! {
                    _ = tick.tick() => {
                        let now_asleep = crate::netstate::asleep_so_far();
                        if let Some(slept) = crate::netstate::woke_from_sleep(asleep, now_asleep) {
                            asleep = now_asleep;
                            me.renew_after_sleep(slept).await;
                            joined = crate::netstate::joins().0;
                            *me.own_addresses.lock() = physical_addresses().await;
                            continue;
                        }
                        asleep = now_asleep;
                        let (joins, ago) = crate::netstate::joins();
                        if joins != joined && ago >= NETWORK_SETTLED {
                            joined = joins;
                            let joined_ms = crate::live::now_ms().saturating_sub(ago.as_millis() as u64);
                            me.renew_on_network(physical_addresses().await, joined_ms, crate::sysconfig::interface_addresses).await;
                            continue;
                        }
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
                            me.update_when_due().await;
                        }
                    }
                }
            }
        });
        Ok(())
    }
}

#[cfg(test)]
mod tests;
