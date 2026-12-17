//! Diagnostics: rotating log files, crash reports and the `sluice diag export` bundle.
//!
//! Everything that leaves the machine through a bundle goes through [`redact`] first:
//! passwords, UUIDs, keys, tokens, share links and subscription URLs are masked.

use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::OnceLock;
use parking_lot::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{bail, Context, Result};
use regex::{Captures, Regex};

/// The version the core reports in crash reports, UA strings and handshakes. `build.rs`
/// stamps `SLUICE_VERSION` from the release version (`scripts/build-app.sh`), falling back
/// to the Cargo.toml version in a plain build, so the core always matches the shipped app.
pub const VERSION: &str = env!("SLUICE_VERSION");

static STARTED_MS: std::sync::OnceLock<u64> = std::sync::OnceLock::new();
/// Marks when this core started (`sluice run`, the tunnel's start); the first call counts.
pub fn mark_started() { STARTED_MS.get_or_init(crate::live::now_ms); }
/// When this core started, in Unix milliseconds (`GET /v1/status`: the activity page's 运行时长).
pub fn started_ms() -> u64 { *STARTED_MS.get_or_init(crate::live::now_ms) }
const LOG_NAME: &str = "sluice.log";
const LOG_MAX_BYTES: u64 = 10 * 1024 * 1024;
const LOG_KEEP: usize = 5;
const MASK: &str = "[REDACTED]";

/// `~/Library/Logs/Sluice`, or `$SLUICE_LOG_DIR`. Under sudo it is the invoking user's.
pub fn log_dir() -> PathBuf {
    if let Some(d) = std::env::var_os("SLUICE_LOG_DIR") {
        return PathBuf::from(d);
    }
    let home = match std::env::var("SUDO_USER") {
        Ok(u) if crate::sysnet::is_root() && !u.is_empty() => PathBuf::from("/Users").join(u),
        _ => std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("/tmp")),
    };
    home.join("Library/Logs/Sluice")
}

fn crash_dir() -> PathBuf {
    log_dir().join("crashes")
}

fn now_secs() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// A log file that rolls `sluice.log` → `sluice.1.log` … `sluice.<keep>.log` past `max_bytes`,
/// and copies every line to stderr so the app's pipe still sees it.
pub struct RotatingLog {
    dir: PathBuf,
    max_bytes: u64,
    keep: usize,
    file: Option<File>,
    size: u64,
    /// When the open file was last checked for having been deleted.
    checked: std::time::Instant,
}

impl RotatingLog {
    pub fn open(dir: &Path, max_bytes: u64, keep: usize) -> io::Result<Self> {
        fs::create_dir_all(dir)?;
        let mut log = RotatingLog { dir: dir.to_path_buf(), max_bytes: max_bytes.max(1), keep, file: None, size: 0, checked: std::time::Instant::now() };
        log.reopen()?;
        Ok(log)
    }

    fn path(&self, n: usize) -> PathBuf {
        if n == 0 {
            self.dir.join(LOG_NAME)
        } else {
            self.dir.join(format!("sluice.{n}.log"))
        }
    }

    fn reopen(&mut self) -> io::Result<()> {
        let file = open_log(&self.path(0))?;
        readable_by_all(&file);
        self.size = file.metadata()?.len();
        self.file = Some(file);
        Ok(())
    }

    fn rotate(&mut self) -> io::Result<()> {
        self.file = None;
        // `remove_file` and `rename` act on a symlink itself, never on what it points to.
        let _ = fs::remove_file(self.path(self.keep));
        for n in (0..self.keep).rev() {
            let _ = fs::rename(self.path(n), self.path(n + 1));
        }
        self.reopen()
    }

    /// A cleanup tool may delete the log (or its folder) while Sluice runs: every write would
    /// then go to a file no one can read. At most every few seconds, a deleted file (no links
    /// left) is replaced with a new one in a recreated folder.
    fn reopen_if_deleted(&mut self) -> io::Result<()> {
        if self.checked.elapsed() < std::time::Duration::from_secs(5) { return Ok(()); }
        self.checked = std::time::Instant::now();
        use std::os::unix::fs::MetadataExt;
        let deleted = self.file.as_ref().is_none_or(|f| f.metadata().map_or(true, |m| m.nlink() == 0));
        if deleted {
            fs::create_dir_all(&self.dir)?;
            self.reopen()?;
        }
        Ok(())
    }

    fn write_file(&mut self, buf: &[u8]) -> io::Result<()> {
        self.reopen_if_deleted()?;
        let mut offset = 0;
        while offset < buf.len() {
            if self.size >= self.max_bytes { self.rotate()?; }
            let count = (buf.len() - offset).min((self.max_bytes - self.size).min(usize::MAX as u64) as usize);
            if let Some(f) = self.file.as_mut() {
                f.write_all(&buf[offset..offset + count])?;
                self.size += count as u64;
            }
            offset += count;
        }
        Ok(())
    }
}

impl Write for RotatingLog {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let _ = io::stderr().write_all(buf);
        // A full disk must not take the proxy down: the stderr copy is enough then.
        let _ = self.write_file(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        let _ = io::stderr().flush();
        self.file.as_mut().map_or(Ok(()), |f| f.flush())
    }
}

/// Opens the log for appending without following a symlink at `path`, and only if it is a
/// regular file owned by us: as root (enhanced mode) the log dir is user-writable, and a
/// planted link or hard link must not make root append to another file. Anything else
/// there is removed and a fresh file created.
fn open_log(path: &Path) -> io::Result<File> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    let open = || OpenOptions::new().create(true).append(true).mode(0o644).custom_flags(libc::O_NOFOLLOW).open(path);
    let ok = |f: &File| f.metadata().is_ok_and(|m| m.is_file() && m.uid() == unsafe { libc::geteuid() } && m.nlink() == 1);
    if let Ok(f) = open() {
        if ok(&f) {
            return Ok(f);
        }
    }
    let _ = fs::remove_file(path);
    let f = OpenOptions::new().create_new(true).append(true).mode(0o644).custom_flags(libc::O_NOFOLLOW).open(path)?;
    if !ok(&f) {
        return Err(io::Error::other("log file is not a private regular file"));
    }
    Ok(f)
}

/// Files written as root (enhanced mode) stay readable for the user's app and exports.
/// Works on the open file, so it can't be redirected through a symlink.
fn readable_by_all(file: &File) {
    use std::os::unix::fs::PermissionsExt;
    let _ = file.set_permissions(fs::Permissions::from_mode(0o644));
}

/// env_logger to stderr plus the rotating file; falls back to stderr only.
pub fn init_logging(level: &str) {
    let mut b = env_logger::Builder::from_env(env_logger::Env::default().default_filter_or(format!("sluice={level}")));
    b.format_target(false);
    match RotatingLog::open(&log_dir(), LOG_MAX_BYTES, LOG_KEEP) {
        Ok(f) => {
            b.target(env_logger::Target::Pipe(Box::new(f)));
        }
        Err(e) => eprintln!("warning: no log file in {}: {e}", log_dir().display()),
    }
    let logger = b.build();
    log::set_max_level(logger.filter());
    // Wrapped so `/v1/events` subscribers get log lines too.
    let _ = log::set_boxed_logger(Box::new(crate::live::EventLogger(logger)));
}

