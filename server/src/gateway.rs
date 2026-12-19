//! The edge gateway: the only public listener. It serves the website and the DMGs, and
//! forwards `/api/*` to the account service on localhost with per-IP limits, a body cap,
//! a timeout, request IDs and security headers.

use std::net::{IpAddr, SocketAddr};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};

use axum::body::{Body, Bytes};
use axum::extract::{ConnectInfo, Path, Request, State};
use axum::http::{header, HeaderMap, HeaderName, HeaderValue, Method, StatusCode};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::any;
use axum::{Json, Router};
use serde_json::json;
use tower_http::services::{ServeDir, ServeFile};

use crate::limit::Limiter;

pub const MAX_BODY: usize = 16 * 1024;
/// Total client-body reception budget, including uploads that keep trickling.
/// The upstream client's timeout starts later and cannot bound this phase.
const BODY_TIMEOUT: Duration = Duration::from_secs(30);
/// The app's version, which the account service records with daily activity.
const APP_VERSION: &str = "x-sluice-version";
const REQUEST_ID: HeaderName = HeaderName::from_static("x-request-id");
/// On every API reply: the build of the newest published app. Apps that are behind check
/// for the update at once instead of waiting for their daily check.
const LATEST_BUILD: HeaderName = HeaderName::from_static("x-sluice-latest-build");

pub struct Config {
    pub site_dir: PathBuf,
    pub downloads_dir: PathBuf,
    /// The account service, e.g. `http://127.0.0.1:8081`.
    pub upstream: String,
    /// Read the client address from X-Forwarded-For (only behind a trusted proxy).
    pub trust_forwarded: bool,
    /// Sends HSTS; set when the gateway or a proxy in front of it serves HTTPS.
    pub https: bool,
    pub auth_per_minute: usize,
    pub api_per_minute: usize,
}

impl Config {
    pub fn from_env() -> Config {
        Config {
            site_dir: crate::env("SITE_DIR", "../website").into(),
            downloads_dir: crate::env("DOWNLOADS_DIR", "../dist").into(),
            upstream: crate::env("ACCOUNT_UPSTREAM", "http://127.0.0.1:8081").trim_end_matches('/').to_string(),
            trust_forwarded: crate::env("TRUST_FORWARDED", "0") == "1",
            https: !crate::env("TLS_CERT", "").is_empty() || crate::env("HTTPS", "0") == "1",
            auth_per_minute: crate::env("AUTH_PER_MINUTE", "20").parse().unwrap_or(20),
            api_per_minute: crate::env("API_PER_MINUTE", "120").parse().unwrap_or(120),
        }
    }
}

pub struct Gateway {
    config: Config,
    client: reqwest::Client,
    limits: Limiter,
    release: Mutex<Release>,
}

/// The update feed's build, read again only when the file changes.
#[derive(Default)]
struct Release {
    stamp: Option<(SystemTime, u64)>,
    build: Option<HeaderValue>,
}

impl Gateway {
    /// Publishing the update feed is the whole announcement: there is no second place to set.
    fn latest_build(&self) -> Option<HeaderValue> {
        let path = self.config.downloads_dir.join("appcast-arm64.xml");
        let stamp = std::fs::metadata(&path).ok().and_then(|m| Some((m.modified().ok()?, m.len())));
        let mut release = self.release.lock().unwrap_or_else(|e| e.into_inner());
        if release.stamp != stamp {
            release.build = stamp.and_then(|_| std::fs::read_to_string(&path).ok()).and_then(|feed| newest_build(&feed)).map(HeaderValue::from);
            release.stamp = stamp;
        }
        release.build.clone()
    }
}

/// The highest `<sparkle:version>` of an update feed.
fn newest_build(feed: &str) -> Option<u64> {
    feed.split("<sparkle:version>").skip(1).filter_map(|rest| rest.split_once("</sparkle:version>")?.0.trim().parse().ok()).max()
}

async fn announce_release(State(g): State<Arc<Gateway>>, mut response: Response) -> Response {
    if let Some(build) = g.latest_build() {
        response.headers_mut().insert(LATEST_BUILD, build);
    }
    response
}

pub fn router(config: Config) -> Router {
    let site = ServeDir::new(&config.site_dir).append_index_html_on_directories(true).not_found_service(ServeFile::new(config.site_dir.join("index.html")));
    let downloads = ServeDir::new(&config.downloads_dir);
    let https = config.https;
    let gateway = Arc::new(Gateway {
        client: reqwest::Client::builder().timeout(Duration::from_secs(10)).redirect(reqwest::redirect::Policy::none()).build().expect("http client"),
        limits: Limiter::default(),
        release: Mutex::default(),
        config,
    });
    Router::new()
        .route("/api/{*path}", any(proxy).layer(middleware::map_response_with_state(gateway.clone(), announce_release)))
        // Liveness of the gateway itself, for load balancers and container health checks.
        .route("/healthz", axum::routing::get(|| async { "ok" }))
        .nest_service("/downloads", downloads)
        .fallback_service(site)
        .with_state(gateway)
        .layer(middleware::from_fn(move |req, next| headers(req, next, https)))
}

