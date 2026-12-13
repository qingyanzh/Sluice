//! Egress guard: the traffic of chosen apps and domains may only leave through nodes whose
//! measured exit address is inside the allowed ranges. Everything else is rejected, so a
//! guarded request is refused rather than ever reaching its service from the real address.
//!
//! ```text
//! [Egress Guard]
//! strict = true
//! recheck = 60
//! chatgpt = apps="com.openai.chat,com.openai.codex", domains="chatgpt.com,openai.com", policy=IPEqual, expect-ip="203.0.113.7/32", probe=https://chatgpt.com/cdn-cgi/trace
//! ```
//!
//! - A guard matches a connection by the client's app (bundle identifier of the outermost
//!   `.app` around the process) or by the target domain (the name itself or any subdomain).
//! - `teams=` are the vendor's code-signing Team IDs: any app or tool the vendor signed is
//!   the service's, even one no list names yet (Claude Code beside Claude). Only for vendors
//!   whose every app is the service; a vendor that also ships a browser keeps to bundle ids.
//! - A program none of the guards names that reaches a guarded domain is a *suspect*: its
//!   other connections are guarded too for an hour after its last visit, and `/v1/guard`
//!   lists it so the app can ask to add it for good. Browsers, system services and Sluice
//!   itself are never suspects.
//! - Two last nets check the logic above rather than trust it. Every few seconds each
//!   connection Sluice carries is judged again by an independent matcher (`Guard::audit`): one
//!   that should be guarded and is not, or that leaves directly or through an exit known to be
//!   wrong, is closed at once (it reconnects through the guard) and reported as a violation.
//! - And every connected socket on this Mac is swept (`Guard::sweep`): one
//!   that leaves for the internet without Sluice carrying it (an app ignoring the system proxy,
//!   a socket bound past the tunnel) is a bypass. A bypass from a guarded or suspected program,
//!   or to a guarded address range, is a leak: logged, listed in `/v1/guard` and announced.
//! - `companions=` are hosts the service's pages and tools also use but that other services
//!   share (analytics, sign-in, bot checks). They are guarded only for a program that reached
//!   one of the guard's domains within the last ten minutes, so a browser on chatgpt.com has
//!   the page's statistics guarded too while other apps using the same hosts are untouched.
//!   A matching connection ignores the rules and the outbound mode: it only goes through
//!   `policy`, and only through a node of it whose exit is verified.
//! - A node is verified by fetching `probe` through it three times, each over a new
//!   connection: every sample must give the same address, inside `expect-ip`, and not one
//!   of this machine's own public addresses. The result is trusted for `recheck` seconds;
//!   past that a new guarded connection waits for a fresh check instead of going ahead.
//! - Unknown, failed, mismatched, rotating and leaking exits are all rejections. A node
//!   that stops being verified has its guarded connections closed.
//! - UDP and ICMP of a guarded connection are rejected unless `udp=allow` (apps fall back to
//!   TCP); IPv6 literals are rejected unless `expect-ip` has an IPv6 range.
//! - `strict` (default true) asks the app to keep a kill switch: guarded traffic must not
//!   bypass Sluice when it is not running. The core only reports it.

pub(crate) mod udp;

use anyhow::{anyhow, bail, Context, Result};
use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use parking_lot::Mutex;
use std::time::{Duration, Instant};

use crate::util::{Host, Target};

/// One `[Egress Guard]` entry.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuardDef {
    pub name: String,
    /// Bundle identifiers, lowercase.
    pub apps: Vec<String>,
    /// Domain suffixes, lowercase, without a leading dot.
    pub domains: Vec<String>,
    pub policy: String,
    pub expect: Vec<ipnet::IpNet>,
    /// An https URL answering with the caller's address (a Cloudflare trace, JSON `{"ip"}` or plain text).
    pub probe: String,
    pub udp: bool,
    /// Restrict permitted datagrams to QUIC on UDP/443.
    pub quic_only: bool,
    /// Destination ports an app match is limited to (empty: every port). Domain matches
    /// ignore it. `ports=80,443` guards a mail app's remote content but not its IMAP/SMTP.
    pub ports: Vec<u16>,
    /// `mode=route`: the guard picks the path itself (its `policy`, any verified node of it).
    /// The default, `mode=watch`, leaves the path to the rules and the outbound mode and only
    /// lets a connection through when the node they chose has a verified exit.
    pub route: bool,
    /// Route mode: where its traffic may go, in order of preference: policy groups (any of
    /// their nodes, current choice first) and single nodes. `policy=` alone means one group.
    pub nodes: Vec<String>,
    /// Shared hosts guarded only for a program that recently used this guard's domains.
    pub companions: Vec<String>,
    /// Address ranges the service owns (Telegram's data centres): a connection to one is the
    /// service's even when no name and no known app tells so.
    pub ips: Vec<ipnet::IpNet>,
    /// Code-signing Team IDs of the vendor, uppercase.
    pub teams: Vec<String>,
    /// `exit-family=ipv4|ipv6`: which kind of address the node leaves from. A node whose
    /// server has both picks one itself when it is handed a name; with a family set, Sluice
    /// resolves the name through the node (DNS over HTTPS) for that family and hands it the
    /// address, so the service and the check both see that family's exit.
    pub family: ExitFamily,
}

/// Which address family a guard's exit uses (`exit-family=`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ExitFamily {
    /// The node decides (it is handed the name).
    #[default]
    Any,
    V4,
    V6,
}

impl ExitFamily {
    pub fn name(self) -> &'static str { match self { Self::Any => "any", Self::V4 => "ipv4", Self::V6 => "ipv6" } }
    /// Whether `ip` is of this family (every address is, for `Any`).
    pub fn admits(self, ip: &IpAddr) -> bool { match self { Self::Any => true, Self::V4 => ip.is_ipv4(), Self::V6 => ip.is_ipv6() } }
}

/// How long a suspect's other connections stay guarded after its last visit to the service.
pub const SUSPECT_WINDOW: Duration = Duration::from_secs(3600);
/// A program becomes a suspect only by coming back: this many connections to the service,
/// spread over `SUSPECT_SPREAD` within `SUSPECT_WATCH`. One fetch of a page (all its
/// connections in a few seconds) stays a plain visit, guarded by its domains alone.
pub const SUSPECT_CONTACTS: u32 = 3;
pub const SUSPECT_SPREAD: Duration = Duration::from_secs(30);
pub const SUSPECT_WATCH: Duration = Duration::from_secs(600);

/// A program that reached a guarded domain without being one of the guard's apps.
#[derive(Clone, Debug)]
pub struct Suspect {
    pub index: usize,
    pub process: String,
    pub path: String,
    pub bundle: Option<String>,
    pub team: Option<String>,
    pub script: Option<String>,
    pub since_ms: u64,
    pub last: Instant,
}

impl Suspect {
    /// What `apps=` would name it by: its bundle, the script it runs, else its executable.
    pub fn app_id(&self) -> String {
        self.bundle.clone().or_else(|| self.script.clone()).unwrap_or_else(|| format!("exe:{}", self.process.to_ascii_lowercase()))
    }
}

/// How long a socket must stay unaccounted for before it counts as a bypass: a connection
/// Sluice is carrying shows up in its own list a moment after the socket opens.
pub const BYPASS_GRACE: Duration = Duration::from_secs(8);

/// A socket that reached the internet without Sluice.
#[derive(Clone, Debug)]
pub struct Bypass {
    /// The guard it leaks for; None for a program no guard is about.
    pub index: Option<usize>,
    pub process: String,
    pub path: Option<String>,
    pub pid: i32,
    pub remote: SocketAddr,
    pub udp: bool,
    pub first_ms: u64,
    pub last_ms: u64,
    pub count: u64,
}

/// A connection the audit found not following the guard, and closed.
#[derive(Clone, Debug)]
pub struct Violation {
    pub index: usize,
    /// `unguarded` (should be guarded, was not), `direct` (guarded, leaving directly), `exit`
    /// (guarded, through an exit known to be wrong).
    pub kind: &'static str,
    /// Why it should be guarded: `domain`, `address`, `app`, `suspect`, `companion`, `guard`.
    pub why: &'static str,
    pub target: String,
    pub process: Option<String>,
    pub path: Option<String>,
    pub outbound: String,
    pub time_ms: u64,
}

/// The sweep's findings.
#[derive(Default)]
struct Monitor {
    /// Connections Sluice carries, checked by the audit (all checks, and at the last one).
    audited: u64,
    carried: usize,
    violations: Vec<Violation>,
    violation_total: u64,
    sweeps: u64,
    sees_all: bool,
    /// Programs with sockets the last sweep could see (1 or 0: it sees none but its own).
    processes: usize,
    /// First sighting of each unaccounted socket.
    pending: HashMap<crate::process::Flow, Instant>,
    /// Sockets already counted, with the guard they counted for (`None`: an unrelated
    /// bypass), so each is counted once per classification: a socket counted as unrelated is
    /// counted again if its program later becomes guarded or a suspect.
    /// With the suspect list's epoch it was judged at: an unrelated socket is judged again only
    /// after the list changed, the only thing that can make it guarded later.
    counted: HashMap<crate::process::Flow, (Option<usize>, u64)>,
    /// Leaks for a guard, newest last.
    leaks: Vec<Bypass>,
    /// Other bypassing programs, by path.
    others: HashMap<String, Bypass>,
}

/// Who made a connection, as far as it can be told.
#[derive(Clone, Debug, Default)]
struct Identity {
    bundle: Option<String>,
    team: Option<String>,
    script: Option<String>,
    exe: String,
}

/// How long after reaching a guarded domain a program's companion hosts stay guarded.
pub const COMPANION_WINDOW: Duration = Duration::from_secs(600);

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuardConfig {
    pub defs: Vec<GuardDef>,
    pub strict: bool,
    pub recheck: Duration,
    /// Guarded names use fake-IP DNS locally; opt-in ECH permits sanitized HTTPS records
    /// queried through the verified proxy, never through the physical resolver.
    pub local_dns: bool,
    /// Fetch HTTPS records through a verified exit, preserving fake-IP identity.
    pub ech: bool,
    /// Strict mode: apps' own DNS over HTTPS/TLS/QUIC is refused.
    pub block_encrypted_dns: bool,
    /// Strict mode: the app keeps a kill switch (pf on the helper backend). Reported only.
    pub kill_switch: bool,
    /// Enhanced mode routes IPv6 into the tunnel even on a network that has none yet, so IPv6
    /// that appears later (a new Wi-Fi, wake) cannot go around Sluice. Not tied to strict mode.
    pub block_ipv6_bypass: bool,
    /// WebRTC's STUN/TURN (UDP, or detected/standard-port TCP) (how a browser learns its public address) never goes
    /// DIRECT: it takes the proxy or is refused. Not tied to strict mode.
    pub block_webrtc_leak: bool,
}

impl Default for GuardConfig {
    fn default() -> Self {
        GuardConfig { defs: Vec::new(), strict: true, recheck: Duration::from_secs(60), local_dns: true, ech: false, block_encrypted_dns: true, kill_switch: true,
            block_ipv6_bypass: true, block_webrtc_leak: true }
    }
}

/// UDP ports of STUN and TURN (RFC 8489, 8656; 5349 is TURN over DTLS) and the ones Google's
/// and Twilio's public STUN servers listen on: what a browser asks to learn its public address.
pub fn is_webrtc_discovery(port: u16) -> bool {
    matches!(port, 3478 | 3479 | 5349 | 5350 | 19302..=19309)
}

/// A STUN request (RFC 8489; TURN's Allocate is one too) on any port: how WebRTC asks a server
/// which address it comes from. Sites run STUN and TURN on ports of their own (TURN often on
/// 443), so the port alone does not tell. Indications and responses are not asked for.
pub fn is_stun_request(data: &[u8]) -> bool {
    is_stun_request_prefix(data) && usize::from(u16::from_be_bytes([data[2], data[3]])) == data.len() - 20
}

/// TCP may contain several STUN messages in a single read. The header alone is sufficient
/// to refuse address discovery before forwarding any of it; partial headers are not enough.
pub fn is_stun_request_prefix(data: &[u8]) -> bool {
    if data.len() < 20 || data[0] & 0xC0 != 0 || data[4..8] != [0x21, 0x12, 0xA4, 0x42] { return false; }
    let length = usize::from(u16::from_be_bytes([data[2], data[3]]));
    let kind = u16::from_be_bytes([data[0], data[1]]);
    length % 4 == 0 && kind & 0x0110 == 0
}

/// A web browser's process (its helpers and every WebKit view's processes included): where a
/// web page can run WebRTC and read the address it learns. Native apps (meeting, game, chat)
/// use STUN for their own calls, often over DIRECT on purpose, and are left to their rules.
/// Besides the browsers named here, any Chromium-family browser (its helpers live in
/// `<Name> Framework.framework/…/Helpers/`) and any Firefox-family one (`firefox`,
/// `plugin-container`) counts; Electron and CEF apps, which ship Chromium for their own
/// windows, do not.
pub fn is_browser(path: &str) -> bool {
    const BROWSERS: [&str; 11] = ["/Google Chrome.app/", "/Google Chrome Canary.app/", "/Chromium.app/", "/Microsoft Edge.app/",
        "/Brave Browser.app/", "/Arc.app/", "/Opera.app/", "/Vivaldi.app/", "/Firefox.app/", "/Safari.app/", "/com.apple.WebKit."];
    if BROWSERS.iter().any(|b| path.contains(b)) { return true; }
    let chromium = path.contains(" Framework.framework/") && path.contains("/Helpers/")
        && !path.contains("/Electron Framework.framework/") && !path.contains("/Chromium Embedded Framework.framework/");
    let firefox = path.contains(".app/Contents/MacOS/") && matches!(path.rsplit('/').next(), Some("firefox" | "plugin-container"));
    chromium || firefox
}

fn flag(name: &str, value: &str) -> Result<bool> {
    match value { "true" | "1" => Ok(true), "false" | "0" => Ok(false), _ => bail!("{name} must be true or false") }
}

pub const DEFAULT_PROBE: &str = "https://api.ipify.org/?format=json";
/// A service reachable over both families, for seeing which one a node picks.
pub const DUAL_STACK_PROBE: &str = "https://www.cloudflare.com/cdn-cgi/trace";
const SAMPLES: usize = 3;
const PROBE_TIMEOUT: Duration = Duration::from_secs(8);
/// How long a guarded connection waits for its node to be checked before it is rejected.
pub const WAIT: Duration = Duration::from_secs(12);

/// Splits on commas outside double quotes.
fn split_quoted(s: &str) -> Vec<&str> {
    let (mut out, mut quoted, mut start) = (Vec::new(), false, 0);
    for (i, c) in s.char_indices() {
        match c {
            '"' => quoted = !quoted,
            ',' if !quoted => { out.push(s[start..i].trim()); start = i + 1; }
            _ => {}
        }
    }
    out.push(s[start..].trim());
    out.into_iter().filter(|p| !p.is_empty()).collect()
}

fn unquote(s: &str) -> &str { s.strip_prefix('"').and_then(|s| s.strip_suffix('"')).unwrap_or(s) }

fn items(v: &str) -> Vec<String> {
    v.split(',').map(|s| s.trim().to_ascii_lowercase()).filter(|s| !s.is_empty()).collect()
}

impl GuardConfig {
    /// One line of the section: `strict = …`, `recheck = …`, or a guard.
    pub fn set(&mut self, line: &str) -> Result<()> {
        let (name, value) = line.split_once('=').ok_or_else(|| anyhow!("expected `name = parameters`"))?;
        let (name, value) = (name.trim(), value.trim());
        match name {
            "strict" => { self.strict = flag(name, value)?; return Ok(()); }
            "ech" => { self.ech = flag(name, value)?; return Ok(()); }
            "local-dns" => { self.local_dns = flag(name, value)?; return Ok(()); }
            "block-encrypted-dns" => { self.block_encrypted_dns = flag(name, value)?; return Ok(()); }
            "kill-switch" => { self.kill_switch = flag(name, value)?; return Ok(()); }
            "block-ipv6-bypass" => { self.block_ipv6_bypass = flag(name, value)?; return Ok(()); }
            "block-webrtc-leak" => { self.block_webrtc_leak = flag(name, value)?; return Ok(()); }
            "recheck" => {
                let secs: u64 = value.parse().map_err(|_| anyhow!("bad recheck {value:?}"))?;
                if !(10..=3600).contains(&secs) { bail!("recheck must be 10 to 3600 seconds"); }
                self.recheck = Duration::from_secs(secs);
                return Ok(());
            }
            _ => {}
        }
        if name.is_empty() || name.contains([',', '"', '=']) { bail!("invalid guard name"); }
        if self.defs.iter().any(|d| d.name == name) { bail!("duplicate guard {name:?}"); }
        let mut params = HashMap::new();
        for part in split_quoted(value) {
            let (k, v) = part.split_once('=').ok_or_else(|| anyhow!("guard {name:?}: expected key=value, got {part:?}"))?;
            if params.insert(k.trim().to_ascii_lowercase(), unquote(v.trim()).to_string()).is_some() {
                bail!("guard {name:?}: duplicate {}", k.trim());
            }
        }
        let supported = ["apps", "domains", "policy", "expect-ip", "probe", "udp", "ports", "mode", "nodes", "companions", "ips", "teams", "exit-family"];
        let mut unknown: Vec<&str> = params.keys().map(String::as_str).filter(|k| !supported.contains(k)).collect();
        unknown.sort_unstable();
        if !unknown.is_empty() { bail!("guard {name:?}: unsupported parameter(s): {}", unknown.join(", ")); }
        let apps = params.get("apps").map(|v| items(v)).unwrap_or_default();
        let domains: Vec<String> = params.get("domains").map(|v| items(v)).unwrap_or_default()
            .into_iter().map(|d| d.trim_start_matches("*.").trim_start_matches('.').to_string()).collect();
        if let Some(bad) = domains.iter().find(|d| d.is_empty() || d.contains(['/', ':', ' ', '*'])) { bail!("guard {name:?}: bad domain {bad:?}"); }
        let ips = params.get("ips").map(|v| v.split(',').map(str::trim).filter(|s| !s.is_empty()).map(|s| {
            s.parse::<ipnet::IpNet>().or_else(|_| s.parse::<IpAddr>().map(ipnet::IpNet::from)).map_err(|_| anyhow!("guard {name:?}: bad ips {s:?}"))
        }).collect::<Result<Vec<_>>>()).transpose()?.unwrap_or_default();
        if let Some(net) = ips.iter().find(|n| n.prefix_len() < 8) { bail!("guard {name:?}: ips {net} is too wide"); }
        let teams: Vec<String> = params.get("teams").map(|v| v.split(',').map(|t| t.trim().to_ascii_uppercase()).filter(|t| !t.is_empty()).collect()).unwrap_or_default();
        if let Some(bad) = teams.iter().find(|t| t.len() != 10 || !t.bytes().all(|b| b.is_ascii_alphanumeric())) { bail!("guard {name:?}: bad team {bad:?}"); }
        if apps.is_empty() && domains.is_empty() && ips.is_empty() && teams.is_empty() { bail!("guard {name:?} needs apps=, domains=, ips= or teams="); }
        let companions: Vec<String> = params.get("companions").map(|v| items(v)).unwrap_or_default()
            .into_iter().map(|d| d.trim_start_matches("*.").trim_start_matches('.').to_string()).collect();
        if let Some(bad) = companions.iter().find(|d| d.is_empty() || d.contains(['/', ':', ' ', '*'])) { bail!("guard {name:?}: bad companion {bad:?}"); }
        if !companions.is_empty() && domains.is_empty() { bail!("guard {name:?}: companions= follow domains= and need it"); }
        let route = match params.get("mode").map(String::as_str) {
            None | Some("watch") => false, Some("route") => true,
            Some(other) => bail!("guard {name:?}: mode must be watch or route, not {other:?}"),
        };
        let policy = params.get("policy").cloned().unwrap_or_default();
        let mut nodes: Vec<String> = params.get("nodes").map(|v| v.split(',').map(str::trim).filter(|s| !s.is_empty()).map(String::from).collect()).unwrap_or_default();
        if !nodes.is_empty() && !route { bail!("guard {name:?}: nodes= needs mode=route"); }
        if route && nodes.is_empty() && !policy.is_empty() { nodes.push(policy.clone()); }
        if route && nodes.is_empty() { bail!("guard {name:?}: mode=route needs nodes= (policy groups or nodes to use)"); }
        let expect = params.get("expect-ip").map(|v| v.split(',').map(str::trim).filter(|s| !s.is_empty()).map(|s| {
            s.parse::<ipnet::IpNet>().or_else(|_| s.parse::<IpAddr>().map(ipnet::IpNet::from)).map_err(|_| anyhow!("guard {name:?}: bad expect-ip {s:?}"))
        }).collect::<Result<Vec<_>>>()).transpose()?.unwrap_or_default();
        if expect.is_empty() { bail!("guard {name:?} needs expect-ip= (an address or range the exit must be in)"); }
        if let Some(net) = expect.iter().find(|n| n.prefix_len() == 0) { bail!("guard {name:?}: expect-ip {net} allows every address"); }
        let probe = params.get("probe").cloned().unwrap_or_else(|| DEFAULT_PROBE.to_string());
        let uri: http::Uri = probe.parse().with_context(|| format!("guard {name:?}: bad probe URL"))?;
        if uri.scheme_str() != Some("https") || uri.host().is_none() { bail!("guard {name:?}: probe must be an https URL"); }
        let udp = match params.get("udp").map(String::as_str) {
            None | Some("block") => false, Some("allow" | "quic") => true,
            Some(other) => bail!("guard {name:?}: udp must be block, quic or allow, not {other:?}"),
        };
        let quic_only = params.get("udp").is_some_and(|mode| mode == "quic");
        let ports = params.get("ports").map(|v| v.split(',').map(str::trim).filter(|s| !s.is_empty())
            .map(|p| p.parse::<u16>().ok().filter(|p| *p > 0).ok_or_else(|| anyhow!("guard {name:?}: bad port {p:?}"))).collect::<Result<Vec<_>>>())
            .transpose()?.unwrap_or_default();
        if !ports.is_empty() && apps.is_empty() { bail!("guard {name:?}: ports= limits apps= and needs it"); }
        let family = match params.get("exit-family").map(|v| v.to_ascii_lowercase()).as_deref() {
            None | Some("any") => ExitFamily::Any, Some("ipv4" | "4") => ExitFamily::V4, Some("ipv6" | "6") => ExitFamily::V6,
            Some(other) => bail!("guard {name:?}: exit-family must be ipv4, ipv6 or any, not {other:?}"),
        };
        if family != ExitFamily::Any && !expect.iter().any(|n| family.admits(&n.addr())) {
            bail!("guard {name:?}: exit-family={} but expect-ip has no {} address", family.name(), family.name());
        }
        self.defs.push(GuardDef { name: name.to_string(), apps, domains, policy, expect, probe, udp, quic_only, ports, route, nodes, companions, ips, teams, family });
        Ok(())
    }
}

