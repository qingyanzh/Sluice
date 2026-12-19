//! Egress guard presets: the shared list of each guarded service's apps, domains, companion
//! hosts, vendor app prefixes and address ranges that every Sluice installation follows.
//!
//! - `GET /v1/guard/presets` serves the list in the app's feed format with a revision; the
//!   app polls it every few minutes with `If-None-Match` and gets `304` while nothing changed.
//! - `POST /v1/guard/reports` takes what installations found: apps of a guarded vendor the
//!   list lacks (published at once when the bundle identifier is under one of the vendor's
//!   prefixes) and hosts a guarded app contacted outside the list (pending admin approval;
//!   three installations within 30 days is a review signal only). Reports carry a random
//!   installation id, never an account; the client address is used for rate limiting only.
//! - Admins add or retire entries with `POST /v1/admin/guard`; a retired entry is listed as
//!   retired so installations drop it, and reports never bring it back.
//! - At start the service merges `website/guard/presets.json` (the seed shipped with the
//!   site): new entries are added, entries the seed retires are retired unless an admin set them.

use axum::extract::State;
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::{Json, Router};
use rusqlite::{params, Connection, OptionalExtension};
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet};

use crate::account::{lang, ApiError, ApiResult, AppState};
use crate::admin::admin;
use crate::store::Store;

pub const KINDS: &[&str] = &["domain", "app", "companion", "prefix", "ip", "team"];
/// Reported installations that flag a host for review; not proof of independence.
pub const HOST_QUORUM: i64 = 3;
const REPORT_WINDOW: i64 = 30 * 86400;
const MAX_ITEMS: usize = 50;
const PER_IP_HOUR: usize = 30;
const PER_DEVICE_DAY: usize = 48;
/// Installations report usage once a day; a few more allow for restarts.
const PER_DEVICE_USAGE_DAY: usize = 6;

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/v1/guard/presets", get(presets))
        .route("/v1/guard/reports", post(report))
        .route("/v1/guard/usage", post(usage))
        .route("/v1/admin/guard", get(admin_list).post(admin_set))
}

// ---------- values ----------

/// A host name, never an address: the last label holds a letter, so `142.251.154.1` and the
/// fake IPs an installation's tunnel hands out (`198.18.0.46`) are not names. Addresses
/// belong to the `ip` kind, with a prefix length.
pub fn is_domain(v: &str) -> bool {
    v.len() <= 253
        && v.contains('.')
        && !v.starts_with('.')
        && !v.ends_with('.')
        && v.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'.' || b == b'-')
        && v.rsplit('.').next().is_some_and(|tld| tld.bytes().any(|b| b.is_ascii_lowercase()))
}

/// An app as a guard names it: a bundle identifier, or `npm:<package>` / `script:<name>` for a
/// tool run by an interpreter.
pub fn is_app_id(v: &str) -> bool {
    for prefix in ["npm:", "script:", "exe:"] {
        if let Some(rest) = v.strip_prefix(prefix) {
            return !rest.is_empty() && rest.len() <= 120 && rest.bytes().all(|b| b.is_ascii_alphanumeric() || b"@/._-".contains(&b));
        }
    }
    is_bundle_id(v)
}

pub fn is_bundle_id(v: &str) -> bool {
    v.len() <= 155
        && v.split('.').count() >= 2
        && !v.starts_with('.')
        && !v.ends_with('.')
        && v.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_'))
}

fn is_prefix(v: &str) -> bool {
    is_bundle_id(v.strip_suffix('.').unwrap_or(v))
}

fn is_range(v: &str) -> bool {
    let Some((addr, prefix)) = v.split_once('/') else { return false };
    let Ok(prefix) = prefix.parse::<u8>() else { return false };
    match addr.parse::<std::net::IpAddr>() {
        Ok(std::net::IpAddr::V4(_)) => (8..=32).contains(&prefix),
        Ok(std::net::IpAddr::V6(_)) => (8..=128).contains(&prefix),
        Err(_) => false,
    }
}

/// Infrastructure many services share: sign-in providers, code hosting, CDNs, crash reporting,
/// operating-system services and Sluice itself. A guarded app reaching one of them says nothing
/// about the service (ChatGPT signing in with Google, Codex reading GitHub), and guarding it
/// would send every other user of it through that service's exit. Such reports are not kept
/// or offered for review; a preset that truly owns a host there lists it explicitly.
const SHARED_HOSTS: &[&str] = &[
    "google.com",
    "googleapis.com",
    "gstatic.com",
    "googleusercontent.com",
    "gvt1.com",
    "gvt2.com",
    "googlevideo.com",
    "doubleclick.net",
    "google-analytics.com",
    "googletagmanager.com",
    "recaptcha.net",
    "github.com",
    "githubusercontent.com",
    "githubassets.com",
    "github.io",
    "apple.com",
    "icloud.com",
    "mzstatic.com",
    "apple-cloudkit.com",
    "cdn-apple.com",
    "microsoft.com",
    "microsoftonline.com",
    "live.com",
    "office.com",
    "azureedge.net",
    "msftauth.net",
    "bing.com",
    "cloudflare.com",
    "cloudflareinsights.com",
    "cloudflare-dns.com",
    "cloudfront.net",
    "amazonaws.com",
    "akamai.net",
    "akamaihd.net",
    "akamaized.net",
    "fastly.net",
    "fastly-insights.com",
    "jsdelivr.net",
    "unpkg.com",
    "auth0.com",
    "okta.com",
    "stripe.com",
    "stripe.network",
    "intercom.io",
    "intercomcdn.com",
    "sentry.io",
    "datadoghq.com",
    "segment.io",
    "segment.com",
    "mixpanel.com",
    "amplitude.com",
    "statsig.com",
    "launchdarkly.com",
    "sluice.top",
];

