//! Whether this Mac can reach the internet right now, and if not, where along the way it
//! stops: the one answer that every background job (subscription, rule-set and database
//! downloads, group health checks, egress guard exit checks) and the app go by.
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
//! - `Online`: a first hop to a public address was reached since the change. Sluice's own
//!   connections count (`note_success`, `note_first_hop_failure`, from `util`); with none,
//!   the monitor opens a TCP connection to a few public resolvers on port 443 itself.
//! - `Unknown`: the monitor is not running (tests, the CLI) or the store cannot be read.
//!
//! The path (`path`): the same evidence, split into
//! layers each with one owner, and one verdict, the lowest failed layer.
//! - link: the reading above (`Offline` fails it).
//! - captive: once a generation, a plain-HTTP request over the physical interface; a redirect
//!   or another page means a web login is in the way.
//! - internet: proven as above; it falls back to failed when first hops to two destinations
//!   fail at the network layer (timeout, unreachable) with no first hop reached between, and
//!   a probe confirms (rule 4). Any reached first hop recovers it. A refusal reaches.
//! - exit: the fallback route's node (`ExitSource`, from the router in use): its real
//!   connections (K1), or when it has none and someone asked (`recheck`), a check through it.
//!
//! Every probe here leaves by the physical interface (`util::connect_physical`), never by the
//! rules or a node, so the answer does not depend on the configuration. Probes are budgeted:
//! the direct probe while the generation is unproven or the internet is suspected, the web-login
//! check once a generation (again when the internet is suspected, or after a login page while
//! first hops succeed), the exit check only when asked and idle; none in a dark wake.
//!
//! Background work runs only when the network is `settled` (`ready`): online and no lower
//! layer failed, or connected for longer than `SETTLE` without proof (a network that blocks
//! the probe addresses must not stop every update for good), and never during a dark wake. A
//! failure is the network's, not the resource's (`Attempt::disrupted`), when the network was
//! not settled when it started, changed while it ran, or the error itself says this Mac has no
//! usable route.
use parking_lot::Mutex;
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

mod path;
use crate::stats::quality::{ExitOutcome, ExitReading};
use path::{CaptiveAnswer, LayerReport};
pub use path::{Layer, LayerState, Reason, Source};

/// A sleep at least this long counts as a wake: connections are renewed, the network is
/// proven again before background work resumes.
pub const WAKE_RENEWAL: Duration = Duration::from_secs(20);
/// How long a connected network without proof keeps background work waiting.
pub const SETTLE: Duration = Duration::from_secs(60);
/// Public addresses the monitor connects to (TCP 443) when nothing else has proved the
/// network: one reachable from mainland China, two from elsewhere. Only the TCP handshake.
const PROBES: [&str; 3] = ["223.5.5.5", "1.1.1.1", "8.8.8.8"];
const PROBE_TIMEOUT: Duration = Duration::from_secs(3);
/// First hops to two destinations must fail within this long for the internet to be suspected.
const SUSPECT_WINDOW: Duration = Duration::from_secs(30);
/// Least time between two probes that confirm a suspicion: where many direct sites are blocked,
/// their timeouts must not turn into a stream of probes.
const CONFIRM_SPACING: Duration = Duration::from_secs(15);
const CAPTIVE_TIMEOUT: Duration = Duration::from_secs(5);
/// Least time between two web-login checks once one was answered.
const CAPTIVE_RETEST: Duration = Duration::from_secs(10);
/// How long one request (`recheck`) keeps the exit check wanted.
const EXIT_DEMAND: Duration = Duration::from_secs(120);
/// Least time between two exit checks (`services::Checker` limits each target to one a minute too).
const EXIT_SPACING: Duration = Duration::from_secs(60);
/// How long an exit check's answer stands in while the node has no real connections.
const EXIT_CHECK_FRESH: Duration = Duration::from_secs(5 * 60);
/// Least time between two requests that re-run the probes.
const RECHECK_SPACING: Duration = Duration::from_secs(10);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    Unknown,
    Offline,
    Connected,
    Online,
}

impl State {
    pub fn name(self) -> &'static str {
        match self {
            State::Unknown => "unknown",
            State::Offline => "offline",
            State::Connected => "connected",
            State::Online => "online",
        }
    }
}

/// First hops to these destinations failed at the network layer since `since`; `node_failures`
/// of them were to node servers.
#[derive(Debug)]
struct Suspect {
    since: Instant,
    destinations: Vec<String>,
    node_failures: u32,
}

/// What a first hop that did not connect says about the internet (rule 3).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Hop {
    Reached,
    Lost,
}

/// The probes the monitor starts now, each with the generation it belongs to.
#[derive(Debug, Default, PartialEq, Eq)]
struct Due {
    internet: Option<u64>,
    captive: Option<u64>,
    exit: Option<u64>,
}

/// The state machine, apart from the clocks, the store and the probes so tests can drive it.
#[derive(Debug)]
struct Machine {
    /// The monitor was started: until its first reading the network is not yet known to work.
    expected: bool,
    watched: bool,
    state: State,
    generation: u64,
    /// The last reading: `None` before the first one and after a wake.
    signature: Option<Option<String>>,
    /// The interface and router last joined, how many times one was joined while awake, and when.
    joined: Option<String>,
    joins: u64,
    joined_at: Instant,
    since: Instant,
    asleep: Duration,
    woke: bool,
    last_success: Option<Instant>,
    /// Consecutive probes that found nothing, for the backoff.
    probes_failed: u32,
    next_probe: Instant,
    probing: bool,
    /// When the last internet probe started.
    probed_at: Option<Instant>,
    /// What proved the internet in this generation.
    proof: Source,
    suspect: Option<Suspect>,
    /// The internet failed (rule 4) at this time.
    outage: Option<Instant>,
    /// The web-login check's answer in this generation; `None` until it has one.
    captive: Option<CaptiveAnswer>,
    captive_flight: Option<u64>,
    captive_next: Instant,
    captive_silent: u32,
    captive_retest: bool,
    /// The fallback node's real connections, as last read.
    exit: ExitReading,
    exit_checked: Option<(ExitReading, Instant)>,
    exit_flight: Option<u64>,
    exit_next: Instant,
    /// Real connections before this (on the `stats::quality` clock) belong to another network.
    exit_since: Instant,
    demand_until: Option<Instant>,
    last_recheck: Option<Instant>,
}

