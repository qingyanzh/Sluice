//! Script hooks run before static header/body rewrites; untouched bodies keep streaming.
use super::*;
use crate::script::{http::*, ScriptConfig, ScriptExecutor, ScriptRun};
use serde_json::{json, Value};

async fn bounded(mut body: Body, max: usize) -> Result<(Option<Vec<u8>>, Body)> {
    let mut frames = Vec::new();
    let mut bytes = Vec::new();
    while let Some(frame) = body.frame().await {
        let frame = frame?;
        if let Some(data) = frame.data_ref() {
            bytes.extend_from_slice(data);
        }
        frames.push(Ok::<_, hyper::Error>(frame));
        if bytes.len() > max {
            let stream = futures_util::StreamExt::chain(futures_util::stream::iter(frames), http_body_util::BodyStream::new(body));
            return Ok((None, http_body_util::StreamBody::new(stream).boxed()));
        }
    }
    // The original frames are replayed, trailers included (a gRPC response's `grpc-status`):
    // a script that leaves the body alone must not change what the client receives.
    Ok((Some(bytes), http_body_util::StreamBody::new(futures_util::stream::iter(frames)).boxed()))
}
#[derive(Debug)]
pub(super) struct ScriptAbort {
    pub run: ScriptRun,
    pub reason: String,
}
impl std::fmt::Display for ScriptAbort {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.run.name, self.reason)
    }
}
impl std::error::Error for ScriptAbort {}
fn abort(router: &Router, script: &ScriptConfig, reason: &str, mut run: ScriptRun) -> anyhow::Error {
    run.name = script.name.clone();
    run.kind = script.kind.clone();
    run.time_ms = crate::live::now_ms();
    run.outcome = "aborted".into();
    run.error = Some(reason.into());
    router.scripts.record(&run);
    anyhow!(ScriptAbort { run, reason: reason.into() })
}
fn failed(run: &mut ScriptRun, error: impl std::fmt::Display) {
    run.outcome = "error".into();
    run.error = Some(error.to_string());
}
fn clean_body_headers(headers: &mut HeaderMap) {
    headers.remove(header::CONTENT_LENGTH);
    headers.remove(header::TRANSFER_ENCODING);
    headers.remove(header::CONTENT_ENCODING);
}
fn validate_url(value: &str) -> Result<()> {
    let url = url::Url::parse(value)?;
    if !matches!(url.scheme(), "http" | "https") || url.host_str().is_none() || !url.username().is_empty() || url.password().is_some() {
        bail!("script URL must be HTTP(S) without credentials");
    }
    Ok(())
}
fn response_patch(
    value: &Value,
    script: &ScriptConfig,
    original_status: StatusCode,
    original_headers: &HeaderMap,
) -> Result<(StatusCode, HeaderMap, Option<Vec<u8>>)> {
    anyhow::ensure!(value.is_object(), "script response must be an object");
    let status = if let Some(status) = value.get("status") {
        let code = status
            .as_u64()
            .or_else(|| status.as_str().and_then(|s| s.split_whitespace().find_map(|p| p.parse::<u64>().ok())))
            .ok_or_else(|| anyhow!("invalid script status"))?;
        StatusCode::from_u16(u16::try_from(code)?)?
    } else {
        original_status
    };
    let mut headers = value.get("headers").map(patched_headers).transpose()?.unwrap_or_else(|| original_headers.clone());
    let bytes = value.get("body").map(|b| patched_body(b, script.max_size)).transpose()?;
    if bytes.is_some() {
        clean_body_headers(&mut headers);
    }
    Ok((status, headers, bytes))
}
pub(super) async fn request(
    router: &Arc<Router>,
    req: Request<Body>,
    url: &mut String,
    internal: bool,
) -> Result<(Request<Body>, Option<Response<Body>>, Vec<ScriptRun>)> {
    if internal {
        return Ok((req, None, vec![]));
    }
    let Some(script) = router.scripts.first_http("http-request", url) else {
        return Ok((req, None, vec![]));
    };
    let (mut parts, mut body) = req.into_parts();
    let mut request = json!({"url":url,"method":parts.method.as_str(),"headers":headers_value(&parts.headers,script.full_header_mode),"id":format!("{:016x}",rand::random::<u64>())});
    if script.requires_body {
        let (bytes, restored) = bounded(body, script.max_size).await?;
        body = restored;
        let bytes = bytes.ok_or_else(|| abort(router, script, "request exceeds script max-size", Default::default()))?;
        request["body"] = body_value(&bytes, script);
    }
    let mut output = router.scripts.execute(script, json!({"$request":request})).await;
    let v = &output.value;
    if v["abort"].as_bool() == Some(true) {
        return Err(abort(router, script, "request aborted by script", output.run));
    }
    let patch = (|| -> Result<_> {
        anyhow::ensure!(v.is_object(), "script result must be an object");
        let new_url = v.get("url").map(|v| v.as_str().ok_or_else(|| anyhow!("script URL must be text"))).transpose()?;
        if let Some(url) = new_url {
            validate_url(url)?;
        }
        let mut headers = v.get("headers").map(patched_headers).transpose()?.unwrap_or_else(|| parts.headers.clone());
        let bytes = if script.requires_body { v.get("body").map(|b| patched_body(b, script.max_size)).transpose()? } else { None };
        if bytes.is_some() {
            clean_body_headers(&mut headers);
        }
        let mock = v.get("response").map(|r| response_patch(r, script, StatusCode::OK, &HeaderMap::new())).transpose()?;
        Ok((new_url.map(String::from), headers, bytes, mock))
    })();
    let mut mock_response = None;
    match patch {
        Ok((new_url, headers, bytes, mock)) => {
            if let Some(new_url) = new_url {
                *url = new_url;
            }
            parts.headers = headers;
            if let Some(bytes) = bytes {
                body = full(bytes);
            }
            if let Some((status, headers, bytes)) = mock {
                let mut response = Response::new(full(bytes.unwrap_or_default()));
                *response.status_mut() = status;
                *response.headers_mut() = headers;
                mock_response = Some(response);
            }
        }
        Err(e) => failed(&mut output.run, e),
    }
    router.scripts.record(&output.run);
    Ok((Request::from_parts(parts, body), mock_response, vec![output.run]))
}
pub(super) fn needs_response_body(router: &Router, url: &str) -> bool {
    router.scripts.first_http("http-response", url).is_some_and(|s| s.requires_body)
}
pub(super) async fn response(
    router: &Arc<Router>,
    resp: Response<Body>,
    url: &str,
    request: Value,
    internal: bool,
) -> Result<(Response<Body>, Option<ScriptRun>)> {
    if internal {
        return Ok((resp, None));
    }
    let Some(script) = router.scripts.first_http("http-response", url) else {
        return Ok((resp, None));
    };
    let (mut parts, mut body) = resp.into_parts();
    let mut response = json!({"status":parts.status.as_u16(),"headers":headers_value(&parts.headers,script.full_header_mode)});
    if script.requires_body {
        let (bytes, restored) = bounded(body, script.max_size).await?;
        body = restored;
        let decoded = bytes
            .ok_or_else(|| anyhow!("response exceeds script max-size"))
            .and_then(|b| decoded_body(&b, parts.headers.get(header::CONTENT_ENCODING).and_then(|h| h.to_str().ok()), script.max_size));
        match decoded {
            Ok(bytes) => response["body"] = body_value(&bytes, script),
            Err(e) => {
                return Ok((
                    Response::from_parts(parts, body),
                    Some(ScriptRun {
                        name: script.name.clone(),
                        kind: script.kind.clone(),
                        time_ms: crate::live::now_ms(),
                        outcome: "skipped".into(),
                        notes: vec![e.to_string()],
                        ..Default::default()
                    }),
                ))
            }
        }
    }
    let mut output = router.scripts.execute(script, json!({"$request":request,"$response":response})).await;
    if output.value["abort"].as_bool() == Some(true) {
        return Err(abort(router, script, "response aborted by script", output.run));
    }
    let mut v = output.value.clone();
    if !script.requires_body {
        v.as_object_mut().map(|o| o.remove("body"));
    }
    match response_patch(&v, script, parts.status, &parts.headers) {
        Ok((status, headers, bytes)) => {
            parts.status = status;
            parts.headers = headers;
            if let Some(bytes) = bytes {
                body = full(bytes);
            }
        }
        Err(e) => failed(&mut output.run, e),
    }
    router.scripts.record(&output.run);
    Ok((Response::from_parts(parts, body), Some(output.run)))
}

