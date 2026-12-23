//! Bounded, isolated QuickJS workers shared by HTTP, routing, DNS and scheduled hooks.
mod capabilities;
mod config;
pub(crate) mod dns;
mod events;
mod http_client;
pub mod jq;
mod store;
pub mod trial;
mod worker;
pub use worker::{enable_process_host, worker_main};
use worker::{Bridge, LocalBridge, ProcessWorker, WorkerJob};
pub(crate) mod http;
use crate::router::Router;
use anyhow::{anyhow, Result};
pub use config::{OptionError, ScriptConfig};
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

/// What one run may leave in its record: lines of `console`, and their bytes together.
const CONSOLE_LINES: usize = 200;
const CONSOLE_BYTES: usize = 32 * 1024;
/// The longest trigger address a record keeps.
const TRIGGER_CHARS: usize = 2048;

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ConsoleLine {
    pub level: String,
    pub text: String,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ScriptRun {
    /// Tells this run's record from the others while the core lives; 0 before it is recorded.
    #[serde(default)]
    pub id: u64,
    pub name: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub time_ms: u64,
    pub ms: u64,
    pub outcome: String,
    pub error: Option<String>,
    pub notes: Vec<String>,
    /// What set it off: the request's address, a rule's or DNS script's host, the event.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trigger: Option<String>,
    /// Where in the source `error` was thrown, counted from 1.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub column: Option<u32>,
    /// What it wrote to `console`, within `CONSOLE_LINES` and `CONSOLE_BYTES`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub console: Vec<ConsoleLine>,
    /// Lines left out of `console`.
    #[serde(default)]
    pub console_dropped: usize,
}
impl ScriptRun {
    /// The run without its console, for places that list many runs.
    pub fn brief(&self) -> Self {
        Self { console: Vec::new(), ..self.clone() }
    }
}

fn next_run() -> u64 {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
}

/// What set a script off, from what it was given.
fn trigger(kind: &str, globals: &Value) -> Option<String> {
    let request = &globals["$request"];
    let text = match kind {
        "http-request" | "http-response" => request["url"].as_str()?.to_string(),
        "rule" => {
            let host = request["hostname"].as_str().or(request["dnsResult"].as_str())?;
            format!("{host}:{}", request["destPort"])
        }
        "dns" => globals["$domain"].as_str()?.to_string(),
        "event" => globals["$event"]["name"].as_str()?.to_string(),
        _ => return None,
    };
    Some(text.chars().take(TRIGGER_CHARS).collect())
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
    trial: Option<Arc<trial::Trial>>,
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
    /// One trial run at a time: there are two workers, and the other one is real traffic's.
    trials: tokio::sync::Semaphore,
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
                        let bridge = Arc::new(
                            LocalBridge::new(job.script.clone(), job.router.clone(), job.handle.clone(), job.store.clone(), job.canceled.clone())
                                .trying(job.trial.clone()),
                        );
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
                            None if job.script.kind == jq::KIND => skipped(&job.script, "jq needs the script worker process, which is not available here"),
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
            trials: tokio::sync::Semaphore::new(1),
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
    /// Keeps a run; one already kept is replaced by what it came to (an HTTP script's result is
    /// checked only after the run).
    pub fn record(&self, run: &ScriptRun) {
        let mut last = self.last.lock();
        let runs = last.entry(run.name.clone()).or_default();
        if let Some(kept) = runs.iter_mut().rev().find(|kept| run.id != 0 && kept.id == run.id) {
            *kept = run.clone();
            return;
        }
        if runs.len() == HISTORY {
            runs.pop_front();
        }
        let id = if run.id == 0 { next_run() } else { run.id };
        runs.push_back(ScriptRun { id, ..run.clone() });
    }
    /// The scripts with their switch, their last run (`last`) and their latest runs, newest first
    /// (`history`, at most `HISTORY`); `runs` has the same with their console.
    pub fn status(&self) -> Value {
        let last = self.last.lock();
        json!({"enabled": self.enabled, "scripts": self.scripts.iter().map(|s| {
            let mut v = serde_json::to_value(s).unwrap();
            v["enabled"] = json!(self.is_enabled(s));
            let runs = last.get(&s.name);
            v["last"] = serde_json::to_value(runs.and_then(|r| r.back()).map(ScriptRun::brief)).unwrap();
            v["history"] = serde_json::to_value(runs.map(|r| r.iter().rev().map(ScriptRun::brief).collect::<Vec<_>>()).unwrap_or_default()).unwrap();
            v
        }).collect::<Vec<_>>()})
    }
    /// A script's latest runs with their console, newest first; `None` for a name there is none of.
    pub fn runs(&self, name: &str) -> Option<Value> {
        self.scripts.iter().find(|s| s.name == name)?;
        Some(json!(self.last.lock().get(name).map(|r| r.iter().rev().cloned().collect::<Vec<_>>()).unwrap_or_default()))
    }
    /// The source a script runs with, as loaded: a remote script's has no file to read.
    pub fn source(&self, name: &str) -> Option<Value> {
        let script = self.scripts.iter().find(|s| s.name == name)?;
        Some(json!({"source": script.source.as_deref(), "hash": script.hash, "error": script.error}))
    }
    pub async fn run_named(&self, name: &str, kind: &str, globals: Value) -> Output {
        match self.scripts.iter().find(|s| s.name == name && s.kind == kind) {
            Some(s) => self.execute(s, globals).await,
            None => Output::default(),
        }
    }
}
impl ScriptHost {
    /// Runs `script` on a worker and waits for it; `trial` keeps what it does from taking effect.
    async fn submit(&self, script: &ScriptConfig, globals: Value, trial: Option<Arc<trial::Trial>>) -> Output {
        let (reply, rx) = tokio::sync::oneshot::channel();
        let canceled = Arc::new(std::sync::atomic::AtomicBool::new(false));
        struct Cancel(Arc<std::sync::atomic::AtomicBool>);
        impl Drop for Cancel {
            fn drop(&mut self) {
                self.0.store(true, std::sync::atomic::Ordering::Release);
            }
        }
        let _cancel = Cancel(canceled.clone());
        let trigger = trigger(&script.kind, &globals);
        let job = Job {
            canceled,
            script: script.clone(),
            globals,
            handle: tokio::runtime::Handle::current(),
            router: self.router.read().clone(),
            store: self.store.clone(),
            trial,
            reply,
        };
        let mut output = match self.queue.try_send(job) {
            Ok(()) => rx.await.unwrap_or_else(|_| skipped(script, "script worker stopped")),
            Err(_) => skipped(script, "script queue full"),
        };
        output.run.id = next_run();
        output.run.trigger = trigger;
        output
    }
}
/// The outcome of a script that did not run.
fn skipped(script: &ScriptConfig, error: &str) -> Output {
    Output {
        value: json!({}),
        run: ScriptRun {
            name: script.name.clone(),
            kind: script.kind.clone(),
            time_ms: crate::live::now_ms(),
            outcome: "skipped".into(),
            error: Some(error.into()),
            ..Default::default()
        },
    }
}
impl ScriptExecutor for ScriptHost {
    async fn execute(&self, script: &ScriptConfig, globals: Value) -> Output {
        if !self.enabled || !self.is_enabled(script) {
            return skipped(script, "scripting disabled");
        }
        let output = self.submit(script, globals, None).await;
        if let Some(error) = &output.run.error {
            let place = output.run.line.map(|line| format!(" (line {line})")).unwrap_or_default();
            log::warn!("script {}: {error}{place}", script.name);
        }
        self.record(&output.run);
        output
    }
}

/// Where a script's file is: a path as the profile writes it, next to the profile.
fn local_path(path: &str, base: &std::path::Path) -> String {
    if path.starts_with("http://") || path.starts_with("https://") {
        return path.into();
    }
    let file = url::Url::parse(path).ok().filter(|u| u.scheme() == "file").and_then(|u| u.to_file_path().ok()).unwrap_or_else(|| base.join(path));
    std::fs::canonicalize(&file).unwrap_or(file).to_string_lossy().into_owned()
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
                script.path = local_path(&script.path, base);
            }
            Err(e) if strict => return Err(e),
            Err(e) => script.error = Some(format!("{e:#}")),
        }
    }
    Ok(())
}