impl Machine {
    fn new(now: Instant, asleep: Duration) -> Self {
        Machine {
            expected: false,
            watched: false,
            state: State::Unknown,
            generation: 0,
            signature: None,
            joined: None,
            joins: 0,
            joined_at: now,
            since: now,
            asleep,
            woke: false,
            last_success: None,
            probes_failed: 0,
            next_probe: now,
            probing: false,
            probed_at: None,
            proof: Source::DirectProbe,
            suspect: None,
            outage: None,
            captive: None,
            captive_flight: None,
            captive_next: now,
            captive_silent: 0,
            captive_retest: false,
            exit: ExitReading::unknown(),
            exit_checked: None,
            exit_flight: None,
            exit_next: now,
            exit_since: crate::stats::quality::now(),
            demand_until: None,
            last_recheck: None,
        }
    }

    /// A monitor starts: until its first reading the network is not known. After an earlier
    /// monitor ended (its runtime shut down) nothing watched meanwhile, so the last state and
    /// reading do not carry over, and a probe that ended with that runtime no longer counts.
    fn start_watching(&mut self, now: Instant) {
        self.expected = true;
        self.watched = false;
        self.signature = None;
        self.probing = false;
        self.captive_flight = None;
        self.exit_flight = None;
        self.fresh_evidence(now);
        self.enter(State::Unknown, now);
    }

    fn enter(&mut self, state: State, now: Instant) {
        self.state = state;
        self.since = now;
        self.probes_failed = 0;
        self.next_probe = now;
    }

    /// A new generation: what was learned about the last network says nothing about this one.
    fn fresh_evidence(&mut self, now: Instant) {
        self.proof = Source::DirectProbe;
        self.suspect = None;
        self.outage = None;
        self.captive = None;
        self.captive_next = now;
        self.captive_silent = 0;
        self.captive_retest = false;
        self.exit = ExitReading::unknown();
        self.exit_checked = None;
        self.exit_next = now;
        self.exit_since = crate::stats::quality::now();
    }

    /// A sleep long enough since the last reading: a new generation that has to prove the
    /// network again. True when it woke.
    fn observe_clock(&mut self, asleep: Duration, now: Instant) -> bool {
        let slept = asleep.saturating_sub(self.asleep);
        self.asleep = self.asleep.max(asleep);
        if slept < WAKE_RENEWAL {
            return false;
        }
        self.generation += 1;
        self.woke = true;
        self.fresh_evidence(now);
        // Read the store again: the interface may come back with another router or none.
        self.signature = None;
        if self.watched {
            self.enter(State::Connected, now);
        }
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
        if previous.as_ref() == Some(&signature) {
            return false;
        }
        // The first reading after a wake, which already started a generation.
        let after_wake = previous.is_none() && !first;
        if !after_wake {
            self.generation += 1;
            self.fresh_evidence(now);
        }
        if let Some(signature) = &signature {
            let link = link(signature);
            // After the link was gone, or through another interface or router. A change of DNS
            // servers or of the IPv6 router alone leaves what is open where it was.
            let back = matches!(previous, Some(None)) || self.joined.as_deref().is_some_and(|joined| joined != link);
            if back && self.joined.is_some() {
                self.joins += 1;
                self.joined_at = now;
            }
            self.joined = Some(link.to_string());
        }
        match signature {
            None => self.enter(State::Offline, now),
            Some(_) if after_wake && self.state == State::Connected => {}
            Some(_) => self.enter(State::Connected, now),
        }
        true
    }

    /// A first hop to a public address was reached. True when that proved the network or
    /// ended an outage.
    fn observe_success(&mut self, now: Instant, source: Source) -> bool {
        self.last_success = Some(now);
        self.suspect = None;
        // After a login page, a first hop that gets through may mean the login is done.
        if matches!(self.captive, Some(CaptiveAnswer::Portal(_))) {
            self.captive_retest = true;
        }
        match self.state {
            State::Connected => {
                self.enter(State::Online, now);
                self.proof = source;
                true
            }
            State::Online if self.outage.take().is_some() => {
                self.proof = source;
                self.probes_failed = 0;
                true
            }
            _ => false,
        }
    }

    /// A first hop to `destination` failed at the network layer. Only a proven network can
    /// fall back; two destinations within `SUSPECT_WINDOW`, with no first hop reached between,
    /// make it suspected, and the probe that follows decides. A node server failing twice
    /// counts the same: with everything behind one node it is the only first hop there is.
    fn observe_lost(&mut self, destination: &str, node: bool, now: Instant) {
        if self.state != State::Online || self.outage.is_some() {
            return;
        }
        let suspect = match self.suspect.take() {
            Some(s) if now.saturating_duration_since(s.since) <= SUSPECT_WINDOW => s,
            _ => Suspect { since: now, destinations: Vec::new(), node_failures: 0 },
        };
        let mut suspect = suspect;
        if !suspect.destinations.iter().any(|d| d == destination) {
            suspect.destinations.push(destination.to_string());
        }
        if node {
            suspect.node_failures += 1;
        }
        if suspect.destinations.len() >= 2 || suspect.node_failures >= 2 {
            // Confirm now (spaced), and look for a login page that may have appeared meanwhile.
            let spaced = self.probed_at.map_or(now, |at| at + CONFIRM_SPACING);
            self.next_probe = self.next_probe.min(now).max(spaced);
            self.captive_retest = true;
            self.captive_next = self.captive_next.min(now);
        }
        self.suspect = Some(suspect);
    }

