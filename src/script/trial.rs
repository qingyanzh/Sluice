//! Trying a script out: its options and syntax checked, and a run on a sample.
//!
//! A trial goes through the same worker, limits and result checks as a real run, so what it
//! shows is what traffic would get. It leaves nothing behind: stored values are read from the
//! script's real store but written only for the run, notifications and changes to groups or the
//! outbound mode are noted instead of made, and `$httpClient` is refused unless the caller lets
//! this run reach the network. The run is not added to the script's record.

use super::*;
use crate::mitm::scripts::{request_patch, request_value, response_patch, response_value, REQUEST_TOO_LARGE, RESPONSE_TOO_LARGE};
use ::http::{HeaderMap, HeaderName, HeaderValue, StatusCode};
use base64::{engine::general_purpose::STANDARD, Engine};

/// The largest request a trial may arrive in, source and sample together.
pub const MAX_REQUEST: usize = 8 << 20;
/// The largest `$done` value given back as it is.
const MAX_VALUE: usize = 256 * 1024;
/// Effects listed of one kind.
const MAX_EFFECTS: usize = 200;
/// What a trial may write altogether, as the store's own limit.
const MAX_WRITTEN: usize = 16 << 20;

#[derive(Deserialize)]
pub struct Request {
    /// The script as its profile line: `name = type=…, script-path=…`.
    pub script: String,
    pub source: Option<String>,
    #[serde(default)]
    pub sample: Sample,
    /// Whether `$httpClient` really sends.
    #[serde(default)]
    pub network: bool,
}

/// What the script is run on. Bodies are base64, a response's already decompressed.
#[derive(Deserialize, Default)]
#[serde(default)]
pub struct Sample {
    pub url: String,
    pub method: String,
    pub headers: Vec<(String, String)>,
    pub body: String,
    pub status: Option<u16>,
    pub response_headers: Vec<(String, String)>,
    pub response_body: String,
    /// A rule's or DNS script's host.
    pub host: String,
    pub port: Option<u16>,
    pub protocol: String,
    pub process: String,
    /// The address the host resolved to, for a rule with `requires-resolve`.
    pub address: String,
    /// An event's data.
    pub data: Value,
}

#[derive(Serialize)]
struct Write {
    key: String,
    /// `None` deletes.
    value: Option<String>,
}
#[derive(Serialize)]
struct Attempt {
    method: String,
    url: String,
    /// The request itself went out. False too when it was refused or no connection was made.
    sent: bool,
    /// Why there was no answer.
    error: Option<String>,
}
#[derive(Serialize)]
struct Change {
    operation: String,
    target: String,
    value: String,
}
#[derive(Default)]
struct Effects {
    stored: HashMap<String, Option<String>>,
    written: usize,
    writes: Vec<Write>,
    notifications: Vec<events::Notification>,
    requests: Vec<Attempt>,
    changes: Vec<Change>,
}

