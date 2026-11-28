//! Website visits, counted by the gateway without storing addresses.
//!
//! The gateway sees every page, download and update-feed request. For each it derives a
//! visitor id, a hash of a random salt, the client address and the User-Agent. The salt
//! lives only in the gateway's memory and is replaced at midnight Beijing time, so ids
//! cannot be linked across days or turned back into an address. Only per-day counters
//! (`site_stats`: day, metric, key, hits, distinct visitors) leave the gateway: about once
//! a minute it posts what it counted to the account service on the internal endpoint,
//! guarded by `STATS_SECRET`, which the gateway never forwards from outside.

use std::collections::{HashMap, HashSet};
use std::net::IpAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use axum::body::Bytes;
use axum::extract::{Query, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::{Json, Router};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

use crate::account::{iso, lang, ApiError, ApiResult, AppState};
use crate::admin::admin;

/// The header that carries `STATS_SECRET` from the gateway.
pub const SECRET_HEADER: &str = "x-sluice-stats";
/// Days of counters kept.
pub const KEEP_DAYS: i64 = 400;
/// Distinct (visitor, metric, key) triples remembered per day; past this, hits still count
/// but new visitors no longer do, which bounds the gateway's memory.
const MAX_SEEN: usize = 300_000;
/// Rows one post may carry.
const MAX_ROWS: usize = 5_000;

/// Every metric a row may name.
pub const METRICS: &[&str] = &["views", "page", "referrer", "os", "browser", "device", "country", "download", "update", "bot"];

/// Days since 1970-01-01 in Beijing time, the calendar the console reports in.
pub fn day_of(secs: i64) -> i64 {
    (secs + 8 * 3600).div_euclid(86400)
}

fn day_label(day: i64) -> String {
    iso(day * 86400)[..10].to_string()
}

// ---------- classifying a request ----------

#[derive(Debug, PartialEq, Eq)]
pub enum Hit {
    /// A page of the site: `/` or `/<name>.html`.
    Page(String),
    /// A DMG: "2.0.6 · apple-silicon".
    Download(String),
    /// The update feed, with the app version from Sparkle's User-Agent.
    Update(String),
}

/// What a successful GET is, if it is something the console counts.
pub fn classify(path: &str, user_agent: &str) -> Option<Hit> {
    if let Some(file) = path.strip_prefix("/downloads/") {
        if let Some(name) = file.strip_prefix("Sluice-").and_then(|n| n.strip_suffix(".dmg")) {
            let (version, arch) = name.split_once('-').unwrap_or((name, "?"));
            return Some(Hit::Download(format!("{version} · {arch}")));
        }
        if file.starts_with("appcast") && file.ends_with(".xml") {
            return Some(Hit::Update(app_version(user_agent)));
        }
        return None;
    }
    // The console is not part of the public site.
    if path == "/" || (path.ends_with(".html") && !path.contains("/assets/") && path != "/admin.html") {
        let page = if path == "/index.html" { "/" } else { path };
        return Some(Hit::Page(page.chars().take(80).collect()));
    }
    None
}

/// "2.0.6" from Sparkle's "Sluice/2.0.6 Sparkle/2.6.4", or "?".
fn app_version(user_agent: &str) -> String {
    user_agent.split_whitespace().find_map(|t| t.strip_prefix("Sluice/"))
        .filter(|v| !v.is_empty() && v.len() <= 20 && v.chars().all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-'))
        .unwrap_or("?").to_string()
}

pub fn is_bot(user_agent: &str) -> bool {
    let ua = user_agent.to_ascii_lowercase();
    ua.is_empty() || ["bot", "spider", "crawl", "slurp", "curl/", "wget", "python", "go-http", "java/", "okhttp", "headless", "lighthouse", "preview", "scan", "monitor", "httpclient", "axios", "node-fetch"]
        .iter().any(|w| ua.contains(w))
}

pub fn os_of(ua: &str) -> &'static str {
    if ua.contains("iPhone") || ua.contains("iPad") || ua.contains("iPod") { "iOS" }
    else if ua.contains("Android") { "Android" }
    else if ua.contains("Mac OS X") || ua.contains("Macintosh") { "macOS" }
    else if ua.contains("Windows") { "Windows" }
    else if ua.contains("CrOS") { "ChromeOS" }
    else if ua.contains("Linux") { "Linux" }
    else { "?" }
}

pub fn browser_of(ua: &str) -> &'static str {
    if ua.contains("MicroMessenger") { "WeChat" }
    else if ua.contains("Edg/") || ua.contains("EdgiOS") { "Edge" }
    else if ua.contains("OPR/") { "Opera" }
    else if ua.contains("Firefox/") || ua.contains("FxiOS") { "Firefox" }
    else if ua.contains("Chrome/") || ua.contains("CriOS") { "Chrome" }
    else if ua.contains("Safari/") { "Safari" }
    else { "?" }
}