    fn suspected(&self, now: Instant) -> bool {
        self.suspect.as_ref().is_some_and(|s| (s.destinations.len() >= 2 || s.node_failures >= 2) && now.saturating_duration_since(s.since) <= SUSPECT_WINDOW)
    }

    fn proven(&self) -> bool {
        self.state == State::Online && self.outage.is_none()
    }

    fn portal(&self) -> bool {
        matches!(self.captive, Some(CaptiveAnswer::Portal(_)))
    }

    /// Whether the monitor should probe the internet now: while this generation is unproven,
    /// while it is suspected, and during an outage to see it end.
    fn wants_probe(&self, now: Instant) -> bool {
        if self.probing || now < self.next_probe {
            return false;
        }
        match self.state {
            State::Connected => true,
            State::Online => self.outage.is_some() || self.suspected(now),
            _ => false,
        }
    }

    /// A probe found nothing. True when that confirmed a suspected outage.
    fn probe_failed(&mut self, now: Instant) -> bool {
        self.probing = false;
        self.probes_failed = self.probes_failed.saturating_add(1);
        let wait = 2u64.saturating_pow(self.probes_failed.min(4)).min(15);
        self.next_probe = now + Duration::from_secs(wait);
        if self.state == State::Online && self.outage.is_none() && self.suspected(now) {
            self.suspect = None;
            self.outage = Some(now);
            return true;
        }
        false
    }

    /// The internet probe of `generation` ended. True when a layer changed.
    fn probed(&mut self, generation: u64, reached: bool, now: Instant) -> bool {
        self.probing = false;
        if generation != self.generation {
            return false;
        }
        if reached {
            self.observe_success(now, Source::DirectProbe)
        } else {
            self.probe_failed(now)
        }
    }

    /// Whether the web-login check should run now: once a generation, again while it got no
    /// answer and the internet is unproven (backing off), and when asked to (`captive_retest`).
    fn wants_captive(&self, now: Instant) -> bool {
        if !matches!(self.state, State::Connected | State::Online) || self.captive_flight == Some(self.generation) || now < self.captive_next {
            return false;
        }
        match self.captive {
            None => true,
            Some(CaptiveAnswer::Silent) => !self.proven() || self.captive_retest,
            Some(_) => self.captive_retest,
        }
    }

    /// The web-login check of `generation` answered. True when a layer changed.
    fn captive_answered(&mut self, generation: u64, answer: CaptiveAnswer, now: Instant) -> bool {
        if self.captive_flight == Some(generation) {
            self.captive_flight = None;
        }
        if generation != self.generation {
            return false;
        }
        let before = self.captive;
        match answer {
            // No answer leaves an answer from earlier in this generation standing.
            CaptiveAnswer::Silent => {
                if self.captive.is_none() {
                    self.captive = Some(CaptiveAnswer::Silent);
                }
                self.captive_silent = self.captive_silent.saturating_add(1);
                self.captive_next = now + Duration::from_secs(2u64.saturating_pow(self.captive_silent.min(4)).min(15));
            }
            answer => {
                // A login page that stays is asked again less and less often.
                let again = if matches!(answer, CaptiveAnswer::Portal(_)) && self.portal() { self.captive_silent.saturating_add(1) } else { 0 };
                self.captive = Some(answer);
                self.captive_silent = again;
                self.captive_next = now + CAPTIVE_RETEST * 2u32.saturating_pow(again.min(4)).min(12);
            }
        }
        before != self.captive
    }

    /// The fallback node's real connections as just read, for the generation that began at
    /// `since`; a reading made for an earlier generation is dropped.
    fn observe_exit(&mut self, reading: ExitReading, since: Instant) {
        if since == self.exit_since {
            self.exit = reading;
        }
    }

    /// The exit check's answer, standing in only for the node it checked and while fresh.
    fn exit_check_for(&self, now: Instant) -> Option<&ExitReading> {
        self.exit_checked
            .as_ref()
            .filter(|(r, at)| {
                r.node == self.exit.node
                    && r.fingerprint == self.exit.fingerprint
                    && r.outcome != ExitOutcome::Unknown
                    && now.saturating_duration_since(*at) < EXIT_CHECK_FRESH
            })
            .map(|(r, _)| r)
    }

    /// The exit check runs only when it can say something nobody else does: the layers below
    /// are fine, the node has no real connections and no fresh check, and someone asked.
    fn wants_exit_check(&self, now: Instant) -> bool {
        self.proven()
            && !self.portal()
            && self.exit.outcome == ExitOutcome::Unknown
            && self.exit_check_for(now).is_none()
            && self.demand_until.is_some_and(|until| now < until)
            && self.exit_flight != Some(self.generation)
            && now >= self.exit_next
    }

    /// The exit check of `generation` answered. True when a layer changed.
    fn exit_checked(&mut self, generation: u64, reading: ExitReading, now: Instant) -> bool {
        if self.exit_flight == Some(generation) {
            self.exit_flight = None;
        }
        if generation != self.generation {
            return false;
        }
        let before = self.exit_check_for(now).cloned();
        self.exit_checked = Some((reading, now));
        before.as_ref() != self.exit_check_for(now)
    }

    /// Someone asked for the path to be checked again (the app's "check again", the activity
    /// page): the web-login check, the internet probe if unproven, and the exit check if idle.
    fn recheck(&mut self, now: Instant) {
        self.demand_until = Some(now + EXIT_DEMAND);
        if self.last_recheck.is_some_and(|at| now.saturating_duration_since(at) < RECHECK_SPACING) {
            return;
        }
        self.last_recheck = Some(now);
        self.captive_retest = true;
        self.captive_next = self.captive_next.min(now);
        if !self.proven() {
            self.next_probe = self.next_probe.min(now);
        }
        self.exit_next = self.exit_next.min(now);
    }

