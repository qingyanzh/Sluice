use crate::{
    router::Router,
    rule::{ConnInfo, Proto},
    util::{BoxStream, Target},
};
use anyhow::{anyhow, bail, ensure, Result};
use bytes::Bytes;
use http_body_util::{BodyExt, Full, Limited};
use hyper_util::rt::TokioIo;
use parking_lot::Mutex;
use serde_json::{json, Value};
use std::{
    net::IpAddr,
    sync::{Arc, Weak},
    time::Duration,
};

pub(crate) fn allowed_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => !ip.is_loopback() && !ip.is_link_local() && !ip.is_unspecified() && !ip.is_multicast() && !ip.is_broadcast(),
        IpAddr::V6(ip) => ip
            .to_ipv4_mapped()
            .map(|v| allowed_ip(IpAddr::V4(v)))
            .unwrap_or(!ip.is_loopback() && !ip.is_unicast_link_local() && !ip.is_unspecified() && !ip.is_multicast()),
    }
}
/// `sent` is called as the request leaves on an open connection, once per redirect followed.
pub async fn request(router: Weak<Router>, method: &str, options: &str, cookies: Arc<Mutex<CookieJar>>, sent: &(dyn Fn() + Sync)) -> Value {
    let result = super::INTERNAL
        .scope((), async {
            let options: Value = serde_json::from_str(options)?;
            let timeout = options["timeout"].as_f64().unwrap_or(5.0);
            ensure!(timeout.is_finite() && timeout > 0.0 && timeout <= 300.0, "invalid HTTP timeout");
            tokio::time::timeout(Duration::from_secs_f64(timeout), exchange(router, method, options, cookies, sent))
                .await
                .map_err(|_| anyhow!("HTTP timeout"))?
        })
        .await;
    match result {
        Ok(v) => v,
        Err(e) => json!({"error":format!("{e:#}"),"response":null,"data":null}),
    }
}
async fn exchange(router: Weak<Router>, method: &str, options: Value, cookies: Arc<Mutex<CookieJar>>, sent: &(dyn Fn() + Sync)) -> Result<Value> {
    ensure!(options.get("policy-descriptor").is_none(), "policy-descriptor is unsupported");
    let router = router.upgrade().ok_or_else(|| anyhow!("script router unavailable"))?;
    let mut url = url::Url::parse(options["url"].as_str().ok_or_else(|| anyhow!("HTTP URL missing"))?)?;
    let mut method = method.to_string();
    let mut body = match &options["body"] {
        Value::Null => Vec::new(),
        Value::String(s) => s.as_bytes().to_vec(),
        Value::Array(v) => {
            v.iter().map(|v| v.as_u64().filter(|n| *n <= 255).map(|v| v as u8).ok_or_else(|| anyhow!("invalid binary body"))).collect::<Result<_>>()?
        }
        _ => serde_json::to_vec(&options["body"])?,
    };
    ensure!(body.len() <= 16 * 1024 * 1024, "HTTP body exceeds 16 MB");
    let mut headers = options["headers"].as_object().cloned().unwrap_or_default();
    for hop in 0..=10 {
        ensure!(
            matches!(url.scheme(), "http" | "https") && url.username().is_empty() && url.password().is_none(),
            "only HTTP(S) URLs without credentials are allowed"
        );
        let host = url.host_str().ok_or_else(|| anyhow!("HTTP URL has no host"))?.trim_matches(['[', ']']);
        let port = url.port_or_known_default().ok_or_else(|| anyhow!("HTTP port missing"))?;
        ensure!(!router.script_ports.contains(&port), "script cannot access kernel listeners");
        // Resolve once, validate every answer, then dial the checked address. This also
        // prevents a second lookup (DNS rebinding) from reaching a local service.
        let addresses = crate::dns::bootstrap_with(router.dns(), crate::util::resolve(host, port)).await?;
        ensure!(!addresses.is_empty() && addresses.iter().all(|a| allowed_ip(a.ip())), "script target is loopback, link-local or reserved");
        let target = Target::new(host, port);
        let mut ctx = ConnInfo::new(Proto::Http, None, None, 0).with_url(url.to_string());
        ctx.internal = true;
        ctx.sniffed_domain = Some(host.into());
        let stream = super::pin(host, port, addresses[0].ip(), async {
            if let Some(policy) = options["policy"].as_str() {
                router.connect(&router.resolve(policy)?, &target).await
            } else {
                router.dispatch_with(&target, &ctx).await
            }
        })
        .await?
        .ok_or_else(|| anyhow!("HTTP request rejected by policy"))?;
        let stream: BoxStream = if url.scheme() == "https" {
            let (connector, name) = crate::proxy::trojan::tls_client_alpn(host, None, options["insecure"].as_bool().unwrap_or(false), &[b"http/1.1"])?;
            Box::new(connector.connect(name, stream).await?)
        } else {
            stream
        };
        let (mut sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(stream)).await?;
        let task = tokio::spawn(async move {
            let _ = connection.await;
        });
        // Abort the driver on every return/cancellation, including body-limit errors.
        struct Driver(tokio::task::JoinHandle<()>);
        impl Drop for Driver {
            fn drop(&mut self) {
                self.0.abort();
            }
        }
        let _driver = Driver(task);
        let authority = &url[url::Position::BeforeHost..url::Position::AfterPort];
        let path = &url[url::Position::BeforePath..url::Position::AfterQuery];
        let mut request = http::Request::builder().method(method.as_str()).uri(if path.is_empty() { "/" } else { path }).header("Host", authority);
        for (key, value) in &headers {
            if let Some(value) = value.as_str() {
                if !matches!(key.to_ascii_lowercase().as_str(), "host" | "content-length" | "connection" | "transfer-encoding") {
                    request = request.header(key, value);
                }
            }
        }
        if options["auto-cookie"].as_bool().unwrap_or(true) && !headers.keys().any(|k| k.eq_ignore_ascii_case("cookie")) {
            let cookie = cookies.lock().header(&url);
            if !cookie.is_empty() {
                request = request.header("Cookie", cookie);
            }
        }
        let request = request.body(Full::new(Bytes::from(body.clone())))?;
        sent();
        let response = sender.send_request(request).await?;
        let status = response.status();
        let response_headers = response.headers().clone();
        if options["auto-cookie"].as_bool().unwrap_or(true) {
            for cookie in response_headers.get_all("set-cookie").iter().filter_map(|v| v.to_str().ok()) {
                cookies.lock().receive(&url, cookie);
            }
        }
        let bytes = Limited::new(response.into_body(), 16 * 1024 * 1024).collect().await.map_err(|e| anyhow!("HTTP body: {e}"))?.to_bytes();
        if options["auto-redirect"].as_bool().unwrap_or(true) && matches!(status.as_u16(), 301 | 302 | 303 | 307 | 308) {
            if let Some(location) = response_headers.get("location").and_then(|v| v.to_str().ok()) {
                ensure!(hop < 10, "too many HTTP redirects");
                let next = url.join(location)?;
                if next.origin() != url.origin() {
                    headers.retain(|k, _| !matches!(k.to_ascii_lowercase().as_str(), "authorization" | "cookie" | "proxy-authorization"));
                }
                if status.as_u16() == 303 || matches!(status.as_u16(), 301 | 302) && method == "POST" {
                    method = "GET".into();
                    body.clear();
                }
                url = next;
                continue;
            }
        }
        let headers: serde_json::Map<String, Value> = response_headers.iter().map(|(k, v)| (k.to_string(), json!(v.to_str().unwrap_or("")))).collect();
        let binary = options["binary-mode"].as_bool().unwrap_or(false);
        return Ok(
            json!({"error":null,"response":{"status":status.as_u16(),"statusCode":status.as_u16(),"headers":headers},"binary":binary,"data":if binary {json!(bytes.to_vec())} else {json!(String::from_utf8_lossy(&bytes))}}),
        );
    }
    bail!("too many HTTP redirects")
}

