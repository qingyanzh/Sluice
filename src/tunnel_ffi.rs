//! C ABI for NEPacketTunnelProvider. The descriptor carries framed IP packets.
use anyhow::{bail, Context, Result};
use parking_lot::Mutex;
use std::{
    ffi::{c_char, CStr},
    os::fd::FromRawFd,
    sync::Arc,
    time::Duration,
};
use tokio::sync::oneshot;

struct Running {
    stop: Option<oneshot::Sender<()>>,
    worker: std::thread::JoinHandle<()>,
}
enum TunnelState {
    Stopped,
    Running(Running),
    Stopping,
}
static RUNNING: Mutex<TunnelState> = Mutex::new(TunnelState::Stopped);
static STOPPED: parking_lot::Condvar = parking_lot::Condvar::new();
static ERROR: Mutex<String> = Mutex::new(String::new());

/// Takes ownership of fd even on failure. Only one embedded runtime may run at a time.
/// # Safety
/// path and dns must be NUL-terminated UTF-8; fd must be an owned Unix stream socket.
#[no_mangle]
pub unsafe extern "C" fn sluice_tunnel_start(fd: i32, path: *const c_char, dns: *const c_char) -> i32 {
    crate::diag::mark_started();
    let wire = std::os::unix::net::UnixStream::from_raw_fd(fd);
    let result = (|| -> Result<()> {
        let mut running = RUNNING.lock();
        if !matches!(*running, TunnelState::Stopped) {
            bail!("packet tunnel is already running");
        }
        if path.is_null() || dns.is_null() {
            bail!("missing tunnel configuration");
        }
        let path = CStr::from_ptr(path).to_str()?.to_owned();
        let upstream = CStr::from_ptr(dns)
            .to_str()?
            .split(',')
            .filter(|s| !s.is_empty())
            .map(|s| s.parse().map(|ip| std::net::SocketAddr::new(ip, 53)))
            .collect::<std::result::Result<Vec<_>, _>>()?;
        let (stop_tx, stop_rx) = oneshot::channel();
        let (ready_tx, ready_rx) = std::sync::mpsc::sync_channel(1);
        let worker = std::thread::spawn(move || {
            let result = (|| -> Result<()> {
                let runtime = tokio::runtime::Builder::new_multi_thread().enable_all().build()?;
                runtime.block_on(async move {
                    let start = tokio::time::timeout(Duration::from_secs(40), async {
                        crate::util::set_egress(crate::util::Egress { if_index: None, dns: upstream });
                        let cfg = crate::reload::read_config(&path)?;
                        crate::capability::record_process();
                        crate::capability::set("enhanced-mode", "network-extension", "");
                        let (cfg, router, refresh) = crate::reload::build_for_startup(cfg, &path).await?;
                        crate::problem::set("gateway", cfg.general.gateway_mode.then(|| crate::problem::Problem::new(crate::problem::Code::GatewayNeedsHelper)));
                        if cfg.general.gateway_mode {
                            log::warn!("gateway-mode needs the helper backend (enhanced-backend = helper); the system extension cannot turn on IP forwarding, so other devices are not served");
                        }
                        let mtu = cfg.general.tun_mtu.unwrap_or(1500);
                        let range = cfg.general.fake_ip_range.as_deref().unwrap_or("198.18.0.0/15");
                        let (net, prefix) = range.split_once('/').context("invalid fake-ip-range")?;
                        let (net, prefix): (std::net::Ipv4Addr, u8) = (net.parse()?, prefix.parse()?);
                        // The same table as the helper's core, kept in the profile owner's cache
                        // and used by every entry point here too (`Router::destination`).
                        let pool = Arc::new(match crate::fakeip::Store::for_profile(std::path::Path::new(&path)) {
                            Ok(store) => crate::fakeip::Pool::open(net, prefix, store),
                            Err(error) => {
                                log::warn!("fake IPs: kept in memory only, the profile owner's cache is unknown: {error}");
                                crate::problem::set("fakeip", Some(crate::problem::Problem::new(crate::problem::Code::FakeIpMemoryOnly).raw(error.to_string())));
                                crate::fakeip::Pool::new(net, prefix)
                            }
                        });
                        let installed = crate::fakeip::install(pool.clone());
                        let fake = Arc::new(crate::dns::FakeDns::with_pool(pool, crate::util::egress_dns()));
                        wire.set_nonblocking(true)?;
                        let wire = tokio::net::UnixStream::from_std(wire)?;
                        crate::reload::watch_network();
                        let reloader = crate::reload::Reloader::start(router, &cfg, &path);
                        reloader.spawn_triggers()?;
                        let mut tasks = tokio::task::JoinSet::new();
                        for (name, address) in [("HTTP", cfg.general.http_listen), ("SOCKS5", cfg.general.socks5_listen)] {
                            if let Some(address) = address {
                                let listener = crate::util::listen_tcp(&address, Duration::ZERO).await.map_err(|e| crate::util::listen_error(name, &address, e))?;
                                let handle = reloader.handle.clone();
                                tasks.spawn(async move {
                                    loop {
                                        let (socket, _) = listener.accept().await?; let router = handle.current();
                                        tokio::spawn(async move { let _ = if name == "HTTP" { crate::inbound::http_conn(socket, router).await } else { crate::inbound::socks5_conn(socket, router).await }; });
                                    }
                                    #[allow(unreachable_code)] Ok::<_, anyhow::Error>(())
                                });
                            }
                        }
                        if let Some(address) = cfg.general.api_listen {
                            let listener = crate::util::listen_tcp(&address, Duration::ZERO).await.map_err(|e| crate::util::listen_error("api", &address, e))?;
                            tasks.spawn(crate::api::serve_listener(listener, reloader.clone()));
                        }
                        tasks.spawn(crate::tun::serve(crate::packet_bridge::PacketBridge::new(wire), mtu, reloader.handle.clone(), fake));
                        reloader.mark_ready();
                        if refresh { reloader.spawn_startup_refresh(); }
                        Ok::<_, anyhow::Error>((tasks, installed))
                    }).await.unwrap_or_else(|_| Err(anyhow::anyhow!("tunnel startup exceeded 40 seconds")));
                    match start {
                        // `_installed` keeps the fake-IP table until the tunnel stops.
                        Ok((mut tasks, _installed)) => {
                            let _ = ready_tx.send(Ok(()));
                            tokio::select! { _ = stop_rx => {}, result = tasks.join_next() => {
                                match result {
                                    Some(Ok(Err(error))) => *ERROR.lock() = format!("{error:#}"),
                                    Some(Err(error)) => *ERROR.lock() = error.to_string(),
                                    _ => {},
                                }
                            } }
                            tasks.abort_all();
                        }
                        Err(error) => { let _ = ready_tx.send(Err(format!("{error:#}"))); }
                    }
                });
                runtime.shutdown_timeout(Duration::from_secs(2));
                Ok(())
            })();
            if let Err(error) = result {
                *ERROR.lock() = format!("{error:#}");
            }
        });
        match ready_rx.recv_timeout(Duration::from_secs(45)) {
            Ok(Ok(())) => {
                *running = TunnelState::Running(Running { stop: Some(stop_tx), worker });
                Ok(())
            }
            response => {
                let _ = stop_tx.send(());
                let _ = worker.join();
                bail!("tunnel startup failed: {response:?}")
            }
        }
    })();
    match result {
        Ok(()) => 0,
        Err(error) => {
            *ERROR.lock() = format!("{error:#}");
            -1
        }
    }
}

