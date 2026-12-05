//! Whether this Mac can reach the internet right now: the one answer that every background
//! job (subscription, rule-set and database downloads, group health checks, egress guard exit
//! checks) and the app go by.
//!
//! Without it each job decided for itself, on its own clock, and counted a failure caused by
//! a missing network as a failure of what it fetched. On waking from sleep they all came due
//! at the same moment, before the interface had an address, and each failure became its own
//! notice ("update timed out", "exit not verified"), then its own "recovered".
//!
//! The state, after each change of the physical network (another interface or router, or a
//! wake from sleep, which starts a new `generation`):
//! - `Offline`: no physical interface with a router.
//! - `Connected`: an interface and a router, but nothing has proved the internet works yet.
//! - `Online`: a connection to a public address succeeded since the change. Sluice's own
//!   connections count (`note_success`, from `util`); with none, the monitor opens a TCP
//!   connection to a few public resolvers on port 443 itself.
//! - `Unknown`: the monitor is not running (tests, the CLI) or the store cannot be read.
//!
//! Background work runs only when the network is `settled` (`ready`): online, or connected
//! for longer than `SETTLE` without proof (a network that blocks the probe addresses must not
//! stop every update for good), and never during a dark wake. A failure is the network's, not
//! the resource's (`Attempt::disrupted`), when the network was not settled when it started,
//! changed while it ran, or the error itself says this Mac has no usable route.
use parking_lot::Mutex;
use std::net::{IpAddr, SocketAddr};
use std::time::{Duration, Instant};

/// A sleep at least this long counts as a wake: connections are renewed, the network is
/// proven again before background work resumes.
pub const WAKE_RENEWAL: Duration = Duration::from_secs(20);
/// How long a connected network without proof keeps background work waiting.
pub const SETTLE: Duration = Duration::from_secs(60);
/// Public addresses the monitor connects to (TCP 443) when nothing else has proved the
/// network: one reachable from mainland China, two from elsewhere. Only the TCP handshake.
const PROBES: [&str; 3] = ["223.5.5.5", "1.1.1.1", "8.8.8.8"];
const PROBE_TIMEOUT: Duration = Duration::from_secs(3);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State { Unknown, Offline, Connected, Online }

impl State {
    pub fn name(self) -> &'static str {
        match self { State::Unknown => "unknown", State::Offline => "offline", State::Connected => "connected", State::Online => "online" }
    }
}

/// The state machine, apart from the clocks and the store so tests can drive it.
#[derive(Debug)]
struct Machine {
    /// The monitor was started: until its first reading the network is not yet known to work.
    expected: bool,
    watched: bool,
    state: State,
    generation: u64,
    /// The last reading: `None` before the first one and after a wake.
    signature: Option<Option<String>>,
    since: Instant,
    asleep: Duration,
    woke: bool,
    last_success: Option<Instant>,
    /// Consecutive probes that found nothing, for the backoff.
    probes_failed: u32,
    next_probe: Instant,
    probing: bool,
}

impl Machine {
    fn new(now: Instant, asleep: Duration) -> Self {
        Machine { expected: false, watched: false, state: State::Unknown, generation: 0, signature: None, since: now, asleep, woke: false,
                  last_success: None, probes_failed: 0, next_probe: now, probing: false }
    }

    /// A monitor starts: until its first reading the network is not known. After an earlier
    /// monitor ended (its runtime shut down) nothing watched meanwhile, so the last state and
    /// reading do not carry over, and a probe that ended with that runtime no longer counts.
    fn start_watching(&mut self, now: Instant) {
        self.expected = true;
        self.watched = false;
        self.signature = None;
        self.probing = false;
        self.enter(State::Unknown, now);
    }

    fn enter(&mut self, state: State, now: Instant) {
        self.state = state;
        self.since = now;
        self.probes_failed = 0;
        self.next_probe = now;
    }

