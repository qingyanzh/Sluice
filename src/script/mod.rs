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
mod tests {
    use super::*;
    fn config(source: &str) -> (crate::config::Config, ScriptConfig) {
        let mut script = ScriptConfig::parse("test = type=http-request, script-path=test.js, pattern=^https://, timeout=0.15, debug=true").unwrap();
        script.source = Some(source.into());
        let cfg = crate::config::Config { scripts: vec![script.clone()], ..Default::default() };
        (cfg, script)
    }
    #[tokio::test]
    async fn script_done_values_first_call_and_failures() {
        for (source, expected, error) in [
            ("$done();", json!({}), false),
            ("$done({});", json!({}), false),
            ("$done({url:'https://example.org',headers:{X:'a'},body:'b'});", json!({"url":"https://example.org","headers":{"X":"a"},"body":"b"}), false),
            ("$done({response:{status:201,body:'yes'}});", json!({"response":{"status":201,"body":"yes"}}), false),
            ("$done({abort:true});", json!({"abort":true}), false),
            ("$done({matched:true});$done({matched:false});", json!({"matched":true}), false),
            ("throw Error('no');", json!({}), true),
            ("Promise.reject(Error('no'));$done({bad:true});", json!({}), true),
            ("Promise.resolve().then(()=>{$done({bad:true});throw Error('no');});", json!({}), true),
            ("Promise.reject(Error('handled')).catch(()=>{});$done({ok:true});", json!({"ok":true}), false),
            ("$done({body:'changed'}); throw Error('no');", json!({}), true),
            ("while(true) {}", json!({}), true),
            ("let x=1;", json!({}), true),
        ] {
            let (cfg, s) = config(source);
            let host = ScriptHost::new(&cfg);
            let out = host.execute(&s, json!({})).await;
            assert_eq!(out.value, expected, "{source}: {:?}", out.run.error);
            assert_eq!(out.run.error.is_some(), error, "{source}");
        }
    }
    #[tokio::test]
    async fn script_realms_timers_binary_helpers_and_storage_are_isolated() {
        let (cfg,mut s)=config("globalThis.count=(globalThis.count||0)+1; $persistentStore.write('yes','key'); setTimeout(()=>Promise.resolve().then(()=>$done({count,stored:$persistentStore.read('key'),body:new TextEncoder().encode('中文'),base:atob(btoa('hello'))})),2);");
        let host = ScriptHost::new(&cfg);
        for _ in 0..3 {
            let out = host.execute(&s, json!({})).await;
            assert!(out.run.error.is_none(), "{:?}", out.run);
            assert_eq!(out.value, json!({"count":1,"stored":"yes","body":[228,184,173,230,150,135],"base":"hello"}));
        }
        s.path = "other.js".into();
        s.source = Some("$done({stored:$persistentStore.read('key')});".into());
        assert_eq!(host.execute(&s, json!({})).await.value, json!({"stored":null}));
    }
    #[tokio::test]
    async fn script_memory_bomb_and_timeout_do_not_poison_worker() {
        let (cfg, mut s) = config("const a=[]; while(true) a.push(new Array(100000).fill('x'));");
        let host = ScriptHost::new(&cfg);
        for _ in 0..4 {
            assert!(host.execute(&s, json!({})).await.run.error.is_some());
        }
        s.source = Some("$done({ok:true});".into());
        for _ in 0..4 {
            assert_eq!(host.execute(&s, json!({})).await.value, json!({"ok":true}));
        }
    }
    /// Promise jobs that queue each other without end are drained in one call: only the interrupt
    /// handler can end it, at the script's own limit, and the worker runs the next script.
    #[tokio::test]
    async fn script_jobs_that_never_end_stop_at_the_limit() {
        for source in [
            "const f=()=>Promise.resolve().then(f);f();",
            "(async()=>{for(;;) await 0;})();",
            "const t={then(done){done(t);}};Promise.resolve(t);",
            "const f=()=>{Promise.resolve().then(f);throw Error('no');};Promise.resolve().then(f);",
        ] {
            let (cfg, mut s) = config(source);
            let host = ScriptHost::new(&cfg);
            let started = Instant::now();
            let out = tokio::time::timeout(Duration::from_secs(10), host.execute(&s, json!({}))).await.unwrap_or_else(|_| panic!("never ended: {source}"));
            assert!(out.run.error.is_some(), "{source}");
            assert!(started.elapsed() < Duration::from_secs(3), "{source}: {:?}", started.elapsed());
            s.source = Some("$done({ok:true});".into());
            assert_eq!(host.execute(&s, json!({})).await.value, json!({"ok":true}), "after {source}");
        }
    }
    #[test]
    fn script_config_defaults_and_strict_errors() {
        let s = ScriptConfig::parse("a = type=http-response, script-path=a.js, pattern=^https://, argument=\"a=b,c=d\"").unwrap();
        assert!(s.enabled);
        assert_eq!(s.max_size, 1024 * 1024);
        assert_eq!(s.timeout, 5.0);
        assert_eq!(s.argument, "a=b,c=d");
        for options in [
            "type=generic,script-path=a.js",
            "type=dns,script-path=a.js,unknown=true",
            "type=dns,script-path=a.js,engine=webview",
            "type=dns,script-path=a.js,max-size=16777217",
            "type=dns,script-path=a.js,timeout=NaN",
            "type=http-request,script-path=a.js",
            "type=dns,script-path=a.js,enabled=yes",
            "type=dns,script-path=a.js,timeout=1,timeout=2",
        ] {
            assert!(ScriptConfig::parse(&format!("a={options}")).is_err(), "{options}");
        }
    }
    #[test]
    fn script_store_persists_scopes_deletes_and_limits() {
        let path = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-script-store-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&path).unwrap();
        let file = path.join("store.json");
        let uid = unsafe { libc::geteuid() };
        let store = store::Store::open(Some(file.clone()), uid);
        store.write("a", "key", Some("value".into())).unwrap();
        store.flush().unwrap();
        drop(store);
        let store = store::Store::open(Some(file), uid);
        assert_eq!(store.read("a", "key").as_deref(), Some("value"));
        assert_eq!(store.read("b", "key"), None);
        assert!(store.write("a", "large", Some("x".repeat(1024 * 1024 + 1))).is_err());
        store.write("a", "key", None).unwrap();
        assert_eq!(store.read("a", "key"), None);
        for n in 0..15 {
            store.write("limit", &n.to_string(), Some("x".repeat(1024 * 1024))).unwrap();
        }
        assert!(store.write("limit", "16", Some("x".repeat(1024 * 1024))).is_err());
        store.write("limit", "0", Some("small".into())).unwrap();
    }
    #[test]
    fn script_http_refuses_local_targets_including_mapped_addresses() {
        for ip in ["127.0.0.1", "169.254.1.1", "::1", "fe80::1", "::ffff:127.0.0.1", "0.0.0.0"] {
            assert!(!http_client::allowed_ip(ip.parse().unwrap()), "{ip}");
        }
        for ip in ["192.168.1.2", "1.1.1.1", "2606:4700:4700::1111"] {
            assert!(http_client::allowed_ip(ip.parse().unwrap()));
        }
    }
}

