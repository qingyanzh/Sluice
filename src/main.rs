use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::Arc;

use anyhow::{anyhow, bail, Context, Result};
use sluice::reload::read_config;
use sluice::*;

mod cli;

/// Resolves a name through the egress path (bound interface + upstream DNS).
async fn egress_self_test(upstream: &[SocketAddr]) -> Result<()> {
    let ips = tokio::time::timeout(std::time::Duration::from_secs(5), dns::resolve_a("apple.com", upstream)).await.map_err(|_| anyhow!("timed out"))??;
    util::connect_tcp(&ips[0].to_string(), 443).await?;
    Ok(())
}

async fn start_tun(
    g: &config::General,
    profile: &str,
    handle: Arc<reload::RouterHandle>,
    tasks: &mut tokio::task::JoinSet<Result<()>>,
) -> Result<(sysnet::SystemGuard, sluice::fakeip::Installed)> {
    if g.enhanced_backend.as_deref() == Some("network-extension") {
        bail!("network-extension backend must be started by the macOS application");
    }
    if !sysnet::is_root() && !privileged::remote() {
        bail!("enhanced-mode needs root: run `sudo sluice run <config>`");
    }
    sysnet::restore_stale_backup();

    let range = g.fake_ip_range.as_deref().unwrap_or("198.18.0.0/15");
    let (net, prefix) = range.split_once('/').ok_or_else(|| anyhow!("bad fake-ip-range {range:?}"))?;
    let net: Ipv4Addr = net.parse().context("bad fake-ip-range")?;
    let prefix: u8 = prefix.parse().context("bad fake-ip-range")?;
    if !(8..=24).contains(&prefix) {
        bail!("fake-ip-range prefix must be between /8 and /24");
    }

    let probe = dns::FakeDns::new(net, prefix, Vec::new());
    let mut upstream: Vec<SocketAddr> = g
        .dns_server
        .iter()
        .map(|s| s.parse::<IpAddr>().map(|ip| SocketAddr::new(ip, 53)).with_context(|| format!("bad dns-server {s:?}")))
        .collect::<Result<_>>()?;
    let from_system = upstream.is_empty();
    if from_system {
        upstream = sysnet::system_dns(|ip| matches!(ip, IpAddr::V4(v4) if probe.contains(v4)));
    }
    if upstream.is_empty() {
        upstream = vec!["223.5.5.5:53".parse()?, "8.8.8.8:53".parse()?];
    }

    let vpns = sysnet::connected_vpns();
    sluice::problem::set("vpn", (!vpns.is_empty()).then(|| sluice::problem::Problem::new(sluice::problem::Code::VpnPresent).about("vpn", vpns.join("、"))));
    if !vpns.is_empty() {
        log::warn!("other VPN services are connected: {vpns:?}; Sluice's own connections bypass them through the physical network (use tun-excluded-routes for networks that must go through them)");
    }
    let iface = sysnet::default_interface()?;
    let if_index = sysnet::if_index(&iface).ok_or_else(|| anyhow!("no index for interface {iface}"))?;
    log::info!("egress via {iface}, upstream DNS {upstream:?}");
    util::set_egress(util::Egress { if_index: Some(if_index), dns: upstream.clone() });
    if from_system {
        sysnet::follow_dhcp_dns(&iface, &upstream, net, prefix);
    }
    // Only the log reads the answer, so the start waits no longer than a working network needs:
    // both tests ran to their own ends here, and offline the tunnel took 20 s to be ready.
    match tokio::time::timeout(std::time::Duration::from_millis(1500), egress_self_test(&upstream)).await {
        Ok(Ok(())) => log::info!("egress self-test via {iface} before routes: ok"),
        Ok(Err(e)) => log::warn!("egress self-test via {iface} before routes FAILED: {e:#}"),
        Err(_) => log::warn!("egress self-test via {iface} before routes: no answer in 1.5 s; starting anyway"),
    }

    // The fake-IP table for this run, kept in the profile owner's cache across restarts and
    // installed for every entry point (`Router::destination`) until enhanced mode stops.
    let pool = Arc::new(match sluice::fakeip::Store::for_profile(std::path::Path::new(profile)) {
        Ok(store) => sluice::fakeip::Pool::open(net, prefix, store),
        Err(error) => {
            log::warn!("fake IPs: kept in memory only, the profile owner's cache is unknown: {error}");
            sluice::problem::set("fakeip", Some(sluice::problem::Problem::new(sluice::problem::Code::FakeIpMemoryOnly).raw(error.to_string())));
            sluice::fakeip::Pool::new(net, prefix)
        }
    });
    let installed = sluice::fakeip::install(pool.clone());
    let fake = Arc::new(dns::FakeDns::with_pool(pool, upstream.clone()));
    let (tun_ip, dns_ip) = (fake.addr(1), fake.addr(2));
    if let Some(other) = sysnet::interface_with_address(&tun_ip.to_string()) {
        bail!(sluice::problem::Cause::new(
            sluice::problem::Code::TunConflict,
            format!(
                "{tun_ip} is already used by {other}, probably another proxy app's TUN. \
             Quit it first, or pick another fake-ip-range"
            )
        )
        .other(other));
    }
    let mtu = g.tun_mtu.unwrap_or(1500);
    let mut routes = sysnet::RoutePlan::new(range, &g.tun_included_routes, &g.tun_excluded_routes)?;
    routes.capture_ipv6 = handle.current().guard_config().block_ipv6_bypass;
    routes.refuse_ipv6 = g.ipv6 == Some(false);
    let (dev, name) = tun::create(tun_ip, dns_ip, mtu)?;
    log::info!("enhanced mode on {name} ({tun_ip}), fake IPs from {range}");
    let guard = sysnet::SystemGuard::apply(&name, range, &dns_ip.to_string(), &iface, &routes)?;
    tokio::spawn(async move {
        match egress_self_test(&upstream).await {
            Ok(()) => log::info!("egress self-test via {iface} after routes: ok"),
            Err(e) => log::warn!(
                "egress self-test via {iface} after routes FAILED: {e:#}; traffic bound to {iface} is being blocked \
                 (another VPN or network extension enforcing its tunnel?)"
            ),
        }
    });
    let mut guard = guard;
    if g.gateway_mode {
        // Devices that point their router and DNS at this Mac: forward their packets into the
        // tunnel and answer their DNS with fake IPs, like this Mac's own.
        guard.forwarding = Some(sysnet::ForwardingGuard::enable()?);
        let addr: std::net::SocketAddr = "0.0.0.0:53".parse().unwrap();
        let socket = match privileged::bind_dns(addr).context("gateway mode: listen for DNS on port 53")? {
            Some(socket) => {
                socket.set_nonblocking(true)?;
                tokio::net::UdpSocket::from_std(socket)?
            }
            None => tokio::net::UdpSocket::bind(addr).await.context("gateway mode: listen for DNS on port 53")?,
        };
        log::info!("gateway mode: answering DNS for this network on port 53");
        tasks.spawn(tun::serve_lan_dns(socket, fake.clone(), handle.clone()));
    }
    tasks.spawn(tun::serve(dev, mtu, handle, fake));
    Ok((guard, installed))
}

