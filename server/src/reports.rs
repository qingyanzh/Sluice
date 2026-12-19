//! Crash and diagnostics reports from the app, daily activity, and the analytics behind the
//! admin console.
//!
//! The app uploads only with the user's consent: crash reports (its own and the core's,
//! macOS `.ips` or the core's panic report, already redacted by the core) and diagnostics
//! bundles the user chooses to send. Uploads may be anonymous (a crash before sign-in);
//! a device token links them to the account, and deleting the account deletes them. The
//! uploader's IP address is used for rate limiting only and never stored. Files live in SQLite next to their metadata
//! and are pruned after 90 days or past 1 GB in total.

use axum::body::{Body, Bytes};
use axum::extract::{DefaultBodyLimit, Path, Query, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::account::{iso, lang, parse, ApiError, ApiResult, AppState};
use crate::admin::admin;
use crate::store::Store;

/// Largest upload the account service accepts (the gateway allows the same for this path).
pub const MAX_REPORT: usize = 8 * 1024 * 1024;
pub const KINDS: &[&str] = &["crash", "core", "diagnostics", "import-compat"];
const KEEP_SECONDS: i64 = 90 * 86400;
const KEEP_BYTES: i64 = 1024 * 1024 * 1024;
/// Uploads one client IP may make an hour, and one account a day.
const PER_IP_HOUR: usize = 20;
const PER_ACCOUNT_DAY: usize = 60;

#[derive(Debug, Clone, Default, Serialize)]
pub struct Report {
    pub id: String,
    pub created: i64,
    pub kind: String,
    pub account_id: Option<i64>,
    pub email: Option<String>,
    pub device_id: String,
    pub app_version: String,
    pub core_version: String,
    pub os: String,
    pub model: String,
    pub summary: String,
    pub description: String,
    pub file_name: String,
    pub file_size: i64,
    pub ip: String,
    pub status: String,
    pub note: String,
    /// The address the user left for a reply (or their account's).
    pub contact: String,
}

#[derive(Default)]
pub struct ReportFilter<'a> {
    pub kind: &'a str,
    pub status: &'a str,
    pub version: &'a str,
    pub query: &'a str,
    pub account_id: Option<i64>,
}

fn like(q: &str) -> String {
    q.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_")
}

const REPORT_COLUMNS: &str = "r.id, r.created, r.kind, r.account_id, a.email, r.device_id, r.app_version, r.core_version, r.os, r.model,
    r.summary, r.description, r.file_name, r.file_size, r.ip, r.status, r.note, r.contact";

fn row_report(r: &rusqlite::Row<'_>) -> rusqlite::Result<Report> {
    Ok(Report {
        id: r.get(0)?,
        created: r.get(1)?,
        kind: r.get(2)?,
        account_id: r.get(3)?,
        email: r.get(4)?,
        device_id: r.get(5)?,
        app_version: r.get(6)?,
        core_version: r.get(7)?,
        os: r.get(8)?,
        model: r.get(9)?,
        summary: r.get(10)?,
        description: r.get(11)?,
        file_name: r.get(12)?,
        file_size: r.get(13)?,
        ip: r.get(14)?,
        status: r.get(15)?,
        note: r.get(16)?,
        contact: r.get(17)?,
    })
}

/// A count per label, most common first.
#[derive(Debug, Clone, Serialize)]
pub struct Bucket {
    pub label: String,
    pub count: i64,
}

#[derive(Debug, Clone, Serialize)]
pub struct DayPoint {
    pub day: String,
    pub signups: i64,
    pub orders: i64,
    pub revenue: i64,
    pub active_accounts: i64,
    pub active_devices: i64,
    pub crashes: i64,
    pub diagnostics: i64,
    /// Website page views, distinct visitors and download clicks (`visits.rs`).
    pub views: i64,
    pub visitors: i64,
    pub downloads: i64,
}

