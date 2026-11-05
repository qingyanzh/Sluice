//! The account service: the HTTP API described in website/AUTH.md.

use std::sync::Arc;
use std::time::Duration;

use axum::body::Bytes;
use axum::extract::{Path, State};
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post};
use axum::{Json, Router};
use serde::de::DeserializeOwned;
use serde::Deserialize;
use serde_json::{json, Value};

use crate::crypto;
use crate::limit::Limiter;
use crate::mail::{Lang, Mailer, Notice};
use crate::store::{CodeCheck, Store};

pub const COOKIE: &str = "sluice_session";

pub struct Config {
    /// Keys the MACs of codes and tokens. At least 32 bytes.
    pub secret: Vec<u8>,
    pub code_ttl: i64,
    pub code_attempts: i64,
    pub web_session_ttl: i64,
    /// Set the cookie's Secure flag (off only for plain-HTTP development).
    pub secure_cookie: bool,
}

impl Config {
    pub fn from_env() -> anyhow::Result<Config> {
        let secret = crate::env("SERVER_SECRET", "");
        let secret = if secret.is_empty() {
            tracing::warn!("SERVER_SECRET is not set: using a random secret, so codes and sessions end at restart");
            crypto::new_token().into_bytes()
        } else {
            anyhow::ensure!(secret.len() >= 32, "SERVER_SECRET must be at least 32 characters");
            secret.into_bytes()
        };
        Ok(Config {
            secret,
            code_ttl: 600,
            code_attempts: 5,
            web_session_ttl: 30 * 86400,
            secure_cookie: crate::env("COOKIE_SECURE", "1") != "0",
        })
    }
}

pub struct Service {
    pub store: Store,
    pub mailer: Mailer,
    pub limits: Limiter,
    pub config: Config,
}

pub type AppState = Arc<Service>;

pub fn router(service: AppState) -> Router {
    Router::new()
        .route("/v1/health", get(|| async { Json(json!({ "ok": true })) }))
        .route("/v1/auth/signup/start", post(signup_start))
        .route("/v1/auth/signup/verify", post(signup_verify))
        .route("/v1/auth/recover/start", post(recover_start))
        .route("/v1/auth/recover/verify", post(recover_verify))
        .route("/v1/auth/session", post(sign_in).delete(sign_out))
        .route("/v1/account", get(account).delete(delete_account))
        .route("/v1/account/key/rotate", post(rotate_key))
        .route("/v1/account/devices/{id}", delete(revoke_device))
        .fallback(|headers: HeaderMap| async move { ApiError::new(StatusCode::NOT_FOUND, "not_found", lang(&headers)) })
        .with_state(service)
}

/// Drops expired codes and sessions every ten minutes.
pub fn spawn_sweeper(service: AppState) {
    tokio::spawn(async move {
        loop {
            if let Err(e) = service.store.sweep(crate::now()) {
                tracing::warn!("sweep failed: {e:#}");
            }
            tokio::time::sleep(Duration::from_secs(600)).await;
        }
    });
}

// ---------- errors ----------

pub struct ApiError {
    status: StatusCode,
    code: &'static str,
    lang: Lang,
    retry_after: Option<u64>,
}

impl ApiError {
    fn new(status: StatusCode, code: &'static str, lang: Lang) -> Self {
        ApiError { status, code, lang, retry_after: None }
    }
    fn internal(lang: Lang, e: impl std::fmt::Display) -> Self {
        tracing::error!("internal error: {e}");
        ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "server_error", lang)
    }
    fn rate_limited(lang: Lang, wait: Duration) -> Self {
        ApiError { status: StatusCode::TOO_MANY_REQUESTS, code: "rate_limited", lang, retry_after: Some(wait.as_secs().max(1)) }
    }
}

fn message(code: &str, lang: Lang) -> &'static str {
    let (zh, en) = match code {
        "email_invalid" => ("请输入有效的邮箱地址", "Enter a valid email address"),
        "email_taken" => ("这个邮箱已经注册过", "This email is already registered"),
        "code_invalid" => ("验证码不正确", "The code is wrong"),
        "code_expired" => ("验证码已过期，请重新发送", "The code has expired; send a new one"),
        "too_many_attempts" => ("错误次数过多，请重新发送验证码", "Too many wrong attempts; send a new code"),
        "credentials_invalid" => ("邮箱或密钥不正确", "The email or key is incorrect"),
        "unauthorized" => ("登录已过期，请重新登录", "Your session expired; sign in again"),
        "rate_limited" => ("操作太频繁，请稍后再试", "Too many requests; try again later"),
        "bad_request" => ("请求格式不正确", "The request is malformed"),
        "confirm_mismatch" => ("输入的邮箱与账户不一致", "The email you typed does not match the account"),
        "not_found" => ("找不到这个资源", "Not found"),
        _ => ("服务暂时不可用，请稍后再试", "The service is unavailable; try again later"),
    };
    if lang == Lang::Zh { zh } else { en }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let mut response = (self.status, Json(json!({ "error": self.code, "message": message(self.code, self.lang) }))).into_response();
        if let Some(seconds) = self.retry_after {
            response.headers_mut().insert(header::RETRY_AFTER, HeaderValue::from(seconds));
        }
        response
    }
}

