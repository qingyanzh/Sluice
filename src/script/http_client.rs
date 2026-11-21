use std::{net::IpAddr, sync::Weak, time::Duration};
use anyhow::{anyhow, bail, ensure, Result};
use bytes::Bytes;
use http_body_util::{BodyExt, Full, Limited};
use hyper_util::rt::TokioIo;
use serde_json::{json, Value};
use crate::{router::Router, rule::{ConnInfo, Proto}, util::{BoxStream, Target}};

pub(crate) fn allowed_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => !ip.is_loopback() && !ip.is_link_local() && !ip.is_unspecified() && !ip.is_multicast() && !ip.is_broadcast(),
        IpAddr::V6(ip) => ip.to_ipv4_mapped().map(|v| allowed_ip(IpAddr::V4(v))).unwrap_or(!ip.is_loopback() && !ip.is_unicast_link_local() && !ip.is_unspecified() && !ip.is_multicast()),
    }
}
pub async fn request(router: Weak<Router>, method: &str, options: &str) -> Value {
    let result = super::INTERNAL.scope((), async {
        let options: Value = serde_json::from_str(options)?;
        let timeout = options["timeout"].as_f64().unwrap_or(5.0);
        ensure!(timeout.is_finite() && timeout > 0.0 && timeout <= 300.0, "invalid HTTP timeout");
        tokio::time::timeout(Duration::from_secs_f64(timeout), exchange(router, method, options)).await.map_err(|_| anyhow!("HTTP timeout"))?
    }).await;
    match result { Ok(v) => v, Err(e) => json!({"error":format!("{e:#}"),"response":null,"data":null}) }
}
async fn exchange(router: Weak<Router>, method: &str, options: Value) -> Result<Value> {
    ensure!(options.get("policy-descriptor").is_none(), "policy-descriptor is unsupported");
    let router = router.upgrade().ok_or_else(|| anyhow!("script router unavailable"))?;
    let mut url = url::Url::parse(options["url"].as_str().ok_or_else(|| anyhow!("HTTP URL missing"))?)?;
    let mut method = method.to_string();
    let mut body = match &options["body"] {
        Value::Null => Vec::new(), Value::String(s) => s.as_bytes().to_vec(), Value::Array(v) => v.iter().map(|v| v.as_u64().filter(|n| *n<=255).map(|v| v as u8).ok_or_else(|| anyhow!("invalid binary body"))).collect::<Result<_>>()?, _ => serde_json::to_vec(&options["body"])?
    };
    ensure!(body.len() <= 16*1024*1024, "HTTP body exceeds 16 MB");
    let mut headers = options["headers"].as_object().cloned().unwrap_or_default();
    let mut cookies = std::collections::HashMap::<String, String>::new();
    for hop in 0..=10 {
        ensure!(matches!(url.scheme(), "http" | "https") && url.username().is_empty() && url.password().is_none(), "only HTTP(S) URLs without credentials are allowed");
        let host = url.host_str().ok_or_else(|| anyhow!("HTTP URL has no host"))?.trim_matches(['[',']']);
        let port = url.port_or_known_default().ok_or_else(|| anyhow!("HTTP port missing"))?;
        ensure!(!router.script_ports.contains(&port), "script cannot access kernel listeners");
        // Resolve once, validate every answer, then dial the checked address. This also
        // prevents a second lookup (DNS rebinding) from reaching a local service.
        let addresses = crate::dns::bootstrap_with(router.dns(), crate::util::resolve(host, port)).await?;
        ensure!(!addresses.is_empty() && addresses.iter().all(|a| allowed_ip(a.ip())), "script target is loopback, link-local or reserved");
        let target = Target::new(&addresses[0].ip().to_string(), port);
        let mut ctx = ConnInfo::new(Proto::Http, None, None, 0).with_url(url.to_string()); ctx.internal = true; ctx.sniffed_domain = Some(host.into());
        let stream = if let Some(policy) = options["policy"].as_str() { router.connect(policy, &target).await? } else { router.dispatch_with(&target, &ctx).await? }.ok_or_else(|| anyhow!("HTTP request rejected by policy"))?;
        let stream: BoxStream = if url.scheme() == "https" {
            let (connector, name) = crate::trojan::tls_client_alpn(host, None, options["insecure"].as_bool().unwrap_or(false), &[b"http/1.1"])?;
            Box::new(connector.connect(name, stream).await?)
        } else {stream};
        let (mut sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(stream)).await?;
        let task = tokio::spawn(async move { let _ = connection.await; });
        // Abort the driver on every return/cancellation, including body-limit errors.
        struct Driver(tokio::task::JoinHandle<()>); impl Drop for Driver { fn drop(&mut self) { self.0.abort(); } }
        let _driver = Driver(task);
        let authority = &url[url::Position::BeforeHost..url::Position::AfterPort];
        let path = &url[url::Position::BeforePath..url::Position::AfterQuery];
        let mut request = http::Request::builder().method(method.as_str()).uri(if path.is_empty() {"/"} else {path}).header("Host", authority);
        for (key, value) in &headers { if let Some(value) = value.as_str() { if !matches!(key.to_ascii_lowercase().as_str(), "host" | "content-length" | "connection" | "transfer-encoding") { request = request.header(key, value); } } }
        if options["auto-cookie"].as_bool().unwrap_or(true) { if let Some(cookie) = cookies.get(host) { request = request.header("Cookie", cookie); } }
        let response = sender.send_request(request.body(Full::new(Bytes::from(body.clone())))?).await?;
        let status = response.status();
        let response_headers = response.headers().clone();
        if let Some(cookie) = response_headers.get("set-cookie").and_then(|v| v.to_str().ok()) { cookies.insert(host.into(), cookie.split(';').next().unwrap_or("").into()); }
        let bytes = Limited::new(response.into_body(), 16*1024*1024).collect().await.map_err(|e| anyhow!("HTTP body: {e}"))?.to_bytes();
        if options["auto-redirect"].as_bool().unwrap_or(true) && matches!(status.as_u16(),301|302|303|307|308) {
            if let Some(location) = response_headers.get("location").and_then(|v| v.to_str().ok()) {
                ensure!(hop<10, "too many HTTP redirects");
                let next = url.join(location)?;
                if next.origin()!=url.origin() { headers.retain(|k,_| !matches!(k.to_ascii_lowercase().as_str(),"authorization"|"cookie"|"proxy-authorization")); }
                if status.as_u16()==303 || matches!(status.as_u16(),301|302) && method=="POST" { method="GET".into(); body.clear(); }
                url=next; continue;
            }
        }
        let headers: serde_json::Map<String,Value> = response_headers.iter().map(|(k,v)| (k.to_string(),json!(v.to_str().unwrap_or("")))).collect();
        let binary = options["binary-mode"].as_bool().unwrap_or(false);
        return Ok(json!({"error":null,"response":{"status":status.as_u16(),"statusCode":status.as_u16(),"headers":headers},"binary":binary,"data":if binary {json!(bytes.to_vec())} else {json!(String::from_utf8_lossy(&bytes))}}));
    }
    bail!("too many HTTP redirects")
}
