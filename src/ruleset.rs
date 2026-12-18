//! External rule lists: `RULE-SET` (text rule lines without policy) and `DOMAIN-SET`
//! (one domain per line, `.example.com` meaning the domain and its subdomains).
//! Lists are loaded from a file or URL, cached on disk and refreshed periodically.

use std::collections::HashSet;
use std::io::Read;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use parking_lot::RwLock;
use std::time::{Duration, SystemTime};

use anyhow::{anyhow, bail, ensure, Context, Result};
use crate::problem::{Cause, Code, Failure, ResultExt};
use log::{info, warn};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use http_body_util::BodyExt;
use hyper::body::Body;

use crate::rule::{Cidr, Matcher};
use crate::proxy::trojan::tls_client_alpn;
use crate::util::{connect_tcp, BoxStream};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

const MAX_BODY: usize = 32 << 20;
/// A download that receives nothing for this long has stalled.
const DOWNLOAD_STALL: Duration = Duration::from_secs(15);
/// The longest any one download (all its attempts) may take.
const DOWNLOAD_LIMIT: Duration = Duration::from_secs(300);

tokio::task_local! {
    // Only the startup build may ignore cache age. Manual updates, validation
    // and concurrent requests keep their usual fetch policy.
    static STARTUP_CACHE: std::cell::Cell<bool>;
    static STARTUP_DEADLINE: tokio::time::Instant;
    // A cache fallback is a successful build, but still needs a short retry.
    static REFRESH_FAILED: std::cell::Cell<bool>;
    // Set for a reload made because the update interval came round (not startup, not a
    // config edit): only then may a template that was never downloaded be fetched.
    static SCHEDULED_REFRESH: ();
    // Why a rule set's download failed when its stale cache was used instead.
    static STALE_ERROR: std::cell::RefCell<Option<Failure>>;
    // Set when a download the network kept from running left the cached copy in place.
    static NETWORK_DEFERRED: std::cell::Cell<bool>;
    // An update the user asked for: a failure is reported even when the network caused it.
    static REQUESTED: ();
}

/// Runs an update the user asked for: its failures are reported, the network's too.
pub(crate) async fn as_requested<T>(future: impl std::future::Future<Output = T>) -> T {
    REQUESTED.scope((), future).await
}

/// A background download the network kept from running (`netstate`): the cached copy stands
/// without counting as a failed update; the retry comes once the network works.
fn network_deferred(error: &anyhow::Error) -> bool {
    if REQUESTED.try_with(|_| ()).is_ok() || !crate::netstate::is_network(error) { return false; }
    let _ = NETWORK_DEFERRED.try_with(|deferred| deferred.set(true));
    true
}

fn note_stale(error: &anyhow::Error) { let _ = STALE_ERROR.try_with(|stale| *stale.borrow_mut() = Some(Failure::of(error))); }

/// Runs a reload as the scheduled update of remote resources.
pub(crate) async fn as_scheduled_refresh<T>(future: impl std::future::Future<Output = T>) -> T {
    SCHEDULED_REFRESH.scope((), future).await
}

fn scheduled_refresh() -> bool { SCHEDULED_REFRESH.try_with(|_| ()).is_ok() }

pub(crate) async fn with_refresh_status<T>(future: impl std::future::Future<Output = T>) -> (T, bool) {
    REFRESH_FAILED.scope(std::cell::Cell::new(false), async {
        let result = future.await;
        (result, REFRESH_FAILED.with(|failed| failed.get()))
    }).await
}

fn refresh_failed() { let _ = REFRESH_FAILED.try_with(|failed| failed.set(true)); }

pub(crate) async fn with_startup_cache<T>(future: impl std::future::Future<Output = T>) -> (T, bool) {
    STARTUP_DEADLINE.scope(tokio::time::Instant::now() + Duration::from_secs(15), async {
        STARTUP_CACHE.scope(std::cell::Cell::new(false), async {
            let result = future.await;
            (result, STARTUP_CACHE.with(|used| used.get()))
        }).await
    }).await
}

/// Strict configuration validation may reuse expired resources during a mode switch.
pub async fn with_cached_validation<T>(future: impl std::future::Future<Output = Result<T>>) -> Result<T> {
    with_startup_cache(future).await.0
}

// One shared budget covers all cold downloads, including redirects and retries.
// Once exhausted, subsequent sources defer immediately so the API can become ready.
async fn startup_download<T>(future: impl std::future::Future<Output = Result<T>>) -> Result<T> {
    let result = if let Ok(deadline) = STARTUP_DEADLINE.try_with(|deadline| *deadline) {
        if tokio::time::Instant::now() >= deadline {
            Err(anyhow!("startup download budget exhausted; refresh deferred until readiness"))
        } else {
            tokio::time::timeout_at(deadline, future).await
                .context("startup download budget exhausted; refresh deferred until readiness").and_then(|result| result)
        }
    } else {
        return future.await;
    };
    if result.is_err() { let _ = STARTUP_CACHE.try_with(|used| used.set(true)); }
    result
}

fn startup_cache_enabled() -> bool { STARTUP_CACHE.try_with(|_| ()).is_ok() }

fn used_startup_cache(source: &str) {
    let _ = STARTUP_CACHE.try_with(|used| used.set(true));
    info!("{source}: using expired cache for startup; refresh scheduled after readiness");
}

fn write_cache(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    crate::resource_cache::write(path, bytes)
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum SetKind {
    Rules,
    Domains,
    IpCidrs,
    SingBoxBinary,
    /// mihomo `.mrs` (domain or IP CIDR behavior).
    MihomoBinary,
    GeoIpDat,
}

impl SetKind {
    /// The rule keyword that reads this kind of set.
    pub fn name(self) -> &'static str {
        match self {
            SetKind::Rules => "RULE-SET",
            SetKind::Domains => "DOMAIN-SET",
            SetKind::IpCidrs => "CIDR-SET",
            SetKind::SingBoxBinary => "SRS-SET",
            SetKind::MihomoBinary => "MRS-SET",
            SetKind::GeoIpDat => "GEOIP-DAT",
        }
    }
}

#[derive(Debug, Default, Clone)]
pub struct SetData {
    pub(crate) loaded: bool,
    pub(crate) exact: HashSet<String>,
    pub(crate) suffix: HashSet<String>,
    pub(crate) raw_suffix: Vec<String>,
    /// Names strictly below these domains, not the domain itself (MRS `+.example.com`).
    pub(crate) below: HashSet<String>,
    pub(crate) ip_ranges: Vec<(IpAddr, IpAddr)>,
    pub(crate) keyword: Vec<String>,
    pub(crate) regex: Vec<regex::Regex>,
    pub(crate) geosite_loaded: bool,
    pub(crate) cidr: Vec<Cidr>,
    /// Lines of the other types (ports, processes, logical rules...), checked in order.
    others: Arc<Vec<Matcher>>,
}

impl SetData {
    pub fn parse(text: &str, kind: SetKind) -> (Self, usize) {
        let mut d = SetData::default();
        let mut skipped = 0;
        for raw in text.lines() {
            // Also accepts YAML `payload:` lists: `  - '+.example.com'` / `- DOMAIN,a.com`.
            let line = raw.trim().trim_start_matches("- ").trim().trim_matches(|c| c == '\'' || c == '"');
            if line.is_empty() || line.starts_with(['#', ';']) || line.starts_with("//") || line == "payload:" {
                continue;
            }
            let ok = match kind {
                SetKind::Domains => {
                    if line.contains(['<', '>', '/', ',']) || line.chars().any(char::is_whitespace) { false }
                    else {
                        match line.strip_prefix("+.").or_else(|| line.strip_prefix('.')) {
                            Some(s) => d.suffix.insert(s.to_ascii_lowercase()),
                            None => d.exact.insert(line.to_ascii_lowercase()),
                        };
                        true
                    }
                }
                SetKind::Rules => d.add_rule(line),
                SetKind::IpCidrs => match Cidr::parse(line) {
                    Ok(cidr) => { d.cidr.push(cidr); true }
                    Err(_) => false,
                },
                SetKind::SingBoxBinary | SetKind::MihomoBinary | SetKind::GeoIpDat => false,
            };
            if !ok {
                skipped += 1;
            }
        }
        (d, skipped)
    }

    fn add_rule(&mut self, line: &str) -> bool {
        let parts = crate::rule::split_top(line);
        let (Some(&kind), Some(&raw)) = (parts.first(), parts.get(1)) else { return false };
        let value = raw.to_ascii_lowercase();
        match kind.to_ascii_uppercase().as_str() {
            "DOMAIN" => {
                self.exact.insert(value);
            }
            "DOMAIN-SUFFIX" => {
                self.suffix.insert(value.trim_start_matches('.').to_string());
            }
            "DOMAIN-KEYWORD" => self.keyword.push(value),
            // A line's own `no-resolve` must survive: such entries are kept as matchers that never
            // resolve a name, whatever the set's rule says. Plain entries use the fast range list.
            "IP-CIDR" | "IP-CIDR6" if !parts[2..].iter().any(|o| o.trim().eq_ignore_ascii_case("no-resolve")) => match Cidr::parse(&value) {
                Ok(c) => self.cidr.push(c),
                Err(_) => return false,
            },
            // Lines may carry a policy that the set's rule overrides; only `no-resolve` counts.
            _ => match Matcher::parse(kind, raw, &parts[2..], true) {
                // Dependencies inside external lists cannot be loaded recursively.
                Ok(m) if !m.needs_external_data() => Arc::make_mut(&mut self.others).push(m),
                _ => return false,
            },
        }
        true
    }

    pub fn len(&self) -> usize {
        self.exact.len() + self.suffix.len() + self.below.len() + self.keyword.len() + self.regex.len() + self.cidr.len() + self.others.len() + self.raw_suffix.len() + self.ip_ranges.len()
    }

    pub fn is_empty(&self) -> bool { self.len() == 0 }

    pub fn others(&self) -> Arc<Vec<Matcher>> {
        self.others.clone()
    }

    pub fn has_ip_rules(&self) -> bool {
        !self.cidr.is_empty() || !self.ip_ranges.is_empty()
    }

    pub fn match_domain(&self, domain: &str) -> bool {
        if self.exact.contains(domain) || self.raw_suffix.iter().any(|s| domain.ends_with(s)) || self.keyword.iter().any(|k| domain.contains(k.as_str()))
            || self.regex.iter().any(|re| re.is_match(domain)) {
            return true;
        }
        let mut rest = domain;
        let mut strictly_below = false;
        loop {
            if self.suffix.contains(rest) || (strictly_below && self.below.contains(rest)) {
                return true;
            }
            match rest.split_once('.') {
                Some((_, tail)) => { rest = tail; strictly_below = true; }
                None => return false,
            }
        }
    }

    pub fn match_ip(&self, ip: IpAddr) -> bool {
        self.cidr.iter().any(|c| c.contains(ip)) || self.ip_ranges.iter().any(|(start, end)| ip.is_ipv4() == start.is_ipv4() && (*start..=*end).contains(&ip))
    }
}

#[derive(Debug)]
pub struct RuleSet {
    pub source: String,
    pub kind: SetKind,
    pub geosite_tag: Option<String>,
    pub download_via: Option<String>,
    pub geoip_tag: Option<String>,
    pub data: RwLock<SetData>,
    /// Times a rule matched through this set since it was loaded.
    pub hits: std::sync::atomic::AtomicU64,
    pub status: parking_lot::Mutex<SetStatus>,
}

/// The last load of a rule set, for `GET /v1/rulesets`.
#[derive(Debug, Default, Clone, Serialize)]
pub struct SetStatus {
    /// Unix seconds of the last successful load.
    pub updated_at: Option<u64>,
    pub entries: usize,
    /// `file`, `network`, `cache`…: where the last good copy came from.
    pub from: Option<String>,
    /// Why the last attempt failed; the set keeps what it had. Serialized as its text; the
    /// classified problem is on the problem board.
    #[serde(serialize_with = "crate::problem::serialize_text")]
    pub error: Option<Failure>,
}

impl RuleSet {
    pub fn new(source: &str, kind: SetKind) -> Arc<Self> {
        let (source, option) = if matches!(kind, SetKind::SingBoxBinary | SetKind::MihomoBinary | SetKind::GeoIpDat) {
            source.rsplit_once('|').map_or((source, None), |(source, option)| (source, Some(option.to_owned())))
        } else { (source, None) };
        let (download_via, geoip_tag) = if kind == SetKind::GeoIpDat { (None, option) } else { (option, None) };
        Arc::new(RuleSet { source: source.to_string(), kind, geosite_tag: None, download_via, geoip_tag, data: RwLock::new(SetData::default()), hits: Default::default(), status: Default::default() })
    }