/// What a trial run did, where a real one would have had an effect.
#[derive(Default)]
pub(super) struct Trial {
    network: bool,
    effects: Mutex<Effects>,
}
impl Trial {
    pub fn written(&self, key: &str) -> Option<Option<String>> {
        self.effects.lock().stored.get(key).cloned()
    }
    pub fn write(&self, key: &str, value: Option<String>) -> Result<()> {
        store::Store::accepts(key, value.as_deref())?;
        let mut effects = self.effects.lock();
        effects.written += key.len() + value.as_ref().map_or(0, String::len);
        anyhow::ensure!(effects.written <= MAX_WRITTEN, "store exceeds 16 MB");
        if effects.writes.len() < MAX_EFFECTS {
            effects.writes.push(Write { key: key.into(), value: value.as_ref().map(|v| v.chars().take(2048).collect()) });
        }
        effects.stored.insert(key.into(), value);
        Ok(())
    }
    pub fn notify(&self, note: events::Notification) {
        self.effects.lock().notifications.push(note);
    }
    /// The answer to a call that would change routing, which is only noted; `None` for the others.
    pub fn action(&self, router: &Router, operation: &str, target: &str, value: &str) -> Option<bool> {
        let possible = match operation {
            "select" => router.groups().iter().any(|g| g.name == target && g.options.iter().any(|o| o.name == value)),
            "set-mode" => crate::router::Mode::parse(target).is_some(),
            "retest" => router.groups().iter().any(|g| g.name == target),
            _ => return None,
        };
        let mut effects = self.effects.lock();
        if possible && effects.changes.len() < MAX_EFFECTS {
            effects.changes.push(Change { operation: operation.into(), target: target.into(), value: value.into() });
        }
        Some(possible)
    }
    /// Notes a `$httpClient` request, by the number it returns; or the reason it is refused.
    pub fn request(&self, method: &str, options: &str) -> Result<usize, &'static str> {
        let refusal = (!self.network).then_some("network access is off in this trial run");
        let url = serde_json::from_str::<Value>(options).ok().and_then(|o| o["url"].as_str().map(|u| u.chars().take(2048).collect::<String>()));
        let mut effects = self.effects.lock();
        if effects.requests.len() < MAX_EFFECTS {
            effects.requests.push(Attempt { method: method.into(), url: url.unwrap_or_default(), sent: false, error: refusal.map(Into::into) });
            return refusal.map_or(Ok(effects.requests.len() - 1), Err);
        }
        // Past the list: a number nothing is noted under.
        refusal.map_or(Ok(usize::MAX), Err)
    }
    pub fn sent(&self, request: usize) {
        if let Some(attempt) = self.effects.lock().requests.get_mut(request) {
            attempt.sent = true;
        }
    }
    pub fn answered(&self, request: usize, answer: &Value) {
        if let Some(attempt) = self.effects.lock().requests.get_mut(request) {
            attempt.error = answer["error"].as_str().map(Into::into);
        }
    }
}

// ------------------------------------------------------------------ checking

/// `check`'s answer: `option` names the option `error` is about, `syntax` what the engine
/// cannot read in the source, and `next_ms` when a cron script would next run.
#[derive(Serialize, Default)]
pub struct Checked {
    pub option: Option<String>,
    pub error: Option<String>,
    pub syntax: Option<Syntax>,
    pub next_ms: Option<i64>,
}
#[derive(Serialize)]
pub struct Syntax {
    pub error: String,
    pub line: Option<u32>,
    pub column: Option<u32>,
}

/// A script's options, as the profile would be read, and its source, compiled and not run.
pub fn check(request: &Request) -> Checked {
    let mut checked = Checked::default();
    match ScriptConfig::parse(&request.script) {
        Ok(script) => {
            let cron = script.cronexp.as_deref().filter(|_| script.kind == "cron").and_then(|c| parse_cron(c).ok());
            checked.next_ms = cron.and_then(|c| c.find_next_occurrence(&jiff::ZonedDateTime::now(), false).ok()).map(|at| at.timestamp().as_millisecond());
        }
        Err(e) => {
            checked.option = e.downcast_ref::<OptionError>().map(|e| e.option.clone());
            checked.error = Some(format!("{e:#}"));
        }
    }
    checked.syntax = request.source.as_deref().and_then(syntax);
    checked
}

fn syntax(source: &str) -> Option<Syntax> {
    const NAME: &str = "script.js";
    let broken = |error: String| Some(Syntax { error, line: None, column: None });
    let Ok(runtime) = Runtime::new() else { return broken("the script engine did not start".into()) };
    runtime.set_memory_limit(32 * 1024 * 1024);
    runtime.set_max_stack_size(512 * 1024);
    let Ok(context) = Context::full(&runtime) else { return broken("the script engine did not start".into()) };
    context.with(|ctx| match Module::declare(ctx.clone(), NAME, source) {
        Ok(_) => None,
        Err(rquickjs::Error::Exception) => {
            let thrown = Thrown::new(&ctx.catch(), NAME);
            Some(Syntax { error: thrown.message, line: thrown.line, column: thrown.column })
        }
        Err(e) => broken(e.to_string()),
    })
}

