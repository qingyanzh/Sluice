//! Where scripts run, and what they can reach.
//!
//! A script reaches the kernel only through [`Bridge`]: logging, its persistent store,
//! notifications, `$httpClient` and the small routing queries of `capabilities.js`.
//! [`LocalBridge`] serves those calls in the kernel. When the CLI kernel enables the process
//! host ([`enable_process_host`]), QuickJS runs in a child process instead (`sluice
//! script-worker`): it drops root for the profile owner, enters the macOS pure-computation
//! sandbox (no files, no network) and sends every bridge call back over its pipes, where the
//! kernel answers it with a [`LocalBridge`]. A crash, a runaway or a compromised engine stays
//! in the child; the kernel kills and replaces it. Without the host (the system extension,
//! tests) or when a child cannot start, scripts run in the kernel as before.
use parking_lot::Mutex;
use std::collections::VecDeque;
use std::io::{Read, Write};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{mpsc, Arc, OnceLock, Weak};
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use super::{events, http, http_client, Output, ScriptConfig, ScriptRun, HTTP_IN_FLIGHT};
use crate::router::Router;

/// Everything a running script may ask of the kernel.
pub(super) trait Bridge: Send + Sync {
    fn log(&self, level: &str, message: &str);
    fn store(&self, op: &str, key: &str, value: &str) -> String;
    fn notify(&self, payload: &str) -> String;
    fn cap(&self, operation: &str, args: &str) -> String;
    /// Starts `$httpClient` request `id`; its result arrives through [`Bridge::poll`].
    fn http(&self, id: u32, method: String, options: String);
    fn poll(&self) -> Option<(u32, Value)>;
    /// The run was cancelled or nobody waits for it any more.
    fn stopped(&self) -> bool;
}

/// What a worker needs to run one script: no router, store or runtime handle.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct WorkerJob {
    pub name: String,
    pub kind: String,
    pub path: String,
    pub source: Option<String>,
    pub source_error: Option<String>,
    pub argument: String,
    pub debug: bool,
    pub limit_ms: u64,
    pub globals: Value,
}

impl WorkerJob {
    pub fn new(script: &ScriptConfig, globals: Value) -> Self {
        WorkerJob {
            name: script.name.clone(),
            kind: script.kind.clone(),
            path: script.path.clone(),
            source: script.source.as_deref().map(str::to_string),
            source_error: script.error.clone(),
            argument: script.argument.clone(),
            debug: script.debug,
            limit_ms: script.limit().as_millis().min(u64::MAX as u128) as u64,
            globals,
        }
    }
    pub fn limit(&self) -> Duration {
        Duration::from_millis(self.limit_ms)
    }
}

// ------------------------------------------------------------------ in the kernel

/// Serves a script's calls in the kernel, for one run.
pub(super) struct LocalBridge {
    script: ScriptConfig,
    router: Weak<Router>,
    handle: tokio::runtime::Handle,
    store: Arc<super::store::Store>,
    canceled: Arc<AtomicBool>,
    replies: Mutex<mpsc::Receiver<(u32, Value)>>,
    sender: mpsc::Sender<(u32, Value)>,
    tasks: Mutex<Vec<tokio::task::JoinHandle<()>>>,
    in_flight: Arc<AtomicUsize>,
    cookies: Arc<Mutex<http_client::CookieJar>>,
    posts: AtomicUsize,
    /// A trial run: what would take effect is noted there instead.
    trial: Option<Arc<super::trial::Trial>>,
}

impl LocalBridge {
    pub fn new(script: ScriptConfig, router: Weak<Router>, handle: tokio::runtime::Handle, store: Arc<super::store::Store>, canceled: Arc<AtomicBool>) -> Self {
        let (sender, replies) = mpsc::channel();
        LocalBridge {
            script,
            router,
            handle,
            store,
            canceled,
            replies: Mutex::new(replies),
            sender,
            tasks: Mutex::new(Vec::new()),
            in_flight: Arc::new(AtomicUsize::new(0)),
            cookies: Default::default(),
            posts: AtomicUsize::new(0),
            trial: None,
        }
    }
    pub fn trying(self, trial: Option<Arc<super::trial::Trial>>) -> Self {
        LocalBridge { trial, ..self }
    }
}

impl LocalBridge {
    /// Ends the run: its HTTP requests stop and its store writes are saved.
    pub fn finish(&self) {
        for task in self.tasks.lock().drain(..) {
            task.abort();
        }
        if let Err(e) = self.store.flush() {
            log::warn!("script store: {e:#}");
        }
    }
}

