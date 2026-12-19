use sluice::*;

use std::sync::Arc;

use std::net::{IpAddr, Ipv4Addr, SocketAddr};

use anyhow::{anyhow, bail, Context, Result};

use reload::{build, read_config};
use util::Target;

const USAGE: &str = "\
Sluice — rule-based network proxy

usage:
  sluice run   <config.conf>                 start the proxy
  sluice check [--cached|--structure] <config.conf>     validate the config (--structure: with the node library, no downloads)
  sluice route <config.conf> <host[:port]> [--process name] [--src ip:port]
               [--proto TCP|UDP|HTTP|HTTPS|QUIC] [--in-port port] [--url url]
                                           show which rule and outbound a target uses
  sluice convert <share-link>                print a share link as a [Proxy] line
  sluice nodes <config.conf>                 list subscription node references as JSON
  sluice catalog <config.conf>               inspect nodes and groups without listeners
  sluice detach-profile <config.conf>        print a managed profile as local groups and rules (JSON)
  sluice smart-profile <base.conf> <smart-cn|smart-global> [name=address]...  print a smart profile (nodes from the node library)
  sluice import-nodes <file|->              read pasted nodes as node library lines and chains (JSON)
  sluice module-preview <path|url> <dir>    a module's name, arguments and sections (JSON)
  sluice probe <config.conf> <node> [url]     test one outbound without starting the proxy
  sluice ip-info --direct                       show public IP and location without starting proxy
  sluice probe-group <config.conf> <group> [--stream] test members without starting the proxy
  sluice mitm gen-ca [--force]               create the HTTPS decryption CA (not installed)
  sluice diag export <out.zip> [config.conf] write a redacted diagnostics bundle";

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
    match egress_self_test(&upstream).await {
        Ok(()) => log::info!("egress self-test via {iface} before routes: ok"),
        Err(e) => log::warn!("egress self-test via {iface} before routes FAILED: {e:#}"),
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
    match egress_self_test(&upstream).await {
        Ok(()) => log::info!("egress self-test via {iface} after routes: ok"),
        Err(e) => log::warn!(
            "egress self-test via {iface} after routes FAILED: {e:#}; traffic bound to {iface} is being blocked \
             (another VPN or network extension enforcing its tunnel?)"
        ),
    }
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
/// `println!` that ignores a closed stdout: the app may stop reading a probe's output, and a
/// write to a broken pipe must not panic (it used to, leaving a crash report).
macro_rules! outln {
    ($($arg:tt)*) => {{ use std::io::Write as _; let _ = writeln!(std::io::stdout(), $($arg)*); }};
}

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
    // `run --privileged-fd <n> <config>`: an unprivileged core whose system changes go to the
    // `sluice netops` on the other end of socket <n>.
    if args.len() == 4 && args[0] == "run" && args[1] == "--privileged-fd" {
        let fd: i32 = args[2].parse().context("--privileged-fd needs a descriptor number")?;
        privileged::connect(fd)?;
        args.drain(1..3);
    }
    // `run --netops-child <uid> <config>`: the user half of a split core (root was given up
    // in `main`); `run --as-owner <config>` that did not split runs here as it is.
    if args.len() == 4 && args[0] == "run" && args[1] == "--netops-child" {
        privileged::connect_child()?;
        args.drain(1..3);
    }
    if args.len() == 3 && args[0] == "run" && args[1] == "--as-owner" {
        args.remove(1);
    }
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match args.as_slice() {
        ["check", "--structure", path] => {
            // The profile and the node library next to it, without downloading or building:
            // the library's format, name clashes and chain hops.
            let mut cfg = read_config(path)?;
            let base = std::path::Path::new(path).parent().unwrap_or(std::path::Path::new("."));
            subscription::merge_node_library(&mut cfg, base)?;
            outln!("structure OK: {} subscriptions, {} proxies, {} groups", cfg.providers.len(), cfg.proxies.len(), cfg.groups.len());
        }
        ["check", path] | ["check", "--cached", path] => {
            let load = build(read_config(path)?, path, true);
            let (cfg, _) = if args.len() == 3 { sluice::ruleset::with_cached_validation(load).await? } else { load.await? };
            outln!("config OK: {} proxies, {} groups, {} rules", cfg.proxies.len(), cfg.groups.len(), cfg.rules.len());
        }
        ["route", path, target, context @ ..] => {
            let mut ctx = rule::ConnInfo::default();
            let (options, remainder) = context.as_chunks::<2>();
            for pair in options {
                match pair {
                    ["--process", name] => ctx = ctx.with_process(name),
                    ["--src", src] => ctx.src = Some(src.parse().context("bad --src address")?),
                    ["--proto", proto] => ctx.proto = rule::Proto::parse(proto)?,
                    ["--in-port", port] => ctx.in_port = Some(port.parse().context("bad --in-port")?),
                    ["--url", url] => ctx.url = Some(url.to_string()),
                    _ => bail!("unknown route option {:?}", pair[0]),
                }
            }
            if !remainder.is_empty() {
                bail!("route option needs a value");
            }
            let (_, router) = build(read_config(path)?, path, true).await?;
            let router = std::sync::Arc::new(router);
            router.scripts.bind(&router);
            let t = Target::parse_authority(target, 443)?;
            let d = if context.is_empty() { router.decide(&t).await? } else { router.decide_with(&t, &ctx).await? };
            outln!("{t}\n  rule:     {}\n  policy:   {}\n  outbound: {}", d.rule, d.policy, d.outbound);
        }
        // The root half of a core that runs as a user: serves privileged operations on <n>.
        ["netops", "--fd", fd] => {
            use std::os::fd::FromRawFd;
            let fd: i32 = fd.parse().context("--fd needs a descriptor number")?;
            let stream = unsafe { std::os::unix::net::UnixStream::from_raw_fd(fd) };
            tokio::task::spawn_blocking(move || privileged::serve(stream, privileged::Host::system())).await??;
        }
        ["module-preview", source, base] => {
            let text = sluice::ruleset::fetch_validated(source, std::path::Path::new(base), std::time::Duration::ZERO, None, |_| Ok(())).await?.text;
            outln!("{}", serde_json::to_string(&sluice::module::preview(&text)?)?);
        }
        ["import-nodes", source] => {
            let text = if *source == "-" { std::io::read_to_string(std::io::stdin())? } else { std::fs::read_to_string(source)? };
            outln!("{}", serde_json::to_string(&subscription::manual_nodes(&text))?);
        }
        ["convert", link] => {
            let (name, def) = subscription::parse_link(link)?;
            outln!("{}", def.to_line(name.as_deref().unwrap_or("Imported")));
        }
        ["nodes", path] => {
            let mut cfg = read_config(path)?;
            let base = std::path::Path::new(path).parent().unwrap_or(std::path::Path::new("."));
            subscription::merge_node_library(&mut cfg, base)?;
            sluice::resource_cache::with_profile(path, sluice::resource_cache::transaction(subscription::expand(&mut cfg, base, true))).await?;
            outln!("{}", serde_json::to_string(&cfg.subscription_nodes)?);
        }
        ["smart-profile", base, variant, subscriptions @ ..] => {
            let base_text = std::fs::read_to_string(base)?;
            let subscriptions: Vec<(String, String)> = subscriptions
                .iter()
                .map(|s| {
                    s.split_once('=').map(|(n, u)| (n.trim().to_string(), u.trim().to_string())).ok_or_else(|| anyhow!("expected name=address, got {s:?}"))
                })
                .collect::<Result<_>>()?;
            print!("{}", profile_import::smart_profile(&base_text, variant, &subscriptions)?);
        }
        ["detach-profile", path] => {
            let text = std::fs::read_to_string(path)?;
            let cfg = config::Config::parse(&text)?;
            let base = std::path::Path::new(path).parent().unwrap_or(std::path::Path::new("."));
            // The last download is what the profile shows now; fetch only when there is none.
            let mut sources = std::collections::HashMap::new();
            for provider in cfg.providers.iter().filter(|p| p.template) {
                let fetched = sluice::resource_cache::with_profile(
                    path,
                    ruleset::fetch_validated(
                        &provider.path,
                        base,
                        std::time::Duration::from_secs(10 * 365 * 86400),
                        provider.user_agent.as_deref(),
                        |_| Ok(()),
                    ),
                )
                .await
                .with_context(|| format!("subscription {:?}", provider.name))?;
                sources.insert(provider.name.clone(), fetched.text);
            }
            // The node library's names are taken too: a detached group must not take one.
            let mut library = config::Config::parse("")?;
            sluice::subscription::merge_node_library(&mut library, base)?;
            let reserved: std::collections::HashSet<String> = library
                .proxies
                .iter()
                .map(|(n, _)| n.clone())
                .chain(library.groups.iter().map(|g| g.name.clone()))
                .chain(library.providers.iter().map(|p| p.name.clone()))
                .collect();
            outln!("{}", serde_json::to_string(&profile_import::detach_reserving(&text, &sources, &reserved)?)?);
        }
        // One node's share link, from its proxy line (`name = type, …`), for the app's 拷贝: the
        // link reads back as the same node or there is none (`share_link`).
        ["share-link", line] => {
            let cfg = config::Config::parse(&format!("[Proxy]\n{line}\n"))?;
            let (name, def) = cfg.proxies.first().ok_or_else(|| anyhow::anyhow!("not a proxy line"))?;
            outln!("{}", sluice::share_link::share_link(name, def)?);
        }
        ["catalog", path, rest @ ..] if rest.is_empty() || rest == ["--refresh"] => {
            let (cfg, router) = sluice::resource_cache::with_profile(
                path,
                sluice::resource_cache::transaction(async {
                    let cfg = config::Config::parse(&std::fs::read_to_string(path)?)?;
                    let base = std::path::Path::new(path).parent().unwrap_or(std::path::Path::new("."));
                    let mut cfg = sluice::module::apply(cfg, base, false).await?;
                    reload::load_node_regions(&mut cfg, path);
                    subscription::merge_node_library(&mut cfg, base)?;
                    subscription::with_refresh(rest == ["--refresh"], subscription::expand(&mut cfg, base, false)).await?;
                    let router = router::Router::new(&cfg)?;
                    Ok((cfg, router))
                }),
            )
            .await?;
            reload::restore_selections(&router, path);
            router.refresh_network_environment().await;
            let groups: Vec<_> = router.groups().into_iter().map(|g| serde_json::json!({
                "group":g.name, "type":g.kind, "selected":g.selected,"url":g.url,"interval":g.interval,"tolerance":g.tolerance,"latency_metric":g.latency_metric.map(|m| m.name()),"parameters":g.parameters,"note":g.note,
                "options":g.options.into_iter().map(|o| serde_json::json!({"name":o.name,"latency_ms":null})).collect::<Vec<_>>()
            })).collect();
            let warnings: Vec<_> =
                cfg.subscriptions.iter().filter_map(|s| s.last_error.as_ref().map(|error| diag::redact(&format!("{}: {error}", s.group)))).collect();
            let rules: Vec<_> = cfg
                .rules
                .iter()
                .enumerate()
                .map(|(i, r)| {
                    let origin = cfg.rule_origins.get(i).cloned().flatten().map(|o| serde_json::json!({"source": o.source, "id": o.id, "kind": o.kind}));
                    serde_json::json!({"rule": r.matcher.to_string(), "policy": r.policy, "origin": origin})
                })
                .collect();
            outln!(
                "{}",
                serde_json::json!({"nodes":cfg.subscription_nodes, "groups":groups,"rules":rules,"warnings":warnings,"subscriptions":cfg.subscriptions,"problems":sluice::problem::of_config(&cfg),"node_scope_missing":cfg.node_scope_missing,"modules":cfg.module_status,"scripts":cfg.scripts,"scripting":cfg.general.scripting.unwrap_or(true)})
            );
        }
        ["ip-info", "--direct"] => {
            ip_info::prepare_direct_lookup();
            let config = config::Config::parse("[Rule]\nFINAL,DIRECT\n")?;
            let router = router::Router::new(&config)?;
            outln!("{}", ip_info::lookup(&router, "DIRECT", None, "en").await?);
        }
        ["ip-info", "--direct", "--family", family, "--lang", lang] => {
            ip_info::prepare_direct_lookup();
            let config = config::Config::parse("[Rule]\nFINAL,DIRECT\n")?;
            let router = router::Router::new(&config)?;
            outln!("{}", ip_info::lookup(&router, "DIRECT", Some(family.parse()?), lang).await?);
        }
        ["probe-group", path, group, "--stream"] => {
            use std::io::Write;
            let (_, router) = build(read_config(path)?, path, false).await?;
            reload::restore_selections(&router, path);
            let router = Arc::new(router);
            let url = router.test_url(group).to_string();
            let results = router
                .check_group_progress(group, 16, sluice::stats::node_tests::Source::Cli, |name, result, progress| {
                    outln!("{}", api::group_progress_json(name, result, progress, &url));
                    let _ = std::io::stdout().flush();
                })
                .await
                .ok_or_else(|| anyhow!("no such group {group:?}"))?;
            outln!("{}", api::group_complete_json(&router, group, &results));
            // The records go to the history's writer thread; written before the process exits.
            let history = router.test_history();
            tokio::task::spawn_blocking(move || history.flush()).await?;
        }
        ["probe-group", path, group] => {
            let (_, router) = build(read_config(path)?, path, false).await?;
            reload::restore_selections(&router, path);
            let router = Arc::new(router);
            let results = router.check_group(group, sluice::stats::node_tests::Source::Cli).await.ok_or_else(|| anyhow!("no such group {group:?}"))?;
            let selected = router.groups().into_iter().find(|g| g.name == *group).unwrap().selected;
            let results: Vec<serde_json::Value> =
                results.iter().map(|(name, result)| serde_json::from_str(&api::health_result_json(name, result))).collect::<Result<_, _>>()?;
            outln!("{}", serde_json::json!({"tested":group,"selected":selected,"test_url":router.test_url(group),"results":results}));
            // The records go to the history's writer thread; written before the process exits.
            let history = router.test_history();
            tokio::task::spawn_blocking(move || history.flush()).await?;
        }
        ["probe", path, node, rest @ ..] if rest.len() <= 1 => {
            let (_, router) = build(read_config(path)?, path, false).await?;
            reload::restore_selections(&router, path);
            let url = rest.first().copied().unwrap_or_else(|| router.test_url(node));
            let result = router.test_node(node, url, router::PROBE_TIMEOUT, sluice::stats::node_tests::Source::Cli).await;
            outln!("{}", api::node_test_json(&router, node, url, &result));
            // The records go to the history's writer thread; written before the process exits.
            let history = router.test_history();
            tokio::task::spawn_blocking(move || history.flush()).await?;
        }
        ["mitm", "gen-ca"] => mitm::gen_ca(false)?,
        ["mitm", "gen-ca", "--force"] => mitm::gen_ca(true)?,
        ["diag", "export", out, rest @ ..] if rest.len() <= 1 => {
            let path = diag::export(std::path::Path::new(out), rest.first().copied())?;
            outln!("{}", path.display());
        }
        ["run", path] => {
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
        }
        _ => {
            outln!("{USAGE}");
            std::process::exit(2);
        }
    }
    Ok(())
}