/// Whether `host` is under one of the shared hosts (see `SHARED_HOSTS`).
pub fn shared_host(host: &str) -> bool {
    SHARED_HOSTS.iter().any(|s| host == *s || host.ends_with(&format!(".{s}")))
}

/// Names that only mean something on the network they were seen on.
const LOCAL_SUFFIXES: &[&str] = &[".local", ".localhost", ".localdomain", ".lan", ".home", ".internal", ".arpa"];

/// Whether a reported host is something an admin can decide about: a public name that is not
/// shared infrastructure. The one test for keeping, counting and listing reports, so reports
/// already stored by older code stop being listed too.
pub fn reviewable(host: &str) -> bool {
    is_domain(host) && !shared_host(host) && !LOCAL_SUFFIXES.iter().any(|s| host.ends_with(s))
}

fn is_preset(v: &str) -> bool {
    !v.is_empty() && v.len() <= 40 && v.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

/// The value in its stored form, or None when it is not valid for the kind.
pub fn normalise(kind: &str, value: &str) -> Option<String> {
    let v = value.trim();
    let v = match kind {
        "ip" => v.to_string(),
        "team" => v.to_ascii_uppercase(),
        _ => v.to_ascii_lowercase(),
    };
    let ok = match kind {
        "domain" | "companion" => is_domain(&v),
        "app" => is_app_id(&v),
        "prefix" => is_prefix(&v),
        "ip" => is_range(&v),
        // A code-signing Team ID: ten letters and digits.
        "team" => v.len() == 10 && v.bytes().all(|b| b.is_ascii_alphanumeric()),
        _ => false,
    };
    ok.then_some(v)
}

// ---------- storage ----------

/// Guard details expire even when installations stop reporting. The account
/// service's existing sweeper calls this; writes use the same rule in their tx.
fn sweep_db(db: &Connection, now: i64) -> rusqlite::Result<()> {
    db.execute("DELETE FROM guard_reports WHERE last_seen < ?1", [now - REPORT_WINDOW])?;
    db.execute("DELETE FROM guard_usage WHERE last_seen < ?1", [now - REPORT_WINDOW])?;
    Ok(())
}

pub(crate) fn sweep(store: &Store, now: i64) -> anyhow::Result<()> {
    sweep_db(&store.db(), now)?;
    Ok(())
}

fn bump(db: &Connection, now: i64) -> rusqlite::Result<i64> {
    db.execute("UPDATE guard_revision SET revision = revision + 1, updated = ?1 WHERE id = 1", [now])?;
    db.query_row("SELECT revision FROM guard_revision WHERE id = 1", [], |r| r.get(0))
}

pub fn revision(store: &Store) -> anyhow::Result<i64> {
    Ok(store.db().query_row("SELECT revision FROM guard_revision WHERE id = 1", [], |r| r.get(0))?)
}

/// Sets one entry; true when it changed. An admin's decision is never undone by the seed or
/// by reports (`source` "admin" wins).
pub fn set_item(db: &Connection, preset: &str, kind: &str, value: &str, status: &str, source: &str, now: i64) -> rusqlite::Result<bool> {
    let current: Option<(String, String)> = db
        .query_row("SELECT status, source FROM guard_items WHERE preset = ?1 AND kind = ?2 AND value = ?3", params![preset, kind, value], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .optional()?;
    match &current {
        Some((s, src)) if s == status && !(source == "admin" && src != "admin") => return Ok(false),
        Some((_, src)) if src == "admin" && source != "admin" => return Ok(false),
        _ => {}
    }
    db.execute(
        "INSERT INTO guard_items (preset, kind, value, status, source, updated) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
         ON CONFLICT (preset, kind, value) DO UPDATE SET status = ?4, source = ?5, updated = ?6",
        params![preset, kind, value, status, source, now],
    )?;
    Ok(true)
}

/// Merges a list in the feed format (the site's `presets.json`). Returns how many entries changed.
pub fn import(store: &Store, feed: &Value, source: &str, now: i64) -> anyhow::Result<usize> {
    let presets = feed.get("presets").and_then(Value::as_object).ok_or_else(|| anyhow::anyhow!("no presets"))?;
    let mut db = store.db();
    let tx = db.transaction()?;
    let mut changed = 0;
    for (preset, body) in presets {
        if !is_preset(preset) {
            continue;
        }
        for (field, kind, status) in [
            ("domains", "domain", "active"),
            ("apps", "app", "active"),
            ("companions", "companion", "active"),
            ("app-prefixes", "prefix", "active"),
            ("ips", "ip", "active"),
            ("teams", "team", "active"),
            ("retired-teams", "team", "retired"),
            ("retired", "domain", "retired"),
            ("retired-apps", "app", "retired"),
            ("retired-ips", "ip", "retired"),
        ] {
            for value in body.get(field).and_then(Value::as_array).into_iter().flatten().filter_map(Value::as_str) {
                let Some(value) = normalise(kind, value) else { continue };
                // A retired name may have been a companion host as well.
                let kinds: &[&str] = if field == "retired" { &["domain", "companion"] } else { std::slice::from_ref(&kind) };
                for kind in kinds {
                    if status == "retired"
                        && kind == &"companion"
                        && tx
                            .query_row("SELECT 1 FROM guard_items WHERE preset = ?1 AND kind = 'companion' AND value = ?2", params![preset, value], |_| Ok(()))
                            .optional()?
                            .is_none()
                    {
                        continue;
                    }
                    if set_item(&tx, preset, kind, &value, status, source, now)? {
                        changed += 1;
                    }
                }
            }
        }
    }
    if changed > 0 {
        bump(&tx, now)?;
    }
    tx.commit()?;
    Ok(changed)
}

/// The list in the app's feed format.
pub fn feed(store: &Store) -> anyhow::Result<Value> {
    let db = store.db();
    let revision: i64 = db.query_row("SELECT revision FROM guard_revision WHERE id = 1", [], |r| r.get(0))?;
    let mut stmt = db.prepare("SELECT preset, kind, value, status FROM guard_items ORDER BY preset, kind, value")?;
    let mut presets: BTreeMap<String, BTreeMap<&'static str, Vec<String>>> = BTreeMap::new();
    let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?, r.get::<_, String>(3)?)))?;
    for row in rows {
        let (preset, kind, value, status) = row?;
        // An address once approved as a name would be followed by every installation.
        if matches!(kind.as_str(), "domain" | "companion") && !is_domain(&value) {
            continue;
        }
        let field = match (kind.as_str(), status.as_str()) {
            ("domain", "active") => "domains",
            ("app", "active") => "apps",
            ("companion", "active") => "companions",
            ("prefix", "active") => "app-prefixes",
            ("ip", "active") => "ips",
            ("team", "active") => "teams",
            ("team", "retired") => "retired-teams",
            ("domain" | "companion", "retired") => "retired",
            ("app", "retired") => "retired-apps",
            ("ip", "retired") => "retired-ips",
            _ => continue,
        };
        presets.entry(preset).or_default().entry(field).or_default().push(value);
    }
    let mut out = Map::new();
    for (preset, fields) in presets {
        let mut body = Map::new();
        body.insert("domains".into(), json!([]));
        for (field, values) in fields {
            let unique: BTreeSet<String> = values.into_iter().collect();
            body.insert(field.into(), json!(unique));
        }
        out.insert(preset, Value::Object(body));
    }
    Ok(json!({ "version": 1, "revision": revision, "presets": out }))
}

