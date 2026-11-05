//! End-to-end tests of the account API and the gateway, with an in-memory database and
//! an in-memory mailer.

use std::net::SocketAddr;
use std::sync::{Arc, Mutex};

use axum::body::Body;
use axum::http::{header, Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::{json, Value};
use sluice_server::account::{self, Config, Service};
use sluice_server::limit::Limiter;
use sluice_server::mail::{Mailer, Notice};
use sluice_server::store::Store;
use tower::ServiceExt;

fn service() -> Arc<Service> {
    Arc::new(Service {
        store: Store::open(":memory:").unwrap(),
        mailer: Mailer::Memory(Mutex::new(Vec::new())),
        limits: Limiter::default(),
        config: Config { secret: b"test-secret-test-secret-test-secret!".to_vec(), code_ttl: 600, code_attempts: 5, web_session_ttl: 86400, secure_cookie: false },
    })
}

struct Reply { status: StatusCode, json: Value, cookie: Option<String>, retry_after: Option<String> }

async fn call(s: &Arc<Service>, method: &str, path: &str, body: Option<Value>, token: Option<&str>, lang: &str) -> Reply {
    let mut req = Request::builder().method(method).uri(path).header(header::ACCEPT_LANGUAGE, lang);
    if let Some(t) = token { req = req.header(header::AUTHORIZATION, format!("Bearer {t}")); }
    let req = match body {
        Some(b) => req.header(header::CONTENT_TYPE, "application/json").body(Body::from(b.to_string())).unwrap(),
        None => req.body(Body::empty()).unwrap(),
    };
    let res = account::router(s.clone()).oneshot(req).await.unwrap();
    let status = res.status();
    let cookie = res.headers().get(header::SET_COOKIE).map(|v| v.to_str().unwrap().to_string());
    let retry_after = res.headers().get(header::RETRY_AFTER).map(|v| v.to_str().unwrap().to_string());
    let bytes = res.into_body().collect().await.unwrap().to_bytes();
    let json = if bytes.is_empty() { Value::Null } else { serde_json::from_slice(&bytes).unwrap() };
    Reply { status, json, cookie, retry_after }
}

async fn post(s: &Arc<Service>, path: &str, body: Value) -> Reply { call(s, "POST", path, Some(body), None, "en").await }

/// Signs up `email` and returns its key.
async fn sign_up(s: &Arc<Service>, email: &str) -> String {
    assert_eq!(post(s, "/v1/auth/signup/start", json!({ "email": email })).await.status, StatusCode::OK);
    let code = s.mailer.last_code(&email.trim().to_lowercase()).unwrap();
    let r = post(s, "/v1/auth/signup/verify", json!({ "email": email, "code": code })).await;
    assert_eq!(r.status, StatusCode::OK, "{}", r.json);
    r.json["key"].as_str().unwrap().to_string()
}

async fn sign_in(s: &Arc<Service>, email: &str, key: &str) -> Reply {
    post(s, "/v1/auth/session", json!({ "email": email, "key": key })).await
}

#[tokio::test]
async fn sign_up_sign_in_rotate_recover_and_sign_out() {
    let s = service();
    let key = sign_up(&s, " Ada@Example.com ").await;
    assert!(key.starts_with("SLC-") && key.len() == 23);
    assert!(s.mailer.sent().iter().any(|(_, n)| *n == Notice::KeyIssued));

    // The email is registered once.
    let again = post(&s, "/v1/auth/signup/start", json!({ "email": "ada@example.com" })).await;
    assert_eq!((again.status, again.json["error"].as_str()), (StatusCode::CONFLICT, Some("email_taken")));

    // Sign in with a sloppy copy of the key; the web session also sets a cookie.
    let loose = key.to_lowercase().replace('-', " ").replace('0', "o");
    let session = sign_in(&s, "ADA@example.com", &loose).await;
    assert_eq!(session.status, StatusCode::OK, "{}", session.json);
    let cookie = session.cookie.unwrap();
    assert!(cookie.starts_with("sluice_session=") && cookie.contains("HttpOnly") && cookie.contains("SameSite=Lax"));
    let token = session.json["token"].as_str().unwrap().to_string();

    let me = call(&s, "GET", "/v1/account", None, Some(&token), "en").await;
    assert_eq!(me.status, StatusCode::OK);
    assert_eq!(me.json["email"], "ada@example.com");
    assert_eq!(me.json["key"]["tail"].as_str().unwrap(), &key.replace('-', "")[15..]);
    assert_eq!(me.json["devices"][0]["kind"], "browser");

    // The cookie works on its own too.
    let token_from_cookie = cookie.split(';').next().unwrap().to_string();
    let req = Request::builder().uri("/v1/account").header(header::COOKIE, token_from_cookie).body(Body::empty()).unwrap();
    assert_eq!(account::router(s.clone()).oneshot(req).await.unwrap().status(), StatusCode::OK);

    // A second session, then rotate from the first: only the first stays signed in.
    let other = sign_in(&s, "ada@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    let rotated = call(&s, "POST", "/v1/account/key/rotate", None, Some(&token), "en").await;
    assert_eq!(rotated.status, StatusCode::OK);
    let new_key = rotated.json["key"].as_str().unwrap().to_string();
    assert_eq!(call(&s, "GET", "/v1/account", None, Some(&token), "en").await.status, StatusCode::OK);
    assert_eq!(call(&s, "GET", "/v1/account", None, Some(&other), "en").await.status, StatusCode::UNAUTHORIZED);
    assert_eq!(sign_in(&s, "ada@example.com", &key).await.status, StatusCode::UNAUTHORIZED);
    assert_eq!(sign_in(&s, "ada@example.com", &new_key).await.status, StatusCode::OK);

    // Recovery issues another key and ends every session.
    assert_eq!(post(&s, "/v1/auth/recover/start", json!({ "email": "ada@example.com" })).await.status, StatusCode::OK);
    let code = s.mailer.last_code("ada@example.com").unwrap();
    let recovered = post(&s, "/v1/auth/recover/verify", json!({ "email": "ada@example.com", "code": code })).await;
    assert_eq!(recovered.status, StatusCode::OK);
    assert_eq!(call(&s, "GET", "/v1/account", None, Some(&token), "en").await.status, StatusCode::UNAUTHORIZED);
    assert_eq!(sign_in(&s, "ada@example.com", &new_key).await.status, StatusCode::UNAUTHORIZED);
    let last = sign_in(&s, "ada@example.com", recovered.json["key"].as_str().unwrap()).await.json["token"].as_str().unwrap().to_string();

    // Sign out ends the session and clears the cookie.
    let out = call(&s, "DELETE", "/v1/auth/session", None, Some(&last), "en").await;
    assert_eq!(out.status, StatusCode::NO_CONTENT);
    assert!(out.cookie.unwrap().contains("Max-Age=0"));
    assert_eq!(call(&s, "GET", "/v1/account", None, Some(&last), "en").await.status, StatusCode::UNAUTHORIZED);
}

#[tokio::test]
async fn devices_sign_in_once_are_announced_and_can_be_revoked() {
    let s = service();
    let key = sign_up(&s, "mac@example.com").await;
    let device = json!({ "id": "C0FFEE-1", "name": "Ada's MacBook Pro", "model": "Mac15,3", "os": "macOS 26.1" });
    let r = post(&s, "/v1/auth/session", json!({ "email": "mac@example.com", "key": key, "device": device })).await;
    assert_eq!(r.status, StatusCode::OK);
    assert!(r.cookie.is_none(), "device tokens are not cookies");
    let device_token = r.json["token"].as_str().unwrap().to_string();
    post(&s, "/v1/auth/session", json!({ "email": "mac@example.com", "key": key, "device": device })).await;
    let notices = s.mailer.sent().into_iter().filter(|(_, n)| matches!(n, Notice::NewDevice { .. })).count();
    assert_eq!(notices, 1, "only the first sign-in of a device is announced");

    let web = sign_in(&s, "mac@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    let me = call(&s, "GET", "/v1/account", None, Some(&web), "en").await;
    let kinds: Vec<&str> = me.json["devices"].as_array().unwrap().iter().map(|d| d["kind"].as_str().unwrap()).collect();
    assert_eq!(kinds, ["browser", "mac"]);

    assert_eq!(call(&s, "DELETE", "/v1/account/devices/C0FFEE-1", None, Some(&web), "en").await.status, StatusCode::NO_CONTENT);
    assert_eq!(call(&s, "GET", "/v1/account", None, Some(&device_token), "en").await.status, StatusCode::UNAUTHORIZED);
    assert_eq!(call(&s, "DELETE", "/v1/account/devices/C0FFEE-1", None, Some(&web), "en").await.status, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn codes_are_single_use_limited_and_expire() {
    let s = service();
    post(&s, "/v1/auth/signup/start", json!({ "email": "c@example.com" })).await;
    let code = s.mailer.last_code("c@example.com").unwrap();
    let wrong = if code == "000000" { "111111" } else { "000000" };
    for _ in 0..4 {
        let r = post(&s, "/v1/auth/signup/verify", json!({ "email": "c@example.com", "code": wrong })).await;
        assert_eq!(r.json["error"], "code_invalid");
    }
    let fifth = post(&s, "/v1/auth/signup/verify", json!({ "email": "c@example.com", "code": wrong })).await;
    assert_eq!(fifth.json["error"], "too_many_attempts");
    // After too many attempts even the right code is gone.
    let late = post(&s, "/v1/auth/signup/verify", json!({ "email": "c@example.com", "code": code })).await;
    assert_eq!(late.json["error"], "code_invalid");

    // An expired code.
    s.store.put_code("e@example.com", "signup", "unused", sluice_server::now() - 1).unwrap();
    let expired = post(&s, "/v1/auth/signup/verify", json!({ "email": "e@example.com", "code": "123456" })).await;
    assert_eq!(expired.json["error"], "code_expired");

    // A used code cannot be used again.
    let s2 = service();
    sign_up(&s2, "once@example.com").await;
    let code = s2.mailer.last_code("once@example.com").unwrap();
    let reuse = post(&s2, "/v1/auth/signup/verify", json!({ "email": "once@example.com", "code": code })).await;
    assert_eq!(reuse.json["error"], "code_invalid");
}

#[tokio::test]
async fn code_requests_are_rate_limited_per_address() {
    let s = service();
    assert_eq!(post(&s, "/v1/auth/signup/start", json!({ "email": "r@example.com" })).await.status, StatusCode::OK);
    let second = post(&s, "/v1/auth/signup/start", json!({ "email": "r@example.com" })).await;
    assert_eq!((second.status, second.json["error"].as_str()), (StatusCode::TOO_MANY_REQUESTS, Some("rate_limited")));
    assert!(second.retry_after.unwrap().parse::<u64>().unwrap() > 0);
    assert_eq!(post(&s, "/v1/auth/signup/start", json!({ "email": "other@example.com" })).await.status, StatusCode::OK);
}

#[tokio::test]
async fn sign_in_does_not_reveal_registered_addresses() {
    let s = service();
    let key = sign_up(&s, "known@example.com").await;
    let wrong_key = sign_in(&s, "known@example.com", "SLC-0000-0000-0000-0000").await;
    let unknown = sign_in(&s, "nobody@example.com", &key).await;
    let garbage = sign_in(&s, "known@example.com", "not a key").await;
    for r in [&wrong_key, &unknown, &garbage] {
        assert_eq!((r.status, &r.json), (StatusCode::UNAUTHORIZED, &json!({ "error": "credentials_invalid", "message": "The email or key is incorrect" })));
    }
    // Recovery answers the same for unknown addresses, and mails nothing.
    let before = s.mailer.sent().len();
    let r = post(&s, "/v1/auth/recover/start", json!({ "email": "nobody@example.com" })).await;
    assert_eq!((r.status, r.json["sent"].as_bool()), (StatusCode::OK, Some(true)));
    assert_eq!(s.mailer.sent().len(), before);
}

#[tokio::test]
async fn sign_in_attempts_are_limited_and_reset_on_success() {
    let s = service();
    let key = sign_up(&s, "b@example.com").await;
    for _ in 0..9 { sign_in(&s, "b@example.com", "SLC-0000-0000-0000-0000").await; }
    assert_eq!(sign_in(&s, "b@example.com", &key).await.status, StatusCode::OK);
    for _ in 0..10 { sign_in(&s, "b@example.com", "SLC-0000-0000-0000-0000").await; }
    assert_eq!(sign_in(&s, "b@example.com", &key).await.status, StatusCode::TOO_MANY_REQUESTS);
}

#[tokio::test]
async fn errors_speak_the_request_language_and_reject_bad_input() {
    let s = service();
    let zh = call(&s, "POST", "/v1/auth/signup/start", Some(json!({ "email": "bad" })), None, "zh-CN,zh;q=0.9").await;
    assert_eq!(zh.json, json!({ "error": "email_invalid", "message": "请输入有效的邮箱地址" }));
    let en = call(&s, "POST", "/v1/auth/signup/start", Some(json!({ "email": "bad" })), None, "en-US").await;
    assert_eq!(en.json["message"], "Enter a valid email address");
    let malformed = call(&s, "POST", "/v1/auth/session", Some(json!({ "email": 1 })), None, "en").await;
    assert_eq!((malformed.status, malformed.json["error"].as_str()), (StatusCode::BAD_REQUEST, Some("bad_request")));
    assert_eq!(call(&s, "GET", "/v1/account", None, None, "en").await.status, StatusCode::UNAUTHORIZED);
    assert_eq!(call(&s, "GET", "/v1/nothing", None, None, "en").await.json["error"], "not_found");
}

// ---------- gateway ----------

async fn spawn(app: axum::Router) -> SocketAddr {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app.into_make_service_with_connect_info::<SocketAddr>()).await.unwrap() });
    addr
}

fn gateway_config(upstream: String, site: &std::path::Path, auth_per_minute: usize) -> sluice_server::gateway::Config {
    sluice_server::gateway::Config {
        site_dir: site.to_path_buf(),
        downloads_dir: site.join("downloads"),
        upstream,
        trust_forwarded: false,
        https: true,
        auth_per_minute,
        api_per_minute: 120,
    }
}

fn site_dir() -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("sluice-site-{}", rand_suffix()));
    std::fs::create_dir_all(dir.join("downloads")).unwrap();
    std::fs::write(dir.join("index.html"), "<h1>home</h1>").unwrap();
    std::fs::write(dir.join("downloads/Sluice.dmg"), "dmg").unwrap();
    dir
}