    /// The activity page is open (`POST /v1/network/exit-check`): only the exit check is wanted,
    /// for `EXIT_DEMAND`. Never the web-login check or the internet probe, and the exit check
    /// keeps its own spacing: opening the page again and again costs nothing more.
    fn demand_exit(&mut self, now: Instant) {
        self.demand_until = Some(now + EXIT_DEMAND);
    }

    /// The probes to start now, marked as running. None in a dark wake: nobody is waiting.
    fn due(&mut self, now: Instant, dark: bool) -> Due {
        let mut due = Due::default();
        if dark {
            return due;
        }
        if self.wants_probe(now) {
            self.probing = true;
            self.probed_at = Some(now);
            due.internet = Some(self.generation);
        }
        if self.wants_captive(now) {
            self.captive_flight = Some(self.generation);
            self.captive_retest = false;
            due.captive = Some(self.generation);
        }
        if self.wants_exit_check(now) {
            self.exit_flight = Some(self.generation);
            self.exit_next = now + EXIT_SPACING;
            due.exit = Some(self.generation);
        }
        due
    }

    /// Each layer's state, bottom first. The only place layer states are made.
    fn reports(&self, now: Instant) -> [LayerReport; 4] {
        use LayerState::{Failed, Ok, Unknown};
        let linked = matches!(self.state, State::Connected | State::Online);
        let link = match self.state {
            State::Unknown => LayerReport::new(Layer::Link, Unknown, Source::DynamicStore),
            State::Offline => LayerReport::new(Layer::Link, Failed, Source::DynamicStore).because(path::Code::Network(Reason::NoRouter)),
            _ => LayerReport::new(Layer::Link, Ok, Source::DynamicStore),
        };
        let captive = match self.captive.filter(|_| linked) {
            Some(CaptiveAnswer::Clear) => LayerReport::new(Layer::Captive, Ok, Source::DirectHttp),
            Some(CaptiveAnswer::Portal(reason)) => LayerReport::new(Layer::Captive, Failed, Source::DirectHttp).because(path::Code::Network(reason)),
            // No answer and the internet works: nothing in the way of plain HTTP was seen. No
            // answer during a confirmed outage is the outage too (a login page answers plain
            // HTTP itself): the verdict is the internet's, not a login check that never ends.
            Some(CaptiveAnswer::Silent) if self.proven() || self.outage.is_some() => LayerReport::new(Layer::Captive, Ok, Source::DirectHttp),
            _ => LayerReport::new(Layer::Captive, Unknown, Source::DirectHttp),
        };
        // Behind a login page first hops often connect anyway: they prove nothing then.
        let internet = if !linked || self.portal() {
            LayerReport::new(Layer::Internet, Unknown, Source::DirectProbe)
        } else if self.outage.is_some() {
            LayerReport::new(Layer::Internet, Failed, Source::DirectProbe).because(path::Code::Network(Reason::InternetSilent))
        } else if self.state == State::Online {
            LayerReport::new(Layer::Internet, Ok, self.proof)
        } else {
            LayerReport::new(Layer::Internet, Unknown, Source::DirectProbe)
        };
        // Below a failed link or internet the exit is not judged (its failures follow from them).
        let judged = linked && self.outage.is_none();
        let (reading, source) = match self.exit_check_for(now) {
            Some(checked) if self.exit.outcome == ExitOutcome::Unknown => (checked, Source::ExitCheck),
            _ => (&self.exit, Source::Quality),
        };
        let mut exit = match reading.outcome {
            _ if !judged => LayerReport::new(Layer::Exit, Unknown, Source::Quality),
            ExitOutcome::Unknown => LayerReport::new(Layer::Exit, Unknown, source),
            ExitOutcome::Forwarding => LayerReport::new(Layer::Exit, Ok, source),
            ExitOutcome::Failing(code) => LayerReport::new(Layer::Exit, Failed, source).because(path::Code::Connection(code)),
        };
        if judged {
            exit.node = reading.node.clone();
        }
        [link, captive, internet, exit]
    }

    /// `connectivity.settled` as apps before the path read it: proven once, or unproven past
    /// `SETTLE`. Such an app runs its own reachability check only while this holds, so an
    /// outage or a login page must not turn it off before the app reads `path` instead.
    fn settled_before_path(&self, now: Instant) -> bool {
        match self.state {
            State::Unknown => !self.expected || now.duration_since(self.since) >= SETTLE,
            State::Online => true,
            State::Connected => now.duration_since(self.since) >= SETTLE,
            State::Offline => false,
        }
    }

    fn settled(&self, now: Instant) -> bool {
        match self.state {
            // Before the monitor's first reading; without a monitor nothing waits, and a
            // store that never reads must not stop updates for good.
            State::Unknown => !self.expected || now.duration_since(self.since) >= SETTLE,
            // Rule 7: any of the link, captive and internet layers failed holds work back, and
            // until the web-login check has answered (bounded by SETTLE) so has a proof that a
            // login page faking handshakes could give.
            State::Online => !self.portal() && self.outage.is_none() && (self.captive.is_some() || now.duration_since(self.since) >= SETTLE),
            State::Connected => !self.portal() && now.duration_since(self.since) >= SETTLE,
            State::Offline => false,
        }
    }
}

/// What was last published, and since when each layer has been in its state.
struct Published {
    generation: u64,
    state: State,
    reports: [LayerReport; 4],
}

struct Shared {
    machine: Machine,
    dark: Option<(Instant, bool)>,
    published: Option<Published>,
    since: [Instant; 4],
    dns: Vec<IpAddr>,
    /// The physical interface the network is on.
    interface: String,
    /// The login page's addresses the web-login check found, with the generation it ran in.
    portal: (u64, Vec<IpAddr>),
    /// The kill switch's web-login pass as last asked of netops (`privileged::captive_pass`).
    pass: Option<crate::privileged::CaptivePass>,
}