    /// A sleep long enough since the last reading: a new generation that has to prove the
    /// network again. True when it woke.
    fn observe_clock(&mut self, asleep: Duration, now: Instant) -> bool {
        let slept = asleep.saturating_sub(self.asleep);
        self.asleep = self.asleep.max(asleep);
        if slept < WAKE_RENEWAL { return false; }
        self.generation += 1;
        self.woke = true;
        // Read the store again: the interface may come back with another router or none.
        self.signature = None;
        if self.watched { self.enter(State::Connected, now); }
        true
    }

    /// A reading of the physical network (`Some(None)` without a router; `None` when the
    /// store could not be read: the network is then unknown, not gone, and nothing changes).
    /// True when the state or generation changed.
    fn observe_network(&mut self, reading: Option<Option<String>>, now: Instant) -> bool {
        let Some(signature) = reading else { return false };
        let first = !self.watched;
        self.watched = true;
        let previous = self.signature.replace(signature.clone());
        if previous.as_ref() == Some(&signature) { return false; }
        // The first reading after a wake, which already started a generation.
        let after_wake = previous.is_none() && !first;
        if !after_wake { self.generation += 1; }
        match signature {
            None => self.enter(State::Offline, now),
            Some(_) if after_wake && self.state == State::Connected => {}
            Some(_) => self.enter(State::Connected, now),
        }
        true
    }

    /// A connection to a public address succeeded. True when that proved the network.
    fn observe_success(&mut self, now: Instant) -> bool {
        self.last_success = Some(now);
        if self.state != State::Connected { return false; }
        self.enter(State::Online, now);
        true
    }

    /// Whether the monitor should probe now.
    fn wants_probe(&self, now: Instant) -> bool { self.state == State::Connected && !self.probing && now >= self.next_probe }

    fn probe_failed(&mut self, now: Instant) {
        self.probing = false;
        self.probes_failed = self.probes_failed.saturating_add(1);
        let wait = 2u64.saturating_pow(self.probes_failed.min(4)).min(15);
        self.next_probe = now + Duration::from_secs(wait);
    }

    fn settled(&self, now: Instant) -> bool {
        match self.state {
            // Before the monitor's first reading; without a monitor nothing waits, and a
            // store that never reads must not stop updates for good.
            State::Unknown => !self.expected || now.duration_since(self.since) >= SETTLE,
            State::Online => true,
            State::Connected => now.duration_since(self.since) >= SETTLE,
            State::Offline => false,
        }
    }
}

struct Shared { machine: Machine, dark: Option<(Instant, bool)> }

fn shared() -> &'static Mutex<Shared> {
    static SHARED: std::sync::OnceLock<Mutex<Shared>> = std::sync::OnceLock::new();
    SHARED.get_or_init(|| Mutex::new(Shared { machine: Machine::new(Instant::now(), asleep_so_far()), dark: None }))
}

/// Reads the sleep clock first, so a job asking right after a wake never sees the state from
/// before it, even when the monitor has not ticked yet.
fn with_machine<T>(f: impl FnOnce(&mut Machine, Instant) -> T) -> T {
    let now = Instant::now();
    let asleep = asleep_so_far();
    let mut shared = shared().lock();
    if shared.machine.observe_clock(asleep, now) { publish(&shared.machine); }
    f(&mut shared.machine, now)
}

pub fn state() -> State { with_machine(|m, _| m.state) }

/// Starts with each change of the physical network and each wake.
pub fn generation() -> u64 { with_machine(|m, _| m.generation) }

/// Whether background network work may run now: the network is settled and this is not a
/// dark wake (Power Nap), when nobody is waiting for it.
pub fn ready() -> bool { background_ready(with_machine(|m, now| m.settled(now)), dark) }

fn background_ready(settled: bool, dark: impl FnOnce() -> bool) -> bool { settled && !dark() }

/// Waits until `ready`.
pub async fn wait_ready() {
    while !ready() { tokio::time::sleep(Duration::from_secs(1)).await; }
}

/// A random 0–5 s wait, so jobs that waited for the network do not all start at once.
/// None without the monitor: nothing waited then.
pub fn stagger() -> Duration {
    if !with_machine(|m, _| m.watched) { return Duration::ZERO; }
    Duration::from_millis(rand::random::<u64>() % 5000)
}