    pub fn geosite(tag: &str, source: &str) -> Arc<Self> {
        Arc::new(RuleSet { source: source.into(), kind: SetKind::Domains, geosite_tag: Some(tag.into()), download_via: None, geoip_tag: None, data: RwLock::new(SetData::default()), hits: Default::default(), status: Default::default() })
    }

    pub fn hit(&self) { self.hits.fetch_add(1, std::sync::atomic::Ordering::Relaxed); }

    /// Same source, type and options: the set a reload rebuilt from the same rule.
    fn same_source(&self, other: &RuleSet) -> bool {
        self.source == other.source && self.kind == other.kind && self.geosite_tag == other.geosite_tag
            && self.geoip_tag == other.geoip_tag && self.download_via == other.download_via
    }

    /// After a reload, each set takes the hits of the running router's copy of the same
    /// source, paired in order (each rule keeps its own copy), so the counts on the "规则集"
    /// page survive saving the profile or a subscription update. A copy whose rule is gone
    /// takes its hits with it.
    pub(crate) fn carry_hits(new: &[Arc<RuleSet>], old: &[Arc<RuleSet>]) {
        let mut taken = vec![false; old.len()];
        // A set the running router already holds (the same `Arc`) keeps its own count.
        for (i, previous) in old.iter().enumerate() { taken[i] = new.iter().any(|set| Arc::ptr_eq(set, previous)); }
        for set in new.iter().filter(|set| !old.iter().any(|previous| Arc::ptr_eq(previous, set))) {
            let Some(i) = (0..old.len()).find(|&i| !taken[i] && old[i].same_source(set)) else { continue };
            taken[i] = true;
            set.hits.fetch_add(old[i].hits.load(std::sync::atomic::Ordering::Relaxed), std::sync::atomic::Ordering::Relaxed);
        }
    }

    /// After a reload, a set that failed to load keeps what the running router had for the
    /// same source instead of matching nothing, so a briefly unreadable list or download does
    /// not silently send its traffic to the next rule. Returns whether it took the old data.
    pub(crate) fn keep_previous_on_failure(&self, previous: &[Arc<RuleSet>]) -> bool {
        if self.data.read().loaded { return false; }
        let Some(error) = self.status.lock().error.clone() else { return false };
        let Some(old) = previous.iter().find(|old| old.same_source(self) && old.data.read().loaded) else { return false };
        *self.data.write() = old.data.read().clone();
        *self.status.lock() = SetStatus { error: Some(error), ..old.status.lock().clone() };
        warn!("rule set {}: keeping the previously loaded entries after a failed reload", self.source);
        true
    }

    fn record(&self, outcome: &Result<(usize, String)>) {
        let mut status = self.status.lock();
        match outcome {
            Ok((entries, from)) => {
                *status = SetStatus {
                    updated_at: Some(std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_secs()),
                    entries: *entries, from: Some(from.clone()), error: None,
                };
            }
            Err(e) => status.error = Some(Failure::of(e)),
        }
    }

    pub(crate) fn is_remote(&self) -> bool {
        self.source.starts_with("http://") || self.source.starts_with("https://") || self.source == SLUICE_GEOSITE
    }

    fn install(&self, text: &str, from: &str) -> usize {
        let (data, skipped) = SetData::parse(text, self.kind);
        let n = data.len();
        *self.data.write() = SetData { loaded: true, ..data };
        let note = if skipped > 0 { format!(" ({skipped} unsupported lines skipped)") } else { String::new() };
        info!("rule set {}: {n} entries from {from}{note}", self.source);
        n
    }
}

fn cache_dir() -> PathBuf { crate::resource_cache::directory() }

/// Response metadata is cached alongside the subscription body. Times are Unix seconds.
#[derive(Debug, Default, Clone, Serialize, Deserialize, PartialEq)]
pub struct FetchMetadata {
    pub upload: Option<u64>,
    pub download: Option<u64>,
    pub total: Option<u64>,
    pub expire: Option<u64>,
    pub update_interval_hours: Option<u64>,
    pub last_fetch: Option<u64>,
}

impl FetchMetadata {
    fn from_headers(userinfo: Option<&str>, interval: Option<&str>) -> Self {
        let mut meta = Self::default();
        for field in userinfo.unwrap_or_default().split(';') {
            let Some((key, value)) = field.split_once('=') else { continue };
            let value = value.trim().parse().ok();
            match key.trim().to_ascii_lowercase().as_str() {
                "upload" => meta.upload = value,
                "download" => meta.download = value,
                "total" => meta.total = value,
                "expire" => meta.expire = value,
                _ => {}
            }
        }
        meta.update_interval_hours = interval.and_then(|v| v.trim().parse().ok());
        meta
    }
}

pub struct FetchResult {
    pub text: String,
    pub from: &'static str,
    pub metadata: FetchMetadata,
    /// A failed download may still return a usable stale body.
    pub last_error: Option<Failure>,
}

pub(crate) fn cache_path(source: &str, user_agent: Option<&str>) -> PathBuf {
    let mut hash = Sha256::new();
    hash.update(source.as_bytes());
    if let Some(ua) = user_agent {
        hash.update([0]);
        hash.update(ua.as_bytes());
    }
    cache_dir().join(format!("{}.txt", &hex::encode(hash.finalize())[..24]))
}

fn age(path: &Path) -> Option<Duration> { crate::resource_cache::age(path) }

/// Reads a file or HTTP(S) source, with a disk cache and stale fallback on errors.
pub async fn fetch(source: &str, base: &Path, max_age: Duration, user_agent: Option<&str>) -> Result<FetchResult> {
    fetch_validated(source, base, max_age, user_agent, |_| Ok(())).await
}

/// A successful HTTP status does not prove a resource is usable. Validate before
/// replacing its last-known-good disk cache, and validate cached fallbacks too.
/// Templates shipped with Sluice, by `sluice:template/<name>`. They work offline and
/// change with the app.
pub fn builtin_template(source: &str) -> Option<&'static str> {
    match source.strip_prefix("sluice:template/")? {
        "smart-cn" => Some(include_str!("../resources/templates/smart-cn.yaml")),
        "smart-global" => Some(include_str!("../resources/templates/smart-global.yaml")),
        _ => None,
    }
}

/// The key the website's templates are signed with: the release (Sparkle) EdDSA key.
const TEMPLATE_KEY: &str = include_str!("../resources/sparkle-public-key.txt");

/// Where signed templates are published (`<name>.yaml` and `<name>.yaml.sig`).
fn template_base() -> String {
    #[cfg(test)]
    if let Ok(base) = TEST_TEMPLATES.try_with(|t| t.0.clone()) { return base; }
    std::env::var("SLUICE_TEMPLATE_BASE").unwrap_or_else(|_| "https://sluice.top/downloads/templates".into())
}

fn template_key() -> String {
    #[cfg(test)]
    if let Ok(key) = TEST_TEMPLATES.try_with(|t| t.1.clone()) { return key; }
    TEMPLATE_KEY.to_string()
}

#[cfg(test)]
tokio::task_local! {
    /// A local template site and the key its fixtures are signed with.
    static TEST_TEMPLATES: (String, String);
}

/// A template header line (`# sluice-template-<key>: <value>`).
fn template_header<'a>(text: &'a str, key: &str) -> Option<&'a str> {
    let prefix = format!("# sluice-template-{key}:");
    text.lines().find_map(|line| line.trim().strip_prefix(prefix.as_str())).map(str::trim)
}

/// `# sluice-template-version: <number>`; a template without one is version 0. A published
/// template is taken only when it is not older than the built-in copy and the last one this
/// install accepted, so an old signed template cannot be served again to roll rules back.
pub fn template_version(text: &str) -> u64 {
    template_header(text, "version").and_then(|v| v.parse().ok()).unwrap_or(0)
}

/// `# sluice-template-renames: Old=New, Other=New`: groups a template no longer has, and the
/// group that took over their traffic. Saved choices of the old group carry over.
pub fn template_renames(text: &str) -> Vec<(String, String)> {
    template_header(text, "renames").into_iter().flat_map(|v| v.split(',')).filter_map(|pair| {
        let (old, new) = pair.split_once('=')?;
        let (old, new) = (old.trim(), new.trim());
        (!old.is_empty() && !new.is_empty() && old != new).then(|| (old.to_string(), new.to_string()))
    }).collect()
}

fn version_parts(version: &str) -> Vec<u64> {
    version.trim().split(['.', '-']).map_while(|part| part.parse().ok()).collect()
}

fn template_supports_version(text: &str, app_version: &str) -> Result<()> {
    if let Some(min) = text.lines().find_map(|line| line.trim().strip_prefix("# sluice-template-min-app:")) {
        ensure!(version_parts(app_version) >= version_parts(min), "template needs Sluice {} or later", min.trim());
    }
    Ok(())
}

/// A published template is used only when its Ed25519 signature checks out with `key`,
/// it does not need a newer app (`# sluice-template-min-app: <version>`), and it holds
/// nothing but groups, rules and anchors: a template can never add nodes, DNS servers,
/// HTTPS decryption or listeners.
pub(crate) fn verify_template(text: &str, signature: &str, key: &str) -> Result<()> {
    use base64::Engine;
    let engine = base64::engine::general_purpose::STANDARD;
    let key = engine.decode(key.trim()).map_err(|_| anyhow!("invalid template key"))?;
    let signature = engine.decode(signature.trim()).map_err(|_| anyhow!("invalid template signature"))?;
    ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, &key).verify(text.as_bytes(), &signature)
        .map_err(|_| anyhow!("template signature does not match"))?;
    template_supports_version(text, env!("SLUICE_VERSION"))?;
    let doc = crate::yaml_nodes::load(text)?;
    let map = doc.as_mapping().ok_or_else(|| anyhow!("template must be a mapping"))?;
    for key in map.keys() {
        let key = key.as_str().unwrap_or_default();
        ensure!(matches!(key, "proxy-groups" | "rules") || key.starts_with("x-"), "template may only hold proxy-groups, rules and x- anchors, not {key:?}");
    }
    Ok(())
}

/// A staged rollout: a signed template may carry `# sluice-template-rollout: <percent>`,
/// and only that share of installs take it. Each install falls in a stable bucket from
/// its own random id and the template's text, so one install keeps its answer for one
/// template, and a new template draws again. Installs left out keep the template they
/// had (or the built-in one). No header means every install.
pub(crate) fn rollout_admits(text: &str, install_id: &str) -> Result<()> {
    let Some(value) = text.lines().find_map(|line| line.trim().strip_prefix("# sluice-template-rollout:")) else { return Ok(()) };
    let percent: u16 = value.trim().trim_end_matches('%').parse().map_err(|_| anyhow!("bad template rollout {:?}", value.trim()))?;
    let mut hash = Sha256::new();
    hash.update(install_id.as_bytes());
    hash.update([0]);
    hash.update(text.as_bytes());
    let digest = hash.finalize();
    let bucket = u16::from_be_bytes([digest[0], digest[1]]) % 100;
    ensure!(bucket < percent.min(100), "template is rolling out to {percent}% of installs; this one keeps its current template");
    Ok(())
}

/// A random id for this install, kept in the cache directory; only used to place the
/// install in a template rollout, never sent anywhere.
fn install_id() -> String {
    // Through the cache's own reader and writer: no symlinks or hard links are followed and a
    // root core writes as the profile's owner, so a planted `install-id` link cannot make it
    // overwrite another file.
    let path = cache_dir().join("install-id");
    if let Ok(bytes) = crate::resource_cache::read(&path) {
        let id = String::from_utf8_lossy(&bytes);
        let id = id.trim();
        if id.len() >= 16 && id.bytes().all(|b| b.is_ascii_hexdigit()) { return id.to_string(); }
    }
    let id = hex::encode(rand::random::<[u8; 16]>());
    let _ = crate::resource_cache::write(&path, id.as_bytes());
    id
}