pub fn request_stop() -> bool {
    let mut running = RUNNING.lock();
    match &mut *running {
        TunnelState::Running(running) => {
            if let Some(stop) = running.stop.take() {
                let _ = stop.send(());
            }
            true
        }
        // A shutdown request in a stopping NE must not fall back to SIGTERM.
        TunnelState::Stopping => true,
        TunnelState::Stopped => false,
    }
}

#[no_mangle]
pub extern "C" fn sluice_tunnel_stop() {
    let mut running = {
        let mut state = RUNNING.lock();
        if matches!(*state, TunnelState::Stopping) {
            while matches!(*state, TunnelState::Stopping) {
                STOPPED.wait(&mut state);
            }
            // This caller joined the existing stop; it must not stop a replacement
            // that acquired the lock before this waiter resumed.
            return;
        }
        match std::mem::replace(&mut *state, TunnelState::Stopping) {
            TunnelState::Running(running) => running,
            TunnelState::Stopped => {
                *state = TunnelState::Stopped;
                return;
            }
            TunnelState::Stopping => unreachable!(),
        }
    };
    if let Some(stop) = running.stop.take() {
        let _ = stop.send(());
    }
    let _ = running.worker.join();
    *RUNNING.lock() = TunnelState::Stopped;
    STOPPED.notify_all();
}