static CRASH_CONFIG: OnceLock<Mutex<Option<String>>> = OnceLock::new();

/// Remembers which config a crash report should summarize.
pub fn set_crash_config(path: &str) {
    *CRASH_CONFIG.get_or_init(Default::default).lock() = Some(path.to_string());
}

fn is_closed_output(payload: &(dyn std::any::Any + Send)) -> bool {
    let message = payload.downcast_ref::<String>().map(String::as_str)
        .or_else(|| payload.downcast_ref::<&str>().copied()).unwrap_or_default();
    (message.starts_with("failed printing to stdout:") || message.starts_with("failed printing to stderr:"))
        // The reader is gone: broken pipe, closed descriptor, a terminal that went away
        // (EIO, ENXIO) or a disconnected socket. A full disk and the like stay crashes.
        && ["(os error 32)", "(os error 9)", "(os error 5)", "(os error 6)", "(os error 57)"].iter().any(|code| message.ends_with(code))
}

/// Chains a hook that writes `crashes/crash-<time>.txt` before the default panic output.
pub fn install_panic_hook() {
    let default = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let msg = info.to_string();
        // `println!`/`eprintln!` panic when the output pipe is closed (the app quit,
        // cancelled or superseded the request). A closed output pipe is a normal end,
        // not a crash: exit quietly — no report, and no second panic from this hook's
        // own stderr write that would otherwise abort the process (the SIGABRT dumps).
        if is_closed_output(info.payload()) {
            std::process::exit(0);
        }
        let config = CRASH_CONFIG.get().and_then(|m| m.lock().clone());
        let report = crash_report(&msg, config.as_deref());
        match write_crash(&report) {
            Ok(p) => { let mut err = io::stderr(); let _ = writeln!(err, "crash report written to {}", p.display()); }
            Err(e) => { let mut err = io::stderr(); let _ = writeln!(err, "couldn't write crash report: {e}"); }
        }
        default(info);
    }));
}

fn crash_report(panic: &str, config: Option<&str>) -> String {
    let thread = std::thread::current();
    let mut r = format!(
        "Sluice crash report\nversion: {}\ntime: {} (unix)\nos: {}\nthread: {}\n\npanic: {}\n\nbacktrace:\n{}\n",
        version_line(),
        now_secs(),
        std::env::consts::OS,
        thread.name().unwrap_or("<unnamed>"),
        redact(panic),
        std::backtrace::Backtrace::force_capture(),
    );
    r.push_str(&config_summary(config));
    r
}

fn write_crash(report: &str) -> io::Result<PathBuf> {
    let dir = crash_dir();
    fs::create_dir_all(&dir)?;
    let path = dir.join(format!("crash-{}-{}.txt", now_secs(), std::process::id()));
    use std::os::unix::fs::OpenOptionsExt;
    let mut f = OpenOptions::new().write(true).create_new(true).mode(0o644).custom_flags(libc::O_NOFOLLOW).open(&path)?;
    f.write_all(report.as_bytes())?;
    readable_by_all(&f);
    Ok(path)
}

fn version_line() -> String {
    match option_env!("SLUICE_GIT_REV") {
        Some(rev) => format!("sluice {VERSION} ({rev})"),
        None => format!("sluice {VERSION}"),
    }
}

/// Counts and the redacted text of the config, for crash reports.
fn config_summary(path: Option<&str>) -> String {
    let Some(path) = path else { return "config: none\n".into() };
    let text = match fs::read_to_string(path) {
        Ok(t) => t,
        Err(e) => return format!("config: {path} (unreadable: {e})\n"),
    };
    let counts = match crate::config::Config::parse(&text) {
        Ok(c) => format!("{} proxies, {} groups, {} rules", c.proxies.len(), c.groups.len(), c.rules.len()),
        Err(e) => format!("parse error: {e:#}"),
    };
    format!("config: {path} ({counts})\n\n--- config (redacted) ---\n{}\n", redact(&text))
}

// MARK: redaction

/// Schemes whose whole body is a credential (share links).
const LINK_SCHEMES: &[&str] =
    &["ss", "ssr", "vmess", "vless", "trojan", "hysteria", "hysteria2", "hy2", "tuic", "socks", "socks5", "anytls", "wireguard"];

fn url_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r#"\b([A-Za-z][A-Za-z0-9+.-]*)://([^\s,"'<>|\\`]*)"#).unwrap())
}

/// `key=value`, `key: value`, `"key":"value"` where the key names a secret. An unquoted
/// value runs to the next comma or the end of the line, as in a config line: native
/// passwords may contain `[`, `&`, `;`, `|` or spaces, and none of it may stay visible.
fn kv_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(
            r#"(?i)([A-Za-z0-9_-]*(?:pass|secret|token|uuid|key|psk|auth|user|p12|sign|cookie|credential|short-?id|\bsid\b|pbk)[A-Za-z0-9_-]*)(["']?[ \t]*[:=][ \t]*)("(?:\\[^\n]|[^"\\\n])*"|'(?:''|\\[^\n]|[^'\\\n])*'|(?:Bearer |Basic )?[^,"'\n}]*[^\s,"'\n}])"#,
        )
        .unwrap()
    })
}

/// `header-add Authorization "Bearer …"` / `header-replace Cookie …` in `[Header Rewrite]`:
/// the header name and value are separated by whitespace, not `:` or `=`.
fn header_rewrite_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r#"(?i)(\bheader-(?:add|replace|replace-regex)[ \t]+(?:proxy-)?(?:authorization|cookie|set-cookie|x-api-key|[a-z0-9-]*(?:token|secret|auth|key)[a-z0-9-]*)[ \t]+)("[^"\n]*"|[^\s]+)"#).unwrap())
}

fn uuid_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b").unwrap())
}

/// URL path segments that look like words (`dns-query`, `generate_204`), not tokens.
fn harmless_segment(s: &str) -> bool {
    static RE: OnceLock<Regex> = OnceLock::new();
    // Lowercase only: endpoint names are words (`dns-query`, `generate_204`), while a
    // mixed-case run of letters is far more likely an access token (`/link/AbCdEfGh…`).
    let re = RE.get_or_init(|| Regex::new(r"^(?:[a-z._~-]{0,24}|[a-z._-]{1,20}\d{1,3}|v\d)$").unwrap());
    re.is_match(s)
}