/// A built-in template, or its signed update from the website once one has been
/// downloaded. Without a downloaded copy the built-in one is used at once and the
/// website is asked only on an explicit update (`max_age` zero), so a first start never
/// waits on the network.
async fn template(source: &str, max_age: Duration, validate: &impl Fn(&str) -> Result<()>) -> Result<FetchResult> {
    let builtin = builtin_template(source).ok_or_else(|| anyhow!("unknown built-in source {source:?}"))?;
    let name = source.trim_start_matches("sluice:template/");
    let url = format!("{}/{name}.yaml", template_base().trim_end_matches('/'));
    let signature_url = format!("{url}.sig");
    let downloaded = !crate::resource_cache::candidates(&cache_path(&url, None)).iter().all(|p| crate::resource_cache::read(p).is_err());
    // The signature that verified the cached body. The `.sig` cache follows the website and
    // may already hold the next version's signature (for a body that failed to download or
    // that this installation's rollout excludes); the previous template must stay usable.
    let accepted_path = cache_path(&format!("{url}.sig#accepted"), None);
    // Never go back: not below the built-in copy, nor below the version last accepted here.
    let accepted_version_path = cache_path(&format!("{url}#version"), None);
    let floor = template_version(builtin).max(crate::resource_cache::read(&accepted_version_path).ok()
        .and_then(|b| String::from_utf8(b).ok()).and_then(|v| v.trim().parse().ok()).unwrap_or(0));
    #[cfg(test)]
    let enabled = std::env::var_os("SLUICE_TEMPLATE_BASE").is_some() || TEST_TEMPLATES.try_with(|_| ()).is_ok();
    #[cfg(not(test))]
    let enabled = true;
    let key = template_key();
    if enabled && (downloaded || max_age.is_zero() || scheduled_refresh()) {
        let id = install_id();
        let admits = |text: &str, signature: &str| -> Result<()> {
            verify_template(text, signature, &key)?;
            let version = template_version(text);
            ensure!(version >= floor, "template version {version} is older than {floor}, which this install already has");
            rollout_admits(text, &id)?;
            validate(text)
        };
        let remote = async {
            let signature = fetch_cached_validated(&signature_url, max_age, None, &cache_path(&signature_url, None), |text| {
                use base64::Engine;
                ensure!(base64::engine::general_purpose::STANDARD.decode(text.trim()).map(|s| s.len()) == Ok(64), "invalid template signature");
                Ok(())
            }).await?.text;
            let result = fetch_cached_validated(&url, max_age, None, &cache_path(&url, None), |text| admits(text, &signature)).await?;
            let _ = crate::resource_cache::write(&accepted_path, signature.as_bytes());
            let _ = crate::resource_cache::write(&accepted_version_path, template_version(&result.text).to_string().as_bytes());
            anyhow::Ok(result)
        };
        match remote.await {
            Ok(result) => return Ok(FetchResult { from: "signed", ..result }),
            Err(e) => {
                let previous = crate::resource_cache::read(&accepted_path).ok().and_then(|sig| String::from_utf8(sig).ok()).and_then(|signature| {
                    crate::resource_cache::candidates(&cache_path(&url, None)).iter()
                        .filter_map(|p| crate::resource_cache::read(p).ok().and_then(|b| String::from_utf8(b).ok()))
                        .find(|text| admits(text, &signature).is_ok())
                });
                if let Some(text) = previous {
                    refresh_failed();
                    let last_error = if network_deferred(&e) {
                        info!("template {name}: waiting for the network, keeping the previous signed copy ({e:#})");
                        None
                    } else {
                        warn!("template {name}: keeping the previous signed copy ({e:#})");
                        Some(Failure::of(&e))
                    };
                    return Ok(FetchResult { text, from: "signed-cache", metadata: FetchMetadata::default(), last_error });
                }
                warn!("template {name}: using the built-in copy ({e:#})");
            }
        }
    }
    validate(builtin)?;
    Ok(FetchResult { text: builtin.to_string(), from: "builtin", metadata: FetchMetadata::default(), last_error: None })
}

pub async fn fetch_validated(source: &str, base: &Path, max_age: Duration, user_agent: Option<&str>, validate: impl Fn(&str) -> Result<()>) -> Result<FetchResult> {
    if source.starts_with("sluice:") { return template(source, max_age, &validate).await; }
    if !(source.starts_with("http://") || source.starts_with("https://")) {
        let path = if source.starts_with("file://") {
            url::Url::parse(source)?.to_file_path().map_err(|_| anyhow!("invalid local file URL"))?
        } else {
            base.join(source)
        };
        let text = std::fs::read_to_string(&path).map_err(|e| read_failure(e, &path))?;
        validate(&text)?;
        return Ok(FetchResult { text, from: "file", metadata: FetchMetadata::default(), last_error: None });
    }
    fetch_cached_validated(source, max_age, user_agent, &cache_path(source, user_agent), validate).await
}

/// Why a file in a home folder macOS privacy protection (TCC) guards cannot be read: the core
/// run as root by the Helper is kept out of Desktop, Documents, Downloads and iCloud Drive
/// whatever its privileges, so the file has to move.
fn protected_folder(path: &Path) -> Option<&'static str> {
    let parts: Vec<_> = path.components().filter_map(|c| c.as_os_str().to_str()).filter(|c| *c != "/").collect();
    if parts.len() < 4 || parts[0] != "Users" { return None; }
    match (parts[2], parts[3]) {
        ("Desktop", _) => Some("Desktop"),
        ("Documents", _) => Some("Documents"),
        ("Downloads", _) => Some("Downloads"),
        ("Library", "Mobile Documents" | "CloudStorage") => Some("iCloud Drive"),
        _ => None,
    }
}

/// A local file that cannot be read: protected by macOS privacy (`file.protected`, with the
/// folder), missing (`file.missing`) or otherwise unreadable.
fn read_failure(error: std::io::Error, path: &Path) -> anyhow::Error {
    let message = format!("read {}", path.display());
    match (error.kind(), protected_folder(path)) {
        (std::io::ErrorKind::PermissionDenied, Some(folder)) => anyhow::Error::new(Cause::new(Code::FileProtected,
            format!("{message} (macOS privacy protection keeps the Sluice core out of Desktop, Documents, Downloads and iCloud Drive; add the file again in Sluice, which keeps a copy in its profiles folder)"))
            .other(folder).wrapping(error)),
        (std::io::ErrorKind::NotFound, _) => anyhow::Error::new(Cause::new(Code::FileMissing, message).wrapping(error)),
        _ => anyhow::Error::new(error).context(message),
    }
}

#[cfg(test)]
async fn fetch_cached(source: &str, max_age: Duration, user_agent: Option<&str>, cache: &Path) -> Result<FetchResult> {
    fetch_cached_validated(source, max_age, user_agent, cache, |_| Ok(())).await
}

async fn fetch_cached_validated(source: &str, max_age: Duration, user_agent: Option<&str>, cache: &Path, validate: impl Fn(&str) -> Result<()>) -> Result<FetchResult> {
    let cached = crate::resource_cache::candidates(cache).into_iter().find_map(|path| {
        let bytes = crate::resource_cache::read(&path).ok()?;
        let text = String::from_utf8(bytes).ok()?;
        validate(&text).ok()?;
        let metadata = crate::resource_cache::read(&path.with_extension("meta.json")).ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
        let fresh = age(&path).is_some_and(|age| age < max_age);
        if path != cache || crate::resource_cache::needs_owner_repair(&path) {
            let modified = std::fs::metadata(&path).ok().and_then(|meta| meta.modified().ok());
            let _ = crate::resource_cache::write_dated(cache, text.as_bytes(), modified);
            if let Ok(bytes) = serde_json::to_vec(&metadata) { let _ = crate::resource_cache::write_dated(&cache.with_extension("meta.json"), &bytes, modified); }
        }
        Some((FetchResult { text, from: "cache", metadata, last_error: None }, fresh))
    });
    if cached.as_ref().is_some_and(|(_, fresh)| *fresh || startup_cache_enabled()) {
        let (mut result, fresh) = cached.unwrap();
        if !fresh { used_startup_cache(source); result.from = "startup cache"; }
        return Ok(result);
    }
    let downloaded = startup_download(async {
        let result = http_get(source, user_agent).await?;
        validate(&result.text).cause(Code::FetchInvalid, "downloaded resource is invalid")?;
        Ok::<_, anyhow::Error>(result)
    }).await;
    if downloaded.is_err() { refresh_failed(); }
    match downloaded {
        Ok(result) => {
            let save = || -> Result<()> {
                write_cache(cache, result.text.as_bytes())?;
                write_cache(&cache.with_extension("meta.json"), &serde_json::to_vec(&result.metadata)?)?;
                Ok(())
            };
            if let Err(e) = save() { warn!("{source}: cannot write cache: {e:#}"); }
            Ok(result)
        }
        Err(e) => match cached {
            Some((mut result, _)) if network_deferred(&e) => {
                info!("{source}: waiting for the network, using the cached copy ({e:#})");
                result.from = "cache";
                Ok(result)
            }
            Some((mut result, _)) => {
                warn!("{source}: download failed ({e:#}); using stale cache");
                note_stale(&e);
                result.from = "stale cache";
                result.last_error = Some(Failure::of(&e));
                Ok(result)
            }
            None => Err(e.context(format!("download {source}"))),
        },
    }
}

/// Binary databases must never pass through the text subscription decoder.
/// The separate extension keeps existing text caches compatible.
fn read_binary(path: &Path) -> Result<Vec<u8>> {
    // Explicit local assets retain normal file semantics, including user symlinks.
    // Cache entries below use the stricter no-follow reader instead.
    if std::fs::metadata(path)?.len() > MAX_BODY as u64 { bail!("geosite database too large"); }
    Ok(std::fs::read(path)?)
}

/// The GeoSite database smart profiles use: Sluice's signed copy, published with the templates
/// and checked against them before release, so a template's categories always exist in it.
pub const SLUICE_GEOSITE: &str = "sluice:geosite";

/// Sluice's signed GeoSite database (`<template site>/geosite.dat` and `.dat.sig`, signed with
/// the template key). A copy that is missing or does not verify falls back to the public
/// database, so a smart profile is never worse off than without the mirror.
async fn sluice_geosite<T>(max_age: Duration, parse: impl Fn(&[u8]) -> Result<T>) -> Result<T> {
    #[cfg(test)]
    let enabled = TEST_TEMPLATES.try_with(|_| ()).is_ok();
    #[cfg(not(test))]
    let enabled = true;
    // Every GEOSITE category loads on its own; after one failure the rest go straight to the
    // fallback instead of asking the website again (a profile has dozens of categories).
    static UNAVAILABLE: parking_lot::Mutex<Option<std::time::Instant>> = parking_lot::Mutex::new(None);
    let recently_failed = UNAVAILABLE.lock().is_some_and(|at| at.elapsed() < Duration::from_secs(600));
    if enabled && !recently_failed {
        let url = format!("{}/geosite.dat", template_base().trim_end_matches('/'));
        let signature_url = format!("{url}.sig");
        let accepted_path = cache_path(&format!("{signature_url}#accepted"), None);
        let key = template_key();
        let signed = async {
            use base64::Engine;
            let engine = base64::engine::general_purpose::STANDARD;
            let signature = fetch_cached_validated(&signature_url, max_age, None, &cache_path(&signature_url, None), |text| {
                ensure!(engine.decode(text.trim()).map(|s| s.len()) == Ok(64), "invalid GeoSite signature");
                Ok(())
            }).await?.text;
            let accepted = crate::resource_cache::read(&accepted_path).ok().and_then(|b| String::from_utf8(b).ok());
            let public = engine.decode(key.trim()).map_err(|_| anyhow!("invalid template key"))?;
            // The cached body may still be the previous release, verified by the signature it came with.
            let verifies = |bytes: &[u8], signature: &str| engine.decode(signature.trim()).ok().is_some_and(|sig|
                ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, &public).verify(bytes, &sig).is_ok());
            // Set when the copy in use is the one the current signature belongs to.
            let current = std::sync::atomic::AtomicBool::new(false);
            let data = fetch_binary_cached(&url, max_age, &cache_path(&url, None).with_extension("dat"), None, |bytes| {
                let now = verifies(bytes, &signature);
                ensure!(now || accepted.as_deref().is_some_and(|a| verifies(bytes, a)), "GeoSite database signature does not match");
                let data = parse(bytes)?;
                current.store(now, std::sync::atomic::Ordering::Relaxed);
                Ok(data)
            }).await?;
            if current.load(std::sync::atomic::Ordering::Relaxed) { let _ = crate::resource_cache::write(&accepted_path, signature.as_bytes()); }
            anyhow::Ok(data)
        };
        match signed.await {
            Ok(data) => { *UNAVAILABLE.lock() = None; return Ok(data) }
            Err(e) => {
                *UNAVAILABLE.lock() = Some(std::time::Instant::now());
                warn!("Sluice GeoSite database unavailable ({e:#}); using {}", crate::geosite::DEFAULT_DATABASE);
            }
        }
    }
    fetch_binary_cached(crate::geosite::DEFAULT_DATABASE, max_age, &cache_path(crate::geosite::DEFAULT_DATABASE, None).with_extension("dat"), None, parse).await
}

async fn fetch_binary<T>(source: &str, base: &Path, max_age: Duration, via: DownloadVia<'_>, parse: impl Fn(&[u8]) -> Result<T>) -> Result<T> {
    if source == SLUICE_GEOSITE { return sluice_geosite(max_age, parse).await; }
    if !(source.starts_with("http://") || source.starts_with("https://")) {
        let path = if source.starts_with("file://") {
            url::Url::parse(source)?.to_file_path().map_err(|_| anyhow!("invalid local file URL"))?
        } else { base.join(source) };
        return parse(&read_binary(&path).with_context(|| format!("read {}", path.display()))?);
    }
    fetch_binary_cached(source, max_age, &cache_path(source, None).with_extension("dat"), via, parse).await
}

