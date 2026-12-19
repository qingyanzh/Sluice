//! Admin back office beyond the basics in `admin.rs`: orders by period with detail,
//! cancellation and notes; month and year summaries; replies to user reports by email.
//!
//! Periods are Beijing time (UTC+8), where the business runs.

use std::collections::BTreeMap;

use axum::body::Bytes;
use axum::extract::{Path, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::{Json, Router};
use rusqlite::params;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::account::{iso, lang, parse, ApiError, ApiResult, AppState};
use crate::admin::admin;
use crate::store::OrderFilter;

/// Beijing time, in seconds east of UTC.
pub const TZ: i64 = 8 * 3600;

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/v1/admin/orders/find", get(find_orders))
        .route("/v1/admin/orders/{id}/detail", get(order_detail))
        .route("/v1/admin/orders/{id}/cancel", post(cancel_order))
        .route("/v1/admin/orders/{id}/note", post(order_note))
        .route("/v1/admin/summary", get(summary))
        .route("/v1/admin/reports/{id}/reply", post(reply))
        .route("/v1/admin/batch", post(batch))
        .route("/v1/admin/system", get(system))
}

/// `YYYY-MM-DD` (Beijing) to the Unix second the day starts.
pub fn day_start(date: &str) -> Option<i64> {
    let mut parts = date.trim().splitn(3, '-').map(|p| p.parse::<i64>().ok());
    let (y, m, d) = (parts.next()??, parts.next()??, parts.next()??);
    if !(1..=9999).contains(&y) || !(1..=12).contains(&m) {
        return None;
    }
    let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0);
    let days = match m {
        2 => {
            if leap {
                29
            } else {
                28
            }
        }
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    };
    if !(1..=days).contains(&d) {
        return None;
    }
    // Days from 1970-01-01 (Howard Hinnant's days_from_civil).
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = (m + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    Some((era * 146097 + doe - 719468) * 86400 - TZ)
}

#[derive(Deserialize, Default)]
pub(crate) struct FindQuery {
    #[serde(default)]
    status: String,
    #[serde(default)]
    q: String,
    #[serde(default)]
    plan: String,
    /// `YYYY-MM-DD`, inclusive.
    #[serde(default)]
    from: String,
    /// `YYYY-MM-DD`, inclusive.
    #[serde(default)]
    to: String,
    #[serde(default)]
    offset: i64,
    /// "email", "amount", "status" or newest first; `dir=asc` ascends.
    #[serde(default)]
    sort: String,
    #[serde(default)]
    dir: String,
}

impl FindQuery {
    fn filter(&self) -> OrderFilter<'_> {
        OrderFilter {
            status: Some(self.status.as_str()).filter(|v| !v.is_empty()),
            query: self.q.trim(),
            plan: Some(self.plan.as_str()).filter(|v| !v.is_empty()),
            from: day_start(&self.from),
            to: day_start(&self.to).map(|t| t + 86400),
        }
    }

    /// The list and CSV export share the same matching and ordering rules.
    pub(crate) fn matching(&self, store: &crate::store::Store) -> anyhow::Result<Vec<crate::store::Order>> {
        let mut all = store.search_orders_in(&self.filter(), 100_000, 0)?;
        if matches!(self.sort.as_str(), "email" | "amount" | "status" | "created") {
            all.sort_by(|a, b| {
                let order = match self.sort.as_str() {
                    "email" => a.email.cmp(&b.email),
                    "amount" => a.amount.cmp(&b.amount),
                    "status" => a.status.cmp(&b.status),
                    _ => a.created.cmp(&b.created),
                };
                if self.dir == "asc" {
                    order
                } else {
                    order.reverse()
                }
            });
        }
        Ok(all)
    }
}

