//! Observed DNS disclosure, owned by each Resolver. Configuration is attribution,
//! never evidence of sending. No browsing-history or connection/cache dependency.
use super::*;
use std::collections::BTreeMap;
use std::future::Future;

const MAX_CAUSES: usize = 256;

#[derive(Clone, Debug, Eq, PartialEq, Ord, PartialOrd, serde::Serialize)]
pub(crate) struct Cause {
    pub kind: &'static str,
    pub name: String,
    purpose: &'static str,
}
impl Cause {
    pub(crate) fn new(kind: &'static str, name: impl Into<String>) -> Self {
        Self { kind, name: name.into(), purpose: "target" }
    }
}

#[derive(Default)]
pub(crate) struct Evidence {
    local: u64,
    remote: u64,
    bootstrap_local: u64,
    fake: u64,
    handed: u64,
    unobservable: u64,
    causes: BTreeMap<Cause, u64>,
    omitted: u64,
    transport_overflows: u64,
}
impl Evidence {
    pub(super) fn remote_query(&mut self) {
        self.remote = self.remote.saturating_add(1);
    }
    fn sent(&mut self, route: &Route, causes: &[Cause], bootstrap: bool) {
        if route.proxied {
            self.remote = self.remote.saturating_add(1);
            return;
        }
        self.local = self.local.saturating_add(1);
        if bootstrap {
            self.bootstrap_local = self.bootstrap_local.saturating_add(1);
        }
        let unique: std::collections::BTreeSet<_> = causes.iter().chain(&route.causes).cloned().collect();
        for mut cause in unique {
            cause.purpose = if bootstrap { "bootstrap" } else { "target" };
            if !self.causes.contains_key(&cause) && self.causes.len() >= MAX_CAUSES {
                self.omitted = self.omitted.saturating_add(1);
            } else {
                let n = self.causes.entry(cause).or_default();
                *n = n.saturating_add(1);
            }
        }
    }
    pub(crate) fn json(&self) -> serde_json::Value {
        let protected = self.remote > 0 || self.fake > 0 || self.handed > 0;
        serde_json::json!({
            "verdict": if self.local == 0 { "proxied" } else if protected { "mixed" } else { "local" },
            "facts": {
                "scope": "resolver_lifetime", "basis": "observed_paths", "coverage": "kernel_dns_only", "observed": self.local > 0 || protected,
                "complete": self.unobservable == 0 && self.transport_overflows == 0,
                "transport_observation_overflows": self.transport_overflows,
                "local_queries": self.local, "remote_queries": self.remote,
                "local_target_queries": self.local.saturating_sub(self.bootstrap_local), "local_bootstrap_queries": self.bootstrap_local,
                "fake_ip_answers": self.fake, "proxy_domain_handoffs": self.handed,
                "system_resolver_calls": self.unobservable,
                "causes_truncated": self.omitted > 0, "omitted_cause_occurrences": self.omitted,
                "outside_core_dns": "unobserved", "fake_ip_resolution": "deferred",
                "remote_resolver_visibility": "domain_visible"
            },
            "local_causes": self.causes.iter().map(|(c,n)| serde_json::json!({"kind":c.kind,"name":c.name,"purpose":c.purpose,"queries":n})).collect::<Vec<_>>()
        })
    }
}

#[derive(Clone, Debug, Default)]
pub(crate) struct Route {
    pub proxied: bool,
    causes: Vec<Cause>,
}
impl Route {
    pub(crate) fn local(name: impl Into<String>) -> Self {
        Self { proxied: false, causes: vec![Cause::new("upstream", name)] }
    }
    #[cfg(test)]
    pub(crate) fn remote() -> Self {
        Self { proxied: true, causes: Vec::new() }
    }
}

#[derive(Clone)]
struct Observation {
    evidence: Arc<Mutex<Evidence>>,
    causes: Vec<Cause>,
}
#[derive(Clone)]
struct Probe {
    target: String,
    route: Arc<Mutex<Route>>,
}
tokio::task_local! {
    static OBSERVATION: Observation;
    static PROBE: Probe;
}

pub(crate) async fn with_evidence<T>(evidence: Arc<Mutex<Evidence>>, future: impl Future<Output = T>) -> T {
    let causes = OBSERVATION.try_with(|o| o.causes.clone()).unwrap_or_default();
    OBSERVATION.scope(Observation { evidence, causes }, future).await
}

pub(crate) async fn because<T>(cause: Cause, future: impl Future<Output = T>) -> T {
    let mut observation = OBSERVATION.try_with(Clone::clone).unwrap_or_else(|_| Observation { evidence: resolver().privacy.clone(), causes: Vec::new() });
    if !observation.causes.contains(&cause) {
        observation.causes.push(cause);
    }
    OBSERVATION.scope(observation, future).await
}

/// Capture before spawning: Tokio task locals are deliberately not inherited.
pub(crate) fn inherit<T>(future: impl Future<Output = T>) -> impl Future<Output = T> {
    let observation = OBSERVATION.try_with(Clone::clone).ok();
    let resolver = BUILD_RESOLVER.try_with(Clone::clone).ok();
    async move {
        let run = async {
            match observation {
                Some(o) => OBSERVATION.scope(o, future).await,
                None => future.await,
            }
        };
        match resolver {
            Some(r) => BUILD_RESOLVER.scope(r, run).await,
            None => run.await,
        }
    }
}