fn shared() -> &'static Mutex<Shared> {
    static SHARED: std::sync::OnceLock<Mutex<Shared>> = std::sync::OnceLock::new();
    SHARED.get_or_init(|| {
        let now = Instant::now();
        Mutex::new(Shared {
            machine: Machine::new(now, asleep_so_far()),
            dark: None,
            published: None,
            since: [now; 4],
            dns: Vec::new(),
            interface: String::new(),
            portal: (0, Vec::new()),
            pass: None,
        })
    })
}

/// Reads the sleep clock first, so a job asking right after a wake never sees the state from
/// before it, even when the monitor has not ticked yet.
fn with_shared<T>(f: impl FnOnce(&mut Shared, Instant) -> T) -> T {
    let now = Instant::now();
    let asleep = asleep_so_far();
    let mut shared = shared().lock();
    if shared.machine.observe_clock(asleep, now) {
        publish_changes(&mut shared, now);
    }
    f(&mut shared, now)
}

fn with_machine<T>(f: impl FnOnce(&mut Machine, Instant) -> T) -> T {
    with_shared(|s, now| f(&mut s.machine, now))
}

pub fn state() -> State {
    with_machine(|m, _| m.state)
}

/// Starts with each change of the physical network and each wake.
pub fn generation() -> u64 {
    with_machine(|m, _| m.generation)
}

/// How many times this Mac joined a network while awake, and how long ago the last time was: the
/// same one after its link was gone, or another. What was open or pooled before belongs to a link
/// that is gone (`Reloader::renew_on_network`); a wake has its own renewal.
pub fn joins() -> (u64, Duration) {
    with_machine(|m, now| (m.joins, now.saturating_duration_since(m.joined_at)))
}

/// The node the exit layer failed on, while it has: a service check through it says nothing new
/// and is skipped (`services::Checker`).
pub fn failed_exit() -> Option<String> {
    with_machine(|m, now| {
        let exit = &m.reports(now)[3];
        if exit.state == LayerState::Failed {
            exit.node.clone()
        } else {
            None
        }
    })
}

/// Whether background network work may run now: the network is settled and this is not a
/// dark wake (Power Nap), when nobody is waiting for it.
pub fn ready() -> bool {
    background_ready(with_machine(|m, now| m.settled(now)), dark)
}

fn background_ready(settled: bool, dark: impl FnOnce() -> bool) -> bool {
    settled && !dark()
}

/// Waits until `ready`.
pub async fn wait_ready() {
    while !ready() {
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
}

/// A random 0–5 s wait, so jobs that waited for the network do not all start at once.
/// None without the monitor: nothing waited then.
pub fn stagger() -> Duration {
    if !with_machine(|m, _| m.watched) {
        return Duration::ZERO;
    }
    Duration::from_millis(rand::random::<u64>() % 5000)
}

/// The JSON the API's `connectivity` carries. `state` and `settled` keep the meaning they had
/// before `path` (apps that do not read `path` decide by them); `ready` is `ready()`, the gate
/// background work goes by, which also waits while a login page or an outage stands (rule 7).
pub fn status_json() -> serde_json::Value {
    let dark = dark();
    with_machine(|m, now| {
        serde_json::json!({
            "state": m.state.name(), "generation": m.generation, "settled": m.settled_before_path(now), "dark_wake": dark,
            "ready": background_ready(m.settled(now), || dark),
            "seconds": now.duration_since(m.since).as_secs(), "woke": m.woke,
        })
    })
}

/// `/v1/status`'s `path`: each layer with its evidence, and the verdict.
pub fn path_json() -> serde_json::Value {
    read_exit();
    with_shared(|shared, now| {
        publish_changes(shared, now);
        shared_path_json(shared, now)
    })
}

/// Asks for the path to be checked again (`Machine::recheck`); the monitor runs the probes.
pub fn recheck() {
    with_shared(|shared, now| shared.machine.recheck(now));
}

/// What a request to check again has set on the shared machine: when the last full recheck
/// ran, whether the web-login check was asked for again, and until when the exit check is
/// wanted. Tests read it to tell the exit demand from a full recheck.
#[cfg(test)]
pub(crate) fn recheck_state() -> (Option<Instant>, bool, Option<Instant>) {
    with_machine(|m, _| (m.last_recheck, m.captive_retest, m.demand_until))
}

/// Asks for the exit check alone (`Machine::demand_exit`).
pub fn demand_exit() {
    with_shared(|shared, now| shared.machine.demand_exit(now));
}

fn shared_path_json(shared: &Shared, now: Instant) -> serde_json::Value {
    let reports = shared.machine.reports(now);
    let wall = SystemTime::now();
    let layers: Vec<(LayerReport, u64)> = reports
        .into_iter()
        .zip(shared.since)
        .map(|(report, since)| {
            let at = wall.checked_sub(now.saturating_duration_since(since)).unwrap_or(wall);
            (report, at.duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64)
        })
        .collect();
    path::json(shared.machine.generation, &layers)
}

/// Publishes `connectivity` when the generation, the state, the verdict or any layer changed.
fn publish_changes(shared: &mut Shared, now: Instant) {
    let machine = &shared.machine;
    let reports = machine.reports(now);
    let (generation, state) = (machine.generation, machine.state);
    let previous = shared.published.as_ref();
    for (i, report) in reports.iter().enumerate() {
        if previous.is_none_or(|p| p.reports[i].state != report.state || p.reports[i].code != report.code) {
            shared.since[i] = now;
        }
    }
    if previous.is_some_and(|p| p.generation == generation && p.state == state && p.reports == reports) {
        return;
    }
    let verdict = path::verdict(&reports);
    if previous.is_none_or(|p| path::verdict(&p.reports) != verdict) {
        let layer = verdict.layer.map_or("", Layer::name);
        log::info!("network path {} {layer} (generation {generation})", verdict.state.name());
    }
    shared.published = Some(Published { generation, state, reports });
    let event = serde_json::json!({ "state": state.name(), "generation": generation, "path": shared_path_json(shared, now) });
    crate::live::publish("connectivity", &event.to_string());
}

/// One of Sluice's own connections reached `addr`. A public address proves the network.
pub fn note_success(addr: &SocketAddr) {
    if !is_public(addr.ip()) {
        return;
    }
    note_hop("", Hop::Reached, false);
}

/// One of Sluice's own first hops over the physical interface (to a direct target or a node
/// server) did not connect. `host` names the destination, so its several addresses count once.
/// `node`: a node server's address (every proxied connection's first hop).
pub fn note_first_hop_failure(host: &str, addr: &SocketAddr, error: &std::io::Error, node: bool) {
    if !is_public(addr.ip()) {
        return;
    }
    if let Some(hop) = first_hop(error) {
        note_hop(host, hop, node);
    }
}

fn note_hop(host: &str, hop: Hop, node: bool) {
    let now = Instant::now();
    let mut shared = shared().lock();
    match hop {
        Hop::Reached => {
            if shared.machine.observe_success(now, Source::OwnConnection) {
                log::info!("network online (generation {})", shared.machine.generation);
            }
        }
        Hop::Lost => shared.machine.observe_lost(host, node, now),
    }
    publish_changes(&mut shared, now);
}

/// Rule 3: a refusal or reset comes from the far end, so the network carried the packet; a
/// timeout or a missing route is the network's. Anything else says nothing.
fn first_hop(error: &std::io::Error) -> Option<Hop> {
    use std::io::ErrorKind::*;
    match error.kind() {
        ConnectionRefused | ConnectionReset => Some(Hop::Reached),
        TimedOut | NetworkUnreachable | HostUnreachable | NetworkDown | AddrNotAvailable => Some(Hop::Lost),
        _ => None,
    }
}

fn is_public(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            !(v4.is_loopback()
                || v4.is_private()
                || v4.is_link_local()
                || v4.is_unspecified()
                || v4.is_broadcast()
                || (v4.octets()[0] == 100 && v4.octets()[1] & 0xc0 == 64)
                || v4.octets()[0] == 198 && v4.octets()[1] & 0xfe == 18)
        }
        IpAddr::V6(v6) => !(v6.is_loopback() || v6.is_unspecified() || (v6.segments()[0] & 0xfe00) == 0xfc00 || (v6.segments()[0] & 0xffc0) == 0xfe80),
    }
}