type ApiResult = Result<Response, ApiError>;

fn lang(headers: &HeaderMap) -> Lang {
    Lang::from_accept_language(headers.get(header::ACCEPT_LANGUAGE).and_then(|v| v.to_str().ok()))
}

fn parse<T: DeserializeOwned>(body: &Bytes, lang: Lang) -> Result<T, ApiError> {
    serde_json::from_slice(body).map_err(|_| ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang))
}

fn normalize_email(raw: &str, lang: Lang) -> Result<String, ApiError> {
    let email = raw.trim().to_lowercase();
    let valid = email.len() <= 254
        && email.split_once('@').is_some_and(|(local, domain)| {
            !local.is_empty() && local.len() <= 64 && domain.contains('.') && !domain.starts_with('.') && !domain.ends_with('.')
                && !email.chars().any(|c| c.is_whitespace() || c.is_control())
        })
        && email.matches('@').count() == 1;
    if valid { Ok(email) } else { Err(ApiError::new(StatusCode::BAD_REQUEST, "email_invalid", lang)) }
}

// ---------- helpers ----------

impl Service {
    fn code_mac(&self, email: &str, purpose: &str, code: &str) -> String {
        crypto::mac(&self.config.secret, &["code", email, purpose, code])
    }
    fn token_mac(&self, token: &str) -> String {
        crypto::mac(&self.config.secret, &["session", token])
    }

    /// Limits code requests per address and purpose: one a minute, five an hour.
    fn limit_codes(&self, email: &str, purpose: &str, lang: Lang) -> Result<(), ApiError> {
        self.limits.check(&format!("code-minute:{purpose}:{email}"), 1, Duration::from_secs(60)).map_err(|w| ApiError::rate_limited(lang, w))?;
        self.limits.check(&format!("code-hour:{purpose}:{email}"), 5, Duration::from_secs(3600)).map_err(|w| ApiError::rate_limited(lang, w))
    }

    async fn issue_code(&self, email: &str, purpose: &str, lang: Lang) -> Result<(), ApiError> {
        let code = crypto::new_code();
        self.store.put_code(email, purpose, &self.code_mac(email, purpose, &code), crate::now() + self.config.code_ttl)
            .map_err(|e| ApiError::internal(lang, e))?;
        let notice = if purpose == "signup" { Notice::SignupCode { code } } else { Notice::RecoverCode { code } };
        self.mailer.send(email, notice, lang).await.map_err(|e| ApiError::internal(lang, e))
    }

    fn check_code(&self, email: &str, purpose: &str, code: &str, lang: Lang) -> Result<(), ApiError> {
        let code: String = code.chars().filter(|c| c.is_ascii_digit()).collect();
        if code.len() != 6 {
            return Err(ApiError::new(StatusCode::BAD_REQUEST, "code_invalid", lang));
        }
        match self.store.check_code(email, purpose, &self.code_mac(email, purpose, &code), crate::now(), self.config.code_attempts)
            .map_err(|e| ApiError::internal(lang, e))?
        {
            CodeCheck::Ok => Ok(()),
            CodeCheck::Wrong => Err(ApiError::new(StatusCode::BAD_REQUEST, "code_invalid", lang)),
            CodeCheck::Expired => Err(ApiError::new(StatusCode::BAD_REQUEST, "code_expired", lang)),
            CodeCheck::TooManyAttempts => Err(ApiError::new(StatusCode::BAD_REQUEST, "too_many_attempts", lang)),
        }
    }

