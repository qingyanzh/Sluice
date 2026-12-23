//! Every command but `run` (`main.rs`). They answer once and exit, except `netops`, the root half
//! of a core that runs as a user, which serves until that core ends.

use std::path::Path;
use std::sync::Arc;

use anyhow::{anyhow, bail, Context, Result};
use sluice::reload::{self, build, config_dir, read_config};
use sluice::router::Router;
use sluice::stats::node_tests::Source;
use sluice::util::Target;
use sluice::{api, config, diag, ip_info, mitm, privileged, profile_import, resource_cache, rule, ruleset, subscription};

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
  sluice local-files <config.conf>          the files on this Mac a profile or the node library reads (JSON)
  sluice module-preview <path|url> <dir>    a module's name, arguments and sections (JSON)
  sluice script-check                        check a script's options and syntax (JSON on stdin and stdout)
  sluice script-trial <dir>                  run a script on a sample without lasting effect (JSON on stdin and stdout)
  sluice probe <config.conf> <node> [url]     test one outbound without starting the proxy
  sluice ip-info --direct                       show public IP and location without starting proxy
  sluice probe-group <config.conf> <group> [--stream] test members without starting the proxy
  sluice mitm gen-ca [--force]               create the HTTPS decryption CA (not installed)
  sluice diag export <out.zip> [config.conf] write a redacted diagnostics bundle";

/// `println!` that ignores a closed stdout: the app may stop reading a probe's output, and a
/// write to a broken pipe must not panic (it used to, leaving a crash report).
macro_rules! outln {
    ($($arg:tt)*) => {{ use std::io::Write as _; let _ = writeln!(std::io::stdout(), $($arg)*); }};
}

/// Runs the command `args` names; prints the usage and exits with status 2 for any other.
pub async fn run(args: &[&str]) -> Result<()> {
    match args {
        ["check", "--structure", path] => check_structure(path)?,
        ["check", path] => check(path, false).await?,
        ["check", "--cached", path] => check(path, true).await?,
        ["route", path, target, options @ ..] => route(path, target, options).await?,
        // The root half of a core that runs as a user: serves privileged operations on <n>.
        ["netops", "--fd", fd] => netops(fd).await?,
        ["module-preview", source, base] => {
            let text = ruleset::fetch_validated(source, Path::new(base), std::time::Duration::ZERO, None, |_| Ok(())).await?.text;
            outln!("{}", serde_json::to_string(&sluice::module::preview(&text)?)?);
        }
        ["local-files", path] => {
            let text = std::fs::read_to_string(path).with_context(|| format!("read {path}"))?;
            outln!("{}", serde_json::to_string(&sluice::local_files::of(&text, config_dir(path)))?);
        }
        ["import-nodes", source] => {
            let text = if *source == "-" { std::io::read_to_string(std::io::stdin())? } else { std::fs::read_to_string(source)? };
            outln!("{}", serde_json::to_string(&subscription::manual_nodes(&text))?);
        }
        ["script-check"] => {
            let request = serde_json::from_reader(std::io::stdin())?;
            outln!("{}", serde_json::to_string(&sluice::script::trial::check(&request))?);
        }
        ["script-trial", base] => {
            let request = serde_json::from_reader(std::io::stdin())?;
            let host = sluice::script::ScriptHost::new(&config::Config::parse("")?);
            outln!("{}", host.trial(&request, Path::new(base)).await?);
        }
        ["convert", link] => {
            let (name, def) = subscription::parse_link(link)?;
            outln!("{}", def.to_line(name.as_deref().unwrap_or("Imported")));
        }
        ["nodes", path] => nodes(path).await?,
        ["smart-profile", base, variant, subscriptions @ ..] => smart_profile(base, variant, subscriptions)?,
        ["detach-profile", path] => detach_profile(path).await?,
        ["share-link", line] => share_link(line)?,
        ["catalog", path] => catalog(path, false).await?,
        ["catalog", path, "--refresh"] => catalog(path, true).await?,
        ["ip-info", "--direct"] => direct_ip_info(None, "en").await?,
        ["ip-info", "--direct", "--family", family, "--lang", lang] => direct_ip_info(Some(family), lang).await?,
        ["probe-group", path, group, "--stream"] => probe_group_stream(path, group).await?,
        ["probe-group", path, group] => probe_group(path, group).await?,
        ["probe", path, node] => probe(path, node, None).await?,
        ["probe", path, node, url] => probe(path, node, Some(url)).await?,
        ["mitm", "gen-ca"] => mitm::gen_ca(false)?,
        ["mitm", "gen-ca", "--force"] => mitm::gen_ca(true)?,
        ["diag", "export", out] => outln!("{}", diag::export(Path::new(out), None)?.display()),
        ["diag", "export", out, config] => outln!("{}", diag::export(Path::new(out), Some(config))?.display()),
        _ => {
            outln!("{USAGE}");
            std::process::exit(2);
        }
    }
    Ok(())
}