/// One piece of network work, to tell afterwards whether its failure was the network's.
#[derive(Clone, Copy, Debug)]
pub struct Attempt {
    generation: u64,
    settled: bool,
}

impl Attempt {
    pub fn begin() -> Self {
        with_machine(|m, now| Attempt { generation: m.generation, settled: m.settled(now) })
    }

    /// The network was not settled when this began, has changed since, or is not settled now.
    pub fn disrupted(&self) -> bool {
        #[cfg(test)]
        if NETWORK_DOWN.try_with(|_| ()).is_ok() {
            return true;
        }
        with_machine(|m, now| !self.settled || m.generation != self.generation || !m.settled(now))
    }

    /// Whether `error` is the network's rather than the resource's.
    pub fn network_caused(&self, error: &anyhow::Error) -> bool {
        self.disrupted() || local_network_error(error)
    }

    /// `error`, marked as the network's when it is (`problem::Code::NetworkNotReady`, which
    /// `problem::classify` puts before any other code in the chain).
    pub fn tag(&self, error: anyhow::Error) -> anyhow::Error {
        if !self.network_caused(&error) || is_network(&error) {
            return error;
        }
        anyhow::Error::new(crate::problem::Cause::new(crate::problem::Code::NetworkNotReady, "the network is not ready").wrapping(error))
    }
}

#[cfg(test)]
tokio::task_local! { static NETWORK_DOWN: (); }

/// Runs `future` as if the network had not come back yet: every `Attempt` is disrupted.
#[cfg(test)]
pub async fn with_network_down<T>(future: impl std::future::Future<Output = T>) -> T {
    NETWORK_DOWN.scope((), future).await
}

/// Errors that say this Mac itself has no usable route or address, whatever the server.
fn local_network_error(error: &anyhow::Error) -> bool {
    error.chain().any(|e| {
        e.downcast_ref::<std::io::Error>().is_some_and(|io| {
            use std::io::ErrorKind::*;
            matches!(io.kind(), NetworkUnreachable | NetworkDown | AddrNotAvailable)
        })
    })
}

/// Whether `error` was marked as the network's (`Attempt::tag`).
pub fn is_network(error: &anyhow::Error) -> bool {
    crate::problem::classify(error).0 == crate::problem::Code::NetworkNotReady
}

/// The exit layer's evidence: the router in use reads its fallback node's real connections
/// and checks through it on demand. The router owns that judgment; netstate only asks.
pub trait ExitSource: Send + Sync {
    /// Real connections since `since` (the `stats::quality` clock).
    fn reading(&self, since: Instant) -> ExitReading;
    fn check(&self) -> std::pin::Pin<Box<dyn std::future::Future<Output = ExitReading> + Send>>;
}

fn exit_slot() -> &'static Mutex<Option<Arc<dyn ExitSource>>> {
    static SLOT: Mutex<Option<Arc<dyn ExitSource>>> = Mutex::new(None);
    &SLOT
}

/// The core that just started supplies the exit layer (`reload::Reloader::start`).
pub fn set_exit_source(source: Arc<dyn ExitSource>) {
    *exit_slot().lock() = Some(source);
}

fn exit_source() -> Option<Arc<dyn ExitSource>> {
    exit_slot().lock().clone()
}