// ------------------------------------------------------------------ running

fn header_map(pairs: &[(String, String)]) -> Result<HeaderMap> {
    let mut headers = HeaderMap::new();
    for (name, value) in pairs {
        let named = |e: anyhow::Error| e.context(format!("sample header {name:?}"));
        let key = HeaderName::from_bytes(name.trim().as_bytes()).map_err(|e| named(e.into()))?;
        headers.try_append(key, HeaderValue::from_str(value.trim()).map_err(|e| named(e.into()))?)?;
    }
    Ok(headers)
}
fn pairs(headers: &HeaderMap) -> Vec<(String, String)> {
    headers.iter().map(|(name, value)| (name.to_string(), String::from_utf8_lossy(value.as_bytes()).into_owned())).collect()
}

/// A message before or after the script: what the client or the server would be given.
struct Message {
    url: Option<String>,
    method: Option<String>,
    status: Option<StatusCode>,
    headers: HeaderMap,
    body: Vec<u8>,
}
impl Message {
    fn json(&self) -> Value {
        json!({"url": self.url, "method": self.method, "status": self.status.map(|s| s.as_u16()), "headers": pairs(&self.headers), "body": STANDARD.encode(&self.body)})
    }
    fn answered(status: StatusCode, headers: HeaderMap, body: Vec<u8>) -> Self {
        Self { url: None, method: None, status: Some(status), headers, body }
    }
}

/// What the script is given, and the message it may change.
struct Prepared {
    globals: Value,
    before: Option<Message>,
    /// Why traffic like the sample would not reach the script.
    refused: Option<&'static str>,
}

fn prepare(script: &ScriptConfig, sample: &Sample) -> Result<Prepared> {
    let text = |s: &str| (!s.is_empty()).then(|| s.to_string());
    let method = if sample.method.is_empty() { "GET".to_string() } else { sample.method.to_uppercase() };
    let decode = |body: &str| STANDARD.decode(body).map_err(|_| anyhow!("sample body is not base64"));
    let given = |globals| Ok(Prepared { globals, before: None, refused: None });
    match script.kind.as_str() {
        "http-request" => {
            let (headers, body) = (header_map(&sample.headers)?, decode(&sample.body)?);
            let request = request_value(&sample.url, &method, &headers, script.requires_body.then_some(&body), script);
            Ok(Prepared {
                globals: json!({ "$request": request }),
                refused: (script.requires_body && body.len() > script.max_size).then_some(REQUEST_TOO_LARGE),
                before: Some(Message { url: Some(sample.url.clone()), method: Some(method), status: None, headers, body }),
            })
        }
        "http-response" => {
            let (headers, body) = (header_map(&sample.response_headers)?, decode(&sample.response_body)?);
            let status = StatusCode::from_u16(sample.status.unwrap_or(200)).map_err(|_| anyhow!("sample status is not an HTTP status"))?;
            // As the session gives it: the request without its body, headers joined.
            let request = json!({"url": sample.url, "method": method, "headers": http::headers_value(&header_map(&sample.headers)?, false)});
            let response = response_value(status, &headers, script.requires_body.then_some(&body), script);
            Ok(Prepared {
                globals: json!({"$request": request, "$response": response}),
                refused: (script.requires_body && body.len() > script.max_size).then_some(RESPONSE_TOO_LARGE),
                before: Some(Message::answered(status, headers, body)),
            })
        }
        "rule" => given(json!({"$request": {
            "hostname": text(&sample.host), "destPort": sample.port.unwrap_or(443), "sourceIP": "127.0.0.1", "sourcePort": 50000, "listenPort": null,
            "protocol": text(&sample.protocol).unwrap_or_else(|| "HTTPS".into()), "processPath": text(&sample.process), "userAgent": null,
            "url": text(&sample.url), "dnsResult": text(&sample.address)}})),
        "dns" => given(json!({ "$domain": sample.host })),
        "event" => given(json!({"$event": {"name": script.event_name, "data": sample.data}})),
        _ => given(json!({})),
    }
}

