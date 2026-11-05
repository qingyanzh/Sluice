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
use crate::store::{Account, License};

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/v1/admin/stats", get(stats))
        .route("/v1/admin/accounts", get(accounts))
        .route("/v1/admin/accounts/{email}", get(account))
        .route("/v1/admin/accounts/{email}/license", post(set_license))
        .route("/v1/admin/accounts/{email}/disabled", post(set_disabled))
        .route("/v1/admin/accounts/{email}/devices/{id}", delete(remove_device))
        .route("/v1/admin/orders", get(orders))
        .route("/v1/admin/orders/{id}/paid", post(mark_paid))
        .route("/v1/admin/orders/{id}/refund", post(refund))
        .route("/v1/admin/audit", get(audit))
}

/// The admin's address, or 403 for everyone else.
fn admin(s: &Service, headers: &HeaderMap, lang: Lang) -> Result<String, ApiError> {
    let (_, account) = s.signed_in(headers, lang)?;
    if s.config.admin_emails.contains(&account.email) { Ok(account.email) } else { Err(ApiError::new(StatusCode::FORBIDDEN, "forbidden", lang)) }
}

fn target(s: &Service, email: &str, lang: Lang) -> Result<Account, ApiError> {
    s.store.account(&email.trim().to_lowercase()).map_err(|e| ApiError::internal(lang, e))?
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))
}

fn log(s: &Service, admin: &str, action: &str, target: &str, detail: &str, lang: Lang) -> Result<(), ApiError> {
    s.store.audit(admin, action, target, detail, crate::now()).map_err(|e| ApiError::internal(lang, e))
}

#[derive(Deserialize, Default)]
struct ListQuery {
    #[serde(default)] q: String,
    #[serde(default)] status: Option<String>,
    #[serde(default)] offset: i64,
}

async fn stats(State(s): State<AppState>, headers: HeaderMap) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let stats = s.store.stats(crate::now()).map_err(|e| ApiError::internal(lang, e))?;
    Ok(Json(json!(stats)).into_response())
}

async fn accounts(State(s): State<AppState>, headers: HeaderMap, Query(q): Query<ListQuery>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let rows = s.store.list_accounts(q.q.trim(), 50, q.offset.max(0)).map_err(|e| ApiError::internal(lang, e))?;
    let rows: Vec<Value> = rows.into_iter().map(|r| json!({
        "email": r.email, "created": iso(r.created), "disabled": r.disabled, "kind": r.kind, "seats": r.seats,
        "expires": r.expires.map(iso), "devices": r.devices,
    })).collect();
    Ok(Json(json!({ "accounts": rows })).into_response())
}

async fn account(State(s): State<AppState>, headers: HeaderMap, Path(email): Path<String>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let a = target(&s, &email, lang)?;
    let now = crate::now();
    let devices: Vec<Value> = s.store.devices(a.id, now).map_err(|e| ApiError::internal(lang, e))?
        .into_iter().map(|d| json!({ "id": d.id, "name": d.name, "kind": d.kind, "last": iso(d.last) })).collect();
    let orders = s.store.orders_for(a.id).map_err(|e| ApiError::internal(lang, e))?;
    Ok(Json(json!({
        "email": a.email, "created": iso(a.created), "disabled": a.disabled,
        "key": { "tail": a.key_tail, "issued": iso(a.key_issued) },
        "license": billing::license_json(&s, a.id, lang)?,
        "devices": devices,
        "orders": billing::orders_json(&orders),
    })).into_response())
}

#[derive(Deserialize)]
struct LicenseBody {
    kind: String,
    seats: i64,
    /// Unix seconds.
    expires: i64,
}

async fn set_license(State(s): State<AppState>, headers: HeaderMap, Path(email): Path<String>, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let me = admin(&s, &headers, lang)?;
    let req: LicenseBody = parse(&body, lang)?;
    if !matches!(req.kind.as_str(), "trial" | "paid") || !(1..=20).contains(&req.seats) || req.expires <= 0 {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang));
    }
    let a = target(&s, &email, lang)?;
    let now = crate::now();
    let before = s.store.ensure_license(a.id, now, s.config.trial_seconds).map_err(|e| ApiError::internal(lang, e))?;
    let license = License { kind: req.kind, seats: req.seats, expires: req.expires };
    s.store.set_license(a.id, &license, now).map_err(|e| ApiError::internal(lang, e))?;
    log(&s, &me, "license.set", &a.email, &format!("{} {}×{} → {} {}×{}", iso(before.expires), before.kind, before.seats, iso(license.expires), license.kind, license.seats), lang)?;
    Ok(Json(billing::license_json(&s, a.id, lang)?).into_response())
}

#[derive(Deserialize)]
struct DisabledBody { disabled: bool }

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

async fn orders(State(s): State<AppState>, headers: HeaderMap, Query(q): Query<ListQuery>) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let status = q.status.filter(|v| !v.is_empty());
    let orders = s.store.list_orders(status.as_deref(), 50, q.offset.max(0)).map_err(|e| ApiError::internal(lang, e))?;
    Ok(Json(json!({ "orders": billing::orders_json(&orders) })).into_response())
}

#[derive(Deserialize, Default)]
struct OrderAction {
    #[serde(default)] method: String,
    #[serde(default)] note: String,
}

async fn mark_paid(State(s): State<AppState>, headers: HeaderMap, Path(id): Path<String>, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let me = admin(&s, &headers, lang)?;
    let req: OrderAction = if body.is_empty() { OrderAction::default() } else { parse(&body, lang)? };
    let (order, account_id) = s.store.order(&id).map_err(|e| ApiError::internal(lang, e))?
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))?;
    if order.status != "pending" {
        return Err(ApiError::new(StatusCode::CONFLICT, "order_state", lang));
    }
    let now = crate::now();
    let method: String = req.method.chars().take(40).collect();
    let note: String = req.note.chars().take(200).collect();
    s.store.update_order(&id, "paid", Some(now), &method, &note).map_err(|e| ApiError::internal(lang, e))?;
    let license = billing::apply_payment(&s, account_id, order.seats, now).map_err(|e| ApiError::internal(lang, e))?;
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
    let (order, account_id) = s.store.order(&id).map_err(|e| ApiError::internal(lang, e))?
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))?;
    if order.status != "paid" {
        return Err(ApiError::new(StatusCode::CONFLICT, "order_state", lang));
    }
    let now = crate::now();
    let note: String = req.note.chars().take(200).collect();
    s.store.update_order(&id, "refunded", None, &order.method, &note).map_err(|e| ApiError::internal(lang, e))?;
    billing::revert_payment(&s, account_id, now).map_err(|e| ApiError::internal(lang, e))?;
    log(&s, &me, "order.refund", &order.email, &id, lang)?;
    Ok(Json(billing::license_json(&s, account_id, lang)?).into_response())
}

async fn audit(State(s): State<AppState>, headers: HeaderMap) -> ApiResult {
    let lang = lang(&headers);
    admin(&s, &headers, lang)?;
    let entries = s.store.audit_log(200).map_err(|e| ApiError::internal(lang, e))?;
    let entries: Vec<Value> = entries.into_iter().map(|e| json!({ "at": iso(e.at), "admin": e.admin, "action": e.action, "target": e.target, "detail": e.detail })).collect();
    Ok(Json(json!({ "entries": entries })).into_response())
}
