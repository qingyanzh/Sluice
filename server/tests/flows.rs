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
        config: Config::test(),
    })
}

#[tokio::test]
async fn admin_review_export_matches_filters_and_lifetime_without_term_is_valid() {
    let s = service();
    let key = sign_up(&s, "admin@example.com").await;
    let token = sign_in(&s, "admin@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    let account = s.store.account("admin@example.com").unwrap().unwrap();
    let start = sluice_server::manage::day_start("2026-11-01").unwrap();
    for (id, plan, at) in [("MATCH", "year", start), ("OTHER_PLAN", "lifetime", start), ("OLD", "year", start - 1)] {
        s.store.create_order(id, account.id, plan, "add", 1, 3600, "CNY", at, None).unwrap();
    }
    let query = "status=&plan=year&from=2026-11-01&to=2026-11-30";
    let list = get(&s, &format!("/v1/admin/orders/find?{query}"), &token).await;
    assert_eq!(list.json["orders"].as_array().unwrap().len(), 1);
    let (status, bytes, _) = call_raw(&s, "GET", &format!("/v1/admin/orders.csv?{query}"), vec![], Some(&token), &[]).await;
    assert_eq!(status, StatusCode::OK);
    let csv = String::from_utf8(bytes).unwrap();
    assert!(csv.contains("\"MATCH\""));
    assert!(!csv.contains("OTHER_PLAN") && !csv.contains("\"OLD\""), "{csv}");
    let path = "/v1/admin/accounts/admin@example.com/license";
    let r = call(&s, "POST", path, Some(json!({"kind":"paid", "seats":0, "expires":0, "lifetime_seats":2})), Some(&token), "en").await;
    assert_eq!(r.status, StatusCode::OK, "{}", r.json);
    assert_eq!(r.json["lifetime_seats"], 2);
    assert!(r.json["term"].is_null());
    for (seats, expires) in [(1, 0), (0, -1)] {
        assert_eq!(
            call(&s, "POST", path, Some(json!({"kind":"paid", "seats":seats, "expires":expires})), Some(&token), "en").await.status,
            StatusCode::BAD_REQUEST
        );
    }
}

struct Reply {
    status: StatusCode,
    json: Value,
    cookie: Option<String>,
    retry_after: Option<String>,
}

async fn call(s: &Arc<Service>, method: &str, path: &str, body: Option<Value>, token: Option<&str>, lang: &str) -> Reply {
    let mut req = Request::builder().method(method).uri(path).header(header::ACCEPT_LANGUAGE, lang);
    if let Some(t) = token {
        req = req.header(header::AUTHORIZATION, format!("Bearer {t}"));
    }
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

async fn post(s: &Arc<Service>, path: &str, body: Value) -> Reply {
    call(s, "POST", path, Some(body), None, "en").await
}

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
    for _ in 0..9 {
        sign_in(&s, "b@example.com", "SLC-0000-0000-0000-0000").await;
    }
    assert_eq!(sign_in(&s, "b@example.com", &key).await.status, StatusCode::OK);
    for _ in 0..10 {
        sign_in(&s, "b@example.com", "SLC-0000-0000-0000-0000").await;
    }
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

/// A test's temporary file or directory, removed on drop (also when the test panics),
/// with siblings sharing its name as a prefix (SQLite's `-wal`/`-shm` files).
struct TestPath(std::path::PathBuf);

impl std::ops::Deref for TestPath {
    type Target = std::path::PathBuf;
    fn deref(&self) -> &std::path::PathBuf {
        &self.0
    }
}

impl AsRef<std::path::Path> for TestPath {
    fn as_ref(&self) -> &std::path::Path {
        &self.0
    }
}

impl Drop for TestPath {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
        let _ = std::fs::remove_file(&self.0);
        let (Some(parent), Some(name)) = (self.0.parent(), self.0.file_name().and_then(|n| n.to_str())) else { return };
        for e in std::fs::read_dir(parent).into_iter().flatten().flatten() {
            if e.file_name().to_str().is_some_and(|n| n.starts_with(name) && n != name) {
                let _ = std::fs::remove_file(e.path());
            }
        }
    }
}

fn site_dir() -> TestPath {
    let dir = TestPath(std::env::temp_dir().join(format!("sluice-site-{}", rand_suffix())));
    std::fs::create_dir_all(dir.join("downloads")).unwrap();
    std::fs::write(dir.join("index.html"), "<h1>home</h1>").unwrap();
    std::fs::write(dir.join("downloads/Sluice.dmg"), "dmg").unwrap();
    std::fs::write(dir.join("downloads/appcast.xml"), "<rss/>").unwrap();
    std::fs::write(dir.join("downloads/appcast-arm64.xml"), "<rss>arm64</rss>").unwrap();
    std::fs::write(dir.join("downloads/appcast-x86_64.xml"), "<rss>x86_64</rss>").unwrap();
    dir
}

fn rand_suffix() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos() as u64
}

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
    let dmg = client.get(format!("http://{gw}/downloads/Sluice.dmg")).send().await.unwrap();
    assert_eq!(dmg.headers()["cache-control"], "public, max-age=86400");
    assert_eq!(dmg.text().await.unwrap(), "dmg");
    // The update feed must not be cached, or new releases reach people a day late.
    let feed = client.get(format!("http://{gw}/downloads/appcast.xml")).send().await.unwrap();
    assert_eq!(feed.headers()["cache-control"], "no-cache");
    for arch in ["arm64", "x86_64"] {
        let feed = client.get(format!("http://{gw}/downloads/appcast-{arch}.xml")).send().await.unwrap();
        assert_eq!(feed.status(), 200);
        assert_eq!(feed.headers()["cache-control"], "no-cache");
        assert_eq!(feed.text().await.unwrap(), format!("<rss>{arch}</rss>"));
    }

    // A full sign-up and sign-in through the gateway; the session cookie comes back.
    let health = client.get(format!("http://{gw}/api/v1/health")).send().await.unwrap();
    assert_eq!(health.headers()["cache-control"], "no-store");
    let start = client.post(format!("http://{gw}/api/v1/auth/signup/start")).json(&json!({ "email": "gw@example.com" })).send().await.unwrap();
    assert_eq!(start.status(), 200);
    let code = s.mailer.last_code("gw@example.com").unwrap();
    let verify: Value = client
        .post(format!("http://{gw}/api/v1/auth/signup/verify"))
        .json(&json!({ "email": "gw@example.com", "code": code }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let signin =
        client.post(format!("http://{gw}/api/v1/auth/session")).json(&json!({ "email": "gw@example.com", "key": verify["key"] })).send().await.unwrap();
    let cookie = signin.headers()["set-cookie"].to_str().unwrap().split(';').next().unwrap().to_string();
    let me: Value = client.get(format!("http://{gw}/api/v1/account")).header("cookie", cookie).send().await.unwrap().json().await.unwrap();
    assert_eq!(me["email"], "gw@example.com");

    // Bodies over 16 KB, other methods and non-JSON posts stop at the gateway.
    let big = client.post(format!("http://{gw}/api/v1/auth/session")).header("content-type", "application/json").body(vec![b' '; 20_000]).send().await.unwrap();
    assert_eq!(big.status(), 413);
    assert_eq!(client.put(format!("http://{gw}/api/v1/account")).send().await.unwrap().status(), 405);
    let form = client.post(format!("http://{gw}/api/v1/auth/session")).header("content-type", "text/plain").body("x").send().await.unwrap();
    assert_eq!(form.status(), 415);

    // Report uploads are the exception: large binary bodies, with the app version passed on.
    let upload = client
        .post(format!("http://{gw}/api/v1/reports?kind=diagnostics&file_name=diag.zip"))
        .header("content-type", "application/zip")
        .header("x-sluice-version", "0.1.8")
        .body(vec![7u8; 100_000])
        .send()
        .await
        .unwrap();
    assert_eq!(upload.status(), 201);
    let other = client.post(format!("http://{gw}/api/v1/orders")).header("content-type", "application/zip").body(vec![7u8; 100_000]).send().await.unwrap();
    assert_eq!(other.status(), 413);
    let huge = client.post(format!("http://{gw}/api/v1/reports?kind=crash")).body(vec![0u8; sluice_server::reports::MAX_REPORT + 1]).send().await.unwrap();
    assert_eq!(huge.status(), 413);
}

#[tokio::test]
async fn gateway_puts_the_newest_published_build_on_api_replies() {
    let s = service();
    sluice_server::guard::import(&s.store, &json!({"version": 1, "presets": {"chatgpt": {"domains": ["chatgpt.com"]}}}), "seed", 1).unwrap();
    let upstream = spawn(account::router(s)).await;
    let site = site_dir();
    let gw = spawn(sluice_server::gateway::router(gateway_config(format!("http://{upstream}"), &site, 20))).await;
    let client = reqwest::Client::new();
    let build = |path: &str| {
        let request = client.get(format!("http://{gw}{path}"));
        async move { request.send().await.unwrap().headers().get("x-sluice-latest-build").map(|v| v.to_str().unwrap().to_string()) }
    };
    // A feed without a version announces nothing.
    assert_eq!(build("/api/v1/health").await, None);
    // Publishing the feed is enough: no restart, and every API reply says so, errors and 304s too.
    let feed = |version: &str| format!("<rss><channel><item><sparkle:version>{version}</sparkle:version></item></channel></rss>");
    std::fs::write(site.join("downloads/appcast-arm64.xml"), feed("20261129092303")).unwrap();
    assert_eq!(build("/api/v1/health").await.as_deref(), Some("20261129092303"));
    assert_eq!(build("/api/v1/account").await.as_deref(), Some("20261129092303"));
    let presets = client.get(format!("http://{gw}/api/v1/guard/presets")).send().await.unwrap();
    let unchanged = client.get(format!("http://{gw}/api/v1/guard/presets")).header("if-none-match", presets.headers()["etag"].clone()).send().await.unwrap();
    assert_eq!(unchanged.status(), 304);
    assert_eq!(unchanged.headers()["x-sluice-latest-build"], "20261129092303");
    std::fs::write(site.join("downloads/appcast-arm64.xml"), feed("202612010000000")).unwrap();
    assert_eq!(build("/api/v1/health").await.as_deref(), Some("202612010000000"));
    // Only the API carries it, and a withdrawn feed stops announcing.
    assert_eq!(build("/downloads/appcast-arm64.xml").await, None);
    std::fs::remove_file(site.join("downloads/appcast-arm64.xml")).unwrap();
    assert_eq!(build("/api/v1/health").await, None);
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
    let dir = TestPath(std::env::temp_dir().join(format!("sluice-backup-{}", rand_suffix())));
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

// ---------- licenses, orders and the admin API ----------

async fn device_sign_in(s: &Arc<Service>, email: &str, key: &str, id: &str) -> Reply {
    post(s, "/v1/auth/session", json!({ "email": email, "key": key, "device": { "id": id, "name": format!("Mac {id}") } })).await
}

async fn get(s: &Arc<Service>, path: &str, token: &str) -> Reply {
    call(s, "GET", path, None, Some(token), "en").await
}

#[tokio::test]
async fn trial_seats_deactivation_and_signed_tokens() {
    use base64::Engine;
    use ed25519_dalek::Verifier;
    let s = service();
    let key = sign_up(&s, "lin@example.com").await;

    // A new account has a 14-day trial for one Mac.
    let first = device_sign_in(&s, "lin@example.com", &key, "mac-1").await;
    assert_eq!(first.status, StatusCode::OK, "{}", first.json);
    let token = first.json["token"].as_str().unwrap().to_string();
    let lic = get(&s, "/v1/license", &token).await;
    assert_eq!((lic.json["status"].as_str(), lic.json["seats"].as_i64(), lic.json["used"].as_i64()), (Some("trial"), Some(1), Some(1)));
    assert_eq!(lic.json["days_left"], 14);

    // The token verifies with the public key and names this Mac.
    let pk = call(&s, "GET", "/v1/license/public-key", None, None, "en").await.json["key"].as_str().unwrap().to_string();
    let pk: [u8; 32] = base64::engine::general_purpose::STANDARD.decode(pk).unwrap().try_into().unwrap();
    let pk = ed25519_dalek::VerifyingKey::from_bytes(&pk).unwrap();
    let (payload, sig) = lic.json["token"].as_str().unwrap().split_once('.').unwrap();
    let b64 = base64::engine::general_purpose::URL_SAFE_NO_PAD;
    let payload = b64.decode(payload).unwrap();
    let sig: [u8; 64] = b64.decode(sig).unwrap().try_into().unwrap();
    pk.verify(&payload, &ed25519_dalek::Signature::from_bytes(&sig)).unwrap();
    let claims: Value = serde_json::from_slice(&payload).unwrap();
    assert_eq!((claims["device"].as_str(), claims["kind"].as_str()), (Some("mac-1"), Some("trial")));

    // A second Mac doesn't fit; the same Mac signing in again does.
    let second = device_sign_in(&s, "lin@example.com", &key, "mac-2").await;
    assert_eq!((second.status, second.json["error"].as_str()), (StatusCode::FORBIDDEN, Some("seats_full")));
    assert_eq!(device_sign_in(&s, "lin@example.com", &key, "mac-1").await.status, StatusCode::OK);

    // Deactivating frees the seat and ends the token.
    assert_eq!(call(&s, "POST", "/v1/license/deactivate", None, Some(&token), "en").await.status, StatusCode::NO_CONTENT);
    assert_eq!(get(&s, "/v1/license", &token).await.status, StatusCode::UNAUTHORIZED);
    assert_eq!(device_sign_in(&s, "lin@example.com", &key, "mac-2").await.status, StatusCode::OK);

    // A web session can't deactivate; it has no device.
    let web = sign_in(&s, "lin@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    assert_eq!(call(&s, "POST", "/v1/license/deactivate", None, Some(&web), "en").await.json["error"], "device_only");
}

#[tokio::test]
async fn orders_paid_by_an_admin_extend_the_license_and_refunds_take_it_back() {
    let s = service();
    let key = sign_up(&s, "kai@example.com").await;
    let user = sign_in(&s, "kai@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    let admin_key = sign_up(&s, "admin@example.com").await;
    let admin = sign_in(&s, "admin@example.com", &admin_key).await.json["token"].as_str().unwrap().to_string();

    let plans = call(&s, "GET", "/v1/plans", None, None, "en").await.json;
    assert_eq!(
        plans["plans"].as_array().unwrap().iter().map(|p| p["amount"].as_i64().unwrap()).collect::<Vec<_>>(),
        vec![3600, 6000, 7200, 10800, 18000, 21600]
    );
    assert_eq!(plans["trial_days"], 14);

    assert_eq!(call(&s, "POST", "/v1/orders", Some(json!({ "seats": 4 })), Some(&user), "en").await.json["error"], "seats_invalid");
    let order = call(&s, "POST", "/v1/orders", Some(json!({ "seats": 2 })), Some(&user), "en").await;
    assert_eq!(order.status, StatusCode::CREATED);
    assert_eq!((order.json["order"]["amount"].as_i64(), order.json["order"]["status"].as_str()), (Some(6000), Some("pending")));
    let id = order.json["order"]["id"].as_str().unwrap().to_string();

    // Users can't reach the admin API.
    assert_eq!(get(&s, "/v1/admin/stats", &user).await.status, StatusCode::FORBIDDEN);
    assert_eq!(call(&s, "POST", &format!("/v1/admin/orders/{id}/paid"), Some(json!({})), Some(&user), "en").await.status, StatusCode::FORBIDDEN);

    let pending = get(&s, "/v1/admin/orders?status=pending", &admin).await;
    assert_eq!(pending.json["orders"][0]["id"], id.as_str());
    let paid = call(&s, "POST", &format!("/v1/admin/orders/{id}/paid"), Some(json!({ "method": "alipay", "note": "tx 1" })), Some(&admin), "en").await;
    assert_eq!(paid.status, StatusCode::OK, "{}", paid.json);
    assert_eq!((paid.json["status"].as_str(), paid.json["seats"].as_i64(), paid.json["days_left"].as_i64()), (Some("active"), Some(2), Some(365)));
    assert!(s.mailer.sent().iter().any(|(to, n)| to == "kai@example.com" && matches!(n, Notice::LicensePaid { seats: 2, .. })));
    // Paying twice is refused.
    assert_eq!(call(&s, "POST", &format!("/v1/admin/orders/{id}/paid"), Some(json!({})), Some(&admin), "en").await.status, StatusCode::CONFLICT);

    // Renewing stacks another year on the paid one.
    let renew = call(&s, "POST", "/v1/orders", Some(json!({ "seats": 2 })), Some(&user), "en").await.json["order"]["id"].as_str().unwrap().to_string();
    let after = call(&s, "POST", &format!("/v1/admin/orders/{renew}/paid"), None, Some(&admin), "en").await;
    assert_eq!(after.json["days_left"], 730);

    let stats = get(&s, "/v1/admin/stats", &admin).await.json;
    assert_eq!((stats["paid_active"].as_i64(), stats["revenue_total"].as_i64(), stats["accounts"].as_i64()), (Some(1), Some(12000), Some(2)));

    // Refunding an older payment retains the newer year.
    let older = call(&s, "POST", &format!("/v1/admin/orders/{id}/refund"), Some(json!({})), Some(&admin), "en").await;
    assert_eq!(older.status, StatusCode::OK);
    assert_eq!(older.json["seats"], 2);
    let refunded = call(&s, "POST", &format!("/v1/admin/orders/{renew}/refund"), Some(json!({ "note": "asked" })), Some(&admin), "en").await;
    assert_eq!(refunded.json["kind"], "trial");

    let detail = get(&s, "/v1/admin/accounts/kai@example.com", &admin).await.json;
    assert_eq!(detail["orders"].as_array().unwrap().len(), 2);
    let audit = get(&s, "/v1/admin/audit", &admin).await.json;
    assert_eq!(audit["entries"][0]["action"], "order.refund");
    assert_eq!(get(&s, "/v1/admin/accounts?q=kai", &admin).await.json["accounts"].as_array().unwrap().len(), 1);

    // A pending order can be canceled by its owner, once.
    let extra = call(&s, "POST", "/v1/orders", Some(json!({ "seats": 1 })), Some(&user), "en").await.json["order"]["id"].as_str().unwrap().to_string();
    assert_eq!(call(&s, "POST", &format!("/v1/orders/{extra}/cancel"), None, Some(&user), "en").await.status, StatusCode::NO_CONTENT);
    assert_eq!(call(&s, "POST", &format!("/v1/orders/{extra}/cancel"), None, Some(&user), "en").await.status, StatusCode::CONFLICT);
}

#[tokio::test]
async fn admins_set_licenses_and_disable_accounts() {
    let s = service();
    let key = sign_up(&s, "mo@example.com").await;
    let admin_key = sign_up(&s, "admin@example.com").await;
    let admin = sign_in(&s, "admin@example.com", &admin_key).await.json["token"].as_str().unwrap().to_string();
    let user = sign_in(&s, "mo@example.com", &key).await.json["token"].as_str().unwrap().to_string();

    let until = sluice_server::now() + 30 * 86400;
    let set =
        call(&s, "POST", "/v1/admin/accounts/mo@example.com/license", Some(json!({ "kind": "paid", "seats": 3, "expires": until })), Some(&admin), "en").await;
    assert_eq!((set.json["seats"].as_i64(), set.json["status"].as_str()), (Some(3), Some("active")));

    let off = call(&s, "POST", "/v1/admin/accounts/mo@example.com/disabled", Some(json!({ "disabled": true })), Some(&admin), "en").await;
    assert_eq!(off.status, StatusCode::NO_CONTENT);
    assert_eq!(get(&s, "/v1/account", &user).await.status, StatusCode::UNAUTHORIZED);
    assert_eq!(sign_in(&s, "mo@example.com", &key).await.json["error"], "account_disabled");
    // No recovery codes or new keys while disabled.
    let sent = s.mailer.sent().len();
    assert_eq!(post(&s, "/v1/auth/recover/start", json!({ "email": "mo@example.com" })).await.status, StatusCode::OK);
    assert_eq!(s.mailer.sent().len(), sent);
    call(&s, "POST", "/v1/admin/accounts/mo@example.com/disabled", Some(json!({ "disabled": false })), Some(&admin), "en").await;
    assert_eq!(sign_in(&s, "mo@example.com", &key).await.status, StatusCode::OK);
    // Filters: mo is paid; admin is on a trial.
    let ids = |r: Reply| r.json["accounts"].as_array().unwrap().iter().map(|a| a["email"].as_str().unwrap().to_string()).collect::<Vec<_>>();
    assert_eq!(ids(get(&s, "/v1/admin/accounts?status=paid", &admin).await), vec!["mo@example.com"]);
    assert_eq!(ids(get(&s, "/v1/admin/accounts?status=trial", &admin).await), vec!["admin@example.com"]);
    assert!(ids(get(&s, "/v1/admin/accounts?status=disabled", &admin).await).is_empty());
    // Notes and the expiring filter (mo's license ends in 30 days, so not "expiring").
    assert_eq!(
        call(&s, "POST", "/v1/admin/accounts/mo@example.com/note", Some(json!({ "note": "  VIP, pays by bank  " })), Some(&admin), "en").await.status,
        StatusCode::NO_CONTENT
    );
    assert_eq!(get(&s, "/v1/admin/accounts/mo@example.com", &admin).await.json["note"], "VIP, pays by bank");
    assert!(ids(get(&s, "/v1/admin/accounts?status=expiring", &admin).await).is_empty());
    let stats = get(&s, "/v1/admin/stats", &admin).await.json;
    assert_eq!((stats["new_7d"].as_i64(), stats["expiring_7d"].as_i64()), (Some(2), Some(0)));
    let audit = get(&s, "/v1/admin/audit?q=account.disable", &admin).await.json;
    assert_eq!(audit["entries"].as_array().unwrap().len(), 1);
}

#[tokio::test]
async fn audit_log_pages_newest_first_with_a_more_flag() {
    let s = service();
    let admin_key = sign_up(&s, "admin@example.com").await;
    let admin = sign_in(&s, "admin@example.com", &admin_key).await.json["token"].as_str().unwrap().to_string();
    // Insert entries directly; id order is insertion order, so "entry 204" is newest.
    for i in 0..205 {
        s.store.audit("admin@example.com", "test.action", "target@example.com", &format!("entry {i}"), 1000 + i).unwrap();
    }
    let page1 = get(&s, "/v1/admin/audit", &admin).await.json;
    assert_eq!(page1["entries"].as_array().unwrap().len(), 200);
    assert_eq!(page1["more"].as_bool(), Some(true));
    assert_eq!(page1["entries"][0]["detail"], "entry 204");
    assert_eq!(page1["entries"][199]["detail"], "entry 5");
    let page2 = get(&s, "/v1/admin/audit?offset=200", &admin).await.json;
    assert_eq!(page2["entries"].as_array().unwrap().len(), 5);
    assert_eq!(page2["more"].as_bool(), Some(false));
    assert_eq!(page2["entries"][0]["detail"], "entry 4");
    // The search narrows the whole log, not just one page.
    let filtered = get(&s, "/v1/admin/audit?q=entry+199", &admin).await.json;
    assert_eq!(filtered["entries"].as_array().unwrap().len(), 1);
    assert_eq!(filtered["entries"][0]["detail"], "entry 199");
}

#[tokio::test]
async fn code_requests_are_limited_per_client_ip() {
    let s = service();
    for i in 0..10 {
        let r = call_ip(&s, "/v1/auth/recover/start", json!({ "email": format!("u{i}@example.com") }), "203.0.113.9").await;
        assert_eq!(r, StatusCode::OK);
    }
    assert_eq!(call_ip(&s, "/v1/auth/recover/start", json!({ "email": "u11@example.com" }), "203.0.113.9").await, StatusCode::TOO_MANY_REQUESTS);
    assert_eq!(call_ip(&s, "/v1/auth/recover/start", json!({ "email": "u11@example.com" }), "203.0.113.10").await, StatusCode::OK);
}

async fn call_ip(s: &Arc<Service>, path: &str, body: Value, ip: &str) -> StatusCode {
    let req = Request::builder()
        .method("POST")
        .uri(path)
        .header(header::CONTENT_TYPE, "application/json")
        .header("x-forwarded-for", ip)
        .body(Body::from(body.to_string()))
        .unwrap();
    account::router(s.clone()).oneshot(req).await.unwrap().status()
}

#[tokio::test]
async fn turnstile_guards_code_requests_when_configured() {
    use axum::routing::post as route_post;
    let verifier =
        axum::Router::new().route("/verify", route_post(|body: String| async move { axum::Json(json!({ "success": body.contains("response=good") })) }));
    let addr = spawn(verifier).await;
    let mut config = Config::test();
    config.turnstile = Some(account::Turnstile { site_key: "site".into(), secret: "shh".into(), verify_url: format!("http://{addr}/verify") });
    let s = Arc::new(Service { store: Store::open(":memory:").unwrap(), mailer: Mailer::Memory(Mutex::new(Vec::new())), limits: Limiter::default(), config });

    assert_eq!(call(&s, "GET", "/v1/config", None, None, "en").await.json["turnstile_site_key"], "site");
    assert_eq!(post(&s, "/v1/auth/signup/start", json!({ "email": "t@example.com" })).await.json["error"], "human_check");
    assert_eq!(post(&s, "/v1/auth/signup/start", json!({ "email": "t@example.com", "captcha": "bad" })).await.json["error"], "human_check");
    assert_eq!(post(&s, "/v1/auth/signup/start", json!({ "email": "t@example.com", "captcha": "good" })).await.status, StatusCode::OK);
}

#[test]
fn databases_from_the_first_release_upgrade_in_place() {
    let path = TestPath(std::env::temp_dir().join(format!("sluice-migrate-{}.db", rand_suffix())));
    {
        let db = rusqlite::Connection::open(&path).unwrap();
        db.execute_batch("CREATE TABLE accounts (id INTEGER PRIMARY KEY, email TEXT NOT NULL UNIQUE, created INTEGER NOT NULL, plan TEXT NOT NULL DEFAULT 'beta', key_hash TEXT NOT NULL, key_tail TEXT NOT NULL, key_issued INTEGER NOT NULL);
            INSERT INTO accounts (email, created, key_hash, key_tail, key_issued) VALUES ('old@example.com', 1, 'h', 't', 1);").unwrap();
    }
    let store = Store::open(path.to_str().unwrap()).unwrap();
    let old = store.account("old@example.com").unwrap().unwrap();
    assert!(!old.disabled);
    assert_eq!(store.ensure_license(old.id, 100, 50).unwrap().expires, 150);
    drop(store);
    // Opening again doesn't rerun the migration.
    assert!(Store::open(path.to_str().unwrap()).unwrap().license(old.id).unwrap().is_some());
    drop(path);
}

#[tokio::test]
async fn one_trial_per_mac_and_admin_tools() {
    let s = service();
    let a = sign_up(&s, "first@example.com").await;
    let b = sign_up(&s, "second@example.com").await;
    let admin_key = sign_up(&s, "admin@example.com").await;
    let admin = sign_in(&s, "admin@example.com", &admin_key).await.json["token"].as_str().unwrap().to_string();

    let first = device_sign_in(&s, "first@example.com", &a, "mac-x").await;
    assert_eq!(first.status, StatusCode::OK);
    call(&s, "POST", "/v1/license/deactivate", None, first.json["token"].as_str(), "en").await;
    // A second account can't start another trial on the same Mac...
    let again = device_sign_in(&s, "second@example.com", &b, "mac-x").await;
    assert_eq!((again.status, again.json["error"].as_str()), (StatusCode::FORBIDDEN, Some("trial_used")));
    // ...but the first account can come back, and a paid plan works anywhere.
    assert_eq!(device_sign_in(&s, "first@example.com", &a, "mac-x").await.status, StatusCode::OK);
    let until = sluice_server::now() + 86400;
    call(&s, "POST", "/v1/admin/accounts/second@example.com/license", Some(json!({ "kind": "paid", "seats": 1, "expires": until })), Some(&admin), "en").await;
    let paid = device_sign_in(&s, "second@example.com", &b, "mac-x").await;
    assert_eq!(paid.status, StatusCode::OK);

    // Order search, CSV export and ending sessions.
    let user = sign_in(&s, "second@example.com", &b).await.json["token"].as_str().unwrap().to_string();
    let id = call(&s, "POST", "/v1/orders", Some(json!({ "seats": 3 })), Some(&user), "en").await.json["order"]["id"].as_str().unwrap().to_string();
    assert_eq!(id.len(), 18);
    let found = get(&s, &format!("/v1/admin/orders?status=&q={}", &id[10..]), &admin).await.json;
    assert_eq!(found["orders"].as_array().unwrap().len(), 1);
    assert_eq!(get(&s, "/v1/admin/orders?status=&q=nobody", &admin).await.json["orders"].as_array().unwrap().len(), 0);
    let req = Request::builder().uri("/v1/admin/orders.csv?status=").header(header::AUTHORIZATION, format!("Bearer {admin}")).body(Body::empty()).unwrap();
    let res = account::router(s.clone()).oneshot(req).await.unwrap();
    assert!(res.headers()[header::CONTENT_TYPE].to_str().unwrap().starts_with("text/csv"));
    let csv = String::from_utf8(res.into_body().collect().await.unwrap().to_bytes().to_vec()).unwrap();
    assert!(csv.contains(&id) && csv.contains("\"72.00\""));

    let recorded = call(
        &s,
        "POST",
        "/v1/admin/accounts/first@example.com/orders",
        Some(json!({ "seats": 2, "method": "bank", "note": "transfer 42" })),
        Some(&admin),
        "en",
    )
    .await;
    assert_eq!(recorded.status, StatusCode::CREATED, "{}", recorded.json);
    assert_eq!((recorded.json["license"]["kind"].as_str(), recorded.json["license"]["seats"].as_i64()), (Some("paid"), Some(2)));
    let theirs = get(&s, "/v1/admin/accounts/first@example.com", &admin).await.json;
    assert_eq!(theirs["orders"][0]["status"], "paid");
    assert_eq!(get(&s, "/v1/admin/audit", &admin).await.json["entries"][0]["action"], "order.record");

    assert_eq!(call(&s, "DELETE", "/v1/admin/accounts/second@example.com/sessions", None, Some(&admin), "en").await.status, StatusCode::NO_CONTENT);
    assert_eq!(get(&s, "/v1/account", &user).await.status, StatusCode::UNAUTHORIZED);
    assert_eq!(get(&s, "/v1/license", paid.json["token"].as_str().unwrap()).await.status, StatusCode::UNAUTHORIZED);
}

#[tokio::test]
async fn lifetime_plans_never_expire_and_refunds_restore_the_previous_license() {
    let s = service();
    let key = sign_up(&s, "life@example.com").await;
    let user = sign_in(&s, "life@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    let admin_key = sign_up(&s, "admin@example.com").await;
    let admin = sign_in(&s, "admin@example.com", &admin_key).await.json["token"].as_str().unwrap().to_string();

    let order = call(&s, "POST", "/v1/orders", Some(json!({ "seats": 2, "plan": "lifetime" })), Some(&user), "en").await.json;
    assert_eq!((order["order"]["amount"].as_i64(), order["order"]["plan"].as_str()), (Some(18000), Some("lifetime")));
    let id = order["order"]["id"].as_str().unwrap().to_string();
    let paid = call(&s, "POST", &format!("/v1/admin/orders/{id}/paid"), Some(json!({})), Some(&admin), "en").await.json;
    assert_eq!((paid["lifetime"].as_bool(), paid["seats"].as_i64(), paid["status"].as_str()), (Some(true), Some(2), Some("active")));
    assert!(s.mailer.sent().iter().any(|(to, n)| to == "life@example.com" && matches!(n, Notice::LicensePaid { until, .. } if until == "lifetime")));

    // Purchases add up: more lifetime seats stack; a year on top of lifetime adds seats for a
    // year; another year with the same seats extends it.
    let buy = |plan: &'static str, seats: i64| {
        let (s, user, admin) = (s.clone(), user.clone(), admin.clone());
        async move {
            let order = call(&s, "POST", "/v1/orders", Some(json!({ "seats": seats, "plan": plan })), Some(&user), "en").await.json;
            let id = order["order"]["id"].as_str().unwrap().to_string();
            (id.clone(), call(&s, "POST", &format!("/v1/admin/orders/{id}/paid"), Some(json!({})), Some(&admin), "en").await.json)
        }
    };
    let (more_lifetime, l) = buy("lifetime", 1).await;
    assert_eq!((l["lifetime_seats"].as_i64(), l["seats"].as_i64(), l["lifetime"].as_bool()), (Some(3), Some(3), Some(true)));
    let (first_year, l) = buy("year", 1).await;
    assert_eq!(
        (l["lifetime_seats"].as_i64(), l["seats"].as_i64(), l["term"]["seats"].as_i64(), l["term"]["days_left"].as_i64()),
        (Some(3), Some(4), Some(1), Some(365))
    );
    let (renew, l) = buy("year", 1).await;
    assert_eq!((l["seats"].as_i64(), l["term"]["days_left"].as_i64()), (Some(4), Some(730)));
    assert_eq!(call(&s, "POST", "/v1/orders", Some(json!({ "seats": 4, "plan": "lifetime" })), Some(&user), "en").await.json["error"], "seats_invalid");
    // The license token counts every seat and ends with the yearly seats.
    let back = call(&s, "POST", &format!("/v1/admin/orders/{renew}/refund"), Some(json!({})), Some(&admin), "en").await.json;
    assert_eq!((back["seats"].as_i64(), back["term"]["days_left"].as_i64()), (Some(4), Some(365)));

    // Refund the oldest lifetime purchase before the newer year and extra lifetime seat.
    let back = call(&s, "POST", &format!("/v1/admin/orders/{id}/refund"), Some(json!({})), Some(&admin), "en").await;
    assert_eq!(back.status, StatusCode::OK);
    assert_eq!(back.json["lifetime_seats"], 1);
    assert_eq!(back.json["term"]["days_left"], 365);
    for order in [first_year, more_lifetime] {
        assert_eq!(call(&s, "POST", &format!("/v1/admin/orders/{order}/refund"), Some(json!({})), Some(&admin), "en").await.status, StatusCode::OK);
    }
    let back = get(&s, "/v1/license", &user).await.json;
    assert_eq!((back["kind"].as_str(), back["seats"].as_i64(), back["lifetime"].as_bool()), (Some("trial"), Some(1), Some(false)));
}

#[tokio::test]
async fn admins_see_each_macs_model_and_macos_version() {
    let s = service();
    let key = sign_up(&s, "mac@example.com").await;
    let admin_key = sign_up(&s, "admin@example.com").await;
    let admin = sign_in(&s, "admin@example.com", &admin_key).await.json["token"].as_str().unwrap().to_string();
    let r = post(
        &s,
        "/v1/auth/session",
        json!({ "email": "mac@example.com", "key": key, "device": { "id": "mac-m", "name": "Studio", "model": "Mac15,3", "os": "macOS 26.1" } }),
    )
    .await;
    assert_eq!(r.status, StatusCode::OK);
    let detail = get(&s, "/v1/admin/accounts/mac@example.com", &admin).await.json;
    let mac = &detail["devices"].as_array().unwrap()[0];
    assert_eq!((mac["model"].as_str(), mac["os"].as_str(), mac["name"].as_str()), (Some("Mac15,3"), Some("macOS 26.1"), Some("Studio")));
    assert!(mac["created"].as_str().unwrap().ends_with('Z'));
    let row = &get(&s, "/v1/admin/accounts?q=mac@", &admin).await.json["accounts"][0];
    assert_eq!((row["mac"].as_str(), row["lifetime"].as_bool()), (Some("Mac15,3 · macOS 26.1"), Some(false)));
    assert!(row["last_seen"].as_str().is_some());
}

#[tokio::test]
async fn orders_are_bounded_owned_and_tokens_cannot_be_forged() {
    use base64::Engine;
    use ed25519_dalek::Verifier;
    let s = service();
    let key = sign_up(&s, "ming@example.com").await;
    let user = sign_in(&s, "ming@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    let other_key = sign_up(&s, "other@example.com").await;
    let other = sign_in(&s, "other@example.com", &other_key).await.json["token"].as_str().unwrap().to_string();
    let admin_key = sign_up(&s, "admin@example.com").await;
    let admin = sign_in(&s, "admin@example.com", &admin_key).await.json["token"].as_str().unwrap().to_string();

    // Unknown plans and seat counts have no price.
    assert_eq!(call(&s, "POST", "/v1/orders", Some(json!({ "seats": 1, "plan": "month" })), Some(&user), "en").await.json["error"], "seats_invalid");
    assert_eq!(call(&s, "POST", "/v1/orders", Some(json!({ "seats": 0 })), Some(&user), "en").await.json["error"], "seats_invalid");

    // At most three orders wait for payment at once: a fourth cancels the oldest.
    let mut ids = Vec::new();
    for _ in 0..3 {
        let r = call(&s, "POST", "/v1/orders", Some(json!({ "seats": 1 })), Some(&user), "en").await;
        assert_eq!(r.status, StatusCode::CREATED, "{}", r.json);
        ids.push(r.json["order"]["id"].as_str().unwrap().to_string());
    }
    let fourth = call(&s, "POST", "/v1/orders", Some(json!({ "seats": 1 })), Some(&user), "en").await;
    assert_eq!(fourth.status, StatusCode::CREATED, "{}", fourth.json);
    let orders = get(&s, "/v1/orders", &user).await.json["orders"].as_array().unwrap().clone();
    let status = |id: &str| orders.iter().find(|o| o["id"] == id).map(|o| o["status"].as_str().unwrap().to_string());
    assert_eq!(status(&ids[0]).as_deref(), Some("canceled"), "the oldest order gave way");
    assert_eq!(orders.iter().filter(|o| o["status"] == "pending").count(), 3);
    ids.remove(0);
    ids.push(fourth.json["order"]["id"].as_str().unwrap().to_string());

    // Someone else's order looks like no order at all.
    assert_eq!(call(&s, "POST", &format!("/v1/orders/{}/cancel", ids[0]), None, Some(&other), "en").await.status, StatusCode::NOT_FOUND);
    assert!(get(&s, "/v1/orders", &other).await.json["orders"].as_array().unwrap().is_empty());

    // A canceled order frees a slot and can no longer be marked paid.
    assert_eq!(call(&s, "POST", &format!("/v1/orders/{}/cancel", ids[0]), None, Some(&user), "en").await.status, StatusCode::NO_CONTENT);
    assert_eq!(call(&s, "POST", &format!("/v1/admin/orders/{}/paid", ids[0]), Some(json!({})), Some(&admin), "en").await.status, StatusCode::CONFLICT);
    assert_eq!(call(&s, "POST", "/v1/orders", Some(json!({ "seats": 1 })), Some(&user), "en").await.status, StatusCode::CREATED);

    // A device token works offline for at most seven days and never past the license.
    let device = device_sign_in(&s, "ming@example.com", &key, "mac-9").await.json["token"].as_str().unwrap().to_string();
    let token = get(&s, "/v1/license", &device).await.json["token"].as_str().unwrap().to_string();
    let b64 = base64::engine::general_purpose::URL_SAFE_NO_PAD;
    let (payload, sig) = token.split_once('.').unwrap();
    let claims: Value = serde_json::from_slice(&b64.decode(payload).unwrap()).unwrap();
    let (issued, until, expires) = (claims["issued"].as_i64().unwrap(), claims["valid_until"].as_i64().unwrap(), claims["expires"].as_i64().unwrap());
    assert!(until <= issued + 7 * 86400 && until <= expires);

    // Changing the payload breaks the signature.
    let pk = call(&s, "GET", "/v1/license/public-key", None, None, "en").await.json["key"].as_str().unwrap().to_string();
    let pk: [u8; 32] = base64::engine::general_purpose::STANDARD.decode(pk).unwrap().try_into().unwrap();
    let pk = ed25519_dalek::VerifyingKey::from_bytes(&pk).unwrap();
    let sig: [u8; 64] = b64.decode(sig).unwrap().try_into().unwrap();
    let mut forged = claims.clone();
    forged["seats"] = json!(3);
    assert!(pk.verify(&serde_json::to_vec(&forged).unwrap(), &ed25519_dalek::Signature::from_bytes(&sig)).is_err());
}

/// A raw (non-JSON) request, as the app uploads report files.
async fn call_raw(
    s: &Arc<Service>,
    method: &str,
    path: &str,
    body: Vec<u8>,
    token: Option<&str>,
    headers: &[(&str, &str)],
) -> (StatusCode, Vec<u8>, Option<String>) {
    let mut req = Request::builder().method(method).uri(path).header(header::ACCEPT_LANGUAGE, "en").header("x-forwarded-for", "203.0.113.7");
    if let Some(t) = token {
        req = req.header(header::AUTHORIZATION, format!("Bearer {t}"));
    }
    for (k, v) in headers {
        req = req.header(*k, *v);
    }
    let res = account::router(s.clone()).oneshot(req.body(Body::from(body)).unwrap()).await.unwrap();
    let status = res.status();
    let disposition = res.headers().get(header::CONTENT_DISPOSITION).map(|v| v.to_str().unwrap().to_string());
    (status, res.into_body().collect().await.unwrap().to_bytes().to_vec(), disposition)
}

#[tokio::test]
async fn reports_activity_and_the_admin_overview() {
    let s = service();
    let key = sign_up(&s, "rep@example.com").await;
    let device = device_sign_in(&s, "rep@example.com", &key, "mac-r").await.json["token"].as_str().unwrap().to_string();
    let admin_key = sign_up(&s, "admin@example.com").await;
    let admin = sign_in(&s, "admin@example.com", &admin_key).await.json["token"].as_str().unwrap().to_string();

    // Anonymous crash report (before sign-in) and a linked diagnostics bundle.
    let crash = b"Sluice crash report\npanic: index out of bounds\n".to_vec();
    let (st, body, _) = call_raw(
        &s,
        "POST",
        "/v1/reports?kind=crash&app_version=0.1.8&os=macOS%2015.1&model=Mac15%2C3&summary=panic%3A%20index%20out%20of%20bounds&file_name=crash.txt",
        crash.clone(),
        None,
        &[],
    )
    .await;
    assert_eq!(st, StatusCode::CREATED, "{}", String::from_utf8_lossy(&body));
    let anon_id = serde_json::from_slice::<Value>(&body).unwrap()["id"].as_str().unwrap().to_string();
    let zip = [b"PK\x03\x04".as_slice(), &[0u8; 100]].concat();
    let (st, body, _) = call_raw(
        &s,
        "POST",
        "/v1/reports?kind=diagnostics&app_version=0.1.8&summary=no%20internet&description=Can%27t%20open%20sites%20after%20wake&file_name=diag.zip",
        zip.clone(),
        Some(&device),
        &[],
    )
    .await;
    assert_eq!(st, StatusCode::CREATED);
    let diag_id = serde_json::from_slice::<Value>(&body).unwrap()["id"].as_str().unwrap().to_string();
    assert_eq!(call_raw(&s, "POST", "/v1/reports?kind=spyware", vec![], None, &[]).await.0, StatusCode::BAD_REQUEST);

    // The hourly license check records activity and the app version.
    let lic = call_raw(&s, "GET", "/v1/license", vec![], Some(&device), &[("x-sluice-version", "0.1.8")]).await;
    assert_eq!(lic.0, StatusCode::OK);

    // Admins only.
    let user = sign_in(&s, "rep@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    assert_eq!(get(&s, "/v1/admin/reports", &user).await.status, StatusCode::FORBIDDEN);
    assert_eq!(get(&s, "/v1/admin/overview", &user).await.status, StatusCode::FORBIDDEN);

    let list = get(&s, "/v1/admin/reports", &admin).await.json;
    assert_eq!(list["reports"].as_array().unwrap().len(), 2);
    let linked = list["reports"].as_array().unwrap().iter().find(|r| r["id"] == diag_id.as_str()).unwrap();
    assert_eq!((linked["email"].as_str(), linked["device_id"].as_str(), linked["file_size"].as_i64()), (Some("rep@example.com"), Some("mac-r"), Some(104)));
    let anon = list["reports"].as_array().unwrap().iter().find(|r| r["id"] == anon_id.as_str()).unwrap();
    assert!(anon["email"].is_null());
    assert_eq!(get(&s, "/v1/admin/reports?kind=crash", &admin).await.json["reports"].as_array().unwrap().len(), 1);
    assert_eq!(get(&s, "/v1/admin/reports?q=rep%40example", &admin).await.json["reports"].as_array().unwrap().len(), 1);

    // Text previews inline; zips don't; files download with a name.
    let detail = get(&s, &format!("/v1/admin/reports/{anon_id}"), &admin).await.json;
    assert!(detail["preview"].as_str().unwrap().contains("index out of bounds"));
    assert!(get(&s, &format!("/v1/admin/reports/{diag_id}"), &admin).await.json["preview"].is_null());
    assert_eq!(get(&s, &format!("/v1/admin/reports/{diag_id}"), &admin).await.json["description"], "Can't open sites after wake");
    let (st, file, disposition) = call_raw(&s, "GET", &format!("/v1/admin/reports/{diag_id}/file"), vec![], Some(&admin), &[]).await;
    assert_eq!((st, file), (StatusCode::OK, zip));
    assert!(disposition.unwrap().contains("diag.zip"));

    // Triage is audited; deletion removes the file.
    assert_eq!(
        call(&s, "POST", &format!("/v1/admin/reports/{anon_id}"), Some(json!({ "status": "resolved", "note": "fixed in 0.1.9" })), Some(&admin), "en")
            .await
            .status,
        StatusCode::NO_CONTENT
    );
    assert_eq!(
        call(&s, "POST", &format!("/v1/admin/reports/{anon_id}"), Some(json!({ "status": "weird" })), Some(&admin), "en").await.status,
        StatusCode::BAD_REQUEST
    );
    assert_eq!(get(&s, "/v1/admin/reports?status=open", &admin).await.json["reports"].as_array().unwrap().len(), 1);
    assert_eq!(get(&s, "/v1/admin/audit", &admin).await.json["entries"][0]["action"], "report.update");

    // Overview: activity, versions, the crash, the period's signups.
    let o = get(&s, "/v1/admin/overview?days=7", &admin).await.json;
    assert_eq!(o["series"].as_array().unwrap().len(), 7);
    assert_eq!((o["active"]["day"]["accounts"].as_i64(), o["active"]["day"]["devices"].as_i64()), (Some(1), Some(1)));
    assert_eq!(o["devices"]["versions"][0]["label"], "0.1.8");
    assert_eq!(o["period"]["signups"], 2);
    assert_eq!((o["period"]["crashes"].as_i64(), o["period"]["diagnostics"].as_i64()), (Some(1), Some(1)));
    assert_eq!(o["reports"]["open"], 1);
    assert!(o["licenses"].as_array().unwrap().iter().any(|b| b["label"] == "trial"));

    // Devices across accounts, and the account detail's reports and activity.
    let devices = get(&s, "/v1/admin/devices?version=0.1.8", &admin).await.json;
    assert_eq!(devices["devices"][0]["email"], "rep@example.com");
    let detail = get(&s, "/v1/admin/accounts/rep@example.com", &admin).await.json;
    assert_eq!((detail["reports"].as_array().unwrap().len(), detail["active_days_30"].as_i64()), (1, Some(1)));
    assert_eq!(detail["devices"].as_array().unwrap().iter().find(|d| d["id"] == "mac-r").unwrap()["app_version"], "0.1.8");

    assert_eq!(call(&s, "DELETE", &format!("/v1/admin/reports/{diag_id}"), None, Some(&admin), "en").await.status, StatusCode::NO_CONTENT);
    assert_eq!(call_raw(&s, "GET", &format!("/v1/admin/reports/{diag_id}/file"), vec![], Some(&admin), &[]).await.0, StatusCode::NOT_FOUND);

    // No IP is kept; deleting the account deletes its reports.
    assert!(s.store.report(&anon_id).unwrap().unwrap().ip.is_empty());
    let (st, body, _) = call_raw(&s, "POST", "/v1/reports?kind=crash&summary=x", b"x".to_vec(), Some(&device), &[]).await;
    assert_eq!(st, StatusCode::CREATED);
    let mine = serde_json::from_slice::<Value>(&body).unwrap()["id"].as_str().unwrap().to_string();
    assert_eq!(call(&s, "DELETE", "/v1/account", Some(json!({ "confirm_email": "rep@example.com" })), Some(&user), "en").await.status, StatusCode::NO_CONTENT);
    assert!(s.store.report(&mine).unwrap().is_none() && s.store.report_file(&mine).unwrap().is_none());
    assert!(s.store.report(&anon_id).unwrap().is_some(), "anonymous reports stay");
}

#[test]
fn old_reports_are_pruned() {
    let store = Store::open(":memory:").unwrap();
    let mut r = sluice_server::reports::Report { id: "R1".into(), created: 1_000, kind: "crash".into(), ..Default::default() };
    store.insert_report(&r, b"old").unwrap();
    r.id = "R2".into();
    r.created = 200 * 86400;
    store.insert_report(&r, b"new").unwrap();
    store.sweep(200 * 86400).unwrap();
    assert!(store.report("R1").unwrap().is_none() && store.report_file("R1").unwrap().is_none());
    assert!(store.report("R2").unwrap().is_some());
}

#[tokio::test]
async fn upgrades_pay_the_difference_and_stacking_is_the_users_choice() {
    let s = service();
    let key = sign_up(&s, "up@example.com").await;
    let user = sign_in(&s, "up@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    let admin_key = sign_up(&s, "admin@example.com").await;
    let admin = sign_in(&s, "admin@example.com", &admin_key).await.json["token"].as_str().unwrap().to_string();
    let pay = |body: Value| {
        let (s, user, admin) = (s.clone(), user.clone(), admin.clone());
        async move {
            let order = call(&s, "POST", "/v1/orders", Some(body), Some(&user), "en").await;
            assert_eq!(order.status, StatusCode::CREATED, "{}", order.json);
            let id = order.json["order"]["id"].as_str().unwrap().to_string();
            (
                order.json["order"]["amount"].as_i64().unwrap(),
                call(&s, "POST", &format!("/v1/admin/orders/{id}/paid"), Some(json!({})), Some(&admin), "en").await.json,
            )
        }
    };
    let option =
        |opts: &Value, plan: &str, seats: i64| opts["options"].as_array().unwrap().iter().find(|o| o["plan"] == plan && o["seats"] == seats).unwrap().clone();

    // On a trial there's nothing to upgrade.
    let opts = get(&s, "/v1/orders/options", &user).await.json;
    assert!(option(&opts, "lifetime", 1)["upgrade"].is_null());
    assert_eq!(
        call(&s, "POST", "/v1/orders", Some(json!({ "plan": "lifetime", "seats": 1, "mode": "upgrade" })), Some(&user), "en").await.json["error"],
        "upgrade_nothing"
    );

    // A year for 1 Mac, then the matching lifetime for the difference.
    let (amount, _) = pay(json!({ "plan": "year", "seats": 1 })).await;
    assert_eq!(amount, 3600);
    let opts = get(&s, "/v1/orders/options", &user).await.json;
    assert_eq!(option(&opts, "lifetime", 1)["upgrade"]["amount"], 10800 - 3600);
    assert_eq!(option(&opts, "lifetime", 1)["add"]["seats_after"], 2, "stacking adds the lifetime seat to the yearly one");
    let (amount, l) = pay(json!({ "plan": "lifetime", "seats": 1, "mode": "upgrade" })).await;
    assert_eq!(amount, 7200);
    assert_eq!((l["lifetime_seats"].as_i64(), l["seats"].as_i64(), l["term"].is_null()), (Some(1), Some(1), true));

    // Lifetime 1 → 2: upgrade pays the difference, adding pays in full for 3 in total.
    let opts = get(&s, "/v1/orders/options", &user).await.json;
    let two = option(&opts, "lifetime", 2);
    assert_eq!((two["upgrade"]["amount"].as_i64(), two["upgrade"]["seats_after"].as_i64()), (Some(18000 - 10800), Some(2)));
    assert_eq!((two["add"]["amount"].as_i64(), two["add"]["seats_after"].as_i64()), (Some(18000), Some(3)));
    assert!(option(&opts, "lifetime", 1)["upgrade"].is_null(), "an upgrade can't keep or lower the seats");
    assert_eq!(
        call(&s, "POST", "/v1/orders", Some(json!({ "plan": "lifetime", "seats": 1, "mode": "upgrade" })), Some(&user), "en").await.json["error"],
        "upgrade_seats"
    );
    assert_eq!(
        call(&s, "POST", "/v1/orders", Some(json!({ "plan": "year", "seats": 2, "mode": "upgrade" })), Some(&user), "en").await.json["error"],
        "bad_request"
    );
    let (amount, l) = pay(json!({ "plan": "lifetime", "seats": 2, "mode": "upgrade" })).await;
    assert_eq!((amount, l["lifetime_seats"].as_i64()), (7200, Some(2)));
    let (amount, l) = pay(json!({ "plan": "lifetime", "seats": 2 })).await;
    assert_eq!((amount, l["lifetime_seats"].as_i64(), l["seats"].as_i64()), (18000, Some(4), Some(4)));
    // Past 3 lifetime seats no price applies, so only stacking remains.
    assert!(option(&get(&s, "/v1/orders/options", &user).await.json, "lifetime", 3)["upgrade"].is_null());
    let orders = get(&s, "/v1/orders", &user).await.json;
    assert_eq!(orders["orders"].as_array().unwrap().iter().filter(|o| o["mode"] == "upgrade").count(), 2);
}

#[tokio::test]
async fn back_office_orders_periods_and_replies() {
    let s = service();
    let key = sign_up(&s, "bo@example.com").await;
    let user = sign_in(&s, "bo@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    let admin_key = sign_up(&s, "admin@example.com").await;
    let admin = sign_in(&s, "admin@example.com", &admin_key).await.json["token"].as_str().unwrap().to_string();
    let order = |body: Value| {
        let (s, user) = (s.clone(), user.clone());
        async move { call(&s, "POST", "/v1/orders", Some(body), Some(&user), "en").await.json["order"]["id"].as_str().unwrap().to_string() }
    };
    let paid = order(json!({ "plan": "year", "seats": 2 })).await;
    call(&s, "POST", &format!("/v1/admin/orders/{paid}/paid"), Some(json!({ "method": "alipay" })), Some(&admin), "en").await;
    let pending = order(json!({ "plan": "lifetime", "seats": 1 })).await;

    // Orders in a period, by plan, with totals over the whole match.
    let today = sluice_server::account::iso(sluice_server::now() + sluice_server::manage::TZ)[..10].to_string();
    let found = get(&s, &format!("/v1/admin/orders/find?from={today}&to={today}"), &admin).await.json;
    assert_eq!(
        (found["totals"]["count"].as_i64(), found["totals"]["paid_amount"].as_i64(), found["totals"]["pending_amount"].as_i64()),
        (Some(2), Some(6000), Some(10800))
    );
    assert_eq!(get(&s, &format!("/v1/admin/orders/find?plan=lifetime&from={today}&to={today}"), &admin).await.json["orders"].as_array().unwrap().len(), 1);
    assert_eq!(get(&s, "/v1/admin/orders/find?from=2020-01-01&to=2020-12-31", &admin).await.json["totals"]["count"], 0);

    // Sorting happens before pagination; unknown columns keep the default order.
    let base = get(&s, "/v1/admin/orders/find?status=", &admin).await.json;
    let invalid = get(&s, "/v1/admin/orders/find?status=&sort=unknown&dir=desc", &admin).await.json;
    assert_eq!(invalid["orders"], base["orders"]);
    let ascending = get(&s, "/v1/admin/orders/find?status=&sort=amount&dir=asc&offset=1", &admin).await.json;
    assert_eq!(ascending["orders"][0]["id"], pending);
    let descending = get(&s, "/v1/admin/orders/find?status=&sort=amount&dir=desc", &admin).await.json;
    assert_eq!(descending["orders"][0]["id"], pending);
    // All emails here are equal: descending must not reverse the newest-first tie order.
    let tied = get(&s, "/v1/admin/orders/find?status=&sort=email&dir=desc", &admin).await.json;
    assert_eq!(tied["orders"], base["orders"]);

    // Detail shows what the payment replaced; notes can be corrected; pending orders cancel.
    let detail = get(&s, &format!("/v1/admin/orders/{paid}/detail"), &admin).await.json;
    assert_eq!((detail["order"]["status"].as_str(), detail["replaced"]["kind"].as_str()), (Some("paid"), Some("trial")));
    assert_eq!(
        call(&s, "POST", &format!("/v1/admin/orders/{paid}/note"), Some(json!({ "method": "bank", "note": "invoice 7" })), Some(&admin), "en").await.status,
        StatusCode::NO_CONTENT
    );
    assert_eq!(get(&s, &format!("/v1/admin/orders/{paid}/detail"), &admin).await.json["order"]["note"], "invoice 7");
    assert_eq!(call(&s, "POST", &format!("/v1/admin/orders/{paid}/cancel"), None, Some(&admin), "en").await.status, StatusCode::CONFLICT);
    assert_eq!(
        call(&s, "POST", &format!("/v1/admin/orders/{pending}/cancel"), Some(json!({ "note": "duplicate" })), Some(&admin), "en").await.status,
        StatusCode::NO_CONTENT
    );
    assert_eq!(get(&s, &format!("/v1/admin/orders/{pending}/detail"), &admin).await.json["order"]["status"], "canceled");

    // This month and this year.
    let month = get(&s, "/v1/admin/summary?by=month&count=3", &admin).await.json;
    assert_eq!(month["periods"].as_array().unwrap().len(), 3);
    let now = &month["periods"][0];
    assert_eq!(
        (now["signups"].as_i64(), now["orders"].as_i64(), now["revenue"].as_i64(), now["revenue_year"].as_i64(), now["new_paying"].as_i64()),
        (Some(2), Some(1), Some(6000), Some(6000), Some(1))
    );
    assert_eq!(month["periods"][1]["revenue"], 0);
    let year = get(&s, "/v1/admin/summary?by=year&count=2", &admin).await.json;
    assert_eq!((year["periods"][0]["period"].as_str().unwrap().len(), year["periods"][0]["revenue"].as_i64()), (4, Some(6000)));

    // An anonymous report with a contact address can be answered by email; one without can't.
    let (_, body, _) = call_raw(&s, "POST", "/v1/reports?kind=diagnostics&summary=slow&contact=Anon%40Example.com", b"log".to_vec(), None, &[]).await;
    let with = serde_json::from_slice::<Value>(&body).unwrap()["id"].as_str().unwrap().to_string();
    let (_, body, _) = call_raw(&s, "POST", "/v1/reports?kind=crash&summary=boom&contact=not-an-email", vec![], None, &[]).await;
    let without = serde_json::from_slice::<Value>(&body).unwrap()["id"].as_str().unwrap().to_string();
    assert_eq!(get(&s, &format!("/v1/admin/reports/{with}"), &admin).await.json["contact"], "anon@example.com");
    let r = call(
        &s,
        "POST",
        &format!("/v1/admin/reports/{with}/reply"),
        Some(json!({ "message": "Try turning off IPv6.", "status": "resolved" })),
        Some(&admin),
        "en",
    )
    .await;
    assert_eq!((r.status, r.json["sent_to"].as_str()), (StatusCode::OK, Some("anon@example.com")));
    assert!(s
        .mailer
        .sent()
        .iter()
        .any(|(to, n)| to == "anon@example.com" && matches!(n, Notice::ReportReply { message, .. } if message == "Try turning off IPv6.")));
    let detail = get(&s, &format!("/v1/admin/reports/{with}"), &admin).await.json;
    assert_eq!((detail["status"].as_str(), detail["replies"][0]["admin"].as_str()), (Some("resolved"), Some("admin@example.com")));
    assert_eq!(
        call(&s, "POST", &format!("/v1/admin/reports/{without}/reply"), Some(json!({ "message": "hi" })), Some(&admin), "en").await.json["error"],
        "no_contact"
    );
    // A signed-in report defaults to the account's address.
    let device = device_sign_in(&s, "bo@example.com", &key, "mac-bo").await.json["token"].as_str().unwrap().to_string();
    let (_, body, _) = call_raw(&s, "POST", "/v1/reports?kind=diagnostics&summary=x", vec![], Some(&device), &[]).await;
    let mine = serde_json::from_slice::<Value>(&body).unwrap()["id"].as_str().unwrap().to_string();
    assert_eq!(get(&s, &format!("/v1/admin/reports/{mine}"), &admin).await.json["contact"], "bo@example.com");
    assert_eq!(
        get(&s, "/v1/admin/audit", &admin).await.json["entries"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|e| e["action"] == "report.reply" || e["action"] == "order.cancel" || e["action"] == "order.note")
            .count(),
        3
    );
}

#[tokio::test]
async fn batch_actions_check_each_row() {
    let s = service();
    let key = sign_up(&s, "many@example.com").await;
    let user = sign_in(&s, "many@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    let other_key = sign_up(&s, "other@example.com").await;
    let admin_key = sign_up(&s, "admin@example.com").await;
    let admin = sign_in(&s, "admin@example.com", &admin_key).await.json["token"].as_str().unwrap().to_string();
    let order = |seats: i64| {
        let (s, user) = (s.clone(), user.clone());
        async move {
            call(&s, "POST", "/v1/orders", Some(json!({ "plan": "year", "seats": seats })), Some(&user), "en").await.json["order"]["id"]
                .as_str()
                .unwrap()
                .to_string()
        }
    };
    let (a, b, paid) = (order(1).await, order(2).await, order(3).await);
    call(&s, "POST", &format!("/v1/admin/orders/{paid}/paid"), Some(json!({ "method": "bank" })), Some(&admin), "en").await;
    let batch = |body: Value| {
        let (s, admin) = (s.clone(), admin.clone());
        async move { call(&s, "POST", "/v1/admin/batch", Some(body), Some(&admin), "en").await }
    };

    // Cancel goes through for pending orders only; the paid one is skipped with a reason.
    let r = batch(json!({ "kind": "orders", "action": "cancel", "ids": [a, paid], "note": "bulk" })).await.json;
    assert_eq!((r["done"].as_i64(), r["skipped"][0]["reason"].as_str()), (Some(1), Some("order_state")));
    // Delete removes anything but paid orders, which must be refunded first.
    let r = batch(json!({ "kind": "orders", "action": "delete", "ids": [a, b, paid, "SL-nope"] })).await.json;
    assert_eq!(r["done"], 2);
    let reasons: Vec<&str> = r["skipped"].as_array().unwrap().iter().map(|x| x["reason"].as_str().unwrap()).collect();
    assert_eq!(reasons, ["order_paid", "not_found"]);
    assert_eq!(get(&s, "/v1/admin/orders/find?status=", &admin).await.json["totals"]["count"], 1);

    // Reports: resolve several, then delete them.
    let mut ids = Vec::new();
    for _ in 0..2 {
        let (_, body, _) = call_raw(&s, "POST", "/v1/reports?kind=diagnostics&summary=x", b"log".to_vec(), None, &[]).await;
        ids.push(serde_json::from_slice::<Value>(&body).unwrap()["id"].as_str().unwrap().to_string());
    }
    assert_eq!(batch(json!({ "kind": "reports", "action": "resolve", "ids": ids })).await.json["done"], 2);
    assert_eq!(get(&s, "/v1/admin/reports?status=resolved", &admin).await.json["reports"].as_array().unwrap().len(), 2);
    assert_eq!(batch(json!({ "kind": "reports", "action": "delete", "ids": ids })).await.json["done"], 2);

    // Accounts: never the admin's own; disabled accounts can't sign in; delete removes them.
    let r = batch(json!({ "kind": "accounts", "action": "disable", "ids": ["other@example.com", "admin@example.com"] })).await.json;
    assert_eq!((r["done"].as_i64(), r["skipped"][0]["reason"].as_str()), (Some(1), Some("admin_account")));
    assert_ne!(sign_in(&s, "other@example.com", &other_key).await.status, StatusCode::OK);
    assert_eq!(batch(json!({ "kind": "accounts", "action": "delete", "ids": ["other@example.com"] })).await.json["done"], 1);
    assert_eq!(get(&s, "/v1/admin/accounts/other@example.com", &admin).await.status, StatusCode::NOT_FOUND);

    // Unknown kinds or actions, and empty lists, are refused outright.
    assert_eq!(batch(json!({ "kind": "orders", "action": "paid", "ids": ["x"] })).await.status, StatusCode::BAD_REQUEST);
    assert_eq!(batch(json!({ "kind": "orders", "action": "delete", "ids": [] })).await.status, StatusCode::BAD_REQUEST);
    let audit = get(&s, "/v1/admin/audit?q=order.delete", &admin).await.json;
    assert_eq!(audit["entries"].as_array().unwrap().len(), 2);
}

#[tokio::test]
async fn users_remove_orders_from_their_own_list() {
    let s = service();
    let key = sign_up(&s, "tidy@example.com").await;
    let user = sign_in(&s, "tidy@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    let other_key = sign_up(&s, "nosy@example.com").await;
    let other = sign_in(&s, "nosy@example.com", &other_key).await.json["token"].as_str().unwrap().to_string();
    let admin_key = sign_up(&s, "admin@example.com").await;
    let admin = sign_in(&s, "admin@example.com", &admin_key).await.json["token"].as_str().unwrap().to_string();
    let order = |seats: i64| {
        let (s, user) = (s.clone(), user.clone());
        async move {
            call(&s, "POST", "/v1/orders", Some(json!({ "plan": "year", "seats": seats })), Some(&user), "en").await.json["order"]["id"]
                .as_str()
                .unwrap()
                .to_string()
        }
    };
    let (pending, paid) = (order(1).await, order(2).await);
    call(&s, "POST", &format!("/v1/admin/orders/{paid}/paid"), Some(json!({ "method": "bank" })), Some(&admin), "en").await;

    // Someone else's order isn't theirs to remove.
    assert_eq!(call(&s, "DELETE", &format!("/v1/orders/{pending}"), None, Some(&other), "en").await.status, StatusCode::NOT_FOUND);
    // An unpaid order is canceled and leaves the list; a paid one leaves the list too.
    for id in [&pending, &paid] {
        assert_eq!(call(&s, "DELETE", &format!("/v1/orders/{id}"), None, Some(&user), "en").await.status, StatusCode::NO_CONTENT);
    }
    assert_eq!(get(&s, "/v1/orders", &user).await.json["orders"].as_array().unwrap().len(), 0);
    // The books keep both: the admin still sees them, the unpaid one canceled, and the license stands.
    assert_eq!(get(&s, &format!("/v1/admin/orders/{pending}/detail"), &admin).await.json["order"]["status"], "canceled");
    assert_eq!(get(&s, &format!("/v1/admin/orders/{paid}/detail"), &admin).await.json["order"]["status"], "paid");
    assert_eq!(get(&s, "/v1/license", &user).await.json["seats"], 2);
}

#[tokio::test]
async fn system_page_and_bulk_extension() {
    let s = service();
    let key = sign_up(&s, "long@example.com").await;
    let user = sign_in(&s, "long@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    let admin_key = sign_up(&s, "admin@example.com").await;
    let admin = sign_in(&s, "admin@example.com", &admin_key).await.json["token"].as_str().unwrap().to_string();

    let system = get(&s, "/v1/admin/system", &admin).await.json;
    assert_eq!((system["counts"]["accounts"].as_i64(), system["mail"].as_str(), system["trial_days"].as_i64()), (Some(2), Some("memory"), Some(14)));
    assert!(system["database_bytes"].as_i64().unwrap() > 0);
    assert_eq!(get(&s, "/v1/admin/system", &user).await.status, StatusCode::FORBIDDEN);

    // A trial gets 30 more days; a bad day count is refused.
    let before = get(&s, "/v1/license", &user).await.json["days_left"].as_i64().unwrap();
    let r = call(
        &s,
        "POST",
        "/v1/admin/batch",
        Some(json!({ "kind": "accounts", "action": "extend", "ids": ["long@example.com"], "days": 30 })),
        Some(&admin),
        "en",
    )
    .await
    .json;
    assert_eq!(r["done"], 1);
    assert_eq!(get(&s, "/v1/license", &user).await.json["days_left"].as_i64().unwrap(), before + 30);
    assert_eq!(
        call(
            &s,
            "POST",
            "/v1/admin/batch",
            Some(json!({ "kind": "accounts", "action": "extend", "ids": ["long@example.com"], "days": 0 })),
            Some(&admin),
            "en"
        )
        .await
        .status,
        StatusCode::BAD_REQUEST
    );
}

#[tokio::test]
async fn guard_presets_are_shared_reported_and_retired() {
    let s = service();
    sluice_server::guard::import(
        &s.store,
        &json!({"version": 1, "presets": {"chatgpt": {"domains": ["chatgpt.com"], "app-prefixes": ["com.openai."]}}}),
        "seed",
        1,
    )
    .unwrap();
    // The list, then 304 while nothing changed.
    let res = account::router(s.clone()).oneshot(Request::get("/v1/guard/presets").body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(res.status(), StatusCode::OK);
    let etag = res.headers().get(header::ETAG).unwrap().to_str().unwrap().to_string();
    let again = Request::get("/v1/guard/presets").header(header::IF_NONE_MATCH, &etag).body(Body::empty()).unwrap();
    assert_eq!(account::router(s.clone()).oneshot(again).await.unwrap().status(), StatusCode::NOT_MODIFIED);
    // A found vendor app is published to everyone at once, and the revision moves.
    let r =
        post(&s, "/v1/guard/reports", json!({"device": "install-1234", "items": [{"preset": "chatgpt", "kind": "app", "value": "com.openai.sky.CUAService"}]}))
            .await;
    assert_eq!(r.status, StatusCode::OK, "{}", r.json);
    assert_eq!(r.json["published"][0]["value"], "com.openai.sky.cuaservice");
    let stale = Request::get("/v1/guard/presets").header(header::IF_NONE_MATCH, &etag).body(Body::empty()).unwrap();
    assert_eq!(account::router(s.clone()).oneshot(stale).await.unwrap().status(), StatusCode::OK, "changed since");
    assert_eq!(call(&s, "GET", "/v1/guard/presets", None, None, "en").await.json["presets"]["chatgpt"]["apps"], json!(["com.openai.sky.cuaservice"]));
    assert_eq!(post(&s, "/v1/guard/reports", json!({"device": "x", "items": []})).await.status, StatusCode::BAD_REQUEST, "an install id is required");
    // An admin retires an entry; everyone is told to drop it.
    let key = sign_up(&s, "admin@example.com").await;
    let admin = sign_in(&s, "admin@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    let r = call(
        &s,
        "POST",
        "/v1/admin/guard",
        Some(json!({"preset": "chatgpt", "kind": "app", "value": "com.openai.sky.cuaservice", "status": "retired"})),
        Some(&admin),
        "en",
    )
    .await;
    assert_eq!(r.status, StatusCode::OK, "{}", r.json);
    assert_eq!(r.json["changed"], true);
    let feed = call(&s, "GET", "/v1/guard/presets", None, None, "en").await.json;
    assert_eq!(feed["presets"]["chatgpt"]["retired-apps"], json!(["com.openai.sky.cuaservice"]));
    let user = sign_up(&s, "someone@example.com").await;
    let token = sign_in(&s, "someone@example.com", &user).await.json["token"].as_str().unwrap().to_string();
    assert_eq!(call(&s, "GET", "/v1/admin/guard", None, Some(&token), "en").await.status, StatusCode::FORBIDDEN);
}

#[tokio::test]
async fn import_compatibility_counters_are_summed_per_key_across_devices() {
    let s = service();
    let admin_key = sign_up(&s, "admin@example.com").await;
    let admin = sign_in(&s, "admin@example.com", &admin_key).await.json["token"].as_str().unwrap().to_string();
    let key = sign_up(&s, "compat@example.com").await;
    let first = device_sign_in(&s, "compat@example.com", &key, "mac-a").await.json["token"].as_str().unwrap().to_string();
    let other = sign_up(&s, "compat-b@example.com").await;
    let second = device_sign_in(&s, "compat-b@example.com", &other, "mac-b").await.json["token"].as_str().unwrap().to_string();
    for (device, body) in [
        (&first, r#"{"format:clash":1,"node-option:smux":3}"#),
        (&first, r#"{"format:clash":1,"node-option:smux":1}"#),
        (&second, r#"{"format:surge":1,"node-option:smux":2,"rule-type:SUB-RULE":1}"#),
    ] {
        let (st, _, _) = call_raw(
            &s,
            "POST",
            "/v1/reports?kind=import-compat&app_version=1.0.11&summary=Profile%20import%20compatibility",
            body.as_bytes().to_vec(),
            Some(device),
            &[],
        )
        .await;
        assert_eq!(st, StatusCode::CREATED);
    }
    let user = sign_in(&s, "compat@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    assert_eq!(get(&s, "/v1/admin/import-compat", &user).await.status, StatusCode::FORBIDDEN);
    let summary = get(&s, "/v1/admin/import-compat?days=30", &admin).await.json;
    let keys = summary["keys"].as_array().unwrap();
    assert_eq!(keys[0], json!({ "key": "node-option:smux", "count": 6, "reports": 3, "devices": 2 }));
    let find = |key: &str| keys.iter().find(|k| k["key"] == key).cloned().unwrap();
    assert_eq!(find("format:clash")["devices"], 1);
    assert_eq!(find("rule-type:SUB-RULE")["count"], 1);
    assert!(get(&s, "/v1/admin/import-compat?version=0.9", &admin).await.json["keys"].as_array().unwrap().is_empty());
}

#[tokio::test]
async fn report_download_encodes_untrusted_filenames_instead_of_panicking() {
    let s = service();
    let key = sign_up(&s, "admin@example.com").await;
    let admin = sign_in(&s, "admin@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    let (status, bytes, _) = call_raw(&s, "POST", "/v1/reports?kind=diagnostics&file_name=%E8%AF%8A%E6%96%AD%0A%22%2F.zip", b"log".to_vec(), None, &[]).await;
    assert_eq!(status, StatusCode::CREATED);
    let id = serde_json::from_slice::<Value>(&bytes).unwrap()["id"].as_str().unwrap().to_string();
    let (status, bytes, disposition) = call_raw(&s, "GET", &format!("/v1/admin/reports/{id}/file"), vec![], Some(&admin), &[]).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(bytes, b"log");
    assert!(disposition.unwrap().contains("%E8%AF%8A%E6%96%AD%0A%22%2F.zip"));
}

#[tokio::test]
async fn forged_installations_cannot_publish_hosts_without_admin_review() {
    let s = service();
    sluice_server::guard::import(&s.store, &json!({"presets": {"chatgpt": {"domains": ["chatgpt.com"], "companions": ["already.example"]}}}), "auto", 1)
        .unwrap();
    let revision = sluice_server::guard::revision(&s.store).unwrap();
    for device in ["forged-0001", "forged-0002", "forged-0003"] {
        let r = post(
            &s,
            "/v1/guard/reports",
            json!({"device": device, "items": [
                {"preset": "chatgpt", "kind": "host", "value": "new.example"},
                {"preset": "chatgpt", "kind": "host", "value": "reject.example"}
            ]}),
        )
        .await;
        assert_eq!(r.status, StatusCode::OK);
        assert_eq!(r.json["published"], json!([]));
    }
    assert_eq!(sluice_server::guard::revision(&s.store).unwrap(), revision);
    assert_eq!(sluice_server::guard::feed(&s.store).unwrap()["presets"]["chatgpt"]["companions"], json!(["already.example"]));
    assert_eq!(
        post(&s, "/v1/admin/guard", json!({"preset":"chatgpt", "kind":"companion", "value":"new.example", "status":"active"})).await.status,
        StatusCode::UNAUTHORIZED
    );
    let key = sign_up(&s, "admin@example.com").await;
    let token = sign_in(&s, "admin@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    let pending = get(&s, "/v1/admin/guard", &token).await.json;
    assert_eq!(pending["reported_hosts"].as_array().unwrap().len(), 2);
    assert_eq!(pending["reported_hosts"][0]["devices"], 3);
    assert_eq!(pending["quorum"], 3);
    for (host, status) in [("new.example", "active"), ("reject.example", "retired")] {
        let r =
            call(&s, "POST", "/v1/admin/guard", Some(json!({"preset":"chatgpt", "kind":"companion", "value":host, "status":status})), Some(&token), "en").await;
        assert_eq!(r.status, StatusCode::OK, "{}", r.json);
    }
    assert_eq!(get(&s, "/v1/admin/guard", &token).await.json["reported_hosts"], json!([]));
    post(&s, "/v1/guard/reports", json!({"device":"forged-0004", "items":[{"preset":"chatgpt", "kind":"host", "value":"reject.example"}]})).await;
    let feed = sluice_server::guard::feed(&s.store).unwrap();
    assert_eq!(feed["presets"]["chatgpt"]["companions"], json!(["already.example", "new.example"]));
    assert_eq!(feed["presets"]["chatgpt"]["retired"], json!(["reject.example"]));
    assert_eq!(get(&s, "/v1/admin/audit", &token).await.json["entries"][0]["action"], "guard");
}

#[tokio::test]
async fn device_key_rotation_keeps_its_registered_seat() {
    let s = service();
    let key = sign_up(&s, "rotate-device@example.com").await;
    let token = device_sign_in(&s, "rotate-device@example.com", &key, "Mac-A").await.json["token"].as_str().unwrap().to_string();
    let rotation = call(&s, "POST", "/v1/account/key/rotate", None, Some(&token), "en").await;
    assert_eq!(rotation.status, StatusCode::OK, "{}", rotation.json);
    assert_eq!(get(&s, "/v1/license", &token).await.status, StatusCode::OK);
    let id = s.store.account("rotate-device@example.com").unwrap().unwrap().id;
    assert_eq!(s.store.device_count(id).unwrap(), 1);
    let other = device_sign_in(&s, "rotate-device@example.com", rotation.json["key"].as_str().unwrap(), "Mac-B").await;
    assert_eq!(other.status, StatusCode::FORBIDDEN);
    assert_eq!(other.json["error"], "seats_full");
}

#[tokio::test]
async fn stale_upgrade_settlement_is_a_conflict_and_preserves_purchased_seats() {
    let s = service();
    let key = sign_up(&s, "admin@example.com").await;
    let token = sign_in(&s, "admin@example.com", &key).await.json["token"].as_str().unwrap().to_string();
    let account = s.store.account("admin@example.com").unwrap().unwrap();
    s.store
        .set_license(account.id, &sluice_server::store::License { kind: "paid".into(), seats: 0, expires: 0, lifetime_seats: 1 }, sluice_server::now())
        .unwrap();
    let upgrade = call(&s, "POST", "/v1/orders", Some(json!({"plan":"lifetime", "mode":"upgrade", "seats":2})), Some(&token), "en").await;
    assert_eq!(upgrade.status, StatusCode::CREATED);
    let id = upgrade.json["order"]["id"].as_str().unwrap();
    let purchase = call(&s, "POST", "/v1/orders", Some(json!({"plan":"lifetime", "mode":"add", "seats":3})), Some(&token), "en").await;
    let purchase_id = purchase.json["order"]["id"].as_str().unwrap();
    assert_eq!(
        call(&s, "POST", &format!("/v1/admin/orders/{purchase_id}/paid"), Some(json!({"method":"bank"})), Some(&token), "en").await.status,
        StatusCode::OK
    );
    let r = call(&s, "POST", &format!("/v1/admin/orders/{id}/paid"), Some(json!({"method":"bank"})), Some(&token), "en").await;
    assert_eq!(r.status, StatusCode::CONFLICT, "{}", r.json);
    assert_eq!(s.store.license(account.id).unwrap().unwrap().lifetime_seats, 4);
    assert_eq!(s.store.order(id).unwrap().unwrap().0.status, "pending");
}
