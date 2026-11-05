//! Plans, licenses and orders.
//!
//! Every account starts with a 14-day trial for one Mac. A paid plan covers 1–3 Macs for a
//! year. Each Mac signed in to the app takes a seat; deactivating it frees the seat. The app
//! gets an Ed25519-signed license token it verifies offline for up to seven days.

use axum::body::Bytes;
use axum::extract::{Path, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::{Json, Router};
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use base64::Engine;
use ed25519_dalek::Signer;
use serde::Deserialize;
use serde_json::{json, Value};

use crate::account::{iso, lang, parse, ApiError, ApiResult, AppState, Service};
use crate::mail::{Lang, Notice};
use crate::store::License;

pub const YEAR: i64 = 365 * 86400;
/// How long a license token works without reaching the server.
pub const TOKEN_TTL: i64 = 7 * 86400;
pub const CURRENCY: &str = "CNY";

/// The yearly price, in fen, of a plan for `seats` Macs.
pub fn price(seats: i64) -> Option<i64> {
    match seats {
        1 => Some(6000),
        2 => Some(10000),
        3 => Some(12000),
        _ => None,
    }
}

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/v1/plans", get(plans))
        .route("/v1/license", get(license))
        .route("/v1/license/public-key", get(public_key))
        .route("/v1/license/deactivate", post(deactivate))
        .route("/v1/orders", get(orders).post(create_order))
        .route("/v1/orders/{id}/cancel", post(cancel_order))
}

fn status(license: &License, now: i64) -> &'static str {
    if license.expires < now { "expired" } else if license.kind == "trial" { "trial" } else { "active" }
}

/// The license as the account page and the app show it.
pub fn license_json(s: &Service, account_id: i64, lang: Lang) -> Result<Value, ApiError> {
    let now = crate::now();
    let license = s.store.ensure_license(account_id, now, s.config.trial_seconds).map_err(|e| ApiError::internal(lang, e))?;
    let used = s.store.device_count(account_id).map_err(|e| ApiError::internal(lang, e))?;
    Ok(json!({
        "status": status(&license, now),
        "kind": license.kind,
        "seats": license.seats,
        "used": used,
        "expires": iso(license.expires),
        "days_left": ((license.expires - now).max(0) + 86399) / 86400,
    }))
}

/// `payload.signature`, both base64url: the payload is JSON the app checks against its device.
pub fn sign_token(s: &Service, payload: &Value) -> String {
    let bytes = serde_json::to_vec(payload).expect("json");
    let signature = s.config.license_key.sign(&bytes);
    format!("{}.{}", URL_SAFE_NO_PAD.encode(&bytes), URL_SAFE_NO_PAD.encode(signature.to_bytes()))
}

async fn plans(State(s): State<AppState>) -> Json<Value> {
    let plans: Vec<Value> = (1..=3).map(|n| json!({ "seats": n, "amount": price(n), "currency": CURRENCY, "days": 365 })).collect();
    Json(json!({ "plans": plans, "trial_days": s.config.trial_seconds / 86400, "payment_note": s.config.payment_note }))
}

async fn public_key(State(s): State<AppState>) -> Json<Value> {
    Json(json!({ "alg": "Ed25519", "key": STANDARD.encode(s.config.license_key.verifying_key().to_bytes()) }))
}

/// The license; a device session also gets a signed token for this Mac.
async fn license(State(s): State<AppState>, headers: HeaderMap) -> ApiResult {
    let lang = lang(&headers);
    let (session, account) = s.signed_in(&headers, lang)?;
    let mut body = license_json(&s, account.id, lang)?;
    if let Some(device) = &session.device_id {
        let now = crate::now();
        let license = s.store.ensure_license(account.id, now, s.config.trial_seconds).map_err(|e| ApiError::internal(lang, e))?;
        let token = sign_token(&s, &json!({
            "v": 1,
            "email": account.email,
            "device": device,
            "kind": license.kind,
            "seats": license.seats,
            "expires": license.expires,
            "issued": now,
            "valid_until": license.expires.min(now + TOKEN_TTL),
        }));
        body["token"] = json!(token);
        body["device_id"] = json!(device);
    }
    Ok(Json(body).into_response())
}

