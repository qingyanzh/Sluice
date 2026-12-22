//! Diagnostics: rotating log files, crash reports and the `sluice diag export` bundle.
//!
//! Everything that leaves the machine through a bundle goes through [`redact`] first:
//! passwords, UUIDs, keys, tokens, share links and subscription URLs are masked.

use parking_lot::Mutex;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::OnceLock;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{bail, Context, Result};
use regex::{Captures, Regex};

/// The version the core reports in crash reports, UA strings and handshakes. `build.rs`
/// stamps `SLUICE_VERSION` from the release version (`scripts/build-app.sh`), falling back
/// to the Cargo.toml version in a plain build, so the core always matches the shipped app.
pub const VERSION: &str = env!("SLUICE_VERSION");

static STARTED_MS: std::sync::OnceLock<u64> = std::sync::OnceLock::new();
/// Marks when this core started (`sluice run`, the tunnel's start); the first call counts.
pub fn mark_started() {
    STARTED_MS.get_or_init(crate::live::now_ms);
}
/// When this core started, in Unix milliseconds (`GET /v1/status`: the activity page's 运行时长).
pub fn started_ms() -> u64 {
    *STARTED_MS.get_or_init(crate::live::now_ms)
}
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
        if self.checked.elapsed() < std::time::Duration::from_secs(5) {
            return Ok(());
        }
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
            if self.size >= self.max_bytes {
                self.rotate()?;
            }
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
    let message = payload.downcast_ref::<String>().map(String::as_str).or_else(|| payload.downcast_ref::<&str>().copied()).unwrap_or_default();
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
            Ok(p) => {
                let mut err = io::stderr();
                let _ = writeln!(err, "crash report written to {}", p.display());
            }
            Err(e) => {
                let mut err = io::stderr();
                let _ = writeln!(err, "couldn't write crash report: {e}");
            }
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
const LINK_SCHEMES: &[&str] = &["ss", "ssr", "vmess", "vless", "trojan", "hysteria", "hysteria2", "hy2", "tuic", "socks", "socks5", "anytls", "wireguard"];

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
    if host == "localhost" || host.parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback()) {
        return host;
    }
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
        out = re
            .replace_all(&out, |c: &Captures| {
                let m = c.get(0).unwrap();
                let before = out[..m.start()].chars().next_back();
                let after = out[m.end()..].chars().next();
                if before.is_some_and(host_char) || after.is_some_and(host_char) {
                    m.as_str().to_string()
                } else {
                    replacement.clone()
                }
            })
            .into_owned();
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
    if let Ok(library) = read_nofollow(&base.join(crate::subscription::NODE_LIBRARY_FILE)) {
        sources.push(library);
    }
    for bytes in sources {
        let text = String::from_utf8_lossy(&bytes);
        servers.extend(proxy_servers(&text));
        let Ok(cfg) = crate::config::Config::parse(&text) else { continue };
        let locations = cfg.providers.iter().map(|p| (p.path.as_str(), p.user_agent.as_deref()));
        for (source, user_agent) in locations {
            let source_path = if source.starts_with("https://") || source.starts_with("http://") {
                if let Ok(url) = url::Url::parse(source) {
                    if let Some(host) = url.host_str() {
                        servers.push(host.to_string());
                    }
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
                    if matches!(def.underlying(), crate::config::ProxyDef::Direct(_)) {
                        continue;
                    }
                    let target = def.endpoint();
                    servers.push(match target.host {
                        crate::util::Host::Domain(d) => d,
                        crate::util::Host::Ip(ip) => ip.to_string(),
                    });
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
            if let Some(host) = u.host_str() {
                url_hosts.push(host.trim_matches(['[', ']']).to_string());
            }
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
            if let Some(pipe) = pipe {
                let _ = std::io::Read::read_to_end(&mut std::io::Read::take(pipe, 4 << 20), &mut out);
            }
            out
        })
    }
    let (stdout, stderr) = (drain(child.stdout.take()), drain(child.stderr.take()));
    let start = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Ok(status),
            Ok(None) if start.elapsed() < timeout => std::thread::sleep(Duration::from_millis(50)),
            Ok(None) => {
                let _ = child.kill();
                break child.wait();
            }
            Err(e) => {
                let _ = child.kill();
                let _ = child.wait();
                break Err(e);
            }
        }
    };
    let (stdout, stderr) = (stdout.join().unwrap_or_default(), stderr.join().unwrap_or_default());
    match status {
        Ok(status) => format!("$ {program} {}\nexit: {}\n{}{}", args.join(" "), status, String::from_utf8_lossy(&stdout), String::from_utf8_lossy(&stderr)),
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

/// The folders a bundle is made from. Tests give their own, so they never read this Mac's logs.
struct Sources {
    /// The core's and the app's logs; crash reports are in its `crashes`.
    logs: PathBuf,
    /// The helper's protected log store.
    protected: PathBuf,
    /// macOS crash reports, the user's and the system's.
    system_reports: Vec<PathBuf>,
}

impl Sources {
    fn this_machine() -> Self {
        let user_reports = crate::resource_cache::user_home().ok().map(|home| home.join("Library/Logs/DiagnosticReports"));
        Self {
            logs: log_dir(),
            protected: PathBuf::from("/Library/Logs/Sluice"),
            system_reports: user_reports.into_iter().chain([PathBuf::from("/Library/Logs/DiagnosticReports")]).collect(),
        }
    }
}

/// How far back a bundle reaches into the store's archives.
const BUNDLE_ARCHIVE_WINDOW: Duration = Duration::from_secs(72 * 3600);

/// The cut time in an archive name: `core-20261205T063000Z.log.gz` (or `-2.log.gz` …).
fn archive_time(name: &str) -> Option<SystemTime> {
    let (_, rest) = name.split_once('-')?;
    if !(name.ends_with(".log.gz") || name.ends_with(".log")) || rest.len() < 16 {
        return None;
    }
    let stamp = rest.get(..16)?;
    let b = stamp.as_bytes();
    if b[8] != b'T' || b[15] != b'Z' {
        return None;
    }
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
        if !e.file_type().is_ok_and(|t| t.is_file()) {
            continue;
        }
        let Some(cut) = archive_time(&name) else { continue };
        if now.duration_since(cut).is_ok_and(|age| age > BUNDLE_ARCHIVE_WINDOW) {
            continue;
        }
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
#[cfg(target_os = "macos")]
fn protected_store_state(dir: &Path) -> String {
    use std::os::macos::fs::MetadataExt;
    const SF_APPEND: u32 = 0x0004_0000;
    match fs::symlink_metadata(dir) {
        Err(_) => format!("{}: missing; logs are only in the user folder and are not protected\n", dir.display()),
        Ok(m) if m.st_flags() & SF_APPEND != 0 => format!("{}: protected (sappnd)\n", dir.display()),
        Ok(_) => format!("{}: present but not protected (no sappnd; helper older than protocol 10?)\n", dir.display()),
    }
}

/// Other systems have no BSD file flags, so nothing there is protected.
#[cfg(not(target_os = "macos"))]
fn protected_store_state(dir: &Path) -> String {
    match fs::symlink_metadata(dir) {
        Err(_) => format!("{}: missing; logs are only in the user folder and are not protected\n", dir.display()),
        Ok(_) => format!("{}: present but not protected (file flags are macOS only)\n", dir.display()),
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
    export_from(&Sources::this_machine(), out, config)
}

fn export_from(sources: &Sources, out: &Path, config: Option<&str>) -> Result<PathBuf> {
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
    let res = fill(sources, &root, config).and_then(|()| zip(&root, out));
    let _ = fs::remove_dir_all(&staging);
    res?;
    Ok(fs::canonicalize(out).unwrap_or_else(|_| out.to_path_buf()))
}

fn fill(sources: &Sources, root: &Path, config: Option<&str>) -> Result<()> {
    let short = Duration::from_secs(10);
    let mut version = format!("{}\nexe: {}\n\n", version_line(), std::env::current_exe().map(|p| p.display().to_string()).unwrap_or_default());
    version.push_str(&capture("sw_vers", &[], short));
    version.push_str(&capture("uname", &["-a"], short));
    write_redacted(&root.join("version.txt"), &version)?;

    // Includes the app's `app-report.txt` (its events and log list), which the app writes
    // here for the length of an export so it passes through the same redaction.
    copy_dir_redacted(&sources.logs, &root.join("logs"), |_| true)?;
    // Helper-owned cores write outside the invoking user's log directory. Keep
    // the file separate and pass it through the same no-symlink/redaction path.
    copy_dir_redacted(&sources.protected, &root.join("helper-logs"), |name| {
        matches!(name, "core.log" | "events.log" | "core.previous.log" | "capabilities.json")
    })?;
    copy_archives_redacted(&sources.protected, &root.join("helper-logs"), SystemTime::now())?;
    fs::write(root.join("helper-logs-state.txt"), protected_store_state(&sources.protected))?;
    copy_dir_redacted(&sources.logs.join("crashes"), &root.join("crashes"), |_| true)?;
    // macOS crash reports of the app (SluiceApp) and the core.
    for dir in &sources.system_reports {
        copy_dir_redacted(dir, &root.join("system-crashes"), |n| n.to_ascii_lowercase().contains("sluice"))?;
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
mod tests;