impl Store {
    pub fn insert_report(&self, r: &Report, data: &[u8]) -> anyhow::Result<()> {
        let mut db = self.db();
        let tx = db.transaction()?;
        tx.execute(
            "INSERT INTO reports (id, created, kind, account_id, device_id, app_version, core_version, os, model, summary, description, file_name, file_size, ip, contact)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)",
            params![r.id, r.created, r.kind, r.account_id, r.device_id, r.app_version, r.core_version, r.os, r.model, r.summary, r.description, r.file_name, data.len() as i64, r.ip, r.contact],
        )?;
        if !data.is_empty() {
            tx.execute("INSERT INTO report_files (id, data) VALUES (?1, ?2)", params![r.id, data])?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn list_reports(&self, f: &ReportFilter<'_>, limit: i64, offset: i64) -> anyhow::Result<Vec<Report>> {
        let db = self.db();
        let mut stmt = db.prepare(&format!(
            "SELECT {REPORT_COLUMNS} FROM reports r LEFT JOIN accounts a ON a.id = r.account_id
             WHERE (?1 = '' OR r.kind = ?1) AND (?2 = '' OR r.status = ?2) AND (?3 = '' OR r.app_version = ?3)
               AND (?4 = '' OR (r.id || ' ' || COALESCE(a.email, '') || ' ' || r.contact || ' ' || r.summary || ' ' || r.device_id || ' ' || r.model) LIKE '%' || ?4 || '%' ESCAPE '\\')
               AND (?5 IS NULL OR r.account_id = ?5)
             ORDER BY r.created DESC LIMIT ?6 OFFSET ?7"))?;
        let rows = stmt.query_map(params![f.kind, f.status, f.version, like(f.query), f.account_id, limit, offset], row_report)?.collect::<Result<_, _>>()?;
        Ok(rows)
    }

    pub fn report(&self, id: &str) -> anyhow::Result<Option<Report>> {
        Ok(self
            .db()
            .query_row(&format!("SELECT {REPORT_COLUMNS} FROM reports r LEFT JOIN accounts a ON a.id = r.account_id WHERE r.id = ?1"), [id], row_report)
            .optional()?)
    }

    pub fn report_file(&self, id: &str) -> anyhow::Result<Option<Vec<u8>>> {
        Ok(self.db().query_row("SELECT data FROM report_files WHERE id = ?1", [id], |r| r.get(0)).optional()?)
    }

    pub fn update_report(&self, id: &str, status: &str, note: &str) -> anyhow::Result<bool> {
        Ok(self.db().execute("UPDATE reports SET status = ?2, note = ?3 WHERE id = ?1", params![id, status, note])? > 0)
    }

    pub fn delete_report(&self, id: &str) -> anyhow::Result<bool> {
        Ok(self.db().execute("DELETE FROM reports WHERE id = ?1", [id])? > 0)
    }

    /// Drops reports past 90 days, then the oldest until files fit in 1 GB.
    pub fn sweep_reports(&self, now: i64) -> anyhow::Result<()> {
        let db = self.db();
        db.execute("DELETE FROM reports WHERE created < ?1", [now - KEEP_SECONDS])?;
        loop {
            let total: i64 = db.query_row("SELECT COALESCE(SUM(file_size), 0) FROM reports", [], |r| r.get(0))?;
            if total <= KEEP_BYTES {
                break;
            }
            let removed = db.execute("DELETE FROM reports WHERE id IN (SELECT id FROM reports WHERE file_size > 0 ORDER BY created LIMIT 20)", [])?;
            if removed == 0 {
                break;
            }
        }
        Ok(())
    }

    /// A Mac checked in today: counts it as active and keeps the app version it reported.
    pub fn record_activity(&self, account_id: i64, device_id: &str, app_version: &str, now: i64) -> anyhow::Result<()> {
        let db = self.db();
        db.execute(
            "INSERT INTO activity (day, account_id, device_id, app_version) VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(day, account_id, device_id) DO UPDATE SET app_version = excluded.app_version",
            params![now.div_euclid(86400), account_id, device_id, app_version],
        )?;
        if !app_version.is_empty() {
            db.execute("UPDATE devices SET app_version = ?3 WHERE account_id = ?1 AND id = ?2", params![account_id, device_id, app_version])?;
        }
        Ok(())
    }

    /// Days in the last `days` this account had a Mac check in.
    pub fn active_days(&self, account_id: i64, days: i64, now: i64) -> anyhow::Result<i64> {
        Ok(self.db().query_row(
            "SELECT COUNT(DISTINCT day) FROM activity WHERE account_id = ?1 AND day > ?2",
            params![account_id, now.div_euclid(86400) - days],
            |r| r.get(0),
        )?)
    }

    /// One point per day for the last `days` days, oldest first.
    pub fn daily_series(&self, days: i64, now: i64) -> anyhow::Result<Vec<DayPoint>> {
        let db = self.db();
        let today = now.div_euclid(86400);
        let first = today - days + 1;
        let per_day = |sql: &str| -> anyhow::Result<std::collections::HashMap<i64, (i64, i64)>> {
            let mut stmt = db.prepare(sql)?;
            let rows = stmt.query_map([first], |r| Ok((r.get::<_, i64>(0)?, (r.get::<_, i64>(1)?, r.get::<_, Option<i64>>(2)?.unwrap_or(0)))))?;
            Ok(rows.collect::<Result<_, _>>()?)
        };
        let signups = per_day("SELECT created / 86400 AS d, COUNT(*), 0 FROM accounts WHERE created / 86400 >= ?1 GROUP BY d")?;
        let orders = per_day("SELECT paid_at / 86400 AS d, COUNT(*), SUM(amount) FROM orders WHERE status = 'paid' AND paid_at / 86400 >= ?1 GROUP BY d")?;
        let active = per_day("SELECT day, COUNT(DISTINCT account_id), COUNT(*) FROM activity WHERE day >= ?1 GROUP BY day")?;
        let crashes = per_day(
            "SELECT created / 86400 AS d, SUM(kind IN ('crash', 'core')), SUM(kind = 'diagnostics') FROM reports WHERE created / 86400 >= ?1 GROUP BY d",
        )?;
        drop(db);
        let site = self.site_days(first)?;
        Ok((first..=today)
            .map(|d| {
                let get = |m: &std::collections::HashMap<i64, (i64, i64)>| m.get(&d).copied().unwrap_or((0, 0));
                DayPoint {
                    day: iso(d * 86400)[..10].to_string(),
                    signups: get(&signups).0,
                    orders: get(&orders).0,
                    revenue: get(&orders).1,
                    active_accounts: get(&active).0,
                    active_devices: get(&active).1,
                    crashes: get(&crashes).0,
                    diagnostics: get(&crashes).1,
                    views: site.get(&d).map_or(0, |v| v.0),
                    visitors: site.get(&d).map_or(0, |v| v.1),
                    downloads: site.get(&d).map_or(0, |v| v.2),
                }
            })
            .collect())
    }

    /// Distinct accounts and Macs active in the last `days` days.
    pub fn active(&self, days: i64, now: i64) -> anyhow::Result<(i64, i64)> {
        Ok(self.db().query_row(
            "SELECT COUNT(DISTINCT account_id), COUNT(DISTINCT account_id || '/' || device_id) FROM activity WHERE day > ?1",
            [now.div_euclid(86400) - days],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?)
    }

    fn buckets(&self, sql: &str, p: &[&dyn rusqlite::ToSql]) -> anyhow::Result<Vec<Bucket>> {
        let db = self.db();
        let mut stmt = db.prepare(sql)?;
        let rows = stmt.query_map(p, |r| Ok(Bucket { label: r.get::<_, Option<String>>(0)?.unwrap_or_default(), count: r.get(1)? }))?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// App versions, macOS versions and Mac models of Macs seen in the last 30 days.
    pub fn device_breakdown(&self, now: i64) -> anyhow::Result<(Vec<Bucket>, Vec<Bucket>, Vec<Bucket>)> {
        let since = now - 30 * 86400;
        let q = |col: &str| {
            format!("SELECT CASE WHEN {col} = '' THEN '?' ELSE {col} END AS v, COUNT(*) FROM devices WHERE last_seen >= ?1 GROUP BY v ORDER BY 2 DESC LIMIT 12")
        };
        Ok((self.buckets(&q("app_version"), &[&since])?, self.buckets(&q("os"), &[&since])?, self.buckets(&q("model"), &[&since])?))
    }

    /// Licence mix: live trials, yearly, lifetime, lapsed trials, lapsed paid; and seats of
    /// live paid licences.
    pub fn license_breakdown(&self, now: i64) -> anyhow::Result<(Vec<Bucket>, Vec<Bucket>)> {
        let mix =
            self.buckets(&format!("SELECT {} AS k, COUNT(*) FROM licenses l GROUP BY k ORDER BY 2 DESC", crate::store::license_state_sql("?1")), &[&now])?;
        let seats = self.buckets(
            "SELECT (lifetime_seats + CASE WHEN kind = 'paid' AND expires >= ?1 THEN seats ELSE 0 END) || '' AS n, COUNT(*) FROM licenses
             WHERE lifetime_seats > 0 OR (kind = 'paid' AND expires >= ?1) GROUP BY n ORDER BY CAST(n AS INTEGER)",
            &[&now],
        )?;
        Ok((mix, seats))
    }

    /// Accounts that ever paid, of all accounts; orders by status.
    pub fn funnel(&self) -> anyhow::Result<(i64, i64, Vec<Bucket>)> {
        let db = self.db();
        let accounts: i64 = db.query_row("SELECT COUNT(*) FROM accounts", [], |r| r.get(0))?;
        let paying: i64 = db.query_row("SELECT COUNT(DISTINCT account_id) FROM orders WHERE status = 'paid'", [], |r| r.get(0))?;
        drop(db);
        let orders = self.buckets("SELECT status, COUNT(*) FROM orders GROUP BY status ORDER BY 2 DESC", &[])?;
        Ok((accounts, paying, orders))
    }

    /// Open reports, crash and core reports in the last 7 days, crashes per app version (30 days).
    pub fn report_breakdown(&self, now: i64) -> anyhow::Result<(i64, i64, Vec<Bucket>)> {
        let db = self.db();
        let open: i64 = db.query_row("SELECT COUNT(*) FROM reports WHERE status = 'open'", [], |r| r.get(0))?;
        let week: i64 = db.query_row("SELECT COUNT(*) FROM reports WHERE kind IN ('crash', 'core') AND created >= ?1", [now - 7 * 86400], |r| r.get(0))?;
        drop(db);
        let by_version = self.buckets(
            "SELECT CASE WHEN app_version = '' THEN '?' ELSE app_version END AS v, COUNT(*) FROM reports WHERE kind IN ('crash', 'core') AND created >= ?1 GROUP BY v ORDER BY 2 DESC LIMIT 10",
            &[&(now - 30 * 86400)])?;
        Ok((open, week, by_version))
    }

    /// Import compatibility counters summed over the last `days`: per key, the total
    /// count, the number of reports and the number of distinct devices, most reports first.
    pub fn import_compat_summary(&self, days: i64, version: &str, now: i64) -> anyhow::Result<Vec<Value>> {
        let db = self.db();
        let mut stmt = db.prepare(
            "SELECT r.device_id, f.data FROM reports r JOIN report_files f ON f.id = r.id
             WHERE r.kind = 'import-compat' AND r.created >= ?1 AND (?2 = '' OR r.app_version = ?2)",
        )?;
        let rows = stmt.query_map(params![now - days * 86400, version], |r| Ok((r.get::<_, String>(0)?, r.get::<_, Vec<u8>>(1)?)))?;
        let mut keys: std::collections::BTreeMap<String, (i64, i64, std::collections::HashSet<String>)> = Default::default();
        for row in rows {
            let (device, data) = row?;
            let Ok(counts) = serde_json::from_slice::<std::collections::BTreeMap<String, i64>>(&data) else { continue };
            for (key, count) in counts {
                if count <= 0 {
                    continue;
                }
                let entry = keys.entry(key).or_default();
                entry.0 = entry.0.saturating_add(count);
                entry.1 += 1;
                entry.2.insert(device.clone());
            }
        }
        let mut out: Vec<_> = keys.into_iter().map(|(key, (count, reports, devices))| (key, count, reports, devices.len() as i64)).collect();
        out.sort_by(|a, b| b.2.cmp(&a.2).then(b.1.cmp(&a.1)).then(a.0.cmp(&b.0)));
        Ok(out.into_iter().map(|(key, count, reports, devices)| json!({ "key": key, "count": count, "reports": reports, "devices": devices })).collect())
    }

    /// Every Mac, newest activity first, with its account.
    pub fn list_devices(&self, query: &str, version: &str, limit: i64, offset: i64) -> anyhow::Result<Vec<Value>> {
        let db = self.db();
        let mut stmt = db.prepare(
            "SELECT a.email, d.id, d.name, d.model, d.os, d.app_version, d.created, d.last_seen, a.disabled
             FROM devices d JOIN accounts a ON a.id = d.account_id
             WHERE (?1 = '' OR (a.email || ' ' || d.name || ' ' || d.model || ' ' || d.os || ' ' || d.id) LIKE '%' || ?1 || '%' ESCAPE '\\')
               AND (?2 = '' OR d.app_version = ?2)
             ORDER BY d.last_seen DESC LIMIT ?3 OFFSET ?4",
        )?;
        let rows = stmt.query_map(params![like(query), version, limit, offset], |r| {
            Ok(json!({
                "email": r.get::<_, String>(0)?, "id": r.get::<_, String>(1)?, "name": r.get::<_, String>(2)?,
                "model": r.get::<_, String>(3)?, "os": r.get::<_, String>(4)?, "app_version": r.get::<_, String>(5)?,
                "created": iso(r.get(6)?), "last": iso(r.get(7)?), "disabled": r.get::<_, i64>(8)? != 0,
            }))
        })?;
        Ok(rows.collect::<Result<_, _>>()?)
    }
}

// ---------------------------------------------------------------- upload

#[derive(Deserialize, Default)]
struct Upload {
    kind: String,
    #[serde(default)]
    app_version: String,
    #[serde(default)]
    core_version: String,
    #[serde(default)]
    os: String,
    #[serde(default)]
    model: String,
    #[serde(default)]
    summary: String,
    #[serde(default)]
    description: String,
    #[serde(default)]
    file_name: String,
    #[serde(default)]
    contact: String,
}

fn clip(s: &str, max: usize) -> String {
    s.chars().filter(|c| !c.is_control() || *c == '\n').take(max).collect::<String>().trim().to_string()
}

pub fn new_report_id(now: i64) -> String {
    format!("R{}{:06X}", iso(now)[..10].replace('-', ""), rand::random::<u32>() & 0xFF_FFFF)
}

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/v1/reports", post(upload).layer(DefaultBodyLimit::max(MAX_REPORT)))
        .route("/v1/admin/reports", get(admin_list))
        .route("/v1/admin/reports/{id}", get(admin_detail).post(admin_update).delete(admin_delete))
        .route("/v1/admin/reports/{id}/file", get(admin_file))
        .route("/v1/admin/overview", get(overview))
        .route("/v1/admin/import-compat", get(import_compat))
        .route("/v1/admin/devices", get(devices))
}

/// `POST /v1/reports?kind=crash&app_version=...&summary=...` with the file as the body.
/// A device token, when sent, links the report to the account.
async fn upload(State(s): State<AppState>, headers: HeaderMap, Query(q): Query<Upload>, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    if !KINDS.contains(&q.kind.as_str()) {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang));
    }
    // Used only for the in-memory rate limit, never stored.
    let ip = headers.get("x-forwarded-for").and_then(|v| v.to_str().ok()).and_then(|v| v.rsplit(',').next()).map(|v| v.trim().to_string()).unwrap_or_default();
    let window = std::time::Duration::from_secs(3600);
    if let Err(wait) = s.limits.check(&format!("report-ip:{ip}"), PER_IP_HOUR, window) {
        return Err(ApiError::new(StatusCode::TOO_MANY_REQUESTS, "rate_limited", lang).retry(wait));
    }
    let signed = s.signed_in(&headers, lang).ok();
    if let Some((_, account)) = &signed {
        if let Err(wait) = s.limits.check(&format!("report-account:{}", account.id), PER_ACCOUNT_DAY, window * 24) {
            return Err(ApiError::new(StatusCode::TOO_MANY_REQUESTS, "rate_limited", lang).retry(wait));
        }
    }
    let now = crate::now();
    let report = Report {
        id: new_report_id(now),
        created: now,
        kind: q.kind.clone(),
        account_id: signed.as_ref().map(|(_, a)| a.id),
        device_id: signed.as_ref().and_then(|(session, _)| session.device_id.clone()).unwrap_or_default(),
        app_version: clip(&q.app_version, 40),
        core_version: clip(&q.core_version, 40),
        os: clip(&q.os, 40),
        model: clip(&q.model, 40),
        summary: clip(&q.summary, 200),
        description: clip(&q.description, 2000),
        file_name: clip(&q.file_name, 120),
        // A reply address: what the user typed, else the account's.
        contact: Some(clip(&q.contact, 120).to_lowercase())
            .filter(|c| c.contains('@') && !c.contains(char::is_whitespace))
            .or_else(|| signed.as_ref().map(|(_, a)| a.email.clone()))
            .unwrap_or_default(),
        ..Report::default()
    };
    s.store.insert_report(&report, &body).map_err(|e| ApiError::internal(lang, e))?;
    Ok((StatusCode::CREATED, Json(json!({ "id": report.id }))).into_response())
}

// ---------------------------------------------------------------- admin

pub fn report_json(r: &Report) -> Value {
    json!({
        "id": r.id, "created": iso(r.created), "kind": r.kind, "email": r.email, "account_linked": r.account_id.is_some(),
        "device_id": r.device_id, "app_version": r.app_version, "core_version": r.core_version, "os": r.os, "model": r.model,
        "summary": r.summary, "file_name": r.file_name, "file_size": r.file_size, "status": r.status, "note": r.note,
        "contact": r.contact,
    })
}

#[derive(Deserialize, Default)]
struct ListQuery {
    #[serde(default)]
    kind: String,
    #[serde(default)]
    status: String,
    #[serde(default)]
    version: String,
    #[serde(default)]
    q: String,
    #[serde(default)]
    offset: i64,
}

async fn admin_list(State(s): State<AppState>, headers: HeaderMap, Query(q): Query<ListQuery>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let filter = ReportFilter { kind: &q.kind, status: &q.status, version: &q.version, query: q.q.trim(), account_id: None };
    let rows = s.store.list_reports(&filter, 51, q.offset.max(0)).map_err(|e| ApiError::internal(lang, e))?;
    let more = rows.len() > 50;
    Ok(Json(json!({ "reports": rows.iter().take(50).map(report_json).collect::<Vec<_>>(), "more": more })).into_response())
}

/// Text files (crash reports, logs) are shown inline up to this size.
const PREVIEW: usize = 256 * 1024;

async fn admin_detail(State(s): State<AppState>, headers: HeaderMap, Path(id): Path<String>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let r = s.store.report(&id).map_err(|e| ApiError::internal(lang, e))?.ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))?;
    let file = s.store.report_file(&id).map_err(|e| ApiError::internal(lang, e))?.unwrap_or_default();
    let preview = text_preview(&file[..file.len().min(PREVIEW)]);
    let mut body = report_json(&r);
    body["description"] = json!(r.description);
    body["replies"] = json!(s.store.report_replies(&id).map_err(|e| ApiError::internal(lang, e))?);
    body["preview"] = json!(preview.filter(|p| !p.is_empty()));
    body["preview_truncated"] = json!(file.len() > PREVIEW);
    Ok(Json(body).into_response())
}

/// The attachment as text, when it is text: UTF-8 (a character cut by the size limit is
/// dropped) without control characters other than line breaks and tabs. Archives and other
/// binary files have no preview; they download instead.
fn text_preview(head: &[u8]) -> Option<String> {
    let text = match std::str::from_utf8(head) {
        Ok(text) => text,
        Err(e) if e.error_len().is_none() => std::str::from_utf8(&head[..e.valid_up_to()]).ok()?,
        Err(_) => return None,
    };
    (!text.chars().any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t'))).then(|| text.to_string())
}

/// An ASCII fallback plus RFC 5987 UTF-8 name. User text never enters header syntax.
fn attachment_name(name: &str) -> axum::http::HeaderValue {
    let safe = |b: u8| b.is_ascii_alphanumeric() || b"._-".contains(&b);
    let fallback: String = name.bytes().map(|b| if safe(b) { b as char } else { '_' }).collect();
    let encoded: String = name.bytes().map(|b| if safe(b) { (b as char).to_string() } else { format!("%{b:02X}") }).collect();
    axum::http::HeaderValue::from_str(&format!("attachment; filename=\"{fallback}\"; filename*=UTF-8''{encoded}")).expect("ASCII attachment header")
}

async fn admin_file(State(s): State<AppState>, headers: HeaderMap, Path(id): Path<String>) -> Result<Response, ApiError> {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let r = s.store.report(&id).map_err(|e| ApiError::internal(lang, e))?.ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))?;
    let data = s.store.report_file(&id).map_err(|e| ApiError::internal(lang, e))?.ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))?;
    let name = if r.file_name.is_empty() { format!("{}.txt", r.id) } else { r.file_name.clone() };
    let kind = if data.starts_with(b"PK\x03\x04") { "application/zip" } else { "application/octet-stream" };
    Ok(Response::builder()
        .header(header::CONTENT_TYPE, kind)
        .header(header::CONTENT_DISPOSITION, attachment_name(&format!("{}-{name}", r.id)))
        .body(Body::from(data))
        .unwrap())
}

