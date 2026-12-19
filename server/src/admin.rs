//! The admin API behind the console page: accounts, licenses, devices, orders and an audit
//! log. Admins are the addresses in ADMIN_EMAILS, signed in like everyone else.

use axum::body::Bytes;
use axum::extract::{Path, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::IntoResponse;
use axum::routing::{delete, get, post};
use axum::{Json, Router};
use serde::Deserialize;
use serde_json::{json, Value};

use crate::account::{iso, lang, parse, ApiError, ApiResult, AppState, Service};
use crate::billing;
use crate::mail::Lang;
use crate::store::Account;

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/v1/admin/stats", get(stats))
        .route("/v1/admin/accounts", get(accounts))
        .route("/v1/admin/accounts/{email}", get(account))
        .route("/v1/admin/accounts/{email}/license", post(set_license))
        .route("/v1/admin/accounts/{email}/disabled", post(set_disabled))
        .route("/v1/admin/accounts/{email}/devices/{id}", delete(remove_device))
        .route("/v1/admin/accounts/{email}/sessions", delete(end_sessions))
        .route("/v1/admin/accounts/{email}/note", post(set_note))
        .route("/v1/admin/accounts/{email}/orders", post(record_payment))
        .route("/v1/admin/orders.csv", get(orders_csv))
        .route("/v1/admin/orders", get(orders))
        .route("/v1/admin/orders/{id}/paid", post(mark_paid))
        .route("/v1/admin/orders/{id}/refund", post(refund))
        .route("/v1/admin/audit", get(audit))
}

/// The admin's address, or 403 for everyone else.
pub(crate) fn admin(s: &Service, headers: &HeaderMap, lang: Lang) -> Result<String, ApiError> {
    let (_, account) = s.signed_in(headers, lang)?;
    if s.config.admin_emails.contains(&account.email) {
        Ok(account.email)
    } else {
        Err(ApiError::new(StatusCode::FORBIDDEN, "forbidden", lang))
    }
}

fn target(s: &Service, email: &str, lang: Lang) -> Result<Account, ApiError> {
    s.store
        .account(&email.trim().to_lowercase())
        .map_err(|e| ApiError::internal(lang, e))?
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))
}

fn log(s: &Service, admin: &str, action: &str, target: &str, detail: &str, lang: Lang) -> Result<(), ApiError> {
    s.store.audit(admin, action, target, detail, crate::now()).map_err(|e| ApiError::internal(lang, e))
}

#[derive(Deserialize, Default)]
struct ListQuery {
    #[serde(default)]
    q: String,
    #[serde(default)]
    status: Option<String>,
    #[serde(default)]
    offset: i64,
    /// Account list only: a column for `store::account_order`; `dir=asc` ascends.
    #[serde(default)]
    sort: String,
    #[serde(default)]
    dir: String,
}

async fn stats(State(s): State<AppState>, headers: HeaderMap) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let now = crate::now();
    let stats = s.store.stats(now).map_err(|e| ApiError::internal(lang, e))?;
    // Everything that waits on the admin, so the bell reads the same on every page.
    let mut body = json!(stats);
    body["guard_pending"] = json!(crate::guard::pending_hosts(&s.store, now).map_err(|e| ApiError::internal(lang, e))?);
    body["guard_services"] = json!(crate::guard::pending_services(&s.store, now).map_err(|e| ApiError::internal(lang, e))?);
    Ok(Json(body).into_response())
}

async fn accounts(State(s): State<AppState>, headers: HeaderMap, Query(q): Query<ListQuery>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let filter = q.status.as_deref().unwrap_or("");
    let order = crate::store::account_order(&q.sort, q.dir == "asc");
    let rows = s.store.list_accounts_by(q.q.trim(), filter, crate::now(), 51, q.offset.max(0), &order).map_err(|e| ApiError::internal(lang, e))?;
    let more = rows.len() > 50;
    let rows: Vec<Value> = rows
        .into_iter()
        .map(|r| {
            json!({
                "email": r.email, "created": iso(r.created), "disabled": r.disabled, "kind": r.kind, "seats": r.seats,
                "expires": r.expires.map(iso), "devices": r.devices,
                "lifetime": r.kind.as_deref() == Some("paid") && r.expires.is_some_and(|e| e >= billing::LIFETIME_EXPIRES),
                "last_seen": r.last_seen.map(iso), "mac": r.mac.map(|m| m.trim_matches([' ', '·']).to_string()).filter(|m| !m.is_empty()),
                "state": r.state, "paid": r.paid, "app_version": r.app_version,
            })
        })
        .take(50)
        .collect();
    Ok(Json(json!({ "accounts": rows, "more": more })).into_response())
}