#[cfg(test)]
mod tests {
    use super::*;
    fn router(request: &str, response: &str, options: &str) -> Arc<Router> {
        let mut cfg=crate::config::Config::parse(&format!("[Script]\nreq=type=http-request,script-path=req.js,pattern=example,timeout=0.1,{options}\nres=type=http-response,script-path=res.js,pattern=example,timeout=0.1,{options}\n[Rule]\nFINAL,DIRECT\n")).unwrap();
        cfg.scripts[0].source = Some(request.into());
        cfg.scripts[1].source = Some(response.into());
        let router = Arc::new(Router::new(&cfg).unwrap());
        router.scripts.bind(&router);
        router
    }
    #[tokio::test]
    async fn script_http_patches_url_headers_body_and_mock_response_atomically() {
        let router = router(
            "$done({url:'https://example.org/new',headers:{'X-List':['a','b']},body:new Uint8Array([0,255])});",
            "$done();",
            "requires-body=true,binary-body-mode=true,full-header-mode=true",
        );
        let mut url = "https://example.com/old".to_string();
        let req = Request::post(&url).header("Old", "value").body(full(b"input".to_vec())).unwrap();
        let (req, mock, runs) = request(&router, req, &mut url, false).await.unwrap();
        assert_eq!(url, "https://example.org/new");
        assert!(mock.is_none());
        assert_eq!(req.headers().get_all("x-list").iter().count(), 2);
        assert!(!req.headers().contains_key("old"));
        assert_eq!(req.into_body().collect().await.unwrap().to_bytes(), [0, 255][..]);
        assert_eq!(runs[0].outcome, "done");
        let router = tests::router("$done({response:{status:201,headers:{X:'yes'},body:'mock'}});", "$done();", "requires-body=true");
        let (_, mock, _) = request(&router, Request::new(full(vec![])), &mut url, false).await.unwrap();
        let mock = mock.unwrap();
        assert_eq!(mock.status(), 201);
        assert_eq!(mock.into_body().collect().await.unwrap().to_bytes(), "mock");
        let router = tests::router("$done({url:'file:///tmp/a',headers:{New:'value'}});", "$done();", "requires-body=false");
        let (req, _, runs) = request(&router, Request::builder().header("Old", "value").body(full(vec![])).unwrap(), &mut url, false).await.unwrap();
        assert_eq!(req.headers()["Old"], "value");
        assert!(runs[0].error.is_some());
    }
    #[tokio::test]
    async fn script_http_gzip_response_and_oversize_passthrough() {
        use std::io::Write;
        let router = router("$done();", "$done({status:202,body:$response.body.replace('before','after')});", "requires-body=true,max-size=100");
        let mut zip = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
        zip.write_all(b"before").unwrap();
        let zipped = zip.finish().unwrap();
        let resp = Response::builder().header("Content-Encoding", "gzip").body(full(zipped)).unwrap();
        let (resp, run) = response(&router, resp, "https://example.com", json!({}), false).await.unwrap();
        assert_eq!(resp.status(), 202);
        assert!(!resp.headers().contains_key("Content-Encoding"));
        assert_eq!(resp.into_body().collect().await.unwrap().to_bytes(), "after");
        assert_eq!(run.unwrap().outcome, "done");
        let bytes = vec![b'x'; 101];
        let resp = Response::new(full(bytes.clone()));
        let (resp, run) = response(&router, resp, "https://example.com", json!({}), false).await.unwrap();
        assert_eq!(resp.into_body().collect().await.unwrap().to_bytes(), bytes);
        assert_eq!(run.unwrap().outcome, "skipped");
        assert!(request(&router, Request::new(full(vec![0; 101])), &mut "https://example.com".into(), false).await.is_err());
    }
    #[tokio::test]
    async fn script_http_abort_and_internal_bypass() {
        let router = router("$done({abort:true});", "$done({abort:true});", "requires-body=false");
        assert!(request(&router, Request::new(full(vec![])), &mut "https://example.com".into(), false).await.is_err());
        assert!(response(&router, Response::new(full(vec![])), "https://example.com", json!({}), false).await.is_err());
        let (_, _, runs) = request(&router, Request::new(full(vec![])), &mut "https://example.com".into(), true).await.unwrap();
        assert!(runs.is_empty());
        assert!(response(&router, Response::new(full(vec![])), "https://example.com", json!({}), true).await.unwrap().1.is_none());
    }
}