/// Request IDs, security headers and caching for every response.
async fn headers(req: Request, next: Next, https: bool) -> Response {
    let id = req
        .headers()
        .get(&REQUEST_ID)
        .and_then(|v| v.to_str().ok())
        .filter(|v| v.len() <= 64 && v.chars().all(|c| c.is_ascii_alphanumeric() || c == '-'))
        .map(str::to_string)
        .unwrap_or_else(|| crate::crypto::new_token()[..16].to_string());
    let path = req.uri().path().to_string();
    let method = req.method().clone();
    let started = std::time::Instant::now();
    let mut response = next.run(req).await;
    let h = response.headers_mut();
    h.insert(REQUEST_ID.clone(), HeaderValue::from_str(&id).expect("ascii id"));
    h.insert(header::X_CONTENT_TYPE_OPTIONS, HeaderValue::from_static("nosniff"));
    h.insert(header::X_FRAME_OPTIONS, HeaderValue::from_static("DENY"));
    h.insert(header::REFERRER_POLICY, HeaderValue::from_static("strict-origin-when-cross-origin"));
    h.insert(HeaderName::from_static("permissions-policy"), HeaderValue::from_static("camera=(), microphone=(), geolocation=()"));
    h.insert(header::CONTENT_SECURITY_POLICY, HeaderValue::from_static(
        "default-src 'self'; script-src 'self' https://challenges.cloudflare.com; frame-src https://challenges.cloudflare.com; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; \
         frame-ancestors 'none'; base-uri 'self'; form-action 'self'; object-src 'none'",
    ));
    if https {
        h.insert(header::STRICT_TRANSPORT_SECURITY, HeaderValue::from_static("max-age=31536000; includeSubDomains"));
    }
    if !h.contains_key(header::CACHE_CONTROL) {
        let cache = if path.starts_with("/api/") {
            "no-store"
        } else if matches!(path.as_str(), "/downloads/appcast.xml" | "/downloads/appcast-arm64.xml" | "/downloads/appcast-x86_64.xml")
            || path.ends_with("/SHA256SUMS")
            || path.starts_with("/downloads/templates/")
        {
            // The update feed, checksums and signed templates change in place; a template
            // and its signature must be read as a pair.
            "no-cache"
        } else if path.starts_with("/assets/") || path.starts_with("/downloads/") {
            "public, max-age=86400"
        } else {
            "no-cache"
        };
        h.insert(header::CACHE_CONTROL, HeaderValue::from_static(cache));
    }
    tracing::info!(%method, path, status = response.status().as_u16(), ms = started.elapsed().as_millis() as u64, id, "request");
    response
}

fn gateway_error(status: StatusCode, code: &str, message: &str) -> Response {
    (status, Json(json!({ "error": code, "message": message }))).into_response()
}

/// The client address. Behind a trusted proxy it is the last X-Forwarded-For entry: the
/// one that proxy appended. Earlier entries come from the client and can be forged.
pub fn client_ip(headers: &HeaderMap, peer: SocketAddr, trust_forwarded: bool) -> IpAddr {
    if trust_forwarded {
        let last = headers
            .get_all("x-forwarded-for")
            .iter()
            .filter_map(|v| v.to_str().ok())
            .flat_map(|v| v.split(','))
            .filter_map(|v| v.trim().parse::<IpAddr>().ok())
            .next_back();
        if let Some(ip) = last {
            return ip;
        }
    }
    peer.ip()
}