pub fn device_of(ua: &str) -> &'static str {
    if ua.contains("iPad") || ua.contains("Tablet") { "tablet" }
    else if ua.contains("Mobile") || ua.contains("iPhone") || ua.contains("Android") { "mobile" }
    else { "desktop" }
}

/// The referring site's host, or "" for a direct visit or a page of this site.
pub fn referrer_of(referer: &str, own_host: &str) -> String {
    let Some(rest) = referer.strip_prefix("https://").or_else(|| referer.strip_prefix("http://")) else { return String::new() };
    let host = rest.split(['/', '?', '#']).next().unwrap_or("").split('@').next_back().unwrap_or("");
    let host = host.split(':').next().unwrap_or("").to_ascii_lowercase();
    let own = own_host.split(':').next().unwrap_or("").to_ascii_lowercase();
    let bare = |h: &str| h.strip_prefix("www.").unwrap_or(h).to_string();
    if host.is_empty() || bare(&host) == bare(&own) || host.len() > 100 { String::new() } else { bare(&host) }
}

// ---------- the gateway's counter ----------

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Row {
    pub day: i64,
    pub metric: String,
    pub key: String,
    pub hits: i64,
    pub visitors: i64,
}

struct Counts {
    day: i64,
    salt: [u8; 32],
    seen: HashSet<[u8; 16]>,
    pending: HashMap<(i64, String, String), (i64, i64)>,
}

/// Where a country comes from: a full country database (`GEOIP_DB`), or the bundled one,
/// which only knows mainland China ("CN"; everything else is "XX").
enum Geo {
    Full(maxminddb::Reader<Vec<u8>>),
    ChinaOnly(maxminddb::Reader<Vec<u8>>),
}

pub struct Recorder {
    counts: Mutex<Counts>,
    geo: Option<Geo>,
    upstream: String,
    secret: String,
    client: reqwest::Client,
}

impl Recorder {
    pub fn new(upstream: &str, secret: &str, geoip_path: &str) -> Recorder {
        let geo = if geoip_path.is_empty() {
            maxminddb::Reader::from_source(include_bytes!("../../resources/geoip-cn.mmdb").to_vec()).ok().map(Geo::ChinaOnly)
        } else {
            match maxminddb::Reader::open_readfile(geoip_path) {
                Ok(r) => Some(Geo::Full(r)),
                Err(e) => { tracing::warn!("GEOIP_DB {geoip_path}: {e}; countries are not counted"); None }
            }
        };
        let mut salt = [0; 32];
        rand::thread_rng().fill_bytes(&mut salt);
        Recorder {
            counts: Mutex::new(Counts { day: day_of(crate::now()), salt, seen: HashSet::new(), pending: HashMap::new() }),
            geo,
            upstream: upstream.to_string(),
            secret: secret.to_string(),
            client: reqwest::Client::builder().timeout(Duration::from_secs(10)).build().expect("http client"),
        }
    }