/// What a check found out about one node's exit for one guard.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    Verified,
    /// The exit is outside the allowed ranges.
    Mismatch,
    /// Samples disagreed: the node rotates its exit.
    Unstable,
    /// The exit is one of this machine's own public addresses.
    Leak,
    /// The check could not complete.
    Failed,
}

impl State {
    pub fn name(self) -> &'static str {
        match self {
            State::Verified => "verified",
            State::Mismatch => "mismatch",
            State::Unstable => "unstable",
            State::Leak => "leak",
            State::Failed => "failed",
        }
    }
}

#[derive(Clone, Debug)]
pub struct Exit {
    pub state: State,
    pub ips: Vec<IpAddr>,
    pub error: Option<String>,
    pub checked: Instant,
    /// `netstate::asleep_so_far` when checked: `Instant` stops while the Mac sleeps.
    pub asleep: Duration,
    pub checked_ms: u64,
}

impl Exit {
    /// Time since the check, sleep included: an exit verified before a night asleep is not
    /// still fresh in the morning.
    pub fn age(&self) -> Duration {
        self.checked.elapsed() + crate::netstate::asleep_so_far().saturating_sub(self.asleep)
    }
}

/// The verdict for one sample set.
pub fn judge(def: &GuardDef, samples: &[Result<IpAddr, String>], real: &[IpAddr]) -> (State, Vec<IpAddr>, Option<String>) {
    let mut ips: Vec<IpAddr> = samples.iter().filter_map(|s| s.as_ref().ok().copied()).collect();
    let errors: Vec<&String> = samples.iter().filter_map(|s| s.as_ref().err()).collect();
    ips.dedup();
    if ips.iter().any(|ip| real.contains(ip)) { return (State::Leak, ips, None); }
    let successes = samples.iter().filter(|s| s.is_ok()).count();
    // At least two answers: one could be a cached or lucky connection.
    if successes < 2 {
        return (State::Failed, ips, errors.first().map(|e| e.to_string()).or_else(|| Some("no answer".into())));
    }
    let mut unique = ips.clone(); unique.sort(); unique.dedup();
    if unique.len() > 1 { return (State::Unstable, unique, None); }
    let ip = unique[0];
    if !def.expect.iter().any(|net| net.contains(&ip)) { return (State::Mismatch, unique, None); }
    (State::Verified, unique, None)
}

/// Whether a wrong exit comes from the node's server having both an IPv4 and an IPv6
/// address and choosing between them: the samples showed both families, or every one was of
/// a family the allowed exits do not include while they do include the other. The node then
/// is right in one family; `exit-family=` (or allowing the other address) settles it.
pub fn dual_stack(def: &GuardDef, exit: &Exit) -> bool {
    if !matches!(exit.state, State::Mismatch | State::Unstable) || exit.ips.is_empty() { return false; }
    let (v4, v6) = (exit.ips.iter().any(IpAddr::is_ipv4), exit.ips.iter().any(IpAddr::is_ipv6));
    if v4 && v6 { return true; }
    let allows = |f: ExitFamily| def.expect.iter().any(|n| f.admits(&n.addr()));
    let (seen, other) = if v6 { (ExitFamily::V6, ExitFamily::V4) } else { (ExitFamily::V4, ExitFamily::V6) };
    exit.state == State::Mismatch && !allows(seen) && allows(other)
}

/// Reads an address from a probe answer: `ip=…` lines (Cloudflare trace), JSON `"ip"`, or the body itself.
pub fn parse_answer(body: &[u8]) -> Result<IpAddr> {
    let text = std::str::from_utf8(body).context("probe answer is not text")?;
    if let Some(line) = text.lines().find_map(|l| l.trim().strip_prefix("ip=")) { return line.trim().parse().context("bad ip= in probe answer"); }
    if let Ok(value) = serde_json::from_str::<serde_json::Value>(text) {
        if let Some(ip) = value["ip"].as_str() { return ip.parse().context("bad ip in probe answer"); }
    }
    text.trim().parse().map_err(|_| anyhow!("probe answer has no address"))
}

/// One rejected request, for the guard's card.
#[derive(Clone, Debug)]
pub struct Block {
    pub time_ms: u64,
    pub target: String,
    pub node: Option<String>,
    /// The node's exit as last checked, if any.
    pub ips: Vec<IpAddr>,
    pub reason: String,
    /// The app that made the request, to find where it came from.
    pub process: Option<String>,
    pub process_path: Option<String>,
    pub pid: Option<i32>,
    /// TCP, UDP, HTTP, HTTPS or QUIC.
    pub network: &'static str,
    /// The recent-request record of the refused connection (`/v1/requests` id), once logged.
    pub request: Option<u64>,
}

const RECENT_BLOCKS: usize = 40;

/// One guard's refusals since the core started. Shared, not copied, across a reload: a request
/// that waited for an exit check on the router being replaced finishes there and records its
/// refusal after the new router took over (VM round 14: 3 refusals, the core reported 1).
#[derive(Default)]
pub(crate) struct Tally {
    blocked: std::sync::atomic::AtomicU64,
    /// Requests held back only because the node's exit could not be verified (not checked yet,
    /// the check failed, or it expired), counted apart from `blocked`: an outage or a broken
    /// route produces thousands of these and they are not refusals of a wrong exit.
    held: std::sync::atomic::AtomicU64,
    /// The latest rejected requests, newest last.
    recent: Mutex<std::collections::VecDeque<Block>>,
}

/// (guard index, node name).
type NodeKey = (usize, String);

pub type ProbeFn = Arc<dyn Fn(String, String) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<IpAddr>> + Send>> + Send + Sync>;

/// Runtime state of the configured guards.
type AddressKey = (String, String, u8);
struct CachedAddress { ip: IpAddr, at: Instant, asleep: Duration, ttl: Duration }
impl CachedAddress {
    fn fresh(&self) -> bool { self.at.elapsed() + crate::netstate::asleep_so_far().saturating_sub(self.asleep) < self.ttl }
}

pub struct Guard {
    pub config: GuardConfig,
    /// Serializes network invalidation with publication of asynchronous probe results.
    network_epoch: Mutex<u64>,
    exits: Mutex<HashMap<(usize, String), Exit>>,
    address_cache: Mutex<HashMap<AddressKey, CachedAddress>>,
    datagrams: Mutex<HashMap<NodeKey, udp::DatagramExit>>,
    datagram_locks: Mutex<HashMap<NodeKey, Arc<tokio::sync::Mutex<()>>>>,
    pub(crate) https_cache: crate::dns::https::Cache,
    #[cfg(test)]
    pub(crate) https_probe: Option<crate::dns::https::Probe>,
    locks: Mutex<HashMap<NodeKey, Arc<tokio::sync::Mutex<()>>>>,
    real: Mutex<Option<(Vec<IpAddr>, Instant)>>,
    real_lock: tokio::sync::Mutex<()>,
    bundles: Mutex<HashMap<String, Option<String>>>,
    /// (program path, guard index) -> when that program last reached the guard's domains.
    visits: Mutex<HashMap<(String, usize), Instant>>,
    /// Code-signing Team ID per signed path (an app bundle or a tool).
    teams: Mutex<HashMap<String, Option<String>>>,
    /// Programs that reached a guarded domain without being named, by `Suspect::app_id`.
    suspects: Mutex<HashMap<String, Suspect>>,
    /// Bumped whenever a program becomes or stops being a suspect (see `Monitor::counted`).
    suspect_epoch: std::sync::atomic::AtomicU64,
    /// Suspects the person said are not the service's.
    dismissed: Mutex<std::collections::HashSet<String>>,
    /// Programs seen reaching a guard's domains, not suspects yet: first contact, how many.
    /// Contacts of a not-yet-suspect program with one guard (by guard name): repeated contact
    /// with that service is what makes it a suspect, not one contact each with several.
    contacts: Mutex<HashMap<(String, String), (Instant, u32)>>,
    /// When the app last sent the sockets it can see (the core cannot see them itself).
    fed: Mutex<Option<Instant>>,
    /// The core's own last look at this Mac's sockets: when, and how many programs it saw.
    own_view: Mutex<Option<(Instant, usize)>>,
    monitor: Mutex<Monitor>,
    /// The fake-IP range: a socket to it is Sluice's by construction.
    pub fake_range: Option<ipnet::IpNet>,
    /// Fake-range addresses other interfaces hold right now (another app's TUN on
    /// 198.18.0.1): a socket bound to one is not proof it goes through Sluice.
    tunnel_addresses_elsewhere: Mutex<std::collections::HashSet<IpAddr>>,
    /// Each guard's refusals (`Tally`), shared with the guards that replace this one on a reload.
    tallies: parking_lot::RwLock<Vec<Arc<Tally>>>,
    /// Nodes guarded traffic went through lately, kept checked in the background.
    used: Mutex<HashMap<NodeKey, Instant>>,
    /// Replaces the network probe in tests: (node, url) -> address.
    pub(crate) probe: Option<ProbeFn>,
    #[cfg(test)]
    pub(crate) datagram_probe: Option<udp::Probe>,
}

/// A refusal only because the exit could not be verified (`Router::guard_reason`), not because
/// it was wrong: the request waits for a check that the network or the node cannot complete.
pub fn held_for_check(reason: &str) -> bool {
    reason.ends_with(" is not checked yet") || reason.starts_with("could not check the exit of ")
        || (reason.starts_with("the check of ") && reason.ends_with(" expired"))
}

impl Guard {
    pub fn new(config: GuardConfig) -> Self {
        let tallies = parking_lot::RwLock::new(config.defs.iter().map(|_| Arc::new(Tally::default())).collect());
        Guard { config, network_epoch: Default::default(), exits: Default::default(), address_cache: Default::default(), datagrams: Default::default(), datagram_locks: Default::default(), https_cache: Default::default(), locks: Default::default(), real: Default::default(),
                real_lock: Default::default(), bundles: Default::default(), visits: Default::default(), teams: Default::default(), suspects: Default::default(), dismissed: Default::default(), contacts: Default::default(), suspect_epoch: Default::default(), fed: Default::default(), own_view: Default::default(), monitor: Default::default(), fake_range: None, tunnel_addresses_elsewhere: Default::default(), tallies, used: Default::default(),
                probe: None,
                #[cfg(test)] https_probe: None,
                #[cfg(test)] datagram_probe: None }
    }

    pub fn is_empty(&self) -> bool { self.config.defs.is_empty() }
    /// Whether a name read from a connection (TLS, QUIC or HTTP) concerns any guard: one of
    /// its domains or companion hosts. The tunnel then routes the connection by that name.
    pub fn names_guarded(&self, name: &str) -> bool {
        let name = name.trim_end_matches('.').to_ascii_lowercase();
        let under = |s: &String| name == *s || name.ends_with(&format!(".{s}"));
        self.config.defs.iter().any(|d| d.domains.iter().any(under) || d.companions.iter().any(under))
    }

    /// Whether matching needs to know which program made the connection.
    pub fn uses_apps(&self) -> bool { !self.config.defs.is_empty() }

    /// Whether a name is one of the guarded domains (or below one).
    pub fn domain_guard(&self, name: &str) -> Option<usize> {
        let name = name.trim_end_matches('.').to_ascii_lowercase();
        self.config.defs.iter().position(|d| d.domains.iter().any(|s| name == *s || name.ends_with(&format!(".{s}"))))
    }

    /// The guard for a connection to `target` from a process at `path`, if any.
    pub fn matches(&self, target: &Target, path: Option<&str>) -> Option<usize> {
        self.matches_full(target, path, None, Instant::now())
    }

    /// Like `matches`, also knowing the process: a script run by an interpreter (node, python…)
    /// matches `apps=` entries naming it (`npm:@google/gemini-cli`, `script:name`), since the
    /// interpreter alone says nothing about which tool it is.
    pub fn matches_process(&self, target: &Target, path: Option<&str>, pid: Option<i32>) -> Option<usize> {
        self.matches_full(target, path, pid, Instant::now())
    }

    #[cfg(test)]
    pub(crate) fn matches_at(&self, target: &Target, path: Option<&str>, now: Instant) -> Option<usize> {
        self.matches_full(target, path, None, now)
    }

    fn matches_full(&self, target: &Target, path: Option<&str>, pid: Option<i32>, now: Instant) -> Option<usize> {
        let identity = path.map(|p| self.identity(p, pid));
        if let Host::Domain(name) = &target.host {
            if let Some(index) = self.domain_guard(name) {
                if let (Some(path), Some(identity)) = (path, &identity) {
                    if self.visited(path, index, now) {
                        // Its companion connections from before the visit that did not go through
                        // the guard, whatever their exit: closed now, before this connection
                        // carries anything, so they reconnect through the guard and nothing of the
                        // service rides on them. Waiting for the audit (4 s) left Chrome's Gemini
                        // sign-in to be cut midway (2026-11-26).
                        let closed = self.close_unguarded_companions(path, index);
                        if closed > 0 { log::warn!("egress guard {}: closed {closed} earlier companion connection(s) of {path}", self.config.defs[index].name); }
                    }
                    if self.suspect(path, identity, index, now) {
                        // What it opened before it showed itself and still runs at the real
                        // address: closed, so it reconnects through the guard.
                        let closed = close_direct_of(path);
                        if closed > 0 { log::warn!("egress guard: closed {closed} direct connection(s) of {path}"); }
                    }
                }
                return Some(index);
            }
        }
        if let Host::Ip(ip) = &target.host {
            if let Some(index) = self.config.defs.iter().position(|d| d.ips.iter().any(|net| net.contains(ip))) { return Some(index); }
        }
        if let Some(identity) = &identity {
            if let Some(index) = self.app_match(identity, Some(target.port)) { return Some(index); }
            // A program caught using the service without being named: all of it, for a while.
            let key = identity_key(identity, path.unwrap_or_default());
            if let Some(suspect) = self.suspects.lock().get(&key) {
                if now.saturating_duration_since(suspect.last) < SUSPECT_WINDOW { return Some(suspect.index); }
            }
        }
        // A shared host is guarded only for the program that was just using the service.
        let (Host::Domain(name), Some(path)) = (&target.host, path) else { return None };
        let name = name.trim_end_matches('.').to_ascii_lowercase();
        let visits = self.visits.lock();
        self.config.defs.iter().enumerate().position(|(index, d)| {
            d.companions.iter().any(|s| name == *s || name.ends_with(&format!(".{s}")))
                && visits.get(&(path.to_string(), index)).is_some_and(|at| now.saturating_duration_since(*at) < COMPANION_WINDOW)
        })
    }

    /// The guard naming this program: by bundle, script, executable or signing team.
    fn app_match(&self, id: &Identity, port: Option<u16>) -> Option<usize> {
        let exe = format!("exe:{}", id.exe);
        self.config.defs.iter().position(|d| {
            (d.ports.is_empty() || port.is_none_or(|port| d.ports.contains(&port)))
                && (id.bundle.as_ref().is_some_and(|b| d.apps.contains(b))
                    || id.script.as_ref().is_some_and(|s| d.apps.contains(s))
                    || d.apps.contains(&exe)
                    || id.team.as_ref().is_some_and(|t| d.teams.contains(t)))
        })
    }

    fn identity(&self, path: &str, pid: Option<i32>) -> Identity {
        let exe = path.rsplit('/').next().unwrap_or(path).to_ascii_lowercase();
        let bundle = self.bundle_of(path);
        let script = pid.and_then(|pid| script_identity(path, pid));
        // Reading a signature costs a little: only when a guard names teams.
        let team = if self.config.defs.iter().any(|d| !d.teams.is_empty()) { self.team_of(path) } else { None };
        Identity { bundle, team, script, exe }
    }

    fn team_of(&self, path: &str) -> Option<String> {
        let signed = signed_path(path);
        if let Some(cached) = self.teams.lock().get(&signed) { return cached.clone(); }
        let found = team_identifier(&signed);
        let mut teams = self.teams.lock();
        if teams.len() > 512 { teams.clear(); }
        teams.insert(signed, found.clone());
        found
    }

    /// Notes a program that reached guard `index`'s domains without any guard naming it.
    /// Notes a program that reached guard `index`'s domains without any guard naming it; true
    /// when it starts being guarded (new, or back after its window lapsed).
    ///
    /// Kept to the programs that can be the service's yet carry no name a guard could know:
    /// unsigned or ad-hoc signed programs, and scripts run by an interpreter. A program signed
    /// with a developer Team ID other than the guard's is a third party's product that uses the
    /// service (an editor, a launcher), not the service's own; its connections to the service
    /// are guarded by their domains already.
    fn suspect(&self, path: &str, id: &Identity, index: usize, now: Instant) -> bool {
        if self.app_match(id, None).is_some() || never_suspect(path, id) { return false; }
        let key = identity_key(id, path);
        if self.dismissed.lock().contains(&key) { return false; }
        if let Some(known) = self.suspects.lock().get_mut(&key) {
            let lapsed = now.saturating_duration_since(known.last) >= SUSPECT_WINDOW;
            known.last = now; known.index = index;
            return lapsed;
        }
        let team = id.team.clone().or_else(|| self.team_of(path));
        if id.script.is_none() && team.is_some() { return false; }
        {
            let mut contacts = self.contacts.lock();
            if contacts.len() > 512 { contacts.retain(|_, (first, _)| now.saturating_duration_since(*first) < SUSPECT_WATCH); }
            let contact = (key.clone(), self.config.defs[index].name.clone());
            let entry = contacts.entry(contact.clone()).or_insert((now, 0));
            if now.saturating_duration_since(entry.0) >= SUSPECT_WATCH { *entry = (now, 0); }
            entry.1 += 1;
            if entry.1 < SUSPECT_CONTACTS || now.saturating_duration_since(entry.0) < SUSPECT_SPREAD { return false; }
            contacts.retain(|(program, _), _| program != &key);
        }
        log::warn!("egress guard: {} ({}) reached guard {} without being one of its apps; guarding it until it is confirmed",
                   id.exe, path, self.config.defs[index].name);
        let mut suspects = self.suspects.lock();
        if suspects.len() >= 64 { suspects.retain(|_, s| now.saturating_duration_since(s.last) < SUSPECT_WINDOW); }
        self.suspect_epoch.fetch_add(1, std::sync::atomic::Ordering::AcqRel);
        suspects.insert(key, Suspect {
            index, process: path.rsplit('/').next().unwrap_or(path).to_string(), path: path.to_string(),
            bundle: id.bundle.clone(), team, script: id.script.clone(),
            since_ms: std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64), last: now,
        });
        true
    }