/// Orders in a period, with totals for the whole match (not just the page).
async fn find_orders(State(s): State<AppState>, headers: HeaderMap, Query(q): Query<FindQuery>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let e = |err| ApiError::internal(lang, err);
    let all = q.matching(&s.store).map_err(e)?;
    let total = |status: &str| all.iter().filter(|o| o.status == status).map(|o| o.amount).sum::<i64>();
    let count = |status: &str| all.iter().filter(|o| o.status == status).count();
    let page: Vec<_> = all.iter().skip(q.offset.max(0) as usize).take(50).cloned().collect();
    Ok(Json(json!({
        "orders": crate::billing::orders_json(&page),
        "more": all.len() > q.offset.max(0) as usize + 50,
        "totals": {
            "count": all.len(),
            "paid": count("paid"), "paid_amount": total("paid"),
            "pending": count("pending"), "pending_amount": total("pending"),
            "refunded": count("refunded"), "refunded_amount": total("refunded"),
            "canceled": count("canceled"),
        },
    }))
    .into_response())
}

async fn order_detail(State(s): State<AppState>, headers: HeaderMap, Path(id): Path<String>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let e = |err| ApiError::internal(lang, err);
    let (order, account_id) = s.store.order(&id).map_err(e)?.ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))?;
    let previous = s.store.order_previous(&id).map_err(e)?;
    let history: Vec<Value> = s
        .store
        .audit_log(&id, 50)
        .map_err(e)?
        .into_iter()
        .filter(|a| a.detail.contains(&id) || a.target == id)
        .map(|a| json!({ "at": iso(a.at), "admin": a.admin, "action": a.action, "detail": a.detail }))
        .collect();
    Ok(Json(json!({
        "order": crate::billing::orders_json(std::slice::from_ref(&order))[0],
        "license": crate::billing::license_json(&s, account_id, lang)?,
        "replaced": previous.map(|p| json!({ "kind": p.kind, "seats": p.seats, "expires": iso(p.expires), "lifetime_seats": p.lifetime_seats })),
        "history": history,
    }))
    .into_response())
}

#[derive(Deserialize, Default)]
struct NoteBody {
    #[serde(default)]
    method: Option<String>,
    #[serde(default)]
    note: String,
}

/// Cancels a pending order (one the user won't pay, or a duplicate).
async fn cancel_order(State(s): State<AppState>, headers: HeaderMap, Path(id): Path<String>, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let me = admin(&s, &headers, lang)?;
    let req: NoteBody = if body.is_empty() { NoteBody::default() } else { parse(&body, lang)? };
    let e = |err| ApiError::internal(lang, err);
    let (order, _) = s.store.order(&id).map_err(e)?.ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))?;
    let note: String = if req.note.trim().is_empty() { order.note.clone() } else { req.note.chars().take(200).collect() };
    if order.status != "pending" || !s.store.update_order(&id, "pending", "canceled", None, &order.method, &note).map_err(e)? {
        return Err(ApiError::new(StatusCode::CONFLICT, "order_state", lang));
    }
    s.store.audit(&me, "order.cancel", &order.email, &format!("{id} {note}"), crate::now()).map_err(e)?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

/// Corrects how an order was paid, or its note, at any status.
async fn order_note(State(s): State<AppState>, headers: HeaderMap, Path(id): Path<String>, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let me = admin(&s, &headers, lang)?;
    let req: NoteBody = parse(&body, lang)?;
    let e = |err| ApiError::internal(lang, err);
    let (order, _) = s.store.order(&id).map_err(e)?.ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))?;
    let method: String = req.method.unwrap_or(order.method.clone()).chars().take(40).collect();
    let note: String = req.note.chars().take(200).collect();
    s.store.set_order_note(&id, &method, &note).map_err(e)?;
    s.store.audit(&me, "order.note", &order.email, &format!("{id} {method} {note}"), crate::now()).map_err(e)?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

// ---------------------------------------------------------------- summaries

#[derive(Debug, Clone, Default, Serialize)]
pub struct Period {
    pub period: String,
    pub signups: i64,
    /// Accounts whose first paid order falls in the period.
    pub new_paying: i64,
    pub orders: i64,
    pub revenue: i64,
    pub revenue_year: i64,
    pub revenue_lifetime: i64,
    pub upgrades: i64,
    pub refunds: i64,
    pub refund_amount: i64,
    pub active_accounts: i64,
    pub active_devices: i64,
    pub reports: i64,
    pub crashes: i64,
}

