//! Problems the person should know about, classified once where they arise.
//!
//! A problem is a fixed `Code`, the thing it concerns (`Subject`: which subscription, rule
//! set, group, port…) and the facts that make it specific (cache date, HTTP status, count,
//! line). The app turns each code into its text from one catalog (`NoticeCatalog.swift`);
//! the core never writes notice text and the app never infers a problem from log wording.
//!
//! Errors carry their code as a `Cause` in the error chain, attached where the failure is
//! known (`http_get`, subscription validation, config parsing…); `classify` reads the
//! innermost `Cause`, then typed I/O, timeout and TLS errors, never message text.
//!
//! Current problems are state, not log lines: the `Board` holds them by section. A reload
//! replaces its section whole (`replace`), so whatever no longer holds disappears with it; a
//! runtime condition sets or clears its own key (`set`). `GET /v1/problems` returns the board
//! and `/v1/events` sends `problems` with the whole list whenever it changes. A core that
//! cannot start prints its problem as the last stderr line, `@problem {json}`.
//!
//! Every code is listed in `resources/problem-codes.txt`; tests on both sides check the
//! kernel, that file and the app catalog agree.
use parking_lot::Mutex;
use std::collections::BTreeMap;
use std::fmt;

use serde::{Deserialize, Serialize};

macro_rules! codes {
    ($($variant:ident = $name:literal,)*) => {
        /// Why something failed or needs attention. Names are stable: the app's catalog is keyed by them.
        #[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
        pub enum Code { $(#[serde(rename = $name)] $variant,)* }

        impl Code {
            pub const ALL: &'static [Code] = &[$(Code::$variant,)*];
            pub fn name(self) -> &'static str { match self { $(Code::$variant => $name,)* } }
        }
    };
}

codes! {
    FetchNoNodes = "fetch.no_nodes",
    FetchTimeout = "fetch.timeout",
    FetchDns = "fetch.dns",
    FetchUnreachable = "fetch.unreachable",
    FetchTls = "fetch.tls",
    FetchDenied = "fetch.denied",
    FetchNotFound = "fetch.not_found",
    FetchRateLimited = "fetch.rate_limited",
    FetchServerError = "fetch.server_error",
    FetchInvalid = "fetch.invalid",
    FileProtected = "file.protected",
    FileMissing = "file.missing",
    SubscriptionDepleted = "subscription.depleted",
    SubscriptionExpired = "subscription.expired",
    GroupEmpty = "group.empty",
    ScopeMissing = "scope.missing",
    ModuleFailed = "module.failed",
    ConfigLine = "config.line",
    ConfigMissing = "config.missing",
    ConfigListenMissing = "config.listen_missing",
    // A group or rule names a policy the profile does not have; `subject` is the group (or the
    // rule) and `other` the missing name.
    ConfigUnknownPolicy = "config.unknown_policy",
    ListenInUse = "listen.in_use",
    RuleNoDatabase = "rule.no_database",
    // Rules with an option Sluice does not read; `subject` is the first, `other` its option,
    // `count` how many rules.
    RuleOptionIgnored = "rule.option_ignored",
    // `[Host]` lines whose name is not one; `subject` is the first, `count` how many.
    HostLineIgnored = "host.line_ignored",
    DnsServerRefused = "dns.server_refused",
    NetworkNotReady = "network.not_ready",
    // Enhanced mode could not start: the system has no default route (`sysnet`). Not
    // `NetworkNotReady`, which is only netstate's readiness.
    TunNoDefaultRoute = "tun.no_default_route",
    TunConflict = "tun.conflict",
    TunInterfaceGone = "tun.interface_gone",
    VpnPresent = "vpn.present",
    FakeIpMemoryOnly = "fakeip.memory_only",
    GatewayNeedsHelper = "gateway.needs_helper",
    NetworkProtectionFailed = "network.protection_failed",
    NetworkRestoreFailed = "network.restore_failed",
    Failed = "failed",
}

impl Code {
    /// The code for a download answered with `status`.
    pub fn for_status(status: u16) -> Code {
        match status {
            401 | 403 | 407 | 451 => Code::FetchDenied,
            404 | 410 => Code::FetchNotFound,
            429 => Code::FetchRateLimited,
            500..=599 => Code::FetchServerError,
            _ => Code::FetchInvalid,
        }
    }
}

impl fmt::Display for Code {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.name())
    }
}