impl Bridge for LocalBridge {
    fn log(&self, level: &str, message: &str) {
        if self.trial.is_some() {
            return;
        }
        log::log!(target: &format!("script:{}", self.script.name), match level { "warn" => log::Level::Warn, "error" => log::Level::Error, _ => log::Level::Info }, "{message}");
    }

    fn store(&self, op: &str, key: &str, value: &str) -> String {
        let scope = &self.script.path;
        if op == "read" {
            let written = self.trial.as_ref().and_then(|trial| trial.written(key));
            return json!(written.unwrap_or_else(|| self.store.read(scope, key))).to_string();
        }
        let value = match serde_json::from_str::<Value>(value).ok() {
            Some(Value::String(v)) => Some(v),
            Some(Value::Null) => None,
            _ => return "false".into(),
        };
        let stored = match &self.trial {
            Some(trial) => trial.write(key, value),
            None => self.store.write(scope, key, value),
        };
        json!(stored.is_ok()).to_string()
    }

    fn notify(&self, payload: &str) -> String {
        if self.posts.fetch_add(1, Ordering::Relaxed) >= 50 {
            return "notification limit exceeded".into();
        }
        if let Some(trial) = &self.trial {
            return events::requested(&self.script, payload).map(|note| trial.notify(note)).err().map(|e| e.to_string()).unwrap_or_default();
        }
        events::post(&self.script, self.router.clone(), payload).err().map(|e| e.to_string()).unwrap_or_default()
    }

    fn cap(&self, operation: &str, args: &str) -> String {
        let args: Value = serde_json::from_str(args).unwrap_or(Value::Null);
        let value = (|| -> Result<Value> {
            if operation == "ungzip" {
                let bytes = http::patched_body(&args[0], 16 * 1024 * 1024)?;
                return Ok(json!(http::decoded_body(&bytes, Some("gzip"), 16 * 1024 * 1024)?));
            }
            let router = self.router.upgrade().ok_or_else(|| anyhow!("router unavailable"))?;
            let text = |i: usize| args[i].as_str().unwrap_or("");
            if let Some(answer) = self.trial.as_ref().and_then(|trial| trial.action(&router, operation, text(0), text(1))) {
                return Ok(json!(answer));
            }
            Ok(match operation {
                "geoip" => json!(text(0).parse().ok().and_then(|ip| router.country(ip))),
                "ipasn" => json!(text(0).parse().ok().and_then(|ip| router.asn_of(ip))),
                "ipaso" => json!(text(0).parse().ok().and_then(|ip| router.asn_organization(ip))),
                "network" => router.script_network(),
                "select" => json!(router.select(text(0), text(1)).is_ok()),
                "groups" => json!(router
                    .groups()
                    .into_iter()
                    .map(|g| json!({"name":g.name,"selected":g.selected,"policies":g.options.into_iter().map(|o| o.name).collect::<Vec<_>>()}))
                    .collect::<Vec<_>>()),
                "mode" => json!(router.mode().name()),
                "set-mode" => {
                    if let Some(mode) = crate::router::Mode::parse(text(0)) {
                        router.set_mode(mode);
                        json!(true)
                    } else {
                        json!(false)
                    }
                }
                "guard" => serde_json::from_str(&router.guard().status_json(&|p| router.guard_policy_nodes(p)))?,
                "retest" => {
                    json!(router.request_script_retest(text(0), &self.handle))
                }
                _ => json!(false),
            })
        })();
        value.unwrap_or(Value::Null).to_string()
    }