    /// The country code for an address, or "?". Looked up and dropped; never stored.
    fn country(&self, ip: IpAddr) -> String {
        let code = |r: &maxminddb::Reader<Vec<u8>>| r.lookup(ip).ok()
            .and_then(|found| found.decode::<maxminddb::geoip2::Country>().ok().flatten())
            .and_then(|c| c.country.iso_code.map(str::to_string));
        match &self.geo {
            None => "?".into(),
            Some(Geo::Full(r)) => code(r).unwrap_or_else(|| "?".into()),
            Some(Geo::ChinaOnly(r)) => if code(r).as_deref() == Some("CN") { "CN".into() } else if is_private(ip) { "?".into() } else { "XX".into() },
        }
    }

    /// Counts one successful GET.
    pub fn record(&self, now: i64, ip: IpAddr, headers: &HeaderMap, path: &str) {
        let text = |name: header::HeaderName| headers.get(name).and_then(|v| v.to_str().ok()).unwrap_or("").to_string();
        let ua = text(header::USER_AGENT);
        let Some(hit) = classify(path, &ua) else { return };
        // A resumed download is one download: count only requests from the start.
        if matches!(hit, Hit::Download(_)) && headers.get(header::RANGE).and_then(|v| v.to_str().ok()).is_some_and(|r| !r.starts_with("bytes=0-")) {
            return;
        }
        let bot = !matches!(hit, Hit::Update(_)) && is_bot(&ua);
        let country = if bot || matches!(hit, Hit::Update(_)) { String::new() } else { self.country(ip) };
        let mut c = self.counts.lock().unwrap_or_else(|e| e.into_inner());
        let day = day_of(now);
        if day != c.day {
            c.day = day;
            rand::thread_rng().fill_bytes(&mut c.salt);
            c.seen.clear();
        }
        let visitor: [u8; 32] = Sha256::new().chain_update(c.salt).chain_update(ip.to_string()).chain_update([0]).chain_update(&ua).finalize().into();
        let mut count = |metric: &str, key: &str| {
            let mark: [u8; 32] = Sha256::new().chain_update(visitor).chain_update(metric).chain_update([0]).chain_update(key).finalize().into();
            let mark: [u8; 16] = mark[..16].try_into().expect("16 bytes");
            let new = c.seen.len() < MAX_SEEN && c.seen.insert(mark);
            let e = c.pending.entry((day, metric.to_string(), key.to_string())).or_default();
            e.0 += 1;
            if new { e.1 += 1; }
        };
        match hit {
            Hit::Page(page) if bot => count("bot", &page),
            Hit::Download(file) if bot => count("bot", &format!("download {file}")),
            Hit::Update(version) => count("update", &version),
            Hit::Download(file) => {
                count("download", &file);
                count("country", &country);
            }
            Hit::Page(page) => {
                count("views", "");
                count("page", &page);
                count("referrer", &referrer_of(&text(header::REFERER), &text(header::HOST)));
                count("os", os_of(&ua));
                count("browser", browser_of(&ua));
                count("device", device_of(&ua));
                count("country", &country);
            }
        }
    }

    pub fn take(&self) -> Vec<Row> {
        let mut c = self.counts.lock().unwrap_or_else(|e| e.into_inner());
        c.pending.drain().map(|((day, metric, key), (hits, visitors))| Row { day, metric, key, hits, visitors }).collect()
    }

    /// Puts back rows a post could not deliver, to go with the next one.
    fn restore(&self, rows: Vec<Row>) {
        let mut c = self.counts.lock().unwrap_or_else(|e| e.into_inner());
        if c.pending.len() > 50_000 { return; }
        for r in rows {
            let e = c.pending.entry((r.day, r.metric, r.key)).or_default();
            e.0 += r.hits;
            e.1 += r.visitors;
        }
    }

    async fn flush(&self) {
        let rows = self.take();
        if rows.is_empty() { return; }
        for chunk in rows.chunks(MAX_ROWS) {
            let sent = self.client.post(format!("{}/v1/internal/site-stats", self.upstream))
                .header(SECRET_HEADER, &self.secret).json(&json!({ "rows": chunk })).send().await;
            match sent {
                Ok(r) if r.status().is_success() => {}
                Ok(r) => { tracing::warn!("site stats rejected: {}", r.status()); self.restore(chunk.to_vec()); }
                Err(e) => { tracing::warn!("site stats not delivered: {e}"); self.restore(chunk.to_vec()); }
            }
        }
    }