/// A failure's code, attached in the error chain where the failure is known. It displays as
/// its message, so logs read as they did; its source is the error it classifies.
#[derive(Debug)]
pub struct Cause {
    pub code: Code,
    pub status: Option<u16>,
    pub line: Option<usize>,
    /// A related name, such as the protected folder holding an unreadable file.
    pub other: Option<String>,
    pub port: Option<u16>,
    /// What the failure is about, when the code alone does not say (a group, a rule).
    pub subject: Option<Subject>,
    message: String,
    source: Option<anyhow::Error>,
}

impl Cause {
    pub fn new(code: Code, message: impl Into<String>) -> Self {
        Cause { code, status: None, line: None, other: None, port: None, subject: None, message: message.into(), source: None }
    }

    /// An HTTP answer that is not a success.
    pub fn http(status: u16, message: impl Into<String>) -> Self {
        Cause { status: Some(status), ..Cause::new(Code::for_status(status), message) }
    }

    /// A new message for an already classified failure.
    pub fn from_failure(failure: &Failure, message: impl Into<String>) -> Self {
        Cause { status: failure.status, line: failure.line, other: failure.other.clone(), port: failure.port, ..Cause::new(failure.code, message) }
    }

    pub fn at_line(mut self, line: usize) -> Self {
        self.line = Some(line);
        self
    }
    pub fn other(mut self, other: impl Into<String>) -> Self {
        self.other = Some(other.into());
        self
    }
    pub fn about(mut self, kind: &str, name: impl Into<String>) -> Self {
        self.subject = Some(Subject::new(kind, name));
        self
    }
    pub fn port(mut self, port: u16) -> Self {
        self.port = Some(port);
        self
    }

    /// Wraps `source`, keeping it as the error this cause classifies.
    pub fn wrapping(mut self, source: impl Into<anyhow::Error>) -> Self {
        self.source = Some(source.into());
        self
    }
}

impl fmt::Display for Cause {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for Cause {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        self.source.as_ref().map(|e| {
            let e: &(dyn std::error::Error + Send + Sync + 'static) = e.as_ref();
            e as &(dyn std::error::Error + 'static)
        })
    }
}

/// `result.cause(code, "what failed")`: wraps the error in a `Cause`, keeping it as the source.
pub trait ResultExt<T> {
    fn cause(self, code: Code, message: impl Into<String>) -> anyhow::Result<T>;
}

impl<T, E: Into<anyhow::Error>> ResultExt<T> for Result<T, E> {
    fn cause(self, code: Code, message: impl Into<String>) -> anyhow::Result<T> {
        self.map_err(|e| anyhow::Error::new(Cause::new(code, message).wrapping(e)))
    }
}

/// A classified failure: its code, HTTP status or config line when known, and the redacted
/// error text, which the app shows only as the raw detail.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Failure {
    pub code: Code,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub status: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub line: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub other: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub port: Option<u16>,
    pub raw: String,
}

impl Failure {
    pub fn new(code: Code, raw: impl Into<String>) -> Self {
        Failure { code, status: None, line: None, other: None, port: None, raw: raw.into() }
    }

    pub fn of(error: &anyhow::Error) -> Failure {
        let cause = error.chain().filter_map(|e| e.downcast_ref::<Cause>()).last();
        let (code, status, line) = classify(error);
        Failure {
            code,
            status,
            line,
            other: cause.and_then(|c| c.other.clone()),
            port: cause.and_then(|c| c.port),
            raw: crate::diag::redact(&crate::connection_failure::chain_text(error)),
        }
    }
}

/// The failure to report for a source after an attempt (`fetched`: whether the content came from
/// the server this time). A failure the network caused (`NetworkNotReady`: the attempt never
/// reached the server) does not replace the last real one, nor does a cached copy used
/// meanwhile: the server's own reason stays as it was (a server refusing
/// connections read “待联网后更新” once the network went down). Only a source with no real
/// failure on record reads as waiting for the network.
pub fn settled_failure(source: &str, failure: Option<Failure>, fetched: bool) -> Option<Failure> {
    static REAL: std::sync::OnceLock<parking_lot::Mutex<std::collections::HashMap<String, Failure>>> = std::sync::OnceLock::new();
    let mut real = REAL.get_or_init(Default::default).lock();
    match failure {
        None if fetched => {
            real.remove(source);
            None
        }
        None => real.get(source).cloned(),
        Some(f) if f.code == Code::NetworkNotReady => Some(real.get(source).cloned().unwrap_or(f)),
        Some(f) => {
            real.insert(source.to_string(), f.clone());
            Some(f)
        }
    }
}

impl fmt::Display for Failure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.raw)
    }
}