/// The JSON the API and the `connectivity` event carry.
pub fn status_json() -> serde_json::Value {
    let dark = dark();
    with_machine(|m, now| serde_json::json!({
        "state": m.state.name(), "generation": m.generation, "settled": m.settled(now), "dark_wake": dark,
        "seconds": now.duration_since(m.since).as_secs(), "woke": m.woke,
    }))
}

fn publish(m: &Machine) {
    crate::live::publish("connectivity", &format!("{{\"state\":\"{}\",\"generation\":{}}}", m.state.name(), m.generation));
}

/// One of Sluice's own connections reached `addr`. A public address proves the network.
pub fn note_success(addr: &SocketAddr) {
    if !is_public(addr.ip()) { return; }
    let mut shared = shared().lock();
    if shared.machine.observe_success(Instant::now()) {
        log::info!("network online (generation {})", shared.machine.generation);
        publish(&shared.machine);
    }
}

fn is_public(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => !(v4.is_loopback() || v4.is_private() || v4.is_link_local() || v4.is_unspecified()
            || v4.is_broadcast() || (v4.octets()[0] == 100 && v4.octets()[1] & 0xc0 == 64) || v4.octets()[0] == 198 && v4.octets()[1] & 0xfe == 18),
        IpAddr::V6(v6) => !(v6.is_loopback() || v6.is_unspecified() || (v6.segments()[0] & 0xfe00) == 0xfc00 || (v6.segments()[0] & 0xffc0) == 0xfe80),
    }
}

/// One piece of network work, to tell afterwards whether its failure was the network's.
#[derive(Clone, Copy, Debug)]
pub struct Attempt { generation: u64, settled: bool }

impl Attempt {
    pub fn begin() -> Self { with_machine(|m, now| Attempt { generation: m.generation, settled: m.settled(now) }) }

    /// The network was not settled when this began, has changed since, or is not settled now.
    pub fn disrupted(&self) -> bool {
        #[cfg(test)]
        if NETWORK_DOWN.try_with(|_| ()).is_ok() { return true; }
        with_machine(|m, now| !self.settled || m.generation != self.generation || !m.settled(now))
    }

    /// Whether `error` is the network's rather than the resource's.
    pub fn network_caused(&self, error: &anyhow::Error) -> bool { self.disrupted() || local_network_error(error) }

    /// `error`, marked as the network's when it is (`problem::Code::NetworkNotReady`, which
    /// `problem::classify` puts before any other code in the chain).
    pub fn tag(&self, error: anyhow::Error) -> anyhow::Error {
        if !self.network_caused(&error) || is_network(&error) { return error; }
        anyhow::Error::new(crate::problem::Cause::new(crate::problem::Code::NetworkNotReady, "the network is not ready").wrapping(error))
    }
}

#[cfg(test)]
tokio::task_local! { static NETWORK_DOWN: (); }

/// Runs `future` as if the network had not come back yet: every `Attempt` is disrupted.
#[cfg(test)]
pub async fn with_network_down<T>(future: impl std::future::Future<Output = T>) -> T { NETWORK_DOWN.scope((), future).await }

/// Errors that say this Mac itself has no usable route or address, whatever the server.
fn local_network_error(error: &anyhow::Error) -> bool {
    error.chain().any(|e| e.downcast_ref::<std::io::Error>().is_some_and(|io| {
        use std::io::ErrorKind::*;
        matches!(io.kind(), NetworkUnreachable | NetworkDown | AddrNotAvailable)
    }))
}

/// Whether `error` was marked as the network's (`Attempt::tag`).
pub fn is_network(error: &anyhow::Error) -> bool {
    crate::problem::classify(error).0 == crate::problem::Code::NetworkNotReady
}

/// The monitor task and the runtime it runs on.
struct Monitor { runtime: tokio::runtime::Id, task: tokio::task::JoinHandle<()> }