fn rand_suffix() -> u64 { std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos() as u64 }

#[tokio::test]
async fn gateway_serves_the_site_and_proxies_the_api() {
    let s = service();
    let upstream = spawn(account::router(s.clone())).await;
    let site = site_dir();
    let gw = spawn(sluice_server::gateway::router(gateway_config(format!("http://{upstream}"), &site, 20))).await;
    let client = reqwest::Client::new();

    let home = client.get(format!("http://{gw}/")).send().await.unwrap();
    assert_eq!(home.status(), 200);
    for h in ["content-security-policy", "x-content-type-options", "x-frame-options", "strict-transport-security", "x-request-id"] {
        assert!(home.headers().contains_key(h), "{h}");
    }
    assert_eq!(home.text().await.unwrap(), "<h1>home</h1>");
    assert_eq!(client.get(format!("http://{gw}/downloads/Sluice.dmg")).send().await.unwrap().text().await.unwrap(), "dmg");

    // A full sign-up and sign-in through the gateway; the session cookie comes back.
    let health = client.get(format!("http://{gw}/api/v1/health")).send().await.unwrap();
    assert_eq!(health.headers()["cache-control"], "no-store");
    let start = client.post(format!("http://{gw}/api/v1/auth/signup/start")).json(&json!({ "email": "gw@example.com" })).send().await.unwrap();
    assert_eq!(start.status(), 200);
    let code = s.mailer.last_code("gw@example.com").unwrap();
    let verify: Value = client.post(format!("http://{gw}/api/v1/auth/signup/verify")).json(&json!({ "email": "gw@example.com", "code": code })).send().await.unwrap().json().await.unwrap();
    let signin = client.post(format!("http://{gw}/api/v1/auth/session")).json(&json!({ "email": "gw@example.com", "key": verify["key"] })).send().await.unwrap();
    let cookie = signin.headers()["set-cookie"].to_str().unwrap().split(';').next().unwrap().to_string();
    let me: Value = client.get(format!("http://{gw}/api/v1/account")).header("cookie", cookie).send().await.unwrap().json().await.unwrap();
    assert_eq!(me["email"], "gw@example.com");

    // Bodies over 16 KB, other methods and non-JSON posts stop at the gateway.
    let big = client.post(format!("http://{gw}/api/v1/auth/session")).header("content-type", "application/json").body(vec![b' '; 20_000]).send().await.unwrap();
    assert_eq!(big.status(), 413);
    assert_eq!(client.put(format!("http://{gw}/api/v1/account")).send().await.unwrap().status(), 405);
    let form = client.post(format!("http://{gw}/api/v1/auth/session")).header("content-type", "text/plain").body("x").send().await.unwrap();
    assert_eq!(form.status(), 415);
}