/// Block lifecycle signals before creating runtime workers. A dedicated sigwait thread
/// remains responsive even when an async task or a subprocess is busy. Detached/admin
/// launches may inherit SIGINT ignored, so reset the dispositions first.
fn main() {
    sluice::diag::mark_started();
    // A script worker (`script::worker_main`) is a child of `sluice run`: no signals, logging
    // or runtime of its own, and nothing else on its command line.
    if std::env::args().nth(1).as_deref() == Some("script-worker") && std::env::args().len() == 2 {
        sluice::script::worker_main();
    }
    // A core SluiceHelper starts as root splits here, before any thread exists: root stays
    // in netops, the core itself runs as the profile's owner (`privileged::prepare`).
    privileged::prepare(&std::env::args().skip(1).collect::<Vec<_>>());
    // This process may start the programs of external nodes; the Network Extension may not.
    sluice::external::enable();
    diag::install_panic_hook();
    let (stop_tx, stop_rx) = tokio::sync::oneshot::channel();
    unsafe {
        let mut signals: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut signals);
        for signal in [libc::SIGINT, libc::SIGTERM, libc::SIGHUP] {
            libc::signal(signal, libc::SIG_DFL);
            libc::sigaddset(&mut signals, signal);
        }
        assert_eq!(libc::pthread_sigmask(libc::SIG_BLOCK, &signals, std::ptr::null_mut()), 0);
        std::thread::spawn(move || {
            let mut signal = 0;
            if libc::sigwait(&signals, &mut signal) == 0 {
                // Do not log before notifying: a full stdout pipe can block logging.
                std::thread::spawn(|| {
                    // Last resort for stuck tasks/cleanup; process exit also closes utun.
                    std::thread::sleep(std::time::Duration::from_secs(8));
                    sluice::external::stop_all();
                    std::process::exit(1);
                });
                sysnet::request_shutdown();
                let _ = stop_tx.send(());
            }
        });
    }
    let runtime = tokio::runtime::Builder::new_multi_thread().enable_all().build().expect("runtime");
    let result = runtime.block_on(async {
        tokio::select! {
            biased;
            _ = stop_rx => Ok(()),
            result = run() => result,
        }
        // Dropping run first drops SystemGuard, restoring routes/DNS before runtime shutdown.
    });
    runtime.shutdown_timeout(std::time::Duration::from_millis(500));
    sluice::external::stop_all();
    if let Err(e) = result {
        // A closed stderr (the app already gone) must not turn an error exit into a panic.
        // The last line is the classified problem the app shows (`problem::fatal_line`).
        {
            use std::io::Write as _;
            let _ = writeln!(std::io::stderr(), "error: {e:#}\n{}", sluice::problem::fatal_line(&e));
        }
        std::process::exit(1);
    }
}