#[cfg(test)]
mod phase_two_tests {
    use super::*;
    fn router(text: &str, sources: &[&str]) -> Arc<Router> {
        let mut cfg = crate::config::Config::parse(text).unwrap();
        for (script, source) in cfg.scripts.iter_mut().zip(sources) {
            script.source = Some((*source).into());
        }
        let router = Arc::new(Router::new(&cfg).unwrap());
        router.scripts.bind(&router);
        router
    }
    #[tokio::test]
    async fn script_rules_cache_per_decision_resolve_and_bypass_internal_requests() {
        let router=router("[Script]\ncheck=type=rule,script-path=rule.js,timeout=0.1\n[Rule]\nSCRIPT,check,REJECT,requires-resolve\nSCRIPT,check,REJECT,requires-resolve\nFINAL,DIRECT\n",&["const n=Number($persistentStore.read('n')||0)+1;$persistentStore.write(String(n),'n');$done({matched:n===1 && $request.dnsResult==='203.0.113.7' && $request.destPort===443});"]);
        let target = crate::util::Target::new("203.0.113.7", 443);
        let ctx = crate::rule::ConnInfo::default();
        assert_eq!(router.decide_with(&target, &ctx).await.unwrap().policy, "REJECT");
        assert_eq!(router.decide_with(&target, &ctx).await.unwrap().policy, "DIRECT");
        assert_eq!(router.scripts.store.read("rule.js", "n").as_deref(), Some("2"), "repeated rules share one decision's cache");
        let mut ctx = crate::rule::ConnInfo::default();
        ctx.internal = true;
        assert_eq!(router.decide_with(&target, &ctx).await.unwrap().policy, "DIRECT");
        assert_eq!(router.scripts.store.read("rule.js", "n").as_deref(), Some("2"));
    }
    #[tokio::test]
    async fn script_rule_timeout_falls_through_and_global_switch_disables_execution() {
        let text = "[Script]\ncheck=type=rule,script-path=rule.js,timeout=0.02\n[Rule]\nSCRIPT,check,REJECT\nFINAL,DIRECT\n";
        let router = router(text, &["while(true){}"]);
        assert_eq!(router.decide(&crate::util::Target::new("203.0.113.7", 80)).await.unwrap().policy, "DIRECT");
        let router = phase_two_tests::router(&format!("[General]\nscripting=false\n{text}"), &["$done({matched:true});"]);
        assert_eq!(router.decide(&crate::util::Target::new("203.0.113.7", 80)).await.unwrap().policy, "DIRECT");
    }
    #[test]
    fn script_dns_answers_are_exclusive_and_typed_and_cron_uses_fixed_clock() {
        assert!(matches!(dns::answer(&json!({"address":"203.0.113.8"})).unwrap(), dns::Answer::Addresses(_, None)));
        assert!(matches!(dns::answer(&json!({"addresses":["203.0.113.8","2001:db8::8"],"ttl":30})).unwrap(), dns::Answer::Addresses(_, Some(30))));
        assert!(matches!(dns::answer(&json!({"server":"1.1.1.1"})).unwrap(), dns::Answer::Servers(_)));
        assert!(matches!(dns::answer(&json!({})).unwrap(), dns::Answer::Fallback));
        for v in [json!({"address":"1.1.1.1","server":"8.8.8.8"}), json!({"address":"bad"}), json!({"addresses":[]}), json!({"address":"1.1.1.1","ttl":-1})] {
            assert!(dns::answer(&v).is_err());
        }
        let at = |t: &str| t.parse::<jiff::Timestamp>().unwrap().in_tz("UTC").unwrap();
        let start = at("2026-11-21T10:00:29Z");
        assert_eq!(parse_cron("*/10 * * * * *").unwrap().find_next_occurrence(&start, false).unwrap(), at("2026-11-21T10:00:30Z"));
        assert_eq!(parse_cron("5 * * * *").unwrap().find_next_occurrence(&start, false).unwrap(), at("2026-11-21T10:05:00Z"));
    }
    #[tokio::test]
    async fn script_events_notifications_are_buffered_and_recursion_is_rejected() {
        let router=router("[Script]\nnotify=type=event,script-path=event.js,event-name=engine-started,timeout=0.1\nlistener=type=event,script-path=listener.js,event-name=notification,timeout=0.1\n[Rule]\nFINAL,DIRECT\n",&["$notification.post('script-test','subtitle','body',{url:'https://example.org'});$done();","$notification.post('recursive','','');$done();"]);
        let mut events = crate::live::subscribe();
        router.scripts.fire_event("engine-started", json!({}));
        let note = tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                let e = events.recv().await.unwrap();
                if e.kind == "notification" && e.data.contains("script-test") {
                    break e;
                }
            }
        })
        .await
        .unwrap();
        assert!(note.data.contains("subtitle"));
        assert!(notifications().as_array().unwrap().iter().any(|n| n["title"] == "script-test"));
        tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                if router.scripts.last.lock().get("listener").is_some() {
                    break;
                }
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        assert!(router.scripts.last.lock()["listener"].back().is_some_and(|run| run.error.is_some()));
    }

    #[tokio::test]
    async fn retired_router_cannot_start_an_event_script() {
        let router = router("[Script]\nnotify=type=event,script-path=event.js,event-name=engine-started,timeout=0.1\n[Rule]\nFINAL,DIRECT\n", &["$done();"]);
        router.retire();
        router.scripts.fire_event("engine-started", json!({}));
        let executed = tokio::time::timeout(Duration::from_millis(300), async {
            while router.scripts.status()["scripts"][0]["last"].is_null() {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await;
        assert!(executed.is_err(), "a retired configuration cannot begin event work");
    }
    #[test]
    fn script_references_must_exist_and_have_the_right_type() {
        for text in ["[Rule]\nSCRIPT,missing,REJECT\nFINAL,DIRECT\n", "[Host]\na=script:missing\n[Rule]\nFINAL,DIRECT\n"] {
            assert!(Router::new(&crate::config::Config::parse(text).unwrap()).is_err());
        }
        assert!(crate::dns::Resolver::new(&crate::config::Config::parse("[DNS Rule]\n{\"match\":\"SCRIPT,s\",\"servers\":[\"1.1.1.1\"]}\n").unwrap()).is_err());
    }
}

#[cfg(test)]
mod boundary_tests {
    use super::*;
    fn host(source: &str, ne: bool) -> (Arc<ScriptHost>, ScriptConfig) {
        let mut s = ScriptConfig::parse("fixture=type=http-response,script-path=fixture.js,pattern=example,timeout=0.2").unwrap();
        s.source = Some(source.into());
        let mut cfg = crate::config::Config { scripts: vec![s.clone()], ..Default::default() };
        if ne {
            cfg.general.enhanced_backend = Some("network-extension".into());
        }
        (ScriptHost::new(&cfg), s)
    }
    #[tokio::test]
    async fn script_two_workers_handle_200_runs_and_a_full_queue_fails_open() {
        let (host, s) = host("setTimeout(()=>$done({ok:true}),10);", false);
        let out = futures_util::future::join_all((0..200).map(|_| host.execute(&s, json!({})))).await;
        assert!(out.iter().all(|o| o.value["ok"] == true));
        let out = futures_util::future::join_all((0..400).map(|_| host.execute(&s, json!({})))).await;
        assert!(out.iter().any(|o| o.run.outcome == "skipped" && o.run.error.as_deref() == Some("script queue full")));
        assert!(out.iter().filter(|o| o.run.error.is_none()).all(|o| o.value["ok"] == true));
    }
    #[tokio::test]
    async fn script_cancelled_runs_release_workers_and_pending_jobs_never_cross_realms() {
        let (host, mut s) = host("while(true){}", false);
        s.timeout = 2.0;
        let tasks: Vec<_> = (0..2)
            .map(|_| {
                let h = host.clone();
                let s = s.clone();
                tokio::spawn(async move { h.execute(&s, json!({})).await })
            })
            .collect();
        tokio::time::sleep(Duration::from_millis(15)).await;
        for task in tasks {
            task.abort();
            let _ = task.await;
        }
        s.source = Some("$done({ok:true});Promise.resolve().then(()=>{globalThis.leaked=true;});".into());
        let out = tokio::time::timeout(Duration::from_millis(500), host.execute(&s, json!({}))).await.unwrap();
        assert_eq!(out.value["ok"], true);
        s.source = Some("$done({leaked:typeof globalThis.leaked});".into());
        for _ in 0..4 {
            assert_eq!(host.execute(&s, json!({})).await.value["leaked"], "undefined");
        }
    }
    #[tokio::test]
    async fn script_original_env_fixture_runs_without_impersonating_other_clients() {
        let (host, s) = host(include_str!("../../tests/fixtures/scripts/env-style.js"), false);
        let out = host.execute(&s, json!({"$response":{"body":"{\"value\":1}"}})).await;
        assert_eq!(out.value["body"], "{\"value\":1,\"sluice\":true}");
        assert!(out.run.error.is_none(), "{:?}", out.run);
    }
    #[tokio::test]
    async fn script_ne_memory_profile_keeps_20_scripts_on_two_bounded_workers() {
        fn rss() -> u64 {
            std::process::Command::new("ps")
                .args(["-o", "rss=", "-p", &std::process::id().to_string()])
                .output()
                .ok()
                .and_then(|o| String::from_utf8(o.stdout).ok())
                .and_then(|s| s.trim().parse().ok())
                .unwrap_or(0)
        }
        let before = rss();
        let (host, mut s) = host("const data=new Array(50000).fill('test');$done({length:data.length});", true);
        let mut scripts = Vec::new();
        for i in 0..20 {
            s.name = format!("script-{i}");
            scripts.push(s.clone());
        }
        let out = futures_util::future::join_all(scripts.iter().map(|s| host.execute(s, json!({})))).await;
        assert!(out.iter().all(|o| o.value["length"] == 50000));
        let after = rss();
        eprintln!("20 scripts, NE 16 MiB/worker: process RSS {before} -> {after} KiB (not a live NE sandbox)");
    }
}

#[cfg(test)]
mod capability_limit_tests {
    use super::*;
    #[tokio::test]
    async fn script_enforces_timer_and_http_callback_limits() {
        for source in [
            "for(let i=0;i<65;i++)setTimeout(()=>{},1000);$done({bad:true});",
            "for(let i=0;i<21;i++)$httpClient.get('http://127.0.0.1:6170/',()=>{});$done({bad:true});",
        ] {
            let mut script = ScriptConfig::parse("limited=type=dns,script-path=limited.js,timeout=0.1").unwrap();
            script.source = Some(source.into());
            let host = ScriptHost::new(&crate::config::Config { scripts: vec![script.clone()], ..Default::default() });
            let output = host.execute(&script, json!({})).await;
            assert!(output.run.error.is_some());
            assert_eq!(output.value, json!({}));
        }
    }
}

#[cfg(test)]
mod history_tests {
    use super::*;
    /// A script keeps its latest `HISTORY` runs, newest first, and they survive a reload while
    /// its name stays (the scripts page's run history).
    #[test]
    fn scripts_keep_their_latest_runs_across_a_reload() {
        let script = ScriptConfig::parse("tick = type=cron, cronexp=\"* * * * *\", script-path=tick.js").unwrap();
        let cfg = crate::config::Config { scripts: vec![script.clone()], ..Default::default() };
        let host = ScriptHost::new(&cfg);
        for i in 0..25u64 {
            host.record(&ScriptRun {
                name: "tick".into(),
                kind: script.kind.clone(),
                time_ms: 1000 + i,
                ms: i,
                outcome: if i % 2 == 0 { "ok".into() } else { "error".into() },
                ..Default::default()
            });
        }
        let status = host.status();
        let runs = status["scripts"][0]["history"].as_array().unwrap();
        assert_eq!(runs.len(), HISTORY);
        assert_eq!(runs[0]["time_ms"], 1024, "newest first");
        assert_eq!(runs[HISTORY - 1]["time_ms"], 1005, "the oldest kept");
        assert_eq!(status["scripts"][0]["last"]["time_ms"], 1024);
        let reloaded = ScriptHost::new(&cfg);
        reloaded.inherit_overrides(&host);
        assert_eq!(reloaded.status()["scripts"][0]["history"].as_array().unwrap().len(), HISTORY);
        let renamed = ScriptHost::new(&crate::config::Config {
            scripts: vec![ScriptConfig::parse("other = type=cron, cronexp=\"* * * * *\", script-path=tick.js").unwrap()],
            ..Default::default()
        });
        renamed.inherit_overrides(&host);
        assert!(renamed.status()["scripts"][0]["history"].as_array().unwrap().is_empty());
    }
}