/// The last `count` months (`YYYY-MM`) or years (`YYYY`), newest first, Beijing time.
pub fn period_labels(by: &str, count: i64, now: i64) -> Vec<String> {
    let today = iso(now + TZ);
    let (mut y, mut m): (i64, i64) = (today[..4].parse().unwrap_or(1970), today[5..7].parse().unwrap_or(1));
    (0..count)
        .map(|_| {
            let label = if by == "year" { format!("{y:04}") } else { format!("{y:04}-{m:02}") };
            if by == "year" {
                y -= 1
            } else {
                m -= 1;
                if m == 0 {
                    m = 12;
                    y -= 1;
                }
            }
            label
        })
        .collect()
}

impl crate::store::Store {
    /// Month (`by = "month"`) or year totals for the given periods.
    pub fn summary(&self, by: &str, labels: &[String]) -> anyhow::Result<Vec<Period>> {
        let fmt = if by == "year" { "%Y" } else { "%Y-%m" };
        let at = |col: &str| format!("strftime('{fmt}', {col}, 'unixepoch', '+8 hours')");
        let at_day = format!("strftime('{fmt}', day * 86400, 'unixepoch', '+8 hours')");
        let mut rows: BTreeMap<String, Period> = labels.iter().map(|l| (l.clone(), Period { period: l.clone(), ..Default::default() })).collect();
        let db = self.db();
        let mut fill = |sql: String, apply: &dyn Fn(&mut Period, i64, i64, i64)| -> anyhow::Result<()> {
            let mut stmt = db.prepare(&sql)?;
            let it = stmt.query_map(params![], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, Option<i64>>(1)?.unwrap_or(0),
                    r.get::<_, Option<i64>>(2)?.unwrap_or(0),
                    r.get::<_, Option<i64>>(3)?.unwrap_or(0),
                ))
            })?;
            for row in it {
                let (p, a, b, c) = row?;
                if let Some(period) = rows.get_mut(&p) {
                    apply(period, a, b, c);
                }
            }
            Ok(())
        };
        fill(format!("SELECT {} AS p, COUNT(*), 0, 0 FROM accounts GROUP BY p", at("created")), &|p, a, _, _| p.signups = a)?;
        fill(format!("SELECT {} AS p, COUNT(*), SUM(amount), SUM(mode = 'upgrade') FROM orders WHERE status IN ('paid', 'refunded') AND paid_at IS NOT NULL GROUP BY p", at("paid_at")),
             &|p, a, b, c| { p.orders = a; p.revenue = b; p.upgrades = c; })?;
        fill(format!("SELECT {} AS p, SUM(CASE WHEN plan = 'year' THEN amount ELSE 0 END), SUM(CASE WHEN plan = 'lifetime' THEN amount ELSE 0 END), 0 FROM orders WHERE status IN ('paid', 'refunded') AND paid_at IS NOT NULL GROUP BY p", at("paid_at")),
             &|p, a, b, _| { p.revenue_year = a; p.revenue_lifetime = b; })?;
        fill(
            format!("SELECT {} AS p, COUNT(*), SUM(amount), 0 FROM orders WHERE status = 'refunded' AND paid_at IS NOT NULL GROUP BY p", at("paid_at")),
            &|p, a, b, _| {
                p.refunds = a;
                p.refund_amount = b;
            },
        )?;
        fill(format!("SELECT {} AS p, COUNT(*), 0, 0 FROM (SELECT account_id, MIN(paid_at) AS first FROM orders WHERE status = 'paid' AND paid_at IS NOT NULL GROUP BY account_id) GROUP BY p", at("first")),
             &|p, a, _, _| p.new_paying = a)?;
        fill(
            format!("SELECT {at_day} AS p, COUNT(DISTINCT account_id), COUNT(DISTINCT account_id || '/' || device_id), 0 FROM activity GROUP BY p"),
            &|p, a, b, _| {
                p.active_accounts = a;
                p.active_devices = b;
            },
        )?;
        fill(format!("SELECT {} AS p, COUNT(*), SUM(kind IN ('crash', 'core')), 0 FROM reports GROUP BY p", at("created")), &|p, a, b, _| {
            p.reports = a;
            p.crashes = b;
        })?;
        Ok(labels.iter().filter_map(|l| rows.remove(l)).collect())
    }
}