    fn http(&self, id: u32, method: String, options: String) {
        // The limit of requests in flight is kept here, where the requests run: the script can
        // drop its own callbacks (`__reply`), which must not free a slot while the request is
        // still going. A slot is released when the request has finished.
        if self.in_flight.fetch_add(1, Ordering::AcqRel) >= HTTP_IN_FLIGHT {
            self.in_flight.fetch_sub(1, Ordering::AcqRel);
            let _ = self.sender.send((id, json!({"error":"too many HTTP requests","response":null,"data":null})));
            return;
        }
        let noted = match self.trial.as_ref().map(|trial| (trial.clone(), trial.request(&method, &options))) {
            Some((_, Err(refusal))) => {
                self.in_flight.fetch_sub(1, Ordering::AcqRel);
                let _ = self.sender.send((id, json!({"error":refusal,"response":null,"data":null})));
                return;
            }
            Some((trial, Ok(request))) => Some((trial, request)),
            None => None,
        };
        let (tx, router, cookies, in_flight) = (self.sender.clone(), self.router.clone(), self.cookies.clone(), self.in_flight.clone());
        let task = self.handle.spawn(async move {
            let sent = || {
                if let Some((trial, request)) = &noted {
                    trial.sent(*request);
                }
            };
            let result = http_client::request(router, &method, &options, cookies, &sent).await;
            if let Some((trial, request)) = &noted {
                trial.answered(*request, &result);
            }
            in_flight.fetch_sub(1, Ordering::AcqRel);
            let _ = tx.send((id, result));
        });
        let mut tasks = self.tasks.lock();
        tasks.retain(|t| !t.is_finished());
        tasks.push(task);
    }

    fn poll(&self) -> Option<(u32, Value)> {
        self.replies.lock().try_recv().ok()
    }

    /// Set when the caller stops waiting (`ScriptHost::execute` is dropped) or the run is cancelled.
    fn stopped(&self) -> bool {
        self.canceled.load(Ordering::Acquire)
    }
}

// ------------------------------------------------------------------ the pipe protocol

/// Kernel to worker. Everything but `Start` names the run it belongs to; stale ones are dropped.
#[derive(Serialize, Deserialize, Debug)]
enum ToWorker {
    Start { run: u64, job: WorkerJob },
    Reply { run: u64, id: u64, value: String },
    Http { run: u64, id: u32, value: Value },
    Cancel { run: u64 },
}

/// Worker to kernel.
#[derive(Serialize, Deserialize, Debug)]
enum FromWorker {
    Ready,
    Log { level: String, message: String },
    Call { id: u64, op: String, a: String, b: String, c: String },
    Http { id: u32, method: String, options: String },
    Done { value: Value, run: ScriptRun },
}

/// The largest frame either side accepts: an HTTP body plus headers, with room to spare.
const MAX_FRAME: usize = 64 * 1024 * 1024;

fn write_frame(out: &mut (impl Write + ?Sized), message: &impl Serialize) -> Result<()> {
    let body = serde_json::to_vec(message)?;
    anyhow::ensure!(body.len() <= MAX_FRAME, "script message too large");
    out.write_all(&(body.len() as u32).to_be_bytes())?;
    out.write_all(&body)?;
    out.flush()?;
    Ok(())
}

fn read_frame<T: for<'de> Deserialize<'de>>(input: &mut impl Read) -> Result<T> {
    let mut length = [0u8; 4];
    input.read_exact(&mut length)?;
    let length = u32::from_be_bytes(length) as usize;
    anyhow::ensure!(length <= MAX_FRAME, "script message too large");
    let mut body = vec![0u8; length];
    input.read_exact(&mut body)?;
    Ok(serde_json::from_slice(&body)?)
}

// ------------------------------------------------------------------ the worker process

/// The bridge inside the worker: every call goes to the kernel and waits for its answer.
struct RemoteBridge {
    out: Arc<Mutex<Box<dyn Write + Send>>>,
    inbox: Arc<Mutex<mpsc::Receiver<ToWorker>>>,
    run: u64,
    canceled: Arc<AtomicU64>,
    pending: Mutex<VecDeque<(u32, Value)>>,
    next: AtomicU64,
    broken: AtomicBool,
}

impl RemoteBridge {
    fn send(&self, message: &FromWorker) {
        if write_frame(&mut **self.out.lock(), message).is_err() {
            self.broken.store(true, Ordering::Release);
        }
    }

    /// Takes what has arrived for this run: HTTP results are queued, the matching reply returned.
    fn receive(&self, wait: Option<u64>) -> Option<String> {
        let inbox = self.inbox.lock();
        loop {
            let message = match wait {
                Some(_) => match inbox.recv_timeout(Duration::from_millis(50)) {
                    Ok(message) => message,
                    Err(mpsc::RecvTimeoutError::Timeout) if !self.stopped() => continue,
                    Err(_) => {
                        if !self.stopped() {
                            self.broken.store(true, Ordering::Release);
                        }
                        return None;
                    }
                },
                None => match inbox.try_recv() {
                    Ok(message) => message,
                    Err(mpsc::TryRecvError::Empty) => return None,
                    Err(_) => {
                        self.broken.store(true, Ordering::Release);
                        return None;
                    }
                },
            };
            match message {
                ToWorker::Reply { run, id, value } if run == self.run && Some(id) == wait => return Some(value),
                ToWorker::Http { run, id, value } if run == self.run => self.pending.lock().push_back((id, value)),
                _ => {}
            }
        }
    }