/// What one installation reported; the reply says what was published because of it.
pub fn record_reports(store: &Store, device: &str, items: &[ReportItem], now: i64) -> anyhow::Result<Vec<Value>> {
    let mut db = store.db();
    let tx = db.transaction()?;
    let mut published = Vec::new();
    for item in items {
        if !is_preset(&item.preset) {
            continue;
        }
        let active = |kind: &str| -> rusqlite::Result<Vec<String>> {
            let mut stmt = tx.prepare("SELECT value FROM guard_items WHERE preset = ?1 AND kind = ?2 AND status = 'active'")?;
            let rows = stmt.query_map(params![item.preset, kind], |r| r.get::<_, String>(0))?;
            rows.collect()
        };
        let retired = |kind: &str, value: &str| -> rusqlite::Result<bool> {
            Ok(tx
                .query_row(
                    "SELECT 1 FROM guard_items WHERE preset = ?1 AND kind = ?2 AND value = ?3 AND status = 'retired'",
                    params![item.preset, kind, value],
                    |_| Ok(()),
                )
                .optional()?
                .is_some())
        };
        match item.kind.as_str() {
            "app" => {
                let Some(app) = normalise("app", &item.value) else { continue };
                let listed = active("app")?;
                if listed.contains(&app) || retired("app", &app)? {
                    continue;
                }
                // A listed app's identifier plus another component (Claude Helper's
                // `com.anthropic.claudefordesktop.helper`) is a part inside that app. Installations
                // judge a connection by its outermost app, so it is covered already; older ones
                // reported such helpers from their running apps, and they must not be published.
                if listed.iter().any(|a| app.starts_with(&format!("{a}."))) {
                    continue;
                }
                // Only the vendor's own apps, judged by its prefixes, are published unseen.
                if active("prefix")?.iter().any(|p| app.starts_with(&format!("{}.", p.trim_end_matches('.'))))
                    && set_item(&tx, &item.preset, "app", &app, "active", "auto", now)?
                {
                    published.push(json!({ "preset": item.preset, "kind": "app", "value": app }));
                }
            }
            "host" => {
                let Some(host) = normalise("domain", &item.value) else { continue };
                if !reviewable(&host) {
                    continue;
                }
                let covered = |list: Vec<String>| list.iter().any(|s| host == *s || host.ends_with(&format!(".{s}")));
                if covered(active("domain")?) || covered(active("companion")?) || retired("companion", &host)? {
                    continue;
                }
                tx.execute(
                    "INSERT INTO guard_reports (device, preset, kind, value, first_seen, last_seen) VALUES (?1, ?2, 'host', ?3, ?4, ?4)
                     ON CONFLICT (device, preset, kind, value) DO UPDATE SET last_seen = ?4",
                    params![device, item.preset, host, now],
                )?;
                // Installation IDs are caller supplied. Only admins may publish hosts.
            }
            _ => {}
        }
    }
    if !published.is_empty() {
        bump(&tx, now)?;
    }
    sweep_db(&tx, now)?;
    tx.commit()?;
    Ok(published)
}