/// Forwards `/api/<path>` to the account service as `/<path>`.
async fn proxy(
    State(g): State<Arc<Gateway>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    Path(path): Path<String>,
    method: Method,
    headers: HeaderMap,
    req: Request,
) -> Response {
    if !matches!(method, Method::GET | Method::POST | Method::DELETE) {
        return gateway_error(StatusCode::METHOD_NOT_ALLOWED, "method_not_allowed", "Method not allowed");
    }
    if path.contains("..") || path.contains("//") {
        return gateway_error(StatusCode::BAD_REQUEST, "bad_request", "Bad path");
    }
    let ip = client_ip(&headers, peer, g.config.trust_forwarded);
    let auth = path.starts_with("v1/auth/");
    let (bucket, max) = if auth { ("auth", g.config.auth_per_minute) } else { ("api", g.config.api_per_minute) };
    if let Err(wait) = g.limits.check(&format!("{bucket}:{ip}"), max, Duration::from_secs(60)) {
        let mut response = gateway_error(StatusCode::TOO_MANY_REQUESTS, "rate_limited", "Too many requests; try again later");
        response.headers_mut().insert(header::RETRY_AFTER, HeaderValue::from(wait.as_secs().max(1)));
        return response;
    }
    let query = req.uri().query().map(str::to_string);
    // Report uploads (crash reports, diagnostics bundles) are the one large, non-JSON body.
    let report_upload = method == Method::POST && path == "v1/reports";
    let limit = if report_upload { crate::reports::MAX_REPORT } else { MAX_BODY };
    let body: Bytes = match tokio::time::timeout(BODY_TIMEOUT, axum::body::to_bytes(req.into_body(), limit)).await {
        Ok(Ok(b)) => b,
        Ok(Err(_)) => return gateway_error(StatusCode::PAYLOAD_TOO_LARGE, "too_large", "Request body too large"),
        Err(_) => return gateway_error(StatusCode::REQUEST_TIMEOUT, "request_timeout", "Request body timed out"),
    };
    if method == Method::POST
        && !body.is_empty()
        && !report_upload
        && !headers.get(header::CONTENT_TYPE).and_then(|v| v.to_str().ok()).is_some_and(|v| v.starts_with("application/json"))
    {
        return gateway_error(StatusCode::UNSUPPORTED_MEDIA_TYPE, "bad_request", "Send JSON");
    }

    let url = match query {
        Some(q) => format!("{}/{}?{}", g.config.upstream, path, q),
        None => format!("{}/{}", g.config.upstream, path),
    };
    let mut upstream = g.client.request(method, url).body(body);
    for name in [header::CONTENT_TYPE, header::ACCEPT_LANGUAGE, header::AUTHORIZATION, header::COOKIE, header::IF_NONE_MATCH, header::USER_AGENT] {
        if let Some(v) = headers.get(&name) {
            upstream = upstream.header(name, v);
        }
    }
    if let Some(v) = headers.get(APP_VERSION) {
        upstream = upstream.header(APP_VERSION, v);
    }
    upstream = upstream.header("x-forwarded-for", ip.to_string());
    if let Some(id) = headers.get(&REQUEST_ID) {
        upstream = upstream.header(REQUEST_ID, id);
    }
    let reply = match upstream.send().await {
        Ok(r) => r,
        Err(e) => {
            tracing::warn!("account service unreachable: {e}");
            return gateway_error(StatusCode::BAD_GATEWAY, "server_error", "The account service is unavailable; try again later");
        }
    };
    let status = reply.status();
    let mut out = Response::builder().status(status.as_u16());
    for name in [header::CONTENT_TYPE, header::SET_COOKIE, header::RETRY_AFTER, header::CONTENT_DISPOSITION, header::ETAG, header::CACHE_CONTROL] {
        for v in reply.headers().get_all(&name) {
            out = out.header(&name, v);
        }
    }
    match reply.bytes().await {
        Ok(bytes) => out.body(Body::from(bytes)).unwrap_or_else(|_| gateway_error(StatusCode::BAD_GATEWAY, "server_error", "Bad upstream reply")),
        Err(_) => gateway_error(StatusCode::BAD_GATEWAY, "server_error", "The account service is unavailable; try again later"),
    }
}

#[cfg(test)]
mod body_deadline_tests {
    use super::*;
    use tower::ServiceExt;

    async fn pending_upload(endpoint: &str, trickle: bool) {
        let path = std::env::temp_dir().join(format!("sluice-gateway-deadline-{}", crate::crypto::new_token()));
        let gateway = router(Config {
            site_dir: path.clone(),
            downloads_dir: path,
            upstream: "http://127.0.0.1:9".into(),
            trust_forwarded: false,
            https: false,
            auth_per_minute: 20,
            api_per_minute: 120,
        });
        let (mut sender, body) = http_body_util::Channel::<Bytes, std::convert::Infallible>::new(1);
        let writer = tokio::spawn(async move {
            loop {
                // The quiet body stays pending past the intended 30-second
                // deadline; the trickle sends progress without ever completing.
                tokio::time::sleep(Duration::from_secs(if trickle { 2 } else { 35 })).await;
                if sender.send_data(Bytes::from_static(b" ")).await.is_err() {
                    return;
                }
            }
        });
        let mut request = Request::builder().method(Method::POST).uri(endpoint).header(header::CONTENT_TYPE, "application/json").body(Body::new(body)).unwrap();
        request.extensions_mut().insert(ConnectInfo(SocketAddr::from(([127, 0, 0, 1], 12345))));
        let started = tokio::time::Instant::now();
        let reply = tokio::time::timeout(Duration::from_secs(60), gateway.oneshot(request))
            .await
            .expect("a pending client body must not hold a gateway task indefinitely")
            .unwrap();
        assert_eq!(reply.status(), StatusCode::REQUEST_TIMEOUT);
        assert_eq!(started.elapsed(), Duration::from_secs(30));
        let bytes = axum::body::to_bytes(reply.into_body(), 1024).await.unwrap();
        assert_eq!(serde_json::from_slice::<serde_json::Value>(&bytes).unwrap()["error"], "request_timeout");
        tokio::time::timeout(Duration::from_secs(6), writer).await.unwrap().unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn a_body_that_never_finishes_has_a_deadline() {
        pending_upload("/api/v1/auth/session", false).await;
    }

    #[tokio::test(start_paused = true)]
    async fn trickling_data_does_not_extend_the_body_deadline() {
        pending_upload("/api/v1/auth/session", true).await;
    }

    #[tokio::test(start_paused = true)]
    async fn report_uploads_have_the_same_total_body_deadline() {
        pending_upload("/api/v1/reports", false).await;
    }
}