    fn call(&self, op: &str, a: &str, b: &str, c: &str) -> String {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        self.send(&FromWorker::Call { id, op: op.into(), a: a.into(), b: b.into(), c: c.into() });
        self.receive(Some(id)).unwrap_or_default()
    }
}

impl Bridge for RemoteBridge {
    fn log(&self, level: &str, message: &str) {
        self.send(&FromWorker::Log { level: level.into(), message: message.into() });
    }
    fn store(&self, op: &str, key: &str, value: &str) -> String {
        self.call("store", op, key, value)
    }
    fn notify(&self, payload: &str) -> String {
        self.call("notify", payload, "", "")
    }
    fn cap(&self, operation: &str, args: &str) -> String {
        self.call("cap", operation, args, "")
    }
    fn http(&self, id: u32, method: String, options: String) {
        self.send(&FromWorker::Http { id, method, options });
    }
    fn poll(&self) -> Option<(u32, Value)> {
        if let Some(reply) = self.pending.lock().pop_front() {
            return Some(reply);
        }
        self.receive(None);
        self.pending.lock().pop_front()
    }
    fn stopped(&self) -> bool {
        self.canceled.load(Ordering::Acquire) == self.run || self.broken.load(Ordering::Acquire)
    }
}

/// The worker's loop over `input` and `output`: one run at a time until the kernel closes the pipe.
pub(super) fn serve(mut input: impl Read + Send + 'static, output: impl Write + Send + 'static, memory_mb: usize) {
    let out: Arc<Mutex<Box<dyn Write + Send>>> = Arc::new(Mutex::new(Box::new(output)));
    let canceled = Arc::new(AtomicU64::new(0));
    let (tx, inbox) = mpsc::channel::<ToWorker>();
    let reader_canceled = canceled.clone();
    std::thread::spawn(move || {
        while let Ok(message) = read_frame::<ToWorker>(&mut input) {
            if let ToWorker::Cancel { run } = message {
                reader_canceled.store(run, Ordering::Release);
                continue;
            }
            if tx.send(message).is_err() {
                break;
            }
        }
    });
    if write_frame(&mut **out.lock(), &FromWorker::Ready).is_err() {
        return;
    }
    let inbox = Arc::new(Mutex::new(inbox));
    let mut runtime: Option<rquickjs::Runtime> = None;
    let mut cache = std::collections::HashMap::new();
    loop {
        let message = match inbox.lock().recv() {
            Ok(message) => message,
            Err(_) => return,
        };
        let ToWorker::Start { run, job } = message else { continue };
        if job.kind == super::jq::KIND {
            let Output { value, run } = super::jq::serve(&job);
            if write_frame(&mut **out.lock(), &FromWorker::Done { value, run }).is_err() {
                return;
            }
            continue;
        }
        let rt = runtime.get_or_insert_with(|| {
            let rt = rquickjs::Runtime::new().expect("QuickJS runtime");
            rt.set_memory_limit(memory_mb * 1024 * 1024);
            rt.set_max_stack_size(512 * 1024);
            rt
        });
        let bridge = Arc::new(RemoteBridge {
            out: out.clone(),
            inbox: inbox.clone(),
            run,
            canceled: canceled.clone(),
            pending: Mutex::new(VecDeque::new()),
            next: AtomicU64::new(1),
            broken: AtomicBool::new(false),
        });
        let output = super::run(rt, &mut cache, &job, bridge.clone());
        let failed = output.run.error.is_some() || rt.is_job_pending();
        if bridge.broken.load(Ordering::Acquire) {
            return;
        }
        if write_frame(&mut **out.lock(), &FromWorker::Done { value: output.value, run: output.run }).is_err() {
            return;
        }
        if failed {
            runtime = None;
        }
    }
}

/// `sluice script-worker`: drop root, enter the sandbox, then serve the kernel on stdin/stdout.
pub fn worker_main() -> ! {
    if let Err(e) = confine() {
        let _ = writeln!(std::io::stderr(), "script worker: {e:#}");
        std::process::exit(3);
    }
    super::jq::watch();
    let memory_mb = std::env::var("SLUICE_SCRIPT_MEMORY_MB").ok().and_then(|v| v.parse().ok()).unwrap_or(32);
    serve(std::io::stdin(), std::io::stdout(), memory_mb);
    std::process::exit(0)
}

