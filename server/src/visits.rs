//! Website visits, counted first-party and without cookies.
//!
//! Each page of the site sends one `POST /v1/visit` (`site.js`) with its path and the
//! referring site; a click on a download link sends one with `event: "download"`. Only daily
//! totals are kept: views, distinct visitors, downloads, views per page and the sites visitors
//! came from (host only). A visitor is told apart by an HMAC of the address and browser under
//! a random key for the day; the key and those digests are deleted once the day is over, so
//! nothing stored can be traced back to an address afterwards. Crawlers and command-line
//! clients are not counted. Days are UTC, like the rest of the admin console.

use axum::extract::State;
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::IntoResponse;
use axum::routing::post;
use axum::{Json, Router};
use hmac::{Hmac, Mac};
use rand::RngCore;
use rusqlite::{params, OptionalExtension};
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::Sha256;

use crate::account::{lang, ApiError, ApiResult, AppState};
use crate::store::Store;

/// Daily totals are kept this long.
const KEEP_DAYS: i64 = 400;
/// Beacons one address may send an hour (pages and downloads together).
const PER_IP_HOUR: usize = 240;

pub fn routes() -> Router<AppState> {
    Router::new().route("/v1/visit", post(visit))
}

#[derive(Deserialize)]
struct Beacon {
    path: String,
    #[serde(default)]
    referrer: String,
    /// "view" (default) or "download".
    #[serde(default)]
    event: String,
}

/// The page as counted: lower case, without query, `.html` or a trailing `index`, so `/`,
/// `/index.html` and `/index` are one page. Anything unusual is "other".
pub fn page(path: &str) -> String {
    let path = path.split(['?', '#']).next().unwrap_or("").to_ascii_lowercase();
    let path = path.strip_suffix(".html").unwrap_or(&path);
    let path = path.strip_suffix("index").unwrap_or(path);
    let path = if path.len() > 1 { path.trim_end_matches('/') } else { path };
    let ok = path.starts_with('/') && path.len() <= 64 && path.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b"/-_.".contains(&b));
    if !ok {
        return "other".into();
    }
    if path.is_empty() {
        "/".into()
    } else {
        path.to_string()
    }
}

/// Where a visitor came from: the referring site's host, "direct" without one, and nothing
/// for a move within the site itself.
pub fn source(referrer: &str, own_host: &str) -> Option<String> {
    let referrer = referrer.trim();
    if referrer.is_empty() {
        return Some("direct".into());
    }
    let rest = referrer.strip_prefix("https://").or_else(|| referrer.strip_prefix("http://"))?;
    let host = rest.split(['/', '?', '#']).next()?.rsplit('@').next()?.split(':').next()?.to_ascii_lowercase();
    let host = host.strip_prefix("www.").unwrap_or(&host).to_string();
    let own = own_host.strip_prefix("www.").unwrap_or(own_host);
    if host.is_empty() || host.len() > 100 || !host.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-') {
        return Some("other".into());
    }
    (own.is_empty() || host != own).then_some(host)
}

/// Crawlers, link previews and command-line clients.
pub fn automated(user_agent: &str) -> bool {
    let ua = user_agent.to_ascii_lowercase();
    ua.is_empty()
        || ["bot", "crawl", "spider", "slurp", "preview", "headless", "curl", "wget", "python", "go-http", "java/", "okhttp", "lighthouse"]
            .iter()
            .any(|w| ua.contains(w))
}

/// Both ingestion and the existing service sweeper use the same retention rule.
fn sweep_db(db: &rusqlite::Connection, now: i64) -> rusqlite::Result<()> {
    let day = now.div_euclid(86400);
    db.execute("DELETE FROM site_salt WHERE day <> ?1", [day])?;
    db.execute("DELETE FROM site_seen WHERE day <> ?1", [day])?;
    db.execute("DELETE FROM site_days WHERE day < ?1", [day - KEEP_DAYS])?;
    db.execute("DELETE FROM site_pages WHERE day < ?1", [day - KEEP_DAYS])?;
    db.execute("DELETE FROM site_sources WHERE day < ?1", [day - KEEP_DAYS])?;
    Ok(())
}

impl Store {
    pub(crate) fn sweep_visits(&self, now: i64) -> anyhow::Result<()> {
        sweep_db(&self.db(), now)?;
        Ok(())
    }