#[derive(Deserialize)]
pub struct UsageItem {
    pub preset: String,
    /// The guard takes over the route (`route=true`) rather than only watching.
    #[serde(default)]
    pub route: bool,
}

/// One installation's guards in use, replacing what it reported before. Rows older than the
/// report window are dropped, so counts are installations seen within the last 30 days.
pub fn record_usage(store: &Store, device: &str, presets: &[UsageItem], now: i64) -> anyhow::Result<()> {
    let mut db = store.db();
    let tx = db.transaction()?;
    tx.execute("DELETE FROM guard_usage WHERE device = ?1", [device])?;
    let mut seen = std::collections::HashSet::new();
    for item in presets.iter().filter(|i| is_preset(&i.preset) && seen.insert(i.preset.as_str())) {
        tx.execute("INSERT INTO guard_usage (device, preset, route, last_seen) VALUES (?1, ?2, ?3, ?4)", params![device, item.preset, item.route, now])?;
    }
    sweep_db(&tx, now)?;
    tx.commit()?;
    Ok(())
}

/// Installations seen within the window per preset, and how many of them take over the route.
pub fn usage_counts(store: &Store, now: i64) -> anyhow::Result<Vec<Value>> {
    let db = store.db();
    let mut stmt = db.prepare("SELECT preset, COUNT(*), SUM(route) FROM guard_usage WHERE last_seen >= ?1 GROUP BY preset ORDER BY COUNT(*) DESC, preset")?;
    let rows = stmt.query_map([now - REPORT_WINDOW], |r| {
        Ok(json!({
            "preset": r.get::<_, String>(0)?, "devices": r.get::<_, i64>(1)?, "route": r.get::<_, i64>(2)?,
        }))
    })?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

/// Merges the seed shipped with the site, when one is found.
pub fn seed(store: &Store) {
    // Compose bakes the site into /srv/website; systemd installs it to /srv/sluice/website.
    let candidates = [
        crate::env("GUARD_SEED", ""),
        "/srv/website/guard/presets.json".into(),
        "/srv/sluice/website/guard/presets.json".into(),
        "../website/guard/presets.json".into(),
        "website/guard/presets.json".into(),
    ];
    let Some(path) = candidates.iter().find(|p| !p.is_empty() && std::path::Path::new(p).exists()) else {
        tracing::warn!("no guard preset seed found; the list starts from what admins and reports add");
        return;
    };
    let result = std::fs::read(path)
        .map_err(anyhow::Error::from)
        .and_then(|bytes| Ok(serde_json::from_slice::<Value>(&bytes)?))
        .and_then(|feed| import(store, &feed, "seed", crate::now()));
    match result {
        Ok(changed) => tracing::info!("guard presets: merged {changed} entries from {path}"),
        Err(e) => tracing::warn!("guard presets: could not read {path}: {e:#}"),
    }
}

// ---------- handlers ----------

async fn presets(State(s): State<AppState>, headers: HeaderMap) -> ApiResult {
    let lang = lang(&headers);
    let revision = revision(&s.store).map_err(|e| ApiError::internal(lang, e))?;
    let etag = format!("\"g{revision}\"");
    let cache = (header::CACHE_CONTROL, HeaderValue::from_static("no-cache"));
    if headers.get(header::IF_NONE_MATCH).and_then(|v| v.to_str().ok()) == Some(etag.as_str()) {
        return Ok((StatusCode::NOT_MODIFIED, [(header::ETAG, HeaderValue::from_str(&etag).expect("ascii")), cache]).into_response());
    }
    let body = feed(&s.store).map_err(|e| ApiError::internal(lang, e))?;
    // An empty list (no seed found yet) must never tell installations to drop everything:
    // answer unavailable, and they keep their copy or read the site's static list.
    if body["presets"].as_object().is_none_or(Map::is_empty) {
        return Err(ApiError::new(StatusCode::SERVICE_UNAVAILABLE, "guard_list_empty", lang));
    }
    Ok(([(header::ETAG, HeaderValue::from_str(&etag).expect("ascii")), cache], Json(body)).into_response())
}

#[derive(Deserialize)]
pub struct ReportItem {
    pub preset: String,
    /// "app" (a bundle identifier) or "host" (a name a guarded app reached outside the list).
    pub kind: String,
    pub value: String,
}

#[derive(Deserialize)]
struct Reports {
    /// A random id the installation keeps; not linked to any account.
    device: String,
    items: Vec<ReportItem>,
}

async fn report(State(s): State<AppState>, headers: HeaderMap, Json(body): Json<Reports>) -> ApiResult {
    let lang = lang(&headers);
    if !device_ok(&body.device) || body.items.len() > MAX_ITEMS {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang));
    }
    // Used only for the in-memory rate limit, never stored.
    let ip = headers.get("x-forwarded-for").and_then(|v| v.to_str().ok()).and_then(|v| v.rsplit(',').next()).map(|v| v.trim().to_string()).unwrap_or_default();
    let hour = std::time::Duration::from_secs(3600);
    for (key, max, window) in [(format!("guard-ip:{ip}"), PER_IP_HOUR, hour), (format!("guard-device:{}", body.device), PER_DEVICE_DAY, hour * 24)] {
        if let Err(wait) = s.limits.check(&key, max, window) {
            return Err(ApiError::new(StatusCode::TOO_MANY_REQUESTS, "rate_limited", lang).retry(wait));
        }
    }
    let published = record_reports(&s.store, &body.device, &body.items, crate::now()).map_err(|e| ApiError::internal(lang, e))?;
    let revision = revision(&s.store).map_err(|e| ApiError::internal(lang, e))?;
    Ok(Json(json!({ "published": published, "revision": revision })).into_response())
}