/// # Safety
/// buffer must have capacity writable bytes.
#[no_mangle]
pub unsafe extern "C" fn sluice_tunnel_error(buffer: *mut c_char, capacity: usize) -> usize {
    let error = ERROR.lock();
    let bytes = error.as_bytes();
    if capacity == 0 || buffer.is_null() {
        return bytes.len();
    }
    let count = bytes.len().min(capacity - 1);
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), buffer.cast(), count);
    *buffer.add(count) = 0;
    count
}

/// The extension's network recovery decision is owned here, alongside the core's
/// physical-network reader. Unknown readings never turn into a disconnect.
#[derive(Default)]
struct PhysicalRecovery {
    previous: Option<crate::policy::PhysicalNetwork>,
    disconnected: bool,
}
impl PhysicalRecovery {
    fn observe(&mut self, reading: Option<crate::policy::PhysicalNetwork>) -> bool {
        let Some(mut network) = reading else {
            return false;
        };
        network.dns.sort();
        network.dns.dedup();
        if network.interface.is_empty() {
            self.disconnected = self.previous.is_some();
            return false;
        }
        let changed = self.previous.as_ref().is_some_and(|old| old != &network) || self.disconnected;
        self.previous = Some(network);
        self.disconnected = false;
        changed
    }
}
static PHYSICAL_RECOVERY: Mutex<PhysicalRecovery> = Mutex::new(PhysicalRecovery { previous: None, disconnected: false });

/// Reset at extension lifecycle boundaries, not during an internal recovery.
#[no_mangle]
pub extern "C" fn sluice_network_reset() {
    *PHYSICAL_RECOVERY.lock() = PhysicalRecovery::default();
}

/// 1 requests recovery; 0 means unchanged, disconnected or unreadable. This does
/// not execute system commands or start/stop the runtime.
#[no_mangle]
pub extern "C" fn sluice_network_changed() -> i32 {
    PHYSICAL_RECOVERY.lock().observe(crate::policy::read_physical_network()) as i32
}

/// Physical service DNS only. No shell or fake/system resolver fallback in NE.
/// Returns required byte count; a short buffer receives no partial DNS list.
/// # Safety
/// A non-null buffer must have capacity writable bytes.
#[no_mangle]
pub unsafe extern "C" fn sluice_physical_dns(buffer: *mut c_char, capacity: usize) -> usize {
    let dns = crate::policy::physical_network().dns.iter().map(ToString::to_string).collect::<Vec<_>>().join(",");
    let bytes = dns.as_bytes();
    if !buffer.is_null() && capacity > 0 {
        *buffer = 0;
        if capacity > bytes.len() {
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), buffer.cast(), bytes.len());
            *buffer.add(bytes.len()) = 0;
        }
    }
    bytes.len()
}