pub async fn fetch_bytes(source: &str, base: &Path, max_age: Duration, max_size: usize) -> Result<Vec<u8>> {
    fetch_binary(source, base, max_age, None, |bytes| {
        if bytes.len() > max_size { bail!("resource exceeds size limit ({max_size} bytes)"); }
        Ok(bytes.to_vec())
    }).await
}

async fn fetch_binary_cached<T>(source: &str, max_age: Duration, cache: &Path, via: DownloadVia<'_>, parse: impl Fn(&[u8]) -> Result<T>) -> Result<T> {
    let cached = crate::resource_cache::candidates(cache).into_iter().find_map(|path| {
        let bytes = crate::resource_cache::read(&path).ok()?;
        let data = parse(&bytes).ok()?;
        let fresh = age(&path).is_some_and(|age| age < max_age);
        if path != cache || crate::resource_cache::needs_owner_repair(&path) {
            let modified = std::fs::metadata(&path).ok().and_then(|meta| meta.modified().ok());
            let _ = crate::resource_cache::write_dated(cache, &bytes, modified);
        }
        Some((data, fresh))
    });
    if cached.as_ref().is_some_and(|(_, fresh)| *fresh || startup_cache_enabled()) {
        let (data, fresh) = cached.unwrap();
        if !fresh { used_startup_cache(source); }
        return Ok(data);
    }
    let downloaded = startup_download(async {
        let result = http_get_bytes(source, None, via).await?;
        let data = parse(&result.bytes)?;
        Ok::<_, anyhow::Error>((result.bytes, data))
    }).await;
    if downloaded.is_err() { refresh_failed(); }
    match downloaded {
        Ok((bytes, data)) => {
            if let Err(e) = write_cache(cache, &bytes) { warn!("{source}: cannot write binary cache: {e:#}"); }
            Ok(data)
        }
        Err(e) => match cached {
            Some((data, _)) if network_deferred(&e) => {
                info!("{source}: waiting for the network, using the cached database ({e:#})");
                Ok(data)
            }
            Some((data, _)) => {
                warn!("{source}: download failed ({e:#}); using stale database cache");
                note_stale(&e);
                Ok(data)
            }
            None => Err(e.context(format!("download {source}"))),
        },
    }
}

pub async fn load(set: &RuleSet, base: &Path, max_age: Duration) -> Result<usize> {
    let router = crate::dns::current_router();
    load_on(set, base, max_age, router.as_deref()).await
}

pub(crate) async fn load_on(set: &RuleSet, base: &Path, max_age: Duration, router: Option<&crate::router::Router>) -> Result<usize> {
    load_reporting(set, base, max_age, router).await.0
}

/// Like [`load_on`] for an explicit update: a download that failed and fell back to the
/// stale cache is an error here (the set keeps matching what it had), not a refresh.
pub(crate) async fn refresh_on(set: &RuleSet, base: &Path, max_age: Duration, router: Option<&crate::router::Router>) -> Result<usize> {
    match load_reporting(set, base, max_age, router).await {
        (Ok(_), Some(stale)) => Err(anyhow::Error::new(Cause::from_failure(&stale, format!("rule set {}: download failed, kept the cached copy: {stale}", set.source)))),
        (outcome, _) => outcome,
    }
}

async fn load_reporting(set: &RuleSet, base: &Path, max_age: Duration, router: Option<&crate::router::Router>) -> (Result<usize>, Option<Failure>) {
    let ((outcome, stale), deferred) = NETWORK_DEFERRED.scope(std::cell::Cell::new(false), async {
        let result = STALE_ERROR.scope(std::cell::RefCell::new(None), async {
            let outcome = load_inner(set, base, max_age, router).await;
            (outcome, STALE_ERROR.with(|stale| stale.borrow_mut().take()))
        }).await;
        (result, NETWORK_DEFERRED.with(|deferred| deferred.get()))
    }).await;
    match &stale {
        // Still the cached copy, kept because the network did not let the download run: the
        // last update time and any earlier failure stay as they were.
        None if deferred && outcome.is_ok() => {
            let (entries, from) = outcome.as_ref().map(|(n, from)| (*n, from.clone())).unwrap();
            let mut status = set.status.lock();
            status.entries = entries;
            status.from = Some(from);
        }
        // The data is usable, but nothing new arrived: keep the last successful update time.
        Some(error) if outcome.is_ok() => {
            let (entries, from) = outcome.as_ref().map(|(n, from)| (*n, from.clone())).unwrap();
            let mut status = set.status.lock();
            status.entries = entries;
            status.from = Some(from);
            status.error = Some(error.clone());
        }
        _ => set.record(&outcome),
    }
    (outcome.map(|(n, _)| n), stale)
}

async fn load_inner(set: &RuleSet, base: &Path, max_age: Duration, router: Option<&crate::router::Router>) -> Result<(usize, String)> {
    if let Some(tag) = &set.geosite_tag {
        let data = fetch_binary(&set.source, base, max_age, None, |bytes| crate::geosite::parse(bytes, tag)).await
            .with_context(|| format!("GEOSITE {tag}: database {}", set.source))?;
        let n = data.len();
        *set.data.write() = SetData { loaded: true, ..data };
        info!("GEOSITE {tag}: {n} entries from {}", set.source);
        return Ok((n, "database".into()));
    }
    if matches!(set.kind, SetKind::SingBoxBinary | SetKind::MihomoBinary | SetKind::GeoIpDat) {
        let via = set.download_via.as_deref().map(|policy| Ok::<_, anyhow::Error>(
            (router.ok_or_else(|| anyhow!("rule set download policy {policy:?} is not ready"))?, policy)
        )).transpose()?;
        let data = fetch_binary(&set.source, base, max_age, via, |bytes| match set.kind {
            SetKind::SingBoxBinary => crate::srs::parse(bytes),
            SetKind::MihomoBinary => crate::mrs::parse(bytes),
            _ => crate::geosite::parse_geoip(bytes, set.geoip_tag.as_deref().ok_or_else(|| anyhow!("GEOIP-DAT requires a country"))?),
        }).await.with_context(|| format!("binary rule set {}", set.source))?;
        let n = data.len();
        *set.data.write() = SetData { loaded: true, ..data };
        return Ok((n, if set.is_remote() { "network or cache" } else { "file" }.into()));
    }
    let result = fetch_validated(&set.source, base, max_age, None, |text| {
        let (data, skipped) = SetData::parse(text, set.kind);
        if skipped > 0 && data.is_empty() {
            bail!("rule list contains no supported entries");
        }
        Ok(())
    }).await.with_context(|| format!("rule set {}", set.source))?;
    let from = match &result.last_error { Some(e) => format!("{} (download failed: {e})", result.from), None => result.from.to_string() };
    Ok((set.install(&result.text, result.from), from))
}

/// Re-downloads remote sets every `interval`.
/// Stops once the sets are dropped (their router was replaced by a reload).
pub(crate) async fn refresh_task(sets: Vec<Arc<RuleSet>>, interval: Duration, path: String) {
    refresh_loop(sets,interval,path,|| async {
        crate::netstate::wait_ready().await;
        tokio::time::sleep(crate::netstate::stagger()).await;
    }).await;
}

pub(crate) async fn refresh_loop<F, Fut>(sets: Vec<Arc<RuleSet>>, interval: Duration, path: String, ready: F)
where F: Fn() -> Fut, Fut: std::future::Future<Output=()> {
    let remote: Vec<std::sync::Weak<RuleSet>> = sets.iter().filter(|s| s.is_remote()).map(Arc::downgrade).collect();
    let local: Vec<std::sync::Weak<RuleSet>> = sets.iter().filter(|s| !s.is_remote()).map(Arc::downgrade).collect();
    if remote.is_empty() {
        return;
    }
    drop(sets);
    loop {
            tokio::time::sleep(interval).await;
            // Due, but only downloaded once the network works (`netstate`).
            ready().await;
            let live: Vec<Arc<RuleSet>> = remote.iter().filter_map(std::sync::Weak::upgrade).collect();
            if live.is_empty() {
                return;
            }
            for s in &live {
                // max_age zero forces a download; the cache is still the fallback.
                // Categories share one binary database; download it once per cycle.
                let max_age = if s.geosite_tag.is_some() { Duration::from_secs(60) } else { Duration::ZERO };
                if let Err(e) = crate::resource_cache::with_profile(&path,
                    crate::resource_cache::transaction(load(s, Path::new("."), max_age))).await {
                    warn!("{e:#}");
                }
            }
            let every: Vec<Arc<RuleSet>> = live.iter().cloned().chain(local.iter().filter_map(std::sync::Weak::upgrade)).collect();
            crate::problem::replace("rule_sets", crate::problem::of_rule_sets(&every));
    }
}

pub const DEFAULT_USER_AGENT: &str = concat!("clash.meta mihomo/1.18.10 Sluice/", env!("SLUICE_VERSION"));

fn decode_body(body: Vec<u8>, encoding: Option<&str>) -> Result<Vec<u8>> {
    fn bounded(reader: impl Read) -> Result<Vec<u8>> {
        let mut out = Vec::new();
        reader.take(MAX_BODY as u64 + 1).read_to_end(&mut out)?;
        if out.len() > MAX_BODY { bail!("decoded body too large"); }
        Ok(out)
    }
    let mut body = body;
    for encoding in encoding.unwrap_or_default().split(',').rev().map(str::trim) {
        body = match encoding.to_ascii_lowercase().as_str() {
            "" | "identity" => body,
            "gzip" | "x-gzip" => bounded(flate2::read::MultiGzDecoder::new(body.as_slice()))?,
            "deflate" => bounded(flate2::read::ZlibDecoder::new(body.as_slice()))
                .or_else(|_| bounded(flate2::read::DeflateDecoder::new(body.as_slice())))?,
            other => bail!("unsupported Content-Encoding {other:?}"),
        };
    }
    Ok(body)
}

/// HTTP/1.1 GET over the egress path, following at most five redirects.
pub async fn http_get(source: &str, user_agent: Option<&str>) -> Result<FetchResult> {
    let result = http_get_bytes(source, user_agent, None).await?;
    Ok(FetchResult { text: String::from_utf8_lossy(&result.bytes).into_owned(), from: "network", metadata: result.metadata, last_error: None })
}

struct BinaryDownload {
    bytes: Vec<u8>,
    metadata: FetchMetadata,
}

// A running core routes downloads through its current rules. Weak ownership keeps
// the download path from keeping an obsolete core alive during shutdown.
static DOWNLOAD_ROUTER: RwLock<Option<std::sync::Weak<crate::reload::RouterHandle>>> = RwLock::new(None);

pub fn set_download_router(router: &Arc<crate::reload::RouterHandle>) {
    *DOWNLOAD_ROUTER.write() = Some(Arc::downgrade(router));
}

fn download_proxy() -> Result<Option<std::net::SocketAddr>> {
    std::env::var("SLUICE_DOWNLOAD_PROXY").ok().map(|s| parse_download_proxy(&s)).transpose()
}

fn parse_download_proxy(value: &str) -> Result<std::net::SocketAddr> {
    let addr: std::net::SocketAddr = value.parse().context("invalid download proxy address")?;
    if !addr.ip().is_loopback() || addr.port() == 0 { bail!("download proxy must be a loopback listener"); }
    Ok(addr)
}

async fn proxy_tunnel(proxy: std::net::SocketAddr, target: &crate::util::Target) -> Result<BoxStream> {
    let mut tcp = connect_tcp(&proxy.ip().to_string(), proxy.port()).await.context("connect local download proxy")?;
    tcp.write_all(format!("CONNECT {target} HTTP/1.1\r\nHost: {target}\r\n\r\n").as_bytes()).await?;
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        if head.len() >= 16384 { bail!("download proxy response headers too large"); }
        head.push(tcp.read_u8().await.context("read download proxy response")?);
    }
    let line = std::str::from_utf8(&head)?.lines().next().unwrap_or_default();
    let mut parts = line.split_whitespace();
    if !matches!(parts.next(), Some("HTTP/1.0" | "HTTP/1.1")) || parts.next() != Some("200") {
        bail!("download proxy refused CONNECT: {line}");
    }
    Ok(Box::new(tcp))
}

type DownloadVia<'a> = Option<(&'a crate::router::Router, &'a str)>;