    /// The session behind a bearer token or the session cookie, and its token MAC.
    fn session(&self, headers: &HeaderMap, lang: Lang) -> Result<(crate::store::Session, String), ApiError> {
        let token = bearer(headers).or_else(|| cookie(headers, COOKIE)).ok_or_else(|| ApiError::new(StatusCode::UNAUTHORIZED, "unauthorized", lang))?;
        let mac = self.token_mac(&token);
        let session = self.store.touch_session(&mac, crate::now(), self.config.web_session_ttl)
            .map_err(|e| ApiError::internal(lang, e))?
            .ok_or_else(|| ApiError::new(StatusCode::UNAUTHORIZED, "unauthorized", lang))?;
        Ok((session, mac))
    }

    fn session_cookie(&self, token: &str, max_age: i64) -> HeaderValue {
        let secure = if self.config.secure_cookie { "; Secure" } else { "" };
        HeaderValue::from_str(&format!("{COOKIE}={token}; Path=/; HttpOnly; SameSite=Lax; Max-Age={max_age}{secure}")).expect("cookie header")
    }
}

fn bearer(headers: &HeaderMap) -> Option<String> {
    let value = headers.get(header::AUTHORIZATION)?.to_str().ok()?;
    value.strip_prefix("Bearer ").map(|t| t.trim().to_string()).filter(|t| !t.is_empty())
}

fn cookie(headers: &HeaderMap, name: &str) -> Option<String> {
    headers.get_all(header::COOKIE).iter().filter_map(|v| v.to_str().ok()).flat_map(|v| v.split(';')).find_map(|pair| {
        let (k, v) = pair.trim().split_once('=')?;
        (k == name && !v.is_empty()).then(|| v.to_string())
    })
}

/// Hashes off the async runtime: argon2 is deliberately slow.
async fn hash_key(normalized: String, lang: Lang) -> Result<String, ApiError> {
    tokio::task::spawn_blocking(move || crypto::hash_key(&normalized)).await.map_err(|e| ApiError::internal(lang, e))
}

async fn verify_key(normalized: String, hash: String, lang: Lang) -> Result<bool, ApiError> {
    tokio::task::spawn_blocking(move || crypto::verify_key(&normalized, &hash)).await.map_err(|e| ApiError::internal(lang, e))
}

/// ISO 8601 UTC for Unix seconds.
pub fn iso(secs: i64) -> String {
    let days = secs.div_euclid(86400);
    let rem = secs.rem_euclid(86400);
    // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!("{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z", rem / 3600, rem % 3600 / 60, rem % 60)
}

// ---------- handlers ----------

#[derive(Deserialize)]
struct EmailBody { email: String }

#[derive(Deserialize)]
struct CodeBody { email: String, code: String }

#[derive(Deserialize)]
struct DeviceInfo {
    id: String,
    name: String,
    #[serde(default)] model: String,
    #[serde(default)] os: String,
}

#[derive(Deserialize)]
struct SignInBody {
    email: String,
    key: String,
    device: Option<DeviceInfo>,
}

async fn signup_start(State(s): State<AppState>, headers: HeaderMap, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let req: EmailBody = parse(&body, lang)?;
    let email = normalize_email(&req.email, lang)?;
    if s.store.account(&email).map_err(|e| ApiError::internal(lang, e))?.is_some() {
        return Err(ApiError::new(StatusCode::CONFLICT, "email_taken", lang));
    }
    s.limit_codes(&email, "signup", lang)?;
    s.issue_code(&email, "signup", lang).await?;
    Ok(Json(json!({ "sent": true, "expires_in": s.config.code_ttl })).into_response())
}

async fn signup_verify(State(s): State<AppState>, headers: HeaderMap, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let req: CodeBody = parse(&body, lang)?;
    let email = normalize_email(&req.email, lang)?;
    s.check_code(&email, "signup", &req.code, lang)?;
    if s.store.account(&email).map_err(|e| ApiError::internal(lang, e))?.is_some() {
        return Err(ApiError::new(StatusCode::CONFLICT, "email_taken", lang));
    }
    let key = crypto::new_key();
    let normalized = crypto::normalize_key(&key).expect("generated key is valid");
    let hash = hash_key(normalized.clone(), lang).await?;
    let account = s.store.create_account(&email, &hash, &normalized[12..], crate::now())
        .map_err(|e| ApiError::internal(lang, e))?;
    if let Err(e) = s.mailer.send(&email, Notice::KeyIssued, lang).await {
        tracing::warn!("welcome mail failed: {e:#}");
    }
    Ok(Json(json!({ "key": key, "account": { "email": account.email, "created": iso(account.created) } })).into_response())
}