/// The profile and the node library next to it, without downloading or building: the library's
/// format, name clashes and chain hops.
fn check_structure(path: &str) -> Result<()> {
    let mut cfg = read_config(path)?;
    subscription::merge_node_library(&mut cfg, config_dir(path))?;
    outln!("structure OK: {} subscriptions, {} proxies, {} groups", cfg.providers.len(), cfg.proxies.len(), cfg.groups.len());
    Ok(())
}

async fn check(path: &str, cached: bool) -> Result<()> {
    let load = build(read_config(path)?, path, true);
    let (cfg, _) = if cached { ruleset::with_cached_validation(load).await? } else { load.await? };
    outln!("config OK: {} proxies, {} groups, {} rules", cfg.proxies.len(), cfg.groups.len(), cfg.rules.len());
    Ok(())
}

async fn route(path: &str, target: &str, options: &[&str]) -> Result<()> {
    let mut ctx = rule::ConnInfo::default();
    let (pairs, remainder) = options.as_chunks::<2>();
    for pair in pairs {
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
    let router = Arc::new(router);
    router.scripts.bind(&router);
    let target = Target::parse_authority(target, 443)?;
    let decision = if options.is_empty() { router.decide(&target).await? } else { router.decide_with(&target, &ctx).await? };
    outln!("{target}\n  rule:     {}\n  policy:   {}\n  outbound: {}", decision.rule, decision.policy, decision.outbound);
    Ok(())
}

async fn netops(fd: &str) -> Result<()> {
    use std::os::fd::FromRawFd;
    let fd: i32 = fd.parse().context("--fd needs a descriptor number")?;
    let stream = unsafe { std::os::unix::net::UnixStream::from_raw_fd(fd) };
    tokio::task::spawn_blocking(move || privileged::serve(stream, privileged::Host::system())).await?
}

async fn nodes(path: &str) -> Result<()> {
    let mut cfg = read_config(path)?;
    let base = config_dir(path);
    subscription::merge_node_library(&mut cfg, base)?;
    resource_cache::with_profile(path, resource_cache::transaction(subscription::expand(&mut cfg, base, true))).await?;
    outln!("{}", serde_json::to_string(&cfg.subscription_nodes)?);
    Ok(())
}

fn smart_profile(base: &str, variant: &str, subscriptions: &[&str]) -> Result<()> {
    let base = std::fs::read_to_string(base)?;
    let subscriptions = subscriptions
        .iter()
        .map(|s| s.split_once('=').map(|(n, u)| (n.trim().to_string(), u.trim().to_string())).ok_or_else(|| anyhow!("expected name=address, got {s:?}")))
        .collect::<Result<Vec<_>>>()?;
    print!("{}", profile_import::smart_profile(&base, variant, &subscriptions)?);
    Ok(())
}

async fn detach_profile(path: &str) -> Result<()> {
    let text = std::fs::read_to_string(path)?;
    let cfg = config::Config::parse(&text)?;
    let base = config_dir(path);
    // The last download is what the profile shows now; fetch only when there is none.
    let any_age = std::time::Duration::from_secs(10 * 365 * 86400);
    let mut sources = std::collections::HashMap::new();
    for provider in cfg.providers.iter().filter(|p| p.template) {
        let fetch = ruleset::fetch_validated(&provider.path, base, any_age, provider.user_agent.as_deref(), |_| Ok(()));
        let fetched = resource_cache::with_profile(path, fetch).await.with_context(|| format!("subscription {:?}", provider.name))?;
        sources.insert(provider.name.clone(), fetched.text);
    }
    // The node library's names are taken too: a detached group must not take one.
    let mut library = config::Config::parse("")?;
    subscription::merge_node_library(&mut library, base)?;
    let nodes = library.proxies.into_iter().map(|(name, _)| name);
    let reserved = nodes.chain(library.groups.into_iter().map(|g| g.name)).chain(library.providers.into_iter().map(|p| p.name)).collect();
    outln!("{}", serde_json::to_string(&profile_import::detach_reserving(&text, &sources, &reserved)?)?);
    Ok(())
}

/// One node's share link, from its proxy line (`name = type, …`), for the app's 拷贝: the
/// link reads back as the same node or there is none (`share_link`).
fn share_link(line: &str) -> Result<()> {
    let cfg = config::Config::parse(&format!("[Proxy]\n{line}\n"))?;
    let (name, def) = cfg.proxies.first().ok_or_else(|| anyhow!("not a proxy line"))?;
    outln!("{}", sluice::share_link::share_link(name, def)?);
    Ok(())
}

async fn catalog(path: &str, refresh: bool) -> Result<()> {
    let load = async {
        let cfg = config::Config::parse(&std::fs::read_to_string(path)?)?;
        let base = config_dir(path);
        let mut cfg = sluice::module::apply(cfg, base, false).await?;
        reload::load_node_regions(&mut cfg, path);
        subscription::merge_node_library(&mut cfg, base)?;
        subscription::with_refresh(refresh, subscription::expand(&mut cfg, base, false)).await?;
        let router = Router::new(&cfg)?;
        Ok((cfg, router))
    };
    let (cfg, router) = resource_cache::with_profile(path, resource_cache::transaction(load)).await?;
    reload::restore_selections(&router, path);
    router.refresh_network_environment().await;
    let groups: Vec<_> = router
        .groups()
        .into_iter()
        .map(|g| {
            let options: Vec<_> = g.options.into_iter().map(|o| serde_json::json!({"name": o.name, "latency_ms": null})).collect();
            serde_json::json!({
                "group": g.name, "type": g.kind, "selected": g.selected, "url": g.url, "interval": g.interval, "tolerance": g.tolerance,
                "latency_metric": g.latency_metric.map(|m| m.name()), "parameters": g.parameters, "note": g.note, "options": options
            })
        })
        .collect();
    let warnings: Vec<_> = cfg.subscriptions.iter().filter_map(|s| s.last_error.as_ref().map(|error| diag::redact(&format!("{}: {error}", s.group)))).collect();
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
        serde_json::json!({
            "nodes": cfg.subscription_nodes, "groups": groups, "rules": rules, "warnings": warnings, "subscriptions": cfg.subscriptions,
            "problems": sluice::problem::of_config(&cfg), "node_scope_missing": cfg.node_scope_missing, "modules": cfg.module_status,
            "scripts": cfg.scripts, "scripting": cfg.general.scripting.unwrap_or(true)
        })
    );
    Ok(())
}

