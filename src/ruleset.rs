//! External rule lists: `RULE-SET` (text rule lines without policy) and `DOMAIN-SET`
//! (one domain per line, `.example.com` meaning the domain and its subdomains).
//! Lists are loaded from a file or URL, cached on disk and refreshed periodically.

use parking_lot::RwLock;
use std::collections::HashSet;
use std::io::Read;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime};

mod builtin;
pub(crate) mod inline;

use crate::problem::{Cause, Code, Failure, ResultExt};
use anyhow::{anyhow, bail, ensure, Context, Result};
use http_body_util::BodyExt;
use hyper::body::Body;
use log::{info, warn};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::proxy::trojan::tls_client_alpn;
use crate::rule::{Cidr, Matcher};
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
    if REQUESTED.try_with(|_| ()).is_ok() || !crate::netstate::is_network(error) {
        return false;
    }
    let _ = NETWORK_DEFERRED.try_with(|deferred| deferred.set(true));
    true
}

fn note_stale(error: &anyhow::Error) {
    let _ = STALE_ERROR.try_with(|stale| *stale.borrow_mut() = Some(Failure::of(error)));
}

/// Runs a reload as the scheduled update of remote resources.
pub(crate) async fn as_scheduled_refresh<T>(future: impl std::future::Future<Output = T>) -> T {
    SCHEDULED_REFRESH.scope((), future).await
}

fn scheduled_refresh() -> bool {
    SCHEDULED_REFRESH.try_with(|_| ()).is_ok()
}

pub(crate) async fn with_refresh_status<T>(future: impl std::future::Future<Output = T>) -> (T, bool) {
    REFRESH_FAILED
        .scope(std::cell::Cell::new(false), async {
            let result = future.await;
            (result, REFRESH_FAILED.with(|failed| failed.get()))
        })
        .await
}

fn refresh_failed() {
    let _ = REFRESH_FAILED.try_with(|failed| failed.set(true));
}

pub(crate) async fn with_startup_cache<T>(future: impl std::future::Future<Output = T>) -> (T, bool) {
    STARTUP_DEADLINE
        .scope(tokio::time::Instant::now() + Duration::from_secs(15), async {
            STARTUP_CACHE
                .scope(std::cell::Cell::new(false), async {
                    let result = future.await;
                    (result, STARTUP_CACHE.with(|used| used.get()))
                })
                .await
        })
        .await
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
            tokio::time::timeout_at(deadline, future)
                .await
                .context("startup download budget exhausted; refresh deferred until readiness")
                .and_then(|result| result)
        }
    } else {
        return future.await;
    };
    if result.is_err() {
        let _ = STARTUP_CACHE.try_with(|used| used.set(true));
    }
    result
}

fn startup_cache_enabled() -> bool {
    STARTUP_CACHE.try_with(|_| ()).is_ok()
}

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
    /// Lines of the list that are not used: a type Sluice does not support, or not a rule.
    pub(crate) skipped: usize,
}

/// A list's line without the note after it (`example.com # ads`): a space, then `#`, `;` or `//`,
/// outside quotes. Lists name no nodes or groups, so ` #` is never part of a name here.
fn without_note(line: &str) -> &str {
    let mut quoted = false;
    let mut spaced = false;
    for (at, c) in line.char_indices() {
        if c == '"' {
            quoted = !quoted;
        } else if spaced && !quoted && (matches!(c, '#' | ';') || line[at..].starts_with("//")) {
            return line[..at].trim_end();
        }
        spaced = c.is_whitespace();
    }
    line
}

/// A YAML list writes each entry in quotes.
fn unwrapped(line: &str) -> &str {
    ['\'', '"'].iter().find_map(|quote| line.strip_prefix(*quote)?.strip_suffix(*quote)).unwrap_or(line)
}