/// What a script threw: its words, and where in its source.
#[derive(Clone, Debug)]
struct Thrown {
    message: String,
    line: Option<u32>,
    column: Option<u32>,
}
impl std::fmt::Display for Thrown {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}
impl std::error::Error for Thrown {}
impl Thrown {
    /// `path` is the name the source was compiled under, which its stack frames carry.
    fn new(value: &rquickjs::Value<'_>, path: &str) -> Self {
        let Some(exception) = value.as_exception() else {
            let text = value.as_string().and_then(|s| s.to_string().ok()).unwrap_or_else(|| {
                value.ctx().json_stringify(value.clone()).ok().flatten().and_then(|s| s.to_string().ok()).unwrap_or_else(|| "script threw a value".into())
            });
            return Self { message: text.chars().take(2048).collect(), line: None, column: None };
        };
        let name = exception.as_object().get::<_, Option<String>>("name").ok().flatten().unwrap_or_else(|| "Error".into());
        let message = exception.message().filter(|m| !m.is_empty()).map(|m| format!("{name}: {m}")).unwrap_or(name);
        let place = exception.stack().and_then(|stack| position(&stack, path));
        Self { message: message.chars().take(2048).collect(), line: place.map(|p| p.0), column: place.map(|p| p.1) }
    }
}
/// The innermost `path:line:column` of a stack: the frames above it are the core's own.
fn position(stack: &str, path: &str) -> Option<(u32, u32)> {
    stack.lines().find_map(|frame| {
        let (_, place) = frame.rsplit_once(&format!("{path}:"))?;
        let mut numbers = place.trim_end_matches(')').split(':').map(|n| n.trim().parse::<u32>().ok());
        Some((numbers.next()??, numbers.next().flatten().unwrap_or(1)))
    })
}

