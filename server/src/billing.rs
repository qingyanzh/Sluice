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

/// A lifetime license is a paid one ending on 2100-01-01: apps that predate lifetime plans
/// read it as an ordinary paid license.
pub const LIFETIME_EXPIRES: i64 = 4_102_444_800;

/// The price, in fen, of a plan for `seats` Macs: "year" or "lifetime".
pub fn price(plan: &str, seats: i64) -> Option<i64> {
    match (plan, seats) {
        ("year", 1) => Some(3600),
        ("year", 2) => Some(6000),
        ("year", 3) => Some(7200),
        // Lifetime is three years' price.
        ("lifetime", 1) => Some(10800),
        ("lifetime", 2) => Some(18000),
        ("lifetime", 3) => Some(21600),
        _ => None,
    }
}

pub fn is_lifetime(license: &License) -> bool {
    license.lifetime_seats > 0
}

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/v1/plans", get(plans))
        .route("/v1/license", get(license))
        .route("/v1/license/public-key", get(public_key))
        .route("/v1/license/deactivate", post(deactivate))
        .route("/v1/orders", get(orders).post(create_order))
        .route("/v1/orders/options", get(order_options))
        .route("/v1/orders/{id}/cancel", post(cancel_order))
        .route("/v1/orders/{id}", axum::routing::delete(remove_order))
}

fn status(license: &License, now: i64) -> &'static str {
    if license.seats_now(now) == 0 { "expired" } else if license.kind_now() == "trial" { "trial" } else { "active" }
}

/// The license as the account page and the app show it.
pub fn license_json(s: &Service, account_id: i64, lang: Lang) -> Result<Value, ApiError> {
    let now = crate::now();
    let license = s.store.ensure_license(account_id, now, s.config.trial_seconds).map_err(|e| ApiError::internal(lang, e))?;
    let used = s.store.device_count(account_id).map_err(|e| ApiError::internal(lang, e))?;
    Ok(json!({
        "status": status(&license, now),
        "kind": license.kind_now(),
        "seats": license.seats_now(now).max(if license.kind_now() == "trial" { license.seats } else { 0 }),
        "used": used,
        "expires": iso(license.expires_now()),
        "days_left": ((license.expires_now() - now).max(0) + 86399) / 86400,
        "lifetime": is_lifetime(&license),
        // The parts: lifetime seats, and the yearly (or trial) seats with their end.
        "lifetime_seats": license.lifetime_seats,
        "term": (license.seats > 0 && (license.kind == "paid" || license.lifetime_seats == 0)).then(|| json!({
            "kind": license.kind, "seats": license.seats, "expires": iso(license.expires),
            "active": license.expires >= now,
            "days_left": ((license.expires - now).max(0) + 86399) / 86400,
        })),
    }))
}

/// `payload.signature`, both base64url: the payload is JSON the app checks against its device.
pub fn sign_token(s: &Service, payload: &Value) -> String {
    let bytes = serde_json::to_vec(payload).expect("json");
    let signature = s.config.license_key.sign(&bytes);
    format!("{}.{}", URL_SAFE_NO_PAD.encode(&bytes), URL_SAFE_NO_PAD.encode(signature.to_bytes()))
}