async fn download_transport(host: &str, port: u16, attempt: usize, proxy: Option<std::net::SocketAddr>, via: DownloadVia<'_>) -> Result<BoxStream> {
    if let Some((router, policy)) = via {
        let target = crate::util::Target::new(host, port);
        return router.connect(&router.resolve(policy)?, &target).await?
            .ok_or_else(|| anyhow!("rule set download rejected by {policy:?}"));
    }
    let local = host.parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback()) || host.eq_ignore_ascii_case("localhost");
    if !local {
        let target = crate::util::Target::new(host, port);
        if let Some(proxy) = proxy { return proxy_tunnel(proxy, &target).await; }
        let handle = DOWNLOAD_ROUTER.read().as_ref().and_then(std::sync::Weak::upgrade);
        if let Some(handle) = handle {
            let router = handle.current();
            let decision = router.decide(&target).await?;
            return router.connect_decided(&decision, &target, &crate::rule::ConnInfo::default()).await?.ok_or_else(|| anyhow!("download rejected by current routing policy"));
        }
    }
    let addresses = crate::util::resolve(host, port).await.cause(Code::FetchDns, "resolve download server")?;
    if addresses.is_empty() { bail!(Cause::new(Code::FetchDns, "download server has no addresses")); }
    let addr = addresses[attempt % addresses.len()];
    Ok(Box::new(connect_tcp(&addr.ip().to_string(), port).await.context("connect download server")?))
}

fn retryable_download(error: &anyhow::Error) -> bool {
    error.chain().any(|e| {
        if let Some(e) = e.downcast_ref::<std::io::Error>() {
            return matches!(e.kind(), std::io::ErrorKind::ConnectionReset | std::io::ErrorKind::ConnectionAborted
                | std::io::ErrorKind::BrokenPipe | std::io::ErrorKind::UnexpectedEof | std::io::ErrorKind::TimedOut);
        }
        if let Some(e) = e.downcast_ref::<hyper::Error>() { return e.is_incomplete_message() || e.is_closed(); }
        e.is::<tokio::time::error::Elapsed>()
    })
}

async fn http_exchange(url: &url::Url, user_agent: &str, attempt: usize, proxy: Option<std::net::SocketAddr>, via: DownloadVia<'_>) -> Result<(u16, http::HeaderMap, bytes::Bytes)> {
    let host = url.host_str().ok_or_else(|| anyhow!("URL without host"))?.trim_matches(['[', ']']);
    let port = url.port_or_known_default().ok_or_else(|| anyhow!("URL without port"))?;
    let transport = tokio::time::timeout(Duration::from_secs(8), download_transport(host, port, attempt, proxy, via))
        .await.cause(Code::FetchTimeout, "connect download server timed out")??;
    let stream: BoxStream = if url.scheme() == "https" {
        let (connector, sni) = tls_client_alpn(host, None, false, &[b"http/1.1"])?;
        Box::new(tokio::time::timeout(Duration::from_secs(6), connector.connect(sni, transport))
            .await.cause(Code::FetchTimeout, "TLS handshake with download server timed out")?.cause(Code::FetchTls, "TLS handshake with download server")?)
    } else { transport };
    let path = &url[url::Position::BeforePath..url::Position::AfterQuery];
    let authority = &url[url::Position::BeforeHost..url::Position::AfterPort];
    let request = http::Request::builder().uri(path)
        .header(http::header::HOST, authority)
        .header(http::header::USER_AGENT, user_agent)
        .header(http::header::ACCEPT_ENCODING, "gzip")
        .header(http::header::CONNECTION, "close")
        .body(http_body_util::Empty::<bytes::Bytes>::new())?;
    let (mut sender, connection) = hyper::client::conn::http1::Builder::new()
        .title_case_headers(true).max_buf_size(65536)
        .handshake(hyper_util::rt::TokioIo::new(stream)).await?;
    // Dropping this set closes the connection even if the peer ignores
    // Connection: close, or if the enclosing download times out.
    let mut driver = tokio::task::JoinSet::new();
    driver.spawn(connection);
    let response = tokio::time::timeout(DOWNLOAD_STALL, sender.send_request(request)).await
        .cause(Code::FetchTimeout, "download server did not answer")?.context("read HTTP response")?;
    let (parts, body) = response.into_parts();
    if body.size_hint().lower() > MAX_BODY as u64 { bail!("HTTP body too large"); }
    // Hyper finishes Content-Length/chunked bodies at their protocol boundary instead of
    // waiting for a possibly delayed TCP/TLS EOF. A slow link may take long for a large
    // database; only a transfer that stops (`DOWNLOAD_STALL` without data) times out.
    let mut body = http_body_util::Limited::new(body, MAX_BODY);
    let mut bytes = Vec::new();
    while let Some(frame) = tokio::time::timeout(DOWNLOAD_STALL, body.frame()).await
        .cause(Code::FetchTimeout, "download stalled")? {
        let frame = frame.map_err(anyhow::Error::from_boxed).context("read HTTP body")?;
        if let Ok(data) = frame.into_data() { bytes.extend_from_slice(&data); }
    }
    Ok::<_, anyhow::Error>((parts.status.as_u16(), parts.headers, bytes::Bytes::from(bytes)))

}

async fn http_get_bytes(source: &str, user_agent: Option<&str>, via: DownloadVia<'_>) -> Result<BinaryDownload> {
    let user_agent = user_agent.unwrap_or(DEFAULT_USER_AGENT);
    http::HeaderValue::from_str(user_agent).context("bad user-agent")?;
    let proxy = download_proxy()?;
    let mut url = url::Url::parse(source)?;
    for redirects in 0..=5 {
        if !matches!(url.scheme(), "http" | "https") { bail!("unsupported URL scheme"); }
        let attempt_network = crate::netstate::Attempt::begin();
        let (status, headers, body) = tokio::time::timeout(DOWNLOAD_LIMIT, async {
            for attempt in 0..3 {
                match http_exchange(&url, user_agent, attempt, proxy, via).await {
                    Ok(response) => return Ok(response),
                    Err(error) if attempt < 2 && retryable_download(&error) => {
                        tokio::time::sleep(Duration::from_millis(150 * (attempt as u64 + 1))).await;
                    }
                    Err(error) => return Err(error.context(format!("download failed after {} attempt(s)", attempt + 1))),
                }
            }
            unreachable!()
        }).await.cause(Code::FetchTimeout, "download timed out").and_then(|r| r).map_err(|e| attempt_network.tag(e))?;
        let header = |name: &str| headers.get(name).and_then(|value| value.to_str().ok()).map(str::trim);
        if matches!(status, 301 | 302 | 303 | 307 | 308) {
            if redirects == 5 { bail!("too many redirects (limit 5)"); }
            let location = header("location").ok_or_else(|| anyhow!("HTTP {status}: redirect without Location"))?;
            url = url.join(location)?;
            continue;
        }
        let body = decode_body(body.to_vec(), header("content-encoding"))?;
        if !(200..300).contains(&status) {
            bail!(Cause::http(status, format!("HTTP {status}: {}", String::from_utf8_lossy(&body[..body.len().min(200)]))));
        }
        let mut metadata = FetchMetadata::from_headers(header("subscription-userinfo"), header("profile-update-interval"));
        metadata.last_fetch = Some(SystemTime::now().duration_since(SystemTime::UNIX_EPOCH)?.as_secs());
        return Ok(BinaryDownload { bytes: body, metadata });
    }
    unreachable!()
}

