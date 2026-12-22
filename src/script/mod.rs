//! Bounded, isolated QuickJS workers shared by HTTP, routing, DNS and scheduled hooks.
mod capabilities;
mod config;
pub(crate) mod dns;
mod events;
mod http_client;
mod store;
mod worker;
pub use worker::{enable_process_host, worker_main};
use worker::{Bridge, LocalBridge, ProcessWorker, WorkerJob};
pub(crate) mod http;
use crate::router::Router;
use anyhow::{anyhow, Result};
pub use config::ScriptConfig;
use parking_lot::{Mutex, RwLock};
use rquickjs::{Context, Function, Module, Runtime};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    sync::{mpsc, Arc, Weak},
    time::{Duration, Instant},
};

/// HTTP requests one script run may have in flight (`$httpClient`).
const HTTP_IN_FLIGHT: usize = 20;
tokio::task_local! { pub(crate) static INTERNAL: (); static PINNED: (String,u16,std::net::IpAddr); }
pub(crate) async fn pin<T>(host: &str, port: u16, ip: std::net::IpAddr, work: impl std::future::Future<Output = T>) -> T {
    PINNED.scope((host.into(), port, ip), work).await
}
pub(crate) fn pinned(host: &str, port: u16) -> Option<std::net::IpAddr> {
    PINNED.try_with(|(h, p, ip)| (h.eq_ignore_ascii_case(host) && *p == port).then_some(*ip)).ok().flatten()
}
pub(crate) fn internal() -> bool {
    INTERNAL.try_with(|_| ()).is_ok()
}

pub fn parse_cron(expression: &str) -> Result<croner::Cron> {
    Ok(croner::parser::CronParser::builder().seconds(croner::parser::Seconds::Optional).build().parse(expression)?)
}

/// How many runs each script keeps (`ScriptHost::status`).
pub const HISTORY: usize = 20;

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ScriptRun {
    pub name: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub time_ms: u64,
    pub ms: u64,
    pub outcome: String,
    pub error: Option<String>,
    pub notes: Vec<String>,
}
#[derive(Default)]
pub struct Output {
    pub value: Value,
    pub run: ScriptRun,
}
struct Job {
    script: ScriptConfig,
    globals: Value,
    handle: tokio::runtime::Handle,
    router: Weak<Router>,
    store: Arc<store::Store>,
    canceled: Arc<std::sync::atomic::AtomicBool>,
    reply: tokio::sync::oneshot::Sender<Output>,
}