#[derive(Deserialize)]
struct SummaryQuery {
    #[serde(default = "month")]
    by: String,
    #[serde(default = "twelve")]
    count: i64,
}
fn month() -> String {
    "month".into()
}
fn twelve() -> i64 {
    12
}

async fn summary(State(s): State<AppState>, headers: HeaderMap, Query(q): Query<SummaryQuery>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let by = if q.by == "year" { "year" } else { "month" };
    let labels = period_labels(by, q.count.clamp(1, if by == "year" { 10 } else { 36 }), crate::now());
    let periods = s.store.summary(by, &labels).map_err(|e| ApiError::internal(lang, e))?;
    Ok(Json(json!({ "by": by, "periods": periods })).into_response())
}

// ---------------------------------------------------------------- replies

#[derive(Deserialize)]
struct ReplyBody {
    message: String,
    /// Optional new status after replying ("resolved" or "open").
    #[serde(default)]
    status: Option<String>,
}

impl crate::store::Store {
    pub fn report_replies(&self, report: &str) -> anyhow::Result<Vec<Value>> {
        let db = self.db();
        let mut stmt = db.prepare("SELECT at, admin, sent_to, message FROM report_replies WHERE report_id = ?1 ORDER BY at")?;
        let rows = stmt.query_map([report], |r| {
            Ok(json!({ "at": iso(r.get(0)?), "admin": r.get::<_, String>(1)?, "sent_to": r.get::<_, String>(2)?, "message": r.get::<_, String>(3)? }))
        })?;
        Ok(rows.collect::<Result<_, _>>()?)
    }
}

/// Emails an answer to the address on the report and keeps it with the report.
async fn reply(State(s): State<AppState>, headers: HeaderMap, Path(id): Path<String>, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let me = admin(&s, &headers, lang)?;
    let req: ReplyBody = parse(&body, lang)?;
    let e = |err| ApiError::internal(lang, err);
    let message: String = req.message.trim().chars().take(4000).collect();
    if message.is_empty() {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang));
    }
    let r = s.store.report(&id).map_err(e)?.ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))?;
    let to = if !r.contact.is_empty() { r.contact.clone() } else { r.email.clone().unwrap_or_default() };
    if to.is_empty() {
        return Err(ApiError::new(StatusCode::CONFLICT, "no_contact", lang));
    }
    let summary = if r.summary.is_empty() { r.id.clone() } else { r.summary.clone() };
    // The user reads it: write in the reply's language, not the admin's browser's.
    let mail_lang = if message.chars().any(|c| ('\u{4e00}'..='\u{9fff}').contains(&c)) { crate::mail::Lang::Zh } else { crate::mail::Lang::En };
    s.mailer.send(&to, crate::mail::Notice::ReportReply { report: r.id.clone(), summary, message: message.clone() }, mail_lang).await.map_err(e)?;
    let now = crate::now();
    s.store
        .db()
        .execute("INSERT INTO report_replies (report_id, at, admin, sent_to, message) VALUES (?1, ?2, ?3, ?4, ?5)", params![id, now, me, to, message])
        .map_err(|err| ApiError::internal(lang, err))?;
    if let Some(status) = req.status.as_deref().filter(|st| matches!(*st, "open" | "resolved" | "ignored")) {
        s.store.update_report(&id, status, &r.note).map_err(e)?;
    }
    s.store.audit(&me, "report.reply", &id, &to, now).map_err(e)?;
    Ok(Json(json!({ "sent_to": to })).into_response())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn days_and_periods_are_beijing_time() {
        for invalid in ["2026-02-29", "2026-02-31", "1900-02-29", "2026-04-31", "9223372036854775807-01-01", "0000-01-01"] {
            assert!(day_start(invalid).is_none(), "{invalid}");
        }
        assert!(day_start("2000-02-29").is_some());
        assert!(day_start("2024-02-29").is_some());
        // 2026-11-07 00:00 Beijing = 2026-11-06 16:00 UTC.
        assert_eq!(iso(day_start("2026-11-07").unwrap() + TZ), "2026-11-07T00:00:00Z");
        assert!(day_start("2026-13-01").is_none() && day_start("nope").is_none());
        // 2026-12-31 20:00 UTC is already January in Beijing.
        let now = day_start("2027-01-01").unwrap() + 4 * 3600;
        assert_eq!(period_labels("month", 3, now), ["2027-01", "2026-12", "2026-11"]);
        assert_eq!(period_labels("year", 2, now), ["2027", "2026"]);
    }
}