/// Deactivates the Mac asking: frees its seat and ends its token.
async fn deactivate(State(s): State<AppState>, headers: HeaderMap) -> ApiResult {
    let lang = lang(&headers);
    let (session, account) = s.signed_in(&headers, lang)?;
    let device = session.device_id.ok_or_else(|| ApiError::new(StatusCode::BAD_REQUEST, "device_only", lang))?;
    s.store.delete_device(account.id, &device).map_err(|e| ApiError::internal(lang, e))?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

#[derive(Deserialize)]
struct OrderBody { seats: i64 }

fn order_json(o: &crate::store::Order) -> Value {
    json!({
        "id": o.id, "email": o.email, "seats": o.seats, "amount": o.amount, "currency": o.currency, "status": o.status,
        "created": iso(o.created), "paid_at": o.paid_at.map(iso), "method": o.method, "note": o.note,
    })
}

pub(crate) fn orders_json(orders: &[crate::store::Order]) -> Vec<Value> {
    orders.iter().map(order_json).collect()
}

async fn orders(State(s): State<AppState>, headers: HeaderMap) -> ApiResult {
    let lang = lang(&headers);
    let (_, account) = s.signed_in(&headers, lang)?;
    let orders = s.store.orders_for(account.id).map_err(|e| ApiError::internal(lang, e))?;
    Ok(Json(json!({ "orders": orders_json(&orders), "payment_note": s.config.payment_note })).into_response())
}

async fn create_order(State(s): State<AppState>, headers: HeaderMap, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let (_, account) = s.signed_in(&headers, lang)?;
    let req: OrderBody = parse(&body, lang)?;
    let amount = price(req.seats).ok_or_else(|| ApiError::new(StatusCode::BAD_REQUEST, "seats_invalid", lang))?;
    let pending = s.store.orders_for(account.id).map_err(|e| ApiError::internal(lang, e))?.iter().filter(|o| o.status == "pending").count();
    if pending >= 3 {
        return Err(ApiError::new(StatusCode::CONFLICT, "too_many_orders", lang));
    }
    let now = crate::now();
    let id = new_order_id(now);
    s.store.create_order(&id, account.id, req.seats, amount, CURRENCY, now).map_err(|e| ApiError::internal(lang, e))?;
    let (order, _) = s.store.order(&id).map_err(|e| ApiError::internal(lang, e))?.expect("created order");
    Ok((StatusCode::CREATED, Json(json!({ "order": order_json(&order), "payment_note": s.config.payment_note }))).into_response())
}

async fn cancel_order(State(s): State<AppState>, headers: HeaderMap, Path(id): Path<String>) -> ApiResult {
    let lang = lang(&headers);
    let (_, account) = s.signed_in(&headers, lang)?;
    let (order, _) = s.store.order(&id).map_err(|e| ApiError::internal(lang, e))?
        .filter(|(_, owner)| *owner == account.id)
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))?;
    if order.status != "pending" {
        return Err(ApiError::new(StatusCode::CONFLICT, "order_state", lang));
    }
    if !s.store.update_order(&id, "pending", "canceled", None, &order.method, &order.note).map_err(|e| ApiError::internal(lang, e))? {
        return Err(ApiError::new(StatusCode::CONFLICT, "order_state", lang));
    }
    Ok(StatusCode::NO_CONTENT.into_response())
}

/// `SL` + the UTC date + 8 random hex digits, e.g. `SL202611059DCE01A2`.
pub fn new_order_id(now: i64) -> String {
    format!("SL{}{:08X}", iso(now)[..10].replace('-', ""), rand::random::<u32>())
}

/// Applies a paid order: a year from the later of now and the current paid expiry, with the
/// order's seats.
pub fn apply_payment(s: &Service, account_id: i64, seats: i64, now: i64) -> anyhow::Result<License> {
    let current = s.store.ensure_license(account_id, now, s.config.trial_seconds)?;
    let base = if current.kind == "paid" && current.expires > now { current.expires } else { now };
    let license = License { kind: "paid".into(), seats, expires: base + YEAR };
    s.store.set_license(account_id, &license, now)?;
    Ok(license)
}

/// Takes back a refunded order's year.
pub fn revert_payment(s: &Service, account_id: i64, now: i64) -> anyhow::Result<License> {
    let current = s.store.ensure_license(account_id, now, s.config.trial_seconds)?;
    let license = License { expires: current.expires - YEAR, ..current };
    s.store.set_license(account_id, &license, now)?;
    Ok(license)
}

pub fn paid_notice(license: &License) -> Notice {
    Notice::LicensePaid { seats: license.seats, until: iso(license.expires)[..10].to_string() }
}