#[cfg(test)]
mod tests {
    #[tokio::test]
    async fn sets_record_their_last_load_hits_and_the_rules_that_use_them() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-set-status-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        std::fs::write(dir.join("ads.list"), "DOMAIN-SUFFIX,ads.example\nDOMAIN,track.example\n").unwrap();
        let text = format!("[Rule]\nRULE-SET,{0},REJECT\nOR,((RULE-SET,{0}),(DOMAIN,x.example)),DIRECT\nRULE-SET,{1},DIRECT\nFINAL,DIRECT\n",
            dir.join("ads.list").display(), dir.join("missing.list").display());
        let cfg = crate::config::Config::parse(&text).unwrap();
        let router = crate::router::Router::new(&cfg).unwrap();
        for set in router.rule_sets() { let _ = load_on(&set, &dir, Duration::ZERO, None).await; }
        let usage = router.rule_set_usage();
        let ads = usage.iter().find(|(s, _)| s[0].source.ends_with("ads.list")).unwrap();
        assert_eq!(ads.1.iter().map(|(i, _, p)| (*i, p.as_str())).collect::<Vec<_>>(), [(1, "REJECT"), (2, "DIRECT")], "the same file is one set used by two rules");
        assert_eq!(ads.0.len(), 2, "each rule keeps its own copy");
        let status = ads.0[0].status.lock().clone();
        assert_eq!((status.entries, status.from.as_deref(), status.error.as_ref()), (2, Some("file"), None));
        assert!(status.updated_at.is_some());
        let missing = usage.iter().find(|(s, _)| s[0].source.ends_with("missing.list")).unwrap();
        assert!(missing.0[0].status.lock().error.as_ref().unwrap().raw.contains("missing.list"));
        let decision = router.decide(&crate::util::Target::new("cdn.ads.example", 443)).await.unwrap();
        assert_eq!(decision.policy, "REJECT");
        let hits = |sets: &[Arc<RuleSet>]| sets.iter().map(|s| s.hits.load(std::sync::atomic::Ordering::Relaxed)).sum::<u64>();
        assert_eq!(hits(&ads.0), 1, "only the rule that decided counts");
        // A route test or trace is not a connection.
        crate::router::preview_route(router.decide(&crate::util::Target::new("cdn.ads.example", 443))).await.unwrap();
        router.trace(&crate::util::Target::new("cdn.ads.example", 443), &crate::rule::ConnInfo::default(), None).await.unwrap();
        assert_eq!(hits(&ads.0), 1, "previews do not count");
        // A reload carries the counts to the new copies.
        let reloaded = crate::router::Router::new(&crate::config::Config::parse(&text).unwrap()).unwrap();
        RuleSet::carry_hits(&reloaded.rule_sets(), &router.rule_sets());
        assert_eq!(hits(&reloaded.rule_sets()), 1);
    }

    use super::*;

    #[test]
    fn template_rollouts_admit_a_stable_share_of_installs() {
        let text = |percent: &str| format!("# sluice-template-rollout: {percent}\nproxy-groups: []\nrules: []\n");
        assert!(rollout_admits("proxy-groups: []\n", "any").is_ok(), "no header: everyone");
        let ids: Vec<String> = (0..2000).map(|i| format!("{i:032x}")).collect();
        for (percent, low, high) in [("0", 0, 0), ("20", 300, 500), ("50%", 900, 1100), ("100", 2000, 2000)] {
            let admitted = ids.iter().filter(|id| rollout_admits(&text(percent), id).is_ok()).count();
            assert!((low..=high).contains(&admitted), "{percent}: {admitted}");
        }
        let one = text("30");
        assert_eq!(rollout_admits(&one, "abc").is_ok(), rollout_admits(&one, "abc").is_ok(), "an install keeps its answer");
        let draws: Vec<bool> = (0..40).map(|i| rollout_admits(&format!("{one}# v{i}\n"), "abc").is_ok()).collect();
        assert!(draws.contains(&true) && draws.contains(&false), "a new template draws again");
        assert!(rollout_admits(&text("lots"), "abc").is_err());
    }

    #[test]
    fn templates_are_used_only_when_signed_compatible_and_limited_to_groups_and_rules() {
        use base64::Engine;
        use ring::signature::KeyPair;
        let engine = base64::engine::general_purpose::STANDARD;
        let rng = ring::rand::SystemRandom::new();
        let pkcs8 = ring::signature::Ed25519KeyPair::generate_pkcs8(&rng).unwrap();
        let pair = ring::signature::Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
        let key = engine.encode(pair.public_key().as_ref());
        let sign = |text: &str| engine.encode(pair.sign(text.as_bytes()).as_ref());
        let template = builtin_template("sluice:template/smart-cn").unwrap();
        assert!(template_supports_version(template, "2.1.8").is_err());
        template_supports_version(template, "2.1.9").unwrap();
        verify_template(template, &sign(template), &key).unwrap();
        // Any change after signing, another key, or a template that reaches beyond groups and rules.
        assert!(verify_template(&format!("{template}\n"), &sign(template), &key).is_err());
        let other = engine.encode(ring::signature::Ed25519KeyPair::from_pkcs8(ring::signature::Ed25519KeyPair::generate_pkcs8(&rng).unwrap().as_ref()).unwrap().public_key().as_ref());
        assert!(verify_template(template, &sign(template), &other).is_err());
        for extra in ["proxies:\n  - {name: X, type: ss, server: a.example, port: 1, cipher: aes-128-gcm, password: x}\n", "dns: {nameserver: [1.1.1.1]}\n", "proxy-providers: {}\n"] {
            let text = format!("{template}\n{extra}");
            assert!(verify_template(&text, &sign(&text), &key).is_err(), "{extra}");
        }
        let min = template.lines().find(|l| l.starts_with("# sluice-template-min-app:")).unwrap();
        let newer = template.replacen(min, "# sluice-template-min-app: 99.0", 1);
        assert!(verify_template(&newer, &sign(&newer), &key).unwrap_err().to_string().contains("99.0"));
        assert!(verify_template(template, &sign(template), TEMPLATE_KEY).is_err(), "the release key signs real templates only");
    }
    use std::io::Write;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[tokio::test]
    async fn startup_download_budget_is_shared_and_failures_schedule_refresh() {
        use std::cell::Cell;
        let polled = Cell::new(false);
        let ((), refresh) = with_startup_cache(async {
            STARTUP_DEADLINE.scope(tokio::time::Instant::now() + Duration::from_millis(40), async {
                let result = startup_download(std::future::pending::<Result<()>>()).await;
                assert!(result.unwrap_err().to_string().contains("startup download budget"));
                // Every later source skips network work, rather than getting a new timeout.
                let result = startup_download(async { polled.set(true); Ok(()) }).await;
                assert!(result.is_err());
            }).await;
        }).await;
        assert!(refresh);
        assert!(!polled.get());
        assert_eq!(startup_download(async { Ok(42) }).await.unwrap(), 42);
        let (_, refresh) = with_startup_cache(startup_download(async { Err::<(), _>(anyhow!("offline")) })).await;
        assert!(refresh, "Cold download errors also need the post-readiness retry");
    }

    #[tokio::test]
    async fn cold_text_and_binary_fetches_defer_and_still_allow_cached_resources() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let server = tokio::spawn(async move {
            let (_socket, _) = listener.accept().await.unwrap();
            std::future::pending::<()>().await;
        });
        let cache = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-budget-{}.txt", rand::random::<u64>())));
        let ((), refresh) = with_startup_cache(async {
            STARTUP_DEADLINE.scope(tokio::time::Instant::now() + Duration::from_millis(60), async {
                assert!(fetch_cached(&url, Duration::ZERO, None, &cache).await.is_err());
                assert!(!cache.exists(), "Timed-out downloads must not create a cache");
                assert!(fetch_binary_cached(&url, Duration::ZERO, &cache, None, |_| Ok(())).await.is_err());
                // Budget exhaustion must not stop later resources using existing caches.
                std::fs::write(&cache, "cached").unwrap();
                assert_eq!(fetch_cached(&url, Duration::ZERO, None, &cache).await.unwrap().text, "cached");
                assert_eq!(fetch_binary_cached(&url, Duration::ZERO, &cache, None, |b| Ok(b.to_vec())).await.unwrap(), b"cached");
            }).await;
        }).await;
        server.abort();
        assert!(refresh);
    }


    /// Each fixture runs exclusively on loopback, with no DNS or external requests.
    async fn mock_http(responses: Vec<Vec<u8>>) -> (String, tokio::task::JoinHandle<Vec<String>>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let task = tokio::spawn(async move {
            let mut requests = Vec::new();
            for response in responses {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut request = Vec::new();
                loop {
                    let byte = socket.read_u8().await.unwrap();
                    request.push(byte);
                    if request.ends_with(b"\r\n\r\n") { break; }
                }
                requests.push(String::from_utf8(request).unwrap());
                socket.write_all(&response).await.unwrap();
                socket.shutdown().await.unwrap();
            }
            requests
        });
        (url, task)
    }

    fn response(status: &str, headers: &str, body: &[u8]) -> Vec<u8> {
        let mut result = format!("HTTP/1.1 {status}\r\n{headers}Connection: close\r\n\r\n").into_bytes();
        result.extend_from_slice(body);
        result
    }

    /// A signing key for template fixtures, the template-site override and an isolated cache.
    use ring::signature::KeyPair as _;
    struct TemplateSite { key: String, pair: ring::signature::Ed25519KeyPair, cache: crate::util::TestPath }
    impl TemplateSite {
        fn new() -> Self {
            use base64::Engine;
            let rng = ring::rand::SystemRandom::new();
            let pkcs8 = ring::signature::Ed25519KeyPair::generate_pkcs8(&rng).unwrap();
            let pair = ring::signature::Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
            let key = base64::engine::general_purpose::STANDARD.encode(pair.public_key().as_ref());
            let cache = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-templates-{}", rand::random::<u64>())));
            std::fs::create_dir_all(&cache).unwrap();
            TemplateSite { key, pair, cache }
        }
        fn sign(&self, text: &str) -> Vec<u8> {
            use base64::Engine;
            base64::engine::general_purpose::STANDARD.encode(self.pair.sign(text.as_bytes()).as_ref()).into_bytes()
        }
        async fn run<T>(&self, base: &str, future: impl std::future::Future<Output = T>) -> T {
            crate::resource_cache::with_test_directory(self.cache.to_path_buf(),
                TEST_TEMPLATES.scope((base.to_string(), self.key.clone()), future)).await
        }
    }

    /// A published template never takes rules back: one older than the built-in copy, or older
    /// than the version this install already accepted, is refused even with a valid signature.
    #[tokio::test]
    async fn an_older_signed_template_never_replaces_a_newer_one() {
        let site = TemplateSite::new();
        let builtin = builtin_template("sluice:template/smart-cn").unwrap();
        let current = template_version(builtin);
        assert!(current > 0, "the built-in template has a version");
        let with = |version: u64, mark: &str| format!("{}# {mark}\n", builtin.replacen(&format!("# sluice-template-version: {current}\n"), &format!("# sluice-template-version: {version}\n"), 1));
        let (older, newer) = (with(current - 1, "older"), with(current + 1, "newer"));
        let ok = |body: &[u8]| response("200 OK", &format!("Content-Length: {}\r\n", body.len()), body);
        let (base, server) = mock_http(vec![
            ok(&site.sign(&older)), ok(older.as_bytes()),
            ok(&site.sign(&newer)), ok(newer.as_bytes()),
            ok(&site.sign(&older)), ok(older.as_bytes()),
        ]).await;
        let fetch = || template("sluice:template/smart-cn", Duration::ZERO, &|_: &str| Ok(()));
        site.run(&base, async {
            let first = fetch().await.unwrap();
            assert_eq!((first.from, first.text.as_str()), ("builtin", builtin), "older than the built-in copy");
            let second = fetch().await.unwrap();
            assert_eq!((second.from, second.text.as_str()), ("signed", newer.as_str()));
            let third = fetch().await.unwrap();
            assert_eq!((third.from, third.text.as_str()), ("signed-cache", newer.as_str()), "an old signed copy served again is a rollback");
        }).await;
        server.await.unwrap();
    }

    /// Smart profiles read Sluice's signed GeoSite copy; when the next signature is published
    /// but its body cannot be downloaded, the previous copy stays, verified by its own signature.
    #[tokio::test]
    async fn the_signed_geosite_database_is_verified_and_kept_across_a_failed_update() {
        let site = TemplateSite::new();
        let (a, b) = (b"geosite release A".to_vec(), b"geosite release B".to_vec());
        let sign = |bytes: &[u8]| { use base64::Engine; base64::engine::general_purpose::STANDARD.encode(site.pair.sign(bytes).as_ref()).into_bytes() };
        let ok = |body: &[u8]| response("200 OK", &format!("Content-Length: {}\r\n", body.len()), body);
        let (base, server) = mock_http(vec![
            ok(&sign(&a)), ok(&a),
            ok(&sign(&b)), response("500 Internal Server Error", "Content-Length: 0\r\n", b""),
            ok(&sign(&b)), response("500 Internal Server Error", "Content-Length: 0\r\n", b""),
            ok(&sign(&b)), ok(&b),
        ]).await;
        let read = || fetch_binary(SLUICE_GEOSITE, Path::new("/"), Duration::ZERO, None, |bytes| Ok(bytes.to_vec()));
        site.run(&base, async {
            assert_eq!(read().await.unwrap(), a);
            assert_eq!(read().await.unwrap(), a, "release B's body failed; A is still verified by its own signature");
            assert_eq!(read().await.unwrap(), a, "and again: B's signature was never recorded as A's");
            assert_eq!(read().await.unwrap(), b);
        }).await;
        let requests = server.await.unwrap();
        assert!(requests.iter().all(|r| r.starts_with("GET /geosite.dat")), "{requests:?}");
    }

    #[test]
    fn a_file_in_a_privacy_protected_folder_says_why_it_cannot_be_read() {
        for path in ["/Users/a/Desktop/sub.yaml", "/Users/a/Documents/x/sub.yaml", "/Users/a/Downloads/s.txt", "/Users/a/Library/Mobile Documents/com~apple~CloudDocs/s.yaml"] {
            assert!(protected_folder(Path::new(path)).is_some(), "{path}");
            let error = read_failure(std::io::Error::from(std::io::ErrorKind::PermissionDenied), Path::new(path));
            assert_eq!(crate::problem::classify(&error).0, Code::FileProtected, "{path}");
        }
        for path in ["/Users/a/Sluice/sub.yaml", "/Users/a/Library/Application Support/Sluice/sub.yaml", "/tmp/Desktop/sub.yaml", "/Users/a/Desktop"] {
            assert!(protected_folder(Path::new(path)).is_none(), "{path}");
        }
    }

    #[test]
    fn template_headers_give_the_version_and_renamed_groups() {
        let text = "# sluice-template-version: 42\n# sluice-template-renames: Telegram=社交, 社交媒体 = 社交, bad, Same=Same\nrules: []\n";
        assert_eq!(template_version(text), 42);
        assert_eq!(template_version("rules: []\n"), 0);
        assert_eq!(template_renames(text), [("Telegram".to_string(), "社交".to_string()), ("社交媒体".to_string(), "社交".to_string())]);
        assert!(template_renames(builtin_template("sluice:template/smart-global").unwrap()).contains(&("Telegram".into(), "社交".into())));
    }

    /// K02-07: the website's signature already belongs to the next template, whose body this
    /// install cannot take (its rollout excludes it, or the download fails). The previous signed
    /// copy stays in use, verified by the signature it was accepted with.
    #[tokio::test]
    async fn a_new_signature_never_invalidates_the_previous_signed_template() {
        let site = TemplateSite::new();
        let builtin = builtin_template("sluice:template/smart-cn").unwrap();
        let a = format!("{builtin}\n# fixture A\n");
        let b = format!("{builtin}\n# sluice-template-rollout: 0\n# fixture B\n");
        let ok = |body: &[u8]| response("200 OK", &format!("Content-Length: {}\r\n", body.len()), body);
        let (base, server) = mock_http(vec![
            ok(&site.sign(&a)), ok(a.as_bytes()),
            ok(&site.sign(&b)), ok(b.as_bytes()),
            ok(&site.sign(&b)), response("500 Internal Server Error", "Content-Length: 0\r\n", b""),
        ]).await;
        let fetch = || template("sluice:template/smart-cn", Duration::ZERO, &|_: &str| Ok(()));
        site.run(&base, async {
            let first = fetch().await.unwrap();
            assert_eq!((first.from, first.text.as_str()), ("signed", a.as_str()));
            // B is signed and published, but this install is outside its rollout.
            let kept = fetch().await.unwrap();
            assert_eq!((kept.from, kept.text.as_str()), ("signed-cache", a.as_str()), "{:?}", kept.last_error);
            // B's body cannot be downloaded.
            let kept = fetch().await.unwrap();
            assert_eq!((kept.from, kept.text.as_str()), ("signed-cache", a.as_str()), "{:?}", kept.last_error);
        }).await;
        let requests = server.await.unwrap();
        assert_eq!(requests.iter().filter(|r| r.starts_with("GET /smart-cn.yaml.sig ")).count(), 3);
    }

    /// K02-08: a first start uses the built-in template without asking the website; the first
    /// scheduled update downloads the signed one, with no manual update needed.
    #[tokio::test]
    async fn a_scheduled_refresh_makes_the_first_template_download() {
        let site = TemplateSite::new();
        let builtin = builtin_template("sluice:template/smart-cn").unwrap();
        let published = format!("{builtin}\n# fixture published\n");
        let ok = |body: &[u8]| response("200 OK", &format!("Content-Length: {}\r\n", body.len()), body);
        let (base, server) = mock_http(vec![ok(&site.sign(&published)), ok(published.as_bytes())]).await;
        let interval = Duration::from_secs(86400);
        site.run(&base, async {
            let startup = template("sluice:template/smart-cn", interval, &|_: &str| Ok(())).await.unwrap();
            assert_eq!(startup.from, "builtin", "a first start never waits on the network");
            let scheduled = as_scheduled_refresh(template("sluice:template/smart-cn", interval, &|_: &str| Ok(()))).await.unwrap();
            assert_eq!((scheduled.from, scheduled.text.as_str()), ("signed", published.as_str()));
            // From then on the downloaded copy is used, fresh within the interval.
            let cached = template("sluice:template/smart-cn", interval, &|_: &str| Ok(())).await.unwrap();
            assert_eq!(cached.text, published);
        }).await;
        let requests = server.await.unwrap();
        assert_eq!(requests.len(), 2, "only the scheduled refresh asked the website: {requests:?}");
    }

    #[test]
    fn subscription_userinfo_headers() {
        let meta = FetchMetadata::from_headers(Some(" upload = 12 ; download=34; total = 1000 ; expire=1800000000; unknown=1"), Some(" 24 "));
        assert_eq!((meta.upload, meta.download, meta.total, meta.expire, meta.update_interval_hours), (Some(12), Some(34), Some(1000), Some(1800000000), Some(24)));
        let partial = FetchMetadata::from_headers(Some("download=0; upload=invalid; total=-1; broken"), Some("invalid"));
        assert_eq!(partial, FetchMetadata { download: Some(0), ..Default::default() });
        assert_eq!(FetchMetadata::from_headers(None, None), FetchMetadata::default());
    }

    #[tokio::test]
    async fn download_proxy_tunnels_domain_without_local_dns_and_keeps_request_metadata() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut head = Vec::new();
            while !head.ends_with(b"\r\n\r\n") { head.push(socket.read_u8().await.unwrap()); }
            assert!(head.starts_with(b"CONNECT download.invalid:80 HTTP/1.1\r\n"));
            socket.write_all(b"HTTP/1.1 200 Connection established\r\n\r\n").await.unwrap();
            head.clear();
            while !head.ends_with(b"\r\n\r\n") { head.push(socket.read_u8().await.unwrap()); }
            assert!(head.starts_with(b"GET /subscription?type=yaml HTTP/1.1\r\n"));
            assert!(String::from_utf8(head).unwrap().contains("User-Agent: Fixture/1\r\n"));
            socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\nSubscription-Userinfo: total=100\r\n\r\nnodes").await.unwrap();
        });
        let (status, headers, body) = http_exchange(&url::Url::parse("http://download.invalid/subscription?type=yaml").unwrap(), "Fixture/1", 0, Some(proxy), None).await.unwrap();
        assert_eq!(status, 200);
        assert_eq!(headers["subscription-userinfo"], "total=100");
        assert_eq!(body, "nodes");
        server.await.unwrap();
        assert!(parse_download_proxy("192.168.1.1:8080").is_err());
        assert!(parse_download_proxy("127.0.0.1:0").is_err());
        assert!(parse_download_proxy("127.0.0.1:6252").is_ok());
    }

    #[tokio::test]
    async fn interrupted_download_retries_with_a_fresh_connection() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let server = tokio::spawn(async move {
            for first in [true, false] {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut head = Vec::new();
                while !head.ends_with(b"\r\n\r\n") { head.push(socket.read_u8().await.unwrap()); }
                if first {
                    socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npartial").await.unwrap();
                } else {
                    socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nnodes").await.unwrap();
                }
            }
        });
        assert_eq!(http_get(&url, None).await.unwrap().text, "nodes");
        server.await.unwrap();
        assert!(!retryable_download(&anyhow!("HTTP 403: Forbidden")));
        assert!(!retryable_download(&anyhow!("bad certificate")));
    }

    #[tokio::test]
    async fn invalid_rule_downloads_keep_good_cache_and_allow_explicit_empty_or_partial_lists() {
        for (kind, good, partial) in [
            (SetKind::Domains, "cached.example\n", "new.example\n<html>bad</html>\n"),
            (SetKind::Rules, "DOMAIN,cached.example\n", "DOMAIN,new.example\nUNSUPPORTED,value\n"),
        ] {
            let (url, server) = mock_http(vec![
                response("200 OK", "", b"<html>Login required</html>"),
                response("200 OK", "", partial.as_bytes()),
                response("200 OK", "", b"# empty on purpose\npayload:\n"),
            ]).await;
            let cache = cache_path(&url, None);
            std::fs::create_dir_all(cache.parent().unwrap()).unwrap();
            std::fs::write(&cache, good).unwrap();
            let set = RuleSet::new(&url, kind);
            assert_eq!(load(&set, Path::new("."), Duration::ZERO).await.unwrap(), 1);
            assert!(set.data.read().match_domain("cached.example"));
            assert_eq!(std::fs::read_to_string(&cache).unwrap(), good);
            assert_eq!(load(&set, Path::new("."), Duration::ZERO).await.unwrap(), 1);
            assert!(set.data.read().match_domain("new.example"));
            assert_eq!(load(&set, Path::new("."), Duration::ZERO).await.unwrap(), 0);
            assert!(set.data.read().is_empty());
            server.await.unwrap();
            std::fs::remove_file(cache.with_extension("meta.json")).unwrap();
            std::fs::remove_file(cache).unwrap();
        }
    }

    #[tokio::test]
    async fn startup_uses_expired_text_without_contacting_server_and_refresh_keeps_normal_policy() {
        let (url, server) = mock_http(vec![response("200 OK", "Subscription-Userinfo: total=200\r\n", b"new nodes")]).await;
        let cache = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-startup-{}.txt", rand::random::<u64>())));
        std::fs::write(&cache, "cached nodes").unwrap();
        let sidecar = cache.with_extension("meta.json");
        std::fs::write(&sidecar, br#"{"total":100,"last_fetch":1}"#).unwrap();
        let (result, refresh) = tokio::time::timeout(Duration::from_millis(200),
            with_startup_cache(fetch_cached(&url, Duration::ZERO, None, &cache))).await.unwrap();
        let result = result.unwrap();
        assert_eq!(result.text, "cached nodes");
        assert_eq!(result.from, "startup cache");
        assert_eq!(result.metadata.total, Some(100));
        assert_eq!(result.metadata.last_fetch, Some(1));
        assert!(result.last_error.is_none(), "An old cache is not a failed update");
        assert!(refresh);
        assert!(!server.is_finished());
        let fresh = fetch_cached(&url, Duration::ZERO, None, &cache).await.unwrap();
        assert_eq!(fresh.text, "new nodes");
        assert_eq!(fresh.metadata.total, Some(200));
        assert_eq!(server.await.unwrap().len(), 1, "Only the refresh may contact the server");
        std::fs::remove_file(cache).unwrap();
        std::fs::remove_file(sidecar).unwrap();
    }

    #[tokio::test]
    async fn startup_downloads_missing_cache_but_does_not_refresh_fresh_cache_again() {
        let (url, server) = mock_http(vec![response("200 OK", "", b"first nodes")]).await;
        let cache = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-startup-miss-{}.txt", rand::random::<u64>())));
        let (result, refresh) = with_startup_cache(fetch_cached(&url, Duration::from_secs(3600), None, &cache)).await;
        assert_eq!(result.unwrap().text, "first nodes");
        assert!(!refresh);
        server.await.unwrap();
        let (result, refresh) = with_startup_cache(fetch_cached(&url, Duration::from_secs(3600), None, &cache)).await;
        assert_eq!(result.unwrap().from, "cache");
        assert!(!refresh);
        std::fs::remove_file(cache.with_extension("meta.json")).unwrap();
        std::fs::remove_file(cache).unwrap();
    }

    #[tokio::test]
    async fn startup_reuses_only_valid_binary_cache() {
        let bytes = crate::geosite::tests::fixture();
        let (url, server) = mock_http(vec![response("200 OK", "", &bytes)]).await;
        let cache = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-startup-binary-{}.dat", rand::random::<u64>())));
        std::fs::write(&cache, &bytes).unwrap();
        let parse = |b: &[u8]| crate::geosite::parse(b, "category-ads-all");
        let (result, refresh) = with_startup_cache(fetch_binary_cached(&url, Duration::ZERO, &cache, None, parse)).await;
        assert_eq!(result.unwrap().len(), 4);
        assert!(refresh);
        assert!(!server.is_finished());
        std::fs::write(&cache, b"corrupt database").unwrap();
        let (result, refresh) = with_startup_cache(fetch_binary_cached(&url, Duration::ZERO, &cache, None, parse)).await;
        assert_eq!(result.unwrap().len(), 4);
        assert!(!refresh, "A corrupt cache must be replaced through the normal download path");
        server.await.unwrap();
        assert_eq!(std::fs::read(&cache).unwrap(), bytes);
        std::fs::remove_file(cache).unwrap();
    }

    #[tokio::test]
    async fn cached_download_does_not_multiply_the_retry_limit() {
        let truncated = response("200 OK", "Content-Length: 100\r\n", b"partial");
        let (url, server) = mock_http(vec![truncated.clone(), truncated.clone(), truncated, response("200 OK", "", b"fourth")]).await;
        let cache = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-retry-{}.txt", rand::random::<u64>())));
        let result = fetch_cached(&url, Duration::ZERO, None, &cache).await;
        server.abort();
        let _ = server.await;
        let _ = std::fs::remove_file(cache);
        assert!(result.is_err(), "the cache layer must not start another set of retries");
    }

    #[test]
    fn compressed_bodies_decode_offline() {
        let original = "HK = trojan, h, 443, password=p\n禁止访问".as_bytes();
        let mut gzip = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
        gzip.write_all(original).unwrap();
        let gzip = gzip.finish().unwrap();
        assert_eq!(decode_body(gzip, Some("gzip")).unwrap(), original);
        let mut zlib = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::default());
        zlib.write_all(original).unwrap();
        assert_eq!(decode_body(zlib.finish().unwrap(), Some("deflate")).unwrap(), original);
        let mut raw = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::default());
        raw.write_all(original).unwrap();
        assert_eq!(decode_body(raw.finish().unwrap(), Some("deflate")).unwrap(), original);
        assert!(decode_body(b"truncated".to_vec(), Some("gzip")).is_err());
    }

    #[tokio::test]
    async fn binary_database_cache_preserves_bytes_and_rejects_invalid_updates() {
        let bytes = crate::geosite::tests::fixture();
        let replies = vec![response("200 OK", "", &bytes), response("200 OK", "", b"<html>not a database</html>")];
        let (url, server) = mock_http(replies).await;
        let cache = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-geosite-{}.dat", rand::random::<u64>())));
        let parse = |b: &[u8]| crate::geosite::parse(b, "category-ads-all");
        assert_eq!(fetch_binary_cached(&url, Duration::ZERO, &cache, None, parse).await.unwrap().len(), 4);
        assert_eq!(std::fs::read(&cache).unwrap(), bytes);
        // A fresh category view is read without a second network request.
        let (fresh, failed) = with_refresh_status(fetch_binary_cached(&url, Duration::from_secs(3600), &cache, None, parse)).await;
        assert_eq!(fresh.unwrap().len(), 4);
        assert!(!failed);
        // HTTP 200 with corrupt data must leave the previous valid cache intact.
        let (fallback, failed) = with_refresh_status(fetch_binary_cached(&url, Duration::ZERO, &cache, None, parse)).await;
        assert_eq!(fallback.unwrap().len(), 4);
        assert!(failed, "A valid stale fallback must still schedule a deferred retry");
        assert_eq!(std::fs::read(&cache).unwrap(), bytes);
        server.await.unwrap();
        // Offline refresh still uses the valid database, including non-UTF-8 fields.
        assert_eq!(fetch_binary_cached(&url, Duration::ZERO, &cache, None, parse).await.unwrap().len(), 4);
        std::fs::remove_file(cache).unwrap();
    }

    #[tokio::test]
    async fn geosite_loads_relative_binary_file_and_retains_live_data_on_error() {
        let root = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-geosite-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&root).unwrap();
        let path = root.join("fixture.dat");
        std::fs::write(&path, crate::geosite::tests::fixture()).unwrap();
        let set = RuleSet::geosite("category-ads-all", "fixture.dat");
        assert_eq!(load(&set, &root, Duration::ZERO).await.unwrap(), 4);
        assert!(set.data.read().match_domain("sub.ads.example"));
        std::fs::write(&path, b"bad database").unwrap();
        assert!(load(&set, &root, Duration::ZERO).await.is_err());
        assert!(set.data.read().match_domain("sub.ads.example"));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn external_lists_report_unloadable_nested_geosite_rules() {
        let (data, skipped) = SetData::parse("GEOSITE,ads\nNOT,((GEOSITE,ads))\nDOMAIN,ads.example", SetKind::Rules);
        assert_eq!(skipped, 2);
        assert_eq!(data.len(), 1);
        assert!(data.match_domain("ads.example"));
    }

    #[tokio::test]
    async fn http_redirects_gzip_chunked_and_default_agent() {
        let mut gzip = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
        gzip.write_all("HK = trojan, localhost, 443, password=p\n".as_bytes()).unwrap();
        let gzip = gzip.finish().unwrap();
        let mut chunked = Vec::new();
        for chunk in gzip.chunks(7) {
            chunked.extend_from_slice(format!("{:x};extension=yes\r\n", chunk.len()).as_bytes());
            chunked.extend_from_slice(chunk);
            chunked.extend_from_slice(b"\r\n");
        }
        chunked.extend_from_slice(b"0\r\nX-Trailer: yes\r\n\r\n");
        let (destination, final_server) = mock_http(vec![response("200 OK", "Transfer-Encoding: chunked\r\nContent-Encoding: gzip\r\nSubscription-Userinfo: upload=1; download=2; total=3; expire=4\r\nProfile-Update-Interval: 12\r\n", &chunked)]).await;
        let (origin, redirects) = mock_http(vec![
            response("302 Found", "Location: ../next?token=1\r\n", b""),
            response("307 Temporary Redirect", &format!("Location: {destination}/final\r\n"), b""),
        ]).await;
        let result = http_get(&format!("{origin}/dir/start"), None).await.unwrap();
        assert!(result.text.starts_with("HK = trojan"));
        assert_eq!(result.metadata.total, Some(3));
        assert_eq!(result.metadata.update_interval_hours, Some(12));
        assert!(result.metadata.last_fetch.is_some());
        let requests = redirects.await.unwrap();
        assert!(requests[0].starts_with("GET /dir/start HTTP/1.1"));
        assert!(requests[1].starts_with("GET /next?token=1 HTTP/1.1"));
        for request in requests.into_iter().chain(final_server.await.unwrap()) {
            assert!(request.contains(&format!("User-Agent: {DEFAULT_USER_AGENT}\r\n")));
            assert!(request.contains("Accept-Encoding: gzip\r\n"));
        }
    }

    #[tokio::test]
    async fn http_complete_bodies_do_not_wait_for_connection_close() {
        for chunked in [false, true] {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let url = format!("http://{}", listener.local_addr().unwrap());
            let (release, keep_open) = tokio::sync::oneshot::channel::<()>();
            let server = tokio::spawn(async move {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut request = Vec::new();
                while !request.ends_with(b"\r\n\r\n") { request.push(socket.read_u8().await.unwrap()); }
                let response = if chunked {
                    b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5;ext=yes\r\nhello\r\n0\r\nX-Trailer: done\r\n\r\n".as_slice()
                } else {
                    b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello".as_slice()
                };
                for fragment in response.chunks(7) { socket.write_all(fragment).await.unwrap(); }
                let _ = keep_open.await;
            });
            let result = tokio::time::timeout(Duration::from_secs(1), http_get(&url, None)).await;
            let _ = release.send(());
            server.await.unwrap();
            assert_eq!(result.expect("complete HTTP body must not wait for EOF").unwrap().text, "hello");
        }
    }

    #[tokio::test]
    async fn http_rejects_truncated_or_oversized_bodies() {
        for (headers, body) in [
            ("Content-Length: 5\r\n".to_string(), b"hi".as_slice()),
            ("Transfer-Encoding: chunked\r\n".to_string(), b"5\r\nhi".as_slice()),
            (format!("Content-Length: {}\r\n", MAX_BODY + 1), b"".as_slice()),
            ("Transfer-Encoding: chunked\r\n".to_string(), b"ffffffffffffffff\r\n".as_slice()),
        ] {
            let (url, server) = mock_http(vec![response("200 OK", &headers, body)]).await;
            assert!(http_get(&url, None).await.is_err());
            server.await.unwrap();
        }
    }

    #[tokio::test]
    async fn http_deflate_custom_agent_and_2xx() {
        for raw in [false, true] {
            let body = if raw {
                let mut encoder = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::default());
                encoder.write_all(b"nodes").unwrap();
                encoder.finish().unwrap()
            } else {
                let mut encoder = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::default());
                encoder.write_all(b"nodes").unwrap();
                encoder.finish().unwrap()
            };
            let (url, server) = mock_http(vec![response("201 Created", &format!("Content-Encoding: deflate\r\nContent-Length: {}\r\n", body.len()), &body)]).await;
            assert_eq!(http_get(&url, Some("Other/5.0")).await.unwrap().text, "nodes");
            assert!(server.await.unwrap()[0].contains("User-Agent: Other/5.0\r\n"));
        }
    }

    #[tokio::test]
    async fn http_errors_include_status_and_bounded_lossy_body() {
        let mut body = "禁止访问".as_bytes().to_vec();
        body.push(0xff);
        body.extend_from_slice(&[b'x'; 300]);
        let (url, server) = mock_http(vec![response("403 Forbidden", "", &body)]).await;
        let error = http_get(&url, None).await.err().unwrap().to_string();
        assert!(error.starts_with("HTTP 403: 禁止访问�"));
        assert!(error.len() < 230);
        server.await.unwrap();
    }

    #[tokio::test]
    async fn http_redirect_limit_allows_five_hops() {
        let redirect = response("302 Found", "Location: /again\r\n", b"");
        let mut responses = vec![redirect.clone(); 5];
        responses.push(response("200 OK", "", b"ok"));
        let (url, server) = mock_http(responses).await;
        assert_eq!(http_get(&url, None).await.unwrap().text, "ok");
        assert_eq!(server.await.unwrap().len(), 6);
        let (url, server) = mock_http(vec![redirect; 6]).await;
        assert!(http_get(&url, None).await.err().unwrap().to_string().contains("too many redirects"));
        server.await.unwrap();
    }

    #[tokio::test]
    async fn cached_metadata_survives_reload_and_stale_fallback() {
        let (url, server) = mock_http(vec![
            response("200 OK", "Subscription-Userinfo: download=8; total=100\r\nProfile-Update-Interval: 6\r\n", b"nodes"),
            response("403 Forbidden", "", "禁止访问".as_bytes()),
        ]).await;
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-sub-cache-{}-{}", std::process::id(), url.rsplit(':').next().unwrap())));
        let cache = dir.join("body.txt");
        let first = fetch_cached(&url, Duration::ZERO, None, &cache).await.unwrap();
        let cached = fetch_cached(&url, Duration::from_secs(3600), None, &cache).await.unwrap();
        assert_eq!(cached.from, "cache");
        assert_eq!(cached.metadata, first.metadata);
        let stale = fetch_cached(&url, Duration::ZERO, None, &cache).await.unwrap();
        assert_eq!(stale.from, "stale cache");
        assert_eq!(stale.text, "nodes");
        assert_eq!(stale.metadata, first.metadata);
        assert!(stale.last_error.unwrap().raw.contains("HTTP 403: 禁止访问"));
        server.await.unwrap();
        std::fs::remove_dir_all(dir).unwrap();
        assert_ne!(cache_path(&url, None), cache_path(&url, Some("custom")));
    }

    #[tokio::test]
    async fn a_download_the_network_kept_from_running_keeps_the_cache_without_counting_as_a_failure() {
        let (url, server) = mock_http(vec![response("200 OK", "", b"nodes")]).await;
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-net-wait-{}-{}", std::process::id(), url.rsplit(':').next().unwrap())));
        let cache = dir.join("body.txt");
        fetch_cached(&url, Duration::ZERO, None, &cache).await.unwrap();
        server.await.unwrap();
        // The server is gone now; the network "has not come back".
        let (waiting, failed) = with_refresh_status(crate::netstate::with_network_down(fetch_cached(&url, Duration::ZERO, None, &cache))).await;
        let waiting = waiting.unwrap();
        assert_eq!((waiting.from, waiting.text.as_str()), ("cache", "nodes"));
        assert!(waiting.last_error.is_none(), "no failed update while the network is down");
        assert!(failed, "the download is still retried once the network works");
        // An update the user asked for says why it did not happen.
        let asked = as_requested(crate::netstate::with_network_down(fetch_cached(&url, Duration::ZERO, None, &cache))).await.unwrap();
        assert_eq!(asked.from, "stale cache");
        assert_eq!(asked.last_error.unwrap().code, Code::NetworkNotReady);
        // With the network up, the same failure is the server's.
        let stale = fetch_cached(&url, Duration::ZERO, None, &cache).await.unwrap();
        assert_eq!(stale.from, "stale cache");
        assert_ne!(stale.last_error.unwrap().code, Code::NetworkNotReady);
    }

    #[tokio::test]
    async fn a_slow_download_that_keeps_sending_is_not_a_timeout() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/slow", listener.local_addr().unwrap());
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = [0u8; 1024];
            let _ = socket.read(&mut request).await.unwrap();
            socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n").await.unwrap();
            for byte in b"slow" {
                tokio::time::sleep(Duration::from_millis(300)).await;
                socket.write_all(&[*byte]).await.unwrap();
            }
        });
        let got = tokio::time::timeout(Duration::from_secs(10), http_get(&url, None)).await.unwrap().unwrap();
        assert_eq!(got.text, "slow");
        server.await.unwrap();
    }

    #[test]
    fn rule_list() {
        let text = "# comment\nDOMAIN,exact.com\nDOMAIN-SUFFIX,google.com\nDOMAIN-KEYWORD,ads\nIP-CIDR,10.0.0.0/8,no-resolve\nUSER-AGENT,foo*\n";
        let (d, skipped) = SetData::parse(text, SetKind::Rules);
        assert_eq!((d.len(), skipped), (4, 1));
        assert!(d.match_domain("exact.com") && !d.match_domain("a.exact.com"));
        assert!(d.match_domain("google.com") && d.match_domain("mail.google.com") && !d.match_domain("notgoogle.com"));
        assert!(d.match_domain("x.ads.net"));
        // A line's own no-resolve keeps it a matcher (see `a_cidr_line_keeps_its_own_no_resolve`);
        // the router checks those next to the fast range list.
        assert!(matches!(d.others()[0], Matcher::IpCidr { no_resolve: true, .. }));
        let (plain, _) = SetData::parse("IP-CIDR,10.0.0.0/8\n", SetKind::Rules);
        assert!(plain.match_ip("10.2.3.4".parse().unwrap()) && !plain.match_ip("11.0.0.1".parse().unwrap()));
    }

    #[tokio::test]
    async fn file_url_rule_set_uses_shared_fetcher() {
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/local-check/rules.list");
        let source = url::Url::from_file_path(path).unwrap();
        let set = RuleSet::new(source.as_str(), SetKind::Rules);
        assert!(load(&set, Path::new("/unused"), Duration::ZERO).await.unwrap() > 0);
        assert!(set.data.read().match_domain("set.test"));
        assert!(fetch("file://remote.example/rules.list", Path::new("."), Duration::ZERO, None).await.is_err());
    }

    #[tokio::test]
    async fn a_reload_that_cannot_read_a_set_keeps_the_running_entries() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-keep-set-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&*dir).unwrap();
        let file = dir.join("private.list");
        std::fs::write(&file, "DOMAIN-SUFFIX,private.test\n").unwrap();
        let source = url::Url::from_file_path(&file).unwrap();
        let running = RuleSet::new(source.as_str(), SetKind::Rules);
        load(&running, &dir, Duration::ZERO).await.unwrap();
        std::fs::remove_file(&file).unwrap();
        let rebuilt = RuleSet::new(source.as_str(), SetKind::Rules);
        assert!(load(&rebuilt, &dir, Duration::ZERO).await.is_err());
        assert!(!rebuilt.data.read().match_domain("a.private.test"));
        assert!(rebuilt.keep_previous_on_failure(std::slice::from_ref(&running)));
        assert!(rebuilt.data.read().match_domain("a.private.test"), "matches what the running set had");
        assert!(rebuilt.status.lock().error.is_some(), "the failure is still reported");
        // A different source is never borrowed from.
        let other = RuleSet::new("file:///elsewhere.list", SetKind::Rules);
        other.record(&Err(anyhow!("missing")));
        assert!(!other.keep_previous_on_failure(&[running]));
    }

    #[test]
    fn a_cidr_line_keeps_its_own_no_resolve() {
        let (d, skipped) = SetData::parse("IP-CIDR,0.0.0.0/0,no-resolve\nIP-CIDR,10.0.0.0/8\n", SetKind::Rules);
        assert_eq!((d.len(), skipped), (2, 0));
        assert_eq!(d.cidr.len(), 1, "the plain line stays in the fast list");
        assert!(matches!(d.others()[0], Matcher::IpCidr { no_resolve: true, .. }));
    }

    #[test]
    fn extended_types_in_rule_list() {
        let text = "PROCESS-NAME,curl\nDST-PORT,22\nAND,((DOMAIN,a.com),(PROTOCOL,UDP))\nURL-REGEX,^http://x\nBOGUS,1\n";
        let (d, skipped) = SetData::parse(text, SetKind::Rules);
        assert_eq!((d.len(), skipped), (4, 1));
        assert!(matches!(d.others()[0], Matcher::ProcessName(ref n) if n == "curl"));
        assert!(matches!(d.others()[2], Matcher::And(_)));
    }

    #[test]
    fn domain_list_and_yaml_payload() {
        let (d, _) = SetData::parse("apple.com\n.icloud.com\n", SetKind::Domains);
        assert!(d.match_domain("apple.com") && !d.match_domain("www.apple.com"));
        assert!(d.match_domain("icloud.com") && d.match_domain("p1.icloud.com"));
        let (d, _) = SetData::parse("payload:\n  - '+.github.com'\n  - 'raw.example.org'\n", SetKind::Domains);
        assert!(d.match_domain("api.github.com") && d.match_domain("raw.example.org"));
    }

}