async fn account(State(s): State<AppState>, headers: HeaderMap, Path(email): Path<String>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let a = target(&s, &email, lang)?;
    let now = crate::now();
    let devices: Vec<Value> = s
        .store
        .devices(a.id, now)
        .map_err(|e| ApiError::internal(lang, e))?
        .into_iter()
        .map(|d| json!({ "id": d.id, "name": d.name, "kind": d.kind, "last": iso(d.last), "model": d.model, "os": d.os, "created": iso(d.created) }))
        .collect();
    let orders = s.store.orders_for(a.id).map_err(|e| ApiError::internal(lang, e))?;
    let filter = crate::reports::ReportFilter { account_id: Some(a.id), ..Default::default() };
    let reports: Vec<Value> = s.store.list_reports(&filter, 20, 0).map_err(|e| ApiError::internal(lang, e))?.iter().map(crate::reports::report_json).collect();
    let history: Vec<Value> = s
        .store
        .audit_log(&a.email, 20)
        .map_err(|e| ApiError::internal(lang, e))?
        .into_iter()
        .filter(|e| e.target == a.email)
        .map(|e| json!({ "at": iso(e.at), "admin": e.admin, "action": e.action, "detail": e.detail }))
        .collect();
    let versions: std::collections::HashMap<String, String> = s
        .store
        .db()
        .prepare("SELECT id, app_version FROM devices WHERE account_id = ?1")
        .and_then(|mut st| st.query_map([a.id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?.collect())
        .map_err(|e| ApiError::internal(lang, e))?;
    let devices: Vec<Value> = devices
        .into_iter()
        .map(|mut d| {
            if let Some(v) = d["id"].as_str().and_then(|id| versions.get(id)) {
                d["app_version"] = json!(v);
            }
            d
        })
        .collect();
    let active_days = s.store.active_days(a.id, 30, now).map_err(|e| ApiError::internal(lang, e))?;
    Ok(Json(json!({
        "state": s.store.license_state(a.id, now).map_err(|e| ApiError::internal(lang, e))?,
        "email": a.email, "created": iso(a.created), "disabled": a.disabled,
        "key": { "tail": a.key_tail, "issued": iso(a.key_issued) },
        "note": s.store.note(a.id).map_err(|e| ApiError::internal(lang, e))?,
        "license": billing::license_json(&s, a.id, lang)?,
        "devices": devices,
        "orders": billing::orders_json(&orders),
        "reports": reports,
        "history": history,
        "active_days_30": active_days,
    }))
    .into_response())
}

#[derive(Deserialize)]
struct LicenseBody {
    kind: String,
    seats: i64,
    /// Unix seconds.
    expires: i64,
    /// Lifetime seats; kept as they are when left out.
    #[serde(default)]
    lifetime_seats: Option<i64>,
}

async fn set_license(State(s): State<AppState>, headers: HeaderMap, Path(email): Path<String>, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let me = admin(&s, &headers, lang)?;
    let req: LicenseBody = parse(&body, lang)?;
    if !matches!(req.kind.as_str(), "trial" | "paid")
        || !(0..=20).contains(&req.seats)
        || req.expires < 0
        || (req.seats > 0 && req.expires == 0)
        || req.lifetime_seats.is_some_and(|n| !(0..=50).contains(&n))
    {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang));
    }
    let a = target(&s, &email, lang)?;
    let now = crate::now();
    let (before, license) = s
        .store
        .edit_license(a.id, now, |license| {
            license.kind = req.kind;
            license.seats = req.seats;
            license.expires = req.expires;
            if let Some(seats) = req.lifetime_seats {
                license.lifetime_seats = seats;
            }
        })
        .map_err(|e| ApiError::internal(lang, e))?;
    log(
        &s,
        &me,
        "license.set",
        &a.email,
        &format!(
            "{} {}×{} +∞×{} → {} {}×{} +∞×{}",
            iso(before.expires),
            before.kind,
            before.seats,
            before.lifetime_seats,
            iso(license.expires),
            license.kind,
            license.seats,
            license.lifetime_seats
        ),
        lang,
    )?;
    Ok(Json(billing::license_json(&s, a.id, lang)?).into_response())
}

#[derive(Deserialize)]
struct DisabledBody {
    disabled: bool,
}

async fn set_disabled(State(s): State<AppState>, headers: HeaderMap, Path(email): Path<String>, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let me = admin(&s, &headers, lang)?;
    let req: DisabledBody = parse(&body, lang)?;
    let a = target(&s, &email, lang)?;
    if a.email == me {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang));
    }
    s.store.set_disabled(a.id, req.disabled).map_err(|e| ApiError::internal(lang, e))?;
    log(&s, &me, if req.disabled { "account.disable" } else { "account.enable" }, &a.email, "", lang)?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