#[derive(Deserialize)]
struct UpdateBody {
    status: String,
    #[serde(default)]
    note: String,
}

async fn admin_update(State(s): State<AppState>, headers: HeaderMap, Path(id): Path<String>, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let me = admin(&s, &headers, lang)?;
    let req: UpdateBody = parse(&body, lang)?;
    if !matches!(req.status.as_str(), "open" | "resolved" | "ignored") {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang));
    }
    let note = clip(&req.note, 1000);
    if !s.store.update_report(&id, &req.status, &note).map_err(|e| ApiError::internal(lang, e))? {
        return Err(ApiError::new(StatusCode::NOT_FOUND, "not_found", lang));
    }
    s.store.audit(&me, "report.update", &id, &format!("{} {note}", req.status), crate::now()).map_err(|e| ApiError::internal(lang, e))?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

async fn admin_delete(State(s): State<AppState>, headers: HeaderMap, Path(id): Path<String>) -> ApiResult {
    let lang = lang(&headers);
    let me = admin(&s, &headers, lang)?;
    if !s.store.delete_report(&id).map_err(|e| ApiError::internal(lang, e))? {
        return Err(ApiError::new(StatusCode::NOT_FOUND, "not_found", lang));
    }
    s.store.audit(&me, "report.delete", &id, "", crate::now()).map_err(|e| ApiError::internal(lang, e))?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

#[derive(Deserialize)]
struct OverviewQuery {
    #[serde(default = "default_days")]
    days: i64,
}

fn default_days() -> i64 {
    30
}

/// Everything the console's overview draws, in one request.
async fn overview(State(s): State<AppState>, headers: HeaderMap, Query(q): Query<OverviewQuery>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let now = crate::now();
    let e = |err| ApiError::internal(lang, err);
    let days = q.days.clamp(7, 180);
    // The period and the one before it, for the change shown beside each figure.
    let mut series = s.store.daily_series(days * 2, now).map_err(e)?;
    let previous: Vec<DayPoint> = series.drain(..series.len().saturating_sub(days as usize)).collect();
    let (dau_a, dau_d) = s.store.active(1, now).map_err(e)?;
    let (wau_a, wau_d) = s.store.active(7, now).map_err(e)?;
    let (mau_a, mau_d) = s.store.active(30, now).map_err(e)?;
    let (versions, os, models) = s.store.device_breakdown(now).map_err(e)?;
    let (licenses, seats) = s.store.license_breakdown(now).map_err(e)?;
    let (accounts, paying, orders) = s.store.funnel().map_err(e)?;
    let (open_reports, crashes_7d, crashes_by_version) = s.store.report_breakdown(now).map_err(e)?;
    let totals = |f: fn(&DayPoint) -> i64| series.iter().map(f).sum::<i64>();
    Ok(Json(json!({
        "days": days,
        "series": series,
        "previous": {
            "signups": previous.iter().map(|p| p.signups).sum::<i64>(), "orders": previous.iter().map(|p| p.orders).sum::<i64>(),
            "revenue": previous.iter().map(|p| p.revenue).sum::<i64>(), "views": previous.iter().map(|p| p.views).sum::<i64>(),
            "visitors": previous.iter().map(|p| p.visitors).sum::<i64>(), "downloads": previous.iter().map(|p| p.downloads).sum::<i64>(),
            "active_devices": previous.iter().map(|p| p.active_devices).sum::<i64>(),
        },
        "guard_pending": crate::guard::pending_hosts(&s.store, now).map_err(e)?,
        "period": {
            "signups": totals(|p| p.signups), "orders": totals(|p| p.orders), "revenue": totals(|p| p.revenue),
            "crashes": totals(|p| p.crashes), "diagnostics": totals(|p| p.diagnostics),
            "views": totals(|p| p.views), "visitors": totals(|p| p.visitors), "downloads": totals(|p| p.downloads),
        },
        "site": s.store.site_breakdown(now.div_euclid(86400) - days + 1).map_err(e)?,
        "active": { "day": { "accounts": dau_a, "devices": dau_d }, "week": { "accounts": wau_a, "devices": wau_d }, "month": { "accounts": mau_a, "devices": mau_d } },
        "licenses": licenses, "seats": seats,
        "funnel": { "accounts": accounts, "paying": paying, "orders": orders },
        "devices": { "versions": versions, "os": os, "models": models },
        "reports": { "open": open_reports, "crashes_7d": crashes_7d, "by_version": crashes_by_version },
    })).into_response())
}

#[derive(Deserialize)]
struct ImportCompatQuery {
    #[serde(default = "default_days")]
    days: i64,
    #[serde(default)]
    version: String,
}

/// What profile imports could not convert, summed across devices.
async fn import_compat(State(s): State<AppState>, headers: HeaderMap, Query(q): Query<ImportCompatQuery>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let days = q.days.clamp(1, 90);
    let keys = s.store.import_compat_summary(days, q.version.trim(), crate::now()).map_err(|e| ApiError::internal(lang, e))?;
    Ok(Json(json!({ "days": days, "keys": keys })).into_response())
}

#[derive(Deserialize, Default)]
struct DeviceQuery {
    #[serde(default)]
    q: String,
    #[serde(default)]
    version: String,
    #[serde(default)]
    offset: i64,
}

async fn devices(State(s): State<AppState>, headers: HeaderMap, Query(q): Query<DeviceQuery>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let rows = s.store.list_devices(q.q.trim(), &q.version, 51, q.offset.max(0)).map_err(|e| ApiError::internal(lang, e))?;
    let more = rows.len() > 50;
    Ok(Json(json!({ "devices": rows.into_iter().take(50).collect::<Vec<_>>(), "more": more })).into_response())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_text_attachments_have_a_preview() {
        assert_eq!(text_preview(b"panic: index out of bounds\n\tat main").as_deref(), Some("panic: index out of bounds\n\tat main"));
        assert_eq!(text_preview("日志".as_bytes()).as_deref(), Some("日志"));
        assert_eq!(text_preview(&"日志".as_bytes()[..4]).as_deref(), Some("日"), "a character cut by the limit is dropped");
        assert!(text_preview(b"PK\x05\x06\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0").is_none(), "an empty zip");
        assert!(text_preview(b"PK\x03\x04\x14\0").is_none());
        assert!(text_preview(&[0xff, 0xfe, 0x41]).is_none(), "not UTF-8");
    }

    #[test]
    fn report_counters_ignore_negative_values_and_saturate_totals() {
        let store = Store::open(":memory:").unwrap();
        for (id, data) in [("one", r#"{"option":9223372036854775807,"negative":-1,"zero":0}"#), ("two", r#"{"option":2}"#)] {
            store.insert_report(&Report { id: id.into(), kind: "import-compat".into(), created: 100, ..Default::default() }, data.as_bytes()).unwrap();
        }
        let keys = store.import_compat_summary(1, "", 100).unwrap();
        assert_eq!(keys.len(), 1);
        assert_eq!(keys[0]["count"], i64::MAX);
        assert_eq!(keys[0]["reports"], 2);
    }

    #[test]
    fn attachment_names_encode_controls_quotes_and_unicode() {
        let header = attachment_name("R1-诊断\n\r\t\0\"/\\;.zip");
        let text = header.to_str().unwrap();
        assert!(text.starts_with("attachment; filename=\"R1-"));
        assert!(text.contains("filename*=UTF-8''R1-%E8%AF%8A%E6%96%AD%0A%0D%09%00%22%2F%5C%3B.zip"));
        assert!(!text.contains(['\r', '\n', '\t', '\0']));
    }
}
