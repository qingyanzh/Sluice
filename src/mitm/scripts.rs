//! Script hooks run before static header/body rewrites; untouched bodies keep streaming.
use super::session::bounded;
use super::*;
use crate::script::{http::*, ScriptConfig, ScriptExecutor, ScriptRun};
use serde_json::{json, Value};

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
fn abort(router: &Router, script: &ScriptConfig, url: &str, reason: &str, mut run: ScriptRun) -> anyhow::Error {
    run.trigger.get_or_insert_with(|| url.into());
    run.name = script.name.clone();
    run.kind = script.kind.clone();
    run.time_ms = crate::live::now_ms();
    run.outcome = "aborted".into();
    run.error = Some(reason.into());
    anyhow!(ScriptAbort { run: keep(router, run), reason: reason.into() })
}
/// Records what the run came to. A request's own details list its scripts without their console,
/// which the script's record has: a thousand requests are kept.
fn keep(router: &Router, run: ScriptRun) -> ScriptRun {
    router.scripts.record(&run);
    ScriptRun { console: Vec::new(), ..run }
}
pub(crate) const REQUEST_TOO_LARGE: &str = "request exceeds script max-size";
pub(crate) const RESPONSE_TOO_LARGE: &str = "response exceeds script max-size";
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
/// What a script sees as `$request` before the request is sent; `body` only with `requires-body`.
pub(crate) fn request_value(url: &str, method: &str, headers: &HeaderMap, body: Option<&[u8]>, script: &ScriptConfig) -> Value {
    let mut request = json!({"url":url,"method":method,"headers":headers_value(headers,script.full_header_mode),"id":format!("{:016x}",rand::random::<u64>())});
    if let Some(body) = body {
        request["body"] = body_value(body, script);
    }
    request
}
/// What a script sees as `$response`; `body` (decoded) only with `requires-body`.
pub(crate) fn response_value(status: StatusCode, headers: &HeaderMap, body: Option<&[u8]>, script: &ScriptConfig) -> Value {
    let mut response = json!({"status":status.as_u16(),"headers":headers_value(headers,script.full_header_mode)});
    if let Some(body) = body {
        response["body"] = body_value(body, script);
    }
    response
}
/// A response as a script leaves it: `None` for a body that stays as it came.
pub(crate) type ResponsePatch = (StatusCode, HeaderMap, Option<Vec<u8>>);
/// A request as a script leaves it, or the response it answers with itself (`mock`).
pub(crate) struct RequestPatch {
    pub url: Option<String>,
    pub headers: HeaderMap,
    pub body: Option<Vec<u8>>,
    pub mock: Option<ResponsePatch>,
}
pub(crate) fn request_patch(v: &Value, script: &ScriptConfig, original: &HeaderMap) -> Result<RequestPatch> {
    anyhow::ensure!(v.is_object(), "script result must be an object");
    let url = v.get("url").map(|v| v.as_str().ok_or_else(|| anyhow!("script URL must be text"))).transpose()?;
    if let Some(url) = url {
        validate_url(url)?;
    }
    let mut headers = v.get("headers").map(patched_headers).transpose()?.unwrap_or_else(|| original.clone());
    let body = if script.requires_body { v.get("body").map(|b| patched_body(b, script.max_size)).transpose()? } else { None };
    if body.is_some() {
        clean_body_headers(&mut headers);
    }
    let mock = v.get("response").map(|r| message_patch(r, true, script, StatusCode::OK, &HeaderMap::new())).transpose()?;
    Ok(RequestPatch { url: url.map(String::from), headers, body, mock })
}
pub(crate) fn response_patch(v: &Value, script: &ScriptConfig, status: StatusCode, headers: &HeaderMap) -> Result<ResponsePatch> {
    message_patch(v, script.requires_body, script, status, headers)
}
/// `body`: whether the script may set one (it was given one, or answers in the server's place).
fn message_patch(value: &Value, body: bool, script: &ScriptConfig, original_status: StatusCode, original_headers: &HeaderMap) -> Result<ResponsePatch> {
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
    let bytes = value.get("body").filter(|_| body).map(|b| patched_body(b, script.max_size)).transpose()?;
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
    let mut held = None;
    if script.requires_body {
        let (bytes, restored) = bounded(body, script.max_size).await?;
        body = restored;
        held = Some(bytes.ok_or_else(|| abort(router, script, url, REQUEST_TOO_LARGE, Default::default()))?);
    }
    let request = request_value(url, parts.method.as_str(), &parts.headers, held.as_deref(), script);
    let mut output = router.scripts.execute(script, json!({"$request":request})).await;
    if output.value["abort"].as_bool() == Some(true) {
        return Err(abort(router, script, url, "request aborted by script", output.run));
    }
    let patch = request_patch(&output.value, script, &parts.headers);
    let mut mock_response = None;
    match patch {
        Ok(patch) => {
            if let Some(new_url) = patch.url {
                *url = new_url;
            }
            parts.headers = patch.headers;
            if let Some(bytes) = patch.body {
                body = full(bytes);
            }
            if let Some((status, headers, bytes)) = patch.mock {
                let mut response = Response::new(full(bytes.unwrap_or_default()));
                *response.status_mut() = status;
                *response.headers_mut() = headers;
                mock_response = Some(response);
            }
        }
        Err(e) => failed(&mut output.run, e),
    }
    Ok((Request::from_parts(parts, body), mock_response, vec![keep(router, output.run)]))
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
    let mut held = None;
    if script.requires_body {
        let (bytes, restored) = bounded(body, script.max_size).await?;
        body = restored;
        let decoded = bytes
            .ok_or_else(|| anyhow!(RESPONSE_TOO_LARGE))
            .and_then(|b| decoded_body(&b, parts.headers.get(header::CONTENT_ENCODING).and_then(|h| h.to_str().ok()), script.max_size));
        match decoded {
            Ok(bytes) => held = Some(bytes),
            Err(e) => {
                let run = ScriptRun {
                    name: script.name.clone(),
                    kind: script.kind.clone(),
                    time_ms: crate::live::now_ms(),
                    outcome: "skipped".into(),
                    notes: vec![e.to_string()],
                    trigger: Some(url.into()),
                    ..Default::default()
                };
                return Ok((Response::from_parts(parts, body), Some(keep(router, run))));
            }
        }
    }
    let response = response_value(parts.status, &parts.headers, held.as_deref(), script);
    let mut output = router.scripts.execute(script, json!({"$request":request,"$response":response})).await;
    if output.value["abort"].as_bool() == Some(true) {
        return Err(abort(router, script, url, "response aborted by script", output.run));
    }
    match response_patch(&output.value, script, parts.status, &parts.headers) {
        Ok((status, headers, bytes)) => {
            parts.status = status;
            parts.headers = headers;
            if let Some(bytes) = bytes {
                body = full(bytes);
            }
        }
        Err(e) => failed(&mut output.run, e),
    }
    Ok((Response::from_parts(parts, body), Some(keep(router, output.run))))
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
    /// One record per run, saying what set it off, how it ended and what it wrote; the request's
    /// own details carry no console.
    #[tokio::test]
    async fn script_http_runs_are_recorded_once_with_their_request() {
        let router = router("console.log('one');$done({url:'file:///x'});", "$done();", "requires-body=true,max-size=3");
        let mut url = "https://example.com/a".to_string();
        let (_, _, runs) = request(&router, Request::new(full(vec![])), &mut url, false).await.unwrap();
        assert!(runs[0].console.is_empty());
        assert!(request(&router, Request::new(full(vec![0; 4])), &mut url, false).await.is_err());
        let kept = router.scripts.runs("req").unwrap();
        assert_eq!(kept.as_array().unwrap().len(), 2, "{kept}");
        assert_eq!((kept[0]["outcome"].as_str(), kept[0]["trigger"].as_str()), (Some("aborted"), Some("https://example.com/a")));
        assert_eq!((kept[1]["outcome"].as_str(), kept[1]["trigger"].as_str()), (Some("error"), Some("https://example.com/a")));
        assert_eq!(kept[1]["console"][0]["text"], "one");
        assert_ne!(kept[0]["id"], kept[1]["id"]);
        assert!(router.scripts.status()["scripts"][0]["history"][1].get("console").is_none());
        response(&router, Response::new(full(vec![0; 4])), &url, json!({}), false).await.unwrap();
        assert_eq!(router.scripts.runs("res").unwrap()[0]["outcome"], "skipped");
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