fn redact_url(scheme: &str, rest: &str) -> String {
    let lower = scheme.to_ascii_lowercase();
    if LINK_SCHEMES.contains(&lower.as_str()) {
        return format!("{scheme}://{MASK}");
    }
    if lower == "file" {
        return format!("{scheme}://{rest}");
    }
    let (authority, tail) = match rest.find(['/', '?', '#']) {
        Some(i) => rest.split_at(i),
        None => (rest, ""),
    };
    let host = match url::Url::parse(&format!("{scheme}://{authority}/")) {
        Ok(u) => {
            let host = u.host_str().unwrap_or_default();
            let port = u.port().map(|p| format!(":{p}")).unwrap_or_default();
            format!("{}{port}", private_host(host))
        }
        Err(_) => MASK.to_string(),
    };
    let (path, extra) = match tail.find(['?', '#']) {
        Some(i) => tail.split_at(i),
        None => (tail, ""),
    };
    let path = if path.split('/').all(harmless_segment) { path.to_string() } else { format!("/{MASK}") };
    let extra = if extra.is_empty() { String::new() } else { format!("{}{MASK}", &extra[..1]) };
    format!("{scheme}://{host}{path}{extra}")
}

/// Keep a stable short identifier and only the final public DNS label. Keeping less
/// than a full multi-label public suffix also avoids exposing private suffix tenants.
fn private_host(host: &str) -> String {
    use sha2::{Digest, Sha256};
    static MASKED: OnceLock<Regex> = OnceLock::new();
    if MASKED.get_or_init(|| Regex::new(r"^host-[0-9a-f]{8}\.[a-z]+$").unwrap()).is_match(host) {
        return host.to_string();
    }
    // One host, one placeholder (VM round 14: a subscription's error showed two for one host):
    // the same name written as a URL's host (lower case, IDNA) or as the error text writes it
    // (any case, a trailing dot, Unicode) hashes the same.
    let host = host.trim_matches(['[', ']']).trim_end_matches('.').to_lowercase();
    // This Mac's own addresses are no one's secret and stay readable, in a URL and in the error
    // text alike, so the two always agree (VM round 15: “http://host-12ca17b4.invalid:1/…
    // to 127.0.0.1:1”).
    if host == "localhost" || host.parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback()) { return host; }
    let host = match url::Host::parse(&host) {
        Ok(url::Host::Domain(domain)) => domain,
        _ => host,
    };
    let hash = hex::encode(Sha256::digest(host.as_bytes()));
    if host.parse::<std::net::IpAddr>().is_ok() || !host.contains('.') {
        format!("host-{}.invalid", &hash[..8])
    } else {
        format!("host-{}.{}", &hash[..8], host.rsplit('.').next().unwrap())
    }
}

/// A `server:` field counts only as a key: at a line's start (YAML), after `{` or `,` (JSON, flow
/// maps). The core's own words “download server: tcp connect error …” once made “tcp” a server
/// and gave it a placeholder of its own (VM round 15: two placeholders for one host).
fn proxy_servers(text: &str) -> Vec<String> {
    static RE: OnceLock<Regex> = OnceLock::new();
    // INI lines and YAML/JSON server fields, even in incomplete configs.
    let re = RE.get_or_init(|| Regex::new(
        r#"(?im)^\s*[^\n=]+?=\s*(?:ss|ssr|shadowsocksr|trojan|vmess|vless|hysteria|hysteria2|hy2|anytls|tuic|tuic-v5|juicity|mieru|wireguard|snell|ssh|masque|trust-tunnel|trusttunnel|socks5|socks5-tls|http|https|http2)\s*,\s*([^,\s]+)|(?:^\s*|[{,]\s*)["']?server["']?\s*:\s*["']?([^\s,"'}]+)"#
    ).unwrap());
    re.captures_iter(text).filter_map(|c| c.get(1).or_else(|| c.get(2))).map(|m| m.as_str().to_string()).collect()
}

fn redact_servers(text: &str, servers: &[String]) -> String {
    let mut servers = servers.to_vec();
    servers.sort_unstable();
    servers.dedup();
    servers.sort_by_key(|s| std::cmp::Reverse(s.len()));
    let mut out = text.to_string();
    for server in servers.into_iter().filter(|s| !s.is_empty()) {
        // Literal matching also removes occurrences in SNI, error messages and bare log endpoints.
        let re = Regex::new(&format!("(?i){}", regex::escape(&server))).unwrap();
        let replacement = private_host(&server);
        let host_char = |c: char| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_');
        out = re.replace_all(&out, |c: &Captures| {
            let m = c.get(0).unwrap();
            let before = out[..m.start()].chars().next_back();
            let after = out[m.end()..].chars().next();
            if before.is_some_and(host_char) || after.is_some_and(host_char) {
                m.as_str().to_string()
            } else {
                replacement.clone()
            }
        }).into_owned();
    }
    out
}

/// All hosts known from the profile and locally cached subscriptions. Never fetches.
fn bundle_servers(config: Option<&str>) -> Vec<String> {
    let Some(path) = config else { return Vec::new() };
    let Ok(bytes) = read_nofollow(Path::new(path)) else { return Vec::new() };
    let base = Path::new(path).parent().unwrap_or(Path::new("."));
    let cache = crate::resource_cache::directory_for_profile(Path::new(path)).ok();
    let mut servers = Vec::new();
    let mut sources = vec![bytes];
    if let Ok(library) = read_nofollow(&base.join(crate::subscription::NODE_LIBRARY_FILE)) { sources.push(library); }
    for bytes in sources {
        let text = String::from_utf8_lossy(&bytes);
        servers.extend(proxy_servers(&text));
        let Ok(cfg) = crate::config::Config::parse(&text) else { continue };
        let locations = cfg.providers.iter().map(|p| (p.path.as_str(), p.user_agent.as_deref()));
        for (source, user_agent) in locations {
            let source_path = if source.starts_with("https://") || source.starts_with("http://") {
                if let Ok(url) = url::Url::parse(source) {
                    if let Some(host) = url.host_str() { servers.push(host.to_string()); }
                }
                let Some(cache) = &cache else { continue };
                let name = crate::ruleset::cache_path(source, user_agent);
                let Some(name) = name.file_name() else { continue };
                cache.join(name)
            } else if source.starts_with("file://") {
                let Some(path) = url::Url::parse(source).ok().and_then(|u| u.to_file_path().ok()) else { continue };
                path
            } else {
                base.join(source)
            };
            if let Ok(bytes) = read_nofollow(&source_path) {
                for (_, def) in crate::subscription::parse(&String::from_utf8_lossy(&bytes)).0 {
                    if matches!(def.underlying(), crate::config::ProxyDef::Direct(_)) { continue; }
                    let target = def.endpoint();
                    servers.push(match target.host { crate::util::Host::Domain(d) => d, crate::util::Host::Ip(ip) => ip.to_string() });
                }
            }
        }
    }
    servers
}

fn redact_bundle(root: &Path, servers: &[String]) -> Result<()> {
    for entry in fs::read_dir(root)? {
        let entry = entry?;
        if entry.file_type()?.is_dir() {
            redact_bundle(&entry.path(), servers)?;
        } else if entry.file_type()?.is_file() {
            let text = fs::read_to_string(entry.path())?;
            fs::write(entry.path(), redact_servers(&text, servers))?;
        }
    }
    Ok(())
}