/// Serializes an optional failure as its text, for API fields that were plain error strings.
pub fn serialize_text<S: serde::Serializer>(failure: &Option<Failure>, serializer: S) -> Result<S::Ok, S::Error> {
    match failure {
        Some(f) => serializer.serialize_some(&f.raw),
        None => serializer.serialize_none(),
    }
}

/// The code of an error: the innermost `Cause` (closest to where it happened), else typed
/// timeout, I/O and TLS errors, else `Failed`.
pub fn classify(error: &anyhow::Error) -> (Code, Option<u16>, Option<usize>) {
    // A failure the network caused (`netstate::Attempt::tag`) is the network's, whatever the
    // timeout or refusal closer to it says.
    if error.chain().any(|e| e.downcast_ref::<Cause>().is_some_and(|c| c.code == Code::NetworkNotReady)) {
        return (Code::NetworkNotReady, None, None);
    }
    if let Some(cause) = error.chain().filter_map(|e| e.downcast_ref::<Cause>()).last() {
        return (cause.code, cause.status, cause.line);
    }
    for e in error.chain() {
        if e.is::<tokio::time::error::Elapsed>() {
            return (Code::FetchTimeout, None, None);
        }
        if e.is::<rustls::Error>() {
            return (Code::FetchTls, None, None);
        }
        if let Some(io) = e.downcast_ref::<std::io::Error>() {
            use std::io::ErrorKind::*;
            if io.get_ref().is_some_and(|inner| inner.is::<rustls::Error>()) {
                return (Code::FetchTls, None, None);
            }
            match io.kind() {
                TimedOut => return (Code::FetchTimeout, None, None),
                ConnectionRefused | ConnectionReset | ConnectionAborted | NotConnected | BrokenPipe | UnexpectedEof | NetworkUnreachable | HostUnreachable
                | NetworkDown | AddrNotAvailable => return (Code::FetchUnreachable, None, None),
                NotFound => return (Code::FileMissing, None, None),
                AddrInUse => return (Code::ListenInUse, None, None),
                _ => {}
            }
        }
        if let Some(h) = e.downcast_ref::<hyper::Error>() {
            if h.is_incomplete_message() || h.is_closed() {
                return (Code::FetchUnreachable, None, None);
            }
        }
    }
    (Code::Failed, None, None)
}

/// What a problem is about. `kind` is a fixed word the app names (`subscription`, `rule_set`,
/// `template`, `database`, `module`, `group`, `file`, `port`, `dns_server`, `interface`,
/// `vpn`, `rule_type`, `config`); `name` is what the person calls it.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct Subject {
    pub kind: String,
    pub name: String,
}

impl Subject {
    pub fn new(kind: &str, name: impl Into<String>) -> Self {
        Subject { kind: kind.into(), name: name.into() }
    }
}

/// One current problem.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Problem {
    pub code: Code,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub subject: Option<Subject>,
    /// Unix seconds of the stale copy used in place of a failed download.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub cache_at: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub status: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub count: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub line: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub port: Option<u16>,
    /// A related name: the process holding a port, the folder of a protected file.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub other: Option<String>,
    /// The redacted error text, for the raw detail only.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub raw: Option<String>,
    /// When it first appeared (Unix ms); kept while it holds.
    #[serde(default)]
    pub since_ms: u64,
}

impl Problem {
    pub fn new(code: Code) -> Self {
        Problem { code, subject: None, cache_at: None, status: None, count: None, line: None, port: None, other: None, raw: None, since_ms: 0 }
    }