/// Gives up root (for the profile owner, or `nobody`) and enters a deny-all sandbox.
/// First it closes every descriptor it inherited besides its pipes: the sandbox only governs
/// what is opened later, and a descriptor the kernel left open (the utun, a listener, a
/// connection) would otherwise stay usable by a script that escaped the engine.
fn confine() -> Result<()> {
    close_inherited();
    unsafe {
        if libc::geteuid() == 0 {
            let uid = std::env::var("SLUICE_SCRIPT_UID").ok().and_then(|v| v.parse::<u32>().ok()).filter(|uid| *uid != 0).unwrap_or(u32::MAX - 1);
            let gid = {
                let pw = libc::getpwuid(uid);
                if pw.is_null() {
                    u32::MAX - 1
                } else {
                    (*pw).pw_gid
                }
            };
            if libc::setgroups(0, std::ptr::null()) != 0 || libc::setgid(gid) != 0 || libc::setuid(uid) != 0 {
                bail!("cannot drop root: {}", std::io::Error::last_os_error());
            }
            anyhow::ensure!(libc::geteuid() != 0 && libc::setuid(0) != 0, "root was not given up");
        }
    }
    #[cfg(target_os = "macos")]
    unsafe {
        extern "C" {
            fn sandbox_init(profile: *const libc::c_char, flags: u64, errorbuf: *mut *mut libc::c_char) -> libc::c_int;
        }
        // The pure-computation sandbox written out: nothing is allowed beyond the descriptors
        // already open (the pipes and stderr). Not the built-in named profile: on macOS 27 the
        // kernel kills any process that applies a named profile, inside `sandbox_init` itself
        // (every worker died with SIGKILL, namespace SANDBOX, and scripts fell back to
        // running in the kernel), while the same rules given as profile text apply.
        let mut error: *mut libc::c_char = std::ptr::null_mut();
        if sandbox_init(c"(version 1)(deny default)".as_ptr(), 0, &mut error) != 0 {
            let message = if error.is_null() { "unknown error".to_string() } else { std::ffi::CStr::from_ptr(error).to_string_lossy().into_owned() };
            bail!("cannot enter the sandbox: {message}");
        }
    }
    Ok(())
}

/// Closes descriptors 3 and up. Nothing in the worker has opened any yet (`worker_main` runs
/// first thing in `main`); the pipes to the kernel are 0 and 1, and 2 is the kernel's stderr.
fn close_inherited() {
    let limit = unsafe { libc::getdtablesize() }.clamp(3, 1 << 16);
    for fd in 3..limit {
        unsafe {
            libc::close(fd);
        }
    }
}

// ------------------------------------------------------------------ the kernel's side

static PROCESS_HOST: OnceLock<std::path::PathBuf> = OnceLock::new();

/// Run scripts in `sluice script-worker` children of this executable (the CLI kernel).
pub fn enable_process_host() {
    if let Ok(exe) = std::env::current_exe() {
        let _ = PROCESS_HOST.set(exe);
    }
}

pub(super) fn process_host() -> Option<&'static std::path::Path> {
    PROCESS_HOST.get().map(|p| p.as_path())
}

/// One worker process, used by one script thread.
pub(super) struct ProcessWorker {
    child: Option<std::process::Child>,
    input: Box<dyn Write + Send>,
    inbox: mpsc::Receiver<FromWorker>,
    runs: u64,
}