    /// Judges every carried connection again, apart from the decision that let it through, and
    /// closes the ones that do not follow the guard. Returns what it closed.
    pub fn audit(&self, conns: &[Arc<crate::live::LiveConn>], direct: &dyn Fn(&str) -> bool, now: Instant) -> Vec<Violation> {
        let mut found = Vec::new();
        let mut checked = 0;
        for conn in conns {
            let m = &conn.meta;
            if conn.is_closed() || m.client.internal || m.outbound == "REJECT" { continue; }
            checked += 1;
            let carried = m.guard.as_deref().and_then(|name| self.config.defs.iter().position(|d| d.name == name));
            let expected = self.expected_guard(m, now);
            let Some(index) = carried.or(expected.map(|(i, _)| i)) else { continue };
            let bad_exit = |i: usize| self.exit(i, &m.outbound).is_some_and(|e| matches!(e.state, State::Mismatch | State::Unstable | State::Leak));
            let kind = if carried.is_none() { "unguarded" }
                else if direct(&m.outbound) { "direct" }
                else if matches!(m.network, "UDP" | "QUIC") && !self.datagram_allows(index, &m.outbound, &m.target) { "udp" }
                else if bad_exit(index) || expected.is_some_and(|(i, _)| i != index && bad_exit(i)) { "exit" }
                else { continue };
            conn.close();
            let why = expected.map_or("guard", |(_, why)| why);
            log::warn!("egress guard {} audit: closed {} via {} from {}: {kind} ({why})", self.config.defs[index].name, m.target, m.outbound,
                       m.client.path.as_deref().or(m.process.as_deref()).unwrap_or("unknown"));
            found.push(Violation { index, kind, why, target: m.target.clone(), process: m.process.clone(), path: m.client.path.clone(),
                                   outbound: m.outbound.clone(), time_ms: crate::live::now_ms() });
        }
        let mut monitor = self.monitor.lock();
        monitor.audited += checked;
        monitor.carried = checked as usize;
        monitor.violation_total += found.len() as u64;
        monitor.violations.extend(found.iter().cloned());
        let excess = monitor.violations.len().saturating_sub(40);
        monitor.violations.drain(..excess);
        found
    }

    /// The guard a carried connection belongs to, worked out on its own: the same facts as the
    /// routing decision (names, addresses, the program) but not the same code, so a mistake in
    /// one shows up in the other.
    fn expected_guard(&self, m: &crate::live::ConnMeta, now: Instant) -> Option<(usize, &'static str)> {
        let (host, port) = split_target(&m.target);
        // In the order `Router::guard_match` judges: the name the connection carries (when it
        // differs from the target), then the target itself.
        let carried = m.name.as_deref().filter(|name| !name.eq_ignore_ascii_case(&host));
        let found = carried.into_iter().chain([host.as_str()]).find_map(|subject| self.expected_for(subject, port, m, now));
        found
    }

    /// The guard for a connection to `subject` (a name or an address) on `port`, judged
    /// independently of `matches_full`.
    fn expected_for(&self, subject: &str, port: u16, m: &crate::live::ConnMeta, now: Instant) -> Option<(usize, &'static str)> {
        let subject = subject.trim_end_matches('.').to_ascii_lowercase();
        let ip = subject.parse::<IpAddr>().ok();
        let under = |name: &str, suffix: &str| { let s = suffix.trim_start_matches('.').to_ascii_lowercase(); name == s || name.ends_with(&format!(".{s}")) };
        match ip {
            None => if let Some(i) = self.config.defs.iter().position(|d| d.domains.iter().any(|s| under(&subject, s))) { return Some((i, "domain")); },
            Some(ip) => if let Some(i) = self.config.defs.iter().position(|d| d.ips.iter().any(|net| net.contains(&ip))) { return Some((i, "address")); },
        }
        let path = m.client.path.as_deref()?;
        let exe = format!("exe:{}", path.rsplit('/').next().unwrap_or(path).to_ascii_lowercase());
        let bundle = self.bundle_of(path);
        let script = m.client.pid.and_then(|pid| script_identity(path, pid));
        let team = if self.config.defs.iter().any(|d| !d.teams.is_empty()) { self.team_of(path) } else { None };
        for (i, d) in self.config.defs.iter().enumerate() {
            if !d.ports.is_empty() && !d.ports.contains(&port) { continue; }
            let named = d.apps.iter().any(|a| Some(a) == bundle.as_ref() || Some(a) == script.as_ref() || *a == exe)
                || team.as_ref().is_some_and(|t| d.teams.contains(t));
            if named { return Some((i, "app")); }
        }
        let key = bundle.clone().or_else(|| script.clone()).unwrap_or_else(|| path.to_string());
        if let Some(s) = self.suspects.lock().get(&key) {
            if now.saturating_duration_since(s.last) < SUSPECT_WINDOW { return Some((s.index, "suspect")); }
        }
        if ip.is_some() { return None; }
        let visits = self.visits.lock();
        for (i, d) in self.config.defs.iter().enumerate() {
            let recent = visits.get(&(path.to_string(), i)).is_some_and(|at| now.saturating_duration_since(*at) < COMPANION_WINDOW);
            if recent && d.companions.iter().any(|s| under(&subject, s)) { return Some((i, "companion")); }
        }
        None
    }

    /// One sweep of every connected socket on this Mac. `carried` holds the local ports
    /// (TCP or UDP) of the connections Sluice carries; `paths` names a process.
    pub fn sweep(&self, flows: &[crate::process::Flow], carried: &std::collections::HashSet<(bool, u16)>, own_pid: i32,
                 sees_all: bool, paths: &dyn Fn(i32) -> Option<String>, now: Instant) -> Vec<Bypass> {
        let mut monitor = self.monitor.lock();
        monitor.sweeps += 1;
        monitor.sees_all = sees_all;
        monitor.processes = flows.iter().map(|f| f.pid).collect::<std::collections::HashSet<_>>().len();
        let live: std::collections::HashSet<_> = flows.iter().copied().collect();
        monitor.pending.retain(|f, _| live.contains(f));
        monitor.counted.retain(|f, _| live.contains(f));
        let now_ms = crate::live::now_ms();
        let elsewhere = self.tunnel_addresses_elsewhere.lock().clone();
        let mut found = Vec::new();
        for flow in flows {
            // A socket bound to the tunnel's address can only leave through Sluice: one this
            // core does not carry was opened through a core before a restart and is dead.
            // Not when another interface holds the same address (another app's TUN on
            // 198.18.0.1): then only what Sluice carries is Sluice's.
            let ours = in_tunnel(flow.local.ip(), self.fake_range) && !elsewhere.contains(&crate::process::canonical(flow.local.ip()));
            if flow.pid == own_pid || !leaves_for_internet(flow.remote.ip(), self.fake_range)
                || ours || carried.contains(&(flow.udp, flow.local.port())) {
                monitor.pending.remove(flow);
                continue;
            }
            let first = *monitor.pending.entry(*flow).or_insert(now);
            if now.saturating_duration_since(first) < BYPASS_GRACE { continue; }
            // Judged before and nothing could have changed the verdict: no need to look up the
            // program again (its identity can cost a sysctl and a path resolution per socket).
            let epoch = self.suspect_epoch.load(std::sync::atomic::Ordering::Acquire);
            if monitor.counted.get(flow).is_some_and(|(index, at)| index.is_some() || *at == epoch) { continue; }
            let path = paths(flow.pid);
            // Sluice's own app and helpers reach the internet for themselves.
            if path.as_deref().is_some_and(|p| p.contains("/Sluice.app/") || p.contains("/SluiceHelper")) { continue; }
            let index = self.leak_guard(flow, path.as_deref(), now);
            if monitor.counted.insert(*flow, (index, epoch)).map(|(before, _)| before) == Some(index) { continue; }
            let process = path.as_deref().map_or_else(|| format!("pid {}", flow.pid), |p| p.rsplit('/').next().unwrap_or(p).to_string());
            let bypass = Bypass { index, process, path: path.clone(), pid: flow.pid, remote: flow.remote, udp: flow.udp, first_ms: now_ms, last_ms: now_ms, count: 1 };
            match index {
                Some(index) => {
                    log::warn!("egress guard {}: {} (pid {}) reached {} {} without passing through Sluice",
                               self.config.defs[index].name, bypass.process, flow.pid, if flow.udp { "udp" } else { "tcp" }, flow.remote);
                    if let Some(known) = monitor.leaks.iter_mut().find(|b| b.index == Some(index) && b.path == path && b.remote.ip() == flow.remote.ip()) {
                        known.last_ms = now_ms; known.count += 1;
                    } else {
                        monitor.leaks.push(bypass.clone());
                        if monitor.leaks.len() > 40 { monitor.leaks.remove(0); }
                    }
                    found.push(bypass);
                }
                None => {
                    let key = path.clone().unwrap_or_else(|| bypass.process.clone());
                    let entry = monitor.others.entry(key).or_insert(bypass);
                    entry.last_ms = now_ms; entry.remote = flow.remote;
                    if entry.first_ms != now_ms { entry.count += 1; }
                    if monitor.others.len() > 200 {
                        if let Some(oldest) = monitor.others.iter().min_by_key(|(_, b)| b.last_ms).map(|(k, _)| k.clone()) { monitor.others.remove(&oldest); }
                    }
                }
            }
        }
        found
    }

    /// The sockets the app sees, swept like the core's own (`POST /v1/guard/flows`): `{"flows":
    /// [{"udp":false,"local":"ip:port","remote":"ip:port","pid":1,"path":"/…"}]}`.
    pub fn sweep_fed(&self, body: &str, now: Instant) -> anyhow::Result<Vec<Bypass>> {
        #[derive(serde::Deserialize)]
        struct Fed { udp: bool, local: SocketAddr, remote: SocketAddr, pid: i32, path: Option<String> }
        #[derive(serde::Deserialize)]
        struct Body { flows: Vec<Fed> }
        let body: Body = serde_json::from_str(body)?;
        // The core sees for itself: the app's list is not needed, and would hide its own view.
        if self.sees_for_itself(now) { return Ok(Vec::new()); }
        let paths: HashMap<i32, String> = body.flows.iter().filter_map(|f| Some((f.pid, f.path.clone()?))).collect();
        let flows: Vec<crate::process::Flow> = body.flows.iter()
            .map(|f| {
                // `::ffff:a.b.c.d` is an IPv4 peer, judged as one (the core's own sweep does the same).
                let plain = |a: SocketAddr| SocketAddr::new(crate::process::canonical(a.ip()), a.port());
                crate::process::Flow { udp: f.udp, local: plain(f.local), remote: plain(f.remote), pid: f.pid }
            }).collect();
        *self.fed.lock() = Some(now);
        Ok(self.sweep(&flows, &crate::live::carried_ports(), std::process::id() as i32, false, &|pid| paths.get(&pid).cloned(), now))
    }

    /// What `sysnet::tunnel_addresses_held_elsewhere` found before this sweep.
    pub fn note_tunnel_addresses_elsewhere(&self, addresses: std::collections::HashSet<IpAddr>) {
        *self.tunnel_addresses_elsewhere.lock() = addresses;
    }

    /// Notes the core's own look at the sockets (how many programs it could see).
    pub fn note_own_view(&self, processes: usize, now: Instant) {
        *self.own_view.lock() = Some((now, processes));
    }

    /// The core's own sweep saw other programs just now.
    pub fn sees_for_itself(&self, now: Instant) -> bool {
        self.own_view.lock().is_some_and(|(at, n)| n > 1 && now.saturating_duration_since(at) < Duration::from_secs(15))
    }

    /// The app sent its sockets within the last few sweeps.
    pub fn fed_recently(&self, now: Instant) -> bool {
        self.fed.lock().is_some_and(|at| now.saturating_duration_since(at) < Duration::from_secs(15))
    }

    /// The guard a bypassing socket leaks for: its address is a guard's, or its program is
    /// one a guard names or suspects.
    fn leak_guard(&self, flow: &crate::process::Flow, path: Option<&str>, now: Instant) -> Option<usize> {
        let ip = flow.remote.ip();
        if let Some(index) = self.config.defs.iter().position(|d| d.ips.iter().any(|net| net.contains(&ip))) { return Some(index); }
        let path = path?;
        let id = self.identity(path, Some(flow.pid));
        if let Some(index) = self.app_match(&id, Some(flow.remote.port())) { return Some(index); }
        let suspects = self.suspects.lock();
        suspects.get(&identity_key(&id, path)).filter(|s| now.saturating_duration_since(s.last) < SUSPECT_WINDOW).map(|s| s.index)
    }

    fn monitor_json(&self) -> String {
        use crate::live::json_str;
        let monitor = self.monitor.lock();
        let item = |b: &Bypass| format!(
            "{{\"guard\":{},\"process\":{},\"path\":{},\"pid\":{},\"remote\":{},\"network\":\"{}\",\"first_ms\":{},\"last_ms\":{},\"count\":{}}}",
            b.index.map_or("null".into(), |i| json_str(&self.config.defs[i].name)), json_str(&b.process),
            b.path.as_deref().map_or("null".into(), json_str), b.pid, json_str(&b.remote.to_string()),
            if b.udp { "udp" } else { "tcp" }, b.first_ms, b.last_ms, b.count);
        let mut others: Vec<&Bypass> = monitor.others.values().collect();
        others.sort_by_key(|b| std::cmp::Reverse(b.last_ms));
        let violations: Vec<String> = monitor.violations.iter().map(|v| format!(
            "{{\"guard\":{},\"kind\":\"{}\",\"why\":\"{}\",\"target\":{},\"process\":{},\"path\":{},\"outbound\":{},\"time_ms\":{}}}",
            json_str(&self.config.defs[v.index].name), v.kind, v.why, json_str(&v.target), v.process.as_deref().map_or("null".into(), json_str),
            v.path.as_deref().map_or("null".into(), json_str), json_str(&v.outbound), v.time_ms)).collect();
        format!("{{\"audited\":{},\"carried\":{},\"violation_total\":{},\"violations\":[{}],\"sweeps\":{},\"sees_all\":{},\"processes\":{},\"own_processes\":{},\"fed\":{},\"leaks\":[{}],\"others\":[{}]}}",
                monitor.audited, monitor.carried, monitor.violation_total, violations.join(","), monitor.sweeps, monitor.sees_all, monitor.processes,
                self.own_view.lock().map_or(0, |(_, n)| n), self.fed_recently(Instant::now()),
                monitor.leaks.iter().map(item).collect::<Vec<_>>().join(","), others.iter().take(30).map(|b| item(b)).collect::<Vec<_>>().join(","))
    }

    /// Stops treating a program as the service's (the person said it is not).
    pub fn dismiss_suspect(&self, key: &str) -> bool {
        self.dismissed.lock().insert(key.to_string());
        self.suspect_epoch.fetch_add(1, std::sync::atomic::Ordering::AcqRel);
        self.suspects.lock().remove(key).is_some()
    }

    /// A suspect some guard now names (it was added to the guard): no longer a suspect.
    fn named(&self, s: &Suspect) -> bool {
        let ids = [Some(s.app_id()), s.bundle.clone(), s.script.clone()];
        self.config.defs.iter().any(|d| ids.iter().flatten().any(|id| d.apps.contains(id)) || s.team.as_ref().is_some_and(|t| d.teams.contains(t)))
    }

    pub fn suspects(&self) -> Vec<(String, Suspect)> {
        let mut out: Vec<_> = self.suspects.lock().iter().filter(|(_, s)| !self.named(s)).map(|(k, s)| (k.clone(), s.clone())).collect();
        out.sort_by_key(|(_, s)| s.since_ms);
        out
    }

    /// Records a visit; true when it starts a new companion window (none was running).
    fn visited(&self, path: &str, index: usize, now: Instant) -> bool {
        if self.config.defs[index].companions.is_empty() { return false; }
        let mut visits = self.visits.lock();
        if visits.len() > 1024 { visits.retain(|_, at| now.saturating_duration_since(*at) < COMPANION_WINDOW); }
        visits.insert((path.to_string(), index), now).is_none_or(|at| now.saturating_duration_since(at) >= COMPANION_WINDOW)
    }

    /// Closes `path`'s open connections to guard `index`'s companion hosts that did not go
    /// through the guard, so they reconnect through it.
    fn close_unguarded_companions(&self, path: &str, index: usize) -> usize {
        let mut closed = 0;
        for conn in crate::live::active() {
            let m = &conn.meta;
            if m.client.path.as_deref() != Some(path) || conn.is_closed() || !self.unguarded_companion_of(m, index) { continue; }
            conn.close();
            closed += 1;
        }
        closed
    }

    /// A connection to guard `index`'s companion hosts that did not go through the guard.
    fn unguarded_companion_of(&self, m: &crate::live::ConnMeta, index: usize) -> bool {
        if m.client.internal || m.guard.is_some() || m.outbound == "REJECT" { return false; }
        let under = |name: &str, suffix: &str| { let name = name.trim_end_matches('.').to_ascii_lowercase(); name == *suffix || name.ends_with(&format!(".{suffix}")) };
        let names = [Some(split_target(&m.target).0), m.name.clone()];
        names.iter().flatten().any(|n| self.config.defs[index].companions.iter().any(|s| under(n, s)))
    }

    /// A just-listed connection to companion hosts made outside the guard although its program
    /// has reached the service within the window: routed before the visit, listed after the
    /// visit's sweep. The guard to close it for.
    pub fn missed_companion(&self, m: &crate::live::ConnMeta, now: Instant) -> Option<usize> {
        let path = m.client.path.as_deref()?;
        let visits = self.visits.lock();
        (0..self.config.defs.len()).find(|&index| {
            visits.get(&(path.to_string(), index)).is_some_and(|at| now.saturating_duration_since(*at) < COMPANION_WINDOW)
                && self.unguarded_companion_of(m, index)
        })
    }

    fn bundle_of(&self, path: &str) -> Option<String> {
        if let Some(cached) = self.bundles.lock().get(path) { return cached.clone(); }
        let found = bundle_identifier(path);
        let mut bundles = self.bundles.lock();
        if bundles.len() > 512 { bundles.clear(); }
        bundles.insert(path.to_string(), found.clone());
        found
    }

    pub fn exit(&self, index: usize, node: &str) -> Option<Exit> {
        self.exits.lock().get(&(index, node.to_string())).cloned()
    }

    #[cfg(test)]
    pub(crate) fn record_exit_for_test(&self, index: usize, node: &str, state: State) {
        self.exits.lock().insert((index, node.to_string()),
            Exit { state, ips: Vec::new(), error: None, checked: Instant::now(), asleep: crate::netstate::asleep_so_far(), checked_ms: crate::live::now_ms() });
    }

    #[cfg(test)]
    pub(crate) fn record_exit_ips_for_test(&self, index: usize, node: &str, ips: &[&str]) {
        self.exits.lock().insert((index, node.to_string()), Exit {
            state: State::Verified, ips: ips.iter().map(|ip| ip.parse().unwrap()).collect(), error: None,
            checked: Instant::now(), asleep: crate::netstate::asleep_so_far(), checked_ms: crate::live::now_ms() });
    }

    /// Verified and still within the recheck interval.
    pub fn allows(&self, index: usize, node: &str) -> bool {
        self.exit(index, node).is_some_and(|e| e.state == State::Verified && e.age() < self.config.recheck)
    }

    /// Verified, but past half the interval: worth checking again in the background.
    pub fn wants_refresh(&self, index: usize, node: &str) -> bool {
        self.exit(index, node).is_some_and(|e| e.state == State::Verified && e.age() >= self.config.recheck / 2)
    }

    /// A connection through `node` failed: check it again soon, still trusting it meanwhile.
    pub fn mark_stale(&self, index: usize, node: &str) {
        // The checked instant also identifies in-flight UDP permits.
        let _generation = self.network_generation();
        if let Some(e) = self.exits.lock().get_mut(&(index, node.to_string())) {
            if let Some(earlier) = Instant::now().checked_sub(self.config.recheck / 2) { e.checked = e.checked.min(earlier); }
        }
    }

    pub fn note_use(&self, index: usize, node: &str) {
        let mut used = self.used.lock();
        used.insert((index, node.to_string()), Instant::now());
        used.retain(|_, at| at.elapsed() < Duration::from_secs(1800));
    }

    /// Nodes of guard `index` used in the last ten minutes.
    pub fn recently_used(&self, index: usize) -> Vec<String> {
        self.used.lock().iter().filter(|((i, _), at)| *i == index && at.elapsed() < Duration::from_secs(600))
            .map(|((_, node), _)| node.clone()).collect()
    }