    pub fn about(mut self, kind: &str, name: impl Into<String>) -> Self {
        self.subject = Some(Subject::new(kind, name));
        self
    }
    pub fn count(mut self, count: usize) -> Self {
        self.count = Some(count);
        self
    }
    pub fn port(mut self, port: u16) -> Self {
        self.port = Some(port);
        self
    }
    pub fn other(mut self, other: impl Into<String>) -> Self {
        self.other = Some(other.into());
        self
    }
    pub fn raw(mut self, raw: impl AsRef<str>) -> Self {
        self.raw = Some(crate::diag::redact(raw.as_ref()));
        self
    }

    /// A failure about `subject`, with the stale copy's date when one was used instead.
    pub fn failure(failure: &Failure, kind: &str, name: impl Into<String>, cache_at: Option<u64>) -> Self {
        let mut problem = Problem::new(failure.code).about(kind, name);
        problem.status = failure.status;
        problem.line = failure.line;
        problem.cache_at = cache_at;
        problem.other = failure.other.clone();
        problem.port = failure.port;
        problem.raw = Some(failure.raw.clone());
        problem
    }

    /// The problem an error that stops the core describes.
    pub fn fatal(error: &anyhow::Error) -> Self {
        let failure = Failure::of(error);
        let mut problem = Problem::new(failure.code);
        // The innermost cause's subject, as its code (`Failure::of`).
        problem.subject = error.chain().filter_map(|e| e.downcast_ref::<Cause>()).last().and_then(|c| c.subject.clone());
        problem.status = failure.status;
        problem.line = failure.line;
        problem.other = failure.other;
        problem.port = failure.port;
        problem.raw = Some(failure.raw);
        problem
    }

    fn key(&self) -> String {
        let subject = self.subject.as_ref().map(|s| format!("{}={}", s.kind, s.name)).unwrap_or_default();
        format!("{}|{subject}", self.code)
    }
}

/// The line a core that cannot start prints last on stderr.
pub fn fatal_line(error: &anyhow::Error) -> String {
    format!("@problem {}", serde_json::to_string(&Problem::fatal(error)).unwrap_or_default())
}

/// Current problems by section; each section is owned by one part of the core.
#[derive(Default)]
pub struct Board {
    sections: BTreeMap<String, BTreeMap<String, Problem>>,
}

impl Board {
    /// Replaces a section; a problem still present keeps its first-seen time. Returns whether
    /// the list changed.
    pub fn replace(&mut self, section: &str, problems: Vec<Problem>, now_ms: u64) -> bool {
        let old = self.sections.remove(section).unwrap_or_default();
        let mut new = BTreeMap::new();
        for mut problem in problems {
            let key = problem.key();
            problem.since_ms = old.get(&key).map(|p| p.since_ms).unwrap_or(now_ms);
            new.insert(key, problem);
        }
        let changed = !same(&old, &new);
        if !new.is_empty() {
            self.sections.insert(section.to_string(), new);
        }
        changed
    }

    pub fn list(&self) -> Vec<Problem> {
        let mut all: Vec<Problem> = self.sections.values().flat_map(|s| s.values().cloned()).collect();
        all.sort_by(|a, b| a.since_ms.cmp(&b.since_ms).then_with(|| a.key().cmp(&b.key())));
        all
    }
}

fn same(a: &BTreeMap<String, Problem>, b: &BTreeMap<String, Problem>) -> bool {
    a.len() == b.len() && a.iter().zip(b).all(|((ka, pa), (kb, pb))| ka == kb && Problem { since_ms: 0, ..pa.clone() } == Problem { since_ms: 0, ..pb.clone() })
}

static BOARD: Mutex<Option<Board>> = Mutex::new(None);

/// Replaces the problems of `section` (e.g. `config` after a reload) and tells listeners.
pub fn replace(section: &str, problems: Vec<Problem>) {
    let list = {
        let mut board = BOARD.lock();
        let board = board.get_or_insert_with(Board::default);
        if !board.replace(section, problems, crate::live::now_ms()) {
            return;
        }
        board.list()
    };
    crate::live::publish("problems", &serde_json::to_string(&list).unwrap_or_else(|_| "[]".into()));
}

