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

use crate::account::{iso, lang, parse, ApiError, ApiResult, AppState, Service};
use crate::mail::Lang;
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
}

fn admin(s: &Service, headers: &HeaderMap, lang: Lang) -> Result<String, ApiError> {
    let (_, account) = s.signed_in(headers, lang)?;
    if s.config.admin_emails.contains(&account.email) { Ok(account.email) } else { Err(ApiError::new(StatusCode::FORBIDDEN, "forbidden", lang)) }
}

/// `YYYY-MM-DD` (Beijing) to the Unix second the day starts.
pub fn day_start(date: &str) -> Option<i64> {
    let mut parts = date.trim().splitn(3, '-').map(|p| p.parse::<i64>().ok());
    let (y, m, d) = (parts.next()??, parts.next()??, parts.next()??);
    if !(1..=12).contains(&m) || !(1..=31).contains(&d) { return None; }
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
struct FindQuery {
    #[serde(default)] status: String,
    #[serde(default)] q: String,
    #[serde(default)] plan: String,
    /// `YYYY-MM-DD`, inclusive.
    #[serde(default)] from: String,
    /// `YYYY-MM-DD`, inclusive.
    #[serde(default)] to: String,
    #[serde(default)] offset: i64,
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
}

/// Orders in a period, with totals for the whole match (not just the page).
async fn find_orders(State(s): State<AppState>, headers: HeaderMap, Query(q): Query<FindQuery>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let e = |err| ApiError::internal(lang, err);
    let all = s.store.search_orders_in(&q.filter(), 100_000, 0).map_err(e)?;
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
    })).into_response())
}

async fn order_detail(State(s): State<AppState>, headers: HeaderMap, Path(id): Path<String>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let e = |err| ApiError::internal(lang, err);
    let (order, account_id) = s.store.order(&id).map_err(e)?.ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))?;
    let previous = s.store.order_previous(&id).map_err(e)?;
    let history: Vec<Value> = s.store.audit_log(&id, 50).map_err(e)?.into_iter()
        .filter(|a| a.detail.contains(&id) || a.target == id)
        .map(|a| json!({ "at": iso(a.at), "admin": a.admin, "action": a.action, "detail": a.detail })).collect();
    Ok(Json(json!({
        "order": crate::billing::orders_json(std::slice::from_ref(&order))[0],
        "license": crate::billing::license_json(&s, account_id, lang)?,
        "replaced": previous.map(|p| json!({ "kind": p.kind, "seats": p.seats, "expires": iso(p.expires), "lifetime_seats": p.lifetime_seats })),
        "history": history,
    })).into_response())
}

#[derive(Deserialize, Default)]
struct NoteBody {
    #[serde(default)] method: Option<String>,
    #[serde(default)] note: String,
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
    (0..count).map(|_| {
        let label = if by == "year" { format!("{y:04}") } else { format!("{y:04}-{m:02}") };
        if by == "year" { y -= 1 } else { m -= 1; if m == 0 { m = 12; y -= 1; } }
        label
    }).collect()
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
            let it = stmt.query_map(params![], |r| Ok((r.get::<_, String>(0)?, r.get::<_, Option<i64>>(1)?.unwrap_or(0), r.get::<_, Option<i64>>(2)?.unwrap_or(0), r.get::<_, Option<i64>>(3)?.unwrap_or(0))))?;
            for row in it {
                let (p, a, b, c) = row?;
                if let Some(period) = rows.get_mut(&p) { apply(period, a, b, c); }
            }
            Ok(())
        };
        fill(format!("SELECT {} AS p, COUNT(*), 0, 0 FROM accounts GROUP BY p", at("created")), &|p, a, _, _| p.signups = a)?;
        fill(format!("SELECT {} AS p, COUNT(*), SUM(amount), SUM(mode = 'upgrade') FROM orders WHERE status IN ('paid', 'refunded') AND paid_at IS NOT NULL GROUP BY p", at("paid_at")),
             &|p, a, b, c| { p.orders = a; p.revenue = b; p.upgrades = c; })?;
        fill(format!("SELECT {} AS p, SUM(CASE WHEN plan = 'year' THEN amount ELSE 0 END), SUM(CASE WHEN plan = 'lifetime' THEN amount ELSE 0 END), 0 FROM orders WHERE status IN ('paid', 'refunded') AND paid_at IS NOT NULL GROUP BY p", at("paid_at")),
             &|p, a, b, _| { p.revenue_year = a; p.revenue_lifetime = b; })?;
        fill(format!("SELECT {} AS p, COUNT(*), SUM(amount), 0 FROM orders WHERE status = 'refunded' AND paid_at IS NOT NULL GROUP BY p", at("paid_at")),
             &|p, a, b, _| { p.refunds = a; p.refund_amount = b; })?;
        fill(format!("SELECT {} AS p, COUNT(*), 0, 0 FROM (SELECT account_id, MIN(paid_at) AS first FROM orders WHERE status = 'paid' AND paid_at IS NOT NULL GROUP BY account_id) GROUP BY p", at("first")),
             &|p, a, _, _| p.new_paying = a)?;
        fill(format!("SELECT {at_day} AS p, COUNT(DISTINCT account_id), COUNT(DISTINCT account_id || '/' || device_id), 0 FROM activity GROUP BY p"),
             &|p, a, b, _| { p.active_accounts = a; p.active_devices = b; })?;
        fill(format!("SELECT {} AS p, COUNT(*), SUM(kind IN ('crash', 'core')), 0 FROM reports GROUP BY p", at("created")),
             &|p, a, b, _| { p.reports = a; p.crashes = b; })?;
        Ok(labels.iter().filter_map(|l| rows.remove(l)).collect())
    }
}

