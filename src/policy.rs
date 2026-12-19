//! Adaptive policy quality and a read-only snapshot of the outgoing network.
use crate::util::{BoxStream, Target};
use anyhow::{bail, Result};
use parking_lot::Mutex;
use std::{
    collections::HashMap,
    io,
    net::IpAddr,
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
    time::{Duration, Instant},
};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct NetworkEnvironment {
    pub interface: String,
    pub kind: String,
    pub ssid: Option<String>,
    pub bssid: Option<String>,
    pub router: Option<IpAddr>,
    pub addresses: Vec<IpAddr>,
}

pub fn validate_condition(condition: &str) -> Result<()> {
    if condition.is_empty() {
        bail!("empty subnet condition");
    }
    let (prefix, value) =
        condition.split_once(':').ok_or_else(|| anyhow::anyhow!("subnet condition {condition:?} needs a type: SSID, BSSID, ROUTER, TYPE or IP-CIDR"))?;
    if value.is_empty() {
        bail!("empty subnet condition value");
    }
    match prefix.to_ascii_uppercase().as_str() {
        "SSID" | "BSSID" => {}
        "ROUTER" => {
            value.parse::<IpAddr>().map_err(|_| anyhow::anyhow!("ROUTER requires an IP address"))?;
        }
        "IP-CIDR" => {
            value.parse::<ipnet::IpNet>().map_err(|_| anyhow::anyhow!("IP-CIDR requires a network range"))?;
        }
        "TYPE" if matches!(value.to_ascii_uppercase().as_str(), "WIFI" | "WIRED" | "CELLULAR") => {}
        _ => bail!("unsupported subnet condition {prefix:?}; use SSID, BSSID, ROUTER, TYPE or IP-CIDR"),
    }
    Ok(())
}

fn wildcard(pattern: &str, value: &str) -> bool {
    let (pattern, value): (Vec<char>, Vec<char>) = (pattern.chars().collect(), value.chars().collect());
    let (mut p, mut v, mut star, mut resume) = (0, 0, None, 0);
    while v < value.len() {
        if p < pattern.len() && (pattern[p] == '?' || pattern[p] == value[v]) {
            p += 1;
            v += 1;
        } else if p < pattern.len() && pattern[p] == '*' {
            star = Some(p);
            p += 1;
            resume = v;
        } else if let Some(index) = star {
            resume += 1;
            v = resume;
            p = index + 1;
        } else {
            return false;
        }
    }
    while p < pattern.len() && pattern[p] == '*' {
        p += 1;
    }
    p == pattern.len()
}

/// Validation prewarms this cache while loading config, outside the quality lock.
/// Runtime selections clone an Arc instead of recompiling each expression per node.
/// Bounded: every reload with edited expressions would otherwise keep the old ones forever
/// (found by fuzzing `Config::parse`). When full it starts over; the profile's own few
/// expressions come straight back. Each expression may compile to at most 1 MB.
pub(crate) fn priority_regex(pattern: &str) -> Result<Arc<regex::Regex>> {
    const MAX_PATTERNS: usize = 64;
    static CACHE: std::sync::OnceLock<parking_lot::RwLock<HashMap<String, Arc<regex::Regex>>>> = std::sync::OnceLock::new();
    let cache = CACHE.get_or_init(Default::default);
    if let Some(compiled) = cache.read().get(pattern) {
        return Ok(compiled.clone());
    }
    let compiled = Arc::new(regex::RegexBuilder::new(pattern).size_limit(1 << 20).build()?);
    let mut cache = cache.write();
    if cache.len() >= MAX_PATTERNS {
        cache.clear();
    }
    cache.insert(pattern.to_string(), compiled.clone());
    Ok(compiled)
}