    fn tally(&self, index: usize) -> Option<Arc<Tally>> { self.tallies.read().get(index).cloned() }

    pub fn count_block(&self, index: usize) {
        if let Some(t) = self.tally(index) { t.blocked.fetch_add(1, std::sync::atomic::Ordering::Relaxed); }
    }

    /// Counts a rejection, exactly once, in `blocked` or `held`, and keeps it among the latest
    /// for this guard.
    pub fn record_block(&self, index: usize, target: &Target, node: Option<&str>, reason: &str, owner: Option<&crate::process::Owner>, network: &'static str) {
        let Some(tally) = self.tally(index) else { return };
        let counter = if held_for_check(reason) { &tally.held } else { &tally.blocked };
        counter.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let ips = node.and_then(|n| self.exit(index, n)).map(|e| e.ips).unwrap_or_default();
        let mut queue = tally.recent.lock();
        // Refusals and requests held for an exit check each keep their own latest
        // RECENT_BLOCKS: an outage holds thousands of requests, and they must not push the
        // real refusals out (the card would show a count with no rows behind it).
        let held = held_for_check(reason);
        if queue.iter().filter(|b| held_for_check(&b.reason) == held).count() >= RECENT_BLOCKS {
            if let Some(oldest) = queue.iter().position(|b| held_for_check(&b.reason) == held) { queue.remove(oldest); }
        }
        queue.push_back(Block { time_ms: crate::live::now_ms(), target: target.to_string(), node: node.map(String::from), ips, reason: reason.to_string(),
                                process: owner.map(|o| o.name.clone()), process_path: owner.and_then(|o| o.path.clone()),
                                pid: owner.map(|o| o.pid).filter(|p| *p > 0), network, request: None });
    }

    /// Ties the newest unlinked block for `target` to the request record it was logged as.
    pub fn link_block(&self, index: usize, target: &str, request: u64) {
        let Some(tally) = self.tally(index) else { return };
        let mut queue = tally.recent.lock();
        if let Some(block) = queue.iter_mut().rev().find(|b| b.request.is_none() && b.target == target) { block.request = Some(request); }
    }

    /// Forgets every result, after a network change: exits and the real address may differ now.
    pub fn invalidate_all(&self) {
        let mut epoch = self.network_epoch.lock();
        *epoch = epoch.wrapping_add(1);
        self.invalidate_exits(&|_|true);
        *self.real.lock() = None;
    }

    /// Relay names are stable while their selected hops can change. Invalidate only
    /// those measurements, preserving concrete nodes whose endpoints did not change.
    pub(crate) fn invalidate_nodes(&self, affected: &dyn Fn(&str)->bool) {
        let mut epoch = self.network_epoch.lock();
        *epoch = epoch.wrapping_add(1);
        self.invalidate_exits(affected);
    }

    fn invalidate_exits(&self, affected: &dyn Fn(&str)->bool) {
        let mut exits = self.exits.lock();
        let removed = exits.keys().filter(|(_,node)|affected(node)).cloned().collect::<Vec<_>>();
        exits.retain(|(_,node),_|!affected(node));
        drop(exits);
        self.datagrams.lock().retain(|(_,node),_|!affected(node));
        self.address_cache.lock().retain(|(node,_,_),_|!affected(node));
        self.https_cache.clear();
        for (index,node) in removed { self.close_guarded(index,&node); }
    }

    /// Keeps results of nodes whose definition did not change across a reload.
    pub fn inherit(&self, old: &Guard, unchanged: &dyn Fn(&str) -> bool) {
        let _network = old.network_generation();
        let old_exits = old.exits.lock();
        let mut exits = self.exits.lock();
        for ((index, node), exit) in old_exits.iter() {
            let Some(def) = old.config.defs.get(*index) else { continue };
            let Some(new_index) = self.config.defs.iter().position(|d| d == def) else { continue };
            if unchanged(node) { exits.insert((new_index, node.clone()), exit.clone()); }
        }
        *self.real.lock() = old.real.lock().clone();
        drop(exits);
        drop(old_exits);
        // Keep UDP continuity on harmless reloads, but only with the identical guard,
        // node identity, fresh TCP exit and independent UDP measurement.
        let old_datagrams = old.datagrams.lock();
        let mut datagrams = self.datagrams.lock();
        for ((index,node),exit) in old_datagrams.iter() {
            let Some(def) = old.config.defs.get(*index) else { continue; };
            let Some(next) = self.config.defs.iter().position(|d| d == def) else { continue; };
            if unchanged(node) && old.datagram_is_fresh(exit) && self.allows(next,node)
                && self.exit(next,node).is_some_and(|tcp| tcp.ips == exit.tcp_ips) {
                datagrams.insert((next,node.clone()),exit.clone());
            }
        }
        drop(datagrams); drop(old_datagrams);
        // What was learned about programs carries over too, by guard name: suspects, dismissals,
        // recent visits (companions), signatures, and the sweep's findings.
        let by_name = |index: usize| old.config.defs.get(index).and_then(|d| self.config.defs.iter().position(|n| n.name == d.name));
        let mut suspects = self.suspects.lock();
        for (key, suspect) in old.suspects.lock().iter() {
            let Some(index) = by_name(suspect.index) else { continue };
            let carried = Suspect { index, ..suspect.clone() };
            // One the new configuration names was confirmed: it is the service's now, not a suspect.
            if !self.named(&carried) { suspects.insert(key.clone(), carried); }
        }
        self.dismissed.lock().extend(old.dismissed.lock().iter().cloned());
        self.contacts.lock().extend(old.contacts.lock().iter().map(|(k, v)| (k.clone(), *v)));
        let mut visits = self.visits.lock();
        for ((path, index), at) in old.visits.lock().iter() {
            if let Some(index) = by_name(*index) { visits.insert((path.clone(), index), *at); }
        }
        self.teams.lock().extend(old.teams.lock().iter().map(|(k, v)| (k.clone(), v.clone())));
        // The refusal counts and the latest refusals are "since the core started", not since the
        // last reload (VM round 13), and shared rather than copied (VM round 14): a request still
        // deciding on the old router records into the same tally the new one reports.
        {
            let old_tallies = old.tallies.read();
            let mut tallies = self.tallies.write();
            for (old_index, tally) in old_tallies.iter().enumerate() {
                if let Some(index) = by_name(old_index) { tallies[index] = tally.clone(); }
            }
        }
        let old_monitor = old.monitor.lock();
        let mut monitor = self.monitor.lock();
        monitor.audited = old_monitor.audited;
        monitor.violation_total = old_monitor.violation_total;
        monitor.sweeps = old_monitor.sweeps;
        // What the last sweep could see stands until the next one: reset, the app read “cannot
        // see other programs” after every reload (VM round 14).
        monitor.sees_all = old_monitor.sees_all;
        monitor.processes = old_monitor.processes;
        monitor.carried = old_monitor.carried;
        *self.fed.lock() = *old.fed.lock();
        *self.own_view.lock() = *old.own_view.lock();
        // Judged again once against this configuration's suspects.
        monitor.counted = old_monitor.counted.iter().map(|(flow, (index, _))| (*flow, (index.and_then(by_name), u64::MAX))).collect();
        monitor.pending = old_monitor.pending.clone();
        monitor.others = old_monitor.others.clone();
        monitor.violations = old_monitor.violations.iter().filter_map(|v| Some(Violation { index: by_name(v.index)?, ..v.clone() })).collect();
        monitor.leaks = old_monitor.leaks.iter().filter_map(|b| match b.index {
            Some(index) => Some(Bypass { index: Some(by_name(index)?), ..b.clone() }),
            None => Some(b.clone()),
        }).collect();
    }

    fn lock_for(&self, index: usize, node: &str) -> Arc<tokio::sync::Mutex<()>> {
        self.locks.lock().entry((index, node.to_string())).or_default().clone()
    }

    fn record(&self, index: usize, node: &str, exit: Exit, epoch: u64) {
        let current = self.network_epoch.lock();
        if *current != epoch { return; }
        // A check that could not measure (probe timed out, TLS reset) says nothing about the
        // exit. While the last verified result is still valid it stands: no connection is closed
        // and no request refused for a moment's packet loss; the background loop keeps checking
        // (it starts at half the interval) and only a wrong exit, or no success before the
        // result expires, revokes it.
        if exit.state == State::Failed {
            let exits = self.exits.lock();
            if let Some(was) = exits.get(&(index, node.to_string())).filter(|w| w.state == State::Verified && w.age() < self.config.recheck) {
                let age = was.age().as_secs();
                drop(exits);
                log::info!("egress guard {}: could not check {node} ({}); its exit verified {age}s ago still stands",
                           self.config.defs[index].name, exit.error.as_deref().unwrap_or(""));
                return;
            }
            drop(exits);
        }
        let was = self.exits.lock().insert((index, node.to_string()), exit.clone());
        let def = &self.config.defs[index];
        let ips: Vec<String> = exit.ips.iter().map(ToString::to_string).collect();
        let changed = was.as_ref().map(|w| (w.state, w.ips.clone())) != Some((exit.state, exit.ips.clone()));
        if changed {
            match exit.state {
                State::Verified => log::info!("egress guard {}: {node} exit {} verified", def.name, ips.join(", ")),
                State::Failed => log::warn!("egress guard {}: could not check {node}: {}", def.name, exit.error.as_deref().unwrap_or("")),
                state => log::warn!("egress guard {}: {node} exit {} is {}; its requests are rejected", def.name, ips.join(", "), state.name()),
            }
            crate::live::publish("guard", &format!("{{\"guard\":{},\"node\":{},\"state\":\"{}\"}}",
                crate::live::json_str(&def.name), crate::live::json_str(node), exit.state.name()));
        }
        if exit.state != State::Verified && was.is_some_and(|w| w.state == State::Verified) { self.close_guarded(index, node); }
    }

    /// Closes open connections that this guard sent through `node`.
    fn close_guarded(&self, index: usize, node: &str) {
        let name = &self.config.defs[index].name;
        let rule = rule_name(name);
        let mut closed = 0;
        for c in crate::live::active() {
            // Watch mode keeps the rule that chose the path, so the guard is told by its own field.
            let ours = c.meta.guard.as_deref() == Some(name.as_str()) || c.meta.rule == rule;
            if ours && c.meta.outbound == node && crate::live::close(c.id) { closed += 1; }
        }
        if closed > 0 { log::warn!("egress guard {}: closed {closed} connection(s) through {node}", self.config.defs[index].name); }
    }

    /// Checks `node` for guard `index` unless a fresh result exists (or another task is checking it).
    pub async fn verify(&self, router: &crate::router::Router, index: usize, node: &str) { self.check(router, index, node, false).await }

    /// Checks `node` again now, whatever the last result.
    pub async fn recheck_now(&self, router: &crate::router::Router, index: usize, node: &str) {
        self.check(router, index, node, true).await
    }

    /// Finds this machine's own address again on the next check.
    pub fn forget_real(&self) { *self.real.lock() = None; }

    async fn check(&self, router: &crate::router::Router, index: usize, node: &str, force: bool) {
        let lock = self.lock_for(index, node);
        let _held = lock.lock().await;
        if !force && self.allows(index, node) && !self.wants_refresh(index, node) { return; }
        let epoch = *self.network_epoch.lock();
        let def = self.config.defs[index].clone();
        // The probes (each its own connection) and the look-up of this machine's own address
        // run at once: a check takes about one probe, so a guarded request that waits for it
        // (`WAIT`) is rarely refused after a restart or a network change.
        let probe = || async {
            tokio::time::timeout(PROBE_TIMEOUT, self.sample(router, node, &def.probe, def.family)).await
                .map_err(|_| "probe timed out".to_string()).and_then(|r| r.map_err(|e| crate::diag::redact(&format!("{e:#}"))))
        };
        let network = crate::netstate::Attempt::begin();
        let (real, samples) = tokio::join!(self.real_addresses(router), futures_util::future::join_all((0..SAMPLES).map(|_| probe())));
        let (state, ips, error) = judge(&def, &samples, &real);
        // A check the network kept from measuring is no result: the exit stays as it was
        // (its requests keep waiting when it was not verified) and is checked again once
        // the network works, instead of turning into "could not check".
        if state == State::Failed && network.disrupted() {
            log::info!("egress guard {}: {node} not checked, waiting for the network ({})", def.name, error.as_deref().unwrap_or(""));
            return;
        }
        self.record(index, node, Exit { state, ips, error, checked: Instant::now(), asleep: crate::netstate::asleep_so_far(), checked_ms: crate::live::now_ms() }, epoch);
    }

    /// One node's exit as a general IP service sees it, for filling in allowed exits.
    pub async fn measure(&self, router: &crate::router::Router, node: &str) -> Result<IpAddr> {
        tokio::time::timeout(PROBE_TIMEOUT, self.sample(router, node, DEFAULT_PROBE, ExitFamily::Any)).await.map_err(|_| anyhow!("timed out"))?
    }

    /// One node's exits, all three ways at once: as a service reachable over both families
    /// sees it when the node picks (`actual`, what a guard without `exit-family` gets), and
    /// over IPv4 and IPv6 alone. A node whose server has both shows two different addresses.
    pub async fn measure_families(&self, router: &crate::router::Router, node: &str, probe: &str) -> Measured {
        let timed = |url: &'static str, f: ExitFamily| async move {
            tokio::time::timeout(PROBE_TIMEOUT, self.sample(router, node, url, f)).await.map_err(|_| anyhow!("timed out")).and_then(|r| r)
        };
        let actual = async { tokio::time::timeout(PROBE_TIMEOUT, self.sample(router, node, probe, ExitFamily::Any)).await.map_err(|_| anyhow!("timed out")).and_then(|r| r) };
        // Each family on its own through a service that has both records.
        let (actual, v4, v6) = tokio::join!(actual, timed(DUAL_STACK_PROBE, ExitFamily::V4), timed(DUAL_STACK_PROBE, ExitFamily::V6));
        let keep = |r: Result<IpAddr>, f: ExitFamily| r.map_err(|e| crate::diag::redact(&format!("{e:#}"))).and_then(|ip|
            if f.admits(&ip) { Ok(ip) } else { Err(format!("answered with {ip}")) });
        Measured { actual: keep(actual, ExitFamily::Any), v4: keep(v4, ExitFamily::V4), v6: keep(v6, ExitFamily::V6) }
    }

    async fn sample(&self, router: &crate::router::Router, node: &str, url: &str, family: ExitFamily) -> Result<IpAddr> {
        if let Some(probe) = &self.probe {
            // Tests answer by URL; a family is told by a fragment they can read.
            let url = if family == ExitFamily::Any { url.to_string() } else { format!("{url}#{}", family.name()) };
            return probe(node.to_string(), url).await;
        }
        let uri: http::Uri = url.parse()?;
        let host = uri.host().ok_or_else(|| anyhow!("probe URL has no host"))?;
        let path = uri.path_and_query().map_or("/", |p| p.as_str());
        let port = uri.port_u16().unwrap_or(443);
        let body = if family == ExitFamily::Any || host.parse::<IpAddr>().is_ok() {
            crate::ip_info::fetch_via(router, node, host, port, path).await?
        } else {
            // The way a guarded connection goes with `exit-family`: the address, not the name.
            let fetch = async {
                let ip = resolve_through(router, node, host, family).await.with_context(|| format!("resolving {host} through {node}"))?;
                crate::ip_info::fetch_at(router, node, &Target { host: Host::Ip(ip), port }, host, path).await
            };
            if family == ExitFamily::V6 { crate::router::REMOTE_V6.scope(true, fetch).await? } else { fetch.await? }
        };
        parse_answer(&body)
    }

    /// This machine's own public addresses, found over DIRECT and kept until the network changes.
    pub async fn real_addresses(&self, router: &crate::router::Router) -> Vec<IpAddr> {
        if let Some((ips, at)) = self.real.lock().clone() {
            if at.elapsed() < Duration::from_secs(600) { return ips; }
        }
        let _held = self.real_lock.lock().await;
        let epoch = *self.network_epoch.lock();
        if let Some((ips, at)) = self.real.lock().clone() {
            if at.elapsed() < Duration::from_secs(600) { return ips; }
        }
        let mut ips = Vec::new();
        if self.probe.is_some() {
            for url in ["https://api.ipify.org/?format=json", "https://api6.ipify.org/?format=json"] {
                if let Ok(Ok(ip)) = tokio::time::timeout(PROBE_TIMEOUT, self.sample(router, "DIRECT", url, ExitFamily::Any)).await { if !ips.contains(&ip) { ips.push(ip); } }
            }
        } else {
            // Two services per family, both families at once: one blocked service never hides it.
            let (v4, v6) = tokio::join!(crate::ip_info::detect_ip(router, "DIRECT", 4), crate::ip_info::detect_ip(router, "DIRECT", 6));
            ips.extend([v4, v6].into_iter().filter_map(|r| r.ok().map(|(ip, _)| ip)));
        }
        // Not knowing the real address only drops the extra leak test; ranges still apply.
        let current = self.network_epoch.lock();
        if *current == epoch && !ips.is_empty() { *self.real.lock() = Some((ips.clone(), Instant::now())); }
        ips
    }

    pub fn known_real(&self) -> Vec<IpAddr> { self.real.lock().as_ref().map(|r| r.0.clone()).unwrap_or_default() }

    pub fn status_json(&self, nodes: &dyn Fn(&str) -> Vec<String>) -> String {
        use crate::live::json_str;
        let exits = self.exits.lock();
        let locks = self.locks.lock();
        let guards: Vec<String> = self.config.defs.iter().enumerate().map(|(index, d)| {
            let sources: Vec<&String> = if d.route { d.nodes.iter().collect() } else { (!d.policy.is_empty()).then_some(&d.policy).into_iter().collect() };
            let mut shown: Vec<String> = Vec::new();
            for source in sources { for node in nodes(source) { if !shown.contains(&node) { shown.push(node); } } }
            let mut seen: Vec<String> = exits.keys().filter(|(i, _)| *i == index).map(|(_, n)| n.clone()).collect();
            seen.sort();
            for node in seen { if !shown.contains(&node) { shown.push(node); } }
            for (i, node) in locks.keys() {
                if *i == index && !shown.contains(node) { shown.push(node.clone()); }
            }
            let node_items: Vec<String> = shown.iter().map(|node| {
                let exit = exits.get(&(index, node.clone()));
                let fresh = exit.is_some_and(|e| e.state == State::Verified && e.age() < self.config.recheck);
                let checking = locks.get(&(index, node.clone())).is_some_and(|lock| lock.try_lock().is_err());
                format!("{{\"node\":{},\"state\":{},\"allowed\":{fresh},\"dual_stack\":{},\"checking\":{checking},\"ips\":[{}],\"checked_ms\":{},\"error\":{}}}",
                    json_str(node),
                    exit.map_or("null".into(), |e| format!("\"{}\"", e.state.name())),
                    exit.is_some_and(|e| dual_stack(d, e)),
                    exit.map_or(String::new(), |e| e.ips.iter().map(|ip| json_str(&ip.to_string())).collect::<Vec<_>>().join(",")),
                    exit.map_or("null".into(), |e| e.checked_ms.to_string()),
                    exit.and_then(|e| e.error.as_deref()).map_or("null".into(), json_str))
            }).collect();
            let tally = self.tally(index).unwrap_or_default();
            let recent: Vec<String> = Some(tally.recent.lock()).map(|q| q.iter().rev().map(|b| format!(
                "{{\"time_ms\":{},\"target\":{},\"node\":{},\"ips\":[{}],\"reason\":{},\"process\":{},\"process_path\":{},\"pid\":{},\"network\":\"{}\",\"request_id\":{}}}",
                b.time_ms, json_str(&b.target), b.node.as_deref().map_or("null".into(), json_str),
                b.ips.iter().map(|ip| json_str(&ip.to_string())).collect::<Vec<_>>().join(","), json_str(&b.reason),
                b.process.as_deref().map_or("null".into(), json_str), b.process_path.as_deref().map_or("null".into(), json_str),
                b.pid.map_or("null".into(), |p| p.to_string()), b.network, b.request.map_or("null".into(), |r| r.to_string()))).collect()).unwrap_or_default();
            format!("{{\"name\":{},\"mode\":\"{}\",\"exit_family\":\"{}\",\"recent\":[{}],\"apps\":[{}],\"domains\":[{}],\"policy\":{},\"expect\":[{}],\"probe\":{},\"udp\":{},\"blocked\":{},\"held\":{},\"nodes\":[{}]}}",
                json_str(&d.name), if d.route { "route" } else { "watch" }, d.family.name(), recent.join(","),
                d.apps.iter().map(|a| json_str(a)).collect::<Vec<_>>().join(","),
                d.domains.iter().map(|a| json_str(a)).collect::<Vec<_>>().join(","),
                json_str(&d.policy),
                d.expect.iter().map(|n| json_str(&n.to_string())).collect::<Vec<_>>().join(","),
                json_str(&d.probe), d.udp,
                tally.blocked.load(std::sync::atomic::Ordering::Relaxed),
                tally.held.load(std::sync::atomic::Ordering::Relaxed),
                node_items.join(","))
        }).collect();
        let now = Instant::now();
        let suspects: Vec<String> = self.suspects().into_iter().filter(|(_, s)| now.saturating_duration_since(s.last) < SUSPECT_WINDOW).map(|(key, s)| format!(
            "{{\"key\":{},\"guard\":{},\"app\":{},\"process\":{},\"path\":{},\"bundle\":{},\"team\":{},\"script\":{},\"since_ms\":{}}}",
            json_str(&key), json_str(&self.config.defs[s.index].name), json_str(&s.app_id()), json_str(&s.process), json_str(&s.path),
            s.bundle.as_deref().map_or("null".into(), json_str), s.team.as_deref().map_or("null".into(), json_str),
            s.script.as_deref().map_or("null".into(), json_str), s.since_ms)).collect();
        format!("{{\"strict\":{},\"recheck\":{},\"local_dns\":{},\"block_encrypted_dns\":{},\"kill_switch\":{},\"block_ipv6_bypass\":{},\"block_webrtc_leak\":{},\"real\":[{}],\"guards\":[{}],\"suspects\":[{}],\"monitor\":{}}}",
            self.config.strict, self.config.recheck.as_secs(), self.config.local_dns, self.config.block_encrypted_dns, self.config.kill_switch,
            self.config.block_ipv6_bypass, self.config.block_webrtc_leak,
            self.known_real().iter().map(|ip| json_str(&ip.to_string())).collect::<Vec<_>>().join(","), guards.join(","), suspects.join(","), self.monitor_json())
    }
}