async fn plans(State(s): State<AppState>) -> Json<Value> {
    let plans: Vec<Value> = ["year", "lifetime"].iter().flat_map(|plan| (1..=3).map(move |n| json!({
        "plan": plan, "seats": n, "amount": price(plan, n), "currency": CURRENCY, "days": if *plan == "year" { json!(365) } else { Value::Null },
    }))).collect();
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
        // The app checks in about hourly: that's the daily-activity signal, with its version.
        let version = headers.get("x-sluice-version").and_then(|v| v.to_str().ok()).unwrap_or("");
        let version: String = version.chars().filter(|c| c.is_ascii_graphic()).take(40).collect();
        if let Err(e) = s.store.record_activity(account.id, device, &version, now) { tracing::warn!("activity: {e}"); }
        let license = s.store.ensure_license(account.id, now, s.config.trial_seconds).map_err(|e| ApiError::internal(lang, e))?;
        let token = sign_token(&s, &json!({
            "v": 1,
            "email": account.email,
            "device": device,
            "kind": license.kind_now(),
            "seats": license.seats_now(now),
            "expires": license.expires_now(),
            "issued": now,
            // Yearly seats on top of lifetime ones end with their year: re-sign by then.
            "valid_until": (if license.lifetime_seats > 0 && license.term_active(now) { license.expires } else { license.expires_now() }).min(now + TOKEN_TTL),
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
struct OrderBody {
    seats: i64,
    #[serde(default = "default_plan")] plan: String,
    #[serde(default = "default_mode")] mode: String,
}

pub(crate) fn default_mode() -> String { "add".into() }

/// What an order costs given the license the account has now.
/// - `add`: the plan's price; lifetime seats stack, a year adds or extends yearly seats.
/// - `upgrade` (lifetime only): reach `seats` lifetime seats in total, paying the lifetime
///   price for that many minus what the account already holds — its lifetime seats at the
///   lifetime price and live yearly seats at the yearly price. It can't lower the seats.
pub fn quote(license: &License, plan: &str, seats: i64, mode: &str, now: i64) -> Result<i64, &'static str> {
    let full = price(plan, seats).ok_or("seats_invalid")?;
    match mode {
        "add" => Ok(full),
        "upgrade" if plan == "lifetime" => {
            let year_seats = if license.kind == "paid" && license.term_active(now) { license.seats } else { 0 };
            if license.lifetime_seats == 0 && year_seats == 0 { return Err("upgrade_nothing"); }
            if seats <= license.lifetime_seats || seats < license.lifetime_seats + year_seats { return Err("upgrade_seats"); }
            let lifetime_credit = if license.lifetime_seats > 0 { price("lifetime", license.lifetime_seats).ok_or("upgrade_seats")? } else { 0 };
            let year_credit = if year_seats > 0 { price("year", year_seats).unwrap_or(0) } else { 0 };
            Ok((full - lifetime_credit - year_credit).max(0))
        }
        _ => Err("bad_request"),
    }
}

pub(crate) fn default_plan() -> String { "year".into() }

fn order_json(o: &crate::store::Order) -> Value {
    json!({
        "id": o.id, "email": o.email, "seats": o.seats, "amount": o.amount, "currency": o.currency, "status": o.status,
        "created": iso(o.created), "paid_at": o.paid_at.map(iso), "method": o.method, "note": o.note, "plan": o.plan, "mode": o.mode,
    })
}

pub(crate) fn orders_json(orders: &[crate::store::Order]) -> Vec<Value> {
    orders.iter().map(order_json).collect()
}

async fn orders(State(s): State<AppState>, headers: HeaderMap) -> ApiResult {
    let lang = lang(&headers);
    let (_, account) = s.signed_in(&headers, lang)?;
    let hidden = s.store.hidden_orders(account.id).map_err(|e| ApiError::internal(lang, e))?;
    let orders: Vec<_> = s.store.orders_for(account.id).map_err(|e| ApiError::internal(lang, e))?
        .into_iter().filter(|o| !hidden.contains(&o.id)).collect();
    Ok(Json(json!({ "orders": orders_json(&orders), "payment_note": s.config.payment_note })).into_response())
}

/// Each plan for 1–3 Macs as this account would buy it: stacked (`add`) and, where it
/// applies, as an upgrade, with the price and the Macs the license would then cover.
async fn order_options(State(s): State<AppState>, headers: HeaderMap) -> ApiResult {
    let lang = lang(&headers);
    let (_, account) = s.signed_in(&headers, lang)?;
    let now = crate::now();
    let license = s.store.ensure_license(account.id, now, s.config.trial_seconds).map_err(|e| ApiError::internal(lang, e))?;
    let options: Vec<Value> = ["year", "lifetime"].iter().flat_map(|plan| (1..=3).map(|seats| {
        let after = |mode: &str| {
            let mut l = license.clone();
            apply_to(&mut l, plan, mode, seats, now);
            l.seats_now(now)
        };
        json!({
            "plan": plan, "seats": seats,
            "add": { "amount": quote(&license, plan, seats, "add", now).ok(), "seats_after": after("add") },
            "upgrade": quote(&license, plan, seats, "upgrade", now).ok().map(|amount| json!({ "amount": amount, "seats_after": after("upgrade") })),
        })
    }).collect::<Vec<_>>()).collect();
    Ok(Json(json!({ "options": options, "license": license_json(&s, account.id, lang)? })).into_response())
}

async fn create_order(State(s): State<AppState>, headers: HeaderMap, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let (_, account) = s.signed_in(&headers, lang)?;
    let req: OrderBody = parse(&body, lang)?;
    let now = crate::now();
    let license = s.store.ensure_license(account.id, now, s.config.trial_seconds).map_err(|e| ApiError::internal(lang, e))?;
    let amount = quote(&license, &req.plan, req.seats, &req.mode, now).map_err(|code| ApiError::new(StatusCode::BAD_REQUEST, code, lang))?;
    let pending = s.store.orders_for(account.id).map_err(|e| ApiError::internal(lang, e))?.iter().filter(|o| o.status == "pending").count();
    if pending >= 3 {
        return Err(ApiError::new(StatusCode::CONFLICT, "too_many_orders", lang));
    }
    let id = new_order_id(now);
    s.store.create_order(&id, account.id, &req.plan, &req.mode, req.seats, amount, CURRENCY, now).map_err(|e| ApiError::internal(lang, e))?;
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

/// Removes an order from the account's own list. An unpaid one is canceled first; paid and
/// refunded ones stay on record for the admin, since the license and the books rest on them.
async fn remove_order(State(s): State<AppState>, headers: HeaderMap, Path(id): Path<String>) -> ApiResult {
    let lang = lang(&headers);
    let (_, account) = s.signed_in(&headers, lang)?;
    let e = |err| ApiError::internal(lang, err);
    let (order, _) = s.store.order(&id).map_err(e)?
        .filter(|(_, owner)| *owner == account.id)
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not_found", lang))?;
    if order.status == "pending" {
        s.store.update_order(&id, "pending", "canceled", None, &order.method, &order.note).map_err(e)?;
    }
    s.store.hide_order(&id).map_err(e)?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

/// `SL` + the UTC date + 8 random hex digits, e.g. `SL202611059DCE01A2`.
pub fn new_order_id(now: i64) -> String {
    format!("SL{}{:08X}", iso(now)[..10].replace('-', ""), rand::random::<u32>())
}

/// Applies a paid order on top of what the account has:
/// - lifetime: its seats add to the lifetime seats (a trial ends);
/// - year: a live yearly license with the same seats gets another year from its end;
///   otherwise the yearly seats become the order's for a year from the later of now and
///   the current yearly end. With lifetime seats, yearly seats come in addition.
///
/// The license it replaced is kept on the order so a refund can put it back.
/// An upgrade sets the lifetime seats to the order's total and ends the yearly seats it
/// absorbed.
pub fn apply_payment(s: &Service, order_id: &str, account_id: i64, plan: &str, mode: &str, seats: i64, now: i64) -> anyhow::Result<License> {
    let current = s.store.ensure_license(account_id, now, s.config.trial_seconds)?;
    s.store.set_order_previous(order_id, &current)?;
    let mut license = current;
    apply_to(&mut license, plan, mode, seats, now);
    s.store.set_license(account_id, &license, now)?;
    Ok(license)
}

/// The license after an order of `plan` × `seats` applied as `mode`.
pub fn apply_to(license: &mut License, plan: &str, mode: &str, seats: i64, now: i64) {
    if plan == "lifetime" {
        if mode == "upgrade" {
            license.lifetime_seats = seats;
            *license = License { kind: "paid".into(), seats: 0, expires: 0, ..license.clone() };
            return;
        }
        license.lifetime_seats += seats;
        if license.kind == "trial" { *license = License { kind: "paid".into(), seats: 0, expires: 0, ..license.clone() }; }
    } else {
        let live_year = license.kind == "paid" && license.expires > now && license.seats > 0;
        let base = if live_year { license.expires } else { now };
        license.kind = "paid".into();
        license.seats = seats;
        license.expires = (base + YEAR).min(LIFETIME_EXPIRES - 1);
    }
}

/// Takes back a refunded order: restores the license it replaced, or for orders paid before
/// that was recorded, removes the year it added.
pub fn revert_payment(s: &Service, order_id: &str, account_id: i64, now: i64) -> anyhow::Result<License> {
    let current = s.store.ensure_license(account_id, now, s.config.trial_seconds)?;
    let license = match s.store.order_previous(order_id)? {
        Some(previous) => previous,
        None => License { expires: current.expires - YEAR, ..current.clone() },
    };
    s.store.set_license(account_id, &license, now)?;
    Ok(license)
}

pub fn paid_notice(license: &License) -> Notice {
    let until = if is_lifetime(license) { "lifetime".to_string() } else { iso(license.expires)[..10].to_string() };
    Notice::LicensePaid { seats: license.lifetime_seats + if license.kind == "paid" && license.expires > crate::now() { license.seats } else { 0 }, until }
}