impl NetworkEnvironment {
    /// What differs from `other`, by field name (never the values: SSIDs are personal).
    pub fn changes(&self, other: &Self) -> Vec<&'static str> {
        let v4 = |e: &Self| e.addresses.iter().filter(|a| a.is_ipv4()).copied().collect::<Vec<_>>();
        let v6 = |e: &Self| e.addresses.iter().filter(|a| a.is_ipv6()).copied().collect::<Vec<_>>();
        [
            ("interface", self.interface != other.interface),
            ("type", self.kind != other.kind),
            ("ssid", self.ssid != other.ssid),
            ("bssid", self.bssid != other.bssid),
            ("router", self.router != other.router),
            ("ipv4", v4(self) != v4(other)),
            ("ipv6", v6(self) != v6(other)),
        ]
        .into_iter()
        .filter(|(_, changed)| *changed)
        .map(|(name, _)| name)
        .collect()
    }

    /// Another network, not the same one seen again: a new interface, Wi-Fi network, router or
    /// IPv4 address. Roaming between access points of one network (BSSID) and IPv6 temporary
    /// addresses, which macOS rotates on its own, leave it the same.
    pub fn moved_from(&self, other: &Self) -> bool {
        self.changes(other).iter().any(|c| !matches!(*c, "bssid" | "ipv6"))
    }

    pub fn matches(&self, condition: &str) -> bool {
        let Some((prefix, value)) = condition.split_once(':') else { return false };
        match prefix.to_ascii_uppercase().as_str() {
            "SSID" => self.ssid.as_deref().filter(|s| visible_wifi(s)).is_some_and(|s| wildcard(value, s)),
            "BSSID" => self.bssid.as_deref().filter(|s| visible_wifi(s)).is_some_and(|s| wildcard(&value.to_lowercase(), &s.to_lowercase())),
            "ROUTER" => value.parse::<IpAddr>().ok().is_some_and(|ip| Some(ip) == self.router),
            "TYPE" => self.kind.eq_ignore_ascii_case(value),
            "IP-CIDR" => value.parse::<ipnet::IpNet>().ok().is_some_and(|net| self.addresses.iter().any(|ip| net.contains(ip))),
            _ => false,
        }
    }

    /// Uses SystemConfiguration's primary service. When that is a tunnel (a VPN or another
    /// proxy's Network Extension, including Sluice's own, registers itself as primary), the
    /// first physical service in the user's service order is used instead, so SSID, router
    /// and interface-type conditions still describe the real network.
    /// SSID/BSSID may be withheld by macOS location privacy; missing data never matches.
    ///
    /// None when the network could not be read: that is not "no network" and must not be
    /// taken for another network (a phantom change closes every guarded connection).
    pub fn capture() -> Option<Self> {
        #[cfg(target_os = "macos")]
        {
            Self::read(&crate::sysconfig::Store::open()?, crate::sysconfig::interface_addresses, wifi_network_name)
        }
        #[cfg(not(target_os = "macos"))]
        {
            Some(Self::default())
        }
    }

    /// The environment from `source`. `addresses` reads an interface's addresses and
    /// `wifi_name` asks for a Wi-Fi network's name the store withholds; either answering
    /// None (could not read) makes the whole reading unknown.
    #[cfg_attr(not(target_os = "macos"), allow(dead_code))]
    pub(crate) fn read(
        source: &impl crate::sysconfig::Source,
        addresses: impl Fn(&str) -> Option<Vec<IpAddr>>,
        wifi_name: impl Fn(&str) -> Option<Option<String>>,
    ) -> Option<Self> {
        use crate::sysconfig::{text, Value};
        let physical = physical_from(source);
        let mut env = Self { interface: physical.interface, router: physical.router, ..Self::default() };
        if env.interface.is_empty() {
            return Some(env);
        }
        // Only Wi-Fi interfaces have AirPort state.
        let airport = source.get(&format!("State:/Network/Interface/{}/AirPort", env.interface));
        let wifi = airport.is_some();
        env.ssid = text(airport.as_ref(), "SSID_STR")
            .or_else(|| match airport.as_ref()?.get("SSID")? {
                Value::Data(bytes) => String::from_utf8(bytes.clone()).ok(),
                other => other.text().map(str::to_string),
            })
            .filter(|value| visible_wifi(value));
        env.bssid = match airport.as_ref().and_then(|a| a.get("BSSID")) {
            Some(Value::Data(bytes)) if bytes.len() == 6 => Some(bytes.iter().map(|b| format!("{b:02x}")).collect::<Vec<_>>().join(":")),
            Some(other) => other.text().map(str::to_string),
            None => None,
        }
        .filter(|value| visible_wifi(value) && value != "00:00:00:00:00:00");
        env.kind = if wifi {
            "WIFI"
        } else if env.interface.starts_with("pdp_ip") {
            "CELLULAR"
        } else if env.interface.starts_with("en") {
            "WIRED"
        } else {
            ""
        }
        .into();
        if wifi && env.ssid.is_none() {
            env.ssid = wifi_name(&env.interface)?;
        }
        env.addresses = addresses(&env.interface)?;
        Some(env)
    }
}

/// The Wi-Fi network's name from `networksetup`, for when the store withholds it.
/// `Some(None)`: not associated (or the name is hidden); None: the command did not answer.
#[cfg(target_os = "macos")]
fn wifi_network_name(interface: &str) -> Option<Option<String>> {
    let output = command("/usr/sbin/networksetup", &["-getairportnetwork", interface], None)?;
    Some(output.trim().strip_prefix("Current Wi-Fi Network: ").filter(|value| visible_wifi(value)).map(String::from))
}

/// The physical network under any VPN: the interface, gateways and DNS servers of
/// SystemConfiguration's primary service, or, when that is a tunnel (another VPN or
/// proxy's Network Extension, including Sluice's own), of the first physical service in
/// the user's service order. Sluice's own connections use this, so they never pass
/// through another tunnel, whichever started first.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct PhysicalNetwork {
    pub interface: String,
    pub router: Option<IpAddr>,
    /// IPv6 gateway, with `%interface` on link-local addresses.
    pub router6: Option<String>,
    pub dns: Vec<IpAddr>,
}

/// The physical network now, or, when the store cannot be read, the last one read: callers
/// pin routes and pick DNS servers from it, and an unreadable moment is not a lost network.
pub fn physical_network() -> PhysicalNetwork {
    static LAST: Mutex<Option<PhysicalNetwork>> = Mutex::new(None);
    match read_physical_network() {
        Some(network) => {
            *LAST.lock() = Some(network.clone());
            network
        }
        None => LAST.lock().clone().unwrap_or_default(),
    }
}

/// The presence of macOS's primary service, not an inference from a router.
/// None means unreadable or unsupported; the shell may use its startup fallback.
pub fn primary_service() -> Option<bool> {
    #[cfg(target_os = "macos")]
    {
        let store = crate::sysconfig::Store::open()?;
        use crate::sysconfig::{text, Source};
        Some(
            ["IPv4", "IPv6"]
                .iter()
                .any(|family| text(store.get(&format!("State:/Network/Global/{family}")).as_ref(), "PrimaryService").is_some_and(|s| !s.is_empty())),
        )
    }
    #[cfg(not(target_os = "macos"))]
    {
        None
    }
}

/// None when the store cannot be read.
pub fn read_physical_network() -> Option<PhysicalNetwork> {
    #[cfg(target_os = "macos")]
    {
        Some(physical_from(&crate::sysconfig::Store::open()?))
    }
    #[cfg(not(target_os = "macos"))]
    {
        Some(PhysicalNetwork::default())
    }
}