/// Keeps one live task from `make` in `slot`, on the current runtime. True when it started one.
fn ensure_running<F>(slot: &Mutex<Option<Monitor>>, make: impl FnOnce() -> F) -> bool
where F: std::future::Future<Output = ()> + Send + 'static {
    let runtime = tokio::runtime::Handle::current();
    let mut slot = slot.lock();
    if let Some(running) = slot.as_ref() {
        // Ended with its runtime (the system extension builds a new one for each start): start again.
        if running.runtime == runtime.id() && !running.task.is_finished() { return false; }
        // Still running on another runtime: this one takes over, so one task feeds the state.
        running.task.abort();
    }
    *slot = Some(Monitor { runtime: runtime.id(), task: runtime.spawn(make()) });
    true
}

/// Watches the physical network once a second, and proves it after each change. One task on
/// the calling runtime: a second call there starts nothing, and a runtime built after the
/// last one shut down (the system extension's next start) gets its own.
pub fn spawn_monitor() {
    static MONITOR: Mutex<Option<Monitor>> = Mutex::new(None);
    ensure_running(&MONITOR, || {
        // At once, not with the first reading: work started meanwhile has to wait for it.
        with_machine(|m, now| m.start_watching(now));
        watch()
    });
}

/// The monitor loop: a reading every second, a probe when the network is not yet proven.
async fn watch() {
    loop {
        let reading = tokio::task::spawn_blocking(|| crate::policy::read_physical_network().map(|n| signature(&n))).await.ok().flatten();
        let probe = {
            let now = Instant::now();
            let asleep = asleep_so_far();
            let mut shared = shared().lock();
            let woke = shared.machine.observe_clock(asleep, now);
            let changed = shared.machine.observe_network(reading, now);
            if woke || changed {
                let m = &shared.machine;
                log::info!("network {} (generation {}{})", m.state.name(), m.generation, if woke { ", after sleep" } else { "" });
                publish(m);
            }
            let wants = shared.machine.wants_probe(now);
            if wants { shared.machine.probing = true; }
            wants.then_some(shared.machine.generation)
        };
        if let Some(generation) = probe {
            tokio::spawn(async move {
                let reached = probe_once().await;
                let mut shared = shared().lock();
                if shared.machine.generation != generation { shared.machine.probing = false; return; }
                if reached { shared.machine.probing = false; } else { shared.machine.probe_failed(Instant::now()); }
            });
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
}

/// Interface and routers of the primary physical service; `None` without an IPv4 router or
/// usable IPv6 (an IPv6 router alone, with no address beyond link-local, carries nothing).
fn signature(network: &crate::policy::PhysicalNetwork) -> Option<String> {
    if network.interface.is_empty() || (network.router.is_none() && !crate::ipv6net::usable(network)) { return None; }
    let mut dns = network.dns.clone();
    dns.sort(); dns.dedup();
    Some(format!("{}|{:?}|{:?}|{:?}", network.interface, network.router, network.router6, dns))
}

/// A TCP handshake with any of `PROBES` (success reaches `note_success` through `util`).
async fn probe_once() -> bool {
    let mut attempts = tokio::task::JoinSet::new();
    for host in PROBES {
        attempts.spawn(async move { tokio::time::timeout(PROBE_TIMEOUT, crate::util::connect_tcp(host, 443)).await.is_ok_and(|r| r.is_ok()) });
    }
    while let Some(result) = attempts.join_next().await {
        if result.unwrap_or(false) { return true; }
    }
    false
}

/// Time this machine has spent asleep since boot. `Instant` (and every timeout built on it)
/// stops while the Mac sleeps, so pooled sessions, DoH connections and cached answers look
/// as fresh after a night asleep as they were at bedtime; this clock tells the two apart.
pub fn asleep_so_far() -> Duration {
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    {
        let read = |clock| {
            let mut t = libc::timespec { tv_sec: 0, tv_nsec: 0 };
            // SAFETY: `t` is a valid timespec for the call to fill.
            unsafe { libc::clock_gettime(clock, &mut t) };
            Duration::new(t.tv_sec as u64, t.tv_nsec as u32)
        };
        // macOS: CLOCK_MONOTONIC_RAW keeps counting through sleep, CLOCK_UPTIME_RAW does not.
        #[cfg(target_os = "macos")]
        let (with_sleep, without) = (libc::CLOCK_MONOTONIC_RAW, libc::CLOCK_UPTIME_RAW);
        #[cfg(target_os = "linux")]
        let (with_sleep, without) = (libc::CLOCK_BOOTTIME, libc::CLOCK_MONOTONIC);
        // Read the clock without sleep first, so a tick between the two never goes negative.
        let awake = read(without);
        read(with_sleep).saturating_sub(awake)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    { Duration::ZERO }
}

/// Whether the time asleep grew enough between two readings to count as a wake.
pub fn woke_from_sleep(before: Duration, now: Duration) -> Option<Duration> {
    let slept = now.saturating_sub(before);
    (slept >= WAKE_RENEWAL).then_some(slept)
}

/// A dark wake: the Mac woke for maintenance (Power Nap) without the display. Read from the
/// power manager at most once a second; false when it cannot be read.
pub fn dark() -> bool {
    let now = Instant::now();
    if let Some((at, dark)) = shared().lock().dark { if now.duration_since(at) < Duration::from_secs(1) { return dark; } }
    let dark = power::dark_wake();
    shared().lock().dark = Some((now, dark));
    dark
}

// Unit tests exercise the state machine with explicit inputs. The host's idle
// display/Power Nap state must not suspend unrelated loopback fixtures.
#[cfg(test)]
mod power {
    pub fn dark_wake() -> bool { false }
}

#[cfg(all(target_os = "macos", not(test)))]
mod power {
    use std::ffi::c_void;
    type CFRef = *const c_void;
    const UTF8: u32 = 0x0800_0100;
    /// `kIOPMSystemCapabilityGraphics`: the display is up, so someone is at the Mac.
    const GRAPHICS: i64 = 0x2;
    const SINT64: isize = 4;

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFRelease(cf: CFRef);
        fn CFGetTypeID(cf: CFRef) -> usize;
        fn CFNumberGetTypeID() -> usize;
        fn CFNumberGetValue(number: CFRef, kind: isize, value: *mut c_void) -> u8;
        fn CFStringCreateWithBytes(alloc: CFRef, bytes: *const u8, length: isize, encoding: u32, external: u8) -> CFRef;
    }
    #[link(name = "IOKit", kind = "framework")]
    extern "C" {
        fn IOServiceMatching(name: *const std::os::raw::c_char) -> CFRef;
        fn IOServiceGetMatchingService(port: u32, matching: CFRef) -> u32;
        fn IORegistryEntryCreateCFProperty(entry: u32, key: CFRef, alloc: CFRef, options: u32) -> CFRef;
        fn IOObjectRelease(object: u32) -> i32;
    }

    /// `IOPMrootDomain`'s "System Capabilities" without the graphics bit.
    pub fn dark_wake() -> bool {
        let key = "System Capabilities";
        // SAFETY: the matching dictionary is consumed by IOServiceGetMatchingService; the
        // service, key and property are owned here and each released once.
        unsafe {
            let matching = IOServiceMatching(c"IOPMrootDomain".as_ptr());
            if matching.is_null() { return false; }
            let service = IOServiceGetMatchingService(0, matching);
            if service == 0 { return false; }
            let name = CFStringCreateWithBytes(std::ptr::null(), key.as_ptr(), key.len() as isize, UTF8, 0);
            let value = if name.is_null() { std::ptr::null() } else { IORegistryEntryCreateCFProperty(service, name, std::ptr::null(), 0) };
            if !name.is_null() { CFRelease(name); }
            IOObjectRelease(service);
            if value.is_null() { return false; }
            let mut capabilities: i64 = 0;
            let read = CFGetTypeID(value) == CFNumberGetTypeID() && CFNumberGetValue(value, SINT64, &mut capabilities as *mut i64 as *mut c_void) != 0;
            CFRelease(value);
            read && capabilities != 0 && capabilities & GRAPHICS == 0
        }
    }
}

#[cfg(all(not(target_os = "macos"), not(test)))]
mod power {
    pub fn dark_wake() -> bool { false }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn isolated_background_work_does_not_wait_for_the_hosts_display() {
        assert!(!dark(), "unit tests must not read the host's Power Nap state");
        tokio::time::timeout(Duration::from_millis(50), wait_ready()).await.expect("isolated background work was suspended");
        assert!(background_ready(true, || false));
        assert!(!background_ready(true, || true), "real dark wake still suspends background work");
        assert!(!background_ready(false, || false));
        assert!(!background_ready(false, || true));
        assert!(!background_ready(false, || panic!("unsettled work must not query host power")));
    }

    /// Stands in for the monitor loop: never reads this Mac's network or probes.
    async fn idle() { std::future::pending::<()>().await }

    /// Like the system extension's: a multi-thread runtime of its own, in this process.
    fn runtime() -> tokio::runtime::Runtime {
        tokio::runtime::Builder::new_multi_thread().worker_threads(1).enable_all().build().unwrap()
    }

    #[test]
    fn each_runtime_gets_its_own_monitor() {
        let slot = Mutex::new(None);
        let first = runtime();
        first.block_on(async {
            assert!(ensure_running(&slot, idle));
            assert!(!ensure_running(&slot, idle), "a second call on the same runtime starts nothing");
        });
        assert_eq!(first.metrics().num_alive_tasks(), 1);
        first.shutdown_timeout(Duration::from_secs(2));
        assert!(slot.lock().as_ref().is_some_and(|m: &Monitor| m.task.is_finished()), "the task ends with its runtime");
        // The system extension builds a new runtime in the same process for each start.
        let second = runtime();
        second.block_on(async {
            assert!(ensure_running(&slot, idle), "the next runtime starts its own monitor");
            assert!(!ensure_running(&slot, idle));
        });
        assert_eq!(second.metrics().num_alive_tasks(), 1);
    }

    #[test]
    fn a_new_runtime_takes_over_from_one_still_running() {
        let slot = Mutex::new(None);
        let (old, new) = (runtime(), runtime());
        old.block_on(async { assert!(ensure_running(&slot, idle)); });
        new.block_on(async { assert!(ensure_running(&slot, idle)); });
        assert_eq!(new.metrics().num_alive_tasks(), 1);
        let deadline = Instant::now() + Duration::from_secs(5);
        while old.metrics().num_alive_tasks() > 0 && Instant::now() < deadline { std::thread::sleep(Duration::from_millis(10)); }
        assert_eq!(old.metrics().num_alive_tasks(), 0, "never two monitors feeding the one state");
    }

    #[test]
    fn a_new_monitor_proves_the_network_again() {
        let t = Instant::now();
        let mut m = Machine::new(t, Duration::ZERO);
        m.start_watching(t);
        m.observe_network(net("en0|a"), t);
        m.observe_success(t);
        m.probing = true; // the old runtime ended mid-probe
        let generation = m.generation;
        m.start_watching(at(t, 300));
        assert!(!m.settled(at(t, 300)), "nothing watched the network while no monitor ran");
        assert!(m.observe_network(net("en0|a"), at(t, 301)), "the same network is read afresh");
        assert_eq!(m.state, State::Connected);
        assert!(m.generation > generation, "work begun before the gap counts as disrupted");
        assert!(m.wants_probe(at(t, 301)), "a probe lost with the old runtime does not block new ones");
    }

    /// A process-wide "started" flag outlives the runtime its task ran on (the system
    /// extension builds a new one in the same process for each start).
    #[test]
    fn no_process_flag_guards_a_runtime_task() {
        fn files(dir: &std::path::Path, out: &mut Vec<std::path::PathBuf>) {
            for entry in std::fs::read_dir(dir).unwrap().flatten() {
                let path = entry.path();
                if path.is_dir() { files(&path, out); } else if path.extension().is_some_and(|e| e == "rs") { out.push(path); }
            }
        }
        let mut all = Vec::new();
        files(&std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src"), &mut all);
        let flag = regex::Regex::new(r"^\s*static \w+: .*\b(Once|AtomicBool)\b").unwrap();
        let mut found = Vec::new();
        for path in all {
            let text = std::fs::read_to_string(&path).unwrap();
            let lines: Vec<&str> = text.lines().collect();
            for (i, line) in lines.iter().enumerate() {
                if !flag.is_match(line) { continue; }
                let window = lines[i..lines.len().min(i + 12)].join("\n");
                // A flag reset when its task is dropped (`live::policies_changed`) follows the runtime.
                if (window.contains("tokio::spawn(") || window.contains(".spawn(async")) && !window.contains("impl Drop") {
                    found.push(format!("{}:{}", path.display(), i + 1));
                }
            }
        }
        assert!(found.is_empty(), "keep the task's own handle (netstate::ensure_running): {found:?}");
    }

    fn at(start: Instant, secs: u64) -> Instant { start + Duration::from_secs(secs) }
    const NET: Option<Option<String>> = None;
    fn net(sig: &str) -> Option<Option<String>> { Some(Some(sig.to_string())) }

    #[test]
    fn physical_dns_changes_advance_the_same_network_identity() {
        let mut network = crate::policy::PhysicalNetwork { interface: "en0".into(), router: Some("192.0.2.1".parse().unwrap()),
            dns: vec!["192.0.2.2".parse().unwrap(), "192.0.2.3".parse().unwrap()], ..Default::default() };
        let before = signature(&network);
        network.dns.reverse();
        assert_eq!(signature(&network),before,"resolver enumeration order is not a network change");
        network.dns = vec!["192.0.2.4".parse().unwrap()];
        assert_ne!(signature(&network),before);
    }

    #[test]
    fn work_waits_for_the_monitors_first_reading() {
        let t = Instant::now();
        let mut m = Machine::new(t, Duration::ZERO);
        m.expected = true;
        assert!(!m.settled(t), "health checks must not run before the network is read");
        assert!(m.settled(at(t, SETTLE.as_secs())), "an unreadable store must not stop updates for good");
        m.observe_network(net("en0|a"), t);
        assert!(!m.settled(t));
        m.observe_success(t);
        assert!(m.settled(t));
    }

    #[test]
    fn a_network_is_proven_before_it_counts_and_settles_without_proof_after_a_minute() {
        let t = Instant::now();
        let mut m = Machine::new(t, Duration::ZERO);
        assert_eq!(m.state, State::Unknown);
        assert!(m.settled(t), "without the monitor nothing waits");
        assert!(m.observe_network(net("en0|a"), t));
        assert_eq!(m.state, State::Connected);
        assert!(!m.settled(at(t, 5)));
        assert!(m.wants_probe(t));
        assert!(m.observe_success(at(t, 1)));
        assert_eq!(m.state, State::Online);
        assert!(m.settled(at(t, 1)));
        let g = m.generation;
        assert!(!m.observe_network(net("en0|a"), at(t, 2)), "the same reading changes nothing");
        assert_eq!(m.generation, g);
        // Another router: a new network that has to prove itself again.
        assert!(m.observe_network(net("en0|b"), at(t, 3)));
        assert_eq!((m.state, m.generation), (State::Connected, g + 1));
        assert!(!m.settled(at(t, 30)));
        assert!(m.settled(at(t, 3 + SETTLE.as_secs())), "a network that blocks the probes must not stop updates for good");
    }

    #[test]
    fn no_router_is_offline_and_an_unreadable_store_changes_nothing() {
        let t = Instant::now();
        let mut m = Machine::new(t, Duration::ZERO);
        m.observe_network(net("en0|a"), t);
        m.observe_success(t);
        assert!(!m.observe_network(NET, at(t, 1)), "unknown is not gone");
        assert_eq!(m.state, State::Online);
        assert!(m.observe_network(Some(None), at(t, 2)));
        assert_eq!(m.state, State::Offline);
        assert!(!m.settled(at(t, 600)), "offline never settles");
        assert!(!m.observe_success(at(t, 3)), "a success without a network proves nothing new");
        assert!(m.observe_network(net("en0|a"), at(t, 4)));
        assert_eq!(m.state, State::Connected);
    }

    #[test]
    fn a_wake_starts_a_generation_that_must_be_proven_and_the_same_network_does_not_start_another() {
        let t = Instant::now();
        let mut m = Machine::new(t, Duration::from_secs(100));
        m.observe_network(net("en0|a"), t);
        m.observe_success(t);
        let g = m.generation;
        assert!(!m.observe_clock(Duration::from_secs(105), at(t, 1)), "a few seconds is not a sleep");
        assert!(m.observe_clock(Duration::from_secs(3700), at(t, 2)));
        assert_eq!((m.state, m.generation), (State::Connected, g + 1));
        assert!(!m.settled(at(t, 3)));
        // The store reports the same network after the wake: still this generation.
        m.observe_network(net("en0|a"), at(t, 3));
        assert_eq!((m.state, m.generation), (State::Connected, g + 1));
        assert!(m.observe_success(at(t, 4)));
        assert_eq!(m.state, State::Online);
        // Without the monitor (the CLI, tests) a wake changes nothing.
        let mut idle = Machine::new(t, Duration::ZERO);
        idle.observe_clock(Duration::from_secs(3600), t);
        assert_eq!(idle.state, State::Unknown);
    }

    #[test]
    fn probes_back_off_and_only_one_runs_at_a_time() {
        let t = Instant::now();
        let mut m = Machine::new(t, Duration::ZERO);
        m.observe_network(net("en0|a"), t);
        assert!(m.wants_probe(t));
        m.probing = true;
        assert!(!m.wants_probe(t));
        m.probe_failed(t);
        assert!(!m.wants_probe(at(t, 1)));
        assert!(m.wants_probe(at(t, 2)));
        for _ in 0..10 { m.probe_failed(t); }
        assert!(!m.wants_probe(at(t, 14)));
        assert!(m.wants_probe(at(t, 15)), "the wait stops growing at 15 s");
    }

    #[test]
    fn only_public_addresses_prove_the_network() {
        for private in ["127.0.0.1", "192.168.1.1", "10.0.0.1", "172.16.0.1", "169.254.1.1", "100.64.0.1", "198.18.0.1", "::1", "fe80::1", "fd00::1"] {
            assert!(!is_public(private.parse().unwrap()), "{private}");
        }
        for public in ["1.1.1.1", "223.5.5.5", "2606:4700::1111"] { assert!(is_public(public.parse().unwrap()), "{public}"); }
    }

    #[test]
    fn errors_that_name_this_macs_own_network_are_the_networks() {
        let local = anyhow::Error::new(std::io::Error::from(std::io::ErrorKind::AddrNotAvailable)).context("connect to x:443");
        assert!(local_network_error(&local));
        let refused = anyhow::Error::new(std::io::Error::from(std::io::ErrorKind::ConnectionRefused));
        assert!(!local_network_error(&refused), "a server that refuses is the server's problem");
        let tagged = Attempt { generation: 0, settled: false }.tag(anyhow::Error::new(crate::problem::Cause::new(crate::problem::Code::FetchTimeout, "timed out")));
        assert!(is_network(&tagged), "the network's mark wins over the code closer to the failure");
        assert_eq!(crate::problem::Failure::of(&tagged).code, crate::problem::Code::NetworkNotReady);
    }

    #[test]
    fn time_asleep_never_goes_back() {
        let a = asleep_so_far();
        assert!(asleep_so_far() + Duration::from_millis(1) >= a);
        assert_eq!(woke_from_sleep(Duration::from_secs(100), Duration::from_secs(100)), None);
        assert_eq!(woke_from_sleep(Duration::from_secs(100), Duration::from_secs(105)), None);
        assert_eq!(woke_from_sleep(Duration::from_secs(100), Duration::from_secs(3700)), Some(Duration::from_secs(3600)));
        assert_eq!(woke_from_sleep(Duration::from_secs(100), Duration::from_secs(50)), None);
    }
}