#[cfg(test)]
mod integration_tests {
    use super::*;
    #[tokio::test]
    async fn script_http_order_reroutes_url_and_rewrites_gzip_through_a_memory_origin() {
        let mut cfg=crate::config::Config::parse("[Script]\nreq=type=http-request,script-path=req.js,pattern=example,requires-body=true\nres=type=http-response,script-path=res.js,pattern=example,requires-body=true\n[URL Rewrite]\n^http://example\\.com/before http://example.com/rewritten header\n[Header Rewrite]\nhttp-request ^http://example\\.com/ header-add X-Order static\nhttp-response ^http://example\\.com/ header-add X-Order static\n[Body Rewrite]\nhttp-request ^http://example\\.com/ script static\nhttp-response ^http://example\\.com/ script static\n[Rule]\nFINAL,DIRECT\n").unwrap();
        cfg.scripts[0].source=Some("if(!$request.url.endsWith('/rewritten'))throw Error('URL order');$done({url:$request.url.replace('/rewritten','/script'),headers:{'X-Order':'script'},body:'script'});".into());
        cfg.scripts[1].source = Some("$done({headers:{'X-Order':'script'},body:$response.body.replace('before','script')});".into());
        let router = Arc::new(Router::new(&cfg).unwrap());
        let (client, server) = tokio::io::duplex(16384);
        let peer = tokio::spawn(async move {
            let service = hyper::service::service_fn(|request: Request<Incoming>| async move {
                assert_eq!(request.uri().path(), "/script");
                assert_eq!(request.headers().get_all("X-Order").iter().count(), 2);
                assert!(!request.headers().contains_key(header::ACCEPT_ENCODING));
                assert_eq!(request.into_body().collect().await.unwrap().to_bytes(), "static");
                use std::io::Write;
                let mut zip = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
                zip.write_all(b"before").unwrap();
                Ok::<_, std::convert::Infallible>(Response::builder().header(header::CONTENT_ENCODING, "gzip").body(full(zip.finish().unwrap())).unwrap())
            });
            let _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(server), service).await;
        });
        let (sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(client)).await.unwrap();
        let driver = tokio::spawn(connection);
        let session = Session::new(router, ConnInfo::new(Proto::Http, None, None, 0), "http", Target::new("example.com", 80));
        session.pool.lock().insert("DIRECT|http|example.com:80|any".into(), vec![Sender::H1(sender)]);
        let req = Request::post("http://example.com/before").header(header::ACCEPT_ENCODING, "gzip").body(full(b"input".to_vec())).unwrap();
        let response = session.forward(req).await.unwrap();
        assert_eq!(response.headers().get_all("X-Order").iter().count(), 2);
        assert!(!response.headers().contains_key(header::CONTENT_ENCODING));
        assert_eq!(response.into_body().collect().await.unwrap().to_bytes(), "static");
        let record = crate::conns::recent().into_iter().find(|r| r.url.as_deref() == Some("http://example.com/script")).unwrap();
        let exchange = crate::conns::http(record.id).unwrap();
        assert_eq!(exchange.scripts.len(), 2);
        assert_eq!(exchange.request_body.snapshot().bytes, b"static");
        assert_eq!(exchange.response_body.snapshot().bytes, b"static");
        drop(session);
        driver.abort();
        peer.await.unwrap();
    }
    #[tokio::test]
    async fn script_abort_closes_the_http_service_and_keeps_its_execution_record() {
        let mut cfg = crate::config::Config::parse("[Script]\na=type=http-request,script-path=a.js,pattern=example\n[Rule]\nFINAL,DIRECT\n").unwrap();
        cfg.scripts[0].source = Some("$done({abort:true});".into());
        let router = Arc::new(Router::new(&cfg).unwrap());
        let session = Arc::new(Session::new(router, ConnInfo::default(), "http", Target::new("abort.example", 80)));
        let (client, server) = tokio::io::duplex(16384);
        let service = tokio::spawn(super::super::serve_http(TokioIo::new(server), session, false));
        let (mut sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(client)).await.unwrap();
        let driver = tokio::spawn(connection);
        let req = Request::get("http://abort.example/request").body(full(vec![])).unwrap();
        assert!(sender.send_request(req).await.is_err());
        assert!(service.await.unwrap().is_err());
        driver.abort();
        let record = crate::conns::recent().into_iter().find(|r| r.url.as_deref() == Some("http://abort.example/request")).unwrap();
        let exchange = crate::conns::http(record.id).unwrap();
        assert_eq!(exchange.scripts[0].outcome, "aborted");
    }
}