/// Masks secrets in config text, logs and command output.
pub fn redact(text: &str) -> String {
    // Every host a URL names is masked wherever else the text names it too, with the URL's
    // placeholder: one host, one placeholder (VM round 15: an error chain repeats the server
    // bare, “… to 203.0.113.9:1”, after the URL).
    let mut url_hosts: Vec<String> = Vec::new();
    for c in url_re().captures_iter(text) {
        let rest = &c[2];
        let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
        if let Ok(u) = url::Url::parse(&format!("{}://{authority}/", &c[1])) {
            if let Some(host) = u.host_str() { url_hosts.push(host.trim_matches(['[', ']']).to_string()); }
        }
    }
    let t = url_re().replace_all(text, |c: &Captures| redact_url(&c[1], &c[2]));
    let t = header_rewrite_re().replace_all(&t, |c: &Captures| {
        let quoted = c[2].starts_with('"');
        format!("{}{}", &c[1], if quoted { format!("\"{MASK}\"") } else { MASK.to_string() })
    });
    let t = kv_re().replace_all(&t, |c: &Captures| {
        let v = &c[3];
        let quote = v.chars().next().filter(|q| *q == '"' || *q == '\'');
        let inner = if quote.is_some() { &v[1..v.len() - 1] } else { v };
        // Every value is masked, booleans too: `password=true` may be a real password.
        if inner.is_empty() || inner.starts_with(MASK) {
            c[0].to_string()
        } else if let Some(q) = quote {
            format!("{}{}{q}{MASK}{q}", &c[1], &c[2])
        } else {
            format!("{}{}{MASK}", &c[1], &c[2])
        }
    });
    let t = uuid_re().replace_all(&t, "[REDACTED-UUID]");
    let mut servers = proxy_servers(text);
    servers.extend(url_hosts);
    redact_servers(&t, &servers)
}

// MARK: export

/// Runs a local command with a timeout; output (or the failure) as text.
fn capture(program: &str, args: &[&str], timeout: Duration) -> String {
    let child = Command::new(program).args(args).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn();
    let mut child = match child {
        Ok(c) => c,
        Err(e) => return format!("$ {program} {}\nfailed to run: {e}\n", args.join(" ")),
    };
    // Both pipes are drained while the command runs: a command that writes more than a pipe
    // holds would otherwise block until the deadline kills it. Each keeps at most 4 MiB.
    fn drain(pipe: Option<impl std::io::Read + Send + 'static>) -> std::thread::JoinHandle<Vec<u8>> {
        std::thread::spawn(move || {
            let mut out = Vec::new();
            if let Some(pipe) = pipe { let _ = std::io::Read::read_to_end(&mut std::io::Read::take(pipe, 4 << 20), &mut out); }
            out
        })
    }
    let (stdout, stderr) = (drain(child.stdout.take()), drain(child.stderr.take()));
    let start = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Ok(status),
            Ok(None) if start.elapsed() < timeout => std::thread::sleep(Duration::from_millis(50)),
            Ok(None) => { let _ = child.kill(); break child.wait(); }
            Err(e) => { let _ = child.kill(); let _ = child.wait(); break Err(e); }
        }
    };
    let (stdout, stderr) = (stdout.join().unwrap_or_default(), stderr.join().unwrap_or_default());
    match status {
        Ok(status) => format!(
            "$ {program} {}\nexit: {}\n{}{}",
            args.join(" "),
            status,
            String::from_utf8_lossy(&stdout),
            String::from_utf8_lossy(&stderr)
        ),
        Err(e) => format!("$ {program} {}\nfailed: {e}\n", args.join(" ")),
    }
}

fn write_redacted(dst: &Path, text: &str) -> Result<()> {
    fs::write(dst, redact(text)).with_context(|| format!("write {}", dst.display()))
}

/// Copies every regular file in `src` whose name passes `keep`, redacted, into `dst`.
fn copy_dir_redacted(src: &Path, dst: &Path, keep: impl Fn(&str) -> bool) -> Result<usize> {
    let Ok(entries) = fs::read_dir(src) else { return Ok(0) };
    let mut n = 0;
    for e in entries.flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        // `file_type` doesn't follow symlinks: a link planted in a user-writable dir must not
        // pull a root-only file into the user-readable bundle.
        if !e.file_type().is_ok_and(|t| t.is_file()) || !keep(&name) || name.ends_with(".zip") || name.ends_with(".pid") {
            continue;
        }
        let Ok(bytes) = read_nofollow(&e.path()) else { continue };
        fs::create_dir_all(dst)?;
        write_redacted(&dst.join(&name), &String::from_utf8_lossy(&bytes))?;
        n += 1;
    }
    Ok(n)
}

/// The helper's protected log store (docs/design-notes.md “受保护的日志库”).
const PROTECTED_LOGS: &str = "/Library/Logs/Sluice";
/// How far back a bundle reaches into the store's archives.
const BUNDLE_ARCHIVE_WINDOW: Duration = Duration::from_secs(72 * 3600);

/// The cut time in an archive name: `core-20261205T063000Z.log.gz` (or `-2.log.gz` …).
fn archive_time(name: &str) -> Option<SystemTime> {
    let (_, rest) = name.split_once('-')?;
    if !(name.ends_with(".log.gz") || name.ends_with(".log")) || rest.len() < 16 { return None; }
    let stamp = rest.get(..16)?;
    let b = stamp.as_bytes();
    if b[8] != b'T' || b[15] != b'Z' { return None; }
    let n = |r: std::ops::Range<usize>| stamp.get(r)?.parse::<i64>().ok();
    let (y, mo, d, h, mi, s) = (n(0..4)?, n(4..6)?, n(6..8)?, n(9..11)?, n(11..13)?, n(13..15)?);
    // Days from the civil date (Howard Hinnant's algorithm).
    let (y2, m2) = if mo <= 2 { (y - 1, mo + 9) } else { (y, mo - 3) };
    let era = y2.div_euclid(400);
    let yoe = y2 - era * 400;
    let doy = (153 * m2 + 2) / 5 + d - 1;
    let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468;
    let secs = days * 86_400 + h * 3600 + mi * 60 + s;
    u64::try_from(secs).ok().map(|s| UNIX_EPOCH + Duration::from_secs(s))
}

/// Archives cut within `BUNDLE_ARCHIVE_WINDOW` before `now`, unpacked and redacted like the
/// rest. An archive that does not unpack is noted rather than copied as bytes.
fn copy_archives_redacted(src: &Path, dst: &Path, now: SystemTime) -> Result<usize> {
    use std::io::Read;
    let Ok(entries) = fs::read_dir(src) else { return Ok(0) };
    let mut n = 0;
    for e in entries.flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        if !e.file_type().is_ok_and(|t| t.is_file()) { continue; }
        let Some(cut) = archive_time(&name) else { continue };
        if now.duration_since(cut).is_ok_and(|age| age > BUNDLE_ARCHIVE_WINDOW) { continue; }
        let Ok(bytes) = read_nofollow(&e.path()) else { continue };
        let text = if name.ends_with(".gz") {
            let mut out = Vec::new();
            match flate2::read::GzDecoder::new(&bytes[..]).read_to_end(&mut out) {
                Ok(_) => String::from_utf8_lossy(&out).into_owned(),
                Err(err) => format!("# could not unpack {name}: {err}\n"),
            }
        } else {
            String::from_utf8_lossy(&bytes).into_owned()
        };
        fs::create_dir_all(dst)?;
        write_redacted(&dst.join(name.trim_end_matches(".gz")), &text)?;
        n += 1;
    }
    Ok(n)
}