/// A run's console as it is kept (`CONSOLE_LINES`, `CONSOLE_BYTES`).
#[derive(Default)]
struct Console {
    lines: Vec<ConsoleLine>,
    bytes: usize,
    dropped: usize,
}
impl Console {
    fn add(&mut self, level: String, message: &str) {
        let text: String = message.chars().take(2048).collect();
        if self.lines.len() >= CONSOLE_LINES || self.bytes + text.len() > CONSOLE_BYTES {
            self.dropped += 1;
            return;
        }
        self.bytes += text.len();
        self.lines.push(ConsoleLine { level, text });
    }
}

fn run(rt: &Runtime, cache: &mut HashMap<String, Vec<u8>>, job: &WorkerJob, bridge: Arc<dyn Bridge>) -> Output {
    let started = Instant::now();
    let deadline = started + job.limit();
    let stop = bridge.clone();
    rt.set_interrupt_handler(Some(Box::new(move || Instant::now() >= deadline || stop.stopped())));
    let rejected = Arc::new(Mutex::new(HashMap::<u64, Thrown>::new()));
    let rejections = rejected.clone();
    let source_name = job.path.clone();
    rt.set_host_promise_rejection_tracker(Some(Box::new(move |_, promise, reason, handled| {
        use std::hash::{Hash, Hasher};
        let mut hash = std::collections::hash_map::DefaultHasher::new();
        promise.hash(&mut hash);
        let id = hash.finish();
        let mut values = rejections.lock();
        if handled {
            values.remove(&id);
        } else {
            let thrown = Thrown::new(&reason, &source_name);
            let thrown = Thrown { message: format!("unhandled promise rejection: {}", thrown.message), ..thrown };
            // Past the limit it is the interrupt itself that rejects, wherever the script was.
            let late = Thrown { message: "script timed out".into(), line: None, column: None };
            values.insert(id, if Instant::now() >= deadline { late } else { thrown });
        }
    })));
    let done = Arc::new(Mutex::new(None::<Value>));
    let notes = Arc::new(Mutex::new(Vec::new()));
    let console = Arc::new(Mutex::new(Console::default()));
    let result: Result<()> = (|| {
        let context = Context::full(rt)?;
        let mut in_realm = |ctx: rquickjs::Ctx<'_>| -> Result<()> {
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
            let c = console.clone();
            let debug = job.debug;
            let b = bridge.clone();
            ctx.globals().set(
                "__log",
                Function::new(ctx.clone(), move |level: String, message: String| {
                    b.log(&level, &message);
                    c.lock().add(level, &message);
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
        };
        context.with(|ctx| {
            in_realm(ctx.clone()).map_err(|e| match e.downcast_ref::<rquickjs::Error>() {
                Some(rquickjs::Error::Exception) => Thrown::new(&ctx.catch(), &job.path).into(),
                _ => e,
            })
        })
    })();
    // The runtime outlives the run: it must not keep this run's bridge.
    rt.set_interrupt_handler(None);
    let timed_out = Instant::now() >= deadline;
    // An async function that threw never reaches `$done`: then the time limit is only how the
    // run ended, and the rejection is why.
    let result = match rejected.lock().values().next() {
        Some(reason) if result.is_ok() || timed_out => Err(reason.clone().into()),
        _ => result.map_err(|e| if timed_out { anyhow!("script timed out") } else { e }),
    };
    let place = result.as_ref().err().and_then(|e| e.downcast_ref::<Thrown>()).and_then(|t| t.line.zip(t.column));
    let error = result.err().map(|e| format!("{e:#}"));
    let value = if error.is_none() { done.lock().take().unwrap_or(json!({})) } else { json!({}) };
    let notes = notes.lock().clone();
    let console = std::mem::take(&mut *console.lock());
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
            line: place.map(|p| p.0),
            column: place.map(|p| p.1),
            console: console.lines,
            console_dropped: console.dropped,
            ..Default::default()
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

#[cfg(test)]
mod trial_tests;
