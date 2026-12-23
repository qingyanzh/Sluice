//! `POST /v1/rewrite/test`: what the rewrites make of a request, told by the functions that handle
//! a real one. Nothing is sent or recorded, and a script that would take part is only named; a jq
//! filter does run, since it reaches nothing but the body it is given.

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
    /// An entry that is not in the profile yet, tried as though it were.
    #[serde(default)]
    draft: Option<Draft>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Draft {
    section: String,
    entry: String,
    /// The entry it takes the place of; without one, or when that is not in use, it goes last.
    #[serde(default)]
    replaces: Option<String>,
}

/// Puts `entry` where a draft goes, switched on.
fn put<T>(entries: &mut Vec<T>, entry: T, replaces: Option<&str>, line: impl Fn(&T) -> &str) {
    match entries.iter().position(|e| Some(line(e)) == replaces) {
        Some(at) => entries[at] = entry,
        None => entries.push(entry),
    }
}

impl Draft {
    async fn place(&self, rewrites: &mut Rewrites, base: &Path) -> Result<()> {
        let (line, replaces) = (self.entry.trim(), self.replaces.as_deref().map(str::trim));
        match self.section.as_str() {
            "URL Rewrite" => put(&mut rewrites.url, crate::rewrite::UrlRewrite::parse(line)?, replaces, |r| &r.entry.line),
            "Header Rewrite" => put(&mut rewrites.header, crate::rewrite::HeaderRewrite::parse(line)?, replaces, |r| &r.entry.line),
            "Body Rewrite" => put(&mut rewrites.body, crate::rewrite::BodyRewrite::parse(line)?, replaces, |r| &r.entry.line),
            "Map Local" => {
                let mut map = crate::map_local::MapLocal::parse(line)?;
                // A test sends nothing: a file that would be downloaded answers empty here.
                if !map.is_remote() {
                    map.load(base).await?;
                }
                put(&mut rewrites.local, map, replaces, |m| &m.entry.line);
            }
            other => bail!("[{other}] has no rewrites"),
        }
        Ok(())
    }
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
    /// Why it was skipped.
    #[serde(skip_serializing_if = "Option::is_none")]
    note: Option<String>,
}

impl<'a> Step<'a> {
    fn new(section: &'static str, entry: &'a str, changed: Option<bool>) -> Self {
        Step { section, entry, used: true, changed, note: None }
    }
}

fn pairs(headers: &HeaderMap) -> Vec<(String, String)> {
    headers.iter().map(|(k, v)| (k.to_string(), String::from_utf8_lossy(v.as_bytes()).into_owned())).collect()
}

/// Of several matches the first is used and the rest are listed as passed over.
fn first_of<'a>(steps: &mut Vec<Step<'a>>, section: &'static str, entries: impl Iterator<Item = &'a str>) {
    steps.extend(entries.enumerate().map(|(i, entry)| Step { used: i == 0, ..Step::new(section, entry, (i == 0).then_some(true)) }));
}

fn header_steps<'a>(steps: &mut Vec<Step<'a>>, rewrites: &'a Rewrites, response: bool, url: &'a str, headers: &mut HeaderMap) {
    for r in rewrites.header_matches(response, url) {
        let before = headers.clone();
        r.op.apply(headers);
        steps.push(Step::new("Header Rewrite", &r.entry.line, Some(*headers != before)));
    }
}