/// Public DNS-over-HTTPS, -TLS and -QUIC services apps and browsers use on their own.
/// Names match with their subdomains.
const ENCRYPTED_DNS_NAMES: &[&str] = &[
    "dns.google", "dns.google.com", "cloudflare-dns.com", "one.one.one.one", "dns.quad9.net", "quad9.net",
    "doh.opendns.com", "doh.familyshield.opendns.com", "nextdns.io", "adguard-dns.com", "doh.cleanbrowsing.org",
    "dns.alidns.com", "doh.pub", "dot.pub", "doh.360.cn", "dns.twnic.tw", "dns.sb", "doh.dns.sb", "dns.mullvad.net",
    "controld.com", "dns0.eu", "doh.applied-privacy.net",
];
const ENCRYPTED_DNS_ADDRESSES: &[&str] = &[
    "1.1.1.1", "1.0.0.1", "1.1.1.2", "1.0.0.2", "1.1.1.3", "1.0.0.3", "8.8.8.8", "8.8.4.4", "9.9.9.9", "149.112.112.112",
    "9.9.9.10", "9.9.9.11", "208.67.222.222", "208.67.220.220", "94.140.14.14", "94.140.15.15", "223.5.5.5", "223.6.6.6",
    "1.12.12.12", "120.53.53.53", "119.29.29.29", "185.222.222.222", "45.11.45.11",
    "2606:4700:4700::1111", "2606:4700:4700::1001", "2001:4860:4860::8888", "2001:4860:4860::8844", "2620:fe::fe", "2620:fe::9",
];

/// Why a client connection is an app's own encrypted DNS, which strict mode refuses: a
/// private resolver would hide guarded names from the fake-IP DNS (and, with ECH, from TLS).
/// The app falls back to the system resolver, which is Sluice's.
pub fn encrypted_dns(target: &Target) -> Option<&'static str> {
    if target.port == 853 { return Some("DNS over TLS/QUIC (port 853)"); }
    if target.port != 443 { return None; }
    match &target.host {
        Host::Domain(name) => {
            let name = name.trim_end_matches('.').to_ascii_lowercase();
            ENCRYPTED_DNS_NAMES.iter().any(|s| name == *s || name.ends_with(&format!(".{s}"))).then_some("a public DNS-over-HTTPS service")
        }
        Host::Ip(ip) => ENCRYPTED_DNS_ADDRESSES.iter().any(|a| a.parse::<IpAddr>().ok() == Some(*ip)).then_some("a public DNS-over-HTTPS address"),
    }
}

/// What one node's exit looks like, measured three ways (`Guard::measure_families`).
pub struct Measured {
    pub actual: std::result::Result<IpAddr, String>,
    pub v4: std::result::Result<IpAddr, String>,
    pub v6: std::result::Result<IpAddr, String>,
}

/// Resolves `name` with DNS over HTTPS through `node` (Google's resolver, then Cloudflare's,
/// reached by address), for nodes that connect to addresses and for guards with an
/// `exit-family`. The query leaves from the node, like the connection, so this Mac's network
/// never sees the name. `Any` asks for IPv4. Answers are kept for their TTL, at most 5 min (a TTL of 0 is not cached).
pub async fn resolve_through(router: &crate::router::Router, node: &str, name: &str, family: ExitFamily) -> Result<IpAddr> {
    let name = name.trim_end_matches('.').to_ascii_lowercase();
    let kind: u8 = if family == ExitFamily::V6 { 28 } else { 1 };
    let key = (node.to_string(), name.clone(), kind);
    let guard = router.guard();
    let epoch = guard.network_epoch();
    let cache = &guard.address_cache;
    {
        let current = guard.network_generation();
        if *current != epoch { bail!("network changed before guarded address cache lookup"); }
        if let Some(answer) = cache.lock().get(&key) { if answer.fresh() { return Ok(answer.ip); } }
    }
    let record = if kind == 28 { "AAAA" } else { "A" };
    let query = url::form_urlencoded::Serializer::new(String::new()).append_pair("name",&name).append_pair("type",record).finish();
    let body = router.remote_dns(node,family,&query,false).await?;
    let (ip, ttl) = dns_answer(&body, kind).ok_or_else(|| anyhow!("no {record} address for {name}"))?;
    let current = guard.network_generation();
    if *current != epoch { bail!("network changed during guarded address lookup"); }
    let mut cache = cache.lock();
    if cache.len() > 2048 { cache.retain(|_, answer| answer.fresh()); }
    if cache.len() > 2048 { cache.clear(); }
    if ttl > 0 { cache.insert(key, CachedAddress {ip, at:Instant::now(), asleep:crate::netstate::asleep_so_far(), ttl:Duration::from_secs(ttl.min(300))}); }
    Ok(ip)
}

/// The first address of record type `kind` (1 = A, 28 = AAAA) in a JSON DNS answer, with its TTL.
fn dns_answer(body: &[u8], kind: u8) -> Option<(IpAddr, u64)> {
    let value: serde_json::Value = serde_json::from_slice(body).ok()?;
    value["Answer"].as_array()?.iter().filter(|a| a["type"] == kind)
        .find_map(|a| {
            let ip = a["data"].as_str()?.parse::<IpAddr>().ok()?;
            ((kind == 1 && ip.is_ipv4()) || (kind == 28 && ip.is_ipv6())).then_some((ip,a["TTL"].as_u64().unwrap_or(60)))
        })
}

/// The rule name a guarded decision carries.
pub fn rule_name(guard: &str) -> String { format!("GUARD,{guard}") }

/// The bundle identifier of the outermost `.app` around `path`, or of the outermost `.xpc`
/// service when there is no app: WebKit's network process (`com.apple.WebKit.Networking`),
/// which loads web content for Safari and Mail, lives in a framework.
/// [`bundle_identifier`], remembered per executable path (PROCESS-BUNDLE rules ask per connection).
pub fn cached_bundle_identifier(path: &str) -> Option<String> {
    static CACHE: std::sync::OnceLock<Mutex<HashMap<String, Option<String>>>> = std::sync::OnceLock::new();
    let cache = CACHE.get_or_init(Default::default);
    if let Some(hit) = cache.lock().get(path) { return hit.clone(); }
    let found = bundle_identifier(path);
    let mut cache = cache.lock();
    if cache.len() > 1024 { cache.clear(); }
    cache.insert(path.to_string(), found.clone());
    found
}

/// The suspect key of a program: its bundle, the script it runs, else its path.
fn identity_key(id: &Identity, path: &str) -> String {
    id.bundle.clone().or_else(|| id.script.clone()).unwrap_or_else(|| path.to_string())
}

/// Programs that reach many services by design, and the system: never taken for one service's
/// app (a browser on chatgpt.com is guarded by domain and companion hosts instead).
fn never_suspect(path: &str, id: &Identity) -> bool {
    const BROWSERS: &[&str] = &[
        "com.apple.safari", "com.apple.webkit.networking", "com.google.chrome", "com.google.chrome.canary", "com.google.chrome.beta",
        "org.chromium.chromium", "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
        "com.microsoft.edgemac", "com.microsoft.edgemac.beta", "com.brave.browser", "company.thebrowser.browser",
        "company.thebrowser.dia", "com.operasoftware.opera", "com.vivaldi.vivaldi", "org.torproject.torbrowser",
        "app.zen-browser.zen", "com.kagi.kagimacos", "com.duckduckgo.macos.browser", "net.imput.helium", "ru.yandex.desktop.yandex-browser",
    ];
    if id.bundle.as_ref().is_some_and(|b| BROWSERS.contains(&b.as_str()) || b.starts_with("dev.sluice.") || b.starts_with("com.apple.")) { return true; }
    // Sluice's own programs (its extensions live under its Application Support folder).
    if id.exe.starts_with("sluice") || path.contains("/Application Support/Sluice/") { return true; }
    // Tools a person points at anything; a script they run is judged by the script.
    let tool = interpreter_name(&id.exe);
    if id.script.is_none() && (["curl", "wget", "ssh", "git", "nc"].contains(&tool.as_str()) || INTERPRETERS.contains(&tool.as_str())) { return true; }
    ["/System/", "/usr/", "/sbin/", "/bin/", "/Library/Apple/"].iter().any(|p| path.starts_with(p)) && id.script.is_none()
}

/// Closes the open connections of the program at `path` that leave from the real address
/// (`DIRECT`); proxied ones keep going, they never showed this Mac's address.
fn close_direct_of(path: &str) -> usize {
    let mut closed = 0;
    for conn in crate::live::active() {
        let m = &conn.meta;
        if !m.client.internal && m.client.path.as_deref() == Some(path) && m.outbound == "DIRECT" && !conn.is_closed() {
            conn.close();
            closed += 1;
        }
    }
    closed
}

/// `host:port` (or `[v6]:port`) split; the port is 0 when there is none.
fn split_target(target: &str) -> (String, u16) {
    if let Some(rest) = target.strip_prefix('[') {
        if let Some((host, tail)) = rest.split_once(']') { return (host.to_string(), tail.trim_start_matches(':').parse().unwrap_or(0)); }
    }
    match target.rsplit_once(':') {
        Some((host, port)) if !host.contains(':') => (host.to_string(), port.parse().unwrap_or(0)),
        _ => (target.to_string(), 0),
    }
}

/// Whether a socket's peer is out on the internet: not this Mac, the local network, a
/// multicast group, or Sluice's own fake addresses.
/// Sluice's own range: the fake addresses and the tunnel's address (198.18.0.0/15 by default).
/// The tunnel's own addresses: the fake-IP range and, for IPv6 routed into the tunnel, the
/// utun's IPv6 network (`sysnet::TUN_ADDR6`). Missing the latter, every IPv6 connection the
/// tunnel took but Sluice no longer carried (a dial that failed, a core restart) was reported
/// as reaching a guarded service "without passing through Sluice".
fn in_tunnel(ip: IpAddr, fake: Option<ipnet::IpNet>) -> bool {
    let ip = crate::process::canonical(ip);
    fake.is_some_and(|net| net.contains(&ip)) || "198.18.0.0/15".parse::<ipnet::IpNet>().is_ok_and(|n| n.contains(&ip))
        || format!("{}/64", crate::sysnet::TUN_ADDR6).parse::<ipnet::IpNet>().is_ok_and(|n| n.contains(&ip))
}

fn leaves_for_internet(ip: IpAddr, fake: Option<ipnet::IpNet>) -> bool {
    // `::127.0.0.1` and `::ffff:10.0.0.1` are IPv4: judged as such (a socket list read
    // elsewhere may not have done it).
    let ip = crate::process::canonical(ip);
    if in_tunnel(ip, fake) { return false; }
    match ip {
        IpAddr::V4(v4) => !(v4.is_loopback() || v4.is_private() || v4.is_link_local() || v4.is_multicast() || v4.is_broadcast()
            || v4.is_unspecified() || v4.octets()[0] == 100 && (v4.octets()[1] & 0xc0) == 64),
        IpAddr::V6(v6) => !(v6.is_loopback() || v6.is_multicast() || v6.is_unspecified()
            || (v6.segments()[0] & 0xfe00) == 0xfc00 || (v6.segments()[0] & 0xffc0) == 0xfe80),
    }
}

/// The path a signature belongs to: the outermost app bundle, else the executable.
fn signed_path(path: &str) -> String {
    match path.find(".app/") { Some(end) => path[..end + 4].to_string(), None => path.to_string() }
}

/// The Team ID in a program's code signature (developer-signed code only).
#[cfg(target_os = "macos")]
pub fn team_identifier(path: &str) -> Option<String> {
    use std::ffi::c_void;
    type CFRef = *const c_void;
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFURLCreateFromFileSystemRepresentation(alloc: CFRef, buffer: *const u8, length: isize, is_directory: u8) -> CFRef;
        fn CFRelease(cf: CFRef);
        fn CFDictionaryGetValue(dict: CFRef, key: CFRef) -> CFRef;
        fn CFStringGetCString(string: CFRef, buffer: *mut std::os::raw::c_char, size: isize, encoding: u32) -> u8;
        fn CFGetTypeID(cf: CFRef) -> usize;
        fn CFStringGetTypeID() -> usize;
    }
    #[link(name = "Security", kind = "framework")]
    extern "C" {
        fn SecStaticCodeCreateWithPath(path: CFRef, flags: u32, code: *mut CFRef) -> i32;
        fn SecCodeCopySigningInformation(code: CFRef, flags: u32, information: *mut CFRef) -> i32;
        static kSecCodeInfoTeamIdentifier: CFRef;
    }
    const SIGNING_INFORMATION: u32 = 1 << 1;
    const UTF8: u32 = 0x0800_0100;
    // SAFETY: Core Foundation objects created here are released before returning; the
    // dictionary value is borrowed from `info` and copied out while it is alive.
    unsafe {
        let url = CFURLCreateFromFileSystemRepresentation(std::ptr::null(), path.as_ptr(), path.len() as isize, 0);
        if url.is_null() { return None; }
        let mut code: CFRef = std::ptr::null();
        let status = SecStaticCodeCreateWithPath(url, 0, &mut code);
        CFRelease(url);
        if status != 0 || code.is_null() { return None; }
        let mut info: CFRef = std::ptr::null();
        let status = SecCodeCopySigningInformation(code, SIGNING_INFORMATION, &mut info);
        CFRelease(code);
        if status != 0 || info.is_null() { return None; }
        let value = CFDictionaryGetValue(info, kSecCodeInfoTeamIdentifier);
        let mut out = None;
        if !value.is_null() && CFGetTypeID(value) == CFStringGetTypeID() {
            let mut buffer = [0 as std::os::raw::c_char; 64];
            if CFStringGetCString(value, buffer.as_mut_ptr(), buffer.len() as isize, UTF8) != 0 {
                out = Some(std::ffi::CStr::from_ptr(buffer.as_ptr()).to_string_lossy().into_owned()).filter(|t| !t.is_empty());
            }
        }
        CFRelease(info);
        out
    }
}

#[cfg(not(target_os = "macos"))]
pub fn team_identifier(_path: &str) -> Option<String> { None }

/// Programs that run a script named in their arguments.
const INTERPRETERS: &[&str] = &["node", "python", "python3", "ruby", "bun", "deno", "perl", "java", "php"];

/// What an interpreter process runs, as a guard names it: `npm:<package>` for a script
/// inside node_modules, else `script:<file name without extension>`. None for anything else.
/// An executable's name without a version: `python3.12` → `python3`, `ruby3.3` → `ruby`.
fn interpreter_name(exe: &str) -> String {
    let exe = exe.to_ascii_lowercase();
    if INTERPRETERS.contains(&exe.as_str()) { return exe; }
    let base = exe.trim_end_matches(|c: char| c.is_ascii_digit() || c == '.');
    if INTERPRETERS.contains(&base) { base.to_string() } else { exe.split('.').next().unwrap_or(&exe).to_string() }
}

pub fn script_identity(path: &str, pid: i32) -> Option<String> {
    let exe = interpreter_name(path.rsplit('/').next()?);
    if !INTERPRETERS.contains(&exe.as_str()) { return None; }
    let mut args = process_arguments(pid)?;
    let identity = script_from_arguments(&args)?;
    // A launcher such as `/opt/homebrew/bin/gemini` is a symlink into the package's
    // node_modules: follow it, so the program is its npm package and not `script:gemini`.
    if identity.starts_with("script:") {
        if let Some(i) = args.iter().skip(1).position(|a| !a.starts_with('-') && a.starts_with('/')).map(|i| i + 1) {
            if let Ok(real) = std::fs::canonicalize(&args[i]) {
                args[i] = real.to_string_lossy().into_owned();
                if let Some(resolved) = script_from_arguments(&args).filter(|id| id.starts_with("npm:")) { return Some(resolved); }
            }
        }
    }
    Some(identity)
}

pub fn script_from_arguments(args: &[String]) -> Option<String> {
    let file = args.iter().skip(1).find(|a| !a.starts_with('-') && (a.contains('/') || a.contains('.')))?;
    let parts: Vec<&str> = file.split('/').filter(|p| !p.is_empty()).collect();
    if let Some(modules) = parts.iter().rposition(|p| *p == "node_modules") {
        let scope = parts.get(modules + 1)?;
        let package = if scope.starts_with('@') { format!("{scope}/{}", parts.get(modules + 2)?) } else { scope.to_string() };
        return Some(format!("npm:{}", package.to_ascii_lowercase()));
    }
    let name = parts.last()?;
    Some(format!("script:{}", name.split('.').next().unwrap_or(name).to_ascii_lowercase()))
}

/// argv of a process (KERN_PROCARGS2), when this process may read it.
#[cfg(target_os = "macos")]
fn process_arguments(pid: i32) -> Option<Vec<String>> {
    let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid];
    let mut size: libc::size_t = 0;
    // SAFETY: a size query with a null buffer, then a read into a buffer of that size.
    unsafe {
        if libc::sysctl(mib.as_mut_ptr(), 3, std::ptr::null_mut(), &mut size, std::ptr::null_mut(), 0) != 0 || size < 4 { return None; }
        let mut buffer = vec![0u8; size];
        if libc::sysctl(mib.as_mut_ptr(), 3, buffer.as_mut_ptr().cast(), &mut size, std::ptr::null_mut(), 0) != 0 { return None; }
        buffer.truncate(size);
        let argc = i32::from_ne_bytes(buffer.get(..4)?.try_into().ok()?) as usize;
        let mut rest = &buffer[4..];
        let skip = rest.iter().position(|b| *b == 0)?;              // the executable path
        rest = &rest[skip..];
        let start = rest.iter().position(|b| *b != 0)?;             // its padding
        rest = &rest[start..];
        Some(rest.split(|b| *b == 0).take(argc).map(|a| String::from_utf8_lossy(a).into_owned()).collect())
    }
}

#[cfg(not(target_os = "macos"))]
fn process_arguments(_pid: i32) -> Option<Vec<String>> { None }