    /// Counts one beacon. `who` is the address and browser of the visitor (never stored).
    pub fn record_visit(&self, now: i64, who: &str, path: &str, source: Option<&str>, download: bool) -> anyhow::Result<()> {
        let day = now.div_euclid(86400);
        let mut db = self.db();
        let tx = db.transaction()?;
        sweep_db(&tx, now)?;
        let salt: Vec<u8> = match tx.query_row("SELECT salt FROM site_salt WHERE day = ?1", [day], |r| r.get(0)).optional()? {
            Some(salt) => salt,
            None => {
                let mut salt = vec![0u8; 32];
                rand::thread_rng().fill_bytes(&mut salt);
                tx.execute("INSERT INTO site_salt (day, salt) VALUES (?1, ?2)", params![day, salt])?;
                salt
            }
        };
        let mut mac = Hmac::<Sha256>::new_from_slice(&salt).expect("any key length");
        mac.update(who.as_bytes());
        let visitor = mac.finalize().into_bytes()[..16].to_vec();
        let first = |scope: &str| -> rusqlite::Result<bool> {
            Ok(tx.execute("INSERT OR IGNORE INTO site_seen (day, scope, visitor) VALUES (?1, ?2, ?3)", params![day, scope, visitor])? == 1)
        };
        tx.execute("INSERT OR IGNORE INTO site_days (day) VALUES (?1)", [day])?;
        if download {
            tx.execute("UPDATE site_days SET downloads = downloads + 1 WHERE day = ?1", [day])?;
        } else {
            let new_today = first("")?;
            let new_on_page = first(path)?;
            tx.execute("UPDATE site_days SET views = views + 1, visitors = visitors + ?2 WHERE day = ?1", params![day, i64::from(new_today)])?;
            tx.execute(
                "INSERT INTO site_pages (day, path, views, visitors) VALUES (?1, ?2, 1, ?3)
                        ON CONFLICT (day, path) DO UPDATE SET views = views + 1, visitors = visitors + ?3",
                params![day, path, i64::from(new_on_page)],
            )?;
            // Each visitor's first source of the day.
            if let (true, Some(source)) = (new_today, source) {
                tx.execute(
                    "INSERT INTO site_sources (day, source, visits) VALUES (?1, ?2, 1)
                            ON CONFLICT (day, source) DO UPDATE SET visits = visits + 1",
                    params![day, source],
                )?;
            }
        }
        tx.commit()?;
        Ok(())
    }