#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn physical_from(source: &impl crate::sysconfig::Source) -> PhysicalNetwork {
    use crate::sysconfig::{list, text};
    let mut global = source.get("State:/Network/Global/IPv4");
    if text(global.as_ref(), "PrimaryInterface").is_none() {
        global = source.get("State:/Network/Global/IPv6");
    }
    let primary = (text(global.as_ref(), "PrimaryService"), text(global.as_ref(), "PrimaryInterface"));
    let service = match primary {
        (_, Some(interface)) if is_tunnel(&interface) => {
            let order = list(source.get("Setup:/Network/Global/IPv4").as_ref(), "ServiceOrder");
            physical_service(&order, |id| source.get(&format!("State:/Network/Service/{id}/IPv4")))
        }
        (service, Some(interface)) => Some((service.unwrap_or_default(), interface)),
        _ => None,
    };
    let Some((id, interface)) = service else { return PhysicalNetwork::default() };
    let ipv4 = source.get(&format!("State:/Network/Service/{id}/IPv4"));
    let ipv6 = source.get(&format!("State:/Network/Service/{id}/IPv6"));
    let router = text(ipv4.as_ref(), "Router")
        .or_else(|| (!id.is_empty() && text(global.as_ref(), "PrimaryService").as_deref() == Some(&id)).then(|| text(global.as_ref(), "Router")).flatten());
    // The service's router comes from router advertisements; a manually configured service
    // records its router only in the global IPv6 state, when it is the primary IPv6 service.
    // A default route alone (a router advertising one but no prefix) is never read as a router:
    // the service then has no IPv6 state at all (`ipv6net`).
    let global6 = source.get("State:/Network/Global/IPv6");
    let router6 = text(ipv6.as_ref(), "Router")
        .or_else(|| (!id.is_empty() && text(global6.as_ref(), "PrimaryService").as_deref() == Some(&id)).then(|| text(global6.as_ref(), "Router")).flatten());
    PhysicalNetwork {
        router6: router6.map(|r| if r.starts_with("fe80") && !r.contains('%') { format!("{r}%{interface}") } else { r }),
        router: router.and_then(|r| r.parse().ok()),
        dns: service_dns(source, &id),
        interface,
    }
}

/// Manual DNS lives in Setup, while DHCP DNS lives in State. Ignore only this
/// runtime's own fake DNS before choosing the manual list, so installing our
/// service override cannot turn it into the physical upstream resolver.
fn service_dns(source: &impl crate::sysconfig::Source, id: &str) -> Vec<IpAddr> {
    service_dns_allowed(source, id, |ip| !crate::fakeip::is_ours(ip))
}
fn service_dns_allowed(source: &impl crate::sysconfig::Source, id: &str, allowed: impl Fn(&IpAddr) -> bool) -> Vec<IpAddr> {
    for root in ["Setup", "State"] {
        let state = source.get(&format!("{root}:/Network/Service/{id}/DNS"));
        let servers: Vec<IpAddr> = crate::sysconfig::list(state.as_ref(), "ServerAddresses")
            .iter()
            .filter_map(|a| a.split('%').next()?.parse().ok())
            .filter(|ip| allowed(ip))
            .collect();
        if !servers.is_empty() {
            return servers;
        }
    }
    Vec::new()
}

/// DNS servers of the network service on `interface` (a VPN's pushed servers for its
/// `utun`), for DIRECT policies with `dns-follow-interface`.
pub fn interface_dns(interface: &str) -> Vec<IpAddr> {
    #[cfg(target_os = "macos")]
    {
        crate::sysconfig::Store::open().map(|store| interface_dns_from(&store, interface)).unwrap_or_default()
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = interface;
        Vec::new()
    }
}

#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn interface_dns_from(source: &impl crate::sysconfig::Source, interface: &str) -> Vec<IpAddr> {
    use crate::sysconfig::text;
    source
        .keys("State:/Network/Service/[^/]+/IPv4")
        .into_iter()
        .find_map(|key| {
            (text(source.get(&key).as_ref(), "InterfaceName").as_deref() == Some(interface)).then(|| {
                let id = key.trim_start_matches("State:/Network/Service/").trim_end_matches("/IPv4");
                service_dns(source, id)
            })
        })
        .unwrap_or_default()
}

/// Virtual interfaces that VPNs and proxies put in front of the real network.
pub fn is_tunnel(interface: &str) -> bool {
    ["utun", "ipsec", "ppp", "tun", "tap", "gif", "stf"].iter().any(|p| interface.starts_with(p))
}

/// The first service, in `order`, whose IPv4 state names a non-tunnel interface with an
/// address: `(service id, interface)`.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn physical_service(order: &[String], ipv4: impl Fn(&str) -> Option<crate::sysconfig::Dict>) -> Option<(String, String)> {
    use crate::sysconfig::{list, text};
    order.iter().find_map(|id| {
        let state = ipv4(id);
        let interface = text(state.as_ref(), "InterfaceName")?;
        (!is_tunnel(&interface) && !list(state.as_ref(), "Addresses").is_empty()).then(|| (id.clone(), interface))
    })
}

fn visible_wifi(value: &str) -> bool {
    !value.trim().is_empty() && !value.contains(['<', '>']) && !matches!(value.to_ascii_lowercase().as_str(), "unknown" | "(null)" | "n/a" | "redacted")
}