    /// Posts the counters every minute.
    pub fn spawn_flush(self: Arc<Self>) {
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_secs(60)).await;
                self.flush().await;
            }
        });
    }
}

fn is_private(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v) => v.is_private() || v.is_loopback() || v.is_link_local() || v.is_unspecified(),
        IpAddr::V6(v) => v.is_loopback() || v.is_unspecified() || (v.segments()[0] & 0xfe00) == 0xfc00 || (v.segments()[0] & 0xffc0) == 0xfe80,
    }
}

// ---------- the account service: storing and reporting ----------

impl crate::store::Store {
    pub fn add_site_stats(&self, rows: &[Row]) -> anyhow::Result<()> {
        let mut db = self.db();
        let tx = db.transaction()?;
        {
            let mut st = tx.prepare("INSERT INTO site_stats (day, metric, key, hits, visitors) VALUES (?1, ?2, ?3, ?4, ?5)
                ON CONFLICT (day, metric, key) DO UPDATE SET hits = hits + excluded.hits, visitors = visitors + excluded.visitors")?;
            for r in rows {
                st.execute(rusqlite::params![r.day, r.metric, r.key, r.hits, r.visitors])?;
            }
        }
        tx.commit()?;
        Ok(())
    }

    /// Hits and visitors per key for one metric over `[from, to]`, most hits first.
    pub fn site_breakdown(&self, metric: &str, from: i64, to: i64, limit: i64) -> anyhow::Result<Vec<Value>> {
        let db = self.db();
        let mut st = db.prepare("SELECT key, SUM(hits), SUM(visitors) FROM site_stats WHERE metric = ?1 AND day BETWEEN ?2 AND ?3
            GROUP BY key ORDER BY SUM(hits) DESC, key LIMIT ?4")?;
        let rows = st.query_map(rusqlite::params![metric, from, to, limit], |r| Ok(json!({
            "label": r.get::<_, String>(0)?, "count": r.get::<_, i64>(1)?, "visitors": r.get::<_, i64>(2)?,
        })))?.collect::<Result<_, _>>()?;
        Ok(rows)
    }

    /// Hits and visitors of one metric summed over `[from, to]`.
    pub fn site_total(&self, metric: &str, from: i64, to: i64) -> anyhow::Result<(i64, i64)> {
        let db = self.db();
        Ok(db.query_row("SELECT COALESCE(SUM(hits), 0), COALESCE(SUM(visitors), 0) FROM site_stats WHERE metric = ?1 AND day BETWEEN ?2 AND ?3",
            rusqlite::params![metric, from, to], |r| Ok((r.get(0)?, r.get(1)?)))?)
    }

    /// Per-day totals of each metric over `[from, to]`.
    fn site_daily(&self, from: i64, to: i64) -> anyhow::Result<HashMap<(i64, String), (i64, i64)>> {
        let db = self.db();
        let mut st = db.prepare("SELECT day, metric, SUM(hits), SUM(visitors) FROM site_stats WHERE day BETWEEN ?1 AND ?2 AND metric IN ('views', 'download', 'update', 'bot') GROUP BY day, metric")?;
        let rows = st.query_map([from, to], |r| Ok(((r.get(0)?, r.get(1)?), (r.get(2)?, r.get(3)?))))?.collect::<Result<_, _>>()?;
        Ok(rows)
    }

    fn site_rows(&self, from: i64, to: i64) -> anyhow::Result<Vec<Row>> {
        let db = self.db();
        let mut st = db.prepare("SELECT day, metric, key, hits, visitors FROM site_stats WHERE day BETWEEN ?1 AND ?2 ORDER BY day, metric, hits DESC")?;
        let rows = st.query_map([from, to], |r| Ok(Row { day: r.get(0)?, metric: r.get(1)?, key: r.get(2)?, hits: r.get(3)?, visitors: r.get(4)? }))?
            .collect::<Result<_, _>>()?;
        Ok(rows)
    }

    pub fn sweep_site_stats(&self, now: i64) -> anyhow::Result<()> {
        self.db().execute("DELETE FROM site_stats WHERE day < ?1", [day_of(now) - KEEP_DAYS])?;
        Ok(())
    }
}

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/v1/internal/site-stats", post(receive))
        .route("/v1/admin/site", get(site))
        .route("/v1/admin/site.csv", get(site_csv))
}

#[derive(Deserialize)]
struct Upload { rows: Vec<Row> }

/// Counters from the gateway.
async fn receive(State(s): State<AppState>, headers: HeaderMap, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let given = headers.get(SECRET_HEADER).and_then(|v| v.to_str().ok()).unwrap_or("");
    if s.config.stats_secret.is_empty() || !crate::crypto::equal(given, &s.config.stats_secret) {
        return Err(ApiError::new(StatusCode::FORBIDDEN, "forbidden", lang));
    }
    let upload: Upload = serde_json::from_slice(&body).map_err(|_| ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang))?;
    let today = day_of(crate::now());
    let valid = |r: &Row| METRICS.contains(&r.metric.as_str()) && r.key.chars().count() <= 120 && r.hits >= 0 && r.visitors >= 0
        && r.visitors <= r.hits && (today - 2..=today + 1).contains(&r.day);
    if upload.rows.len() > MAX_ROWS || !upload.rows.iter().all(valid) {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang));
    }
    s.store.add_site_stats(&upload.rows).map_err(|e| ApiError::internal(lang, e))?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

