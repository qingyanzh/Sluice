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
    /// Code requests one client IP may make an hour (the gateway sets X-Forwarded-For).
    pub codes_per_ip_hour: usize,
    /// How long the free trial lasts.
    pub trial_seconds: i64,
    /// Signs license tokens the app verifies offline.
    pub license_key: ed25519_dalek::SigningKey,
    /// Addresses that may use the admin API.
    pub admin_emails: Vec<String>,
    /// Cloudflare Turnstile on code requests, when configured.
    pub turnstile: Option<Turnstile>,
    /// Shown with a new order: how to pay.
    pub payment_note: String,
}

#[derive(Clone)]
pub struct Turnstile {
    pub site_key: String,
    pub secret: String,
    pub verify_url: String,
}

impl Config {
    /// Settings for tests: a fixed secret, a fixed license key and one admin.
    pub fn test() -> Config {
        Config {
            secret: b"test-secret-test-secret-test-secret!".to_vec(),
            code_ttl: 600,
            code_attempts: 5,
            web_session_ttl: 86400,
            secure_cookie: false,
            codes_per_ip_hour: 10,
            trial_seconds: 14 * 86400,
            license_key: ed25519_dalek::SigningKey::from_bytes(&[7; 32]),
            admin_emails: vec!["admin@example.com".into()],
            turnstile: None,
            payment_note: String::new(),
        }
    }
}

impl Config {
    pub fn from_env() -> anyhow::Result<Config> {
        Config::from_lookup(|name| std::env::var(name).ok())
    }