pub fn bundle_identifier(path: &str) -> Option<String> {
    let components: Vec<&str> = path.split('/').collect();
    let end = components.iter().position(|c| c.ends_with(".app"))
        .or_else(|| components.iter().position(|c| c.ends_with(".xpc")))?;
    let bundle = components[..=end].join("/");
    let value = plist::Value::from_file(format!("{bundle}/Contents/Info.plist")).ok()?;
    value.as_dictionary()?.get("CFBundleIdentifier")?.as_string().map(str::to_ascii_lowercase)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 2026-11-25: the Claude card showed a block count with no rows. Thousands of requests
    /// held while exits could not be checked had pushed every real refusal out of the list.
    #[test]
    fn held_requests_never_push_real_refusals_out_of_the_list() {
        let g = Guard::new({ let mut c = GuardConfig::default(); c.set(r#"claude = domains=claude.ai, policy=P, expect-ip=203.0.113.0/28"#).unwrap(); c });
        let target = Target::new("claude.ai", 443);
        g.record_block(0, &target, Some("N"), "exit 198.51.100.4 of N is outside 203.0.113.0/28", None, "HTTPS");
        for _ in 0..500 { g.record_block(0, &target, Some("N"), "the exit of N is not checked yet", None, "HTTPS"); }
        let status: serde_json::Value = serde_json::from_str(&g.status_json(&|_| Vec::new())).unwrap();
        let recent = status["guards"][0]["recent"].as_array().unwrap();
        assert_eq!(status["guards"][0]["blocked"], 1);
        assert_eq!(status["guards"][0]["held"], 500);
        assert!(recent.iter().any(|b| b["reason"].as_str().unwrap().contains("is outside")), "the refusal is still listed");
        assert_eq!(recent.len(), RECENT_BLOCKS + 1, "held requests keep their own latest {RECENT_BLOCKS}");
        for _ in 0..100 { g.record_block(0, &target, Some("N"), "exit 198.51.100.4 of N is outside 203.0.113.0/28", None, "HTTPS"); }
        let status: serde_json::Value = serde_json::from_str(&g.status_json(&|_| Vec::new())).unwrap();
        assert_eq!(status["guards"][0]["recent"].as_array().unwrap().len(), 2 * RECENT_BLOCKS);
    }

    /// VM round 13: three refused requests read 已拦截 2, then nothing, after a reload.
    #[test]
    fn refusal_counts_survive_a_reload() {
        let config = |extra: &str| { let mut c = GuardConfig::default(); c.set(extra).unwrap(); c.set(r#"claude = domains=claude.ai, policy=P, expect-ip=203.0.113.0/28"#).unwrap(); c };
        let old = Guard::new(config(r#"chatgpt = domains=chatgpt.com, policy=P, expect-ip=203.0.113.0/28"#));
        let target = Target::new("claude.ai", 443);
        old.record_block(1, &target, Some("N"), "exit 198.51.100.4 of N is outside 203.0.113.0/28", None, "HTTPS");
        old.record_block(1, &target, Some("N"), "the exit of N is not checked yet", None, "HTTPS");
        // Reloaded with another guard first: counts follow the guard by name, not by place.
        let new = Guard::new(config(r#"gemini = domains=gemini.google.com, policy=P, expect-ip=203.0.113.0/28"#));
        new.inherit(&old, &|_| true);
        // VM round 14: a request that waited for the exit check on the router being replaced
        // records its refusal there after the reload; it still counts, once.
        old.record_block(1, &target, Some("N"), "could not check the exit of N: timed out", None, "HTTPS");
        new.record_block(0, &Target::new("gemini.google.com", 443), Some("N"), "exit 198.51.100.4 of N is outside 203.0.113.0/28", None, "HTTPS");
        let status: serde_json::Value = serde_json::from_str(&new.status_json(&|_| Vec::new())).unwrap();
        let claude = status["guards"].as_array().unwrap().iter().find(|g| g["name"] == "claude").unwrap();
        assert_eq!((claude["blocked"].as_u64(), claude["held"].as_u64()), (Some(1), Some(2)), "every refusal once: 1 blocked, 2 held");
        assert_eq!(claude["recent"].as_array().unwrap().len(), 3);
        let gemini = status["guards"].as_array().unwrap().iter().find(|g| g["name"] == "gemini").unwrap();
        assert_eq!((gemini["blocked"].as_u64(), gemini["held"].as_u64()), (Some(1), Some(0)), "not mixed up with the guard that moved");
    }

    #[test]
    fn refusals_waiting_for_an_exit_check_are_counted_apart() {
        // The texts `Router::guard_reason` writes.
        assert!(held_for_check("the exit of HK is not checked yet"));
        assert!(held_for_check("could not check the exit of HK: resolve proxy endpoint: no upstream DNS server answered"));
        assert!(held_for_check("the check of HK expired"));
        assert!(!held_for_check("exit 1.2.3.4 of HK is outside 5.6.7.0/24"));
        assert!(!held_for_check("HK rotates its exit (1.2.3.4, 1.2.3.5)"));
        assert!(!held_for_check("HK exits from this machine's own address"));
        assert!(!held_for_check("guarded UDP is not allowed"));
    }

    #[tokio::test]
    async fn network_changes_discard_in_flight_exit_and_real_address_results() {
        let mut config = GuardConfig::default();
        config.set("network = domains=network.test, expect-ip=203.0.113.7").unwrap();
        let mut guard = Guard::new(config);
        let started = Arc::new(tokio::sync::Semaphore::new(0));
        let release = Arc::new(tokio::sync::Semaphore::new(0));
        guard.probe = Some(Arc::new({
            let (started, release) = (started.clone(), release.clone());
            move |node, _| {
                let (started, release) = (started.clone(), release.clone());
                Box::pin(async move {
                    started.add_permits(1);
                    release.acquire().await.unwrap().forget();
                    Ok(if node == "DIRECT" { "192.0.2.50" } else { "203.0.113.7" }.parse().unwrap())
                })
            }
        }));
        let guard = Arc::new(guard);
        let router = Arc::new(crate::router::Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT").unwrap()).unwrap());
        let task = tokio::spawn({
            let (guard, router) = (guard.clone(), router.clone());
            async move { guard.verify(&router, 0, "Node").await }
        });
        // Three exit samples and the first of the two DIRECT address samples are pending.
        tokio::time::timeout(Duration::from_secs(2), started.acquire_many(4)).await.unwrap().unwrap().forget();
        guard.invalidate_all();
        release.add_permits(5);
        tokio::time::timeout(Duration::from_secs(2), task).await.unwrap().unwrap();
        assert!(guard.exit(0, "Node").is_none());
        assert!(guard.known_real().is_empty());
        release.add_permits(5);
        guard.verify(&router, 0, "Node").await;
        assert!(guard.allows(0, "Node"), "the new network can still be verified");
        assert_eq!(guard.known_real(), ["192.0.2.50".parse::<IpAddr>().unwrap()]);
    }

    #[tokio::test]
    async fn a_check_the_network_kept_from_measuring_records_nothing() {
        let mut config = GuardConfig::default();
        config.set("offline = domains=offline.test, expect-ip=203.0.113.7").unwrap();
        let mut guard = Guard::new(config);
        guard.probe = Some(Arc::new(|_, _| Box::pin(async { Err(anyhow!("connect: Network is unreachable")) })));
        let router = Arc::new(crate::router::Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT").unwrap()).unwrap());
        crate::netstate::with_network_down(guard.recheck_now(&router, 0, "Node")).await;
        assert!(guard.exit(0, "Node").is_none(), "no \"could not check\" while the network is down");
        guard.recheck_now(&router, 0, "Node").await;
        assert_eq!(guard.exit(0, "Node").map(|e| e.state), Some(State::Failed), "with the network up it is the node's failure");
    }

    fn def() -> GuardDef {
        let mut c = GuardConfig::default();
        c.set(r#"chatgpt = apps="com.openai.chat", domains="chatgpt.com,*.openai.com", policy=IPEqual, expect-ip="203.0.113.0/28,2001:db8::/64""#).unwrap();
        c.defs.remove(0)
    }

    #[test]
    fn a_check_that_cannot_measure_keeps_a_valid_verified_exit() {
        let mut c = GuardConfig::default();
        c.set(r#"chatgpt = domains="chatgpt.com", policy=P, expect-ip=203.0.113.7/32"#).unwrap();
        let g = Guard::new(c);
        g.record_exit_for_test(0, "N", State::Verified);
        let conn = crate::live::register(crate::live::ConnMeta { network: "tcp", target: "chatgpt.com:443".into(),
            outbound: "N".into(), guard: Some("chatgpt".into()), ..Default::default() });
        let failed = |state| Exit { state, ips: vec!["198.51.100.4".parse().unwrap()], error: Some("probe timed out".into()),
                                    checked: Instant::now(), asleep: crate::netstate::asleep_so_far(), checked_ms: 0 };
        g.record(0, "N", failed(State::Failed), 0);
        assert!(g.allows(0, "N"), "a timed-out probe does not revoke an exit verified moments ago");
        assert!(!conn.is_closed(), "and does not close its connections");
        g.record(0, "N", failed(State::Mismatch), 0);
        assert!(!g.allows(0, "N"), "a wrong exit is revoked at once");
        assert!(conn.is_closed());
        crate::live::unregister(conn.id);
        // Without a valid verified result a failure is recorded as before.
        g.record(0, "M", failed(State::Failed), 0);
        assert_eq!(g.exit(0, "M").map(|e| e.state), Some(State::Failed));
    }

    #[test]
    fn parses_an_exit_family_that_the_allowed_exits_can_meet() {
        let mut c = GuardConfig::default();
        c.set(r#"a = domains="a.test", expect-ip="203.0.113.1", exit-family=ipv4"#).unwrap();
        c.set(r#"b = domains="b.test", expect-ip="2001:db8::/64", exit-family=IPv6"#).unwrap();
        c.set(r#"c = domains="c.test", expect-ip="203.0.113.1""#).unwrap();
        assert_eq!(c.defs.iter().map(|d| d.family).collect::<Vec<_>>(), [ExitFamily::V4, ExitFamily::V6, ExitFamily::Any]);
        for bad in [r#"d = domains="d.test", expect-ip="2001:db8::/64", exit-family=ipv4"#, r#"e = domains="e.test", expect-ip="203.0.113.1", exit-family=both"#] {
            assert!(GuardConfig::default().set(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn a_wrong_exit_in_the_other_family_is_a_dual_stack_node() {
        let mut c = GuardConfig::default();
        c.set(r#"v4 = domains="a.test", expect-ip="203.0.113.1/32""#).unwrap();
        let d = c.defs.remove(0);
        let exit = |state, ips: &[&str]| Exit { state, ips: ips.iter().map(|i| i.parse().unwrap()).collect(), error: None, checked: Instant::now(), asleep: crate::netstate::asleep_so_far(), checked_ms: 0 };
        assert!(dual_stack(&d, &exit(State::Mismatch, &["2001:db8::9"])), "IPv6 where only IPv4 is allowed");
        assert!(dual_stack(&d, &exit(State::Unstable, &["203.0.113.1", "2001:db8::9"])), "flipping between the two");
        assert!(!dual_stack(&d, &exit(State::Mismatch, &["198.51.100.9"])), "another IPv4 is just a wrong node");
        assert!(!dual_stack(&d, &exit(State::Unstable, &["203.0.113.1", "203.0.113.2"])), "rotating within IPv4");
        assert!(!dual_stack(&d, &exit(State::Verified, &["203.0.113.1"])));
    }

    #[test]
    fn status_keeps_node_state_and_dual_stack_types_and_exposes_running_checks() {
        let guard = Guard::new(GuardConfig { defs: vec![def()], ..Default::default() });
        let status = || {
            let json = guard.status_json(&|_| vec!["Node".into()]);
            serde_json::from_str::<serde_json::Value>(&json).unwrap()["guards"][0]["nodes"][0].clone()
        };
        assert!(status()["state"].is_null());
        assert_eq!(status()["dual_stack"], false);
        assert_eq!(status()["checking"], false);
        let lock = guard.lock_for(0, "Node");
        let held = lock.try_lock().unwrap();
        assert_eq!(status()["checking"], true);
        drop(held);
        for state in [State::Verified, State::Mismatch, State::Failed] {
            guard.record(0, "Node", Exit { state, ips: vec!["203.0.113.7".parse().unwrap()], error: None,
                checked: Instant::now(), asleep: crate::netstate::asleep_so_far(), checked_ms: 123 }, 0);
            let node = status();
            assert_eq!(node["state"], state.name());
            assert!(node["dual_stack"].is_boolean());
            assert_eq!(node["checking"], false);
            assert_eq!(node["allowed"], state == State::Verified);
            assert_eq!(node["checked_ms"], 123);
        }
    }

    #[test]
    fn reads_the_address_of_one_record_type_from_a_json_dns_answer() {
        let body = br#"{"Status":0,"Answer":[{"name":"chatgpt.com.","type":5,"TTL":30,"data":"x.cdn."},{"name":"x.cdn.","type":1,"TTL":120,"data":"104.18.32.47"},{"name":"x.cdn.","type":28,"TTL":90,"data":"2606:4700::6812:202f"}]}"#;
        assert_eq!(dns_answer(body, 1), Some(("104.18.32.47".parse().unwrap(), 120)));
        assert_eq!(dns_answer(body, 28), Some(("2606:4700::6812:202f".parse().unwrap(), 90)));
        assert_eq!(dns_answer(br#"{"Status":3}"#, 1), None);
    }

    #[test]
    fn stun_requests_are_recognised_by_their_format_on_any_port() {
        let request = |kind: u16, attributes: &[u8]| {
            let mut m = kind.to_be_bytes().to_vec();
            m.extend((attributes.len() as u16).to_be_bytes());
            m.extend([0x21, 0x12, 0xA4, 0x42]);
            m.extend([7u8; 12]);
            m.extend(attributes);
            m
        };
        assert!(is_stun_request(&request(0x0001, &[])), "Binding request");
        assert!(is_stun_request(&request(0x0003, &[0, 0x19, 0, 4, 17, 0, 0, 0])), "TURN Allocate request");
        assert!(!is_stun_request(&request(0x0101, &[])), "a response is not asked for");
        assert!(!is_stun_request(&request(0x0011, &[])), "an indication (keepalive) is not discovery");
        let mut wrong_length = request(0x0001, &[0, 0x19, 0, 4, 17, 0, 0, 0]);
        wrong_length.pop();
        assert!(!is_stun_request(&wrong_length));
        let mut no_cookie = request(0x0001, &[]);
        no_cookie[4] = 0;
        assert!(!is_stun_request(&no_cookie));
        assert!(!is_stun_request(&[0xC3, 0, 0, 0, 1, 8, 1, 2, 3, 4, 5, 6, 7, 8, 0, 0, 0x44, 0xD0, 0, 0]), "a QUIC Initial");
        assert!(!is_stun_request(&[]));
    }

    #[test]
    fn browsers_are_recognised_by_family_and_embedded_chromium_apps_are_not() {
        for path in [
            "/Applications/Google Chrome Beta.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/131/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper",
            "/Applications/Comet.app/Contents/Frameworks/Comet Framework.framework/Versions/1/Helpers/Comet Helper.app/Contents/MacOS/Comet Helper",
            "/Applications/Firefox Developer Edition.app/Contents/MacOS/plugin-container.app/Contents/MacOS/plugin-container",
            "/Applications/Tor Browser.app/Contents/MacOS/firefox",
            "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.Networking.xpc/Contents/MacOS/com.apple.WebKit.Networking",
            "/Applications/Safari.app/Contents/MacOS/Safari",
        ] { assert!(is_browser(path), "{path}"); }
        for path in [
            "/Applications/Slack.app/Contents/Frameworks/Electron Framework.framework/Versions/A/Helpers/chrome_crashpad_handler",
            "/Applications/Slack.app/Contents/Frameworks/Slack Helper.app/Contents/MacOS/Slack Helper",
            "/Applications/Spotify.app/Contents/Frameworks/Chromium Embedded Framework.framework/Helpers/Spotify Helper",
            "/Applications/TencentMeeting.app/Contents/MacOS/TencentMeeting",
            "/usr/bin/curl",
        ] { assert!(!is_browser(path), "{path}"); }
    }

    #[test]
    fn parses_guards_and_section_settings() {
        let d = def();
        assert_eq!(d.domains, ["chatgpt.com", "openai.com"]);
        assert_eq!(d.apps, ["com.openai.chat"]);
        assert_eq!(d.expect.len(), 2);
        assert_eq!(d.probe, DEFAULT_PROBE);
        assert!(!d.udp, "UDP is blocked unless allowed");
        let mut c = GuardConfig::default();
        assert!(c.strict, "strict is the default");
        c.set("strict = false").unwrap(); c.set("recheck = 30").unwrap();
        assert!(!c.strict); assert_eq!(c.recheck, Duration::from_secs(30));
        for bad in [
            "a = policy=P, expect-ip=1.2.3.4",                       // nothing to match
            "a = domains=x.com, mode=route, expect-ip=1.2.3.4",      // route mode without a policy
            "a = domains=x.com, mode=steer, expect-ip=1.2.3.4",
            "a = domains=x.com, policy=P",                            // no expected exit
            "a = domains=x.com, policy=P, expect-ip=0.0.0.0/0",       // allows everything
            "a = domains=x.com, policy=P, expect-ip=nonsense",
            "a = domains=x.com, policy=P, expect-ip=1.2.3.4, probe=http://plain.test/",
            "a = domains=x.com, policy=P, expect-ip=1.2.3.4, udp=maybe",
            "a = domains=x.com, policy=P, expect-ip=1.2.3.4, color=red",
            "recheck = 1",
        ] { assert!(GuardConfig::default().set(bad).is_err(), "{bad}"); }
        let mut twice = GuardConfig::default();
        twice.set("a = domains=x.com, policy=P, expect-ip=1.2.3.4").unwrap();
        assert!(twice.set("a = domains=y.com, policy=P, expect-ip=1.2.3.4").is_err());
    }

    #[test]
    fn matches_domains_and_their_subdomains_only() {
        let g = Guard::new(GuardConfig { defs: vec![def()], ..Default::default() });
        for name in ["chatgpt.com", "ab.chatgpt.com", "api.openai.com", "OPENAI.COM."] {
            assert_eq!(g.matches(&Target::new(name, 443), None), Some(0), "{name}");
        }
        for name in ["notchatgpt.com", "chatgpt.com.evil.test", "example.com"] {
            assert_eq!(g.matches(&Target::new(name, 443), None), None, "{name}");
        }
    }

    #[test]
    fn visiting_the_service_reconnects_earlier_unguarded_companion_connections() {
        let mut c = GuardConfig::default();
        c.set(r#"gemini = domains="gemini.google.com", companions="accounts.google.com,gstatic.com", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let g = Guard::new(c);
        let chrome = "/Applications/VisitChrome.app/Contents/MacOS/VisitChrome";
        let other = "/Applications/VisitOther.app/Contents/MacOS/VisitOther";
        g.dismiss_suspect(chrome);
        g.record_exit_ips_for_test(0, "node-allowed", &["203.0.113.5"]);
        let open = |target: &str, outbound: &str, guard: Option<&str>, path: &str| crate::live::register(crate::live::ConnMeta {
            network: "tcp", target: target.into(), outbound: outbound.into(), guard: guard.map(Into::into),
            client: crate::conns::Client { path: Some(path.into()), ..Default::default() }, ..Default::default()
        });
        let direct = open("accounts.google.com:443", "DIRECT", None, chrome);
        let elsewhere = open("ssl.gstatic.com:443", "node-hk", None, chrome);
        let allowed = open("www.gstatic.com:443", "node-allowed", None, chrome);
        let guarded = open("accounts.google.com:443", "node-hk", Some("gemini"), chrome);
        let unrelated = open("example.org:443", "DIRECT", None, chrome);
        let other_program = open("accounts.google.com:443", "DIRECT", None, other);
        let t0 = Instant::now();
        assert_eq!(g.matches_at(&Target::new("gemini.google.com", 443), Some(chrome), t0), Some(0));
        assert!(direct.is_closed() && elsewhere.is_closed() && allowed.is_closed(),
                "every earlier companion connection outside the guard reconnects through it, whatever its exit");
        assert!(!guarded.is_closed() && !unrelated.is_closed() && !other_program.is_closed());
        // Within the window new companion connections are guarded when made: a repeat visit closes nothing.
        let later = open("fonts.gstatic.com:443", "DIRECT", None, chrome);
        g.matches_at(&Target::new("gemini.google.com", 443), Some(chrome), t0 + Duration::from_secs(5));
        assert!(!later.is_closed());
        // Routed before the visit but listed only after its sweep (connecting took a while):
        // the check once listed catches it; outside the window, or guarded, nothing is missed.
        assert_eq!(g.missed_companion(&later.meta, t0 + Duration::from_secs(6)), Some(0));
        assert_eq!(g.missed_companion(&guarded.meta, t0 + Duration::from_secs(6)), None);
        assert_eq!(g.missed_companion(&other_program.meta, t0 + Duration::from_secs(6)), None);
        assert_eq!(g.missed_companion(&unrelated.meta, t0 + Duration::from_secs(6)), None);
        assert_eq!(g.missed_companion(&later.meta, t0 + Duration::from_secs(5) + COMPANION_WINDOW), None);
        for conn in [direct, elsewhere, allowed, guarded, unrelated, other_program, later] { crate::live::unregister(conn.id); }
    }

    #[test]
    fn companion_hosts_follow_the_program_that_used_the_service() {
        let mut c = GuardConfig::default();
        c.set(r#"chatgpt = domains="chatgpt.com", companions="browser-intake-datadoghq.com,events.statsigapi.net", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let g = Guard::new(c);
        let (browser, other) = (Some("/Applications/Browser.app/Contents/MacOS/Browser"), Some("/Applications/Other.app/Contents/MacOS/Other"));
        let intake = Target::new("rum.browser-intake-datadoghq.com", 443);
        g.dismiss_suspect(browser.unwrap()); // stands for a browser: never a suspect
        let t0 = Instant::now();
        assert_eq!(g.matches_at(&intake, browser, t0), None, "a shared host alone is not the service");
        assert_eq!(g.matches_at(&Target::new("chatgpt.com", 443), browser, t0), Some(0));
        assert_eq!(g.matches_at(&intake, browser, t0 + Duration::from_secs(5)), Some(0), "the page's statistics are guarded too");
        assert_eq!(g.matches_at(&Target::new("events.statsigapi.net", 443), browser, t0 + Duration::from_secs(5)), Some(0));
        assert_eq!(g.matches_at(&intake, other, t0 + Duration::from_secs(5)), None, "another program using the host is untouched");
        assert_eq!(g.matches_at(&intake, None, t0 + Duration::from_secs(5)), None, "an unknown program is not assumed");
        assert_eq!(g.matches_at(&intake, browser, t0 + COMPANION_WINDOW + Duration::from_secs(1)), None, "the window lapses");
        assert!(GuardConfig::default().set(r#"x = apps=com.a.b, companions=a.example, policy=P, expect-ip=203.0.113.1"#).is_err(),
                "companions follow domains");
    }

    /// Reaches `name` as a program that keeps using the service would: three times over 30 s.
    fn keep_using(g: &Guard, name: &str, path: Option<&str>, t0: Instant) -> Instant {
        for s in [0, 15, 30] { g.matches_at(&Target::new(name, 443), path, t0 + Duration::from_secs(s)); }
        t0 + SUSPECT_SPREAD
    }

    /// A socket counted as an unrelated bypass is not looked up again sweep after sweep; once
    /// its program becomes a suspect it is counted again, for the guard.
    #[test]
    fn counted_sockets_are_judged_again_only_when_the_suspects_change() {
        let mut c = GuardConfig::default();
        c.set(r#"claude = domains=claude.ai, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let g = Guard::new(c);
        let tool = "/Users/x/.local/bin/sweeptool";
        let looked = std::cell::Cell::new(0);
        let paths = |_: i32| { looked.set(looked.get() + 1); Some(tool.to_string()) };
        let flows = [crate::process::Flow { udp: false, local: "192.168.1.5:50200".parse().unwrap(), remote: "93.184.216.34:443".parse().unwrap(), pid: 20 }];
        let carried = std::collections::HashSet::new();
        let t0 = Instant::now();
        g.sweep(&flows, &carried, 99, true, &paths, t0);
        assert!(g.sweep(&flows, &carried, 99, true, &paths, t0 + BYPASS_GRACE).is_empty(), "no guard's leak");
        assert!(g.status_json(&|_| Vec::new()).contains(r#""remote":"93.184.216.34:443""#), "listed as an unrelated bypass");
        let after_first = looked.get();
        for i in 2..6 { assert!(g.sweep(&flows, &carried, 99, true, &paths, t0 + BYPASS_GRACE * i).is_empty()); }
        assert_eq!(looked.get(), after_first, "nothing changed: the program is not looked up again");
        let t1 = keep_using(&g, "claude.ai", Some(tool), t0);
        assert_eq!(g.suspects().len(), 1);
        let found = g.sweep(&flows, &carried, 99, true, &paths, t1);
        assert_eq!(found.iter().map(|b| b.index).collect::<Vec<_>>(), vec![Some(0)], "the same socket now counts for the guard");
        assert!(g.sweep(&flows, &carried, 99, true, &paths, t1 + BYPASS_GRACE).is_empty(), "and only once");
    }

    #[test]
    fn one_fetch_of_a_page_is_a_visit_and_coming_back_makes_a_suspect() {
        let mut c = GuardConfig::default();
        c.set(r#"chatgpt = domains=openai.com, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let g = Guard::new(c);
        let fetcher = Some("/Users/x/bin/page-fetcher");
        let t0 = Instant::now();
        for ms in [0, 200, 400, 900, 2000] {
            assert_eq!(g.matches_at(&Target::new("openai.com", 443), fetcher, t0 + Duration::from_millis(ms)), Some(0), "the page itself is guarded by its domain");
        }
        assert!(g.suspects().is_empty(), "a burst of connections for one page is one visit");
        assert_eq!(g.matches_at(&Target::new("example.net", 443), fetcher, t0 + Duration::from_secs(3)), None, "its other traffic is its own");
        assert!(g.suspects().is_empty());
        g.matches_at(&Target::new("openai.com", 443), fetcher, t0 + SUSPECT_SPREAD);
        assert_eq!(g.suspects().len(), 1, "coming back over half a minute makes it a suspect");
        let later = Guard::new({ let mut c = GuardConfig::default(); c.set(r#"chatgpt = domains=openai.com, policy=P, expect-ip=203.0.113.0/28"#).unwrap(); c });
        for m in [0, 11, 22] { later.matches_at(&Target::new("openai.com", 443), fetcher, t0 + Duration::from_secs(m * 60)); }
        assert!(later.suspects().is_empty(), "visits far apart (beyond ten minutes) start over");
    }

    #[test]
    fn a_program_reaching_the_service_unnamed_is_guarded_as_a_suspect() {
        let mut c = GuardConfig::default();
        c.set(r#"claude = apps=com.anthropic.claudefordesktop, domains="claude.ai,anthropic.com", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let g = Guard::new(c);
        let tool = Some("/Users/x/.local/bin/newtool");
        let telemetry = Target::new("telemetry.example.net", 443);
        let t0 = Instant::now();
        assert_eq!(g.matches_at(&telemetry, tool, t0), None, "nothing known about it yet");
        assert_eq!(g.matches_at(&Target::new("api.anthropic.com", 443), tool, t0), Some(0));
        let t0 = keep_using(&g, "api.anthropic.com", tool, t0);
        assert_eq!(g.matches_at(&telemetry, tool, t0 + Duration::from_secs(60)), Some(0), "all its connections follow the service");
        let suspects = g.suspects();
        assert_eq!(suspects.len(), 1);
        assert_eq!(suspects[0].1.app_id(), "exe:newtool");
        assert!(g.status_json(&|_| Vec::new()).contains(r#""app":"exe:newtool""#));
        assert_eq!(g.matches_at(&telemetry, tool, t0 + SUSPECT_WINDOW + Duration::from_secs(61)), None, "the hour lapses");
        assert!(g.dismiss_suspect(&suspects[0].0));
        keep_using(&g, "claude.ai", tool, t0);
        assert!(g.suspects().is_empty(), "a dismissed program is not suspected again");

        for path in ["/usr/bin/curl", "/System/Library/PrivateFrameworks/X.framework/xpcd", "/opt/homebrew/bin/node"] {
            keep_using(&g, "claude.ai", Some(path), t0);
        }
        assert!(g.suspects().is_empty(), "system services and general tools are not suspects");

        let mut c = GuardConfig::default();
        c.set(r#"claude = apps="exe:newtool", domains=claude.ai, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let g = Guard::new(c);
        assert_eq!(g.matches_at(&telemetry, tool, t0), Some(0), "exe: names a program without a bundle");
        keep_using(&g, "claude.ai", tool, t0);
        assert!(g.suspects().is_empty(), "a named program is no suspect");
        assert!(GuardConfig::default().set("x = teams=ABC, policy=P, expect-ip=203.0.113.1").is_err(), "a Team ID is ten characters");
    }

    #[test]
    fn a_new_suspect_loses_its_direct_connections_only() {
        let mut c = GuardConfig::default();
        c.set(r#"claude = domains=claude.ai, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let g = Guard::new(c);
        let path = "/Users/x/.local/bin/cut-test-tool";
        let open = |outbound: &str, path: &str| crate::live::register(crate::live::ConnMeta {
            network: "tcp", target: "telemetry.example.net:443".into(), outbound: outbound.into(),
            client: crate::conns::Client { path: Some(path.into()), ..Default::default() }, ..Default::default()
        });
        let (direct, proxied, other) = (open("DIRECT", path), open("node-a", path), open("DIRECT", "/Users/x/.local/bin/unrelated"));
        let t0 = Instant::now();
        g.matches_at(&Target::new("claude.ai", 443), Some(path), t0);
        assert!(!direct.is_closed(), "one visit is not enough");
        let t0 = keep_using(&g, "claude.ai", Some(path), t0);
        assert!(direct.is_closed(), "its direct connection is cut, to reconnect through the guard");
        assert!(!proxied.is_closed(), "a proxied one never showed the real address");
        assert!(!other.is_closed(), "other programs are untouched");
        let again = open("DIRECT", path);
        g.matches_at(&Target::new("claude.ai", 443), Some(path), t0 + Duration::from_secs(5));
        assert!(!again.is_closed(), "only when it starts being guarded");
        for c in [&direct, &proxied, &other, &again] { crate::live::unregister(c.id); }
    }

    #[test]
    fn a_reload_keeps_suspects_dismissals_and_visits() {
        let config = |extra: &str| {
            let mut c = GuardConfig::default();
            c.set(extra).unwrap();
            c.set(r#"claude = domains=anthropic.com, companions=datadoghq.com, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
            c
        };
        let old = Guard::new(config(r#"first = domains=first.example, policy=P, expect-ip=203.0.113.0/28"#));
        let (tool, other) = ("/Users/x/bin/reload-tool", "/Users/x/bin/reload-other");
        let t0 = Instant::now();
        keep_using(&old, "api.anthropic.com", Some(tool), t0);
        old.dismiss_suspect(other);
        let new = Guard::new(config(r#"second = domains=second.example, policy=P, expect-ip=203.0.113.0/28"#));
        new.inherit(&old, &|_| true);
        assert_eq!(new.suspects().first().map(|(_, s)| new.config.defs[s.index].name.clone()), Some("claude".into()), "the suspect stays, under its guard's new index");
        assert_eq!(new.matches_at(&Target::new("x.datadoghq.com", 443), Some(tool), t0), Some(1), "so do recent visits");
        keep_using(&new, "claude.ai.anthropic.com", Some(other), t0);
        assert_eq!(new.suspects().len(), 1, "and dismissals");
        // Confirmed: the reloaded configuration names it, so it is no suspect any more.
        let mut confirmed = GuardConfig::default();
        confirmed.set(r#"second = domains=second.example, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        confirmed.set(r#"claude = apps="exe:reload-tool", domains=anthropic.com, companions=datadoghq.com, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let after = Guard::new(confirmed);
        after.inherit(&new, &|_| true);
        assert!(after.suspects().is_empty(), "added to the guard: gone from the suspects");
        assert!(!after.status_json(&|_| Vec::new()).contains("reload-tool\",\"process"));
    }

    /// The audit's matcher and the routing decision's are separate code on purpose. They must
    /// agree on every kind of connection, or the audit closes good connections (or misses bad
    /// ones). Change one, change the other, and add the case here.
    #[test]
    fn the_audit_and_the_routing_decision_agree() {
        let mut c = GuardConfig::default();
        c.set(r#"claude = apps="exe:claude-tool,com.anthropic.claudefordesktop", domains="anthropic.com,claude.ai", companions="datadoghq.com", ips="160.79.104.0/23", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        c.set(r#"mail = apps="exe:mail-tool", ports="993", domains="mail.example", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let presets: serde_json::Value = serde_json::from_str(include_str!("../website/guard/presets.json")).unwrap();
        let list = |key: &str| presets["presets"]["muse"][key].as_array().map(|v| v.iter().map(|v| v.as_str().unwrap()).collect::<Vec<_>>().join(",")).unwrap_or_default();
        c.set(&format!("muse = domains=\"{}\", companions=\"{}\", policy=P, expect-ip=203.0.113.0/28", list("domains"), list("companions"))).unwrap();
        let g = Guard::new(c);
        let t0 = Instant::now();
        let (tool, mail, browser, other) = ("/Users/x/bin/claude-tool", "/Users/x/bin/mail-tool", "/Users/x/bin/agree-browser", "/Users/x/bin/agree-other");
        g.dismiss_suspect(browser);
        g.dismiss_suspect(other);
        // The routing decision as `Router::guard_match` makes it: the carried name, then the target.
        let route = |target: &str, name: Option<&str>, path: Option<&str>| {
            let t = Target::parse_authority(target, 443).unwrap();
            name.filter(|n| !n.eq_ignore_ascii_case(&t.host_str()))
                .and_then(|n| g.matches_at(&Target::new(n, t.port), path, t0))
                .or_else(|| g.matches_at(&t, path, t0))
        };
        let audit = |target: &str, name: Option<&str>, path: Option<&str>| {
            let meta = crate::live::ConnMeta { target: target.into(), name: name.map(Into::into),
                client: crate::conns::Client { path: path.map(Into::into), ..Default::default() }, ..Default::default() };
            g.expected_guard(&meta, t0).map(|(i, _)| i)
        };
        route("claude.ai:443", None, Some(browser)); // the browser has used Claude just now
        assert_eq!(route("static.xx.fbcdn.net:443", None, Some(browser)), Some(2), "Meta-owned resources do not depend on a recent visit");
        assert_eq!(route("accountscenter.meta.com:443", None, Some(browser)), Some(2));
        assert_eq!(route("static.xx.fbcdn.net:443", None, Some(browser)), Some(2));
        assert_eq!(route("static.xx.fbcdn.net:443", None, Some(other)), Some(2), "another browser must not disclose its IP to Meta either");
        let cases: &[(&str, Option<&str>, Option<&str>)] = &[
            ("claude.ai:443", None, None), ("api.anthropic.com:443", None, Some(other)), ("ANTHROPIC.COM.:443", None, None),
            ("notanthropic.com:443", None, None), ("160.79.104.9:443", None, None), ("160.79.106.1:443", None, None),
            ("104.18.32.47:443", Some("claude.ai"), None), ("cdn.example.org:443", Some("api.anthropic.com"), None),
            ("cdn.example.org:443", Some("cdn.example.org"), None), ("telemetry.example.net:443", None, Some(tool)),
            ("imap.example.net:993", None, Some(mail)), ("imap.example.net:443", None, Some(mail)),
            ("x.datadoghq.com:443", None, Some(browser)), ("x.datadoghq.com:443", None, Some(other)),
            ("example.org:443", None, Some(other)), ("[2001:db8::1]:443", None, None),
            // What `Router::destination` hands on (every entry point, the proxy listeners too):
            // a fake address's name with the same name in its hello, an address replaced by the
            // guarded name its hello carried, and a companion reached through a fake address.
            ("api.anthropic.com:443", Some("api.anthropic.com"), Some(other)), ("claude.ai:443", Some("claude.ai"), None),
            ("x.datadoghq.com:443", Some("x.datadoghq.com"), Some(browser)), ("x.datadoghq.com:443", Some("x.datadoghq.com"), Some(other)),
            // A domain whose hello names another guarded service: the carried name decides,
            // for the audit too (found by the property test below).
            ("claude.ai:443", Some("mail.example"), None), ("mail.example:993", Some("api.anthropic.com"), Some(mail)),
            ("accountscenter.meta.com:443", None, Some(browser)), ("auth.meta.com:443", None, None),
            ("www.instagram.com:443", None, None), ("auth.oculus.com:443", None, None),
            ("static.xx.fbcdn.net:443", None, Some(browser)), ("static.xx.fbcdn.net:443", None, Some(other)),
            ("edge.example:443", Some("accountscenter.meta.com"), Some(browser)),
            ("connect.facebook.net:443", None, Some(browser)), ("meta.com.attacker.example:443", None, None),
        ];
        for (target, name, path) in cases {
            assert_eq!(route(target, *name, *path), audit(target, *name, *path), "{target} name={name:?} path={path:?}");
        }
    }

    proptest::proptest! {
        #![proptest_config(proptest::prelude::ProptestConfig::with_cases(300))]
        /// Random sequences of connections (targets, carried names, programs, including
        /// suspects and companions as they come and go): the audit's independent judgement
        /// always names the guard the routing decision chose.
        #[test]
        fn the_audit_agrees_with_routing_on_random_connections(
            calls in proptest::collection::vec((0usize..16, proptest::option::of(0usize..8), proptest::option::of(0usize..5)), 1..40),
            dismissed in proptest::collection::vec(0usize..5, 0..3),
        ) {
            let mut c = GuardConfig::default();
            c.set(r#"claude = apps="exe:claude-tool,com.anthropic.claudefordesktop", domains="anthropic.com,claude.ai", companions="datadoghq.com", ips="160.79.104.0/23", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
            c.set(r#"mail = apps="exe:mail-tool", ports="993", domains="mail.example", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
            let g = Guard::new(c);
            let t0 = Instant::now();
            const TARGETS: [&str; 16] = ["claude.ai:443", "api.anthropic.com:443", "ANTHROPIC.COM.:443", "notanthropic.com:443", "160.79.104.9:443",
                "160.79.106.1:443", "104.18.32.47:443", "cdn.example.org:443", "telemetry.example.net:443", "imap.example.net:993",
                "imap.example.net:443", "x.datadoghq.com:443", "example.org:443", "[2001:db8::1]:443", "mail.example:993", "mail.example:443"];
            const NAMES: [&str; 8] = ["claude.ai", "api.anthropic.com", "cdn.example.org", "x.datadoghq.com", "mail.example", "example.org", "ANTHROPIC.COM", "imap.example.net"];
            const PROGRAMS: [&str; 5] = ["/Users/x/bin/claude-tool", "/Users/x/bin/mail-tool", "/Users/x/bin/prop-browser", "/Users/x/bin/prop-other", "/Users/x/bin/prop-third"];
            for d in dismissed { g.dismiss_suspect(PROGRAMS[d]); }
            for (target, name, program) in calls {
                let (target, name, path) = (TARGETS[target], name.map(|n| NAMES[n]), program.map(|p| PROGRAMS[p]));
                let t = Target::parse_authority(target, 443).unwrap();
                let routed = name.filter(|n| !n.eq_ignore_ascii_case(&t.host_str()))
                    .and_then(|n| g.matches_at(&Target::new(n, t.port), path, t0))
                    .or_else(|| g.matches_at(&t, path, t0));
                let meta = crate::live::ConnMeta { target: target.into(), name: name.map(Into::into),
                    client: crate::conns::Client { path: path.map(Into::into), ..Default::default() }, ..Default::default() };
                let audited = g.expected_guard(&meta, t0).map(|(i, _)| i);
                proptest::prop_assert_eq!(routed, audited, "{} name={:?} path={:?}", target, name, path);
            }
        }
    }

    #[test]
    fn a_node_turning_bad_closes_watch_mode_connections_too() {
        let mut c = GuardConfig::default();
        c.set(r#"claude = domains=anthropic.com, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let g = Guard::new(c);
        g.record_exit_for_test(0, "node-w", State::Verified);
        // Watch mode: the rule that chose the path stays; only `guard` says the guard carried it.
        let conn = crate::live::register(crate::live::ConnMeta {
            network: "tcp", target: "api.anthropic.com:443".into(), rule: "DOMAIN-SUFFIX,anthropic.com,P".into(),
            outbound: "node-w".into(), guard: Some("claude".into()), ..Default::default()
        });
        g.record(0, "node-w", Exit { state: State::Mismatch, ips: Vec::new(), error: None, checked: Instant::now(), asleep: crate::netstate::asleep_so_far(), checked_ms: 0 }, 0);
        assert!(conn.is_closed(), "a connection on a node whose exit turned wrong is closed");
        crate::live::unregister(conn.id);
    }

    #[test]
    fn the_audit_closes_connections_that_do_not_follow_the_guard() {
        let mut c = GuardConfig::default();
        c.set(r#"claude = apps="exe:audit-claude", domains="anthropic.com", companions="datadoghq.com", ips="160.79.104.0/23", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let g = Guard::new(c);
        let tool = "/Users/x/bin/audit-claude";
        let browser = "/Users/x/bin/audit-browser";
        g.dismiss_suspect(browser);
        let open = |target: &str, outbound: &str, guard: Option<&str>, path: Option<&str>, name: Option<&str>| crate::live::register(crate::live::ConnMeta {
            network: "tcp", target: target.into(), outbound: outbound.into(), guard: guard.map(Into::into), name: name.map(Into::into),
            client: crate::conns::Client { path: path.map(Into::into), ..Default::default() }, ..Default::default()
        });
        let good = open("api.anthropic.com:443", "node-ok", Some("claude"), Some(tool), None);
        let unguarded_domain = open("api.anthropic.com:443", "node-ok", None, Some(browser), None);
        let unguarded_name = open("160.79.104.10:443", "node-ok", None, None, Some("claude.anthropic.com"));
        let unguarded_app = open("telemetry.example.net:443", "node-ok", None, Some(tool), None);
        let guarded_direct = open("api.anthropic.com:443", "DIRECT", Some("claude"), Some(tool), None);
        let bad_exit = open("api.anthropic.com:443", "node-bad", Some("claude"), Some(tool), None);
        let unrelated = open("example.org:443", "DIRECT", None, Some(browser), None);
        let companion_before_visit = open("http-intake.logs.datadoghq.com:443", "DIRECT", None, Some(browser), None);
        g.record_exit_for_test(0, "node-bad", State::Mismatch);
        let all = [&good, &unguarded_domain, &unguarded_name, &unguarded_app, &guarded_direct, &bad_exit, &unrelated, &companion_before_visit];
        let live: Vec<_> = all.iter().map(|c| (*c).clone()).collect();
        let direct = |n: &str| n == "DIRECT";
        let t0 = Instant::now();
        let found = g.audit(&live, &direct, t0);
        let kinds: Vec<_> = found.iter().map(|v| (v.target.as_str(), v.kind, v.why)).collect();
        assert_eq!(kinds, vec![
            ("api.anthropic.com:443", "unguarded", "domain"), ("160.79.104.10:443", "unguarded", "domain"),
            ("telemetry.example.net:443", "unguarded", "app"), ("api.anthropic.com:443", "direct", "domain"),
            ("api.anthropic.com:443", "exit", "domain"),
        ]);
        assert!(!good.is_closed() && !unrelated.is_closed(), "what follows the guard, and what no guard is about, keeps going");
        assert!(unguarded_domain.is_closed() && bad_exit.is_closed());
        assert!(!companion_before_visit.is_closed(), "a shared host is not the service's by itself");
        // Once the browser uses the service, its earlier telemetry connection (DIRECT) is the
        // service's too: closed at the visit itself, before the audit comes round.
        g.matches_at(&Target::new("claude.anthropic.com", 443), Some(browser), t0);
        assert!(companion_before_visit.is_closed());
        assert!(g.audit(&live, &direct, t0 + Duration::from_secs(1)).is_empty());
        assert!(g.status_json(&|_| Vec::new()).contains(r#""violation_total":5"#));
        for c in all { crate::live::unregister(c.id); }
        assert_eq!(split_target("[2001:db8::1]:443"), ("2001:db8::1".into(), 443));
        assert_eq!(split_target("a.example:80"), ("a.example".into(), 80));
    }

    /// VM round 14: after a reload the monitor read “无法查看其他程序” until the next sweep.
    #[test]
    fn what_the_sweep_could_see_survives_a_reload() {
        let config = || { let mut c = GuardConfig::default(); c.set(r#"telegram = ips="91.108.4.0/22", policy=P, expect-ip=203.0.113.0/28"#).unwrap(); c };
        let old = Guard::new(config());
        let body = r#"{"flows":[{"udp":false,"local":"192.168.1.5:51000","remote":"91.108.4.10:443","pid":77,"path":"/Applications/T.app/Contents/MacOS/T"},{"udp":false,"local":"192.168.1.5:51001","remote":"1.1.1.1:443","pid":78,"path":"/usr/bin/x"}]}"#;
        let t0 = Instant::now();
        old.sweep_fed(body, t0).unwrap();
        old.note_own_view(30, t0);
        let before: serde_json::Value = serde_json::from_str(&old.monitor_json()).unwrap();
        let new = Guard::new(config());
        new.inherit(&old, &|_| true);
        let after: serde_json::Value = serde_json::from_str(&new.monitor_json()).unwrap();
        for key in ["processes", "sees_all", "own_processes", "fed"] { assert_eq!(after[key], before[key], "{key}"); }
        assert!(after["processes"].as_u64().unwrap_or(0) > 1 || after["own_processes"].as_u64() == Some(30));
    }

    #[test]
    fn sockets_the_app_sends_are_swept_like_the_cores_own() {
        let mut c = GuardConfig::default();
        c.set(r#"telegram = ips="91.108.4.0/22", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let g = Guard::new(c);
        let body = r#"{"flows":[{"udp":false,"local":"192.168.1.5:51000","remote":"91.108.4.10:443","pid":77,"path":"/Applications/T.app/Contents/MacOS/T"}]}"#;
        let t0 = Instant::now();
        assert!(!g.fed_recently(t0));
        assert!(g.sweep_fed(body, t0).unwrap().is_empty(), "the grace period holds here too");
        assert!(g.fed_recently(t0 + Duration::from_secs(4)), "so the core's own blind sweep stands aside");
        let leaks = g.sweep_fed(body, t0 + BYPASS_GRACE).unwrap();
        assert_eq!(leaks.len(), 1);
        assert_eq!(leaks[0].path.as_deref(), Some("/Applications/T.app/Contents/MacOS/T"));
        assert!(g.status_json(&|_| Vec::new()).contains(r#""sees_all":false"#));
        assert!(g.sweep_fed("{}", t0).is_err());
        // Once the core's own sweep sees other programs, the app's list is set aside.
        g.note_own_view(30, t0 + BYPASS_GRACE * 2);
        assert!(g.sees_for_itself(t0 + BYPASS_GRACE * 2));
        assert!(g.sweep_fed(body, t0 + BYPASS_GRACE * 2).unwrap().is_empty());
        assert!(!g.fed_recently(t0 + Duration::from_secs(60)));
    }

    #[test]
    fn sockets_leaving_without_sluice_are_found_and_leaks_named() {
        let mut c = GuardConfig::default();
        c.set(r#"telegram = apps="exe:telegram-cli", ips="91.108.4.0/22", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let mut g = Guard::new(c);
        g.fake_range = Some("198.18.0.0/15".parse().unwrap());
        let flow = |pid: i32, local: &str, remote: &str| crate::process::Flow { udp: false, local: local.parse().unwrap(), remote: remote.parse().unwrap(), pid };
        let paths = |pid: i32| Some(match pid { 10 => "/opt/tg/telegram-cli", 11 => "/Applications/Other.app/Contents/MacOS/Other", _ => "/usr/bin/x" }.to_string());
        let flows = [
            flow(10, "192.168.1.5:50000", "149.154.167.51:443"),  // the guarded program, straight out
            flow(11, "192.168.1.5:50001", "91.108.4.10:443"),     // any program, to Telegram's addresses
            flow(11, "192.168.1.5:50002", "93.184.216.34:443"),   // unrelated program, unrelated address
            flow(11, "192.168.1.5:50003", "198.18.0.7:443"),      // a fake address: Sluice's
            flow(11, "192.168.1.5:50004", "192.168.1.1:80"),      // the local network
            flow(11, "127.0.0.1:50005", "127.0.0.1:6152"),        // to Sluice's proxy
            flow(10, "198.18.0.1:50006", "149.154.167.51:443"),   // carried through the tunnel
            flow(10, "198.18.0.1:50008", "149.154.167.51:443"),   // through the tunnel of a core before a restart
            flow(10, "[fdfe:dcba:9876::1]:50009", "[2001:67c:4e8:f004::9]:443"), // IPv6 into the tunnel, not carried
            flow(99, "192.168.1.5:50007", "149.154.167.51:443"),  // Sluice itself
        ];
        let carried: std::collections::HashSet<(bool, u16)> = [(false, 50006)].into();
        let t0 = Instant::now();
        assert!(g.sweep(&flows, &carried, 99, true, &paths, t0).is_empty(), "nothing counts before the grace period");
        let found = g.sweep(&flows, &carried, 99, true, &paths, t0 + BYPASS_GRACE);
        let mut leaks: Vec<_> = found.iter().map(|b| (b.pid, b.remote.to_string(), b.index)).collect();
        leaks.sort();
        assert_eq!(leaks, vec![(10, "149.154.167.51:443".into(), Some(0)), (11, "91.108.4.10:443".into(), Some(0))]);
        assert!(g.sweep(&flows, &carried, 99, true, &paths, t0 + BYPASS_GRACE * 2).is_empty(), "each socket is counted once");
        let status = g.status_json(&|_| Vec::new());
        assert!(status.contains(r#""remote":"93.184.216.34:443""#), "other bypasses are listed apart: {status}");
        assert!(status.contains(r#""sees_all":true"#));
        // A socket that closes before the grace period never counts.
        let short = [flow(10, "192.168.1.5:50100", "149.154.167.51:443")];
        g.sweep(&short, &carried, 99, true, &paths, t0);
        g.sweep(&[], &carried, 99, true, &paths, t0 + Duration::from_secs(1));
        assert!(g.sweep(&short, &carried, 99, true, &paths, t0 + BYPASS_GRACE).is_empty(), "it starts over when it reappears");
        assert!(!leaves_for_internet("100.100.1.1".parse().unwrap(), None), "carrier-grade NAT and Tailscale stay local");
        assert!(!leaves_for_internet("fe80::1".parse().unwrap(), None));
        assert!(!leaves_for_internet("::7f00:1".parse().unwrap(), None), "127.0.0.1 in the IPv4-compatible form is this Mac");
        assert!(!leaves_for_internet("::c0a8:101".parse().unwrap(), None), "and 192.168.1.1 the local network");
        assert!(leaves_for_internet("2001:4860::1".parse().unwrap(), None));
    }

    /// 2026-11-25: Surge's TUN held 198.18.0.1 like Sluice's. A socket bound there is only
    /// Sluice's when no other interface holds that address; otherwise only carried ones are.
    #[test]
    fn a_tunnel_address_another_interface_holds_is_not_proof_of_sluice() {
        let mut c = GuardConfig::default();
        c.set(r#"telegram = apps="exe:telegram-cli", ips="91.108.4.0/22", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let mut g = Guard::new(c);
        g.fake_range = Some("198.18.0.0/15".parse().unwrap());
        let flow = |port: u16| crate::process::Flow { udp: false, local: format!("198.18.0.1:{port}").parse().unwrap(), remote: "149.154.167.51:443".parse().unwrap(), pid: 10 };
        let paths = |_: i32| Some("/opt/tg/telegram-cli".to_string());
        let carried: std::collections::HashSet<(bool, u16)> = [(false, 50006)].into();
        let t0 = Instant::now();
        let flows = [flow(50006), flow(50008)];
        g.sweep(&flows, &carried, 99, true, &paths, t0);
        assert!(g.sweep(&flows, &carried, 99, true, &paths, t0 + BYPASS_GRACE).is_empty(), "only Sluice's tunnel holds the address");
        g.note_tunnel_addresses_elsewhere(["198.18.0.1".parse().unwrap()].into());
        let flows = [flow(50006), flow(50010)];
        g.sweep(&flows, &carried, 99, true, &paths, t0 + BYPASS_GRACE * 2);
        let found = g.sweep(&flows, &carried, 99, true, &paths, t0 + BYPASS_GRACE * 3);
        assert_eq!(found.iter().map(|b| b.remote.to_string()).collect::<Vec<_>>(), ["149.154.167.51:443"], "the uncarried one went out another tunnel");
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn apps_signed_by_the_vendor_are_the_service() {
        let app = "/Applications/Claude.app/Contents/MacOS/Claude";
        if !std::path::Path::new(app).exists() { return; }
        assert_eq!(team_identifier("/Applications/Claude.app").as_deref(), Some("Q6L2SF6YDW"));
        assert_eq!(team_identifier("/bin/ls"), None, "Apple's own code carries no Team ID");
        let mut c = GuardConfig::default();
        c.set(r#"claude = teams=q6l2sf6ydw, domains=claude.ai, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let g = Guard::new(c);
        assert_eq!(g.matches(&Target::new("sentry.example.net", 443), Some(app)), Some(0));
        assert_eq!(g.matches(&Target::new("sentry.example.net", 443), Some("/bin/ls")), None);
        // Another developer's signed app using the service is a third party, not a suspect.
        let other = "/Applications/Telegram.app/Contents/MacOS/Telegram";
        if team_identifier("/Applications/Telegram.app").is_some() {
            g.matches(&Target::new("claude.ai", 443), Some(other));
            assert!(g.suspects().is_empty(), "a program signed by another developer is not suspected");
        }
    }

    #[test]
    fn scripts_run_by_an_interpreter_are_named_by_their_package() {
        let args = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(script_from_arguments(&args(&["node", "--no-warnings", "/opt/homebrew/lib/node_modules/@google/gemini-cli/bundle/gemini.js"])),
                   Some("npm:@google/gemini-cli".into()));
        assert_eq!(script_from_arguments(&args(&["node", "/usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js"])), Some("npm:@anthropic-ai/claude-code".into()));
        assert_eq!(script_from_arguments(&args(&["python3", "-u", "/Users/x/tools/fetch.py"])), Some("script:fetch".into()));
        assert_eq!(script_from_arguments(&args(&["node"])), None, "a REPL runs no script");
        assert_eq!(script_identity("/usr/bin/curl", 1), None, "only interpreters");
        assert_eq!(interpreter_name("python3.12"), "python");
        assert_eq!(interpreter_name("Python"), "python");
        assert_eq!(interpreter_name("ruby3.3"), "ruby");
        assert_eq!(interpreter_name("claude"), "claude");
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn reads_this_process_arguments() {
        let own = process_arguments(std::process::id() as i32).expect("own argv");
        assert_eq!(own.first().map(|a| a.rsplit('/').next().unwrap_or(a).to_string()), std::env::current_exe().ok().and_then(|p| p.file_name().map(|n| n.to_string_lossy().into_owned())));
    }

    #[test]
    fn address_ranges_and_read_names_are_guarded() {
        let mut c = GuardConfig::default();
        c.set(r#"telegram = apps=org.telegram.desktop, ips="91.108.4.0/22,2001:b28:f23d::/48", policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        c.set(r#"chatgpt = domains=chatgpt.com, companions=statsigapi.net, policy=P, expect-ip=203.0.113.0/28"#).unwrap();
        let g = Guard::new(c);
        assert_eq!(g.matches(&Target::new("91.108.4.17", 443), None), Some(0), "a Telegram address from any program");
        assert_eq!(g.matches(&Target::new("2001:b28:f23d::a", 443), None), Some(0));
        assert_eq!(g.matches(&Target::new("91.108.9.1", 443), None), None);
        assert!(g.names_guarded("chatgpt.com") && g.names_guarded("ab.chatgpt.com") && g.names_guarded("events.statsigapi.net"));
        assert!(!g.names_guarded("example.com"));
        assert!(GuardConfig::default().set(r#"x = ips=0.0.0.0/4, policy=P, expect-ip=203.0.113.1"#).is_err(), "too wide");
        assert!(GuardConfig::default().set(r#"x = ips=91.108.4.0/22, policy=P, expect-ip=203.0.113.1"#).is_ok(), "ranges alone are enough");
    }

    #[test]
    fn judges_every_way_an_exit_can_be_wrong() {
        let d = def();
        let ok: IpAddr = "203.0.113.7".parse().unwrap();
        let other: IpAddr = "198.51.100.4".parse().unwrap();
        let real: IpAddr = "192.0.2.50".parse().unwrap();
        assert_eq!(judge(&d, &[Ok(ok), Ok(ok), Ok(ok)], &[real]).0, State::Verified);
        assert_eq!(judge(&d, &[Ok(other), Ok(other), Ok(other)], &[real]).0, State::Mismatch);
        assert_eq!(judge(&d, &[Ok(ok), Ok("203.0.113.8".parse().unwrap()), Ok(ok)], &[real]).0, State::Unstable,
                   "two allowed addresses still mean the exit rotates");
        assert_eq!(judge(&d, &[Ok(real), Ok(real), Ok(real)], &[real]).0, State::Leak);
        assert_eq!(judge(&d, &[Ok(ok), Ok(real), Ok(ok)], &[real]).0, State::Leak, "one leaking sample is a leak");
        assert_eq!(judge(&d, &[Err("x".into()), Err("y".into())], &[]).0, State::Failed);
        assert_eq!(judge(&d, &[Ok(ok), Err("y".into()), Err("z".into())], &[]).0, State::Failed, "one answer is not enough");
        assert_eq!(judge(&d, &[Ok(ok), Ok(ok), Err("z".into())], &[]).0, State::Verified);
        assert_eq!(judge(&d, &vec![Ok("2001:db8::9".parse().unwrap()); 3], &[]).0, State::Verified);
    }

    #[test]
    fn reads_trace_json_and_plain_answers() {
        assert_eq!(parse_answer(b"fl=1\nh=chatgpt.com\nip=203.0.113.7\nts=1\nloc=US\n").unwrap().to_string(), "203.0.113.7");
        assert_eq!(parse_answer(br#"{"ip":"2001:db8::1"}"#).unwrap().to_string(), "2001:db8::1");
        assert_eq!(parse_answer(b"198.51.100.4\n").unwrap().to_string(), "198.51.100.4");
        assert!(parse_answer(b"<html>blocked</html>").is_err());
    }

    #[test]
    fn recognises_apps_own_encrypted_dns() {
        for (host, port) in [("dns.google", 443), ("chrome.cloudflare-dns.com", 443), ("abc123.dns.nextdns.io", 443), ("1.1.1.1", 443),
                             ("2606:4700:4700::1111", 443), ("dns.example", 853), ("203.0.113.9", 853)] {
            let target = Target::parse_authority(&format!("{}:{port}", if host.contains(':') { format!("[{host}]") } else { host.into() }), port).unwrap();
            assert!(encrypted_dns(&target).is_some(), "{host}:{port}");
        }
        for (host, port) in [("dns.google", 53), ("chatgpt.com", 443), ("1.1.1.1", 80), ("notcloudflare-dns.com", 443)] {
            assert!(encrypted_dns(&Target::new(host, port)).is_none(), "{host}:{port}");
        }
    }

    #[test]
    fn ports_limit_app_matches_only() {
        let mut c = GuardConfig::default();
        c.set("mail = apps=com.apple.webkit.networking, domains=openai.com, ports=\"80,443\", policy=P, expect-ip=203.0.113.7").unwrap();
        assert_eq!(c.defs[0].ports, [80, 443]);
        assert!(GuardConfig::default().set("m = domains=x.com, ports=443, policy=P, expect-ip=1.2.3.4").is_err(), "ports needs apps");
        assert!(GuardConfig::default().set("m = apps=a, ports=0, policy=P, expect-ip=1.2.3.4").is_err());
        let g = Guard::new(c);
        g.bundles.lock().insert("/x/WebKit.Networking".into(), Some("com.apple.webkit.networking".into()));
        assert_eq!(g.matches(&Target::new("pixel.mailer.example", 443), Some("/x/WebKit.Networking")), Some(0));
        assert_eq!(g.matches(&Target::new("imap.mail.example", 993), Some("/x/WebKit.Networking")), None, "IMAP stays out");
        assert_eq!(g.matches(&Target::new("openai.com", 993), None), Some(0), "domains match on any port");
    }

    #[test]
    fn finds_the_outer_bundle_identifier() {
        let root = std::env::temp_dir().join(format!("sluice-guard-{}", std::process::id()));
        let helper = root.join("Outer.app/Contents/Frameworks/Inner Helper.app/Contents/MacOS");
        std::fs::create_dir_all(&helper).unwrap();
        let mut dict = plist::Dictionary::new();
        dict.insert("CFBundleIdentifier".into(), "Test.Outer.App".into());
        plist::Value::Dictionary(dict).to_file_binary(root.join("Outer.app/Contents/Info.plist")).unwrap();
        let path = helper.join("Inner Helper");
        assert_eq!(bundle_identifier(path.to_str().unwrap()).as_deref(), Some("test.outer.app"));
        assert_eq!(bundle_identifier("/usr/bin/curl"), None);
        let xpc = root.join("WebKit.framework/XPCServices/Net.xpc/Contents/MacOS");
        std::fs::create_dir_all(&xpc).unwrap();
        let mut dict = plist::Dictionary::new();
        dict.insert("CFBundleIdentifier".into(), "com.apple.WebKit.Networking".into());
        plist::Value::Dictionary(dict).to_file_xml(root.join("WebKit.framework/XPCServices/Net.xpc/Contents/Info.plist")).unwrap();
        assert_eq!(bundle_identifier(xpc.join("Net").to_str().unwrap()).as_deref(), Some("com.apple.webkit.networking"),
                   "an XPC service outside any app: the WebKit network process for Safari and Mail");
        std::fs::remove_dir_all(root).ok();
    }
}