/// The output of a short system command; None when it could not start, failed, or did not
/// finish in time, so a slow moment is never mistaken for an empty answer.
#[cfg(target_os = "macos")]
fn command(path: &str, args: &[&str], input: Option<&str>) -> Option<String> {
    use std::{
        io::{Read, Write},
        process::{Command, Stdio},
    };
    let mut child = Command::new(path).args(args).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().ok()?;
    if let Some(mut stdin) = child.stdin.take() {
        if let Some(input) = input {
            let _ = stdin.write_all(input.as_bytes());
        }
    }
    let mut stdout = child.stdout.take()?;
    let reader = std::thread::spawn(move || {
        let mut out = String::new();
        let _ = stdout.read_to_string(&mut out);
        out
    });
    let start = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) if start.elapsed() < Duration::from_secs(2) => std::thread::sleep(Duration::from_millis(5)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
        }
    };
    let output = reader.join().unwrap_or_default();
    status.filter(|s| s.success()).map(|_| output)
}

#[derive(Clone)]
struct Quality {
    average: f64,
    failure: f64,
    updated: Instant,
    failed_until: Option<Instant>,
}
#[derive(Clone)]
struct Site {
    node: String,
    success: bool,
    updated: Instant,
}
#[derive(Clone, Default)]
pub struct QualityHistory {
    nodes: HashMap<String, Quality>,
    sites: HashMap<(String, String), Site>,
}
impl QualityHistory {
    /// Only carry observations for surviving proxy identities into a new router.
    pub(crate) fn retained(&self, allowed: &std::collections::HashSet<String>) -> Self {
        Self {
            nodes: self.nodes.iter().filter(|(node, _)| allowed.contains(*node)).map(|(node, quality)| (node.clone(), quality.clone())).collect(),
            sites: self.sites.iter().filter(|((_, node), _)| allowed.contains(node)).map(|(key, site)| (key.clone(), site.clone())).collect(),
        }
    }

    pub fn record(&mut self, node: &str, host: Option<&str>, latency: Option<u64>) {
        let now = Instant::now();
        let q = self.nodes.entry(node.to_string()).or_insert(Quality { average: 300.0, failure: 0.0, updated: now, failed_until: None });
        let weight = (1.0 - (-q.updated.elapsed().as_secs_f64() / 300.0).exp()).clamp(0.2, 0.8);
        match latency {
            Some(ms) => {
                q.average += weight * (ms as f64 - q.average);
                q.failure *= 0.5;
                q.failed_until = None;
            }
            None => {
                q.failure = (q.failure + 1.0).min(8.0);
                q.failed_until = Some(now + Duration::from_secs(30));
            }
        }
        q.updated = now;
        if let Some(host) = host {
            self.sites.retain(|_, site| site.updated.elapsed() < Duration::from_secs(3600));
            // Bound memory even when clients connect to many distinct destinations.
            if self.sites.len() >= 4096 {
                if let Some(key) = self.sites.iter().min_by_key(|(_, s)| s.updated).map(|(k, _)| k.clone()) {
                    self.sites.remove(&key);
                }
            }
            self.sites.insert((host.to_string(), node.to_string()), Site { node: node.to_string(), success: latency.is_some(), updated: now });
        }
    }
    fn score(&self, node: &str, host: Option<&str>, priorities: &[(String, f64)]) -> f64 {
        let mut score = self.nodes.get(node).map_or(300.0, |q| {
            // Old failures gradually lose influence; stale successful observations can be retested.
            let decay = (-q.updated.elapsed().as_secs_f64() / 300.0).exp();
            q.average + q.failure * decay * 2000.0 + if q.failed_until.is_some_and(|until| until > Instant::now()) { 10000.0 } else { 0.0 }
        });
        if let Some(site) =
            host.and_then(|host| self.sites.get(&(host.to_string(), node.to_string()))).filter(|s| s.updated.elapsed() < Duration::from_secs(3600))
        {
            debug_assert_eq!(site.node, node);
            score = if site.success { score * 0.85 } else { score + 5000.0 };
        }
        let display_name = if node.starts_with('@') { original_name(node.rsplit('/').next().unwrap_or(node)) } else { node.to_string() };
        score * priorities.iter().find(|(pattern, _)| priority_regex(pattern).is_ok_and(|re| re.is_match(&display_name))).map_or(1.0, |(_, factor)| *factor)
    }
    pub fn candidates(&self, options: &[String], current: &str, host: Option<&str>, priorities: &[(String, f64)]) -> Vec<String> {
        let mut ranked: Vec<_> = options.iter().map(|name| (name.clone(), self.score(name, host, priorities))).collect();
        ranked.sort_by(|a, b| a.1.total_cmp(&b.1));
        // Preserve a known working per-site candidate unless the current option is
        // also known to work there; general hysteresis must not erase site memory.
        let known_good = |node: &str| {
            host.and_then(|host| self.sites.get(&(host.to_string(), node.to_string())))
                .is_some_and(|site| site.success && site.updated.elapsed() < Duration::from_secs(3600))
        };
        let honor_site = ranked.first().is_some_and(|(node, _)| known_good(node)) && !known_good(current);
        // Hysteresis avoids oscillation between similarly performing proxies.
        if let Some(best) = ranked.first().filter(|_| !honor_site).map(|v| v.1) {
            if let Some(i) = ranked.iter().position(|(name, score)| name == current && *score <= best * 1.15 + 30.0) {
                let stable = ranked.remove(i);
                ranked.insert(0, stable);
            }
        }
        ranked.into_iter().map(|(name, _)| name).collect()
    }
}

fn original_name(component: &str) -> String {
    let bytes = component.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(a), Some(b)) = ((bytes[i + 1] as char).to_digit(16), (bytes[i + 2] as char).to_digit(16)) {
                decoded.push((a * 16 + b) as u8);
                i += 3;
                continue;
            }
        }
        decoded.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&decoded).into_owned()
}