/// The physical network's settled IPv6 (`ipv6net::settled_now`) for the system extension, which
/// sets the tunnel's IPv6 itself: 0 none (no IPv6 settings, so apps fall back to IPv4 at once as
/// on the network itself), 1 usable but still settling (keep what is set, ask again after
/// `ipv6net::SETTLE`), 2 usable (capture IPv6).
#[no_mangle]
pub extern "C" fn sluice_ipv6_reach() -> i32 {
    match crate::ipv6net::settled_now() {
        crate::ipv6net::Reach::Absent => 0,
        crate::ipv6net::Reach::Settling => 1,
        crate::ipv6net::Reach::Usable => 2,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::fd::IntoRawFd;

    #[test]
    fn physical_recovery_preserves_unknown_and_reacts_in_both_directions() {
        let a = crate::policy::PhysicalNetwork { interface: "en0".into(), dns: vec!["192.0.2.1".parse().unwrap()], ..Default::default() };
        let mut tracker = PhysicalRecovery::default();
        assert!(!tracker.observe(None));
        assert!(!tracker.observe(Some(a.clone())));
        assert!(!tracker.observe(None));
        assert!(!tracker.observe(Some(a.clone())));
        assert!(!tracker.observe(Some(Default::default())));
        assert!(!tracker.observe(None));
        assert!(tracker.observe(Some(a.clone())));
        assert!(!tracker.observe(Some(a.clone())));
        let mut b = a.clone();
        b.dns = vec!["192.0.2.2".parse().unwrap()];
        assert!(tracker.observe(Some(b)));
        assert!(tracker.observe(Some(a.clone())));
        let mut b = a.clone();
        b.interface = "en7".into();
        assert!(tracker.observe(Some(b)));
        assert!(tracker.observe(Some(a)));
    }

    #[test]
    fn physical_dns_never_publishes_a_truncated_list() {
        let mut buffer = [42i8; 1];
        unsafe {
            sluice_physical_dns(buffer.as_mut_ptr(), buffer.len());
        }
        assert_eq!(buffer[0], 0);
        unsafe {
            sluice_physical_dns(std::ptr::null_mut(), 0);
        }
    }

    #[test]
    fn extension_network_facts_have_one_source() {
        let swift = include_str!("../apps/macos/Sources/SluiceTunnel/PacketTunnelProvider.swift");
        for duplicate in ["SCDynamicStore", "NWPathMonitor", "interface.hasPrefix", "physicalSignature"] {
            assert!(!swift.contains(duplicate), "extension must read core facts: {duplicate}");
        }
        let app = include_str!("../apps/macos/Sources/SluiceApp/App/SluiceApp.swift");
        assert!(app.contains("self.core?.coreOwnsTheNetwork == true { return }"), "path monitoring is fallback only");
        for file in [
            include_str!("../apps/macos/Sources/SluiceApp/Takeover/TakeoverKeeper.swift"),
            include_str!("../apps/macos/Sources/SluiceApp/Core/Core+SystemProxy.swift"),
        ] {
            assert!(!file.contains("SystemProxy.hasPrimaryService()"), "runtime decisions read the core's primary service");
        }
        for api in ["sluice_physical_dns", "sluice_network_changed", "sluice_network_reset"] {
            assert!(swift.contains(api));
        }
    }

    #[test]
    fn stopping_blocks_restart_until_the_worker_has_finished_without_running_a_tunnel() {
        let (stop_tx, stop_rx) = oneshot::channel();
        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let worker = std::thread::spawn(move || {
            let _ = stop_rx.blocking_recv();
            entered_tx.send(()).unwrap();
            release_rx.recv().unwrap();
        });
        *RUNNING.lock() = TunnelState::Running(Running { stop: Some(stop_tx), worker });
        let first = std::thread::spawn(|| sluice_tunnel_stop());
        entered_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        assert!(request_stop(), "an embedded shutdown during stop must not signal the host process");
        let (wire, _peer) = std::os::unix::net::UnixStream::pair().unwrap();
        assert_eq!(unsafe { sluice_tunnel_start(wire.into_raw_fd(), std::ptr::null(), std::ptr::null()) }, -1);
        assert!(ERROR.lock().contains("already running"), "restart is refused before configuration/runtime setup");
        let (done_tx, done_rx) = std::sync::mpsc::channel();
        let second = std::thread::spawn(move || {
            sluice_tunnel_stop();
            done_tx.send(()).unwrap();
        });
        assert!(done_rx.recv_timeout(Duration::from_millis(20)).is_err(), "a concurrent stop also waits for cleanup");
        release_tx.send(()).unwrap();
        first.join().unwrap();
        second.join().unwrap();
        assert!(!request_stop());
        assert!(matches!(*RUNNING.lock(), TunnelState::Stopped));
    }
}
