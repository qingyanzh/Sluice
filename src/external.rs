//! A program the user runs as a node (`Name = external, exec="/path/program", args="…",
//! socks-port=1080`): Sluice starts it when the node is first used, waits for its SOCKS5
//! listener on 127.0.0.1, and sends the node's traffic there. What the program does past that
//! port (its protocol, its compatibility) is the user's.
//!
//! Only a profile's own lines (or the node library) may name one: subscriptions are read
//! leniently and refuse it, and modules may not add nodes at all, so nothing fetched from the
//! network can make Sluice run a program. The program runs as the core does (the profile's
//! owner when the helper started the core), in its own process group, which Sluice ends when
//! the node leaves the profile (`retain`, at every reload) and when the core exits
//! (`stop_all`). A core killed outright cannot end it; the next start finds the port taken
//! and uses that instance.

use std::collections::{HashMap, HashSet};
use std::process::{Child, Command, Stdio};
use std::sync::LazyLock;
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, ensure, Context, Result};
use log::{info, warn};
use parking_lot::Mutex;

/// How the node starts its program and where it listens.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Program {
    /// An absolute path to the executable.
    pub exec: String,
    pub args: Vec<String>,
    /// The program's SOCKS5 listener on 127.0.0.1.
    pub port: u16,
}

/// Set by the command-line core (`main`): only a process of its own may start programs. The
/// Network Extension's sandbox may not, and says so instead of failing obscurely.
static ALLOWED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

pub fn enable() {
    ALLOWED.store(true, std::sync::atomic::Ordering::Relaxed);
}

/// How long a started program has to open its port.
const READY: Duration = Duration::from_secs(10);
/// A program that exits sooner than this after starting is not started again right away.
const QUICK_EXIT: Duration = Duration::from_secs(5);

impl Program {
    pub fn parse(params: &mut HashMap<String, String>) -> Result<Self> {
        let exec = params.remove("exec").ok_or_else(|| anyhow!("external needs exec=<absolute path to the program>"))?;
        ensure!(exec.starts_with('/'), "external exec must be an absolute path");
        ensure!(!exec.contains('\0'), "invalid external exec");
        let args = params.remove("args").map(|a| split_args(&a)).transpose()?.unwrap_or_default();
        let port = params
            .remove("socks-port")
            .ok_or_else(|| anyhow!("external needs socks-port=<the program's SOCKS5 port on 127.0.0.1>"))?
            .parse::<u16>()
            .ok()
            .filter(|p| *p != 0)
            .ok_or_else(|| anyhow!("external socks-port must be 1–65535"))?;
        Ok(Self { exec, args, port })
    }

    pub fn parts(&self) -> Vec<String> {
        // Raw values: `ProxyDef::to_line` quotes those that need it.
        let mut parts = vec!["external".into(), format!("exec={}", self.exec)];
        if !self.args.is_empty() {
            parts.push(format!("args={}", self.args.iter().map(|a| join_arg(a)).collect::<Vec<_>>().join(" ")));
        }
        parts.push(format!("socks-port={}", self.port));
        parts
    }