pub type SharedHistory = Arc<Mutex<QualityHistory>>;
pub fn observed_stream(inner: BoxStream, history: SharedHistory, node: &str, target: &Target, start: Instant) -> BoxStream {
    Box::new(ObservedStream { inner, history, node: node.into(), host: target.host_str(), start, wrote: false, finished: false })
}
struct ObservedStream {
    inner: BoxStream,
    history: SharedHistory,
    node: String,
    host: String,
    start: Instant,
    wrote: bool,
    finished: bool,
}
impl ObservedStream {
    fn finish(&mut self, success: bool) {
        if !self.finished {
            self.finished = true;
            self.history.lock().record(&self.node, Some(&self.host), success.then(|| self.start.elapsed().as_millis() as u64));
        }
    }
}
impl AsyncRead for ObservedStream {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
        let before = buf.filled().len();
        let result = Pin::new(&mut self.inner).poll_read(cx, buf);
        if let Poll::Ready(ref result) = result {
            if result.is_err() || buf.filled().len() > before || (self.wrote && buf.remaining() > 0) {
                self.finish(result.is_ok() && buf.filled().len() > before);
            }
        }
        result
    }
}
impl AsyncWrite for ObservedStream {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<io::Result<usize>> {
        let result = Pin::new(&mut self.inner).poll_write(cx, buf);
        match &result {
            Poll::Ready(Ok(n)) if *n > 0 => self.wrote = true,
            Poll::Ready(Err(_)) => self.finish(false),
            _ => {}
        };
        result
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

/// Observe each UDP destination's first reply; a sent datagram with no reply within
/// three seconds penalizes the node for later associations, without replaying payloads.
pub fn observed_udp(mut inner: crate::udp::UdpPipe, history: SharedHistory, node: &str) -> crate::udp::UdpPipe {
    let (client, mut observer) = crate::udp::pipe_pair();
    let node = node.to_string();
    tokio::spawn(async move {
        let waiting = Arc::new(Mutex::new(HashMap::<String, Instant>::new()));
        let up_waiting = waiting.clone();
        let down_waiting = waiting.clone();
        let up_history = history.clone();
        let down_history = history.clone();
        let up_node = node.clone();
        let down_node = node.clone();
        // Poll both pumps independently: a full receive channel must never prevent
        // draining the opposite direction of a busy QUIC/UDP association.
        let upload = async move {
            while let Some(packet) = observer.rx.recv().await {
                let host = packet.addr.host_str();
                let permit = match inner.tx.reserve().await {
                    Ok(permit) => permit,
                    Err(_) => {
                        up_history.lock().record(&up_node, Some(&host), None);
                        break;
                    }
                };
                {
                    let mut waiting = up_waiting.lock();
                    if waiting.len() >= 4096 {
                        if let Some(oldest) = waiting.iter().min_by_key(|(_, start)| *start).map(|(host, _)| host.clone()) {
                            waiting.remove(&oldest);
                        }
                    }
                    waiting.entry(host.clone()).or_insert_with(Instant::now);
                }
                // Start the response clock only after outbound capacity is reserved;
                // a full local channel is not evidence of a remote response failure.
                permit.send(packet);
            }
        };
        let download = async move {
            loop {
                let packet = tokio::select! { packet = inner.rx.recv() => packet, _ = observer.tx.closed() => break };
                let Some(packet) = packet else { break };
                let host = packet.addr.host_str();
                let response = {
                    let mut waiting = down_waiting.lock();
                    // Some protocols return a resolved IP instead of the original host.
                    let key = if waiting.contains_key(&host) {
                        Some(host)
                    } else if waiting.len() == 1 {
                        waiting.keys().next().cloned()
                    } else {
                        None
                    };
                    key.and_then(|host| waiting.remove(&host).map(|start| (host, start)))
                };
                if let Some((host, start)) = response {
                    down_history.lock().record(&down_node, Some(&host), Some(start.elapsed().as_millis() as u64));
                }
                if observer.tx.send(packet).await.is_err() {
                    break;
                }
            }
        };
        let timeout = async move {
            let mut tick = tokio::time::interval(Duration::from_secs(1));
            loop {
                tick.tick().await;
                let expired = {
                    let mut waiting = waiting.lock();
                    let expired: Vec<_> = waiting.iter().filter(|(_, start)| start.elapsed() >= Duration::from_secs(3)).map(|(host, _)| host.clone()).collect();
                    for host in &expired {
                        waiting.remove(host);
                    }
                    expired
                };
                for host in expired {
                    history.lock().record(&node, Some(&host), None);
                }
            }
        };
        tokio::select! { _ = upload => {}, _ = download => {}, _ = timeout => {} }
    });
    client
}

#[cfg(test)]
mod tests {
    use super::*;
    /// Expressions are cached and reused, a huge one is refused, and many distinct ones
    /// (reload after reload) still compile and match: the cache starts over instead of growing.
    #[test]
    fn priority_expressions_are_cached_within_a_bound() {
        let a = priority_regex("^HK").unwrap();
        assert!(Arc::ptr_eq(&a, &priority_regex("^HK").unwrap()));
        assert!(priority_regex("(a{1000}){1000}").is_err(), "compiles past the size limit");
        for i in 0..500 {
            assert!(priority_regex(&format!("^node{i}$")).unwrap().is_match(&format!("node{i}")));
        }
        assert!(priority_regex("^HK").unwrap().is_match("HK 01"));
    }
    #[test]
    fn roaming_and_ipv6_rotation_are_the_same_network() {
        let home = NetworkEnvironment {
            interface: "en0".into(),
            kind: "WIFI".into(),
            ssid: Some("Home".into()),
            bssid: Some("aa:bb".into()),
            router: Some("192.168.1.1".parse().unwrap()),
            addresses: vec!["192.168.1.5".parse().unwrap(), "2001:db8::1".parse().unwrap()],
        };
        let mut roamed = home.clone();
        roamed.bssid = Some("aa:cc".into());
        roamed.addresses = vec!["192.168.1.5".parse().unwrap(), "2001:db8::9".parse().unwrap()];
        assert_eq!(roamed.changes(&home), vec!["bssid", "ipv6"]);
        assert!(!roamed.moved_from(&home));
        let mut renumbered = home.clone();
        renumbered.addresses = vec!["192.168.1.77".parse().unwrap()];
        assert!(renumbered.moved_from(&home), "a new IPv4 address is another network");
        let mut other = home.clone();
        other.ssid = Some("Cafe".into());
        assert!(other.moved_from(&home));
        assert!(!home.moved_from(&home));
    }