/// Keep execution behind this interface so a pipe-backed unprivileged host can replace it.
pub trait ScriptExecutor: Send + Sync {
    fn execute(&self, script: &ScriptConfig, globals: Value) -> impl std::future::Future<Output = Output> + Send;
}
pub struct ScriptHost {
    pub enabled: bool,
    pub scripts: Vec<ScriptConfig>,
    overrides: RwLock<HashMap<String, bool>>,
    queue: mpsc::SyncSender<Job>,
    router: RwLock<Weak<Router>>,
    store: Arc<store::Store>,
    /// Each script's latest runs, oldest first, at most `HISTORY` (the scripts page's history).
    last: Mutex<HashMap<String, std::collections::VecDeque<ScriptRun>>>,
    runtime: RwLock<Option<tokio::runtime::Handle>>,
    cron_started: std::sync::atomic::AtomicBool,
}
impl ScriptHost {
    pub fn new(cfg: &crate::config::Config) -> Arc<Self> {
        let (queue, receiver) = mpsc::sync_channel::<Job>(256);
        let receiver = Arc::new(Mutex::new(receiver));
        let uid = cfg.script_store_uid;
        let ne = cfg.general.enhanced_backend.as_deref() == Some("network-extension");
        let memory_mb = if ne { 16 } else { 32 };
        for index in 0..2 {
            let receiver = receiver.clone();
            std::thread::Builder::new()
                .name(format!("sluice-script-{index}"))
                .spawn(move || {
                    let mut rt = None;
                    let mut cache = HashMap::new();
                    let mut process: Option<ProcessWorker> = None;
                    let mut host_failed = false;
                    loop {
                        let Ok(job) = receiver.lock().recv() else { break };
                        if job.reply.is_closed() {
                            continue;
                        }
                        let bridge =
                            Arc::new(LocalBridge::new(job.script.clone(), job.router.clone(), job.handle.clone(), job.store.clone(), job.canceled.clone()));
                        let work = WorkerJob::new(&job.script, job.globals.clone());
                        if let Some(exe) = worker::process_host().filter(|_| !host_failed) {
                            if process.is_none() {
                                match ProcessWorker::spawn(exe, uid, memory_mb) {
                                    Ok(worker) => {
                                        process = Some(worker);
                                        crate::capability::set("scripts", "sandboxed", "script worker process (dropped root, deny-all sandbox)");
                                    }
                                    Err(e) => {
                                        log::warn!("script worker unavailable, scripts run in the kernel: {e:#}");
                                        host_failed = true;
                                        crate::capability::set("scripts", "in-process", format!("script worker unavailable: {e:#}"));
                                    }
                                }
                            }
                        } else if worker::process_host().is_none() {
                            crate::capability::set("scripts", "in-process", "no worker executable here (Network Extension or library)");
                        }
                        let output = match process.as_mut() {
                            Some(worker) => worker.execute(work, &bridge).unwrap_or_else(|e| {
                                process = None;
                                log::warn!("script worker replaced: {e:#}");
                                Output {
                                    value: json!({}),
                                    run: ScriptRun {
                                        name: job.script.name.clone(),
                                        kind: job.script.kind.clone(),
                                        time_ms: crate::live::now_ms(),
                                        outcome: "error".into(),
                                        error: Some(format!("{e:#}")),
                                        ..Default::default()
                                    },
                                }
                            }),
                            None => {
                                let runtime = rt.get_or_insert_with(|| {
                                    let runtime = Runtime::new().expect("QuickJS runtime");
                                    runtime.set_memory_limit(memory_mb * 1024 * 1024);
                                    runtime.set_max_stack_size(512 * 1024);
                                    runtime
                                });
                                let output = run(runtime, &mut cache, &work, bridge.clone());
                                if output.run.error.is_some() || runtime.is_job_pending() {
                                    rt = None;
                                }
                                output
                            }
                        };
                        bridge.finish();
                        let _ = job.reply.send(output);
                    }
                })
                .expect("script worker thread");
        }
        Arc::new(Self {
            enabled: cfg.general.scripting.unwrap_or(true),
            scripts: cfg.scripts.clone(),
            overrides: RwLock::new(HashMap::new()),
            queue,
            router: RwLock::new(Weak::new()),
            store: store::Store::open(cfg.script_store.clone(), cfg.script_store_uid),
            last: Mutex::new(HashMap::new()),
            runtime: RwLock::new(None),
            cron_started: false.into(),
        })
    }
    pub fn bind(&self, router: &Arc<Router>) {
        *self.router.write() = Arc::downgrade(router);
        *self.runtime.write() = tokio::runtime::Handle::try_current().ok();
    }
    pub fn is_enabled(&self, script: &ScriptConfig) -> bool {
        *self.overrides.read().get(&script.name).unwrap_or(&script.enabled)
    }
    pub fn set_enabled(&self, name: &str, enabled: bool) -> bool {
        if !self.scripts.iter().any(|s| s.name == name) {
            return false;
        }
        self.overrides.write().insert(name.into(), enabled);
        true
    }
    /// After a reload: the switches people set and the runs so far (a script keeps its history
    /// while its name stays).
    pub fn inherit_overrides(&self, old: &Self) {
        *self.overrides.write() = old.overrides.read().clone();
        let names: std::collections::HashSet<&str> = self.scripts.iter().map(|s| s.name.as_str()).collect();
        *self.last.lock() = old.last.lock().iter().filter(|(name, _)| names.contains(name.as_str())).map(|(k, v)| (k.clone(), v.clone())).collect();
    }
    pub fn first_http(&self, kind: &str, url: &str) -> Option<&ScriptConfig> {
        self.scripts.iter().find(|s| self.enabled && self.is_enabled(s) && s.kind == kind && s.regex.as_ref().is_some_and(|r| r.is_match(url)))
    }
    pub fn has_http(&self) -> bool {
        self.enabled && self.scripts.iter().any(|s| self.is_enabled(s) && s.kind.starts_with("http-"))
    }
    pub fn record(&self, run: &ScriptRun) {
        let mut last = self.last.lock();
        let runs = last.entry(run.name.clone()).or_default();
        if runs.len() == HISTORY {
            runs.pop_front();
        }
        runs.push_back(run.clone());
    }
    /// The scripts with their switch, their last run (`last`) and their latest runs, newest first
    /// (`history`, at most `HISTORY`).
    pub fn status(&self) -> Value {
        let last = self.last.lock();
        json!({"enabled": self.enabled, "scripts": self.scripts.iter().map(|s| {
            let mut v = serde_json::to_value(s).unwrap();
            v["enabled"] = json!(self.is_enabled(s));
            let runs = last.get(&s.name);
            v["last"] = serde_json::to_value(runs.and_then(|r| r.back())).unwrap();
            v["history"] = serde_json::to_value(runs.map(|r| r.iter().rev().collect::<Vec<_>>()).unwrap_or_default()).unwrap();
            v
        }).collect::<Vec<_>>()})
    }
    pub async fn run_named(&self, name: &str, kind: &str, globals: Value) -> Output {
        match self.scripts.iter().find(|s| s.name == name && s.kind == kind) {
            Some(s) => self.execute(s, globals).await,
            None => Output::default(),
        }
    }
}
impl ScriptExecutor for ScriptHost {
    async fn execute(&self, script: &ScriptConfig, globals: Value) -> Output {
        let failure = |error: &str| Output {
            value: json!({}),
            run: ScriptRun {
                name: script.name.clone(),
                kind: script.kind.clone(),
                time_ms: crate::live::now_ms(),
                outcome: "skipped".into(),
                error: Some(error.into()),
                ..Default::default()
            },
        };
        if !self.enabled || !self.is_enabled(script) {
            return failure("scripting disabled");
        }
        let (reply, rx) = tokio::sync::oneshot::channel();
        let canceled = Arc::new(std::sync::atomic::AtomicBool::new(false));
        struct Cancel(Arc<std::sync::atomic::AtomicBool>);
        impl Drop for Cancel {
            fn drop(&mut self) {
                self.0.store(true, std::sync::atomic::Ordering::Release);
            }
        }
        let _cancel = Cancel(canceled.clone());
        let job = Job {
            canceled,
            script: script.clone(),
            globals,
            handle: tokio::runtime::Handle::current(),
            router: self.router.read().clone(),
            store: self.store.clone(),
            reply,
        };
        let output = match self.queue.try_send(job) {
            Ok(()) => rx.await.unwrap_or_else(|_| failure("script worker stopped")),
            Err(_) => failure("script queue full"),
        };
        if let Some(error) = &output.run.error {
            log::warn!("script {}: {error}", script.name);
        }
        self.record(&output.run);
        output
    }
}