// ---------------------------------------------------------------- batch actions

#[derive(Deserialize)]
struct BatchBody {
    /// `orders`, `reports`, `accounts` or `devices`.
    kind: String,
    action: String,
    /// Order or report ids, account emails, or `email|device-id` for devices.
    ids: Vec<String>,
    #[serde(default)]
    note: String,
    /// `extend`: days added to each account's yearly or trial term.
    #[serde(default)]
    days: i64,
}

/// One action over many rows. Each row is checked on its own: the ones that can't take the
/// action are skipped with a reason, and the rest go ahead. Every change is audited.
///
/// - orders: `cancel` (pending), `delete` (anything but paid: refund a paid order first, so
///   revenue keeps its record)
/// - reports: `open`, `resolve`, `ignore`, `delete`
/// - accounts: `disable`, `enable`, `end_sessions`, `delete` (never an admin account), and
///   `extend` with `days` (1–3650) onto the yearly or trial term, from its end or from now
/// - devices: `remove`
async fn batch(State(s): State<AppState>, headers: HeaderMap, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let me = admin(&s, &headers, lang)?;
    let req: BatchBody = parse(&body, lang)?;
    if req.ids.is_empty() || req.ids.len() > 200 {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang));
    }
    let e = |err| ApiError::internal(lang, err);
    let now = crate::now();
    let note: String = req.note.chars().take(200).collect();
    let mut done = 0;
    let mut skipped: Vec<Value> = Vec::new();
    let mut skip = |id: &str, reason: &str| skipped.push(json!({ "id": id, "reason": reason }));
    for id in req.ids.iter().map(|i| i.trim()).filter(|i| !i.is_empty()) {
        match (req.kind.as_str(), req.action.as_str()) {
            ("orders", action @ ("cancel" | "delete")) => {
                let Some((order, _)) = s.store.order(id).map_err(e)? else {
                    skip(id, "not_found");
                    continue;
                };
                if action == "cancel" {
                    let note = if note.is_empty() { order.note.clone() } else { note.clone() };
                    if order.status != "pending" || !s.store.update_order(id, "pending", "canceled", None, &order.method, &note).map_err(e)? {
                        skip(id, "order_state");
                        continue;
                    }
                    s.store.audit(&me, "order.cancel", &order.email, &format!("{id} {note}"), now).map_err(e)?;
                } else {
                    if order.status == "paid" {
                        skip(id, "order_paid");
                        continue;
                    }
                    s.store.db().execute("DELETE FROM orders WHERE id = ?1 AND status != 'paid'", [id]).map_err(|err| ApiError::internal(lang, err))?;
                    s.store.audit(&me, "order.delete", &order.email, &format!("{id} {} {}", order.status, order.amount), now).map_err(e)?;
                }
            }
            ("reports", action @ ("open" | "resolve" | "ignore" | "delete")) => {
                let found = if action == "delete" {
                    s.store.delete_report(id).map_err(e)?
                } else {
                    let status = match action {
                        "resolve" => "resolved",
                        "ignore" => "ignored",
                        _ => "open",
                    };
                    s.store.db().execute("UPDATE reports SET status = ?2 WHERE id = ?1", params![id, status]).map_err(|err| ApiError::internal(lang, err))? > 0
                };
                if !found {
                    skip(id, "not_found");
                    continue;
                }
                s.store.audit(&me, if action == "delete" { "report.delete" } else { "report.update" }, id, action, now).map_err(e)?;
            }
            ("accounts", "extend") => {
                if !(1..=3650).contains(&req.days) {
                    return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang));
                }
                let Some(account) = s.store.account(&id.to_lowercase()).map_err(e)? else {
                    skip(id, "not_found");
                    continue;
                };
                if !s.store.extend_license(account.id, req.days, now).map_err(e)? {
                    skip(id, "no_term");
                    continue;
                }
                s.store.audit(&me, "license.extend", &account.email, &format!("+{} days {}", req.days, note), now).map_err(e)?;
            }
            ("accounts", action @ ("disable" | "enable" | "end_sessions" | "delete")) => {
                let email = id.to_lowercase();
                let Some(account) = s.store.account(&email).map_err(e)? else {
                    skip(id, "not_found");
                    continue;
                };
                if account.email == me || (action != "end_sessions" && action != "enable" && s.config.admin_emails.contains(&account.email)) {
                    skip(id, "admin_account");
                    continue;
                }
                match action {
                    "disable" | "enable" => s.store.set_disabled(account.id, action == "disable").map_err(e)?,
                    "end_sessions" => {
                        s.store.end_sessions(account.id).map_err(e)?;
                    }
                    _ => s.store.delete_account(account.id, &account.email).map_err(e)?,
                }
                let audit = match action {
                    "disable" => "account.disable",
                    "enable" => "account.enable",
                    "end_sessions" => "sessions.end",
                    _ => "account.delete",
                };
                s.store.audit(&me, audit, &account.email, &note, now).map_err(e)?;
            }
            ("devices", "remove") => {
                let Some((email, device)) = id.split_once('|') else {
                    skip(id, "bad_request");
                    continue;
                };
                let Some(account) = s.store.account(&email.to_lowercase()).map_err(e)? else {
                    skip(id, "not_found");
                    continue;
                };
                if !s.store.delete_device(account.id, device).map_err(e)? {
                    skip(id, "not_found");
                    continue;
                }
                s.store.audit(&me, "device.remove", &account.email, device, now).map_err(e)?;
            }
            _ => return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang)),
        }
        done += 1;
    }
    Ok(Json(json!({ "done": done, "skipped": skipped })).into_response())
}