async fn direct_ip_info(family: Option<&str>, lang: &str) -> Result<()> {
    ip_info::prepare_direct_lookup();
    let router = Router::new(&config::Config::parse("[Rule]\nFINAL,DIRECT\n")?)?;
    let family = family.map(str::parse).transpose()?;
    outln!("{}", ip_info::lookup(&router, "DIRECT", family, lang).await?);
    Ok(())
}

/// The profile's router with the choices its owner made, for testing nodes without listeners.
async fn probing_router(path: &str) -> Result<Arc<Router>> {
    let (_, router) = build(read_config(path)?, path, false).await?;
    reload::restore_selections(&router, path);
    Ok(Arc::new(router))
}

/// The records go to the history's writer thread; written before the process exits.
async fn save_history(router: &Router) -> Result<()> {
    let history = router.test_history();
    Ok(tokio::task::spawn_blocking(move || history.flush()).await?)
}

async fn probe_group_stream(path: &str, group: &str) -> Result<()> {
    use std::io::Write;
    let router = probing_router(path).await?;
    let url = router.test_url(group).to_string();
    let results = router
        .check_group_progress(group, 16, Source::Cli, |name, result, progress| {
            outln!("{}", api::group_progress_json(name, result, progress, &url));
            let _ = std::io::stdout().flush();
        })
        .await
        .ok_or_else(|| anyhow!("no such group {group:?}"))?;
    outln!("{}", api::group_complete_json(&router, group, &results));
    save_history(&router).await
}

async fn probe_group(path: &str, group: &str) -> Result<()> {
    let router = probing_router(path).await?;
    let results = router.check_group(group, Source::Cli).await.ok_or_else(|| anyhow!("no such group {group:?}"))?;
    let selected = router.groups().into_iter().find(|g| g.name == group).unwrap().selected;
    let results: Vec<serde_json::Value> =
        results.iter().map(|(name, result)| serde_json::from_str(&api::health_result_json(name, result))).collect::<Result<_, _>>()?;
    outln!("{}", serde_json::json!({"tested": group, "selected": selected, "test_url": router.test_url(group), "results": results}));
    save_history(&router).await
}

async fn probe(path: &str, node: &str, url: Option<&str>) -> Result<()> {
    let router = probing_router(path).await?;
    let url = url.unwrap_or_else(|| router.test_url(node));
    let result = router.test_node(node, url, sluice::router::PROBE_TIMEOUT, Source::Cli).await;
    outln!("{}", api::node_test_json(&router, node, url, &result));
    save_history(&router).await
}