/// Whether the store exists and carries the root-only append-only flag, said plainly.
fn protected_store_state(dir: &Path) -> String {
    use std::os::macos::fs::MetadataExt;
    const SF_APPEND: u32 = 0x0004_0000;
    match fs::symlink_metadata(dir) {
        Err(_) => format!("{}: missing; logs are only in the user folder and are not protected\n", dir.display()),
        Ok(m) if m.st_flags() & SF_APPEND != 0 => format!("{}: protected (sappnd)\n", dir.display()),
        Ok(_) => format!("{}: present but not protected (no sappnd; helper older than protocol 10?)\n", dir.display()),
    }
}

/// Reads a regular file, refusing a symlink swapped in after the directory listing.
fn read_nofollow(path: &Path) -> io::Result<Vec<u8>> {
    use std::io::Read;
    use std::os::unix::fs::OpenOptionsExt;
    let mut f = OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(path)?;
    if !f.metadata()?.is_file() {
        return Err(io::Error::other("not a regular file"));
    }
    let mut buf = Vec::new();
    f.read_to_end(&mut buf)?;
    Ok(buf)
}

/// The default bundle path: `~/Library/Logs/Sluice/sluice-diag-<time>.zip`.
pub fn default_export_path() -> PathBuf {
    log_dir().join(format!("sluice-diag-{}.zip", now_secs()))
}

/// Writes the diagnostics zip to `out` and returns its path. Uses only local commands.
pub fn export(out: &Path, config: Option<&str>) -> Result<PathBuf> {
    if out.extension().and_then(|e| e.to_str()) != Some("zip") {
        bail!("output must end in .zip");
    }
    static SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let name = format!("sluice-diag-{}", now_secs());
    // Unique per export, so concurrent exports never share (and delete) a staging tree.
    let seq = SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let staging = std::env::temp_dir().join(format!("{name}-{}-{seq}-{:08x}", std::process::id(), rand::random::<u32>()));
    // `create_dir` fails if it already exists (or is a planted link).
    fs::create_dir(&staging).with_context(|| format!("create {}", staging.display()))?;
    let root = staging.join(&name);
    fs::create_dir(&root)?;
    let res = fill(&root, config).and_then(|()| zip(&root, out));
    let _ = fs::remove_dir_all(&staging);
    res?;
    Ok(fs::canonicalize(out).unwrap_or_else(|_| out.to_path_buf()))
}

fn fill(root: &Path, config: Option<&str>) -> Result<()> {
    let short = Duration::from_secs(10);
    let mut version = format!("{}\nexe: {}\n\n", version_line(), std::env::current_exe().map(|p| p.display().to_string()).unwrap_or_default());
    version.push_str(&capture("sw_vers", &[], short));
    version.push_str(&capture("uname", &["-a"], short));
    write_redacted(&root.join("version.txt"), &version)?;

    // Includes the app's `app-report.txt` (its events and log list), which the app writes
    // here for the length of an export so it passes through the same redaction.
    copy_dir_redacted(&log_dir(), &root.join("logs"), |_| true)?;
    // Helper-owned cores write outside the invoking user's log directory. Keep
    // the file separate and pass it through the same no-symlink/redaction path.
    copy_dir_redacted(Path::new(PROTECTED_LOGS), &root.join("helper-logs"), |name| matches!(name, "core.log" | "events.log" | "core.previous.log" | "capabilities.json"))?;
    copy_archives_redacted(Path::new(PROTECTED_LOGS), &root.join("helper-logs"), SystemTime::now())?;
    fs::write(root.join("helper-logs-state.txt"), protected_store_state(Path::new(PROTECTED_LOGS)))?;
    copy_dir_redacted(&crash_dir(), &root.join("crashes"), |_| true)?;
    // macOS crash reports of the app (SluiceApp) and the core.
    let user_reports = crate::resource_cache::user_home().ok().map(|home| home.join("Library/Logs/DiagnosticReports"));
    for dir in user_reports.into_iter().chain([PathBuf::from("/Library/Logs/DiagnosticReports")]) {
        copy_dir_redacted(&dir, &root.join("system-crashes"), |n| n.to_ascii_lowercase().contains("sluice"))?;
    }

    match config {
        Some(path) => {
            let text = fs::read_to_string(path).unwrap_or_else(|e| format!("# unreadable {path}: {e}\n"));
            write_redacted(&root.join("config.conf"), &text)?;
            let exe = std::env::current_exe()?;
            let exe = exe.to_string_lossy();
            write_redacted(&root.join("check.txt"), &capture(&exe, &["check", path], Duration::from_secs(30)))?;
        }
        None => fs::write(root.join("config.conf"), "# no config given\n")?,
    }

    let net = root.join("network");
    fs::create_dir_all(&net)?;
    let cmds: &[(&str, &str, &[&str])] = &[
        ("routes.txt", "netstat", &["-rn"]),
        ("dns.txt", "scutil", &["--dns"]),
        ("nwi.txt", "scutil", &["--nwi"]),
        ("proxy.txt", "scutil", &["--proxy"]),
        ("vpn.txt", "scutil", &["--nc", "list"]),
        ("interfaces.txt", "ifconfig", &["-a"]),
    ];
    for (file, prog, args) in cmds {
        write_redacted(&net.join(file), &capture(prog, args, short))?;
    }
    redact_bundle(root, &bundle_servers(config))
}