    fn dict(fields: &[(&str, crate::sysconfig::Value)]) -> crate::sysconfig::Dict {
        fields.iter().map(|(k, v)| (k.to_string(), v.clone())).collect()
    }
    fn txt(value: &str) -> crate::sysconfig::Value {
        crate::sysconfig::Value::Text(value.into())
    }
    fn lst(items: &[&str]) -> crate::sysconfig::Value {
        crate::sysconfig::Value::List(items.iter().map(|s| s.to_string()).collect())
    }

    /// A store with Wi-Fi on en0 behind another proxy's tunnel (utun6) as primary service.
    fn store_behind_a_tunnel() -> std::collections::HashMap<String, crate::sysconfig::Dict> {
        use crate::sysconfig::Value;
        [
            ("State:/Network/Global/IPv4", dict(&[("PrimaryInterface", txt("utun6")), ("PrimaryService", txt("VPN")), ("Router", txt("198.18.0.1"))])),
            ("Setup:/Network/Global/IPv4", dict(&[("ServiceOrder", lst(&["AAAA", "WIFI", "VPN"]))])),
            ("State:/Network/Service/VPN/IPv4", dict(&[("Addresses", lst(&["198.18.0.1"])), ("InterfaceName", txt("utun6")), ("Router", txt("198.18.0.1"))])),
            (
                "State:/Network/Service/WIFI/IPv4",
                dict(&[
                    ("Addresses", lst(&["10.152.68.39"])),
                    ("InterfaceName", txt("en0")),
                    ("Router", txt("10.152.0.1")),
                    ("AdditionalRoutes", Value::Other),
                ]),
            ),
            ("State:/Network/Service/WIFI/IPv6", dict(&[("Router", txt("fe80::1"))])),
            ("State:/Network/Service/WIFI/DNS", dict(&[("ServerAddresses", lst(&["10.152.0.1", "fe80::1%en0"]))])),
            (
                "State:/Network/Interface/en0/AirPort",
                dict(&[("SSID", Value::Data(b"Office".to_vec())), ("BSSID", Value::Data(vec![0xaa, 0xbb, 0xcc, 0, 0x11, 0x22])), ("CHANNEL", Value::Other)]),
            ),
        ]
        .into_iter()
        .map(|(k, v)| (k.to_string(), v))
        .collect()
    }

    /// A VPN (here another proxy's Network Extension) is the primary service: the physical
    /// Wi-Fi service later in the service order describes the real network.
    #[test]
    fn tunnels_in_front_of_the_real_network_are_skipped() {
        let store = store_behind_a_tunnel();
        let physical = physical_from(&store);
        assert_eq!(
            physical,
            PhysicalNetwork {
                interface: "en0".into(),
                router: Some("10.152.0.1".parse().unwrap()),
                router6: Some("fe80::1%en0".into()),
                dns: vec!["10.152.0.1".parse().unwrap(), "fe80::1".parse().unwrap()]
            }
        );
        let ipv4 = |id: &str| crate::sysconfig::Source::get(&store, &format!("State:/Network/Service/{id}/IPv4"));
        // A configured but inactive service (AAAA) has no state; only tunnels up: nothing physical.
        assert_eq!(physical_service(&["AAAA".to_string(), "WIFI".to_string()], ipv4), Some(("WIFI".into(), "en0".into())));
        assert_eq!(physical_service(&["VPN".to_string()], ipv4), None);
        assert_eq!(interface_dns_from(&store, "en0"), physical.dns);
        assert!(interface_dns_from(&store, "utun6").is_empty());
        for name in ["utun6", "ipsec0", "ppp0"] {
            assert!(is_tunnel(name), "{name}");
        }
        for name in ["en0", "en7", "pdp_ip0", "bridge100"] {
            assert!(!is_tunnel(name), "{name}");
        }
    }

    #[test]
    fn manual_dns_overrides_dhcp_and_removal_restores_it() {
        let mut store = store_behind_a_tunnel();
        let dhcp = physical_from(&store).dns;
        store.insert("Setup:/Network/Service/WIFI/DNS".into(), dict(&[("ServerAddresses", lst(&["192.0.2.53"]))]));
        assert_eq!(physical_from(&store).dns, vec!["192.0.2.53".parse::<IpAddr>().unwrap()]);
        assert_eq!(interface_dns_from(&store, "en0"), physical_from(&store).dns);
        assert_eq!(
            service_dns_allowed(&store, "WIFI", |ip| ip.to_string() != "192.0.2.53"),
            dhcp,
            "our manual fake DNS must not replace the physical DHCP upstream"
        );
        store.remove("Setup:/Network/Service/WIFI/DNS");
        assert_eq!(physical_from(&store).dns, dhcp);
    }