async fn recover_start(State(s): State<AppState>, headers: HeaderMap, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let req: EmailBody = parse(&body, lang)?;
    let email = normalize_email(&req.email, lang)?;
    s.limit_codes(&email, "recover", lang)?;
    // The same answer whether or not the address is registered.
    if s.store.account(&email).map_err(|e| ApiError::internal(lang, e))?.is_some() {
        s.issue_code(&email, "recover", lang).await?;
    }
    Ok(Json(json!({ "sent": true, "expires_in": s.config.code_ttl })).into_response())
}

async fn recover_verify(State(s): State<AppState>, headers: HeaderMap, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let req: CodeBody = parse(&body, lang)?;
    let email = normalize_email(&req.email, lang)?;
    s.check_code(&email, "recover", &req.code, lang)?;
    let account = s.store.account(&email).map_err(|e| ApiError::internal(lang, e))?
        .ok_or_else(|| ApiError::new(StatusCode::BAD_REQUEST, "code_invalid", lang))?;
    let key = crypto::new_key();
    let normalized = crypto::normalize_key(&key).expect("generated key is valid");
    let hash = hash_key(normalized.clone(), lang).await?;
    s.store.replace_key(account.id, &hash, &normalized[12..], crate::now(), None).map_err(|e| ApiError::internal(lang, e))?;
    if let Err(e) = s.mailer.send(&email, Notice::KeyRecovered, lang).await {
        tracing::warn!("notice mail failed: {e:#}");
    }
    Ok(Json(json!({ "key": key })).into_response())
}

async fn sign_in(State(s): State<AppState>, headers: HeaderMap, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let req: SignInBody = parse(&body, lang)?;
    let email = normalize_email(&req.email, lang)?;
    let limit_key = format!("signin:{email}");
    s.limits.check(&limit_key, 10, Duration::from_secs(900)).map_err(|w| ApiError::rate_limited(lang, w))?;

    let account = s.store.account(&email).map_err(|e| ApiError::internal(lang, e))?;
    let normalized = crypto::normalize_key(&req.key);
    // Always run one argon2 verification, so an unknown email takes as long as a wrong key.
    let (candidate, hash) = match (&normalized, &account) {
        (Some(k), Some(a)) => (k.clone(), a.key_hash.clone()),
        _ => ("0000000000000001".to_string(), crypto::dummy_key_hash().to_string()),
    };
    let matched = verify_key(candidate, hash, lang).await?;
    let (Some(account), true, Some(_)) = (account, matched, normalized) else {
        return Err(ApiError::new(StatusCode::UNAUTHORIZED, "credentials_invalid", lang));
    };
    s.limits.reset(&limit_key);

    let now = crate::now();
    let token = crypto::new_token();
    let mac = s.token_mac(&token);
    match req.device {
        Some(device) => {
            let id: String = device.id.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-').take(64).collect();
            let name: String = device.name.chars().filter(|c| !c.is_control()).take(80).collect();
            if id.is_empty() || name.is_empty() {
                return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang));
            }
            let model: String = device.model.chars().take(80).collect();
            let os: String = device.os.chars().take(80).collect();
            let new = s.store.upsert_device(account.id, &id, &name, &model, &os, now).map_err(|e| ApiError::internal(lang, e))?;
            // Device tokens last until revoked or the key changes.
            s.store.create_session(&mac, account.id, Some(&id), now, now + 10 * 365 * 86400).map_err(|e| ApiError::internal(lang, e))?;
            if new {
                if let Err(e) = s.mailer.send(&email, Notice::NewDevice { name }, lang).await {
                    tracing::warn!("device notice failed: {e:#}");
                }
            }
            Ok(Json(json!({ "token": token, "device_id": id })).into_response())
        }
        None => {
            let ttl = s.config.web_session_ttl;
            s.store.create_session(&mac, account.id, None, now, now + ttl).map_err(|e| ApiError::internal(lang, e))?;
            let mut response = Json(json!({ "token": token, "expires_in": ttl })).into_response();
            response.headers_mut().insert(header::SET_COOKIE, s.session_cookie(&token, ttl));
            Ok(response)
        }
    }
}

async fn sign_out(State(s): State<AppState>, headers: HeaderMap) -> ApiResult {
    let lang = lang(&headers);
    let (_, mac) = s.session(&headers, lang)?;
    s.store.delete_session(&mac).map_err(|e| ApiError::internal(lang, e))?;
    let mut response = StatusCode::NO_CONTENT.into_response();
    response.headers_mut().insert(header::SET_COOKIE, s.session_cookie("", 0));
    Ok(response)
}