// ---------------------------------------------------------------- system

/// What the service is running with, for the console's system page. Read-only: these come
/// from the environment (see server/README.md), so changing one means a restart.
async fn system(State(s): State<AppState>, headers: HeaderMap) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let e = |err| ApiError::internal(lang, err);
    let db = s.store.db();
    let count = |sql: &str| db.query_row(sql, [], |r| r.get::<_, i64>(0));
    let bytes = count("SELECT page_count * page_size FROM pragma_page_count(), pragma_page_size()").map_err(e)?;
    let counts = json!({
        "accounts": count("SELECT COUNT(*) FROM accounts").map_err(e)?,
        "devices": count("SELECT COUNT(*) FROM devices").map_err(e)?,
        "orders": count("SELECT COUNT(*) FROM orders").map_err(e)?,
        "reports": count("SELECT COUNT(*) FROM reports").map_err(e)?,
        "report_bytes": count("SELECT COALESCE(SUM(file_size), 0) FROM reports").map_err(e)?,
        "audit": count("SELECT COUNT(*) FROM audit").map_err(e)?,
    });
    drop(db);
    let mail = match &s.mailer {
        crate::mail::Mailer::Smtp { .. } => "smtp",
        crate::mail::Mailer::Log => "log",
        crate::mail::Mailer::Memory(_) => "memory",
    };
    Ok(Json(json!({
        "version": env!("CARGO_PKG_VERSION"),
        "admins": s.config.admin_emails,
        "trial_days": s.config.trial_seconds / 86400,
        "payment_note": s.config.payment_note,
        "mail": mail,
        "captcha": s.config.turnstile.is_some(),
        "database_bytes": bytes,
        "counts": counts,
        "now": iso(crate::now()),
    }))
    .into_response())
}