pub async fn load(cfg: &mut crate::config::Config, base: &std::path::Path, strict: bool) -> Result<()> {
    cfg.script_store = Some(crate::resource_cache::directory().join("script-store.json"));
    cfg.script_store_uid = crate::resource_cache::owner_uid();
    for script in &mut cfg.scripts {
        match crate::ruleset::fetch(&script.path, base, Duration::from_secs(script.update_interval), None).await {
            Ok(result) => {
                anyhow::ensure!(result.text.len() <= 16 * 1024 * 1024, "script source exceeds 16 MB");
                script.hash = Some(blake3::hash(result.text.as_bytes()).to_hex().to_string());
                script.source = Some(result.text.into());
                if !script.path.starts_with("http://") && !script.path.starts_with("https://") {
                    let path = url::Url::parse(&script.path)
                        .ok()
                        .filter(|u| u.scheme() == "file")
                        .and_then(|u| u.to_file_path().ok())
                        .unwrap_or_else(|| base.join(&script.path));
                    script.path = std::fs::canonicalize(&path).unwrap_or(path).to_string_lossy().into_owned();
                }
            }
            Err(e) if strict => return Err(e),
            Err(e) => script.error = Some(format!("{e:#}")),
        }
    }
    Ok(())
}

fn run(rt: &Runtime, cache: &mut HashMap<String, Vec<u8>>, job: &WorkerJob, bridge: Arc<dyn Bridge>) -> Output {
    let started = Instant::now();
    let deadline = started + job.limit();
    let stop = bridge.clone();
    rt.set_interrupt_handler(Some(Box::new(move || Instant::now() >= deadline || stop.stopped())));
    let rejected = Arc::new(Mutex::new(HashMap::<u64, String>::new()));
    let rejections = rejected.clone();
    rt.set_host_promise_rejection_tracker(Some(Box::new(move |_, promise, reason, handled| {
        use std::hash::{Hash, Hasher};
        let mut hash = std::collections::hash_map::DefaultHasher::new();
        promise.hash(&mut hash);
        let id = hash.finish();
        let mut values = rejections.lock();
        if handled {
            values.remove(&id);
        } else {
            values.insert(id, format!("unhandled promise rejection: {reason:?}"));
        }
    })));
    let done = Arc::new(Mutex::new(None::<Value>));
    let notes = Arc::new(Mutex::new(Vec::new()));
    let result: Result<()> = (|| {
        let context = Context::full(rt)?;
        context.with(|ctx| -> Result<()> {
            let d = done.clone();
            ctx.globals().set(
                "__done",
                Function::new(ctx.clone(), move |v: String| {
                    let mut d = d.lock();
                    if d.is_none() {
                        *d = serde_json::from_str(&v).ok();
                    }
                })?,
            )?;
            let n = notes.clone();
            let debug = job.debug;
            let b = bridge.clone();
            ctx.globals().set(
                "__log",
                Function::new(ctx.clone(), move |level: String, message: String| {
                    b.log(&level, &message);
                    let mut notes = n.lock();
                    if debug && notes.len() < 100 {
                        notes.push(message.chars().take(2048).collect());
                    }
                })?,
            )?;
            let b = bridge.clone();
            ctx.globals()
                .set("__store", Function::new(ctx.clone(), move |op: String, key: String, value: String| -> String { b.store(&op, &key, &value) })?)?;
            let b = bridge.clone();
            ctx.globals().set("__http", Function::new(ctx.clone(), move |id: u32, method: String, options: String| b.http(id, method, options))?)?;
            let mut globals = job.globals.clone();
            globals["$argument"] = json!(job.argument);
            globals["$script"] =
                json!({"name":job.name,"type":job.kind,"startTime":crate::live::now_ms(),"sessionID":format!("{:016x}",rand::random::<u64>())});
            globals["$environment"] =
                json!({"system": if cfg!(target_os="macos") {"macOS"} else {"Linux"}, "sluice-version":env!("SLUICE_VERSION"), "language":"zh-Hans"});
            ctx.eval::<(), _>(format!("Object.assign(globalThis, {});", globals))?;
            ctx.eval::<(), _>(include_str!("bootstrap.js"))?;
            capabilities::install(&ctx, bridge.clone())?;
            let source = job.source.as_deref().ok_or_else(|| anyhow!("{}", job.source_error.as_deref().unwrap_or("script source not loaded")))?;
            let key = format!("{}:{}", job.path, blake3::hash(source.as_bytes()));
            let module = if let Some(bytes) = cache.get(&key) {
                // Only bytecode compiled by this worker is loaded; never accept external bytecode.
                unsafe { Module::load(ctx.clone(), bytes) }?
            } else {
                let module = Module::declare(ctx.clone(), job.path.clone(), source)?;
                if cache.len() >= 64 || cache.values().map(Vec::len).sum::<usize>() > 4 * 1024 * 1024 {
                    cache.clear();
                }
                let bytecode = module.write(Default::default())?;
                if bytecode.len() <= 4 * 1024 * 1024 {
                    if cache.values().map(Vec::len).sum::<usize>() + bytecode.len() > 4 * 1024 * 1024 {
                        cache.clear();
                    }
                    cache.insert(key, bytecode);
                }
                module
            };
            let (_, promise) = module.eval()?;
            let outcome = (|| -> Result<()> {
                loop {
                    if Instant::now() >= deadline || bridge.stopped() {
                        return Err(anyhow!("script timed out or canceled"));
                    }
                    if promise.state() == rquickjs::promise::PromiseState::Rejected {
                        promise.result::<()>().unwrap()?;
                    }
                    if done.lock().is_some() {
                        break;
                    }
                    if let Some((id, result)) = bridge.poll() {
                        ctx.eval::<(), _>(format!("__reply({id},{result});"))?;
                    }
                    ctx.eval::<(), _>("__tick();")?;
                    // Each error is one job that threw (its rejection is noted elsewhere) or that the
                    // interrupt handler ended: jobs that queue each other for ever stop that way.
                    while ctx.drain_jobs().is_err() {
                        if Instant::now() >= deadline || bridge.stopped() {
                            return Err(anyhow!("script timed out or canceled"));
                        }
                    }
                    if done.lock().is_some() {
                        break;
                    }
                    std::thread::sleep(Duration::from_millis(1));
                }
                Ok(())
            })();
            outcome.map_err(|e| if e.to_string().contains("Exception") { anyhow!("{:?}", ctx.catch()) } else { e })
        })
    })();
    // The runtime outlives the run: it must not keep this run's bridge.
    rt.set_interrupt_handler(None);
    let result = result.and_then(|_| match rejected.lock().values().next() {
        Some(reason) => Err(anyhow!("{reason}")),
        None => Ok(()),
    });
    let error = result.err().map(|e| if Instant::now() >= deadline { "script timed out".into() } else { format!("{e:#}") });
    let value = if error.is_none() { done.lock().take().unwrap_or(json!({})) } else { json!({}) };
    let notes = notes.lock().clone();
    Output {
        value,
        run: ScriptRun {
            name: job.name.clone(),
            kind: job.kind.clone(),
            time_ms: crate::live::now_ms(),
            ms: started.elapsed().as_millis() as u64,
            outcome: if error.is_some() { "error" } else { "done" }.into(),
            error,
            notes,
        },
    }
}

pub use events::notifications;
pub fn validate_references(cfg: &crate::config::Config) -> Result<()> {
    fn matcher(m: &crate::rule::Matcher, cfg: &crate::config::Config) -> Result<()> {
        match m {
            crate::rule::Matcher::Script { name, .. } => {
                anyhow::ensure!(cfg.scripts.iter().any(|s| s.name == *name && s.kind == "rule"), "SCRIPT references missing rule script {name:?}")
            }
            crate::rule::Matcher::And(v) | crate::rule::Matcher::Or(v) => {
                for m in v {
                    matcher(m, cfg)?;
                }
            }
            crate::rule::Matcher::Not(m) => matcher(m, cfg)?,
            _ => {}
        }
        Ok(())
    }
    for rule in &cfg.rules {
        matcher(&rule.matcher, cfg)?;
    }
    for (_, value) in &cfg.hosts {
        if let Some(name) = value.strip_prefix("script:") {
            anyhow::ensure!(cfg.scripts.iter().any(|s| s.name == name && s.kind == "dns"), "Host references missing DNS script {name:?}");
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod router_tests;

#[cfg(test)]
mod boundary_tests;

#[cfg(test)]
mod capability_limit_tests;

#[cfg(test)]
mod history_tests;