    /// Starts the program unless it runs already, then waits for its port.
    pub async fn ensure(&self) -> Result<()> {
        if !ALLOWED.load(std::sync::atomic::Ordering::Relaxed) {
            bail!("external program nodes need the helper backend; the system extension cannot start programs");
        }
        let started = start(self)?;
        let deadline = Instant::now() + if started { READY } else { Duration::from_millis(200) };
        loop {
            if tokio::net::TcpStream::connect(("127.0.0.1", self.port)).await.is_ok() {
                return Ok(());
            }
            if Instant::now() >= deadline {
                break;
            }
            if let Some(status) = exited(self) {
                bail!("external program {} exited ({status}) before opening port {}", self.exec, self.port);
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        bail!("external program {} is not listening on 127.0.0.1:{}", self.exec, self.port)
    }
}

struct Running {
    child: Child,
    started: Instant,
}

impl Running {
    /// Observe exit without reaping: the group id must remain ours until Drop has
    /// signalled every descendant, including when a launcher exits before them.
    fn status(&self) -> std::io::Result<Option<std::process::ExitStatus>> {
        use std::os::unix::process::ExitStatusExt;
        let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
        let result = unsafe { libc::waitid(libc::P_PID, self.child.id(), &mut info, libc::WEXITED | libc::WNOHANG | libc::WNOWAIT) };
        if result != 0 {
            return Err(std::io::Error::last_os_error());
        }
        if info.si_signo == 0 {
            return Ok(None);
        }
        #[cfg(target_os = "macos")]
        let status = info.si_status;
        #[cfg(not(target_os = "macos"))]
        let status = unsafe { info.si_status() };
        let raw = match info.si_code {
            libc::CLD_EXITED => status << 8,
            libc::CLD_DUMPED => status | 0x80,
            _ => status,
        };
        Ok(Some(std::process::ExitStatus::from_raw(raw)))
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        // Its whole group: a launcher script and what it started.
        let pid = self.child.id() as libc::pid_t;
        unsafe {
            libc::killpg(pid, libc::SIGTERM);
        }
        let deadline = Instant::now() + Duration::from_millis(250);
        while Instant::now() < deadline {
            // Keep the child's identity reserved until the group has been signalled:
            // reaping early could let the OS reuse its PID for an unrelated group.
            std::thread::sleep(Duration::from_millis(10));
        }
        // Descendants may still hold the SOCKS port or output pipes even when the
        // group leader accepted TERM. End the entire owned group before reaping.
        unsafe {
            libc::killpg(pid, libc::SIGKILL);
        }
        let reap_deadline = Instant::now() + Duration::from_secs(2);
        loop {
            match self.child.try_wait() {
                Ok(Some(_)) => break,
                Ok(None) if Instant::now() < reap_deadline => std::thread::sleep(Duration::from_millis(10)),
                result => {
                    warn!("external program {pid} did not reap after KILL: {result:?}");
                    break;
                }
            }
        }
    }
}

static RUNNING: LazyLock<Mutex<HashMap<Program, Running>>> = LazyLock::new(Default::default);

/// Starts `program` when it is not running; true when it was started now.
fn start(program: &Program) -> Result<bool> {
    let mut running = RUNNING.lock();
    if let Some(r) = running.get_mut(program) {
        match r.status().with_context(|| format!("inspect external program {}", program.exec))? {
            None => return Ok(false),
            Some(status) if r.started.elapsed() < QUICK_EXIT => {
                bail!("external program {} exited ({status}) right after starting; not starting it again yet", program.exec);
            }
            _ => {
                let stale = running.remove(program);
                drop(running);
                drop(stale);
                // Another request may have started it while cleanup waited.
                return start(program);
            }
        }
    }
    let mut command = Command::new(&program.exec);
    command.args(&program.args).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
    std::os::unix::process::CommandExt::process_group(&mut command, 0);
    // The core blocks SIGINT/SIGTERM/SIGHUP for its own signal thread; a program must not
    // inherit that, or ending its group would not end it.
    unsafe {
        std::os::unix::process::CommandExt::pre_exec(&mut command, || {
            let mut none: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&mut none);
            if libc::pthread_sigmask(libc::SIG_SETMASK, &none, std::ptr::null_mut()) != 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = command.spawn().with_context(|| format!("start external program {}", program.exec))?;
    let name = std::path::Path::new(&program.exec).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    for (stream, error) in [
        (child.stdout.take().map(|s| Box::new(s) as Box<dyn std::io::Read + Send>), false),
        (child.stderr.take().map(|s| Box::new(s) as Box<dyn std::io::Read + Send>), true),
    ] {
        let Some(stream) = stream else { continue };
        let name = name.clone();
        std::thread::spawn(move || {
            use std::io::BufRead;
            for line in std::io::BufReader::new(stream).lines().map_while(Result::ok) {
                if error {
                    warn!("external {name}: {line}")
                } else {
                    info!("external {name}: {line}")
                }
            }
        });
    }
    info!("external program {} started (pid {}), SOCKS5 on 127.0.0.1:{}", program.exec, child.id(), program.port);
    running.insert(program.clone(), Running { child, started: Instant::now() });
    Ok(true)
}

fn exited(program: &Program) -> Option<std::process::ExitStatus> {
    RUNNING.lock().get(program).and_then(|r| r.status().ok().flatten())
}

/// Ends the programs no node of the new profile names.
pub fn retain(programs: &HashSet<&Program>) {
    let stale: Vec<Running> = {
        let mut running = RUNNING.lock();
        let keys: Vec<Program> = running.keys().filter(|p| !programs.contains(p)).cloned().collect();
        keys.into_iter().filter_map(|k| running.remove(&k)).collect()
    };
    for r in stale {
        info!("external program {} stopped: no node uses it", r.child.id());
    }
}

/// Ends every program (the core is exiting).
pub fn stop_all() {
    let all: Vec<Running> = RUNNING.lock().drain().map(|(_, r)| r).collect();
    drop(all);
}

/// Arguments as a shell would split them: spaces separate, double or single quotes keep
/// spaces, a backslash escapes the next character. No expansion of any kind.
pub fn split_args(text: &str) -> Result<Vec<String>> {
    let mut out = Vec::new();
    let (mut current, mut quote, mut has) = (String::new(), None::<char>, false);
    let mut chars = text.chars();
    while let Some(c) = chars.next() {
        match (c, quote) {
            ('\\', q) if q != Some('\'') => {
                current.push(chars.next().ok_or_else(|| anyhow!("args end with a backslash"))?);
                has = true;
            }
            (c @ ('"' | '\''), None) => {
                quote = Some(c);
                has = true;
            }
            (c, Some(q)) if c == q => quote = None,
            (c, None) if c.is_whitespace() => {
                if has {
                    out.push(std::mem::take(&mut current));
                    has = false;
                }
            }
            (c, _) => {
                current.push(c);
                has = true;
            }
        }
    }
    ensure!(quote.is_none(), "unterminated quote in args");
    if has {
        out.push(current);
    }
    Ok(out)
}

fn join_arg(arg: &str) -> String {
    if !arg.is_empty() && !arg.chars().any(|c| c.is_whitespace() || matches!(c, '"' | '\'' | '\\')) {
        return arg.to_string();
    }
    format!("'{}'", arg.replace('\'', "'\\''"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stopping_reaps_a_program_that_ignores_term() {
        use std::io::BufRead;
        let mut command = Command::new("/bin/sh");
        command.args(["-c", "trap '' TERM; echo ready; while :; do sleep 1; done"]).stdout(Stdio::piped()).stderr(Stdio::null());
        std::os::unix::process::CommandExt::process_group(&mut command, 0);
        let mut child = command.spawn().unwrap();
        let pid = child.id() as libc::pid_t;
        // A real readiness message proves TERM was ignored before Drop runs.
        let mut ready = String::new();
        std::io::BufReader::new(child.stdout.take().unwrap()).read_line(&mut ready).unwrap();
        assert_eq!(ready.trim(), "ready");
        let before = Instant::now();
        drop(Running { child, started: before });
        let alive = unsafe { libc::kill(pid, 0) } == 0;
        // Always reclaim the test process, also when the pre-fix assertion fails.
        unsafe {
            libc::killpg(pid, libc::SIGKILL);
            libc::waitpid(pid, std::ptr::null_mut(), 0);
        }
        assert!(!alive, "retired programs must be terminated and reaped, even if TERM is ignored");
        assert!(before.elapsed() < Duration::from_secs(3));
    }

    #[test]
    fn args_split_like_a_shell_without_expansion() {
        assert_eq!(split_args(r#"-c "/a b/conf.json" --x='y z' $HOME \"q\""#).unwrap(), ["-c", "/a b/conf.json", "--x=y z", "$HOME", "\"q\""]);
        assert_eq!(split_args("  ").unwrap(), Vec::<String>::new());
        assert_eq!(split_args("''").unwrap(), [""]);
        assert!(split_args("\"open").is_err());
        for args in [vec!["-c", "/a b/conf.json", "it's", ""], vec!["plain"]] {
            let joined = args.iter().map(|a| join_arg(a)).collect::<Vec<_>>().join(" ");
            assert_eq!(split_args(&joined).unwrap(), args, "{joined}");
        }
    }

    #[test]
    fn a_program_needs_an_absolute_path_and_a_port() {
        let mut p: HashMap<String, String> =
            [("exec", "/usr/local/bin/tool"), ("args", "-c conf.json"), ("socks-port", "1080")].into_iter().map(|(k, v)| (k.into(), v.into())).collect();
        let program = Program::parse(&mut p).unwrap();
        assert_eq!(program, Program { exec: "/usr/local/bin/tool".into(), args: vec!["-c".into(), "conf.json".into()], port: 1080 });
        assert!(p.is_empty());
        for bad in [vec![("exec", "tool"), ("socks-port", "1080")], vec![("exec", "/bin/tool")], vec![("exec", "/bin/tool"), ("socks-port", "0")]] {
            let mut p: HashMap<String, String> = bad.into_iter().map(|(k, v)| (k.into(), v.into())).collect();
            assert!(Program::parse(&mut p).is_err());
        }
    }

    #[test]
    fn only_a_profiles_own_line_may_name_a_program() {
        let line = r#"Tool = external, exec="/opt/tool/bin/tool", args="-c '/a b/c.json'", socks-port=7890"#;
        let (name, def) = crate::config::parse_proxy(line).unwrap();
        let crate::config::ProxyDef::External(program) = &def else { panic!("{def:?}") };
        assert_eq!(program.args, ["-c", "/a b/c.json"]);
        assert_eq!(def.endpoint().to_string(), "127.0.0.1:7890");
        let (_, again) = crate::config::parse_proxy(&def.to_line(&name)).unwrap();
        assert!(matches!(again, crate::config::ProxyDef::External(p) if &p == program));
        assert!(crate::config::parse_subscription_proxy(line).is_err(), "nothing fetched may run a program");
        // Pasted into 添加节点: left out, under its own reason (the app points to its form).
        let pasted = crate::subscription::manual_nodes(line);
        assert!(pasted.nodes.is_empty());
        assert_eq!(pasted.skipped.iter().map(|s| s.key.as_str()).collect::<Vec<_>>(), ["node-type:external"]);
        assert!(crate::config::parse_proxy("T = external, exec=/bin/t, socks-port=1, extra=1").is_err());
        let (_, no_udp) = crate::config::parse_proxy("T = external, exec=/bin/t, socks-port=1, udp=false").unwrap();
        assert!(!no_udp.udp_enabled());
    }

    #[tokio::test]
    async fn the_programs_own_connections_leave_directly() {
        let cfg = crate::config::Config::parse("[Proxy]\nTool = external, exec=/bin/sh, socks-port=7890\n[Proxy Group]\nP = select, Tool\n[Rule]\nFINAL,P\n")
            .unwrap();
        let router = crate::router::Router::new(&cfg).unwrap();
        let target = crate::util::Target::new("server.example", 443);
        let owner = |path: &str| crate::process::Owner { pid: 1, name: "x".into(), path: Some(path.into()) };
        let program = std::fs::canonicalize("/bin/sh").unwrap().to_string_lossy().into_owned();
        let own = router.decide_with(&target, &crate::rule::ConnInfo::default().with_owner(owner(&program))).await.unwrap();
        assert_eq!((own.rule.as_str(), own.outbound.as_str()), ("EXTERNAL-PROGRAM", "DIRECT"), "through itself would loop");
        let other = router.decide_with(&target, &crate::rule::ConnInfo::default().with_owner(owner("/usr/bin/curl"))).await.unwrap();
        assert_eq!(other.outbound, "Tool");
    }

    #[test]
    fn a_program_is_only_ever_a_chains_first_hop() {
        let base = "[Proxy]\nTool = external, exec=/bin/sh, socks-port=7890\nHK = socks5, hk.example, 1080\n[Proxy Group]\n";
        assert!(crate::router::Router::new(&crate::config::Config::parse(&format!("{base}C = relay, Tool, HK\n[Rule]\nFINAL,C\n")).unwrap()).is_ok());
        let error = crate::router::Router::new(&crate::config::Config::parse(&format!("{base}C = relay, HK, Tool\n[Rule]\nFINAL,C\n")).unwrap())
            .err()
            .expect("refused");
        assert!(format!("{error:#}").contains("first hop"), "{error:#}");
    }

    #[tokio::test]
    async fn the_program_starts_on_first_use_and_stops_with_the_profile() {
        enable();
        // A stand-in program: a tiny listener on a free port (python3 is on every Mac with the CLT).
        let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let program = Program { exec: "/usr/bin/python3".into(), args: vec!["-I".into(), "-c".into(),
            format!("import socket,time;s=socket.socket();s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);s.bind(('127.0.0.1',{port}));s.listen();time.sleep(60)")], port };
        // A Mac's first python3 (the tools' shim finding it) can take longer than a program is given to
        // listen: a busy CI runner did (12-21). What is tested here is the start, not that.
        let _ = std::process::Command::new("/usr/bin/python3").args(["-I", "-c", "import socket, time"]).status();
        // As the core does: SIGTERM blocked in the thread that starts the program.
        unsafe {
            let mut set: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&mut set);
            libc::sigaddset(&mut set, libc::SIGTERM);
            libc::pthread_sigmask(libc::SIG_BLOCK, &set, std::ptr::null_mut());
        }
        program.ensure().await.unwrap();
        let pid = RUNNING.lock().get(&program).map(|r| r.child.id()).unwrap();
        program.ensure().await.unwrap();
        assert_eq!(RUNNING.lock().get(&program).map(|r| r.child.id()), Some(pid), "a running program is not started again");
        retain(&HashSet::new());
        assert!(!RUNNING.lock().contains_key(&program));
        for _ in 0..50 {
            if unsafe { libc::kill(pid as libc::pid_t, 0) } != 0 {
                break;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        let mut status = 0;
        unsafe {
            libc::waitpid(pid as libc::pid_t, &mut status, libc::WNOHANG);
        }
        assert!(tokio::net::TcpStream::connect(("127.0.0.1", port)).await.is_err(), "the program ended with its node");

        let failing = Program { exec: "/usr/bin/false".into(), args: Vec::new(), port };
        assert!(failing.ensure().await.is_err());
        stop_all();
    }
}