#[derive(Deserialize)]
struct Usage {
    /// The same random id as the reports; not linked to any account.
    device: String,
    presets: Vec<UsageItem>,
}

async fn usage(State(s): State<AppState>, headers: HeaderMap, Json(body): Json<Usage>) -> ApiResult {
    let lang = lang(&headers);
    if !device_ok(&body.device) || body.presets.len() > MAX_ITEMS {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang));
    }
    if let Err(wait) = s.limits.check(&format!("guard-usage:{}", body.device), PER_DEVICE_USAGE_DAY, std::time::Duration::from_secs(86400)) {
        return Err(ApiError::new(StatusCode::TOO_MANY_REQUESTS, "rate_limited", lang).retry(wait));
    }
    record_usage(&s.store, &body.device, &body.presets, crate::now()).map_err(|e| ApiError::internal(lang, e))?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

fn device_ok(device: &str) -> bool {
    (8..=64).contains(&device.len()) && device.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

/// Reported hosts waiting on an admin: undecided, reviewable, and seen by `HOST_QUORUM`
/// installations. Fewer is a lead the review page lists as being watched, not a to-do.
pub fn pending_hosts(store: &Store, now: i64) -> anyhow::Result<i64> {
    Ok(pending(store, now)?.len() as i64)
}

/// Services with hosts waiting: the console's queue has one item per service.
pub fn pending_services(store: &Store, now: i64) -> anyhow::Result<i64> {
    Ok(pending(store, now)?.into_iter().map(|(preset, _)| preset).collect::<BTreeSet<_>>().len() as i64)
}

fn pending(store: &Store, now: i64) -> anyhow::Result<Vec<(String, String)>> {
    let db = store.db();
    let mut stmt = db.prepare(
        "SELECT preset, value FROM guard_reports r WHERE kind = 'host' AND last_seen >= ?1
         AND NOT EXISTS (SELECT 1 FROM guard_items i WHERE i.preset = r.preset AND i.value = r.value AND i.kind IN ('domain', 'companion'))
         GROUP BY preset, value HAVING COUNT(DISTINCT device) >= ?2",
    )?;
    let rows =
        stmt.query_map([now - REPORT_WINDOW, HOST_QUORUM], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?.collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows.into_iter().filter(|(_, host)| reviewable(host)).collect())
}

async fn admin_list(State(s): State<AppState>, headers: HeaderMap) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let db = s.store.db();
    let items: Vec<Value> = db
        .prepare("SELECT preset, kind, value, status, source, updated FROM guard_items ORDER BY preset, kind, value")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                Ok(json!({
                    "preset": r.get::<_, String>(0)?, "kind": r.get::<_, String>(1)?, "value": r.get::<_, String>(2)?,
                    "status": r.get::<_, String>(3)?, "source": r.get::<_, String>(4)?, "updated": crate::account::iso(r.get(5)?),
                }))
            })?
            .collect()
        })
        .map_err(|e| ApiError::internal(lang, e))?;
    let pending: Vec<Value> = db
        .prepare(
            "SELECT preset, value, COUNT(DISTINCT device), MAX(last_seen) FROM guard_reports r WHERE kind = 'host' AND last_seen >= ?1
         AND NOT EXISTS (SELECT 1 FROM guard_items i WHERE i.preset = r.preset AND i.value = r.value AND i.kind IN ('domain', 'companion'))
         GROUP BY preset, value ORDER BY COUNT(DISTINCT device) DESC, MAX(last_seen) DESC",
        )
        .and_then(|mut stmt| {
            stmt.query_map([crate::now() - REPORT_WINDOW], |r| {
                Ok((
                    r.get::<_, String>(1)?,
                    json!({
                        "preset": r.get::<_, String>(0)?, "host": r.get::<_, String>(1)?, "devices": r.get::<_, i64>(2)?,
                        "last_seen": crate::account::iso(r.get(3)?),
                    }),
                ))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()
        })
        .map_err(|e| ApiError::internal(lang, e))?
        .into_iter()
        .filter(|(host, _)| reviewable(host))
        .map(|(_, v)| v)
        .take(200)
        .collect();
    let revision: i64 = db.query_row("SELECT revision FROM guard_revision WHERE id = 1", [], |r| r.get(0)).map_err(|e| ApiError::internal(lang, e))?;
    let installations: i64 = db
        .query_row("SELECT COUNT(DISTINCT device) FROM guard_usage WHERE last_seen >= ?1", [crate::now() - REPORT_WINDOW], |r| r.get(0))
        .map_err(|e| ApiError::internal(lang, e))?;
    drop(db);
    let usage = usage_counts(&s.store, crate::now()).map_err(|e| ApiError::internal(lang, e))?;
    Ok(Json(json!({ "revision": revision, "items": items, "reported_hosts": pending, "quorum": HOST_QUORUM,
                    "usage": usage, "installations": installations }))
    .into_response())
}

#[derive(Deserialize)]
struct SetItem {
    preset: String,
    kind: String,
    value: String,
    /// "active" or "retired".
    status: String,
}

async fn admin_set(State(s): State<AppState>, headers: HeaderMap, Json(body): Json<SetItem>) -> ApiResult {
    let lang = lang(&headers);
    let who = admin(&s, &headers, lang)?;
    let value = normalise(&body.kind, &body.value);
    if !is_preset(&body.preset) || !KINDS.contains(&body.kind.as_str()) || !matches!(body.status.as_str(), "active" | "retired") || value.is_none() {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang));
    }
    let value = value.expect("checked");
    let now = crate::now();
    let changed = {
        let mut db = s.store.db();
        let tx = db.transaction().map_err(|e| ApiError::internal(lang, e))?;
        let changed = set_item(&tx, &body.preset, &body.kind, &value, &body.status, "admin", now).map_err(|e| ApiError::internal(lang, e))?;
        if changed {
            bump(&tx, now).map_err(|e| ApiError::internal(lang, e))?;
        }
        tx.commit().map_err(|e| ApiError::internal(lang, e))?;
        changed
    };
    if changed {
        s.store
            .audit(&who, "guard", &format!("{}/{}", body.preset, body.kind), &format!("{} {}", body.status, value), now)
            .map_err(|e| ApiError::internal(lang, e))?;
    }
    let revision = revision(&s.store).map_err(|e| ApiError::internal(lang, e))?;
    Ok(Json(json!({ "changed": changed, "revision": revision })).into_response())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn store() -> Store {
        Store::open(":memory:").unwrap()
    }

    #[test]
    fn scheduled_sweep_expires_inactive_guard_details() {
        let store = store();
        record_usage(&store, "old-device", &[UsageItem { preset: "claude".into(), route: true }], 1000).unwrap();
        record_usage(&store, "new-device", &[UsageItem { preset: "claude".into(), route: false }], 2000).unwrap();
        record_reports(&store, "old-device", &[ReportItem { preset: "claude".into(), kind: "host".into(), value: "unknown-vendor.example".into() }], 1000)
            .unwrap();
        store.sweep(1000 + REPORT_WINDOW + 1).unwrap();
        let count: i64 = store.db().query_row("SELECT COUNT(*) FROM guard_usage", [], |r| r.get(0)).unwrap();
        assert_eq!(count, 1, "keep in-window records, remove only expired details");
        let reports: i64 = store.db().query_row("SELECT COUNT(*) FROM guard_reports", [], |r| r.get(0)).unwrap();
        assert_eq!(reports, 0);
    }

    #[test]
    fn usage_counts_installations_per_preset_and_a_new_report_replaces_the_old() {
        let s = store();
        let item = |preset: &str, route: bool| UsageItem { preset: preset.into(), route };
        record_usage(&s, "device-aaaa", &[item("claude", true), item("chatgpt", false), item("claude", false), item("Bad!", false)], 1000).unwrap();
        record_usage(&s, "device-bbbb", &[item("claude", false)], 1000).unwrap();
        let counts = usage_counts(&s, 1000).unwrap();
        assert_eq!(counts, vec![json!({"preset": "claude", "devices": 2, "route": 1}), json!({"preset": "chatgpt", "devices": 1, "route": 0})]);
        record_usage(&s, "device-aaaa", &[item("gemini", false)], 2000).unwrap();
        let counts = usage_counts(&s, 2000).unwrap();
        assert_eq!(counts, vec![json!({"preset": "claude", "devices": 1, "route": 0}), json!({"preset": "gemini", "devices": 1, "route": 0})]);
        assert!(usage_counts(&s, 2000 + REPORT_WINDOW + 1).unwrap().is_empty(), "only the last 30 days count");
    }

    #[test]
    fn the_seed_is_served_in_the_feed_format_with_a_revision() {
        let s = store();
        let seed = json!({"version": 1, "presets": {"claude": {"domains": ["anthropic.com"], "apps": ["com.anthropic.claude-code"],
            "companions": ["datadoghq.com"], "app-prefixes": ["com.anthropic."], "retired": ["old.example"]}}});
        assert_eq!(import(&s, &seed, "seed", 100).unwrap(), 5);
        assert_eq!(revision(&s).unwrap(), 1);
        assert_eq!(import(&s, &seed, "seed", 101).unwrap(), 0, "merging the same seed changes nothing");
        let feed = feed(&s).unwrap();
        assert_eq!(feed["revision"], 1);
        assert_eq!(feed["presets"]["claude"]["apps"], json!(["com.anthropic.claude-code"]));
        assert_eq!(feed["presets"]["claude"]["companions"], json!(["datadoghq.com"]));
        assert_eq!(feed["presets"]["claude"]["retired"], json!(["old.example"]));
    }

    #[test]
    fn vendor_apps_publish_at_once_but_host_quorum_only_signals_review() {
        let s = store();
        import(&s, &json!({"version": 1, "presets": {"chatgpt": {"domains": ["chatgpt.com"], "app-prefixes": ["com.openai."]}}}), "seed", 1).unwrap();
        let app = |v: &str| ReportItem { preset: "chatgpt".into(), kind: "app".into(), value: v.into() };
        let host = |v: &str| ReportItem { preset: "chatgpt".into(), kind: "host".into(), value: v.into() };
        let published = record_reports(&s, "device-0001", &[app("com.openai.NewThing"), app("com.google.chrome"), host("ab.chatgpt.com")], 10).unwrap();
        assert_eq!(
            published,
            vec![json!({"preset": "chatgpt", "kind": "app", "value": "com.openai.newthing"})],
            "the vendor's app at once; another vendor's never; a covered host is not news"
        );
        assert!(
            record_reports(&s, "device-0001", &[app("com.openai.newthing.helper"), app("com.openai.newthing.helper.renderer")], 11).unwrap().is_empty(),
            "a helper inside a listed app is that app, not a new one"
        );
        for (i, device) in ["device-0001", "device-0002"].iter().enumerate() {
            assert!(record_reports(&s, device, &[host("events.statsigapi.net")], 20 + i as i64).unwrap().is_empty());
        }
        assert!(record_reports(&s, "device-0001", &[host("events.statsigapi.net")], 30).unwrap().is_empty(), "one device counts once");
        let third = record_reports(&s, "device-0003", &[host("events.statsigapi.net")], 40).unwrap();
        assert!(third.is_empty());
        assert!(feed(&s).unwrap()["presets"]["chatgpt"]["companions"].is_null());
        // Shared infrastructure is never kept for review.
        record_reports(&s, "device-0001", &[host("accounts.google.com"), host("api.github.com"), host("o33249.ingest.us.sentry.io"), host("sluice.top")], 50)
            .unwrap();
        let kept: i64 = s
            .db()
            .query_row(
                "SELECT COUNT(*) FROM guard_reports WHERE value IN ('accounts.google.com', 'api.github.com', 'o33249.ingest.us.sentry.io', 'sluice.top')",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(kept, 0);
        assert!(!shared_host("googlesource.example") && shared_host("www.google.com") && !shared_host("notgoogle.com"));
    }

    #[test]
    fn addresses_and_local_names_are_never_offered_for_review() {
        let s = store();
        let host = |v: &str| ReportItem { preset: "gemini".into(), kind: "host".into(), value: v.into() };
        let noise = ["142.251.154.1", "198.18.0.46", "172.217.115.4", "printer.local", "nas.lan", "1.0.18.198.in-addr.arpa"];
        let name = "antigravity-hub-auto-updater-974169037036.us-central1.run.app";
        for device in ["device-0001", "device-0002"] {
            record_reports(&s, device, &noise.map(host), 10).unwrap();
            record_reports(&s, device, &[host(name)], 11).unwrap();
        }
        assert_eq!(pending_hosts(&s, 12).unwrap(), 0, "below the quorum it is watched, not waiting");
        record_reports(&s, "device-0003", &noise.map(host), 11).unwrap();
        record_reports(&s, "device-0003", &[host(name)], 11).unwrap();
        assert_eq!(pending_hosts(&s, 12).unwrap(), 1, "only the name is a decision to make");
        // Rows stored before this rule are neither counted nor published.
        for device in ["device-0001", "device-0002", "device-0003"] {
            s.db()
                .execute(
                    "INSERT INTO guard_reports (device, preset, kind, value, first_seen, last_seen) VALUES (?1, 'gemini', 'host', '198.18.0.9', 1, 11)",
                    [device],
                )
                .unwrap();
        }
        assert_eq!(pending_hosts(&s, 12).unwrap(), 1);
        s.db()
            .execute(
                "INSERT INTO guard_items (preset, kind, value, status, source, updated) VALUES ('gemini', 'companion', '142.251.150.1', 'active', 'admin', 1)",
                [],
            )
            .unwrap();
        assert!(feed(&s).unwrap()["presets"]["gemini"]["companions"].is_null(), "an approved address is not followed");
        assert!(is_domain("chatgpt.com") && is_domain("xn--fiqs8s.xn--fiqs8s") && !is_domain("10.0.0.1"));
    }

    #[test]
    fn an_admins_retirement_holds_against_the_seed_and_reports() {
        let s = store();
        let seed = json!({"version": 1, "presets": {"chatgpt": {"domains": ["chatgpt.com", "old.example"], "app-prefixes": ["com.openai."]}}});
        import(&s, &seed, "seed", 1).unwrap();
        {
            let db = s.db();
            assert!(set_item(&db, "chatgpt", "domain", "old.example", "retired", "admin", 2).unwrap());
            assert!(set_item(&db, "chatgpt", "app", "com.openai.bad", "retired", "admin", 2).unwrap());
        }
        assert_eq!(import(&s, &seed, "seed", 3).unwrap(), 0, "the seed does not bring it back");
        let item = ReportItem { preset: "chatgpt".into(), kind: "app".into(), value: "com.openai.bad".into() };
        assert!(record_reports(&s, "device-0001", &[item], 4).unwrap().is_empty(), "nor do reports");
        let feed = feed(&s).unwrap();
        assert_eq!(feed["presets"]["chatgpt"]["retired"], json!(["old.example"]));
        assert_eq!(feed["presets"]["chatgpt"]["retired-apps"], json!(["com.openai.bad"]));
    }

    #[test]
    fn confirming_the_current_status_keeps_the_admins_decision() {
        let s = store();
        let db = s.db();
        assert!(set_item(&db, "chatgpt", "domain", "keep.example", "active", "seed", 1).unwrap());
        assert!(set_item(&db, "chatgpt", "domain", "keep.example", "active", "admin", 2).unwrap());
        assert!(!set_item(&db, "chatgpt", "domain", "keep.example", "retired", "seed", 3).unwrap());
        assert!(!set_item(&db, "chatgpt", "domain", "keep.example", "active", "admin", 4).unwrap());
    }

    #[test]
    fn a_vendor_prefix_without_a_dot_still_ends_at_a_bundle_component() {
        let s = store();
        import(&s, &json!({"presets": {"chatgpt": {"app-prefixes": ["com.openai"]}}}), "seed", 1).unwrap();
        let app = |value: &str| ReportItem { preset: "chatgpt".into(), kind: "app".into(), value: value.into() };
        let published = record_reports(&s, "device-0001", &[app("com.openai.client"), app("com.openaifake.client")], 2).unwrap();
        assert_eq!(published, vec![json!({"preset": "chatgpt", "kind": "app", "value": "com.openai.client"})]);
    }

    #[tokio::test]
    async fn usage_reports_are_taken_and_bad_ones_refused() {
        use tower::ServiceExt;
        let service = std::sync::Arc::new(crate::account::Service {
            store: store(),
            mailer: crate::mail::Mailer::Memory(Default::default()),
            limits: Default::default(),
            config: crate::account::Config::test(),
        });
        let post = |body: Value| {
            axum::http::Request::post("/v1/guard/usage").header("content-type", "application/json").body(axum::body::Body::from(body.to_string())).unwrap()
        };
        let ok = crate::account::router(service.clone())
            .oneshot(post(json!({"device": "install-0001", "presets": [{"preset": "claude", "route": true}]})))
            .await
            .unwrap();
        assert_eq!(ok.status(), StatusCode::NO_CONTENT);
        assert_eq!(usage_counts(&service.store, crate::now()).unwrap(), vec![json!({"preset": "claude", "devices": 1, "route": 1})]);
        let bad = crate::account::router(service).oneshot(post(json!({"device": "x", "presets": []}))).await.unwrap();
        assert_eq!(bad.status(), StatusCode::BAD_REQUEST);
    }

    #[tokio::test]
    async fn an_empty_list_is_never_served() {
        use tower::ServiceExt;
        let service = std::sync::Arc::new(crate::account::Service {
            store: store(),
            mailer: crate::mail::Mailer::Memory(Default::default()),
            limits: Default::default(),
            config: crate::account::Config::test(),
        });
        let get = || axum::http::Request::get("/v1/guard/presets").body(axum::body::Body::empty()).unwrap();
        let res = crate::account::router(service.clone()).oneshot(get()).await.unwrap();
        assert_eq!(res.status(), StatusCode::SERVICE_UNAVAILABLE, "installations keep their copy instead");
        import(&service.store, &json!({"version": 1, "presets": {"chatgpt": {"domains": ["chatgpt.com"]}}}), "seed", 1).unwrap();
        assert_eq!(crate::account::router(service).oneshot(get()).await.unwrap().status(), StatusCode::OK);
    }

    #[test]
    fn values_are_checked_per_kind() {
        assert_eq!(normalise("domain", " ChatGPT.com "), Some("chatgpt.com".into()));
        assert_eq!(normalise("domain", "bad domain"), None);
        assert_eq!(normalise("app", "com.Anthropic.Claude-Code"), Some("com.anthropic.claude-code".into()));
        assert_eq!(normalise("prefix", "com.openai."), Some("com.openai.".into()));
        assert_eq!(normalise("prefix", "com."), None, "a prefix names a vendor");
        assert_eq!(normalise("ip", "91.108.4.0/22"), Some("91.108.4.0/22".into()));
        assert_eq!(normalise("ip", "0.0.0.0/0"), None, "too wide");
        assert_eq!(normalise("team", "q6l2sf6ydw"), Some("Q6L2SF6YDW".into()));
        assert_eq!(normalise("team", "ABC"), None);
        assert_eq!(normalise("app", "exe:newtool"), Some("exe:newtool".into()));
        assert_eq!(normalise("ip", "2001:b28:f23d::/48"), Some("2001:b28:f23d::/48".into()));
    }
}