/// Sets or clears a single runtime condition, owned by `section`.
pub fn set(section: &str, problem: Option<Problem>) {
    replace(section, problem.into_iter().collect());
}

/// Clears every section whose name starts with `prefix` (per-item runtime conditions that a
/// reload makes stale, such as `dns-refused:<server>`).
pub fn clear_prefix(prefix: &str) {
    let list = {
        let mut board = BOARD.lock();
        let Some(board) = board.as_mut() else { return };
        let before = board.sections.len();
        board.sections.retain(|name, _| !name.starts_with(prefix));
        if board.sections.len() == before {
            return;
        }
        board.list()
    };
    crate::live::publish("problems", &serde_json::to_string(&list).unwrap_or_else(|_| "[]".into()));
}

pub fn list() -> Vec<Problem> {
    BOARD.lock().as_ref().map(Board::list).unwrap_or_default()
}

/// The problems a loaded profile has: its subscriptions and templates, modules, groups left
/// without nodes, nodes gone from the node scope, rules without their database.
pub fn of_config(cfg: &crate::config::Config) -> Vec<Problem> {
    let mut problems = Vec::new();
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or_default();
    for source in &cfg.subscriptions {
        let kind = if source.template.is_some() { "template" } else { "subscription" };
        if let Some(failure) = &source.last_error {
            // A copy is in use when nodes (or a template) still loaded; its date is the last download.
            let kept = source.node_count > 0 || source.template.is_some();
            problems.push(Problem::failure(failure, kind, &source.group, kept.then_some(source.metadata.last_fetch).flatten()));
        }
        let meta = &source.metadata;
        if let (Some(total), Some(up), Some(down)) = (meta.total, meta.upload, meta.download) {
            if total > 0 && up.saturating_add(down) >= total {
                problems.push(Problem::new(Code::SubscriptionDepleted).about("subscription", &source.group));
            }
        }
        if meta.expire.is_some_and(|expire| expire > 0 && expire <= now) {
            problems.push(Problem::new(Code::SubscriptionExpired).about("subscription", &source.group));
        }
    }
    for module in &cfg.module_status {
        if let Some(error) = &module.error {
            problems.push(Problem::new(Code::ModuleFailed).about("module", &module.name).raw(error));
        }
        if let Some(failure) = &module.stale {
            problems.push(Problem::failure(failure, "module", &module.name, None));
        }
    }
    for group in cfg.groups.iter().filter(|g| g.empty) {
        problems.push(Problem::new(Code::GroupEmpty).about("group", &group.name));
    }
    if cfg.node_scope_missing > 0 {
        problems.push(Problem::new(Code::ScopeMissing).count(cfg.node_scope_missing));
    }
    use crate::rule::Matcher;
    if cfg.general.geoip_db.is_none() && cfg.rules.iter().any(|r| matches!(r.matcher, Matcher::GeoIp { .. })) {
        problems.push(Problem::new(Code::RuleNoDatabase).about("rule_type", "GEOIP"));
    }
    if cfg.general.asn_db.is_none() && cfg.rules.iter().any(|r| matches!(r.matcher, Matcher::IpAsn { .. })) {
        problems.push(Problem::new(Code::RuleNoDatabase).about("rule_type", "IP-ASN"));
    }
    let ignoring: Vec<_> = cfg.rules.iter().filter(|rule| !rule.ignored.is_empty()).collect();
    if let Some(first) = ignoring.first() {
        problems.push(Problem::new(Code::RuleOptionIgnored).about("rule", first.to_string()).other(first.ignored.join(", ")).count(ignoring.len()));
    }
    let unusable: Vec<_> = cfg.hosts.iter().filter(|(name, _)| !crate::dns::is_host_name(name)).collect();
    if let Some((first, _)) = unusable.first() {
        problems.push(Problem::new(Code::HostLineIgnored).about("host", first).count(unusable.len()));
    }
    problems
}