impl Drop for ProcessWorker {
    fn drop(&mut self) {
        if let Some(child) = &mut self.child {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

impl ProcessWorker {
    pub fn spawn(exe: &std::path::Path, uid: u32, memory_mb: usize) -> Result<Self> {
        let mut child = std::process::Command::new(exe)
            .arg("script-worker")
            .env_clear()
            .env("SLUICE_SCRIPT_UID", uid.to_string())
            .env("SLUICE_SCRIPT_MEMORY_MB", memory_mb.to_string())
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::inherit())
            .spawn()?;
        let input = Box::new(child.stdin.take().expect("piped stdin"));
        let output = child.stdout.take().expect("piped stdout");
        Self::over(Some(child), input, output)
    }

    /// A worker on given pipes; it is ready once it has said so.
    pub fn over(child: Option<std::process::Child>, input: Box<dyn Write + Send>, mut output: impl Read + Send + 'static) -> Result<Self> {
        let (tx, inbox) = mpsc::channel();
        std::thread::spawn(move || {
            while let Ok(message) = read_frame::<FromWorker>(&mut output) {
                if tx.send(message).is_err() {
                    break;
                }
            }
        });
        let mut worker = ProcessWorker { child, input, inbox, runs: 0 };
        match worker.inbox.recv_timeout(Duration::from_secs(5)) {
            Ok(FromWorker::Ready) => Ok(worker),
            Ok(other) => bail!("script worker did not start: {other:?}"),
            Err(_) => {
                let status = worker.child.as_mut().and_then(|c| c.try_wait().ok().flatten());
                bail!("script worker did not start{}", status.map(|s| format!(" ({s})")).unwrap_or_default())
            }
        }
    }

    /// Runs `job` in the worker, serving its calls with `bridge`. An error means the worker is
    /// no longer usable (it exited, broke the protocol or stopped answering) and must be replaced.
    pub fn execute(&mut self, job: WorkerJob, bridge: &LocalBridge) -> Result<Output> {
        self.runs += 1;
        let run = self.runs;
        let give_up = Instant::now() + job.limit() + Duration::from_secs(2);
        write_frame(&mut self.input, &ToWorker::Start { run, job })?;
        let mut cancel_sent = false;
        loop {
            match self.inbox.recv_timeout(Duration::from_millis(2)) {
                Ok(FromWorker::Done { value, run }) => return Ok(Output { value, run }),
                Ok(FromWorker::Log { level, message }) => bridge.log(&level, &message),
                Ok(FromWorker::Call { id, op, a, b, c }) => {
                    let value = match op.as_str() {
                        "store" => bridge.store(&a, &b, &c),
                        "notify" => bridge.notify(&a),
                        "cap" => bridge.cap(&a, &b),
                        _ => String::new(),
                    };
                    write_frame(&mut self.input, &ToWorker::Reply { run, id, value })?;
                }
                Ok(FromWorker::Http { id, method, options }) => bridge.http(id, method, options),
                Ok(FromWorker::Ready) => bail!("script worker restarted unexpectedly"),
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                Err(mpsc::RecvTimeoutError::Disconnected) => bail!("script worker exited"),
            }
            while let Some((id, value)) = bridge.poll() {
                write_frame(&mut self.input, &ToWorker::Http { run, id, value })?;
            }
            if !cancel_sent && bridge.stopped() {
                write_frame(&mut self.input, &ToWorker::Cancel { run })?;
                cancel_sent = true;
            }
            if Instant::now() > give_up {
                bail!("script worker stopped responding");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A descriptor the kernel left open (here a pipe without close-on-exec, as the utun was)
    /// is closed before a worker runs anything. The child is this test binary, running only
    /// this test with the descriptor number in the environment.
    #[test]
    fn a_worker_closes_the_descriptors_it_inherited() {
        if let Ok(fd) = std::env::var("SLUICE_TEST_INHERITED_FD") {
            let fd: i32 = fd.parse().unwrap();
            let before = unsafe { libc::fcntl(fd, libc::F_GETFD) } >= 0;
            close_inherited();
            let after = unsafe { libc::fcntl(fd, libc::F_GETFD) } >= 0;
            println!("inherited fd open before={before} after={after}");
            return;
        }
        let mut pipe = [0; 2];
        assert_eq!(unsafe { libc::pipe(pipe.as_mut_ptr()) }, 0);
        let output = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "script::worker::tests::a_worker_closes_the_descriptors_it_inherited", "--nocapture", "--test-threads=1"])
            .env("SLUICE_TEST_INHERITED_FD", pipe[0].to_string())
            .output()
            .unwrap();
        unsafe {
            libc::close(pipe[0]);
            libc::close(pipe[1]);
        }
        let text = String::from_utf8_lossy(&output.stdout);
        assert!(text.contains("inherited fd open before=true after=false"), "{text}");
    }

    /// A worker served on in-process pipes (the same loop `sluice script-worker` runs, without
    /// the sandbox), and a bridge whose router is gone.
    fn worker() -> (ProcessWorker, std::thread::JoinHandle<()>) {
        let (to_worker_read, to_worker_write) = std::io::pipe().unwrap();
        let (from_worker_read, from_worker_write) = std::io::pipe().unwrap();
        let thread = std::thread::spawn(move || serve(to_worker_read, from_worker_write, 32));
        (ProcessWorker::over(None, Box::new(to_worker_write), from_worker_read).unwrap(), thread)
    }

    fn job(source: &str, limit_ms: u64) -> (ScriptConfig, WorkerJob) {
        let mut script =
            ScriptConfig::parse(&format!("fixture=type=event,event-name=engine-started,script-path=fixture.js,timeout={}", limit_ms as f64 / 1000.0)).unwrap();
        script.source = Some(source.into());
        let job = WorkerJob::new(&script, json!({}));
        (script, job)
    }

    fn local(script: &ScriptConfig, store: &Arc<super::super::store::Store>) -> (LocalBridge, Arc<AtomicBool>) {
        let canceled = Arc::new(AtomicBool::new(false));
        (LocalBridge::new(script.clone(), Weak::new(), tokio::runtime::Handle::current(), store.clone(), canceled.clone()), canceled)
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_worker_runs_scripts_and_its_calls_are_served_by_the_kernel() {
        let store = super::super::store::Store::open(None, unsafe { libc::geteuid() });
        tokio::task::spawn_blocking(move || {
            let (mut worker, _thread) = worker();
            let (script, work) = job(
                "$persistentStore.write('from the worker','k'); $notification.post('worker-title','','body'); \
                $done({read: $persistentStore.read('k'), uncompressed: typeof $utils});",
                2000,
            );
            let (bridge, _) = local(&script, &store);
            let output = worker.execute(work, &bridge).unwrap();
            bridge.finish();
            assert_eq!(output.run.error, None, "{:?}", output.run);
            assert_eq!(output.value["read"], "from the worker");
            assert_eq!(store.read("fixture.js", "k").as_deref(), Some("from the worker"), "the kernel's store holds the write");
            assert!(events::notifications().as_array().unwrap().iter().any(|n| n["title"] == "worker-title"));

            // A runaway is stopped by the worker's own deadline; the worker carries on.
            let (script, work) = job("while(true){}", 100);
            let (bridge, _) = local(&script, &store);
            let output = worker.execute(work, &bridge).unwrap();
            assert_eq!(output.run.error.as_deref(), Some("script timed out"));
            let (script, work) = job("$done({again:true});", 2000);
            let (bridge, _) = local(&script, &store);
            assert_eq!(worker.execute(work, &bridge).unwrap().value["again"], true);

            // A caller that stops waiting cancels the run in the worker.
            let (script, work) = job("while(true){}", 10_000);
            let (bridge, canceled) = local(&script, &store);
            let stop = std::thread::spawn(move || {
                std::thread::sleep(Duration::from_millis(50));
                canceled.store(true, Ordering::Release);
            });
            let started = Instant::now();
            let output = worker.execute(work, &bridge).unwrap();
            stop.join().unwrap();
            assert!(output.run.error.is_some() && started.elapsed() < Duration::from_secs(2), "{:?}", output.run);
        })
        .await
        .unwrap();
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_worker_that_dies_is_reported_and_not_reused() {
        let store = super::super::store::Store::open(None, unsafe { libc::geteuid() });
        tokio::task::spawn_blocking(move || {
            let (to_worker_read, to_worker_write) = std::io::pipe().unwrap();
            let (from_worker_read, mut from_worker_write) = std::io::pipe().unwrap();
            // Says it is ready, then exits as a crashed engine would.
            let thread = std::thread::spawn(move || {
                write_frame(&mut from_worker_write, &FromWorker::Ready).unwrap();
                drop(to_worker_read);
            });
            let mut worker = ProcessWorker::over(None, Box::new(to_worker_write), from_worker_read).unwrap();
            thread.join().unwrap();
            let (script, work) = job("$done({});", 1000);
            let (bridge, _) = local(&script, &store);
            let error = worker.execute(work, &bridge).err().unwrap().to_string();
            assert!(error.contains("exited") || error.contains("pipe"), "{error}");
        })
        .await
        .unwrap();
    }

    #[test]
    fn frames_refuse_oversized_messages() {
        let mut huge = Vec::new();
        huge.extend_from_slice(&((MAX_FRAME as u32) + 1).to_be_bytes());
        assert!(read_frame::<FromWorker>(&mut huge.as_slice()).is_err());
    }
}