pub(crate) async fn using<T>(resolver: Arc<Resolver>, cause: Cause, future: impl Future<Output = T>) -> T {
    let evidence = resolver.privacy.clone();
    BUILD_RESOLVER.scope(resolver, with_evidence(evidence, because(cause, future))).await
}

fn update(f: impl FnOnce(&mut Evidence)) {
    let evidence = OBSERVATION.try_with(|o| o.evidence.clone()).unwrap_or_else(|_| resolver().privacy.clone());
    f(&mut evidence.lock());
}
pub(crate) fn sent(route: &Route) {
    let causes = OBSERVATION.try_with(|o| o.causes.clone()).unwrap_or_default();
    let bootstrap = bootstrapping() || causes.iter().any(|c| c.kind == "purpose" && c.name == "proxy_endpoint");
    update(|e| e.sent(route, &causes, bootstrap));
}
pub(crate) fn fake_answer() {
    update(|e| e.fake = e.fake.saturating_add(1));
}
pub(crate) fn system_call() {
    update(|e| e.unobservable = e.unobservable.saturating_add(1));
}
pub(crate) fn domain_handoff() {
    update(|e| e.handed = e.handed.saturating_add(1));
}

pub(crate) async fn probe<T>(target: &Target, future: impl Future<Output = T>) -> (T, Route) {
    let route = Arc::new(Mutex::new(Route::local(target.to_string())));
    let result = PROBE.scope(Probe { target: target.to_string(), route: route.clone() }, future).await;
    let route = route.lock().clone();
    (result, route)
}
/// Called after the actual successful opening, including a smart group's retry.
pub(crate) fn routed(target: &Target, proxied: bool, rule: &str, outbound: &str) {
    let _ = PROBE.try_with(|p| {
        if p.target == target.to_string() {
            *p.route.lock() = Route { proxied, causes: vec![Cause::new("dns_route", rule), Cause::new("outbound", outbound)] };
        }
    });
}

// h2::SendStream::send_data only queues a body. Observe DATA actually accepted by
// the TLS writer, keeping the submitting query's context across the driver task.
#[derive(Default)]
pub(super) struct H2Witness {
    pending: BTreeMap<u32, Pending>,
    prefix: usize,
    header: Vec<u8>,
    remaining: usize,
    kind: u8,
    stream: u32,
}
struct Pending {
    observation: Observation,
    route: Route,
    remaining: usize,
    bootstrap: bool,
}
impl H2Witness {
    pub(super) fn new() -> Self {
        Self { prefix: 24, ..Self::default() }
    }
    pub(super) fn register(&mut self, id: u32, route: Route, len: usize) {
        if self.pending.len() >= 1024 {
            update(|e| e.transport_overflows = e.transport_overflows.saturating_add(1));
            return;
        }
        let observation = OBSERVATION.try_with(Clone::clone).unwrap_or_else(|_| Observation { evidence: resolver().privacy.clone(), causes: Vec::new() });
        let bootstrap = bootstrapping() || observation.causes.iter().any(|c| c.kind == "purpose" && c.name == "proxy_endpoint");
        self.pending.insert(id, Pending { observation, route, remaining: len, bootstrap });
    }
    pub(super) fn cancel(&mut self, id: u32) {
        self.pending.remove(&id);
    }
    fn written(&mut self, mut data: &[u8]) {
        while !data.is_empty() {
            if self.prefix > 0 {
                let n = self.prefix.min(data.len());
                self.prefix -= n;
                data = &data[n..];
                continue;
            }
            if self.remaining == 0 {
                let n = (9 - self.header.len()).min(data.len());
                self.header.extend_from_slice(&data[..n]);
                data = &data[n..];
                if self.header.len() < 9 {
                    continue;
                }
                self.remaining = (self.header[0] as usize) << 16 | (self.header[1] as usize) << 8 | self.header[2] as usize;
                self.kind = self.header[3];
                self.stream = u32::from_be_bytes(self.header[5..9].try_into().unwrap()) & 0x7fffffff;
                self.header.clear();
                if self.kind == 3 {
                    self.cancel(self.stream);
                } // RST_STREAM
                if self.remaining == 0 {
                    continue;
                }
            }
            let n = self.remaining.min(data.len());
            self.remaining -= n;
            data = &data[n..];
            if self.kind == 0 {
                if let Some(pending) = self.pending.get_mut(&self.stream) {
                    pending.remaining = pending.remaining.saturating_sub(n);
                    if pending.remaining == 0 {
                        let pending = self.pending.remove(&self.stream).unwrap();
                        pending.observation.evidence.lock().sent(&pending.route, &pending.observation.causes, pending.bootstrap);
                    }
                }
            }
        }
    }
}

pub(super) struct H2Writer {
    pub io: BoxStream,
    pub witness: Arc<Mutex<H2Witness>>,
}
impl tokio::io::AsyncRead for H2Writer {
    fn poll_read(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &mut tokio::io::ReadBuf<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.io).poll_read(cx, buf)
    }
}
impl tokio::io::AsyncWrite for H2Writer {
    fn poll_write(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>, data: &[u8]) -> std::task::Poll<std::io::Result<usize>> {
        let result = std::pin::Pin::new(&mut self.io).poll_write(cx, data);
        if let std::task::Poll::Ready(Ok(n)) = result {
            self.witness.lock().written(&data[..n]);
        }
        result
    }
    fn poll_flush(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.io).poll_flush(cx)
    }
    fn poll_shutdown(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.io).poll_shutdown(cx)
    }
}