#[tokio::test]
async fn gateway_limits_auth_calls_per_ip_and_reports_a_dead_upstream() {
    let site = site_dir();
    // Nothing listens on this port.
    let gw = spawn(sluice_server::gateway::router(gateway_config("http://127.0.0.1:9".into(), &site, 2))).await;
    let client = reqwest::Client::new();
    let url = format!("http://{gw}/api/v1/auth/recover/start");
    let first = client.post(&url).json(&json!({ "email": "x@example.com" })).send().await.unwrap();
    assert_eq!(first.status(), 502);
    let body: Value = first.json().await.unwrap();
    assert_eq!(body["error"], "server_error");
    client.post(&url).json(&json!({})).send().await.unwrap();
    let third = client.post(&url).json(&json!({})).send().await.unwrap();
    assert_eq!(third.status(), 429);
    assert!(third.headers().contains_key("retry-after"));
}

#[tokio::test]
async fn accounts_can_be_deleted_with_their_email_as_confirmation() {
    let s = service();
    let key = sign_up(&s, "gone@example.com").await;
    let token = sign_in(&s, "gone@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    let wrong = call(&s, "DELETE", "/v1/account", Some(json!({ "confirm_email": "other@example.com" })), Some(&token), "en").await;
    assert_eq!((wrong.status, wrong.json["error"].as_str()), (StatusCode::BAD_REQUEST, Some("confirm_mismatch")));
    let ok = call(&s, "DELETE", "/v1/account", Some(json!({ "confirm_email": "Gone@Example.com" })), Some(&token), "en").await;
    assert_eq!(ok.status, StatusCode::NO_CONTENT);
    assert!(s.mailer.sent().iter().any(|(_, n)| *n == Notice::AccountDeleted));
    assert_eq!(call(&s, "GET", "/v1/account", None, Some(&token), "en").await.status, StatusCode::UNAUTHORIZED);
    assert_eq!(sign_in(&s, "gone@example.com", &key).await.status, StatusCode::UNAUTHORIZED);
    // The address is free again.
    let s2 = s.clone();
    assert_eq!(post(&s2, "/v1/auth/signup/start", json!({ "email": "gone2@example.com" })).await.status, StatusCode::OK);
}

#[test]
fn forwarded_client_ip_is_the_entry_the_trusted_proxy_appended() {
    use axum::http::{HeaderMap, HeaderValue};
    use sluice_server::gateway::client_ip;
    let peer: SocketAddr = "10.0.0.2:5000".parse().unwrap();
    let mut h = HeaderMap::new();
    // The client forged the first entry; the proxy appended the real address.
    h.insert("x-forwarded-for", HeaderValue::from_static("1.2.3.4, 203.0.113.9"));
    assert_eq!(client_ip(&h, peer, true).to_string(), "203.0.113.9");
    assert_eq!(client_ip(&h, peer, false).to_string(), "10.0.0.2");
    assert_eq!(client_ip(&HeaderMap::new(), peer, true).to_string(), "10.0.0.2");
}

#[test]
fn backups_are_complete_copies() {
    let dir = std::env::temp_dir().join(format!("sluice-backup-{}", rand_suffix()));
    std::fs::create_dir_all(&dir).unwrap();
    let db = dir.join("live.db");
    let store = Store::open(db.to_str().unwrap()).unwrap();
    store.create_account("b@example.com", "hash", "TAIL", 1).unwrap();
    let copy = dir.join("copy.db");
    store.backup(copy.to_str().unwrap()).unwrap();
    assert!(store.backup(copy.to_str().unwrap()).is_err(), "never overwrites");
    let restored = Store::open(copy.to_str().unwrap()).unwrap();
    assert_eq!(restored.account("b@example.com").unwrap().unwrap().key_tail, "TAIL");
}