#[derive(Default)]
pub struct CookieJar {
    entries: Vec<Cookie>,
}
struct Cookie {
    name: String,
    value: String,
    domain: String,
    path: String,
    host_only: bool,
    secure: bool,
    expires: Option<u64>,
}
impl CookieJar {
    fn receive(&mut self, url: &url::Url, value: &str) {
        if value.len() > 4096 {
            return;
        }
        let Some(host) = url.host_str() else {
            return;
        };
        let mut parts = value.split(';').map(str::trim);
        let Some((name, value)) = parts.next().and_then(|p| p.split_once('=')) else {
            return;
        };
        if name.is_empty() {
            return;
        }
        let mut c = Cookie {
            name: name.into(),
            value: value.into(),
            domain: host.into(),
            path: url.path().rsplit_once('/').map(|(p, _)| if p.is_empty() { "/" } else { p }).unwrap_or("/").into(),
            host_only: true,
            secure: false,
            expires: None,
        };
        for part in parts {
            let (key, value) = part.split_once('=').unwrap_or((part, ""));
            match key.to_ascii_lowercase().as_str() {
                "domain" => {
                    let d = value.trim_start_matches('.').to_ascii_lowercase();
                    if !(host == d || host.ends_with(&format!(".{d}"))) || psl::domain_str(&d).is_none() {
                        return;
                    }
                    c.domain = d;
                    c.host_only = false;
                }
                "path" if value.starts_with('/') => c.path = value.into(),
                "secure" => c.secure = true,
                "expires" if c.expires.is_none() => {
                    if let Ok(date) = httpdate::parse_http_date(value) {
                        c.expires = Some(date.duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64));
                    }
                }
                "max-age" => {
                    if let Ok(age) = value.parse::<i64>() {
                        c.expires = Some(crate::live::now_ms().saturating_add((age.max(0) as u64).saturating_mul(1000)));
                    }
                }
                _ => {}
            }
        }
        self.entries.retain(|e| !(e.name == c.name && e.domain == c.domain && e.path == c.path));
        if self.entries.len() < 64 && c.expires.is_none_or(|t| t > crate::live::now_ms()) {
            self.entries.push(c);
        }
    }
    fn header(&self, url: &url::Url) -> String {
        let host = url.host_str().unwrap_or("");
        let path = url.path();
        self.entries
            .iter()
            .filter(|c| {
                (host == c.domain || !c.host_only && host.ends_with(&format!(".{}", c.domain)))
                    && (!c.secure || url.scheme() == "https")
                    && c.expires.is_none_or(|t| t > crate::live::now_ms())
                    && (path == c.path || path.starts_with(&c.path) && (c.path.ends_with('/') || path.as_bytes().get(c.path.len()) == Some(&b'/')))
            })
            .map(|c| format!("{}={}", c.name, c.value))
            .collect::<Vec<_>>()
            .join("; ")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::script::ScriptExecutor;
    #[tokio::test]
    async fn script_http_client_routes_internal_callbacks_and_validates_policies_without_sockets() {
        let mut cfg=crate::config::Config::parse("[Script]\nclient=type=cron,script-path=client.js,cronexp=\"0 * * * *\",timeout=1\ntrap=type=rule,script-path=trap.js\n[Host]\norigin.script.test=198.51.100.7\n[Proxy Group]\nChoice=select,DIRECT\n[Rule]\nSCRIPT,trap,REJECT\nIP-CIDR,198.51.100.0/24,REJECT,no-resolve\nDOMAIN,origin.script.test,DIRECT\nFINAL,DIRECT\n").unwrap();
        cfg.scripts[0].source=Some("$httpClient.get('http://127.0.0.1:6170/',(blocked)=>{if(!blocked)throw Error('local target allowed');$httpClient.post({url:'http://origin.script.test/upload',body:{test:true}},(err,res,data)=>{if(err)throw Error(err);$httpClient.get({url:'http://origin.script.test/policy',policy:'Choice'},(err,next,body)=>$done({status:res.status,data,second:body,error:err}));});});".into());
        cfg.scripts[1].source = Some("$done({matched:true});".into());
        let router = Arc::new(Router::new(&cfg).unwrap());
        router.scripts.bind(&router);
        let mut streams = std::collections::VecDeque::new();
        let mut servers = Vec::new();
        for _ in 0..2 {
            let (client, server) = tokio::io::duplex(16384);
            streams.push_back(("DIRECT".into(), Box::new(client) as BoxStream));
            servers.push(server);
        }
        *router.test_streams.lock() = Some(streams);
        let peers: Vec<_> = servers
            .into_iter()
            .map(|server| {
                tokio::spawn(async move {
                    let service = hyper::service::service_fn(|request: http::Request<hyper::body::Incoming>| async move {
                        let path = request.uri().path().to_string();
                        if path == "/policy" {
                            assert_eq!(request.headers()["cookie"], "session=one");
                        }
                        let body = request.into_body().collect().await.unwrap().to_bytes();
                        if path == "/upload" {
                            assert_eq!(&body[..], b"{\"test\":true}");
                        }
                        Ok::<_, std::convert::Infallible>(
                            http::Response::builder().status(201).header("Set-Cookie", "session=one; Path=/").body(Full::new(Bytes::from(path))).unwrap(),
                        )
                    });
                    let _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(server), service).await;
                })
            })
            .collect();
        let output = router.scripts.execute(&cfg.scripts[0], json!({})).await;
        assert!(output.run.error.is_none(), "{:?}", output.run);
        assert_eq!(output.value, json!({"status":201,"data":"/upload","second":"/policy","error":null}));
        for peer in peers {
            peer.await.unwrap();
        }
        assert!(crate::conns::recent().iter().any(|r| r.url.as_deref() == Some("http://origin.script.test/upload") && r.client.internal));
        let own = |(client, _, _, up, down): (String, String, String, u64, u64)| {
            crate::stats::AppClient::read(&client) == crate::stats::AppClient::Internal && up > 0 && down > 0
        };
        assert!(crate::stats::app_totals().into_iter().any(own), "its bytes are Sluice's own, as its record is");
        let unknown = request(Arc::downgrade(&router), "GET", r#"{"url":"http://198.51.100.7/","policy":"missing"}"#, Default::default(), &|| {}).await;
        assert!(unknown["error"].as_str().unwrap().contains("unknown"));
    }
}

#[cfg(test)]
mod cookie_tests {
    use super::*;
    #[test]
    fn script_cookies_are_host_scoped_secure_path_limited_and_expire() {
        let mut jar = CookieJar::default();
        let url = url::Url::parse("https://example.org/api/request").unwrap();
        jar.receive(&url, "private=1; Secure; Path=/api");
        assert_eq!(jar.header(&url), "private=1");
        assert!(jar.header(&url::Url::parse("http://example.org/api/request").unwrap()).is_empty());
        assert!(jar.header(&url::Url::parse("https://sub.example.org/api/request").unwrap()).is_empty());
        assert!(jar.header(&url::Url::parse("https://example.org/apix").unwrap()).is_empty());
        jar.receive(&url, "private=removed; Max-Age=0; Path=/api");
        assert!(jar.header(&url).is_empty());
        jar.receive(&url, "expired=1; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=/");
        assert!(jar.header(&url).is_empty());
        jar.receive(&url, "invalid=1; Domain=org; Path=/");
        assert!(jar.header(&url).is_empty());
    }
}