#[derive(Deserialize)]
struct SummaryQuery {
    #[serde(default = "month")] by: String,
    #[serde(default = "twelve")] count: i64,
}
fn month() -> String { "month".into() }
fn twelve() -> i64 { 12 }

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
    #[serde(default)] status: Option<String>,
}

impl crate::store::Store {
    pub fn report_replies(&self, report: &str) -> anyhow::Result<Vec<Value>> {
        let db = self.db();
        let mut stmt = db.prepare("SELECT at, admin, sent_to, message FROM report_replies WHERE report_id = ?1 ORDER BY at")?;
        let rows = stmt.query_map([report], |r| Ok(json!({ "at": iso(r.get(0)?), "admin": r.get::<_, String>(1)?, "sent_to": r.get::<_, String>(2)?, "message": r.get::<_, String>(3)? })))?;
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
    if message.is_empty() { return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang)); }
    let r = s.store.report(&id).map_err(e)?.ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))?;
    let to = if !r.contact.is_empty() { r.contact.clone() } else { r.email.clone().unwrap_or_default() };
    if to.is_empty() { return Err(ApiError::new(StatusCode::CONFLICT, "no_contact", lang)); }
    let summary = if r.summary.is_empty() { r.id.clone() } else { r.summary.clone() };
    // The user reads it: write in the reply's language, not the admin's browser's.
    let mail_lang = if message.chars().any(|c| ('\u{4e00}'..='\u{9fff}').contains(&c)) { crate::mail::Lang::Zh } else { crate::mail::Lang::En };
    s.mailer.send(&to, crate::mail::Notice::ReportReply { report: r.id.clone(), summary, message: message.clone() }, mail_lang).await.map_err(e)?;
    let now = crate::now();
    s.store.db().execute("INSERT INTO report_replies (report_id, at, admin, sent_to, message) VALUES (?1, ?2, ?3, ?4, ?5)", params![id, now, me, to, message]).map_err(|err| ApiError::internal(lang, err))?;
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
        // 2026-11-07 00:00 Beijing = 2026-11-06 16:00 UTC.
        assert_eq!(iso(day_start("2026-11-07").unwrap() + TZ), "2026-11-07T00:00:00Z");
        assert!(day_start("2026-13-01").is_none() && day_start("nope").is_none());
        // 2026-12-31 20:00 UTC is already January in Beijing.
        let now = day_start("2027-01-01").unwrap() + 4 * 3600;
        assert_eq!(period_labels("month", 3, now), ["2027-01", "2026-12", "2026-11"]);
        assert_eq!(period_labels("year", 2, now), ["2027", "2026"]);
    }
}