impl SetData {
    pub fn parse(text: &str, kind: SetKind) -> (Self, usize) {
        let mut d = SetData::default();
        let mut skipped = 0;
        for raw in text.lines() {
            // Also accepts YAML `payload:` lists: `  - '+.example.com'` / `- DOMAIN,a.com`.
            let line = unwrapped(without_note(raw.trim()).trim_start_matches("- ").trim());
            if line.is_empty() || line.starts_with(['#', ';']) || line.starts_with("//") || line == "payload:" {
                continue;
            }
            let ok = match kind {
                SetKind::Domains => {
                    if line.contains(['<', '>', '/', ',']) || line.chars().any(char::is_whitespace) {
                        false
                    } else {
                        match line.strip_prefix("+.").or_else(|| line.strip_prefix('.')) {
                            Some(s) => d.suffix.insert(s.to_ascii_lowercase()),
                            None => d.exact.insert(line.to_ascii_lowercase()),
                        };
                        true
                    }
                }
                SetKind::Rules => d.add_rule(line),
                SetKind::IpCidrs => match Cidr::parse_or_host(line) {
                    Ok(cidr) => {
                        d.cidr.push(cidr);
                        true
                    }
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
            "IP-CIDR" | "IP-CIDR6" if !parts[2..].iter().any(|o| o.trim().eq_ignore_ascii_case("no-resolve")) => match Cidr::parse_or_host(&value) {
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
        self.exact.len()
            + self.suffix.len()
            + self.below.len()
            + self.keyword.len()
            + self.regex.len()
            + self.cidr.len()
            + self.others.len()
            + self.raw_suffix.len()
            + self.ip_ranges.len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    pub fn others(&self) -> Arc<Vec<Matcher>> {
        self.others.clone()
    }

    pub fn has_ip_rules(&self) -> bool {
        !self.cidr.is_empty() || !self.ip_ranges.is_empty()
    }

    pub fn match_domain(&self, domain: &str) -> bool {
        if self.exact.contains(domain)
            || self.raw_suffix.iter().any(|s| domain.ends_with(s))
            || self.keyword.iter().any(|k| domain.contains(k.as_str()))
            || self.regex.iter().any(|re| re.is_match(domain))
        {
            return true;
        }
        let mut rest = domain;
        let mut strictly_below = false;
        loop {
            if self.suffix.contains(rest) || (strictly_below && self.below.contains(rest)) {
                return true;
            }
            match rest.split_once('.') {
                Some((_, tail)) => {
                    rest = tail;
                    strictly_below = true;
                }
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
    /// The digest of what a `[Ruleset <name>]` section holds: its rules are here already, nothing
    /// is loaded.
    pub(crate) inline: Option<[u8; 32]>,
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
        } else {
            (source, None)
        };
        let (download_via, geoip_tag) = if kind == SetKind::GeoIpDat { (None, option) } else { (option, None) };
        Arc::new(RuleSet {
            source: source.to_string(),
            kind,
            geosite_tag: None,
            download_via,
            geoip_tag,
            inline: None,
            data: RwLock::new(SetData::default()),
            hits: Default::default(),
            status: Default::default(),
        })
    }

    pub fn geosite(tag: &str, source: &str) -> Arc<Self> {
        Arc::new(RuleSet {
            source: source.into(),
            kind: SetKind::Domains,
            geosite_tag: Some(tag.into()),
            download_via: None,
            geoip_tag: None,
            inline: None,
            data: RwLock::new(SetData::default()),
            hits: Default::default(),
            status: Default::default(),
        })
    }

    fn with_inline(name: &str, inline: Option<[u8; 32]>) -> Arc<Self> {
        Arc::new(RuleSet {
            source: name.into(),
            kind: SetKind::Rules,
            geosite_tag: None,
            download_via: None,
            geoip_tag: None,
            inline,
            data: RwLock::new(SetData::default()),
            hits: Default::default(),
            status: Default::default(),
        })
    }

    /// Runs `change` on each rule of an inline set that is kept as a matcher.
    pub(crate) fn change_inline(&self, mut change: impl FnMut(&mut Matcher)) {
        if self.inline.is_some() {
            Arc::make_mut(&mut self.data.write().others).iter_mut().for_each(&mut change);
        }
    }

    pub fn hit(&self) {
        self.hits.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    }

    /// Same source, type and options: the set a reload rebuilt from the same rule.
    fn same_source(&self, other: &RuleSet) -> bool {
        self.source == other.source
            && self.kind == other.kind
            && self.geosite_tag == other.geosite_tag
            && self.geoip_tag == other.geoip_tag
            && self.download_via == other.download_via
            && self.inline == other.inline
    }

    /// After a reload, each set takes the hits of the running router's copy of the same
    /// source, paired in order (each rule keeps its own copy), so the counts on the "规则集"
    /// page survive saving the profile or a subscription update. A copy whose rule is gone
    /// takes its hits with it.
    pub(crate) fn carry_hits(new: &[Arc<RuleSet>], old: &[Arc<RuleSet>]) {
        let mut taken = vec![false; old.len()];
        // A set the running router already holds (the same `Arc`) keeps its own count.
        for (i, previous) in old.iter().enumerate() {
            taken[i] = new.iter().any(|set| Arc::ptr_eq(set, previous));
        }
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
        if self.data.read().loaded {
            return false;
        }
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
                    entries: *entries,
                    from: Some(from.clone()),
                    error: None,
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
        *self.data.write() = SetData { loaded: true, skipped, ..data };
        let note = if skipped > 0 { format!(" ({skipped} unsupported lines skipped)") } else { String::new() };
        info!("rule set {}: {n} entries from {from}{note}", self.source);
        n
    }
}

/// Whether a source is a file here, rather than an address or something that comes with Sluice.
pub(crate) fn is_file(source: &str) -> bool {
    source.starts_with("file://") || !(source.contains("://") || source.starts_with("sluice:"))
}

/// Whether `RULE-SET,<name>` is a list that comes with Sluice.
pub(crate) fn is_builtin(name: &str) -> bool {
    builtin::list(name).is_some()
}

fn cache_dir() -> PathBuf {
    crate::resource_cache::directory()
}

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

fn age(path: &Path) -> Option<Duration> {
    crate::resource_cache::age(path)
}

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
    if let Ok(base) = TEST_TEMPLATES.try_with(|t| t.0.clone()) {
        return base;
    }
    std::env::var("SLUICE_TEMPLATE_BASE").unwrap_or_else(|_| "https://sluice.top/downloads/templates".into())
}

fn template_key() -> String {
    #[cfg(test)]
    if let Ok(key) = TEST_TEMPLATES.try_with(|t| t.1.clone()) {
        return key;
    }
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
    template_header(text, "renames")
        .into_iter()
        .flat_map(|v| v.split(','))
        .filter_map(|pair| {
            let (old, new) = pair.split_once('=')?;
            let (old, new) = (old.trim(), new.trim());
            (!old.is_empty() && !new.is_empty() && old != new).then(|| (old.to_string(), new.to_string()))
        })
        .collect()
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
    ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, &key)
        .verify(text.as_bytes(), &signature)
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
        if id.len() >= 16 && id.bytes().all(|b| b.is_ascii_hexdigit()) {
            return id.to_string();
        }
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
    let floor = template_version(builtin)
        .max(crate::resource_cache::read(&accepted_version_path).ok().and_then(|b| String::from_utf8(b).ok()).and_then(|v| v.trim().parse().ok()).unwrap_or(0));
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
            })
            .await?
            .text;
            let result = fetch_cached_validated(&url, max_age, None, &cache_path(&url, None), |text| admits(text, &signature)).await?;
            let _ = crate::resource_cache::write(&accepted_path, signature.as_bytes());
            let _ = crate::resource_cache::write(&accepted_version_path, template_version(&result.text).to_string().as_bytes());
            anyhow::Ok(result)
        };
        match remote.await {
            Ok(result) => return Ok(FetchResult { from: "signed", ..result }),
            Err(e) => {
                let previous = crate::resource_cache::read(&accepted_path).ok().and_then(|sig| String::from_utf8(sig).ok()).and_then(|signature| {
                    crate::resource_cache::candidates(&cache_path(&url, None))
                        .iter()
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

pub async fn fetch_validated(
    source: &str,
    base: &Path,
    max_age: Duration,
    user_agent: Option<&str>,
    validate: impl Fn(&str) -> Result<()>,
) -> Result<FetchResult> {
    if source.starts_with("sluice:") {
        return template(source, max_age, &validate).await;
    }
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
    if parts.len() < 4 || parts[0] != "Users" {
        return None;
    }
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

async fn fetch_cached_validated(
    source: &str,
    max_age: Duration,
    user_agent: Option<&str>,
    cache: &Path,
    validate: impl Fn(&str) -> Result<()>,
) -> Result<FetchResult> {
    let cached = crate::resource_cache::candidates(cache).into_iter().find_map(|path| {
        let bytes = crate::resource_cache::read(&path).ok()?;
        let text = String::from_utf8(bytes).ok()?;
        validate(&text).ok()?;
        let metadata =
            crate::resource_cache::read(&path.with_extension("meta.json")).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
        let fresh = age(&path).is_some_and(|age| age < max_age);
        if path != cache || crate::resource_cache::needs_owner_repair(&path) {
            let modified = std::fs::metadata(&path).ok().and_then(|meta| meta.modified().ok());
            let _ = crate::resource_cache::write_dated(cache, text.as_bytes(), modified);
            if let Ok(bytes) = serde_json::to_vec(&metadata) {
                let _ = crate::resource_cache::write_dated(&cache.with_extension("meta.json"), &bytes, modified);
            }
        }
        Some((FetchResult { text, from: "cache", metadata, last_error: None }, fresh))
    });
    if cached.as_ref().is_some_and(|(_, fresh)| *fresh || startup_cache_enabled()) {
        let (mut result, fresh) = cached.unwrap();
        if !fresh {
            used_startup_cache(source);
            result.from = "startup cache";
        }
        return Ok(result);
    }
    let downloaded = startup_download(async {
        let result = http_get(source, user_agent).await?;
        validate(&result.text).cause(Code::FetchInvalid, "downloaded resource is invalid")?;
        Ok::<_, anyhow::Error>(result)
    })
    .await;
    if downloaded.is_err() {
        refresh_failed();
    }
    match downloaded {
        Ok(result) => {
            let save = || -> Result<()> {
                write_cache(cache, result.text.as_bytes())?;
                write_cache(&cache.with_extension("meta.json"), &serde_json::to_vec(&result.metadata)?)?;
                Ok(())
            };
            if let Err(e) = save() {
                warn!("{source}: cannot write cache: {e:#}");
            }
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
    if std::fs::metadata(path)?.len() > MAX_BODY as u64 {
        bail!("geosite database too large");
    }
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
            })
            .await?
            .text;
            let accepted = crate::resource_cache::read(&accepted_path).ok().and_then(|b| String::from_utf8(b).ok());
            let public = engine.decode(key.trim()).map_err(|_| anyhow!("invalid template key"))?;
            // The cached body may still be the previous release, verified by the signature it came with.
            let verifies = |bytes: &[u8], signature: &str| {
                engine
                    .decode(signature.trim())
                    .ok()
                    .is_some_and(|sig| ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, &public).verify(bytes, &sig).is_ok())
            };
            // Set when the copy in use is the one the current signature belongs to.
            let current = std::sync::atomic::AtomicBool::new(false);
            let data = fetch_binary_cached(&url, max_age, &cache_path(&url, None).with_extension("dat"), None, |bytes| {
                let now = verifies(bytes, &signature);
                ensure!(now || accepted.as_deref().is_some_and(|a| verifies(bytes, a)), "GeoSite database signature does not match");
                let data = parse(bytes)?;
                current.store(now, std::sync::atomic::Ordering::Relaxed);
                Ok(data)
            })
            .await?;
            if current.load(std::sync::atomic::Ordering::Relaxed) {
                let _ = crate::resource_cache::write(&accepted_path, signature.as_bytes());
            }
            anyhow::Ok(data)
        };
        match signed.await {
            Ok(data) => {
                *UNAVAILABLE.lock() = None;
                return Ok(data);
            }
            Err(e) => {
                *UNAVAILABLE.lock() = Some(std::time::Instant::now());
                warn!("Sluice GeoSite database unavailable ({e:#}); using {}", crate::geosite::DEFAULT_DATABASE);
            }
        }
    }
    fetch_binary_cached(crate::geosite::DEFAULT_DATABASE, max_age, &cache_path(crate::geosite::DEFAULT_DATABASE, None).with_extension("dat"), None, parse).await
}

async fn fetch_binary<T>(source: &str, base: &Path, max_age: Duration, via: DownloadVia<'_>, parse: impl Fn(&[u8]) -> Result<T>) -> Result<T> {
    if source == SLUICE_GEOSITE {
        return sluice_geosite(max_age, parse).await;
    }
    if !(source.starts_with("http://") || source.starts_with("https://")) {
        let path = if source.starts_with("file://") {
            url::Url::parse(source)?.to_file_path().map_err(|_| anyhow!("invalid local file URL"))?
        } else {
            base.join(source)
        };
        return parse(&read_binary(&path).with_context(|| format!("read {}", path.display()))?);
    }
    fetch_binary_cached(source, max_age, &cache_path(source, None).with_extension("dat"), via, parse).await
}

pub async fn fetch_bytes(source: &str, base: &Path, max_age: Duration, max_size: usize) -> Result<Vec<u8>> {
    fetch_binary(source, base, max_age, None, |bytes| {
        if bytes.len() > max_size {
            bail!("resource exceeds size limit ({max_size} bytes)");
        }
        Ok(bytes.to_vec())
    })
    .await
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
        if !fresh {
            used_startup_cache(source);
        }
        return Ok(data);
    }
    let downloaded = startup_download(async {
        let result = http_get_bytes(source, None, via).await?;
        let data = parse(&result.bytes)?;
        Ok::<_, anyhow::Error>((result.bytes, data))
    })
    .await;
    if downloaded.is_err() {
        refresh_failed();
    }
    match downloaded {
        Ok((bytes, data)) => {
            if let Err(e) = write_cache(cache, &bytes) {
                warn!("{source}: cannot write binary cache: {e:#}");
            }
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
        (Ok(_), Some(stale)) => {
            Err(anyhow::Error::new(Cause::from_failure(&stale, format!("rule set {}: download failed, kept the cached copy: {stale}", set.source))))
        }
        (outcome, _) => outcome,
    }
}

async fn load_reporting(set: &RuleSet, base: &Path, max_age: Duration, router: Option<&crate::router::Router>) -> (Result<usize>, Option<Failure>) {
    let ((outcome, stale), deferred) = NETWORK_DEFERRED
        .scope(std::cell::Cell::new(false), async {
            let result = STALE_ERROR
                .scope(std::cell::RefCell::new(None), async {
                    let outcome = load_inner(set, base, max_age, router).await;
                    (outcome, STALE_ERROR.with(|stale| stale.borrow_mut().take()))
                })
                .await;
            (result, NETWORK_DEFERRED.with(|deferred| deferred.get()))
        })
        .await;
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
    if set.inline.is_some() {
        return Ok((set.data.read().len(), "inline".into()));
    }
    if let Some(tag) = &set.geosite_tag {
        let data = fetch_binary(&set.source, base, max_age, None, |bytes| crate::geosite::parse(bytes, tag))
            .await
            .with_context(|| format!("GEOSITE {tag}: database {}", set.source))?;
        let n = data.len();
        *set.data.write() = SetData { loaded: true, ..data };
        info!("GEOSITE {tag}: {n} entries from {}", set.source);
        return Ok((n, "database".into()));
    }
    if matches!(set.kind, SetKind::SingBoxBinary | SetKind::MihomoBinary | SetKind::GeoIpDat) {
        let via = set
            .download_via
            .as_deref()
            .map(|policy| Ok::<_, anyhow::Error>((router.ok_or_else(|| anyhow!("rule set download policy {policy:?} is not ready"))?, policy)))
            .transpose()?;
        let data = fetch_binary(&set.source, base, max_age, via, |bytes| match set.kind {
            SetKind::SingBoxBinary => crate::srs::parse(bytes),
            SetKind::MihomoBinary => crate::mrs::parse(bytes),
            _ => crate::geosite::parse_geoip(bytes, set.geoip_tag.as_deref().ok_or_else(|| anyhow!("GEOIP-DAT requires a country"))?),
        })
        .await
        .with_context(|| format!("binary rule set {}", set.source))?;
        let n = data.len();
        *set.data.write() = SetData { loaded: true, ..data };
        return Ok((n, if set.is_remote() { "network or cache" } else { "file" }.into()));
    }
    if let Some(text) = builtin::list(&set.source).filter(|_| set.kind == SetKind::Rules && !base.join(&set.source).is_file()) {
        return Ok((set.install(text, "builtin"), "builtin".into()));
    }
    let result = fetch_validated(&set.source, base, max_age, None, |text| {
        let (data, skipped) = SetData::parse(text, set.kind);
        if skipped > 0 && data.is_empty() {
            bail!("rule list contains no supported entries");
        }
        Ok(())
    })
    .await
    .with_context(|| format!("rule set {}", set.source))?;
    let from = match &result.last_error {
        Some(e) => format!("{} (download failed: {e})", result.from),
        None => result.from.to_string(),
    };
    Ok((set.install(&result.text, result.from), from))
}

/// Re-downloads remote sets every `interval`.
/// Stops once the sets are dropped (their router was replaced by a reload).
pub(crate) async fn refresh_task(sets: Vec<Arc<RuleSet>>, interval: Duration, path: String) {
    refresh_loop(sets, interval, path, || async {
        crate::netstate::wait_ready().await;
        tokio::time::sleep(crate::netstate::stagger()).await;
    })
    .await;
}

pub(crate) async fn refresh_loop<F, Fut>(sets: Vec<Arc<RuleSet>>, interval: Duration, path: String, ready: F)
where
    F: Fn() -> Fut,
    Fut: std::future::Future<Output = ()>,
{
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
            if let Err(e) = crate::resource_cache::with_profile(&path, crate::resource_cache::transaction(load(s, Path::new("."), max_age))).await {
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
        if out.len() > MAX_BODY {
            bail!("decoded body too large");
        }
        Ok(out)
    }
    let mut body = body;
    for encoding in encoding.unwrap_or_default().split(',').rev().map(str::trim) {
        body = match encoding.to_ascii_lowercase().as_str() {
            "" | "identity" => body,
            "gzip" | "x-gzip" => bounded(flate2::read::MultiGzDecoder::new(body.as_slice()))?,
            "deflate" => bounded(flate2::read::ZlibDecoder::new(body.as_slice())).or_else(|_| bounded(flate2::read::DeflateDecoder::new(body.as_slice())))?,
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
    if !addr.ip().is_loopback() || addr.port() == 0 {
        bail!("download proxy must be a loopback listener");
    }
    Ok(addr)
}

async fn proxy_tunnel(proxy: std::net::SocketAddr, target: &crate::util::Target) -> Result<BoxStream> {
    let mut tcp = connect_tcp(&proxy.ip().to_string(), proxy.port()).await.context("connect local download proxy")?;
    tcp.write_all(format!("CONNECT {target} HTTP/1.1\r\nHost: {target}\r\n\r\n").as_bytes()).await?;
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        if head.len() >= 16384 {
            bail!("download proxy response headers too large");
        }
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
        return router.connect(&router.resolve(policy)?, &target).await?.ok_or_else(|| anyhow!("rule set download rejected by {policy:?}"));
    }
    let local = host.parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback()) || host.eq_ignore_ascii_case("localhost");
    if !local {
        let target = crate::util::Target::new(host, port);
        if let Some(proxy) = proxy {
            return proxy_tunnel(proxy, &target).await;
        }
        let handle = DOWNLOAD_ROUTER.read().as_ref().and_then(std::sync::Weak::upgrade);
        if let Some(handle) = handle {
            let router = handle.current();
            let decision = router.decide(&target).await?;
            return router
                .connect_decided(&decision, &target, &crate::rule::ConnInfo::default())
                .await?
                .ok_or_else(|| anyhow!("download rejected by current routing policy"));
        }
    }
    let addresses = crate::util::resolve(host, port).await.cause(Code::FetchDns, "resolve download server")?;
    if addresses.is_empty() {
        bail!(Cause::new(Code::FetchDns, "download server has no addresses"));
    }
    let addr = addresses[attempt % addresses.len()];
    Ok(Box::new(connect_tcp(&addr.ip().to_string(), port).await.context("connect download server")?))
}

fn retryable_download(error: &anyhow::Error) -> bool {
    error.chain().any(|e| {
        if let Some(e) = e.downcast_ref::<std::io::Error>() {
            return matches!(
                e.kind(),
                std::io::ErrorKind::ConnectionReset
                    | std::io::ErrorKind::ConnectionAborted
                    | std::io::ErrorKind::BrokenPipe
                    | std::io::ErrorKind::UnexpectedEof
                    | std::io::ErrorKind::TimedOut
            );
        }
        if let Some(e) = e.downcast_ref::<hyper::Error>() {
            return e.is_incomplete_message() || e.is_closed();
        }
        e.is::<tokio::time::error::Elapsed>()
    })
}

async fn http_exchange(
    url: &url::Url,
    user_agent: &str,
    attempt: usize,
    proxy: Option<std::net::SocketAddr>,
    via: DownloadVia<'_>,
) -> Result<(u16, http::HeaderMap, bytes::Bytes)> {
    let host = url.host_str().ok_or_else(|| anyhow!("URL without host"))?.trim_matches(['[', ']']);
    let port = url.port_or_known_default().ok_or_else(|| anyhow!("URL without port"))?;
    let transport = tokio::time::timeout(Duration::from_secs(8), download_transport(host, port, attempt, proxy, via))
        .await
        .cause(Code::FetchTimeout, "connect download server timed out")??;
    let stream: BoxStream = if url.scheme() == "https" {
        let (connector, sni) = tls_client_alpn(host, None, false, &[b"http/1.1"])?;
        Box::new(
            tokio::time::timeout(Duration::from_secs(6), connector.connect(sni, transport))
                .await
                .cause(Code::FetchTimeout, "TLS handshake with download server timed out")?
                .cause(Code::FetchTls, "TLS handshake with download server")?,
        )
    } else {
        transport
    };
    let path = &url[url::Position::BeforePath..url::Position::AfterQuery];
    let authority = &url[url::Position::BeforeHost..url::Position::AfterPort];
    let request = http::Request::builder()
        .uri(path)
        .header(http::header::HOST, authority)
        .header(http::header::USER_AGENT, user_agent)
        .header(http::header::ACCEPT_ENCODING, "gzip")
        .header(http::header::CONNECTION, "close")
        .body(http_body_util::Empty::<bytes::Bytes>::new())?;
    let (mut sender, connection) =
        hyper::client::conn::http1::Builder::new().title_case_headers(true).max_buf_size(65536).handshake(hyper_util::rt::TokioIo::new(stream)).await?;
    // Dropping this set closes the connection even if the peer ignores
    // Connection: close, or if the enclosing download times out.
    let mut driver = tokio::task::JoinSet::new();
    driver.spawn(connection);
    let response = tokio::time::timeout(DOWNLOAD_STALL, sender.send_request(request))
        .await
        .cause(Code::FetchTimeout, "download server did not answer")?
        .context("read HTTP response")?;
    let (parts, body) = response.into_parts();
    if body.size_hint().lower() > MAX_BODY as u64 {
        bail!("HTTP body too large");
    }
    // Hyper finishes Content-Length/chunked bodies at their protocol boundary instead of
    // waiting for a possibly delayed TCP/TLS EOF. A slow link may take long for a large
    // database; only a transfer that stops (`DOWNLOAD_STALL` without data) times out.
    let mut body = http_body_util::Limited::new(body, MAX_BODY);
    let mut bytes = Vec::new();
    while let Some(frame) = tokio::time::timeout(DOWNLOAD_STALL, body.frame()).await.cause(Code::FetchTimeout, "download stalled")? {
        let frame = frame.map_err(anyhow::Error::from_boxed).context("read HTTP body")?;
        if let Ok(data) = frame.into_data() {
            bytes.extend_from_slice(&data);
        }
    }
    Ok::<_, anyhow::Error>((parts.status.as_u16(), parts.headers, bytes::Bytes::from(bytes)))
}

async fn http_get_bytes(source: &str, user_agent: Option<&str>, via: DownloadVia<'_>) -> Result<BinaryDownload> {
    let user_agent = user_agent.unwrap_or(DEFAULT_USER_AGENT);
    http::HeaderValue::from_str(user_agent).context("bad user-agent")?;
    let proxy = download_proxy()?;
    let mut url = url::Url::parse(source)?;
    for redirects in 0..=5 {
        if !matches!(url.scheme(), "http" | "https") {
            bail!("unsupported URL scheme");
        }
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
        })
        .await
        .cause(Code::FetchTimeout, "download timed out")
        .and_then(|r| r)
        .map_err(|e| attempt_network.tag(e))?;
        let header = |name: &str| headers.get(name).and_then(|value| value.to_str().ok()).map(str::trim);
        if matches!(status, 301 | 302 | 303 | 307 | 308) {
            if redirects == 5 {
                bail!("too many redirects (limit 5)");
            }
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
mod tests;
