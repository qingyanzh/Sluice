//! K3: one bounded HTTPS response through the route preview's exact decision.
//! Results describe the requested URL, never account eligibility or playback unlock.
use crate::{
    connection_failure::{Code, Failure, Stage},
    router::Router,
    util::{BoxStream, Target},
};
use anyhow::{anyhow, bail, Result};
use futures_util::{stream, StreamExt};
use http_body_util::{BodyExt, Empty};
use hyper_util::rt::TokioIo;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, HashMap},
    sync::{Arc, OnceLock},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

const INTERVAL: Duration = Duration::from_secs(60);
const TIMEOUT: Duration = Duration::from_secs(8);
const MAX_TARGETS: usize = 256;
const MAX_BATCH: usize = 32;
const BODY_LIMIT: usize = 16 * 1024;

#[derive(Deserialize)]
struct Catalog {
    version: u32,
    presets: BTreeMap<String, Preset>,
}
#[derive(Deserialize)]
struct Preset {
    name: String,
    url: String,
    domains: Vec<String>,
    features: Vec<Feature>,
}
#[derive(Deserialize)]
struct Feature {
    name: String,
    statuses: Vec<u16>,
    body_contains: Option<String>,
    body_json_pointer: Option<String>,
    body_json_prefix: Option<String>,
    redirect_path: Option<String>,
    sources: Vec<String>,
}
fn catalog() -> &'static Catalog {
    static CATALOG: OnceLock<Catalog> = OnceLock::new();
    CATALOG.get_or_init(|| {
        serde_json::from_str(include_str!("../resources/service-checks.json"))
            .expect("embedded service checks")
    })
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Input {
    Text(String),
    Item(Item),
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Item {
    name: Option<String>,
    target: Option<String>,
}
#[derive(Deserialize)]
#[serde(untagged)]
enum Request {
    Batch(Batch),
    Single(Input),
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Batch {
    services: Vec<Input>,
}

pub(crate) struct Probe {
    name: String,
    url: url::Url,
    key: String,
}
impl Probe {
    fn target(&self) -> Target {
        // Url::host_str retains brackets around IPv6; Host itself must not.
        Target::new(
            self.url.host_str().unwrap().trim_matches(['[', ']']),
            self.url.port_or_known_default().unwrap(),
        )
    }
}

pub(crate) fn parse_request(body: &str) -> Result<Vec<Probe>> {
    let inputs = match serde_json::from_str::<Request>(body)? {
        Request::Batch(b) => b.services,
        Request::Single(i) => vec![i],
    };
    if inputs.is_empty() || inputs.len() > MAX_BATCH {
        bail!("services must contain 1..=32 items");
    }
    inputs
        .into_iter()
        .map(|input| {
            let (name, target) = match input {
                Input::Text(s) => (None, s),
                Input::Item(i) => {
                    let target = i
                        .target
                        .or_else(|| i.name.clone())
                        .ok_or_else(|| anyhow!("name or target is required"))?;
                    (i.name, target)
                }
            };
            if target.len() > 2048 || target.chars().any(|c| c.is_control() || c.is_whitespace()) {
                bail!("invalid target");
            }
            if name
                .as_ref()
                .is_some_and(|s| s.len() > 128 || s.chars().any(char::is_control))
            {
                bail!("invalid name");
            }
            let preset = catalog()
                .presets
                .iter()
                .find(|(key, p)| {
                    target.eq_ignore_ascii_case(key) || target.eq_ignore_ascii_case(&p.name)
                })
                .map(|(_, p)| p);
            let address = preset.map(|p| p.url.clone()).unwrap_or_else(|| {
                if target.contains("://") {
                    target.clone()
                } else {
                    format!("https://{target}")
                }
            });
            let mut url = url::Url::parse(&address)?;
            if url.scheme() != "https"
                || url.host_str().is_none()
                || !url.username().is_empty()
                || url.password().is_some()
                || url.port() == Some(0)
            {
                bail!("target must be HTTPS without credentials");
            }
            // DNS trailing dots do not create a new rate-limit identity or feature scope.
            if let Some(url::Host::Domain(host)) = url.host() {
                let host = host.trim_end_matches('.').to_string();
                if host.is_empty() {
                    bail!("empty host");
                }
                url.set_host(Some(&host))?;
            }
            url.set_fragment(None);
            let key = format!(
                "{}:{}",
                url.host_str().unwrap(),
                url.port_or_known_default().unwrap()
            );
            let name = name.unwrap_or_else(|| {
                preset
                    .map(|p| p.name.clone())
                    .unwrap_or_else(|| url.host_str().unwrap().to_string())
            });
            Ok(Probe { name, url, key })
        })
        .collect()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Status {
    Available,
    RegionRestricted,
    Unavailable,
    Timeout,
}
#[derive(Clone, Default, Serialize)]
struct Evidence {
    http_status: Option<u16>,
    redirect_target: Option<String>,
    feature: Option<String>,
    feature_sources: Vec<String>,
    failure_code: Option<Code>,
    failure_stage: Option<Stage>,
    phase: Option<&'static str>,
    body_truncated: bool,
    /// Why the egress guard refused this check (`skipped: guard_refused`), in the guard's words.
    guard_reason: Option<String>,
}
#[derive(Clone, Serialize)]
struct Route {
    rule: String,
    policy: String,
    outbound: String,
    path: Vec<String>,
}
#[derive(Clone, Serialize)]
pub(crate) struct CheckResult {
    name: String,
    target: String,
    url: String,
    status: Status,
    route: Option<Route>,
    evidence: Evidence,
    /// Unix milliseconds. None means no attempt was made (offline/capacity).
    checked_at: Option<u64>,
    network_generation: u64,
    cached: bool,
    retry_after_ms: u64,
    skipped: Option<&'static str>,
    feature_version: u32,
    region_features: usize,
}
impl CheckResult {
    fn empty(probe: &Probe) -> Self {
        let region_features = preset_for(probe).map_or(0, |p| p.features.len());
        Self {
            name: probe.name.clone(),
            target: probe.key.clone(),
            url: probe.url.to_string(),
            status: Status::Unavailable,
            route: None,
            evidence: Evidence::default(),
            checked_at: None,
            network_generation: crate::netstate::generation(),
            cached: false,
            retry_after_ms: 0,
            skipped: None,
            feature_version: catalog().version,
            region_features,
        }
    }
    fn fail(&mut self, error: &anyhow::Error, stage: Stage, fallback: Code) {
        let failure = Failure::of(error, stage, fallback);
        self.status = if failure.code == Code::Timeout {
            Status::Timeout
        } else {
            Status::Unavailable
        };
        self.evidence.failure_code = Some(failure.code);
        self.evidence.failure_stage = Some(failure.stage);
    }
}
fn preset_for(probe: &Probe) -> Option<&'static Preset> {
    let host = probe.url.host_str()?;
    catalog()
        .presets
        .values()
        .find(|p| p.domains.iter().any(|d| d == host))
}

fn body_matches(feature: &Feature, body: &[u8]) -> bool {
    let Some(marker) = feature.body_contains.as_ref().filter(|s| !s.is_empty()) else {
        return false;
    };
    let Some(pointer) = &feature.body_json_pointer else {
        return body.windows(marker.len()).any(|w| w == marker.as_bytes());
    };
    // Complete JSON only: field names in unrelated localization dictionaries or
    // a truncated player response cannot establish a service restriction.
    let json = serde_json::from_slice::<serde_json::Value>(body)
        .ok()
        .or_else(|| {
            let prefix = feature
                .body_json_prefix
                .as_ref()
                .filter(|s| !s.is_empty())?;
            let start = body
                .windows(prefix.len())
                .position(|w| w == prefix.as_bytes())?
                + prefix.len();
            let mut deserializer = serde_json::Deserializer::from_slice(&body[start..]);
            serde_json::Value::deserialize(&mut deserializer).ok()
        });
    json.and_then(|json| json.pointer(pointer).cloned())
        .is_some_and(|value| value.to_string().contains(marker))
}

fn classify(probe: &Probe, evidence: &mut Evidence, body: &[u8]) -> Status {
    let status = evidence.http_status.unwrap_or(0);
    if let Some(preset) = preset_for(probe) {
        for feature in &preset.features {
            if !feature.statuses.contains(&status) {
                continue;
            }
            let redirect = feature.redirect_path.as_ref().is_some_and(|path| {
                evidence
                    .redirect_target
                    .as_ref()
                    .and_then(|location| probe.url.join(location).ok())
                    .is_some_and(|url| url.origin() == probe.url.origin() && url.path() == path)
            });
            if redirect || body_matches(feature, body) {
                evidence.feature = Some(feature.name.clone());
                evidence.feature_sources = feature.sources.clone();
                return Status::RegionRestricted;
            }
        }
    }
    if (200..400).contains(&status) {
        Status::Available
    } else {
        Status::Unavailable
    }
}

struct Entry {
    started: Instant,
    result: Arc<tokio::sync::Mutex<CheckResult>>,
}
enum Reservation {
    Fresh(tokio::sync::OwnedMutexGuard<CheckResult>),
    Cached(Arc<tokio::sync::Mutex<CheckResult>>),
}
/// Per-core lifetime; reloads do not reset the one-minute limit. Tests use local instances.
pub(crate) struct Checker {
    entries: Mutex<HashMap<String, Entry>>,
    slots: tokio::sync::Semaphore,
    #[cfg(test)]
    tls: Option<Arc<rustls::ClientConfig>>,
    #[cfg(test)]
    timeout: Option<Duration>,
}
impl Default for Checker {
    fn default() -> Self {
        Self {
            entries: Mutex::new(HashMap::new()),
            slots: tokio::sync::Semaphore::new(4),
            #[cfg(test)]
            tls: None,
            #[cfg(test)]
            timeout: None,
        }
    }
}
impl Checker {
    fn reserve(&self, probe: &Probe, now: Instant) -> Option<Reservation> {
        let mut entries = self.entries.lock();
        // Never evict an in-flight target, even if a caller stalled beyond the interval.
        entries.retain(|_, e| {
            now.saturating_duration_since(e.started) < INTERVAL || e.result.try_lock().is_err()
        });
        if let Some(entry) = entries.get(&probe.key) {
            return Some(Reservation::Cached(entry.result.clone()));
        }
        if entries.len() >= MAX_TARGETS {
            return None;
        }
        let mut result = CheckResult::empty(probe);
        result.checked_at = Some(timestamp());
        result.skipped = Some("cancelled");
        result.retry_after_ms = INTERVAL.as_millis() as u64;
        let result = Arc::new(tokio::sync::Mutex::new(result));
        let guard = result.clone().try_lock_owned().expect("new result");
        entries.insert(
            probe.key.clone(),
            Entry {
                started: now,
                result,
            },
        );
        Some(Reservation::Fresh(guard))
    }
    pub(crate) async fn batch(&self, router: &Router, probes: Vec<Probe>) -> Vec<CheckResult> {
        let mut results = stream::iter(
            probes
                .into_iter()
                .enumerate()
                .map(|(i, probe)| async move { (i, self.check(router, probe, None).await) }),
        )
        .buffer_unordered(4)
        .collect::<Vec<_>>()
        .await;
        results.sort_by_key(|(i, _)| *i);
        results.into_iter().map(|(_, result)| result).collect()
    }
    /// The exit layer's on-demand check (`netstate` asks only while the fallback node has no
    /// recent real connections): one HTTPS request through `node` itself, never the rules,
    /// limited like any other target to one a minute.
    pub(crate) async fn exit(&self, router: &Router, node: &str) -> crate::stats::quality::ExitReading {
        // Keyed by the node's definition too: a reload that changes the node under the same
        // name must not get the old node's cached answer.
        let fingerprint = router.node_fingerprint(node);
        let probe = Probe { name: format!("exit:{node}"), url: url::Url::parse(EXIT_URL).expect("exit check URL"),
                            key: format!("exit|{node}|{}", fingerprint.as_deref().unwrap_or("")) };
        let result = self.check(router, probe, Some(node)).await;
        crate::stats::quality::ExitReading { node: Some(node.to_string()), fingerprint, outcome: exit_outcome(&result), checked: true }
    }
    /// `via`: open through this outbound instead of the target's rule (the exit check).
    async fn check(&self, router: &Router, probe: Probe, via: Option<&str>) -> CheckResult {
        // Reuse even stale-context evidence honestly, with its original URL/route/time.
        let entry = self
            .entries
            .lock()
            .get(&probe.key)
            .filter(|e| e.started.elapsed() < INTERVAL || e.result.try_lock().is_err())
            .map(|e| (e.started, e.result.clone()));
        // A service check's skips come before a finished cached answer: offline, a guard's refusal
        // or the failed exit are how things stand now, whatever an earlier check answered (VM
        // round 22: a timeout through the dead fallback was served from the cache after a
        // relaunch). A check still in flight is shared as it is: its owner decides readiness.
        let in_flight = entry.as_ref().is_some_and(|(_, e)| e.try_lock().is_err());
        if via.is_none() && !in_flight {
            if let Some(skipped) = self.preflight(router, &probe, crate::netstate::failed_exit()).await { return skipped; }
        }
        if let Some((started, entry)) = entry {
            let mut result = entry.lock().await.clone();
            if via.is_none() {
                if let Some(skipped) = stale_through_failed_exit(&result, crate::netstate::failed_exit().as_deref()) { return skipped; }
            }
            result.cached = true;
            result.name = probe.name;
            result.retry_after_ms = INTERVAL.saturating_sub(started.elapsed()).as_millis() as u64;
            return result;
        }
        let mut skipped = CheckResult::empty(&probe);
        if crate::netstate::Attempt::begin().disrupted() || !crate::netstate::ready() {
            skipped.skipped = Some("network_not_ready");
            return skipped;
        }
        match self.reserve(&probe, Instant::now()) {
            Some(Reservation::Fresh(mut guard)) => {
                // Reserve before waiting so duplicates always share this result.
                // Give I/O the remaining deadline; an outer cancellation must not
                // erase HTTP headers or a route already observed by the probe.
                let started = Instant::now();
                let result = match tokio::time::timeout(TIMEOUT, self.slots.acquire()).await {
                    Ok(permit) => {
                        let _slot = permit.expect("checker is not closed");
                        if crate::netstate::Attempt::begin().disrupted()
                            || !crate::netstate::ready()
                        {
                            let mut result = CheckResult::empty(&probe);
                            result.skipped = Some("network_not_ready");
                            result
                        } else {
                            self.probe_for(
                                router,
                                &probe,
                                TIMEOUT.saturating_sub(started.elapsed()),
                                true,
                                via,
                            )
                            .await
                        }
                    }
                    Err(error) => {
                        let mut result = CheckResult::empty(&probe);
                        result.skipped = Some("queue_timeout");
                        result.evidence.phase = Some("queue");
                        result.fail(&error.into(), Stage::Target, Code::Timeout);
                        result
                    }
                };
                *guard = result.clone();
                result
            }
            Some(Reservation::Cached(entry)) => {
                let mut result = entry.lock().await.clone();
                result.cached = true;
                result.name = probe.name;
                result
            }
            None => {
                skipped.skipped = Some("capacity");
                skipped
            }
        }
    }
    /// The skips decided before any cache or request: the network not ready, or the route the
    /// core decides now refused by the guard or through the failed exit (`skip_reason`).
    async fn preflight(&self, router: &Router, probe: &Probe, failed_exit: Option<String>) -> Option<CheckResult> {
        let mut result = CheckResult::empty(probe);
        if crate::netstate::Attempt::begin().disrupted() || !crate::netstate::ready() {
            result.skipped = Some("network_not_ready");
            return Some(result);
        }
        let decision = crate::router::preview_route(router.decide_with(&probe.target(), &crate::rule::ConnInfo::default())).await.ok()?;
        let guard_leaf = router.preview_leaf(&decision.policy);
        let (skipped, reason) = skip_reason(Some(&decision), &decision.outbound, guard_leaf.as_deref(), failed_exit.as_deref())?;
        result.route = Some(Route { rule: decision.rule.clone(), policy: decision.policy.clone(), outbound: decision.outbound.clone(), path: decision.path().to_vec() });
        result.skipped = Some(skipped);
        result.evidence.guard_reason = reason;
        Some(result)
    }

    #[cfg(test)]
    async fn probe(&self, router: &Router, probe: &Probe) -> CheckResult {
        self.probe_for(router, probe, self.timeout.unwrap_or(TIMEOUT), false, None)
            .await
    }
    async fn probe_for(
        &self,
        router: &Router,
        probe: &Probe,
        timeout: Duration,
        gated: bool,
        via: Option<&str>,
    ) -> CheckResult {
        let attempt = crate::netstate::Attempt::begin();
        let mut result = CheckResult::empty(probe);
        result.checked_at = Some(timestamp());
        result.retry_after_ms = INTERVAL.as_millis() as u64;
        result.evidence.phase = Some("route");
        let mut stage = Stage::Target;
        let work = async {
            let target = probe.target();
            let decision = match via {
                Some(_) => None,
                None => Some(
                    crate::router::preview_route(
                        router.decide_with(&target, &crate::rule::ConnInfo::default()),
                    )
                    .await?,
                ),
            };
            result.route = Some(match (&decision, via) {
                (Some(decision), _) => Route {
                    rule: decision.rule.clone(),
                    policy: decision.policy.clone(),
                    outbound: decision.outbound.clone(),
                    path: decision.path().to_vec(),
                },
                (None, via) => Route {
                    rule: "FINAL".into(),
                    policy: router.fallback_policy(),
                    outbound: via.unwrap_or_default().to_string(),
                    path: Vec::new(),
                },
            });
            if gated && (attempt.disrupted() || !crate::netstate::ready()) {
                result.checked_at = None;
                result.skipped = Some("network_not_ready");
                return Ok(());
            }
            let outbound = result.route.as_ref().map(|r| r.outbound.clone()).unwrap_or_default();
            let failed_exit = if gated { crate::netstate::failed_exit() } else { None };
            let guard_leaf = decision.as_ref().and_then(|d| router.preview_leaf(&d.policy));
            if let Some((skipped, reason)) = skip_reason(decision.as_ref(), &outbound, guard_leaf.as_deref(), failed_exit.as_deref()) {
                result.checked_at = None;
                result.skipped = Some(skipped);
                result.evidence.guard_reason = reason;
                return Ok(());
            }
            result.evidence.phase = Some("connect");
            stage = router.failure_stage(&outbound);
            let opened = match &decision {
                Some(decision) => router.open_probe_decided(decision, &target).await?,
                None => router.open_probe_via(&outbound, &target).await?,
            };
            let wire = opened.ok_or_else(|| {
                Failure::new(Code::Denied, stage).error("route rejected service probe")
            })?;
            stage = Stage::Target;
            result.evidence.phase = Some("tls");
            let host = target.host_str();
            let (tls, name) = crate::proxy::trojan::tls_client(&host, None, false)?;
            #[cfg(test)]
            let tls = self
                .tls
                .clone()
                .map(tokio_rustls::TlsConnector::from)
                .unwrap_or(tls);
            let wire: BoxStream = Box::new(
                tls.connect(name, wire)
                    .await
                    .map_err(|e| Failure::new(Code::Tls, Stage::Target).wrap(e))?,
            );
            result.evidence.phase = Some("http");
            exchange(wire, probe, &mut result).await
        };
        match tokio::time::timeout(timeout, work).await {
            Ok(Ok(())) => {}
            Ok(Err(error)) => result.fail(&error, stage, Code::Failed),
            Err(error) => result.fail(&error.into(), stage, Code::Timeout),
        }
        result
    }
}
/// Why a service check is not sent once its route is decided: the egress guard refused the route
/// (a check is Sluice's own probe, not counted as the guard's refusal; its reason is kept for the
/// app), or the decided node is the one the exit layer failed on (the app cannot know the guard's
/// route ahead, so the core skips it). Exit checks pass no failed exit: they are what proves it.
/// `guard_leaf`: for a guard's refusal (outbound REJECT), the node its policy leads to now. The
/// failed exit comes first: a guard's reason about a node that is down says nothing current.
fn skip_reason(decision: Option<&crate::router::Decision>, outbound: &str, guard_leaf: Option<&str>, failed_exit: Option<&str>) -> Option<(&'static str, Option<String>)> {
    let refused = decision.filter(|d| d.guard.is_some() && d.outbound == "REJECT");
    let node = if refused.is_some() { guard_leaf.unwrap_or(outbound) } else { outbound };
    if failed_exit.is_some_and(|failed| failed == node) { return Some(("exit_failed", None)); }
    let refused = refused?;
    Some(("guard_refused", refused.notes.iter().find(|n| n.kind == "guard").and_then(|n| n.detail.clone())))
}

/// A cached answer that went through the node now failed is no current answer: it is served as
/// skipped (`exit_failed`) with its route, never as the old timeout (VM round 22).
fn stale_through_failed_exit(cached: &CheckResult, failed_exit: Option<&str>) -> Option<CheckResult> {
    let node = cached.route.as_ref().map(|r| r.outbound.as_str())?;
    if failed_exit != Some(node) { return None; }
    let mut skipped = cached.clone();
    skipped.status = Status::Unavailable;
    skipped.evidence = Evidence::default();
    skipped.checked_at = None;
    skipped.skipped = Some("exit_failed");
    Some(skipped)
}

/// A 204 from a host reachable through any exit; any HTTP answer proves the node forwards.
const EXIT_URL: &str = "https://www.gstatic.com/generate_204";

/// An exit check's result as exit evidence: an HTTP answer forwards, a failure at the node
/// fails, anything else (skipped, a failure past the node) says nothing.
fn exit_outcome(result: &CheckResult) -> crate::stats::quality::ExitOutcome {
    use crate::stats::quality::ExitOutcome;
    match (result.evidence.http_status, result.evidence.failure_stage, result.evidence.failure_code) {
        (Some(_), _, _) => ExitOutcome::Forwarding,
        (None, Some(Stage::Node), Some(code)) => ExitOutcome::Failing(code),
        _ => ExitOutcome::Unknown,
    }
}

fn timestamp() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

async fn exchange(wire: BoxStream, probe: &Probe, result: &mut CheckResult) -> Result<()> {
    let (mut sender, connection) = hyper::client::conn::http1::Builder::new()
        .max_buf_size(16 * 1024)
        .handshake(TokioIo::new(wire))
        .await?;
    struct Driver(tokio::task::JoinHandle<()>);
    impl Drop for Driver {
        fn drop(&mut self) {
            self.0.abort();
        }
    }
    let _driver = Driver(tokio::spawn(async move {
        let _ = connection.await;
    }));
    let path = match probe.url.query() {
        Some(q) => format!("{}?{q}", probe.url.path()),
        None => probe.url.path().to_string(),
    };
    let authority = &probe.url[url::Position::BeforeHost..url::Position::AfterPort];
    let request = hyper::Request::builder()
        .method("GET")
        .uri(path)
        .header("Host", authority)
        .header("User-Agent", "Sluice-Service-Check/1")
        .header("Accept", "text/html,application/json;q=0.9,*/*;q=0.1")
        .header("Accept-Language", "en-US")
        .header("Accept-Encoding", "identity")
        .header("Range", format!("bytes=0-{}", BODY_LIMIT - 1))
        .header("Connection", "close")
        .body(Empty::<bytes::Bytes>::new())?;
    let response = sender.send_request(request).await?;
    result.evidence.http_status = Some(response.status().as_u16());
    result.evidence.redirect_target = response
        .headers()
        .get(hyper::header::LOCATION)
        .and_then(|v| v.to_str().ok())
        .map(str::to_string);
    // Redirects are evidence, never a second request, including same-origin redirects.
    result.status = classify(probe, &mut result.evidence, b"");
    if result.status == Status::RegionRestricted || response.status().is_redirection() {
        return Ok(());
    }
    if response
        .headers()
        .get(hyper::header::CONTENT_ENCODING)
        .is_some_and(|v| v != "identity")
    {
        // Do not turn compressed data into invented page evidence.
        return Ok(());
    }
    let mut body = response.into_body();
    let mut bytes = Vec::new();
    while let Some(frame) = body.frame().await {
        let frame = frame.map_err(|e| anyhow!(e))?;
        if let Ok(data) = frame.into_data() {
            let remaining = BODY_LIMIT - bytes.len();
            bytes.extend_from_slice(&data[..data.len().min(remaining)]);
            result.status = classify(probe, &mut result.evidence, &bytes);
            if result.status == Status::RegionRestricted {
                return Ok(());
            }
            if data.len() >= remaining {
                result.evidence.body_truncated = true;
                break;
            }
        }
    }
    result.status = classify(probe, &mut result.evidence, &bytes);
    Ok(())
}

#[cfg(test)]
mod tests;
