//! `POST /v1/rewrite/test`: what the rewrites make of a request, told by the functions that handle
//! a real one. Nothing is sent, recorded or run: a script that would take part is only named.

use super::session::{local_file, rejected};
use super::*;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

/// The part of a local answer that is sent back to be read.
const SHOWN: usize = 4096;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Sample {
    url: String,
    #[serde(default)]
    method: Option<String>,
    #[serde(default)]
    headers: Vec<(String, String)>,
    #[serde(default)]
    body: String,
    /// What the server would answer with, to see the response's body rewrites at work.
    #[serde(default)]
    response_body: Option<String>,
}

/// One entry that matched, in the order they are asked.
#[derive(Serialize)]
struct Step<'a> {
    section: &'static str,
    entry: &'a str,
    /// False when an entry before it had already decided.
    used: bool,
    /// Whether it changed anything here; `null` when only the real response can tell.
    changed: Option<bool>,
}

fn pairs(headers: &HeaderMap) -> Vec<(String, String)> {
    headers.iter().map(|(k, v)| (k.to_string(), String::from_utf8_lossy(v.as_bytes()).into_owned())).collect()
}

/// Of several matches the first is used and the rest are listed as passed over.
fn first_of<'a>(steps: &mut Vec<Step<'a>>, section: &'static str, entries: impl Iterator<Item = &'a str>) {
    steps.extend(entries.enumerate().map(|(i, entry)| Step { section, entry, used: i == 0, changed: (i == 0).then_some(true) }));
}

fn header_steps<'a>(steps: &mut Vec<Step<'a>>, rewrites: &'a Rewrites, response: bool, url: &'a str, headers: &mut HeaderMap) {
    for r in rewrites.header_matches(response, url) {
        let before = headers.clone();
        r.op.apply(headers);
        steps.push(Step { section: "Header Rewrite", entry: &r.entry.line, used: true, changed: Some(*headers != before) });
    }
}

fn body_steps<'a>(steps: &mut Vec<Step<'a>>, rewrites: &'a Rewrites, response: bool, url: &'a str, mut body: String) -> String {
    for r in rewrites.body_matches(response, url) {
        let next = r.apply(body.clone());
        steps.push(Step { section: "Body Rewrite", entry: &r.entry.line, used: true, changed: Some(next != body) });
        body = next;
    }
    body
}

/// An answer given on this Mac: a redirect, a rejection or a local file.
fn answer(kind: &str, response: &Response<Body>, body: &[u8], file: Option<&Path>) -> Value {
    let shown = body.len().min(SHOWN);
    json!({
        "kind": kind,
        "status": response.status().as_u16(),
        "headers": pairs(response.headers()),
        "size": body.len(),
        "text": (!body.contains(&0)).then(|| String::from_utf8_lossy(&body[..shown])),
        "truncated": shown < body.len(),
        "file": file.map(|f| f.to_string_lossy()),
    })
}