/// Rule sets and databases whose latest load failed; a set that still matches its last copy
/// carries that copy's date.
pub fn of_rule_sets(sets: &[std::sync::Arc<crate::ruleset::RuleSet>]) -> Vec<Problem> {
    sets.iter()
        .filter_map(|set| {
            let status = set.status.lock();
            let failure = status.error.as_ref()?;
            let kind = if set.geosite_tag.is_some() || set.geoip_tag.is_some() { "database" } else { "rule_set" };
            let kept = set.data.read().loaded;
            Some(Problem::failure(failure, kind, &set.source, if kept { status.updated_at } else { None }))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use anyhow::Context;

    /// The network going down must not rewrite a real failure as “waiting”.
    #[test]
    fn a_network_wait_keeps_the_last_real_failure() {
        let source = "http://settled.test/sub";
        let refused = Failure::of(&anyhow::Error::new(std::io::Error::from(std::io::ErrorKind::ConnectionRefused)).context("connect download server"));
        let waiting = Failure { code: Code::NetworkNotReady, status: None, line: None, other: None, port: None, raw: "the network is not ready".into() };
        assert_eq!(settled_failure(source, Some(refused.clone()), false), Some(refused.clone()));
        assert_eq!(settled_failure(source, Some(waiting.clone()), false), Some(refused.clone()), "the server's reason stays");
        assert_eq!(settled_failure(source, None, false), Some(refused.clone()), "a cached copy meanwhile keeps it too");
        assert_eq!(settled_failure(source, None, true), None, "a download clears it");
        assert_eq!(settled_failure(source, Some(waiting.clone()), false), Some(waiting), "nothing real on record: waiting for the network");
    }

    #[test]
    fn every_code_is_listed_for_the_app_catalog() {
        let listed = include_str!("../resources/problem-codes.txt");
        let listed: Vec<&str> = listed.lines().map(str::trim).filter(|l| !l.is_empty() && !l.starts_with('#')).collect();
        let codes: Vec<&str> = Code::ALL.iter().map(|c| c.name()).collect();
        assert_eq!(listed, codes, "resources/problem-codes.txt must list every Code, in order");
    }

    #[test]
    fn the_innermost_cause_names_the_failure() {
        let error = Err::<(), _>(anyhow::Error::new(Cause::new(Code::FetchNoNodes, "subscription contains notices but no usable nodes")))
            .cause(Code::FetchInvalid, "downloaded resource is invalid")
            .context("download failed")
            .unwrap_err();
        assert_eq!(classify(&error).0, Code::FetchNoNodes);
        assert_eq!(format!("{error:#}"), "download failed: downloaded resource is invalid: subscription contains notices but no usable nodes");
    }

    #[test]
    fn http_statuses_have_their_own_codes() {
        for (status, code) in [
            (403, Code::FetchDenied),
            (401, Code::FetchDenied),
            (404, Code::FetchNotFound),
            (429, Code::FetchRateLimited),
            (502, Code::FetchServerError),
            (418, Code::FetchInvalid),
        ] {
            let error = anyhow::Error::new(Cause::http(status, format!("HTTP {status}"))).context("download failed after 1 attempt(s)");
            assert_eq!(classify(&error), (code, Some(status), None), "{status}");
        }
    }

    #[test]
    fn typed_errors_are_classified_without_reading_their_text() {
        let refused = anyhow::Error::new(std::io::Error::from(std::io::ErrorKind::ConnectionRefused)).context("connect download server");
        assert_eq!(classify(&refused).0, Code::FetchUnreachable);
        let tls = anyhow::Error::new(std::io::Error::new(std::io::ErrorKind::InvalidData, rustls::Error::General("bad".into())));
        assert_eq!(classify(&tls).0, Code::FetchTls);
        let missing = anyhow::Error::new(std::io::Error::from(std::io::ErrorKind::NotFound));
        assert_eq!(classify(&missing).0, Code::FileMissing);
        assert_eq!(classify(&anyhow::anyhow!("timed out reading something")).0, Code::Failed, "words are not a classification");
    }

    #[test]
    fn a_replaced_section_drops_what_no_longer_holds_and_keeps_first_seen_times() {
        let mut board = Board::default();
        let a = Problem::new(Code::GroupEmpty).about("group", "A");
        let b = Problem::new(Code::GroupEmpty).about("group", "B");
        assert!(board.replace("config", vec![a.clone(), b.clone()], 10));
        assert!(!board.replace("config", vec![a.clone(), b.clone()], 20), "unchanged");
        assert!(board.replace("config", vec![b.clone()], 30));
        let list = board.list();
        assert_eq!((list.len(), list[0].since_ms), (1, 10));
        assert!(board.replace("runtime:vpn", vec![Problem::new(Code::VpnPresent)], 40));
        assert!(board.replace("config", vec![], 50));
        assert_eq!(board.list().iter().map(|p| p.code).collect::<Vec<_>>(), [Code::VpnPresent]);
    }

    #[test]
    fn a_profile_reports_its_failed_sources_with_the_copy_in_use() {
        let mut cfg = crate::config::Config::default();
        let source = |name: &str, nodes: usize, failure: Option<Failure>| crate::subscription::SubscriptionInfo {
            group: name.into(),
            url: format!("https://example.com/{name}"),
            metadata: crate::ruleset::FetchMetadata {
                last_fetch: Some(1_795_679_602),
                total: Some(100),
                upload: Some(60),
                download: Some(40),
                ..Default::default()
            },
            last_error: failure,
            node_count: nodes,
            notices: vec![],
            skipped: vec![],
            nodes: vec![],
            groups: vec![],
            rules: None,
            change: None,
            template: None,
        };
        cfg.subscriptions.push(source("测试", 12, Some(Failure::new(Code::FetchNoNodes, "subscription contains notices but no usable nodes"))));
        cfg.subscriptions.push(source("新订阅", 0, Some(Failure::new(Code::FetchTimeout, "download timed out"))));
        let problems = of_config(&cfg);
        let find = |code: Code, name: &str| problems.iter().find(|p| p.code == code && p.subject.as_ref().is_some_and(|s| s.name == name)).cloned();
        assert_eq!(find(Code::FetchNoNodes, "测试").unwrap().cache_at, Some(1_795_679_602), "the stale copy's date");
        assert_eq!(find(Code::FetchTimeout, "新订阅").unwrap().cache_at, None, "no copy to fall back on");
        assert!(find(Code::SubscriptionDepleted, "测试").is_some());
    }

    #[test]
    fn rules_with_options_nothing_reads_are_reported_once() {
        let of = |rules: &str| of_config(&crate::config::Config::parse(&format!("[Rule]\n{rules}FINAL,DIRECT\n")).unwrap());
        assert!(of("IP-CIDR,10.0.0.0/8,DIRECT,no-resolve\n").is_empty());
        let found = of("IP-CIDR,10.0.0.0/8,DIRECT,no-reslove\nDOMAIN,a.test,REJECT,pre-matching\n");
        assert_eq!((found.len(), found[0].code, found[0].count, found[0].other.as_deref()), (1, Code::RuleOptionIgnored, Some(2), Some("no-reslove")));
    }

    /// They used to be kept and match nothing; refusing them stopped profiles that had worked.
    #[test]
    fn a_host_line_that_names_no_host_is_left_out_and_told() {
        let text = "[Host]\nexample.com:443 = 1.2.3.4\na.test/x = 1.2.3.4\nfe80::1 = 1.2.3.4\nok.test = 5.6.7.8\n[Rule]\nFINAL,DIRECT\n";
        let cfg = crate::config::Config::parse(text).unwrap();
        let hosts = crate::dns::Hosts::parse(&cfg.hosts).unwrap();
        assert!(hosts.lookup("ok.test").is_some() && hosts.lookup("example.com").is_none());
        crate::router::Router::new(&cfg).unwrap();
        let found = of_config(&cfg);
        assert_eq!((found.len(), found[0].code, found[0].count), (1, Code::HostLineIgnored, Some(3)));
        assert_eq!(found[0].subject.as_ref().map(|subject| subject.name.as_str()), Some("example.com:443"));
    }

    #[test]
    fn a_fatal_error_prints_one_parsable_line() {
        let error = anyhow::Error::new(Cause::new(Code::ConfigLine, "unknown key").at_line(12)).context("load config");
        let line = fatal_line(&error);
        let problem: Problem = serde_json::from_str(line.strip_prefix("@problem ").unwrap()).unwrap();
        assert_eq!((problem.code, problem.line), (Code::ConfigLine, Some(12)));
    }
}