/// What the run came to for traffic: `effect` in a word, and the message or answer it leaves.
fn outcome(script: &ScriptConfig, prepared: &Prepared, value: &Value) -> Result<Value> {
    let Some(before) = &prepared.before else {
        return Ok(match script.kind.as_str() {
            "rule" => json!({"effect": if value["matched"].as_bool() == Some(true) { "matched" } else { "unmatched" }}),
            "dns" => {
                let effect = match dns::answer(value)? {
                    dns::Answer::Addresses(..) => "addresses",
                    dns::Answer::Servers(_) => "servers",
                    dns::Answer::Fallback => "fallback",
                };
                json!({ "effect": effect })
            }
            _ => json!({"effect": "none"}),
        });
    };
    if value["abort"].as_bool() == Some(true) {
        return Ok(json!({"effect": "abort"}));
    }
    if script.kind == "http-response" {
        let (status, headers, body) = response_patch(value, script, before.status.unwrap_or(StatusCode::OK), &before.headers)?;
        let after = Message::answered(status, headers, body.unwrap_or_else(|| before.body.clone()));
        return Ok(json!({"effect": "message", "after": after.json()}));
    }
    let patch = request_patch(value, script, &before.headers)?;
    if let Some((status, headers, body)) = patch.mock {
        return Ok(json!({"effect": "mock", "after": Message::answered(status, headers, body.unwrap_or_default()).json()}));
    }
    let after = Message {
        url: patch.url.or_else(|| before.url.clone()),
        method: before.method.clone(),
        status: None,
        headers: patch.headers,
        body: patch.body.unwrap_or_else(|| before.body.clone()),
    };
    Ok(json!({"effect": "message", "after": after.json()}))
}

impl ScriptHost {
    /// Runs `request`'s script on its sample. The script's switch does not matter: a person asked.
    /// An error means the options or the sample cannot be used; a script that fails is a result.
    pub async fn trial(&self, request: &Request, base: &std::path::Path) -> Result<Value> {
        let mut script = ScriptConfig::parse(&request.script)?;
        // Its values are stored under its resolved path.
        script.path = local_path(&script.path, base);
        script.source = Some(request.source.as_deref().ok_or_else(|| anyhow!("source is required"))?.into());
        let prepared = prepare(&script, &request.sample)?;
        let matches = script.regex.as_ref().map(|r| r.is_match(&request.sample.url));
        let _slot = self.trials.try_acquire().map_err(|_| anyhow!("another trial is still running"))?;
        let trial = Arc::new(Trial { network: request.network, ..Default::default() });
        let mut output = match prepared.refused {
            Some(reason) => skipped(&script, reason),
            None => self.submit(&script, prepared.globals.clone(), Some(trial.clone())).await,
        };
        let mut result = json!({"effect": "failed"});
        if output.run.error.is_none() {
            match outcome(&script, &prepared, &output.value) {
                Ok(outcome) => result = outcome,
                Err(e) => {
                    output.run.outcome = "error".into();
                    output.run.error = Some(format!("{e:#}"));
                }
            }
        }
        let effects = std::mem::take(&mut *trial.effects.lock());
        let whole = output.value.to_string().len() <= MAX_VALUE;
        result["value"] = if whole { output.value } else { Value::Null };
        result["value_omitted"] = json!(!whole);
        result["matches"] = json!(matches);
        result["run"] = json!(output.run);
        result["before"] = prepared.before.map_or(Value::Null, |m| m.json());
        result["writes"] = json!(effects.writes);
        result["notifications"] = json!(effects.notifications);
        result["requests"] = json!(effects.requests);
        result["changes"] = json!(effects.changes);
        Ok(result)
    }
}