    /// The configuration from `lookup` (the environment in production; a map in tests).
    ///
    /// A missing `SERVER_SECRET` or `LICENSE_SIGNING_KEY` is refused unless the service runs
    /// for plain-HTTP development (`COOKIE_SECURE=0`). A random stand-in would start a service
    /// that looks healthy while every session and every issued license ends at its next
    /// restart, which a misconfigured deployment would only notice from its users.
    pub fn from_lookup(lookup: impl Fn(&str) -> Option<String>) -> anyhow::Result<Config> {
        let var = |name: &str, default: &str| lookup(name).filter(|v| !v.is_empty()).unwrap_or_else(|| default.to_string());
        let secure_cookie = var("COOKIE_SECURE", "1") != "0";
        let development = !secure_cookie;
        let secret = var("SERVER_SECRET", "");
        let secret = if secret.is_empty() {
            anyhow::ensure!(
                development,
                "SERVER_SECRET is not set; set it to at least 32 random characters (only plain-HTTP development, COOKIE_SECURE=0, may run without it)"
            );
            tracing::warn!("SERVER_SECRET is not set: using a random secret, so codes and sessions end at restart (development only)");
            crypto::new_token().into_bytes()
        } else {
            anyhow::ensure!(secret.len() >= 32, "SERVER_SECRET must be at least 32 characters");
            secret.into_bytes()
        };
        let license_key = match var("LICENSE_SIGNING_KEY", "") {
            k if k.is_empty() => {
                anyhow::ensure!(
                    development,
                    "LICENSE_SIGNING_KEY is not set; set the stable base64 Ed25519 seed the shipped apps verify (only plain-HTTP development, COOKIE_SECURE=0, may run without it)"
                );
                tracing::warn!("LICENSE_SIGNING_KEY is not set: using a random key, so issued licenses stop verifying at restart (development only)");
                ed25519_dalek::SigningKey::generate(&mut rand::rngs::OsRng)
            }
            k => {
                use base64::Engine;
                let bytes = base64::engine::general_purpose::STANDARD.decode(k.trim())?;
                let seed: [u8; 32] = bytes.try_into().map_err(|_| anyhow::anyhow!("LICENSE_SIGNING_KEY must be 32 bytes, base64"))?;
                ed25519_dalek::SigningKey::from_bytes(&seed)
            }
        };
        let site_key = var("TURNSTILE_SITE_KEY", "");
        let turnstile_secret = var("TURNSTILE_SECRET", "");
        let turnstile = (!site_key.is_empty() && !turnstile_secret.is_empty()).then(|| Turnstile {
            site_key,
            secret: turnstile_secret,
            verify_url: var("TURNSTILE_VERIFY_URL", "https://challenges.cloudflare.com/turnstile/v0/siteverify"),
        });
        Ok(Config {
            secret,
            code_ttl: 600,
            code_attempts: 5,
            web_session_ttl: 30 * 86400,
            secure_cookie,
            codes_per_ip_hour: var("CODES_PER_IP_HOUR", "10").parse().unwrap_or(10),
            trial_seconds: var("TRIAL_DAYS", "14").parse::<i64>().unwrap_or(14) * 86400,
            license_key,
            admin_emails: var("ADMIN_EMAILS", "").split(',').map(|e| e.trim().to_lowercase()).filter(|e| !e.is_empty()).collect(),
            turnstile,
            payment_note: var("PAYMENT_INSTRUCTIONS", ""),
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
        .route("/v1/config", get(public_config))
        .merge(crate::billing::routes())
        .merge(crate::admin::routes())
        .merge(crate::reports::routes())
        .merge(crate::manage::routes())
        .merge(crate::guard::routes())
        .merge(crate::visits::routes())
        .fallback(|headers: HeaderMap| async move { ApiError::new(StatusCode::NOT_FOUND, "not_found", lang(&headers)) })
        .with_state(service)
}

/// Expires unpaid quotes every minute, so the console's payments to confirm are payable;
/// drops expired codes, sessions, visit identifiers and guard details every ten
/// minutes (also on startup), using each data owner's retention rule.
pub fn spawn_sweeper(service: AppState) {
    tokio::spawn(async move {
        let mut round = 0u64;
        loop {
            let now = crate::now();
            if let Err(e) = service.store.expire_quotes(now) {
                tracing::warn!("expiring quotes failed: {e:#}");
            }
            if round.is_multiple_of(10) {
                if let Err(e) = service.store.sweep(now) {
                    tracing::warn!("sweep failed: {e:#}");
                }
            }
            round = round.wrapping_add(1);
            tokio::time::sleep(Duration::from_secs(60)).await;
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
    pub(crate) fn new(status: StatusCode, code: &'static str, lang: Lang) -> Self {
        ApiError { status, code, lang, retry_after: None }
    }
    pub(crate) fn internal(lang: Lang, e: impl std::fmt::Display) -> Self {
        tracing::error!("internal error: {e}");
        ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "server_error", lang)
    }
    fn rate_limited(lang: Lang, wait: Duration) -> Self {
        ApiError { status: StatusCode::TOO_MANY_REQUESTS, code: "rate_limited", lang, retry_after: Some(wait.as_secs().max(1)) }
    }
    pub(crate) fn retry(mut self, wait: Duration) -> Self {
        self.retry_after = Some(wait.as_secs().max(1));
        self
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
        "account_disabled" => ("这个账户已被停用，请联系支持", "This account is disabled; contact support"),
        "seats_full" => ("授权的设备数已用完，在其他设备上取消授权，或升级方案", "Every device seat is in use; deactivate another Mac or upgrade your plan"),
        "trial_used" => ("这台 Mac 已经使用过免费试用，请购买方案后继续使用", "This Mac has already used its free trial; buy a plan to continue"),
        "already_lifetime" => ("你已拥有终身授权，无需再次购买", "You already have a lifetime license"),
        "seats_invalid" => ("请选择 1 到 3 台设备的方案", "Choose a plan for 1 to 3 devices"),
        "refund_conflict" => ("旧订单授权历史不完整，需要人工核对", "The legacy order has incomplete entitlement history and needs manual review"),
        "order_state" => ("这个订单的状态不允许此操作", "The order's status does not allow this"),
        "no_contact" => ("这份报告没有联系邮箱，无法回复", "This report has no contact address to reply to"),
        "upgrade_nothing" => ("还没有可升级的授权，请直接购买", "There's nothing to upgrade yet; buy a plan instead"),
        "upgrade_seats" => (
            "升级后的设备数必须多于现在的终身名额，且不少于现有的设备数",
            "An upgrade must have more Macs than your lifetime seats and no fewer than you have now",
        ),
        "too_many_orders" => ("待支付的订单太多，请先取消不需要的订单", "Too many unpaid orders; cancel the ones you don't need"),
        "device_only" => ("只能在应用中进行此操作", "This can only be done from the app"),
        "forbidden" => ("没有权限进行此操作", "You don't have permission for this"),
        "human_check" => ("人机验证未通过，请重试", "The human check failed; try again"),
        _ => ("服务暂时不可用，请稍后再试", "The service is unavailable; try again later"),
    };
    if lang == Lang::Zh {
        zh
    } else {
        en
    }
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

pub(crate) type ApiResult = Result<Response, ApiError>;

pub(crate) fn lang(headers: &HeaderMap) -> Lang {
    Lang::from_accept_language(headers.get(header::ACCEPT_LANGUAGE).and_then(|v| v.to_str().ok()))
}

pub(crate) fn parse<T: DeserializeOwned>(body: &Bytes, lang: Lang) -> Result<T, ApiError> {
    serde_json::from_slice(body).map_err(|_| ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang))
}

pub(crate) fn normalize_email(raw: &str, lang: Lang) -> Result<String, ApiError> {
    let email = raw.trim().to_lowercase();
    let valid = email.len() <= 254
        && email.split_once('@').is_some_and(|(local, domain)| {
            !local.is_empty()
                && local.len() <= 64
                && domain.contains('.')
                && !domain.starts_with('.')
                && !domain.ends_with('.')
                && !email.chars().any(|c| c.is_whitespace() || c.is_control())
        })
        && email.matches('@').count() == 1;
    if valid {
        Ok(email)
    } else {
        Err(ApiError::new(StatusCode::BAD_REQUEST, "email_invalid", lang))
    }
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
        self.store
            .put_code(email, purpose, &self.code_mac(email, purpose, &code), crate::now() + self.config.code_ttl)
            .map_err(|e| ApiError::internal(lang, e))?;
        let notice = if purpose == "signup" { Notice::SignupCode { code } } else { Notice::RecoverCode { code } };
        self.mailer.send(email, notice, lang).await.map_err(|e| ApiError::internal(lang, e))
    }

    fn check_code(&self, email: &str, purpose: &str, code: &str, lang: Lang) -> Result<(), ApiError> {
        let code: String = code.chars().filter(|c| c.is_ascii_digit()).collect();
        if code.len() != 6 {
            return Err(ApiError::new(StatusCode::BAD_REQUEST, "code_invalid", lang));
        }
        match self
            .store
            .check_code(email, purpose, &self.code_mac(email, purpose, &code), crate::now(), self.config.code_attempts)
            .map_err(|e| ApiError::internal(lang, e))?
        {
            CodeCheck::Ok => Ok(()),
            CodeCheck::Wrong => Err(ApiError::new(StatusCode::BAD_REQUEST, "code_invalid", lang)),
            CodeCheck::Expired => Err(ApiError::new(StatusCode::BAD_REQUEST, "code_expired", lang)),
            CodeCheck::TooManyAttempts => Err(ApiError::new(StatusCode::BAD_REQUEST, "too_many_attempts", lang)),
        }
    }

    /// The session behind a bearer token or the session cookie, and its token MAC.
    pub(crate) fn session(&self, headers: &HeaderMap, lang: Lang) -> Result<(crate::store::Session, String), ApiError> {
        let token = bearer(headers).or_else(|| cookie(headers, COOKIE)).ok_or_else(|| ApiError::new(StatusCode::UNAUTHORIZED, "unauthorized", lang))?;
        let mac = self.token_mac(&token);
        let session = self
            .store
            .touch_session(&mac, crate::now(), self.config.web_session_ttl)
            .map_err(|e| ApiError::internal(lang, e))?
            .ok_or_else(|| ApiError::new(StatusCode::UNAUTHORIZED, "unauthorized", lang))?;
        Ok((session, mac))
    }

    /// The signed-in account; a disabled one counts as signed out.
    pub(crate) fn signed_in(&self, headers: &HeaderMap, lang: Lang) -> Result<(crate::store::Session, crate::store::Account), ApiError> {
        let (session, _) = self.session(headers, lang)?;
        let account = self
            .store
            .account_by_id(session.account_id)
            .map_err(|e| ApiError::internal(lang, e))?
            .ok_or_else(|| ApiError::new(StatusCode::UNAUTHORIZED, "unauthorized", lang))?;
        // Disabling ends sessions; a token that slipped through still gets a clear answer.
        if account.disabled {
            return Err(ApiError::new(StatusCode::FORBIDDEN, "account_disabled", lang));
        }
        Ok((session, account))
    }

    /// Limits code requests per client IP, and runs the human check when one is configured.
    async fn guard_codes(&self, headers: &HeaderMap, captcha: Option<&str>, lang: Lang) -> Result<(), ApiError> {
        let ip = client_ip(headers);
        if let Some(ip) = &ip {
            self.limits
                .check(&format!("code-ip:{ip}"), self.config.codes_per_ip_hour, Duration::from_secs(3600))
                .map_err(|w| ApiError::rate_limited(lang, w))?;
        }
        let Some(t) = &self.config.turnstile else { return Ok(()) };
        let failed = || ApiError::new(StatusCode::BAD_REQUEST, "human_check", lang);
        let response = captcha.filter(|c| !c.is_empty() && c.len() <= 2048).ok_or_else(failed)?;
        let mut form = vec![("secret", t.secret.as_str()), ("response", response)];
        if let Some(ip) = &ip {
            form.push(("remoteip", ip.as_str()));
        }
        let reply =
            reqwest::Client::new().post(&t.verify_url).timeout(Duration::from_secs(10)).form(&form).send().await.map_err(|e| ApiError::internal(lang, e))?;
        let body: Value = reply.json().await.map_err(|e| ApiError::internal(lang, e))?;
        if body["success"].as_bool() == Some(true) {
            Ok(())
        } else {
            Err(failed())
        }
    }

    fn session_cookie(&self, token: &str, max_age: i64) -> HeaderValue {
        let secure = if self.config.secure_cookie { "; Secure" } else { "" };
        HeaderValue::from_str(&format!("{COOKIE}={token}; Path=/; HttpOnly; SameSite=Lax; Max-Age={max_age}{secure}")).expect("cookie header")
    }
}

/// The client address the gateway put in X-Forwarded-For (its last entry).
fn client_ip(headers: &HeaderMap) -> Option<String> {
    let value = headers.get("x-forwarded-for")?.to_str().ok()?;
    value.rsplit(',').next().map(|ip| ip.trim().to_string()).filter(|ip| !ip.is_empty())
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

/// Bound Argon2 memory and CPU, including work whose HTTP request was cancelled.
struct KeyWorkers {
    slots: Arc<tokio::sync::Semaphore>,
    workers: Arc<tokio::sync::Semaphore>,
}
impl KeyWorkers {
    fn new(active: usize, queued: usize) -> Self {
        Self { slots: Arc::new(tokio::sync::Semaphore::new(active + queued)), workers: Arc::new(tokio::sync::Semaphore::new(active)) }
    }

    async fn run<T: Send + 'static>(&self, lang: Lang, work: impl FnOnce() -> T + Send + 'static) -> Result<T, ApiError> {
        let slot = self.slots.clone().try_acquire_owned().map_err(|_| ApiError::rate_limited(lang, Duration::from_secs(1)))?;
        let worker = self.workers.clone().acquire_owned().await.map_err(|e| ApiError::internal(lang, e))?;
        tokio::task::spawn_blocking(move || {
            // Aborting the waiter cannot release capacity while Argon2 still runs.
            let (_slot, _worker) = (slot, worker);
            work()
        })
        .await
        .map_err(|e| ApiError::internal(lang, e))
    }
}

fn key_workers() -> &'static KeyWorkers {
    static WORKERS: std::sync::OnceLock<KeyWorkers> = std::sync::OnceLock::new();
    WORKERS.get_or_init(|| KeyWorkers::new(2, 16))
}

async fn hash_key(normalized: String, lang: Lang) -> Result<String, ApiError> {
    key_workers().run(lang, move || crypto::hash_key(&normalized)).await
}

async fn verify_key(normalized: String, hash: Option<String>, lang: Lang) -> Result<bool, ApiError> {
    key_workers()
        .run(lang, move || {
            // Initializing the timing-equalization hash is also expensive: keep it off Tokio.
            crypto::verify_key(&normalized, hash.as_deref().unwrap_or_else(|| crypto::dummy_key_hash()))
        })
        .await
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
struct EmailBody {
    email: String,
    /// The Turnstile response, when the human check is on.
    #[serde(default)]
    captcha: Option<String>,
}

async fn public_config(State(s): State<AppState>) -> Json<Value> {
    Json(json!({ "turnstile_site_key": s.config.turnstile.as_ref().map(|t| t.site_key.clone()) }))
}

#[derive(Deserialize)]
struct CodeBody {
    email: String,
    code: String,
}

#[derive(Deserialize)]
struct DeviceInfo {
    id: String,
    name: String,
    #[serde(default)]
    model: String,
    #[serde(default)]
    os: String,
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
    // The human check and IP limit come first, so the "taken" answer can't be farmed.
    s.guard_codes(&headers, req.captcha.as_deref(), lang).await?;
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
    let account = s.store.create_account(&email, &hash, &normalized[12..], crate::now()).map_err(|e| ApiError::internal(lang, e))?;
    s.store.ensure_license(account.id, crate::now(), s.config.trial_seconds).map_err(|e| ApiError::internal(lang, e))?;
    if let Err(e) = s.mailer.send(&email, Notice::KeyIssued, lang).await {
        tracing::warn!("welcome mail failed: {e:#}");
    }
    Ok(Json(json!({ "key": key, "account": { "email": account.email, "created": iso(account.created) } })).into_response())
}

async fn recover_start(State(s): State<AppState>, headers: HeaderMap, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let req: EmailBody = parse(&body, lang)?;
    let email = normalize_email(&req.email, lang)?;
    s.guard_codes(&headers, req.captcha.as_deref(), lang).await?;
    s.limit_codes(&email, "recover", lang)?;
    // The same answer whether or not the address is registered (or disabled).
    if s.store.account(&email).map_err(|e| ApiError::internal(lang, e))?.is_some_and(|a| !a.disabled) {
        s.issue_code(&email, "recover", lang).await?;
    }
    Ok(Json(json!({ "sent": true, "expires_in": s.config.code_ttl })).into_response())
}

async fn recover_verify(State(s): State<AppState>, headers: HeaderMap, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let req: CodeBody = parse(&body, lang)?;
    let email = normalize_email(&req.email, lang)?;
    s.check_code(&email, "recover", &req.code, lang)?;
    let account =
        s.store.account(&email).map_err(|e| ApiError::internal(lang, e))?.ok_or_else(|| ApiError::new(StatusCode::BAD_REQUEST, "code_invalid", lang))?;
    if account.disabled {
        return Err(ApiError::new(StatusCode::FORBIDDEN, "account_disabled", lang));
    }
    let key = crypto::new_key();
    let normalized = crypto::normalize_key(&key).expect("generated key is valid");
    let hash = hash_key(normalized.clone(), lang).await?;
    if !s.store.replace_key(&account, &hash, &normalized[12..], crate::now(), None).map_err(|e| ApiError::internal(lang, e))? {
        return Err(ApiError::new(StatusCode::UNAUTHORIZED, "unauthorized", lang));
    }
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
        (Some(k), Some(a)) => (k.clone(), Some(a.key_hash.clone())),
        _ => ("0000000000000001".to_string(), None),
    };
    let matched = verify_key(candidate, hash, lang).await?;
    let (Some(account), true, Some(_)) = (account, matched, normalized) else {
        return Err(ApiError::new(StatusCode::UNAUTHORIZED, "credentials_invalid", lang));
    };
    s.limits.reset(&limit_key);
    if account.disabled {
        return Err(ApiError::new(StatusCode::FORBIDDEN, "account_disabled", lang));
    }

    let now = crate::now();
    let token = crypto::new_token();
    let mac = s.token_mac(&token);
    let device = req.device.map(|device| DeviceInfo {
        id: device.id.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-').take(64).collect(),
        name: device.name.chars().filter(|c| !c.is_control()).take(80).collect(),
        model: device.model.chars().take(80).collect(),
        os: device.os.chars().take(80).collect(),
    });
    if device.as_ref().is_some_and(|d| d.id.is_empty() || d.name.is_empty()) {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "bad_request", lang));
    }
    let ttl = if device.is_some() { 10 * 365 * 86400 } else { s.config.web_session_ttl };
    use crate::store::{LoginDevice, LoginOutcome, LoginRequest};
    let outcome = s
        .store
        .login(LoginRequest {
            account: &account,
            token_mac: &mac,
            device: device.as_ref().map(|d| LoginDevice { id: &d.id, name: &d.name, model: &d.model, os: &d.os }),
            now,
            expires: now.saturating_add(ttl),
            trial_seconds: s.config.trial_seconds,
        })
        .map_err(|e| ApiError::internal(lang, e))?;
    let new_device = match outcome {
        LoginOutcome::SignedIn { new_device } => new_device,
        LoginOutcome::InvalidCredentials => return Err(ApiError::new(StatusCode::UNAUTHORIZED, "credentials_invalid", lang)),
        LoginOutcome::Disabled => return Err(ApiError::new(StatusCode::FORBIDDEN, "account_disabled", lang)),
        LoginOutcome::SeatsFull => return Err(ApiError::new(StatusCode::FORBIDDEN, "seats_full", lang)),
        LoginOutcome::TrialUsed => return Err(ApiError::new(StatusCode::FORBIDDEN, "trial_used", lang)),
    };
    if let Some(device) = device {
        if new_device {
            if let Err(e) = s.mailer.send(&email, Notice::NewDevice { name: device.name }, lang).await {
                tracing::warn!("device notice failed: {e:#}");
            }
        }
        Ok(Json(json!({ "token": token, "device_id": device.id })).into_response())
    } else {
        let mut response = Json(json!({ "token": token, "expires_in": ttl })).into_response();
        response.headers_mut().insert(header::SET_COOKIE, s.session_cookie(&token, ttl));
        Ok(response)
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
    let (_, account) = s.signed_in(&headers, lang)?;
    let license = crate::billing::license_json(&s, account.id, lang)?;
    let devices: Vec<Value> = s
        .store
        .devices(account.id, crate::now())
        .map_err(|e| ApiError::internal(lang, e))?
        .into_iter()
        .map(|d| json!({ "id": d.id, "name": d.name, "kind": d.kind, "last": iso(d.last), "model": d.model, "os": d.os, "created": iso(d.created) }))
        .collect();
    Ok(Json(json!({
        "email": account.email,
        "created": iso(account.created),
        "plan": account.plan,
        "key": { "tail": account.key_tail, "issued": iso(account.key_issued) },
        "devices": devices,
        "license": license,
        "admin": s.config.admin_emails.contains(&account.email),
    }))
    .into_response())
}

async fn rotate_key(State(s): State<AppState>, headers: HeaderMap) -> ApiResult {
    let lang = lang(&headers);
    let (session, mac) = s.session(&headers, lang)?;
    let account = s
        .store
        .account_by_id(session.account_id)
        .map_err(|e| ApiError::internal(lang, e))?
        .ok_or_else(|| ApiError::new(StatusCode::UNAUTHORIZED, "unauthorized", lang))?;
    let key = crypto::new_key();
    let normalized = crypto::normalize_key(&key).expect("generated key is valid");
    let hash = hash_key(normalized.clone(), lang).await?;
    // Revalidate after hashing: recovery, revocation and disabling must win.
    if !s.store.replace_key(&account, &hash, &normalized[12..], crate::now(), Some(&mac)).map_err(|e| ApiError::internal(lang, e))? {
        return Err(ApiError::new(StatusCode::UNAUTHORIZED, "unauthorized", lang));
    }
    if let Err(e) = s.mailer.send(&account.email, Notice::KeyRotated, lang).await {
        tracing::warn!("notice mail failed: {e:#}");
    }
    Ok(Json(json!({ "key": key })).into_response())
}

#[derive(Deserialize)]
struct DeleteBody {
    confirm_email: String,
}

/// Deletes the signed-in account. The address must be typed again as confirmation.
async fn delete_account(State(s): State<AppState>, headers: HeaderMap, body: Bytes) -> ApiResult {
    let lang = lang(&headers);
    let (session, _) = s.session(&headers, lang)?;
    let req: DeleteBody = parse(&body, lang)?;
    let account = s
        .store
        .account_by_id(session.account_id)
        .map_err(|e| ApiError::internal(lang, e))?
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
    fn config_from(vars: &[(&str, &str)]) -> anyhow::Result<Config> {
        let vars: std::collections::HashMap<String, String> = vars.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
        Config::from_lookup(|name| vars.get(name).cloned())
    }

    const SECRET: &str = "0123456789abcdef0123456789abcdef";
    const SEED: &str = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=";

    #[test]
    fn production_refuses_to_start_without_its_secret_or_license_key() {
        let missing_secret = config_from(&[("LICENSE_SIGNING_KEY", SEED)]).err().expect("no SERVER_SECRET");
        assert!(missing_secret.to_string().contains("SERVER_SECRET is not set"), "{missing_secret}");
        let missing_key = config_from(&[("SERVER_SECRET", SECRET)]).err().expect("no LICENSE_SIGNING_KEY");
        assert!(missing_key.to_string().contains("LICENSE_SIGNING_KEY is not set"), "{missing_key}");
        // An empty value counts as missing, as `crate::env` always treated it.
        assert!(config_from(&[("SERVER_SECRET", ""), ("LICENSE_SIGNING_KEY", SEED)]).is_err());
        assert!(config_from(&[("COOKIE_SECURE", "1"), ("SERVER_SECRET", SECRET)]).is_err());
    }

    #[test]
    fn production_starts_with_both_and_keeps_the_given_key() {
        let config = config_from(&[("SERVER_SECRET", SECRET), ("LICENSE_SIGNING_KEY", SEED)]).unwrap();
        assert!(config.secure_cookie);
        assert_eq!(config.secret, SECRET.as_bytes());
        let seed: [u8; 32] = std::array::from_fn(|i| i as u8);
        assert_eq!(config.license_key.to_bytes(), seed);
        assert!(config_from(&[("SERVER_SECRET", "short"), ("LICENSE_SIGNING_KEY", SEED)]).is_err(), "a short secret is still refused");
    }

    #[test]
    fn plain_http_development_still_runs_with_stand_ins() {
        let config = config_from(&[("COOKIE_SECURE", "0")]).unwrap();
        assert!(!config.secure_cookie);
        assert!(config.secret.len() >= 32);
        let again = config_from(&[("COOKIE_SECURE", "0")]).unwrap();
        assert_ne!(config.secret, again.secret, "a fresh stand-in each start");
    }

    use super::*;

    #[tokio::test]
    async fn cancelled_key_requests_keep_capacity_until_blocking_work_finishes() {
        let pool = Arc::new(KeyWorkers::new(1, 0));
        let (started, running) = tokio::sync::oneshot::channel();
        let (release, wait) = std::sync::mpsc::channel();
        let worker = pool.clone();
        let request = tokio::spawn(async move {
            worker
                .run(Lang::En, move || {
                    let _ = started.send(());
                    wait.recv().unwrap();
                })
                .await
        });
        running.await.unwrap();
        request.abort();
        assert!(request.await.is_err());
        let rejected = pool.run(Lang::En, || ()).await;
        assert!(matches!(rejected, Err(ApiError { status: StatusCode::TOO_MANY_REQUESTS, .. })));
        release.send(()).unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while pool.slots.available_permits() == 0 {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        assert!(pool.run(Lang::En, || 42).await.is_ok());
    }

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