#[derive(Deserialize)]
struct SiteQuery {
    #[serde(default = "default_days")] days: i64,
}
fn default_days() -> i64 { 30 }

async fn site(State(s): State<AppState>, headers: HeaderMap, Query(q): Query<SiteQuery>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let e = |err| ApiError::internal(lang, err);
    let days = q.days.clamp(1, 365);
    let today = day_of(crate::now());
    let from = today - days + 1;
    let total = |metric: &str, n: i64| -> Result<Value, ApiError> {
        let (hits, visitors) = s.store.site_total(metric, today - n + 1, today).map_err(e)?;
        Ok(json!({ "views": hits, "visitors": visitors }))
    };
    let daily = s.store.site_daily(from, today).map_err(e)?;
    let at = |day: i64, metric: &str| daily.get(&(day, metric.to_string())).copied().unwrap_or((0, 0));
    let series: Vec<Value> = (from..=today).map(|day| json!({
        "day": day_label(day), "views": at(day, "views").0, "visitors": at(day, "views").1,
        "downloads": at(day, "download").0, "updates": at(day, "update").0, "update_macs": at(day, "update").1, "bots": at(day, "bot").0,
    })).collect();
    let list = |metric: &str, limit: i64| s.store.site_breakdown(metric, from, today, limit).map_err(e);
    let (downloads, download_visitors) = s.store.site_total("download", from, today).map_err(e)?;
    let (updates, update_macs) = s.store.site_total("update", from, today).map_err(e)?;
    let (bots, _) = s.store.site_total("bot", from, today).map_err(e)?;
    Ok(Json(json!({
        "days": days,
        "today": total("views", 1)?, "week": total("views", 7)?, "month": total("views", 30)?,
        "downloads_today": s.store.site_total("download", today, today).map_err(e)?.0,
        "period": { "downloads": downloads, "download_visitors": download_visitors, "updates": updates, "update_macs": update_macs, "bots": bots },
        "series": series,
        "pages": list("page", 30)?, "referrers": list("referrer", 30)?, "countries": list("country", 30)?,
        "os": list("os", 12)?, "browsers": list("browser", 12)?, "devices": list("device", 5)?,
        "downloads": list("download", 30)?, "updates": list("update", 20)?, "bots": list("bot", 20)?,
    })).into_response())
}