pub fn preview(router: &Router, sample: Sample) -> Result<Value> {
    // As the engine builds a request's URL: no default port, a path always, no fragment.
    let mut asked = url::Url::parse(sample.url.trim()).context("bad URL")?;
    asked.set_fragment(None);
    let https = asked.scheme() == "https";
    let (Some(host), true) = (asked.host_str(), https || asked.scheme() == "http") else { bail!("an http or https URL is needed") };
    let port = asked.port_or_known_default().unwrap_or(443);
    let read = !https || router.mitm().is_some_and(|m| m.matches(host.trim_matches(['[', ']']), port));
    let method = sample.method.unwrap_or_else(|| "GET".into()).to_ascii_uppercase();
    http::Method::from_bytes(method.as_bytes()).context("bad method")?;
    let mut headers = HeaderMap::new();
    for (name, value) in &sample.headers {
        headers.append(http::HeaderName::from_bytes(name.as_bytes()).context("bad header name")?, HeaderValue::from_str(value).context("bad header value")?);
    }

    let rewrites = router.rewrites();
    let head = method == "HEAD";
    let asked = asked.to_string();
    let mut steps = Vec::new();
    first_of(&mut steps, "URL Rewrite", rewrites.url_matches(&asked).map(|r| r.entry.line.as_str()));
    let done = |url: &str, steps: Vec<Step>, answer: Value| json!({"asked": asked, "read": read, "url": url, "steps": steps, "answer": answer});
    let url = match rewrites.rewrite_url(&asked) {
        UrlOutcome::Pass => asked.clone(),
        UrlOutcome::Rewritten(to) => to,
        UrlOutcome::Redirect(code, to) => {
            let response = super::session::simple(StatusCode::from_u16(code)?, Some(&to));
            return Ok(done(&asked, steps, answer("redirect", &response, b"", None)));
        }
        UrlOutcome::Reject(how) => return Ok(done(&asked, steps, answer("reject", &rejected(how, head)?, how.response().2, None))),
    };
    first_of(&mut steps, "Map Local", rewrites.local_matches(&url).map(|map| map.entry.line.as_str()));
    if let Some(map) = rewrites.local_matches(&url).next() {
        header_steps(&mut steps, rewrites, true, &url, &mut map.headers.clone());
        return Ok(done(&url, steps, answer("local", &local_file(map, rewrites, &url, head), &map.body, map.file.as_deref())));
    }
    let script = |kind| router.scripts.first_http(kind, &url).map(|s| Step { section: "Script", entry: &s.name, used: true, changed: None });
    steps.extend(script("http-request"));
    header_steps(&mut steps, rewrites, false, &url, &mut headers);
    let body = body_steps(&mut steps, rewrites, false, &url, sample.body);
    steps.extend(script("http-response"));
    // The server's headers are not known here, only which entries will see them.
    steps.extend(rewrites.header_matches(true, &url).map(|r| Step { section: "Header Rewrite", entry: &r.entry.line, used: true, changed: None }));
    let response_body = match sample.response_body {
        Some(text) => Some(body_steps(&mut steps, rewrites, true, &url, text)),
        None => {
            steps.extend(rewrites.body_matches(true, &url).map(|r| Step { section: "Body Rewrite", entry: &r.entry.line, used: true, changed: None }));
            None
        }
    };
    let mut result = done(&url, steps, Value::Null);
    result["request"] = json!({"method": method, "headers": pairs(&headers), "body": body});
    result["response_body"] = json!(response_body);
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    const CONFIG: &str = "[URL Rewrite]\n^https?://old\\.example/(.*) http://new.example/$1 header\n^http://old\\.example/a _ reject\n^http://gone\\.example/ _ reject-dict\n^http://moved\\.example/ http://to.example/ 302\nenabled=false ^http://plain\\.example/ _ reject\n\
        [Map Local]\n^http://new\\.example/file data-type=text, data=\"hi\", status-code=201\n\
        [Header Rewrite]\nhttp-request ^http://(new|plain)\\.example/ header-replace User-Agent Sluice\nhttp-request ^http://plain\\.example/ header-replace X-Absent v\nhttp-response . header-add X-Added yes\n\
        [Body Rewrite]\nhttp-request plain in IN\nhttp-response plain a b\n\
        [Rule]\nFINAL,DIRECT\n";

    fn run(sample: Value) -> Value {
        let router = Router::new(&crate::config::Config::parse(CONFIG).unwrap()).unwrap();
        preview(&router, serde_json::from_value(sample).unwrap()).unwrap()
    }

    /// `<section>:<used><changed>` of every step.
    fn steps(result: &Value) -> Vec<String> {
        let sign = |v: &Value| v.as_bool().map_or("?", |b| if b { "+" } else { "-" }).to_string();
        result["steps"].as_array().unwrap().iter().map(|s| format!("{} {}{}", s["section"].as_str().unwrap(), sign(&s["used"]), sign(&s["changed"]))).collect()
    }

    #[test]
    fn the_first_url_entry_decides_and_a_local_file_sees_the_new_address() {
        let result = run(json!({"url": "HTTP://Old.example:80/file#part"}));
        assert_eq!((&result["asked"], &result["url"]), (&json!("http://old.example/file"), &json!("http://new.example/file")));
        assert_eq!(steps(&result), ["URL Rewrite ++", "Map Local ++", "Header Rewrite ++"]);
        assert_eq!((&result["answer"]["kind"], &result["answer"]["status"], &result["answer"]["text"]), (&json!("local"), &json!(201), &json!("hi")));
        assert!(result["answer"]["headers"].as_array().unwrap().contains(&json!(["x-added", "yes"])));
        // A later entry that matches is named, and said to be passed over.
        assert_eq!(steps(&run(json!({"url": "http://old.example/a"})))[..2], ["URL Rewrite ++", "URL Rewrite -?"]);
    }

    #[test]
    fn redirects_and_rejections_end_there() {
        let result = run(json!({"url": "http://gone.example"}));
        assert_eq!((&result["answer"]["kind"], &result["answer"]["text"], steps(&result).len()), (&json!("reject"), &json!("{}"), 1));
        let result = run(json!({"url": "http://moved.example/x"}));
        assert_eq!((&result["answer"]["status"], &result["answer"]["headers"]), (&json!(302), &json!([["location", "http://to.example/x"]])));
    }

    #[test]
    fn a_request_that_goes_on_shows_its_headers_and_bodies() {
        let mut sample = json!({"url": "http://plain.example/", "method": "post", "headers": [["User-Agent", "curl"]], "body": "in"});
        let result = run(sample.clone());
        assert_eq!(steps(&result), ["Header Rewrite ++", "Header Rewrite +-", "Body Rewrite ++", "Header Rewrite +?", "Body Rewrite +?"]);
        assert_eq!(result["request"], json!({"method": "POST", "headers": [["user-agent", "Sluice"]], "body": "IN"}));
        assert!(result["answer"].is_null() && result["response_body"].is_null() && result["read"] == true);
        sample["response_body"] = json!("a");
        assert_eq!(run(sample)["response_body"], "b");
        // Without decryption an HTTPS request is never seen.
        assert_eq!(run(json!({"url": "https://plain.example/"}))["read"], false);
    }

    #[test]
    fn a_bad_sample_is_refused() {
        let router = Router::new(&crate::config::Config::parse(CONFIG).unwrap()).unwrap();
        for sample in [
            json!({"url": "ftp://a/"}),
            json!({"url": "nothing"}),
            json!({"url": "http://a/", "headers": [["a b", "c"]]}),
            json!({"url": "http://a/", "method": "A B"}),
        ] {
            assert!(preview(&router, serde_json::from_value(sample.clone()).unwrap()).is_err(), "{sample}");
        }
    }
}