fn zip(root: &Path, out: &Path) -> Result<()> {
    if let Some(parent) = out.parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(parent)?;
    }
    let _ = fs::remove_file(out);
    let st = Command::new("/usr/bin/ditto")
        .args(["-c", "-k", "--keepParent", "--norsrc", "--noextattr", "--noqtn"])
        .arg(root)
        .arg(out)
        .status()
        .context("run ditto")?;
    if !st.success() {
        bail!("ditto failed: {st}");
    }
    {
        use std::os::unix::fs::OpenOptionsExt;
        let f = OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW).open(out)?;
        readable_by_all(&f);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn capture_drains_output_larger_than_a_pipe() {
        let out = capture("/bin/sh", &["-c", "head -c 200000 /dev/zero | tr '\\0' x"], Duration::from_secs(10));
        assert!(out.contains("exit: exit status: 0"), "{}", &out[..out.len().min(200)]);
        assert!(out.matches('x').count() >= 200_000);
    }

    #[test]
    fn passwords_header_rewrites_and_path_tokens_are_masked() {
        let out = redact("A = trojan, a.example, 443, password=[whole-secret], sni=x\nB = trojan, b.example, 443, password=a&exposed-secret\nC = ss, c.example, 1, password=two words\n");
        assert!(!out.contains("whole-secret") && !out.contains("exposed-secret") && !out.contains("two words"), "{out}");
        assert!(out.contains("sni=x"), "the next option is kept: {out}");
        let out = redact("http-request ^https://api.example.com/ header-add Authorization \"Bearer rewrite-secret\"\nhttp-request ^https://x/ header-replace Cookie sid=abc\n");
        assert!(!out.contains("rewrite-secret") && !out.contains("sid=abc"), "{out}");
        let out = redact("A = policy-path=https://sub.example.com/link/AbCdEfGhIjKlMnOp\n");
        assert!(!out.contains("AbCdEfGhIjKlMnOp"), "{out}");
        assert!(redact("https://dns.example/dns-query").ends_with("/dns-query"));
    }

    #[test]
    fn closed_output_uses_panic_payload_and_preserves_other_failures() {
        let message = "failed printing to stdout: Broken pipe (os error 32)".to_string();
        assert!(is_closed_output(&message));
        assert!(is_closed_output(&"failed printing to stderr: Broken pipe (os error 32)"));
        assert!(!is_closed_output(&"failed printing to stdout: No space left on device (os error 28)"));
        assert!(is_closed_output(&"failed printing to stdout: Bad file descriptor (os error 9)"), "an orphaned core whose stdout was closed");
        assert!(is_closed_output(&"failed printing to stderr: Input/output error (os error 5)"));
        assert!(!is_closed_output(&"unexpected failure: Broken pipe (os error 32)"));
        assert!(!is_closed_output(&42));
    }

    const UUID: &str = "b831381d-6324-4d53-ad4f-8cda48b30811";

    fn assert_clean(out: &str, secrets: &[&str]) {
        for s in secrets {
            assert!(!out.contains(s), "{s:?} leaked in:\n{out}");
        }
    }

    #[test]
    fn proxy_lines_every_type() {
        let cfg = format!(
            "[Proxy]\n\
             SS = ss, 1.2.3.4, 8388, encrypt-method=aes-256-gcm, password=ss-pass-1\n\
             TJ = trojan, t.example.com, 443, password=tj-pass-2, sni=t.example.com, skip-cert-verify=true\n\
             VM = vmess, v.example.com, 443, username={UUID}, encrypt-method=auto, tls=true, ws=true, ws-path=/ray, ws-headers=Host:v.example.com|Authorization:Bearer tok-3\n\
             VL = vless, l.example.com, 443, uuid={UUID}, sni=www.apple.com, reality-public-key=PubKeyXyz123, reality-short-id=0123abcd, flow=xtls-rprx-vision\n\
             HY = hysteria2, h.example.com, 443, password=hy-pass-4, obfs=salamander, obfs-password=obfs-secret-5, port-hopping=443;20000-50000\n"
        );
        let out = redact(&cfg);
        assert_clean(&out, &["ss-pass-1", "tj-pass-2", UUID, "tok-3", "PubKeyXyz123", "0123abcd", "hy-pass-4", "obfs-secret-5", "1.2.3.4", "t.example.com", "v.example.com", "l.example.com", "h.example.com"]);
        // Non-secret structure survives for debugging.
        for keep in ["encrypt-method=aes-256-gcm", "skip-cert-verify=true", "ws-path=/ray", "flow=xtls-rprx-vision", "port-hopping=443;20000-50000"] {
            assert!(out.contains(keep), "{keep:?} lost in:\n{out}");
        }
    }

    #[test]
    fn one_host_masks_to_one_placeholder_in_every_layer() {
        // The shape the VM showed: the URL, then the error chain naming the server bare.
        let shape = "subscription \"Gamma\": download failed: download http://203.0.113.9:1/sub/token: connect download server: tcp connect error to 203.0.113.9:1";
        let out = redact(shape);
        let masked = private_host("203.0.113.9");
        assert_eq!(out.matches(&masked).count(), 2, "{out}");
        assert!(!out.contains("203.0.113.9"), "{out}");
        // This Mac's own address stays readable, the same in the URL and the text.
        let local = redact("download http://127.0.0.1:1/sub: connect download server: tcp connect error to 127.0.0.1:1");
        assert!(local.contains("http://127.0.0.1:1/") && local.contains("to 127.0.0.1:1"), "{local}");
        assert!(!local.contains("host-"), "{local}");
        assert!(local.contains("tcp connect error"), "the core's words are not a server name: {local}");
        // A YAML or JSON server field still is.
        assert!(!redact("proxies:\n  - name: a\n    server: node.example.org\n").contains("node.example.org"));
        assert!(!redact(r#"{"type":"ss","server":"node.example.org"}"#).contains("node.example.org"));
    }

    #[test]
    fn one_host_masks_to_one_placeholder() {
        let url = redact("download https://Sub.Example.com/link failed");
        let masked = private_host("sub.example.com");
        assert!(url.contains(&masked), "{url}");
        for spelling in ["SUB.EXAMPLE.COM", "sub.example.com.", "[sub.example.com]"] { assert_eq!(private_host(spelling), masked, "{spelling}"); }
        assert_eq!(private_host("例子.cn"), private_host("xn--fsqu00a.cn"), "Unicode and IDNA forms");
    }

    #[test]
    fn all_proxy_protocol_hosts_and_escaped_secrets_are_redacted() {
        for kind in ["ssr", "shadowsocksr", "hysteria", "tuic", "tuic-v5", "juicity", "mieru", "wireguard", "snell", "ssh", "masque", "trust-tunnel", "trusttunnel", "socks5", "socks5-tls", "http", "https", "http2"] {
            let out = redact(&format!("A = {kind}, edge.private.example, 443, password=secret"));
            assert_clean(&out, &["edge.private.example", "secret"]);
        }
        for value in [r#"password="first\"escaped-last""#, r#"{"password":"first\\middle\"escaped-last"}"#, "password: 'first''escaped-last'"] {
            assert_clean(&redact(value), &["first", "middle", "escaped-last"]);
        }
    }

    #[test]
    fn global_node_library_and_independent_subscriptions_contribute_private_hosts() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-diag-library-{}", rand::random::<u64>())));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("profile.conf");
        fs::write(&path, "[Subscription]\nProfile = policy-path=profile-nodes.txt\n[Rule]\nFINAL,DIRECT\n").unwrap();
        fs::write(dir.join(crate::subscription::NODE_LIBRARY_FILE), "[Subscription]\nLibrary = policy-path=library-nodes.txt\n[Proxy]\nManual = snell, manual.private.example, 443, psk=secret, version=4\n").unwrap();
        fs::write(dir.join("profile-nodes.txt"), "trojan://secret@profile.private.example:443#Node").unwrap();
        fs::write(dir.join("library-nodes.txt"), "trojan://secret@library.private.example:443#Node").unwrap();
        let servers = bundle_servers(path.to_str());
        let text = redact_servers("manual.private.example profile.private.example library.private.example", &servers);
        assert_clean(&text, &["manual.private.example", "profile.private.example", "library.private.example"]);
    }

    #[test]
    fn subscription_node_hosts_are_removed_from_config_and_bundle_logs() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-diag-servers-{}", std::process::id())));
        fs::create_dir_all(dir.join("bundle/logs")).unwrap();
        let subscription = "trojan://secret@edge.private.example:443#HK\nvless://test@203.0.113.19:443#JP\ntrojan://p@[2001:db8::19]:443#SG\n";
        fs::write(dir.join("nodes.txt"), subscription).unwrap();
        let config = "[Proxy]\nNode = trojan, inline.private.example, 443, password=secret\n[Subscription]\nSub = policy-path=nodes.txt\nRemote = policy-path=https://subscriptions.private.example/link/token\n[Proxy Group]\nG = select, use=Sub\n[Rule]\nFINAL,G\n";
        let path = dir.join("profile.conf");
        fs::write(&path, config).unwrap();
        let log = "connect to edge.private.example:443 failed; server 203.0.113.19; [2001:db8::19]:443; resolving inline.private.example; subscriptions.private.example\n";
        write_redacted(&dir.join("bundle/config.conf"), config).unwrap();
        write_redacted(&dir.join("bundle/logs/core.log"), log).unwrap();
        let servers = bundle_servers(path.to_str());
        redact_bundle(&dir.join("bundle"), &servers).unwrap();
        for file in ["config.conf", "logs/core.log"] {
            let text = fs::read_to_string(dir.join("bundle").join(file)).unwrap();
            assert_clean(&text, &["secret", "edge.private.example", "203.0.113.19", "2001:db8::19", "inline.private.example", "subscriptions.private.example"]);
        }
        // Verify the actual exported ZIP payload, rather than only the source strings.
        let out = dir.join("bundle.zip");
        zip(&dir.join("bundle"), &out).unwrap();
        let bytes = Command::new("/usr/bin/unzip").arg("-p").arg(out).output().unwrap();
        assert!(bytes.status.success());
        assert_clean(&String::from_utf8(bytes.stdout).unwrap(), &["private.example", "203.0.113.19", "2001:db8::19", "secret"]);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn share_links() {
        let links = [
            "ss://YWVzLTI1Ni1nY206c2VjcmV0@1.2.3.4:8388#HK",
            "ss://aes-256-gcm:plainpw@1.2.3.4:8388",
            "vmess://eyJhZGQiOiJ2LmV4YW1wbGUuY29tIiwiaWQiOiJzZWNyZXQifQ==",
            "vless://b831381d-6324-4d53-ad4f-8cda48b30811@l.example.com:443?security=reality&pbk=PubKeyXyz123&sid=ab12#JP",
            "trojan://trojanpw@t.example.com:443?sni=t.example.com#US",
            "hysteria2://hypw@h.example.com:443?obfs=salamander&obfs-password=obfspw#SG",
            "hy2://hypw@h.example.com:443/?insecure=1",
            "tuic://tuicuser:tuicpw@x.example.com:443",
        ];
        for l in links {
            let out = redact(&format!("imported {l} ok"));
            assert_clean(&out, &["YWVz", "plainpw", "eyJh", UUID, "PubKeyXyz123", "trojanpw", "hypw", "obfspw", "tuicpw", "@"]);
            assert!(out.ends_with(" ok"), "{out}");
        }
    }

    #[test]
    fn subscription_urls() {
        let cases = [
            ("policy-path=https://sub.example.com/api/v1/client/subscribe?token=abcdef123456", "abcdef123456"),
            ("policy-path=https://sub.example.com/link/AbC9xYz8QwE7?format=yaml", "AbC9xYz8QwE7"),
            ("fetching https://user:pw123@sub.example.com/s/xyz", "pw123"),
            ("GET https://sub.example.com/sub/8f3e2a1b9c7d6e5f", "8f3e2a1b9c7d6e5f"),
            ("url=https://example.com/s#frag-token", "frag-token"),
        ];
        for (input, secret) in cases {
            let out = redact(input);
            assert_clean(&out, &[secret, "sub.example.com", "example.com"]);
            assert!(out.contains("host-") && out.contains(".com"), "{out}");
        }
        // URL structure stays readable, while hosts remain private.
        assert!(redact("https://1.1.1.1/dns-query").ends_with("/dns-query"));
        assert!(redact("http://www.gstatic.com/generate_204").ends_with("/generate_204"));
        assert_eq!(redact("file:///Users/me/rules.list"), "file:///Users/me/rules.list");
    }

    #[test]
    fn yaml_yaml_and_json() {
        let yaml = format!(
            "proxies:\n  - {{name: a, type: ss, server: 1.2.3.4, port: 1, cipher: aes-128-gcm, password: yamlpw}}\n  - name: b\n    type: vless\n    uuid: {UUID}\n    reality-opts:\n      public-key: pkvalue\n      short-id: sid9\n    auth-str: authval\n"
        );
        let out = redact(&yaml);
        assert_clean(&out, &["yamlpw", UUID, "pkvalue", "sid9", "authval"]);
        assert!(out.contains("cipher: aes-128-gcm"));
        let json = r#"{"clients":[{"id":"b831381d-6324-4d53-ad4f-8cda48b30811","password":"jsonpw"}],"privateKey":"privk"}"#;
        assert_clean(&redact(json), &["jsonpw", UUID, "privk"]);
    }

    #[test]
    fn mitm_and_misc_keys() {
        let text = "[MITM]\nca-passphrase = capass\nca-p12 = MIIKbase64blob\n[General]\napi-token=apitok\nX-Secret: hdrsecret\n";
        assert_clean(&redact(text), &["capass", "MIIKbase64blob", "apitok", "hdrsecret"]);
        // Non-secret keys and already-masked values are left alone; idempotent.
        assert_eq!(redact("skip-cert-verify=true"), "skip-cert-verify=true");
        let once = redact("password=x, uuid=y");
        assert_eq!(redact(&once), once);
    }

    #[test]
    fn quoted_spaced_and_boolean_values() {
        assert_clean(&redact(r#"password="&secret1""#), &["secret1"]);
        assert_clean(&redact(r#"password="alpha beta""#), &["alpha", "beta"]);
        assert_clean(&redact("password: 'gamma delta'"), &["gamma", "delta"]);
        assert_clean(&redact("password=true, token=false"), &["true", "false"]);
        assert_eq!(redact(r#""password":"a b""#), format!(r#""password":"{MASK}""#));
        let once = redact(r#"password="x y""#);
        assert_eq!(redact(&once), once);
    }

    #[test]
    fn log_open_replaces_symlink() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-symlink-{}", std::process::id())));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let victim = dir.join("victim.txt");
        fs::write(&victim, "keep").unwrap();
        std::os::unix::fs::symlink(&victim, dir.join(LOG_NAME)).unwrap();
        let mut log = RotatingLog::open(&dir, 1 << 20, 2).unwrap();
        log.write_file(b"hello\n").unwrap();
        assert_eq!(fs::read_to_string(&victim).unwrap(), "keep");
        assert!(!fs::symlink_metadata(dir.join(LOG_NAME)).unwrap().file_type().is_symlink());
        // A hard link to another file is replaced too.
        drop(log);
        fs::remove_file(dir.join(LOG_NAME)).unwrap();
        fs::hard_link(&victim, dir.join(LOG_NAME)).unwrap();
        let mut log = RotatingLog::open(&dir, 1 << 20, 2).unwrap();
        log.write_file(b"hello\n").unwrap();
        assert_eq!(fs::read_to_string(&victim).unwrap(), "keep");
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn archive_names_give_their_cut_time_and_bundles_take_only_the_last_72_hours() {
        assert_eq!(archive_time("core-19700102T000001Z.log.gz"), Some(UNIX_EPOCH + Duration::from_secs(86_401)));
        assert_eq!(archive_time("core-20261205T063000Z-2.log.gz"), archive_time("events-20261205T063000Z.log"));
        assert_eq!(archive_time("core.log"), None);
        assert_eq!(archive_time("core-2026-12-05.log.gz"), None);
        let base = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-archives-{}", rand::random::<u64>())));
        let (src, dst) = (base.join("src"), base.join("dst"));
        fs::create_dir_all(&src).unwrap();
        let now = archive_time("core-20261205T120000Z.log.gz").unwrap();
        let gz = |text: &str| {
            let mut e = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
            std::io::Write::write_all(&mut e, text.as_bytes()).unwrap();
            e.finish().unwrap()
        };
        fs::write(src.join("core-20261205T060000Z.log.gz"), gz("recent password=hunter2\n")).unwrap();
        fs::write(src.join("core-20261201T060000Z.log.gz"), gz("old\n")).unwrap();
        fs::write(src.join("core-20261205T070000Z.log.gz"), b"not gzip").unwrap();
        assert_eq!(copy_archives_redacted(&src, &dst, now).unwrap(), 2);
        let recent = fs::read_to_string(dst.join("core-20261205T060000Z.log")).unwrap();
        assert!(recent.starts_with("recent") && !recent.contains("hunter2"), "unpacked and redacted: {recent}");
        assert!(!dst.join("core-20261201T060000Z.log").exists(), "older than 72 hours stays out");
        assert!(fs::read_to_string(dst.join("core-20261205T070000Z.log")).unwrap().starts_with("# could not unpack"));
        assert!(protected_store_state(&base.join("missing")).contains("not protected"));
        assert!(protected_store_state(&src).contains("not protected"));
    }

    #[test]
    fn copy_skips_symlinks() {
        let base = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-copy-{}", std::process::id())));
        let _ = fs::remove_dir_all(&base);
        let (src, dst) = (base.join("src"), base.join("dst"));
        fs::create_dir_all(&src).unwrap();
        fs::write(base.join("secret.pem"), "PRIVATE").unwrap();
        fs::write(src.join("a.log"), "ok").unwrap();
        std::os::unix::fs::symlink(base.join("secret.pem"), src.join("b.log")).unwrap();
        assert_eq!(copy_dir_redacted(&src, &dst, |_| true).unwrap(), 1);
        assert!(!dst.join("b.log").exists());
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn zip_excludes_resource_forks_and_extended_attributes() {
        let base = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-zip-{}", std::process::id())));
        let root = base.join("diagnostics");
        fs::create_dir_all(&root).unwrap();
        let config = root.join("config.conf");
        fs::write(&config, "[General]\n").unwrap();
        for attribute in ["com.apple.ResourceFork", "com.apple.metadata:test"] {
            assert!(Command::new("/usr/bin/xattr").args(["-w", attribute, "metadata"]).arg(&config).status().unwrap().success());
        }
        let out = base.join("diagnostics.zip");
        zip(&root, &out).unwrap();
        let listing = Command::new("/usr/bin/unzip").arg("-Z1").arg(&out).output().unwrap();
        assert!(listing.status.success());
        let names = String::from_utf8(listing.stdout).unwrap();
        assert!(names.lines().any(|name| name == "diagnostics/config.conf"));
        for name in names.lines() {
            assert!(!name.split('/').any(|part| part.starts_with("._") || part == "__MACOSX"), "unexpected metadata entry: {name}");
        }
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn concurrent_exports_dont_collide() {
        let base = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-exp-{}", std::process::id())));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&base).unwrap();
        let outs: Vec<PathBuf> = (0..3).map(|i| base.join(format!("o{i}.zip"))).collect();
        let hs: Vec<_> = outs.iter().cloned().map(|o| std::thread::spawn(move || export(&o, None))).collect();
        for h in hs {
            h.join().unwrap().unwrap();
        }
        assert!(outs.iter().all(|o| fs::metadata(o).is_ok_and(|m| m.len() > 0)));
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn rotation_caps_size_and_count() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-rot-{}", std::process::id())));
        let _ = fs::remove_dir_all(&dir);
        let mut log = RotatingLog::open(&dir, 100, 2).unwrap();
        for i in 0..50 {
            log.write_file(format!("line {i:03} padding padding\n").as_bytes()).unwrap();
        }
        let mut names: Vec<String> = fs::read_dir(&dir).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into()).collect();
        names.sort();
        assert_eq!(names, ["sluice.1.log", "sluice.2.log", "sluice.log"]);
        for n in &names {
            assert!(fs::metadata(dir.join(n)).unwrap().len() <= 100);
        }
        assert!(fs::read_to_string(dir.join("sluice.log")).unwrap().contains("line 049"));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn one_oversized_log_write_still_respects_every_file_limit() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-large-log-{}", rand::random::<u64>())));
        let mut log = RotatingLog::open(&dir, 100, 2).unwrap();
        log.write_file(&vec![b'x'; 999]).unwrap();
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 3);
        for entry in fs::read_dir(&dir).unwrap() { assert!(entry.unwrap().metadata().unwrap().len() <= 100); }
        assert_eq!(fs::read(dir.join(LOG_NAME)).unwrap().len(), 99);
    }

    #[test]
    fn a_deleted_log_and_folder_come_back() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-gone-{}", std::process::id())));
        let _ = fs::remove_dir_all(&dir);
        let mut log = RotatingLog::open(&dir, 1 << 20, 2).unwrap();
        log.write_file(b"before\n").unwrap();
        fs::remove_dir_all(&dir).unwrap();   // a cleanup tool
        log.checked -= std::time::Duration::from_secs(10);
        log.write_file(b"after\n").unwrap();
        assert_eq!(fs::read_to_string(dir.join("sluice.log")).unwrap(), "after\n");
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn crash_report_redacts_config() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-crash-{}", std::process::id())));
        fs::create_dir_all(&dir).unwrap();
        let cfg = dir.join("c.conf");
        fs::write(&cfg, "[Proxy]\nA = trojan, h, 443, password=crashpw\n").unwrap();
        let r = crash_report("boom at https://sub.example.com/x?token=t0k", Some(cfg.to_str().unwrap()));
        assert!(r.contains("1 proxies") && r.contains("backtrace:") && r.contains(VERSION));
        assert_clean(&r, &["crashpw", "t0k"]);
        fs::remove_dir_all(&dir).unwrap();
    }
}