async fn remove_device(State(s): State<AppState>, headers: HeaderMap, Path((email, id)): Path<(String, String)>) -> ApiResult {
    let lang = lang(&headers);
    let me = admin(&s, &headers, lang)?;
    let a = target(&s, &email, lang)?;
    if !s.store.delete_device(a.id, &id).map_err(|e| ApiError::internal(lang, e))? {
        return Err(ApiError::new(StatusCode::NOT_FOUND, "not_found", lang));
    }
    log(&s, &me, "device.remove", &a.email, &id, lang)?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

#[derive(Deserialize)]
struct NoteBody {
    note: String,
}

/// A private note about the account, visible only in the console.
async fn set_note(State(s): State<AppState>, headers: HeaderMap, Path(email): Path<String>, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let me = admin(&s, &headers, lang)?;
    let req: NoteBody = parse(&body, lang)?;
    let a = target(&s, &email, lang)?;
    let note: String = req.note.chars().filter(|c| !c.is_control() || *c == '\n').take(500).collect();
    s.store.set_note(a.id, note.trim()).map_err(|e| ApiError::internal(lang, e))?;
    log(&s, &me, "account.note", &a.email, "", lang)?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

#[derive(Deserialize)]
struct RecordBody {
    seats: i64,
    #[serde(default = "billing::default_plan")]
    plan: String,
    #[serde(default = "billing::default_mode")]
    mode: String,
    #[serde(default)]
    method: String,
    #[serde(default)]
    note: String,
}

/// Records a payment taken outside the site (bank transfer, cash) as a paid order and
/// applies it, so it shows in the books and the user's order list like any other.
async fn record_payment(State(s): State<AppState>, headers: HeaderMap, Path(email): Path<String>, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let me = admin(&s, &headers, lang)?;
    let req: RecordBody = parse(&body, lang)?;
    let a = target(&s, &email, lang)?;
    let now = crate::now();
    let (current, revision) = s.store.license_quote(a.id, now, s.config.trial_seconds).map_err(|e| ApiError::internal(lang, e))?;
    let amount = billing::quote(&current, &req.plan, req.seats, &req.mode, now).map_err(|code| ApiError::new(StatusCode::BAD_REQUEST, code, lang))?;
    let id = billing::new_order_id(now);
    let method: String = req.method.chars().take(40).collect();
    let note: String = req.note.chars().take(200).collect();
    s.store
        .create_order(&id, a.id, &req.plan, &req.mode, req.seats, amount, billing::CURRENCY, now, Some(revision))
        .map_err(|e| ApiError::internal(lang, e))?;
    let Some(license) = s.store.settle_order(&id, Some(&method), &note, now, s.config.trial_seconds).map_err(|e| ApiError::internal(lang, e))? else {
        // The license changed between quoting and settling (an upgrade is priced against one
        // revision): the order made for this record is not left pending in the account's list.
        s.store
            .update_order(&id, "pending", "canceled", None, &method, "license changed while recording; record again")
            .map_err(|e| ApiError::internal(lang, e))?;
        return Err(ApiError::new(StatusCode::CONFLICT, "order_state", lang));
    };
    log(&s, &me, "order.record", &a.email, &format!("{id} {amount} {method}"), lang)?;
    if let Err(e) = s.mailer.send(&a.email, billing::paid_notice(&license), lang).await {
        tracing::warn!("license notice failed: {e:#}");
    }
    Ok((StatusCode::CREATED, Json(json!({ "order_id": id, "license": billing::license_json(&s, a.id, lang)? }))).into_response())
}

async fn end_sessions(State(s): State<AppState>, headers: HeaderMap, Path(email): Path<String>) -> ApiResult {
    let lang = lang(&headers);
    let me = admin(&s, &headers, lang)?;
    let a = target(&s, &email, lang)?;
    let n = s.store.end_sessions(a.id).map_err(|e| ApiError::internal(lang, e))?;
    log(&s, &me, "sessions.end", &a.email, &n.to_string(), lang)?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

/// Every order matching the filter, as CSV for bookkeeping.
async fn orders_csv(State(s): State<AppState>, headers: HeaderMap, Query(q): Query<crate::manage::FindQuery>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let orders = q.matching(&s.store).map_err(|e| ApiError::internal(lang, e))?;
    let cell = |v: &str| {
        // Quote, and defuse spreadsheet formulas.
        let v = if v.starts_with(['=', '+', '-', '@']) { format!("'{v}") } else { v.to_string() };
        format!("\"{}\"", v.replace('"', "\"\""))
    };
    let mut out = String::from("\u{feff}order,email,plan,seats,amount_yuan,currency,status,created,paid_at,method,note\n");
    for o in &orders {
        let row = [
            o.id.clone(),
            o.email.clone(),
            o.plan.clone(),
            o.seats.to_string(),
            format!("{:.2}", o.amount as f64 / 100.0),
            o.currency.clone(),
            o.status.clone(),
            iso(o.created),
            o.paid_at.map(iso).unwrap_or_default(),
            o.method.clone(),
            o.note.clone(),
        ];
        out += &row.iter().map(|v| cell(v)).collect::<Vec<_>>().join(",");
        out.push('\n');
    }
    Ok((
        [
            (axum::http::header::CONTENT_TYPE, "text/csv; charset=utf-8"),
            (axum::http::header::CONTENT_DISPOSITION, "attachment; filename=\"sluice-orders.csv\""),
        ],
        out,
    )
        .into_response())
}

async fn orders(State(s): State<AppState>, headers: HeaderMap, Query(q): Query<ListQuery>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let status = q.status.filter(|v| !v.is_empty());
    let orders = s.store.search_orders(status.as_deref(), q.q.trim(), 51, q.offset.max(0)).map_err(|e| ApiError::internal(lang, e))?;
    let more = orders.len() > 50;
    Ok(Json(json!({ "orders": billing::orders_json(&orders[..orders.len().min(50)]), "more": more })).into_response())
}

#[derive(Deserialize, Default)]
struct OrderAction {
    #[serde(default)]
    method: String,
    #[serde(default)]
    note: String,
}

async fn mark_paid(State(s): State<AppState>, headers: HeaderMap, Path(id): Path<String>, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let me = admin(&s, &headers, lang)?;
    let req: OrderAction = if body.is_empty() { OrderAction::default() } else { parse(&body, lang)? };
    let (order, account_id) =
        s.store.order(&id).map_err(|e| ApiError::internal(lang, e))?.ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))?;
    if order.status != "pending" {
        return Err(ApiError::new(StatusCode::CONFLICT, "order_state", lang));
    }
    let now = crate::now();
    let method: String = req.method.chars().take(40).collect();
    let note: String = req.note.chars().take(200).collect();
    let license = s
        .store
        .settle_order(&id, Some(&method), &note, now, s.config.trial_seconds)
        .map_err(|e| ApiError::internal(lang, e))?
        .ok_or_else(|| ApiError::new(StatusCode::CONFLICT, "order_state", lang))?;
    log(&s, &me, "order.paid", &order.email, &format!("{id} {} {}", order.amount, method), lang)?;
    if let Err(e) = s.mailer.send(&order.email, billing::paid_notice(&license), lang).await {
        tracing::warn!("license notice failed: {e:#}");
    }
    Ok(Json(billing::license_json(&s, account_id, lang)?).into_response())
}

async fn refund(State(s): State<AppState>, headers: HeaderMap, Path(id): Path<String>, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let me = admin(&s, &headers, lang)?;
    let req: OrderAction = if body.is_empty() { OrderAction::default() } else { parse(&body, lang)? };
    let (order, account_id) =
        s.store.order(&id).map_err(|e| ApiError::internal(lang, e))?.ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))?;
    if order.status != "paid" {
        return Err(ApiError::new(StatusCode::CONFLICT, "order_state", lang));
    }
    let now = crate::now();
    let note: String = req.note.chars().take(200).collect();
    if s.store.settle_order(&id, None, &note, now, s.config.trial_seconds).map_err(|e| ApiError::internal(lang, e))?.is_none() {
        return Err(ApiError::new(StatusCode::CONFLICT, "refund_conflict", lang));
    }
    log(&s, &me, "order.refund", &order.email, &id, lang)?;
    Ok(Json(billing::license_json(&s, account_id, lang)?).into_response())
}

async fn audit(State(s): State<AppState>, headers: HeaderMap, Query(q): Query<ListQuery>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let entries = s.store.audit_page(q.q.trim(), 201, q.offset.max(0)).map_err(|e| ApiError::internal(lang, e))?;
    let more = entries.len() > 200;
    let entries: Vec<Value> = entries
        .into_iter()
        .take(200)
        .map(|e| json!({ "at": iso(e.at), "admin": e.admin, "action": e.action, "target": e.target, "detail": e.detail }))
        .collect();
    Ok(Json(json!({ "entries": entries, "more": more })).into_response())
}