/// Reads the exit layer outside the state's lock (the router takes its own locks).
fn read_exit() {
    let Some(source) = exit_source() else { return };
    let since = shared().lock().machine.exit_since;
    let reading = source.reading(since);
    shared().lock().machine.observe_exit(reading, since);
}

/// The monitor task and the runtime it runs on.
struct Monitor {
    runtime: tokio::runtime::Id,
    task: tokio::task::JoinHandle<()>,
}

/// Keeps one live task from `make` in `slot`, on the current runtime. True when it started one.
fn ensure_running<F>(slot: &Mutex<Option<Monitor>>, make: impl FnOnce() -> F) -> bool
where
    F: std::future::Future<Output = ()> + Send + 'static,
{
    let runtime = tokio::runtime::Handle::current();
    let mut slot = slot.lock();
    if let Some(running) = slot.as_ref() {
        // Ended with its runtime (the system extension builds a new one for each start): start again.
        if running.runtime == runtime.id() && !running.task.is_finished() {
            return false;
        }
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

/// The monitor loop: a reading every second, and the probes that are due.
async fn watch() {
    loop {
        let network = tokio::task::spawn_blocking(crate::policy::read_physical_network).await.ok().flatten();
        let reading = network.as_ref().map(signature);
        read_exit();
        let dark = dark();
        let (due, dns) = {
            let now = Instant::now();
            let asleep = asleep_so_far();
            let mut shared = shared().lock();
            let woke = shared.machine.observe_clock(asleep, now);
            let changed = shared.machine.observe_network(reading, now);
            if woke || changed {
                let m = &shared.machine;
                log::info!("network {} (generation {}{})", m.state.name(), m.generation, if woke { ", after sleep" } else { "" });
            }
            if let Some(network) = network {
                shared.dns = network.dns;
                shared.interface = network.interface;
            }
            let due = shared.machine.due(now, dark);
            publish_changes(&mut shared, now);
            sync_pass(&mut shared);
            (due, shared.dns.clone())
        };
        start_probes(due, dns);
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
}

/// Runs the due probes; each reports back under the generation it began in.
fn start_probes(due: Due, dns: Vec<IpAddr>) {
    if let Some(generation) = due.internet {
        tokio::spawn(async move {
            let reached = probe_once().await;
            finish(|m, now| m.probed(generation, reached, now));
        });
    }
    if let Some(generation) = due.captive {
        tokio::spawn(async move {
            let (answer, portal) = tokio::time::timeout(CAPTIVE_TIMEOUT * 4, captive_probe(dns)).await.unwrap_or((CaptiveAnswer::Silent, Vec::new()));
            finish(|m, now| m.captive_answered(generation, answer, now));
            if matches!(answer, CaptiveAnswer::Portal(_)) {
                let mut shared = shared().lock();
                shared.portal = (generation, portal);
                sync_pass(&mut shared);
            }
        });
    }
    if let (Some(generation), Some(source)) = (due.exit, exit_source()) {
        tokio::spawn(async move {
            let reading = source.check().await;
            finish(|m, now| m.exit_checked(generation, reading, now));
        });
    } else if let Some(generation) = due.exit {
        finish(|m, now| m.exit_checked(generation, ExitReading::unknown(), now));
    }
}

fn finish(f: impl FnOnce(&mut Machine, Instant) -> bool) {
    let now = Instant::now();
    let mut shared = shared().lock();
    f(&mut shared.machine, now);
    publish_changes(&mut shared, now);
    sync_pass(&mut shared);
}

/// The web-login pass this state calls for: while
/// this generation's check found a login page, its addresses on this interface and the
/// network's own DNS; otherwise none. The verdict is this module's; netops only writes it.
fn wanted_pass(machine: &Machine, interface: &str, portal: &(u64, Vec<IpAddr>), dns: &[IpAddr]) -> Option<crate::privileged::CaptivePass> {
    if !machine.portal() || portal.0 != machine.generation || portal.1.is_empty() || interface.is_empty() {
        return None;
    }
    let fake = |ip: &IpAddr| crate::fakeip::is_ours(ip) || matches!(ip, IpAddr::V4(v4) if v4.octets()[0] == 198 && v4.octets()[1] & 0xfe == 18);
    Some(crate::privileged::CaptivePass {
        interface: interface.to_string(),
        portal: portal.1.iter().copied().take(8).collect(),
        dns: dns.iter().copied().filter(|ip| !fake(ip)).take(4).collect(),
    })
}

/// Asks netops for the pass the state calls for when it differs from the last one asked.
fn sync_pass(shared: &mut Shared) {
    let wanted = wanted_pass(&shared.machine, &shared.interface, &shared.portal, &shared.dns);
    if wanted == shared.pass {
        return;
    }
    shared.pass = wanted.clone();
    match &wanted {
        Some(pass) => log::info!("web login: the kill switch lets the login page {:?} and the system's check through on {}", pass.portal, pass.interface),
        None => log::info!("web login over: the kill switch's pass is cleared"),
    }
    tokio::task::spawn_blocking(move || {
        if let Err(e) = crate::privileged::captive_pass(wanted) {
            log::warn!("web-login pass: {e:#}");
        }
    });
}

/// The interface and IPv4 router of a `signature`.
fn link(signature: &str) -> &str {
    let end = signature.match_indices('|').nth(1).map_or(signature.len(), |(at, _)| at);
    &signature[..end]
}

/// Interface and routers of the primary physical service; `None` without an IPv4 router or
/// usable IPv6 (an IPv6 router alone, with no address beyond link-local, carries nothing).
fn signature(network: &crate::policy::PhysicalNetwork) -> Option<String> {
    if network.interface.is_empty() || (network.router.is_none() && !crate::ipv6net::usable(network)) {
        return None;
    }
    let mut dns = network.dns.clone();
    dns.sort();
    dns.dedup();
    Some(format!("{}|{:?}|{:?}|{:?}", network.interface, network.router, network.router6, dns))
}

/// A TCP handshake with any of `PROBES` over the physical interface. A refusal reaches too.
async fn probe_once() -> bool {
    let mut attempts = tokio::task::JoinSet::new();
    for host in PROBES {
        let addr = SocketAddr::new(host.parse().expect("probe address"), 443);
        attempts.spawn(async move {
            match crate::util::connect_physical(addr, PROBE_TIMEOUT).await {
                Ok(_) => true,
                Err(error) => first_hop(&error) == Some(Hop::Reached),
            }
        });
    }
    while let Some(result) = attempts.join_next().await {
        if result.unwrap_or(false) {
            return true;
        }
    }
    false
}

/// The web-login check: `path::CAPTIVE_HOST` resolved by the physical network's own DNS
/// (a login page often answers for every name) and asked over the physical interface. Without
/// the network's own DNS servers there is nothing to ask that is not Sluice's: no answer.
/// With a login page, also its addresses: the one that answered and those its redirect names.
async fn captive_probe(dns: Vec<IpAddr>) -> (CaptiveAnswer, Vec<IpAddr>) {
    let servers: Vec<SocketAddr> = dns.into_iter().map(|ip| SocketAddr::new(ip, 53)).collect();
    if servers.is_empty() {
        return (CaptiveAnswer::Silent, Vec::new());
    }
    let addresses = crate::dns::lookup_physical(path::CAPTIVE_HOST, &servers).await.unwrap_or_default();
    // Sluice's own fake addresses lead back into Sluice; a private one may be the login page.
    let fake = |ip: &IpAddr| crate::fakeip::is_ours(ip) || matches!(ip, IpAddr::V4(v4) if v4.octets()[0] == 198 && v4.octets()[1] & 0xfe == 18);
    for ip in addresses.into_iter().filter(|ip| !fake(ip) && !ip.is_loopback() && !ip.is_unspecified()).take(2) {
        let Ok(stream) = crate::util::connect_physical(SocketAddr::new(ip, 80), CAPTIVE_TIMEOUT).await else { continue };
        let (answer, response) = captive_exchange(stream).await;
        if !matches!(answer, CaptiveAnswer::Portal(_)) {
            if answer != CaptiveAnswer::Silent {
                return (answer, Vec::new());
            }
            continue;
        }
        let mut portal = vec![ip];
        if let Some(host) = path::portal_location(&response) {
            let named = match host.parse::<IpAddr>() {
                Ok(literal) => vec![literal],
                Err(_) => {
                    tokio::time::timeout(CAPTIVE_TIMEOUT, crate::dns::lookup_physical(&host, &servers)).await.ok().and_then(Result::ok).unwrap_or_default()
                }
            };
            portal.extend(named.into_iter().filter(|ip| !fake(ip) && !ip.is_loopback() && !ip.is_unspecified()));
        }
        portal.dedup();
        return (answer, portal);
    }
    (CaptiveAnswer::Silent, Vec::new())
}

/// One plain-HTTP request for the web-login page, and what came back within the time limit.
async fn captive_exchange<S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin>(mut stream: S) -> (CaptiveAnswer, Vec<u8>) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    // No User-Agent: on the plain-HTTP wire the request must not say which software sent it.
    let request = format!("GET {} HTTP/1.1\r\nHost: {}\r\nAccept: */*\r\nConnection: close\r\n\r\n", path::CAPTIVE_PATH, path::CAPTIVE_HOST);
    let deadline = tokio::time::Instant::now() + CAPTIVE_TIMEOUT;
    if tokio::time::timeout_at(deadline, stream.write_all(request.as_bytes())).await.map_or(true, |r| r.is_err()) {
        return (CaptiveAnswer::Silent, Vec::new());
    }
    let mut response = Vec::new();
    let mut buffer = [0u8; 4096];
    while response.len() < 16 * 1024 {
        match tokio::time::timeout_at(deadline, stream.read(&mut buffer)).await {
            Ok(Ok(0)) | Ok(Err(_)) | Err(_) => break,
            Ok(Ok(n)) => response.extend_from_slice(&buffer[..n]),
        }
    }
    (path::classify_captive(&response), response)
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
    {
        Duration::ZERO
    }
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
    if let Some((at, dark)) = shared().lock().dark {
        if now.duration_since(at) < Duration::from_secs(1) {
            return dark;
        }
    }
    let dark = power::dark_wake();
    shared().lock().dark = Some((now, dark));
    dark
}

// Unit tests exercise the state machine with explicit inputs. The host's idle
// display/Power Nap state must not suspend unrelated loopback fixtures.
#[cfg(test)]
mod power {
    pub fn dark_wake() -> bool {
        false
    }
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
            if matching.is_null() {
                return false;
            }
            let service = IOServiceGetMatchingService(0, matching);
            if service == 0 {
                return false;
            }
            let name = CFStringCreateWithBytes(std::ptr::null(), key.as_ptr(), key.len() as isize, UTF8, 0);
            let value = if name.is_null() { std::ptr::null() } else { IORegistryEntryCreateCFProperty(service, name, std::ptr::null(), 0) };
            if !name.is_null() {
                CFRelease(name);
            }
            IOObjectRelease(service);
            if value.is_null() {
                return false;
            }
            let mut capabilities: i64 = 0;
            let read = CFGetTypeID(value) == CFNumberGetTypeID() && CFNumberGetValue(value, SINT64, &mut capabilities as *mut i64 as *mut c_void) != 0;
            CFRelease(value);
            read && capabilities != 0 && capabilities & GRAPHICS == 0
        }
    }
}

#[cfg(all(not(target_os = "macos"), not(test)))]
mod power {
    pub fn dark_wake() -> bool {
        false
    }
}

#[cfg(test)]
mod tests;