async fn body_steps<'a>(steps: &mut Vec<Step<'a>>, router: &Router, rewrites: &'a Rewrites, response: bool, url: &str, mut body: String) -> String {
    for r in rewrites.body_matches(response, url) {
        let (next, note) = match r.apply(&router.scripts, &body).await {
            Ok(next) => (next, None),
            Err(error) => (body.clone(), Some(format!("{error:#}"))),
        };
        steps.push(Step { note, ..Step::new("Body Rewrite", &r.entry.line, Some(next != body)) });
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

/// `base` is the profile's folder, which a draft's file is relative to.
pub async fn preview(router: &Router, sample: Sample, base: &Path) -> Result<Value> {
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

    let mut drafted;
    let rewrites: &Rewrites = match &sample.draft {
        None => router.rewrites(),
        Some(draft) => {
            drafted = Rewrites::clone(router.rewrites());
            draft.place(&mut drafted, base).await?;
            &drafted
        }
    };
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
    let script = |kind| router.scripts.first_http(kind, &url).map(|s| Step::new("Script", &s.name, None));
    steps.extend(script("http-request"));
    header_steps(&mut steps, rewrites, false, &url, &mut headers);
    let body = body_steps(&mut steps, router, rewrites, false, &url, sample.body).await;
    steps.extend(script("http-response"));
    // The server's headers are not known here, only which entries will see them.
    steps.extend(rewrites.header_matches(true, &url).map(|r| Step::new("Header Rewrite", &r.entry.line, None)));
    let response_body = match sample.response_body {
        Some(text) => Some(body_steps(&mut steps, router, rewrites, true, &url, text).await),
        None => {
            steps.extend(rewrites.body_matches(true, &url).map(|r| Step::new("Body Rewrite", &r.entry.line, None)));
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

    async fn run(sample: Value) -> Value {
        let router = Router::new(&crate::config::Config::parse(CONFIG).unwrap()).unwrap();
        preview(&router, serde_json::from_value(sample).unwrap(), Path::new("/nowhere")).await.unwrap()
    }

    /// `<section>:<used><changed>` of every step.
    fn steps(result: &Value) -> Vec<String> {
        let sign = |v: &Value| v.as_bool().map_or("?", |b| if b { "+" } else { "-" }).to_string();
        result["steps"].as_array().unwrap().iter().map(|s| format!("{} {}{}", s["section"].as_str().unwrap(), sign(&s["used"]), sign(&s["changed"]))).collect()
    }

    #[tokio::test]
    async fn the_first_url_entry_decides_and_a_local_file_sees_the_new_address() {
        let result = run(json!({"url": "HTTP://Old.example:80/file#part"})).await;
        assert_eq!((&result["asked"], &result["url"]), (&json!("http://old.example/file"), &json!("http://new.example/file")));
        assert_eq!(steps(&result), ["URL Rewrite ++", "Map Local ++", "Header Rewrite ++"]);
        assert_eq!((&result["answer"]["kind"], &result["answer"]["status"], &result["answer"]["text"]), (&json!("local"), &json!(201), &json!("hi")));
        assert!(result["answer"]["headers"].as_array().unwrap().contains(&json!(["x-added", "yes"])));
        // A later entry that matches is named, and said to be passed over.
        assert_eq!(steps(&run(json!({"url": "http://old.example/a"})).await)[..2], ["URL Rewrite ++", "URL Rewrite -?"]);
    }

    #[tokio::test]
    async fn redirects_and_rejections_end_there() {
        let result = run(json!({"url": "http://gone.example"})).await;
        assert_eq!((&result["answer"]["kind"], &result["answer"]["text"], steps(&result).len()), (&json!("reject"), &json!("{}"), 1));
        let result = run(json!({"url": "http://moved.example/x"})).await;
        assert_eq!((&result["answer"]["status"], &result["answer"]["headers"]), (&json!(302), &json!([["location", "http://to.example/x"]])));
    }

    #[tokio::test]
    async fn a_request_that_goes_on_shows_its_headers_and_bodies() {
        let mut sample = json!({"url": "http://plain.example/", "method": "post", "headers": [["User-Agent", "curl"]], "body": "in"});
        let result = run(sample.clone()).await;
        assert_eq!(steps(&result), ["Header Rewrite ++", "Header Rewrite +-", "Body Rewrite ++", "Header Rewrite +?", "Body Rewrite +?"]);
        assert_eq!(result["request"], json!({"method": "POST", "headers": [["user-agent", "Sluice"]], "body": "IN"}));
        assert!(result["answer"].is_null() && result["response_body"].is_null() && result["read"] == true);
        sample["response_body"] = json!("a");
        assert_eq!(run(sample).await["response_body"], "b");
        // Without decryption an HTTPS request is never seen.
        assert_eq!(run(json!({"url": "https://plain.example/"})).await["read"], false);
    }

    #[tokio::test]
    async fn a_bad_sample_is_refused() {
        let router = Router::new(&crate::config::Config::parse(CONFIG).unwrap()).unwrap();
        for sample in [
            json!({"url": "ftp://a/"}),
            json!({"url": "nothing"}),
            json!({"url": "http://a/", "headers": [["a b", "c"]]}),
            json!({"url": "http://a/", "method": "A B"}),
        ] {
            assert!(preview(&router, serde_json::from_value(sample.clone()).unwrap(), Path::new("/nowhere")).await.is_err(), "{sample}");
        }
    }

    #[tokio::test]
    async fn a_draft_is_tried_in_its_place_and_leaves_the_profile_alone() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-draft-{}", rand::random::<u64>())));
        std::fs::create_dir(&dir).unwrap();
        std::fs::write(dir.join("a.json"), "{}").unwrap();
        let router = Router::new(&crate::config::Config::parse(CONFIG).unwrap()).unwrap();
        let ask = |url: &str, draft: Value| preview(&router, serde_json::from_value(json!({"url": url, "draft": draft})).unwrap(), &dir);
        let moved = r"^http://moved\.example/ http://to.example/ 302";
        let result =
            ask("http://moved.example/", json!({"section": "URL Rewrite", "entry": r"^http://moved\.example/ _ reject", "replaces": moved})).await.unwrap();
        assert_eq!((&result["answer"]["kind"], steps(&result).len()), (&json!("reject"), 1));
        // Last, so the entry already there still decides.
        let result = ask("http://moved.example/", json!({"section": "URL Rewrite", "entry": r"^http://moved\.example/ _ reject"})).await.unwrap();
        assert_eq!((&result["answer"]["kind"], steps(&result).len()), (&json!("redirect"), 2));
        let result = ask("http://plain.example/", json!({"section": "Map Local", "entry": "plain data=\"a.json\" status-code=202"})).await.unwrap();
        assert_eq!((&result["answer"]["text"], &result["answer"]["status"]), (&json!("{}"), &json!(202)));
        let result =
            ask("http://plain.example/", json!({"section": "Map Local", "entry": "plain data=\"http://127.0.0.1:9/a\" status-code=200"})).await.unwrap();
        assert_eq!(result["answer"]["size"], 0);
        for (section, entry) in [("Map Local", "plain data=\"gone\" status-code=200"), ("URL Rewrite", "( _ reject"), ("Rule", "FINAL,DIRECT")] {
            assert!(ask("http://plain.example/", json!({"section": section, "entry": entry})).await.is_err(), "{entry}");
        }
        assert_eq!(router.rewrites().url.len(), 4);
    }

    #[tokio::test]
    async fn a_skipped_filter_says_why() {
        let result =
            run(json!({"url": "http://a.example/", "response_body": "{}", "draft": {"section": "Body Rewrite", "entry": "http-response-jq . 'del(.a)'"}}))
                .await;
        let step = result["steps"].as_array().unwrap().last().unwrap();
        assert!(step["changed"] == false && step["note"].as_str().unwrap().contains("worker"), "{step}");
        assert_eq!(result["response_body"], "{}");
    }
}