async fn site_csv(State(s): State<AppState>, headers: HeaderMap, Query(q): Query<SiteQuery>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let days = q.days.clamp(1, 365);
    let today = day_of(crate::now());
    let rows = s.store.site_rows(today - days + 1, today).map_err(|e| ApiError::internal(lang, e))?;
    let cell = |v: &str| {
        let v = if v.starts_with(['=', '+', '-', '@']) { format!("'{v}") } else { v.to_string() };
        format!("\"{}\"", v.replace('"', "\"\""))
    };
    let mut out = String::from("\u{feff}day,metric,key,hits,visitors\n");
    for r in rows {
        out += &format!("{},{},{},{},{}\n", day_label(r.day), r.metric, cell(&r.key), r.hits, r.visitors);
    }
    Ok(([(header::CONTENT_TYPE, "text/csv; charset=utf-8"),
         (header::CONTENT_DISPOSITION, "attachment; filename=\"sluice-site.csv\"")], out).into_response())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn requests_are_classified_without_keeping_the_address() {
        assert_eq!(classify("/", ""), Some(Hit::Page("/".into())));
        assert_eq!(classify("/index.html", ""), Some(Hit::Page("/".into())));
        assert_eq!(classify("/pricing.html", ""), Some(Hit::Page("/pricing.html".into())));
        assert_eq!(classify("/assets/site.js", ""), None);
        assert_eq!(classify("/admin.html", ""), None);
        assert_eq!(classify("/downloads/Sluice-2.0.6-apple-silicon.dmg", ""), Some(Hit::Download("2.0.6 · apple-silicon".into())));
        assert_eq!(classify("/downloads/appcast-arm64.xml", "Sluice/2.0.5 Sparkle/2.6.4"), Some(Hit::Update("2.0.5".into())));
        assert_eq!(classify("/downloads/appcast.xml", "Mozilla/5.0"), Some(Hit::Update("?".into())));
        assert_eq!(classify("/downloads/SHA256SUMS", ""), None);
        assert_eq!(referrer_of("https://www.google.com/search?q=sluice", "sluice.app"), "google.com");
        assert_eq!(referrer_of("https://sluice.app/pricing.html", "sluice.app:443"), "");
        assert_eq!(referrer_of("", "sluice.app"), "");
        assert!(is_bot("Googlebot/2.1") && is_bot("") && is_bot("curl/8.4"));
        let safari = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15";
        assert!(!is_bot(safari));
        assert_eq!((os_of(safari), browser_of(safari), device_of(safari)), ("macOS", "Safari", "desktop"));
    }

    #[test]
    fn a_visitor_counts_once_a_day_per_key_and_rows_merge_in_the_database() {
        let r = Recorder::new("http://127.0.0.1:1", "s", "");
        let mut h = HeaderMap::new();
        h.insert(header::USER_AGENT, "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Chrome/130 Safari/537.36".parse().unwrap());
        let ip: IpAddr = "1.2.3.4".parse().unwrap();
        r.record(1_000_000, ip, &h, "/");
        r.record(1_000_001, ip, &h, "/");
        r.record(1_000_002, ip, &h, "/pricing.html");
        r.record(1_000_003, "5.6.7.8".parse().unwrap(), &h, "/");
        let mut range = h.clone();
        range.insert(header::RANGE, "bytes=500-".parse().unwrap());
        r.record(1_000_004, ip, &range, "/downloads/Sluice-2.0.6-intel.dmg");
        let rows = r.take();
        let get = |m: &str, k: &str| rows.iter().find(|x| x.metric == m && x.key == k).map(|x| (x.hits, x.visitors));
        assert_eq!(get("views", ""), Some((4, 2)));
        assert_eq!(get("page", "/"), Some((3, 2)));
        assert_eq!(get("page", "/pricing.html"), Some((1, 1)));
        assert_eq!(get("download", "2.0.6 · intel"), None, "a resumed download is not another download");
        assert!(r.take().is_empty());

        let store = crate::store::Store::open(":memory:").unwrap();
        store.add_site_stats(&rows).unwrap();
        store.add_site_stats(&rows).unwrap();
        let day = day_of(1_000_000);
        assert_eq!(store.site_total("views", day, day).unwrap(), (8, 4));
        assert_eq!(store.site_breakdown("page", day, day, 10).unwrap()[0]["label"], "/");
    }
}