    /// Where the IPv6 router is recorded: under the service for router advertisements, only in
    /// the global IPv6 state for a manual configuration (seen in the test VM), and nowhere for a
    /// router that advertises a default route but no prefix (this Mac on 2026-11-30).
    #[test]
    fn the_ipv6_router_of_a_manual_service_comes_from_the_global_state() {
        let mut store = store_behind_a_tunnel();
        store.remove("State:/Network/Service/WIFI/IPv6");
        assert_eq!(physical_from(&store).router6, None, "no IPv6 state: no router");
        store.insert("State:/Network/Global/IPv6".into(), dict(&[("PrimaryService", txt("WIFI")), ("Router", txt("fd00:64::1"))]));
        assert_eq!(physical_from(&store).router6.as_deref(), Some("fd00:64::1"));
        store.insert("State:/Network/Global/IPv6".into(), dict(&[("PrimaryService", txt("VPN")), ("Router", txt("fd00:64::1"))]));
        assert_eq!(physical_from(&store).router6, None, "another service's router");
    }

    /// The reading that closed every guarded connection under load (2026-11-27): a command
    /// killed at its deadline gave empty output, taken for "no network". Now a part that
    /// cannot be read makes the whole reading unknown (None), while a store that really has
    /// no primary service is a real "no network".
    #[test]
    fn an_unreadable_network_is_unknown_not_absent() {
        let store = store_behind_a_tunnel();
        let addresses = |_: &str| Some(vec!["10.152.68.39".parse().unwrap()]);
        let named = |_: &str| -> Option<Option<String>> { panic!("the store has the name") };
        let env = NetworkEnvironment::read(&store, addresses, named).unwrap();
        assert_eq!(
            env,
            NetworkEnvironment {
                interface: "en0".into(),
                kind: "WIFI".into(),
                ssid: Some("Office".into()),
                bssid: Some("aa:bb:cc:00:11:22".into()),
                router: Some("10.152.0.1".parse().unwrap()),
                addresses: vec!["10.152.68.39".parse().unwrap()]
            }
        );
        // Addresses that cannot be read: unknown, never "no addresses".
        assert_eq!(NetworkEnvironment::read(&store, |_| None, named), None);
        // A Wi-Fi name the store withholds and networksetup does not answer: unknown.
        let mut hidden = store.clone();
        hidden.insert("State:/Network/Interface/en0/AirPort".into(), dict(&[("CHANNEL", crate::sysconfig::Value::Other)]));
        assert_eq!(NetworkEnvironment::read(&hidden, addresses, |_| None), None);
        assert_eq!(NetworkEnvironment::read(&hidden, addresses, |_| Some(None)).unwrap().ssid, None, "not associated is an answer");
        // No AirPort state: wired.
        let mut wired = store.clone();
        wired.remove("State:/Network/Interface/en0/AirPort");
        assert_eq!(NetworkEnvironment::read(&wired, addresses, named).unwrap().kind, "WIRED");
        // Really no network: an empty store reads as no interface, without asking for more.
        let empty = std::collections::HashMap::new();
        assert_eq!(NetworkEnvironment::read(&empty, |_| panic!(), named), Some(NetworkEnvironment::default()));
    }

    #[test]
    fn network_conditions_match_the_outgoing_environment_and_preserve_case() {
        let env = NetworkEnvironment {
            interface: "en0".into(),
            kind: "WIFI".into(),
            ssid: Some("Office-East".into()),
            bssid: Some("AA:BB:CC:00:11:22".into()),
            router: Some("192.168.7.1".parse().unwrap()),
            addresses: vec!["192.168.7.10".parse().unwrap(), "fd00::8".parse().unwrap()],
        };
        for condition in ["SSID:Office-*", "BSSID:aa:bb:cc:*", "ROUTER:192.168.7.1", "TYPE:wifi", "IP-CIDR:192.168.7.0/24", "IP-CIDR:fd00::/64"] {
            assert!(env.matches(condition), "{condition}");
        }
        for condition in ["SSID:office-*", "ROUTER:192.168.8.1", "TYPE:WIRED", "IP-CIDR:10.0.0.0/8"] {
            assert!(!env.matches(condition), "{condition}");
        }
        assert!(!NetworkEnvironment::default().matches("SSID:*"));
        for value in ["<redacted>", "", "(null)", "unknown"] {
            assert!(!visible_wifi(value));
        }
    }
    #[test]
    fn retained_history_removes_deleted_nodes_and_their_site_memory() {
        let mut history = QualityHistory::default();
        history.record("Keep", Some("keep.test"), Some(20));
        history.record("Removed", Some("removed.test"), None);
        history.record("Changed", Some("changed.test"), Some(10));
        let retained = history.retained(&["Keep".to_string()].into_iter().collect());
        assert_eq!(retained.nodes.len(), 1);
        assert_eq!(retained.sites.len(), 1);
        assert!(retained.nodes.contains_key("Keep"));
        assert!(retained.sites.contains_key(&("keep.test".into(), "Keep".into())));
        assert_eq!(history.nodes.len(), 3, "the active old router's history is unaffected");
    }