    /// Views, visitors and downloads per day from `first` (a UTC day number).
    pub fn site_days(&self, first: i64) -> anyhow::Result<std::collections::HashMap<i64, (i64, i64, i64)>> {
        let db = self.db();
        let mut stmt = db.prepare("SELECT day, views, visitors, downloads FROM site_days WHERE day >= ?1")?;
        let rows = stmt.query_map([first], |r| Ok((r.get::<_, i64>(0)?, (r.get(1)?, r.get(2)?, r.get(3)?))))?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// The most viewed pages and the sites visitors came from, from `first` on.
    pub fn site_breakdown(&self, first: i64) -> anyhow::Result<Value> {
        let db = self.db();
        let pages: Vec<Value> = db
            .prepare("SELECT path, SUM(views), SUM(visitors) FROM site_pages WHERE day >= ?1 GROUP BY path ORDER BY SUM(views) DESC LIMIT 12")?
            .query_map([first], |r| Ok(json!({ "path": r.get::<_, String>(0)?, "views": r.get::<_, i64>(1)?, "visitors": r.get::<_, i64>(2)? })))?
            .collect::<Result<_, _>>()?;
        let sources: Vec<Value> = db
            .prepare("SELECT source, SUM(visits) FROM site_sources WHERE day >= ?1 GROUP BY source ORDER BY SUM(visits) DESC LIMIT 12")?
            .query_map([first], |r| Ok(json!({ "source": r.get::<_, String>(0)?, "visits": r.get::<_, i64>(1)? })))?
            .collect::<Result<_, _>>()?;
        Ok(json!({ "pages": pages, "sources": sources }))
    }
}

async fn visit(State(s): State<AppState>, headers: HeaderMap, Json(body): Json<Beacon>) -> ApiResult {
    let lang = lang(&headers);
    let user_agent = headers.get(header::USER_AGENT).and_then(|v| v.to_str().ok()).unwrap_or("");
    // The gateway's X-Forwarded-For (its last entry): rate limit and the day's visitor digest.
    let ip = headers.get("x-forwarded-for").and_then(|v| v.to_str().ok()).and_then(|v| v.rsplit(',').next()).map(|v| v.trim().to_string()).unwrap_or_default();
    if body.path.len() > 512 || body.referrer.len() > 2048 || !matches!(body.event.as_str(), "" | "view" | "download") {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang));
    }
    if automated(user_agent) {
        return Ok(StatusCode::NO_CONTENT.into_response());
    }
    if let Err(wait) = s.limits.check(&format!("visit:{ip}"), PER_IP_HOUR, std::time::Duration::from_secs(3600)) {
        return Err(ApiError::new(StatusCode::TOO_MANY_REQUESTS, "rate_limited", lang).retry(wait));
    }
    let own = crate::env("SITE_HOST", "sluice.top");
    let source = source(&body.referrer, &own);
    s.store
        .record_visit(crate::now(), &format!("{ip}\n{user_agent}"), &page(&body.path), source.as_deref(), body.event == "download")
        .map_err(|e| ApiError::internal(lang, e))?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scheduled_sweep_expires_identifiers_without_a_new_visit() {
        let store = Store::open(":memory:").unwrap();
        let now = 20_000 * 86400;
        store.record_visit(now, "address/browser", "/", None, false).unwrap();
        store.sweep(now + 10).unwrap();
        let today: i64 = store.db().query_row("SELECT COUNT(*) FROM site_salt", [], |r| r.get(0)).unwrap();
        assert_eq!(today, 1, "the current day's key remains valid");
        store.sweep(now + 86400).unwrap();
        for table in ["site_salt", "site_seen"] {
            let count: i64 = store.db().query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0)).unwrap();
            assert_eq!(count, 0, "{table} must expire without a new beacon");
        }
        assert_eq!(store.site_days(20_000).unwrap()[&20_000], (1, 1, 0), "daily aggregates survive identifier expiry");
        store.sweep(now + (KEEP_DAYS + 1) * 86400).unwrap();
        assert!(store.site_days(20_000).unwrap().is_empty(), "expired aggregates also leave without another visit");
    }

    #[test]
    fn pages_and_sources_are_normalised() {
        for (raw, want) in [
            ("/", "/"),
            ("/index.html", "/"),
            ("/index", "/"),
            ("/pricing.html?x=1#y", "/pricing"),
            ("/Guide.html", "/guide"),
            ("/guard/", "/guard"),
            ("/a b", "other"),
            ("pricing", "other"),
        ] {
            assert_eq!(page(raw), want, "{raw}");
        }
        assert_eq!(source("", "sluice.top").as_deref(), Some("direct"));
        assert_eq!(source("https://www.google.com/search?q=x", "sluice.top").as_deref(), Some("google.com"));
        assert_eq!(source("https://sluice.top/pricing.html", "sluice.top"), None, "a move within the site");
        assert_eq!(source("android-app://com.x", "sluice.top"), None);
        assert!(automated("Mozilla/5.0 (compatible; Googlebot/2.1)") && automated("curl/8.0") && automated(""));
        assert!(!automated("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Safari/605.1.15"));
    }

    #[test]
    fn visitors_are_counted_once_a_day_and_nothing_identifying_outlives_it() {
        let s = Store::open(":memory:").unwrap();
        let day = 20_000 * 86400;
        s.record_visit(day + 10, "1.2.3.4\nSafari", "/", Some("google.com"), false).unwrap();
        s.record_visit(day + 20, "1.2.3.4\nSafari", "/pricing", None, false).unwrap();
        s.record_visit(day + 30, "1.2.3.4\nSafari", "/", None, false).unwrap();
        s.record_visit(day + 40, "5.6.7.8\nChrome", "/", Some("direct"), false).unwrap();
        s.record_visit(day + 50, "5.6.7.8\nChrome", "/download", None, true).unwrap();
        assert_eq!(s.site_days(20_000).unwrap()[&20_000], (4, 2, 1), "views, visitors, downloads");
        let breakdown = s.site_breakdown(20_000).unwrap();
        assert_eq!(breakdown["pages"][0], json!({"path": "/", "views": 3, "visitors": 2}));
        assert_eq!(breakdown["sources"].as_array().unwrap().len(), 2);
        // The next day the same person is a new visitor, and yesterday's key and digests are gone.
        s.record_visit(day + 86400 + 5, "1.2.3.4\nSafari", "/", None, false).unwrap();
        assert_eq!(s.site_days(20_001).unwrap()[&20_001], (1, 1, 0));
        let left: i64 = s
            .db()
            .query_row("SELECT (SELECT COUNT(*) FROM site_salt WHERE day < 20001) + (SELECT COUNT(*) FROM site_seen WHERE day < 20001)", [], |r| r.get(0))
            .unwrap();
        assert_eq!(left, 0);
    }
}