async fn run() -> Result<()> {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    let options: Vec<&str> = args.iter().map(String::as_str).collect();
    let extra = match options.as_slice() {
        // An unprivileged core whose system changes go to the `sluice netops` on the other end
        // of this socket.
        ["run", "--privileged-fd", fd, _] => {
            privileged::connect(fd.parse().context("--privileged-fd needs a descriptor number")?)?;
            2
        }
        // The user half of a split core (root was given up in `main`).
        ["run", "--netops-child", _, _] => {
            privileged::connect_child()?;
            2
        }
        // A core that did not split runs here as it is.
        ["run", "--as-owner", _] => 1,
        _ => 0,
    };
    if extra > 0 {
        args.drain(1..=extra);
    }
    match args.iter().map(String::as_str).collect::<Vec<_>>().as_slice() {
        ["run", path] => serve(path).await,
        args => cli::run(args).await,
    }
}

/// Runs the proxy until it is told to stop or a listener fails.
async fn serve(path: &str) -> Result<()> {
    // Scripts run in sandboxed `sluice script-worker` children of this process.
    sluice::script::enable_process_host();
    let cfg = read_config(path)?;
    diag::set_crash_config(path);
    diag::init_logging(cfg.general.loglevel.as_deref().unwrap_or("info"));
    sysnet::raise_fd_limit();
    capability::record_process();
    let (cfg, router, refresh) = reload::build_for_startup(cfg, path).await?;
    // Before the router starts its health checks: run before the network is read,
    // they failed every start (the kill switch had not yet let the core through).
    reload::watch_network();
    let reloader = reload::Reloader::start(router, &cfg, path);
    reloader.spawn_triggers()?;
    let handle = reloader.handle.clone();
    let g = cfg.general;
    let mut tasks = tokio::task::JoinSet::new();
    if let Some(addr) = g.http_listen.clone() {
        tasks.spawn(inbound::serve("HTTP", addr, handle.clone(), inbound::Protocol::Http));
    }
    if let Some(addr) = g.socks5_listen.clone() {
        tasks.spawn(inbound::serve("SOCKS5", addr, handle.clone(), inbound::Protocol::Socks5));
    }
    if let Some(addr) = g.api_listen.clone() {
        tasks.spawn(api::serve(addr, reloader.clone()));
    }
    capability::set("enhanced-mode", if g.enhanced_mode { "tun" } else { "off" }, "");
    // Held until shutdown; dropping it restores routes and DNS.
    let _system = if g.enhanced_mode { Some(start_tun(&g, path, handle.clone(), &mut tasks).await?) } else { None };
    reloader.mark_ready();
    if refresh {
        reloader.spawn_startup_refresh();
    }
    if tasks.is_empty() {
        bail!(sluice::problem::Cause::new(
            sluice::problem::Code::ConfigListenMissing,
            "nothing to listen on: set http-listen, socks5-listen or enhanced-mode in [General]"
        ));
    }
    if let Some(res) = tasks.join_next().await {
        res??;
    }
    Ok(())
}