    #[test]
    fn smart_quality_penalizes_failures_has_hysteresis_and_expires_site_memory() {
        let mut history = QualityHistory::default();
        let options = vec!["Fast".into(), "Stable".into()];
        for _ in 0..12 {
            history.record("Fast", None, Some(100));
            history.record("Stable", None, Some(110));
        }
        assert_eq!(history.candidates(&options, "Stable", None, &[])[0], "Stable", "similar scores keep current choice");
        history.record("Fast", Some("working.test"), Some(100));
        assert_eq!(
            history.candidates(&options, "Stable", Some("working.test"), &[])[0],
            "Fast",
            "a recent working site route wins among similarly healthy nodes"
        );
        history.record("Stable", Some("site.test"), None);
        assert_eq!(history.candidates(&options, "Stable", Some("site.test"), &[])[0], "Fast");
        for _ in 0..15 {
            history.record("Stable", None, Some(1));
        }
        assert_eq!(history.candidates(&options, "Stable", Some("site.test"), &[])[0], "Fast", "site failure is remembered after global recovery");
        history.sites.get_mut(&("site.test".into(), "Stable".into())).unwrap().updated = Instant::now() - Duration::from_secs(3601);
        assert_eq!(history.candidates(&options, "Stable", Some("site.test"), &[])[0], "Stable");
        assert_eq!(history.candidates(&options, "Stable", None, &[("Stable".into(), 100.0)])[0], "Fast", "priority scales observed scores");
    }
    #[tokio::test]
    async fn stream_observation_distinguishes_first_response_eof_and_cancellation() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let history = Arc::new(Mutex::new(QualityHistory::default()));
        let target = Target::new("first.test", 443);
        let (client, mut server) = tokio::io::duplex(64);
        let mut stream = observed_stream(Box::new(client), history.clone(), "Good", &target, Instant::now());
        stream.write_all(b"hello").await.unwrap();
        let mut data = [0; 5];
        server.read_exact(&mut data).await.unwrap();
        server.write_all(b"ok").await.unwrap();
        let mut reply = [0; 2];
        stream.read_exact(&mut reply).await.unwrap();
        assert!(history.lock().sites[&("first.test".into(), "Good".into())].success);
        let (client, server) = tokio::io::duplex(64);
        let mut stream = observed_stream(Box::new(client), history.clone(), "Bad", &target, Instant::now());
        stream.write_all(b"hello").await.unwrap();
        drop(server);
        assert_eq!(stream.read(&mut reply).await.unwrap(), 0);
        assert!(!history.lock().sites[&("first.test".into(), "Bad".into())].success);
        let (client, _server) = tokio::io::duplex(64);
        let mut stream = observed_stream(Box::new(client), history.clone(), "Cancelled", &target, Instant::now());
        stream.write_all(b"hello").await.unwrap();
        drop(stream);
        assert!(!history.lock().nodes.contains_key("Cancelled"), "client cancellation is not evidence of proxy failure");
    }
    #[tokio::test]
    async fn udp_observer_keeps_each_direction_moving_when_the_other_is_saturated() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        for congested_download in [true, false] {
            let history = Arc::new(Mutex::new(QualityHistory::default()));
            let (inner, mut remote) = crate::udp::pipe_pair();
            let mut client = observed_udp(inner, history, "UDP");
            let count = Arc::new(AtomicUsize::new(0));
            let sending = if congested_download { remote.tx.clone() } else { client.tx.clone() };
            let progress = count.clone();
            let producer = tokio::spawn(async move {
                for _ in 0..600 {
                    sending.send(crate::udp::Packet { addr: Target::new("busy.test", 443), data: vec![1] }).await.unwrap();
                    progress.fetch_add(1, Ordering::SeqCst);
                }
            });
            tokio::time::timeout(Duration::from_secs(2), async {
                while count.load(Ordering::SeqCst) < 512 {
                    tokio::task::yield_now().await;
                }
            })
            .await
            .unwrap();
            let packet = crate::udp::Packet { addr: Target::new("independent.test", 443), data: vec![9] };
            let received = if congested_download {
                client.tx.send(packet).await.unwrap();
                tokio::time::timeout(Duration::from_secs(1), remote.rx.recv()).await.unwrap().unwrap()
            } else {
                remote.tx.send(packet).await.unwrap();
                tokio::time::timeout(Duration::from_secs(1), client.rx.recv()).await.unwrap().unwrap()
            };
            assert_eq!(received.data, vec![9]);
            producer.abort();
        }
        // Keep the outbound channel full before the observer sees this packet.
        // No response timer should start for payload that has not been enqueued.
        let history = Arc::new(Mutex::new(QualityHistory::default()));
        let (inner, _remote) = crate::udp::pipe_pair();
        for _ in 0..256 {
            inner.tx.send(crate::udp::Packet { addr: Target::new("queued.test", 443), data: vec![1] }).await.unwrap();
        }
        let observed = observed_udp(inner, history.clone(), "Blocked");
        observed.tx.send(crate::udp::Packet { addr: Target::new("not-sent.test", 443), data: vec![2] }).await.unwrap();
        tokio::time::sleep(Duration::from_millis(4100)).await;
        assert!(!history.lock().nodes.contains_key("Blocked"), "outbound queue backpressure must not count as missing remote replies");
    }

    #[tokio::test]
    async fn udp_observation_tracks_real_channel_response_and_silent_failure() {
        let history = Arc::new(Mutex::new(QualityHistory::default()));
        let (inner, mut remote) = crate::udp::pipe_pair();
        let mut observed = observed_udp(inner, history.clone(), "UDP");
        observed.tx.send(crate::udp::Packet { addr: Target::new("one.test", 53), data: vec![1] }).await.unwrap();
        let packet = remote.rx.recv().await.unwrap();
        remote.tx.send(packet).await.unwrap();
        assert_eq!(observed.rx.recv().await.unwrap().data, vec![1]);
        assert!(history.lock().sites[&("one.test".into(), "UDP".into())].success);
        observed.tx.send(crate::udp::Packet { addr: Target::new("silent.test", 53), data: vec![2] }).await.unwrap();
        remote.rx.recv().await.unwrap();
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                if history.lock().sites.get(&("silent.test".into(), "UDP".into())).is_some_and(|site| !site.success) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        })
        .await
        .unwrap();
    }
}