async fn account(State(s): State<AppState>, headers: HeaderMap) -> ApiResult {
    let lang = lang(&headers);
    let (session, _) = s.session(&headers, lang)?;
    let account = s.store.account_by_id(session.account_id).map_err(|e| ApiError::internal(lang, e))?
        .ok_or_else(|| ApiError::new(StatusCode::UNAUTHORIZED, "unauthorized", lang))?;
    let devices: Vec<Value> = s.store.devices(account.id, crate::now()).map_err(|e| ApiError::internal(lang, e))?
        .into_iter()
        .map(|d| json!({ "id": d.id, "name": d.name, "kind": d.kind, "last": iso(d.last) }))
        .collect();
    Ok(Json(json!({
        "email": account.email,
        "created": iso(account.created),
        "plan": account.plan,
        "key": { "tail": account.key_tail, "issued": iso(account.key_issued) },
        "devices": devices,
    })).into_response())
}

async fn rotate_key(State(s): State<AppState>, headers: HeaderMap) -> ApiResult {
    let lang = lang(&headers);
    let (session, mac) = s.session(&headers, lang)?;
    let account = s.store.account_by_id(session.account_id).map_err(|e| ApiError::internal(lang, e))?
        .ok_or_else(|| ApiError::new(StatusCode::UNAUTHORIZED, "unauthorized", lang))?;
    let key = crypto::new_key();
    let normalized = crypto::normalize_key(&key).expect("generated key is valid");
    let hash = hash_key(normalized.clone(), lang).await?;
    // The session asking stays signed in; every other session and device ends.
    s.store.replace_key(account.id, &hash, &normalized[12..], crate::now(), Some(&mac)).map_err(|e| ApiError::internal(lang, e))?;
    if let Err(e) = s.mailer.send(&account.email, Notice::KeyRotated, lang).await {
        tracing::warn!("notice mail failed: {e:#}");
    }
    Ok(Json(json!({ "key": key })).into_response())
}

#[derive(Deserialize)]
struct DeleteBody { confirm_email: String }

/// Deletes the signed-in account. The address must be typed again as confirmation.
async fn delete_account(State(s): State<AppState>, headers: HeaderMap, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let (session, _) = s.session(&headers, lang)?;
    let req: DeleteBody = parse(&body, lang)?;
    let account = s.store.account_by_id(session.account_id).map_err(|e| ApiError::internal(lang, e))?
        .ok_or_else(|| ApiError::new(StatusCode::UNAUTHORIZED, "unauthorized", lang))?;
    if normalize_email(&req.confirm_email, lang).ok().as_deref() != Some(account.email.as_str()) {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "confirm_mismatch", lang));
    }
    s.store.delete_account(account.id, &account.email).map_err(|e| ApiError::internal(lang, e))?;
    if let Err(e) = s.mailer.send(&account.email, Notice::AccountDeleted, lang).await {
        tracing::warn!("deletion notice failed: {e:#}");
    }
    let mut response = StatusCode::NO_CONTENT.into_response();
    response.headers_mut().insert(header::SET_COOKIE, s.session_cookie("", 0));
    Ok(response)
}

async fn revoke_device(State(s): State<AppState>, headers: HeaderMap, Path(id): Path<String>) -> ApiResult {
    let lang = lang(&headers);
    let (session, _) = s.session(&headers, lang)?;
    if !s.store.delete_device(session.account_id, &id).map_err(|e| ApiError::internal(lang, e))? {
        return Err(ApiError::new(StatusCode::NOT_FOUND, "not_found", lang));
    }
    Ok(StatusCode::NO_CONTENT.into_response())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn iso_dates() {
        assert_eq!(iso(0), "1970-01-01T00:00:00Z");
        assert_eq!(iso(1_793_869_651), "2026-11-05T09:07:31Z");
        assert_eq!(iso(951_782_400), "2000-02-29T00:00:00Z");
    }

    #[test]
    fn emails_and_cookies() {
        assert_eq!(normalize_email(" Name@Example.COM ", Lang::En).ok().as_deref(), Some("name@example.com"));
        for bad in ["", "a", "a@b", "a@@b.com", "a b@c.com", "@c.com", "a@.com", "a@c.com."] {
            assert!(normalize_email(bad, Lang::En).is_err(), "{bad}");
        }
        let mut h = HeaderMap::new();
        h.insert(header::COOKIE, HeaderValue::from_static("a=1; sluice_session=tok; b=2"));
        assert_eq!(cookie(&h, COOKIE).as_deref(), Some("tok"));
        h.insert(header::AUTHORIZATION, HeaderValue::from_static("Bearer abc"));
        assert_eq!(bearer(&h).as_deref(), Some("abc"));
    }
}
