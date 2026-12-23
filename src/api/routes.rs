//! What each endpoint of the control API answers. Reading the request, authorization, request
//! bodies and the streaming endpoints are `handle_stream`'s.

use super::*;
use crate::router::{Mode, Router};

/// The status line and JSON body.
type Reply = (&'static str, String);

const BAD_REQUEST: &str = "400 Bad Request";
const NOT_FOUND: &str = "404 Not Found";
const SERVER_ERROR: &str = "500 Internal Server Error";

fn ok(body: impl Into<String>) -> Reply {
    ("200 OK", body.into())
}

fn refuse(status: &'static str, error: &str) -> Reply {
    (status, format!("{{\"error\":{}}}", json_str(error)))
}

/// `authorized` matters to `GET /v1/status` alone, the one endpoint open without the token.
pub(super) async fn answer(method: &str, path: &str, query: &str, authorized: bool, router: Arc<Router>, reloader: Arc<Reloader>) -> Result<Reply> {
    let param = |key: &str| query_param(query, key);
    Ok(match (method, path) {
        ("GET", "/v1/ip-info") => ip_info(&router, query).await,
        ("GET", "/v1/guard") => ok(router.guard_status_json()),
        ("POST", "/v1/guard/suspects/dismiss") => match param("key") {
            None => refuse(BAD_REQUEST, "key is required"),
            Some(key) => {
                router.guard().dismiss_suspect(&key);
                ok("{}")
            }
        },
        ("POST", "/v1/guard/exits") => match param("policy") {
            None => refuse(BAD_REQUEST, "policy is required"),
            Some(policy) => guard_exits(&router, &policy, param("guard").as_deref()).await,
        },
        ("POST", "/v1/guard/check") => check_guards(&router, param("name").as_deref()).await,
        ("POST", "/v1/shutdown") => shutdown(),
        ("POST", "/v1/network/check") => {
            crate::netstate::recheck();
            ok(crate::netstate::path_json().to_string())
        }
        ("POST", "/v1/network/exit-check") => {
            crate::netstate::demand_exit();
            ok(crate::netstate::path_json().to_string())
        }
        ("POST", "/v1/network/refresh") => refresh_network(&router).await,
        // A local latency-check target (probes send HEAD and want a 2xx).
        ("HEAD", "/v1/status") => ok(""),
        ("GET", "/v1/status") if authorized => status(&reloader),
        ("GET", "/v1/status") => ok(serde_json::json!({ "pid": crate::privileged::launcher_pid(), "ready": reloader.ready() }).to_string()),
        ("POST", "/v1/subscriptions/update") => updated(reloader.update_subscriptions(param("name").as_deref()).await),
        ("GET", "/v1/problems") => ok(serde_json::to_string(&crate::problem::list())?),
        ("GET", "/v1/rules") => rules(&router)?,
        ("GET", "/v1/rulesets") => rule_sets(&router)?,
        ("POST", "/v1/rulesets/update") => {
            let (updated, failed) = reloader.update_rule_sets(param("source").as_deref()).await;
            ok(serde_json::json!({ "updated": updated, "failed": failed.iter().map(|e| crate::diag::redact(e)).collect::<Vec<_>>() }).to_string())
        }
        ("GET", "/v1/scripts/notifications") => ok(crate::script::notifications().to_string()),
        ("GET", "/v1/scripts") => ok(router.scripts.status().to_string()),
        ("GET", "/v1/modules") => ok(serde_json::to_string(&*reloader.modules.read())?),
        ("POST", "/v1/modules/update") => match param("name") {
            Some(name) => updated(reloader.update_module(&name).await),
            None => refuse(BAD_REQUEST, "name is required"),
        },
        ("GET", "/v1/subscriptions") => ok(serde_json::to_string(&*reloader.subscriptions.read())?),
        ("GET", "/v1/policies") => policies(&router),
        ("GET", "/v1/nodes/history") => ok(node_history_json(&router, query).await?),
        ("GET", "/v1/global") => {
            let options: Vec<_> = router.global_options().iter().map(|name| json_str(name)).collect();
            ok(format!("{{\"selected\":{},\"options\":[{}]}}", json_str(&router.global_policy()), options.join(",")))
        }
        ("POST" | "PUT", "/v1/global") => match param("select") {
            Some(name) => match reloader.on_live(|live| live.select_global(&name)).await {
                Ok(()) => ok(format!("{{\"selected\":{}}}", json_str(&name))),
                Err(error) => refuse(BAD_REQUEST, &error.to_string()),
            },
            None => refuse(BAD_REQUEST, "missing ?select="),
        },
        ("GET", "/v1/mode") => ok(format!("{{\"mode\":\"{}\"}}", router.mode().name())),
        ("POST" | "PUT", "/v1/mode") => match param("set").as_deref().and_then(Mode::parse) {
            Some(mode) => {
                reloader.on_live(|live| live.set_mode(mode)).await;
                info!("outbound mode: {}", mode.name());
                ok(format!("{{\"mode\":\"{}\"}}", mode.name()))
            }
            None => refuse(BAD_REQUEST, "set= must be rule, direct or global"),
        },
        ("GET", "/v1/traffic") => {
            let (up, down, active) = crate::stats::snapshot();
            ok(format!("{{\"up\":{up},\"down\":{down},\"active\":{active}}}"))
        }
        ("GET", "/v1/stats") => stats(&router),
        ("GET", "/v1/dns/privacy") => ok(router.dns().privacy_json().to_string()),
        ("GET", "/v1/dns") => dns_cache(),
        ("POST", "/v1/dns/flush") => ok(format!("{{\"flushed\":{}}}", crate::dns::flush_cache())),
        ("POST", "/v1/reload") => match reloader.reload("API").await {
            Ok(summary) => ok(format!("{{\"reloaded\":true,\"summary\":{}}}", json_str(&summary))),
            Err(e) => (BAD_REQUEST, error_json(&e).to_string()),
        },
        ("GET", "/v1/breakpoints") => ok(crate::breakpoint::shared().json()),
        ("GET", "/v1/conditions") => ok(crate::conditions::shared().json()),
        ("GET", "/v1/connections") => ok(recent_connections_json()),
        ("GET", "/v1/connections/active") => {
            let items: Vec<String> = crate::live::active().iter().map(|c| crate::live::conn_json(c)).collect();
            ok(format!("[{}]", items.join(",")))
        }
        ("DELETE", "/v1/connections") => ok(format!("{{\"closed\":{}}}", crate::live::close_all())),
        ("GET", "/v1/profile") => {
            let path = reloader.path();
            let others: Vec<String> = crate::reload::sibling_profiles(&path).iter().map(|p| json_str(p)).collect();
            ok(format!("{{\"path\":{},\"profiles\":[{}]}}", json_str(&path), others.join(",")))
        }
        ("POST" | "PUT", "/v1/profile") => match param("path") {
            Some(path) => switch_profile(&reloader, &path).await,
            None => refuse(BAD_REQUEST, "missing ?path="),
        },
        ("POST", "/v1/diag") => export_diagnostics(&reloader).await?,
        ("GET", "/v1/route") => route(&router, query).await,
        ("GET", "/v1/trace") => trace(&router, query).await,
        _ => match answer_named(method, path, query, &router, &reloader).await? {
            Some(reply) => reply,
            None => refuse(NOT_FOUND, "not found"),
        },
    })
}

/// The endpoints with a script, policy, node or connection in their path.
async fn answer_named(method: &str, path: &str, query: &str, router: &Arc<Router>, reloader: &Reloader) -> Result<Option<Reply>> {
    let between = |prefix: &str, suffix: &str| path.strip_prefix(prefix)?.strip_suffix(suffix);
    let named = |prefix: &str, suffix: &str| between(prefix, suffix).filter(|name| !name.is_empty());
    if method == "GET" {
        let found = |answer: Option<serde_json::Value>| Ok(Some(answer.map_or_else(|| refuse(NOT_FOUND, "script not found"), |v| ok(v.to_string()))));
        if let Some(name) = named("/v1/scripts/", "/runs") {
            return found(router.scripts.runs(&percent_decode(name)));
        }
        if let Some(name) = named("/v1/scripts/", "/source") {
            return found(router.scripts.source(&percent_decode(name)));
        }
    }
    if method == "POST" {
        if let Some(name) = named("/v1/scripts/", "/enabled") {
            return Ok(Some(reloader.on_live(|live| enable_script(live, &percent_decode(name), query)).await));
        }
        if let Some(name) = named("/v1/scripts/", "/run") {
            return run_script(router, &percent_decode(name)).await.map(Some);
        }
        if let Some(group) = between("/v1/policies/", "/test") {
            return Ok(Some(test_group(router, &percent_decode(group), query).await));
        }
        if let Some(node) = named("/v1/nodes/", "/test") {
            return Ok(Some(test_node(router, &percent_decode(node), query).await));
        }
    }
    Ok(match method {
        "POST" | "PUT" => match between("/v1/policies/", "") {
            Some(group) => Some(select(reloader, &percent_decode(group), query).await),
            None => None,
        },
        "GET" => named("/v1/connections/", "/http").map(|id| match id.parse().ok().and_then(crate::conns::http) {
            Some(exchange) => ok(http_exchange_json(&exchange)),
            None => refuse(NOT_FOUND, "no HTTP details for this connection"),
        }),
        "DELETE" => between("/v1/connections/", "").map(|id| match id.parse::<u64>() {
            Ok(id) if crate::live::close(id) => ok(format!("{{\"closed\":1,\"id\":{id}}}")),
            Ok(id) => refuse(NOT_FOUND, &format!("no open connection {id}")),
            Err(_) => refuse(BAD_REQUEST, "bad connection id"),
        }),
        _ => None,
    })
}

/// What an update did, or why it failed.
fn updated(result: Result<String>) -> Reply {
    match result {
        Ok(summary) => ok(serde_json::json!({ "ok": true, "summary": summary }).to_string()),
        Err(e) => (BAD_REQUEST, error_json(&e).to_string()),
    }
}

async fn ip_info(router: &Router, query: &str) -> Reply {
    let policy = query_param(query, "policy").unwrap_or_else(|| match router.mode() {
        Mode::Direct => "DIRECT".to_string(),
        _ => router.global_policy(),
    });
    let family = query_param(query, "family");
    if family.as_deref().is_some_and(|v| v != "4" && v != "6") {
        return refuse(BAD_REQUEST, "IP family must be 4 or 6");
    }
    let family = family.and_then(|v| v.parse().ok());
    let language = query_param(query, "lang").unwrap_or_else(|| "en".into());
    match crate::ip_info::lookup(router, &policy, family, &language).await {
        Ok(info) => ok(info.to_string()),
        Err(error) => refuse("502 Bad Gateway", &format!("{error:#}")),
    }
}

/// The exit address of every node a policy may use: what the guard's own check would see (its
/// probe), and each family alone.
async fn guard_exits(router: &Router, policy: &str, guard: Option<&str>) -> Reply {
    let nodes: Vec<String> =
        router.guard_policy_nodes(policy).into_iter().filter(|n| !matches!(n.as_str(), "DIRECT" | "REJECT") && router.is_proxy(n)).collect();
    let probe = guard
        .and_then(|g| router.guard().config.defs.iter().find(|d| d.name == g).map(|d| d.probe.clone()))
        .unwrap_or_else(|| crate::guard::DUAL_STACK_PROBE.to_string());
    let mut items = Vec::new();
    for batch in nodes.chunks(4) {
        let results = futures_util::future::join_all(batch.iter().map(|n| router.guard().measure_families(router, n, &probe))).await;
        for (node, m) in batch.iter().zip(results) {
            let pair = |r: &Result<std::net::IpAddr, String>| match r {
                Ok(ip) => (json_str(&ip.to_string()), "null".to_string()),
                Err(e) => ("null".to_string(), json_str(e)),
            };
            let ((ip, error), (v4, v4_error), (v6, v6_error)) = (pair(&m.actual), pair(&m.v4), pair(&m.v6));
            items.push(format!(
                "{{\"node\":{},\"ip\":{ip},\"error\":{error},\"v4\":{v4},\"v4_error\":{v4_error},\"v6\":{v6},\"v6_error\":{v6_error}}}",
                json_str(node)
            ));
        }
    }
    ok(format!("{{\"exits\":[{}]}}", items.join(",")))
}

/// Checks one guard, or all of them, now: fixed exits, explicit policies, or the nodes the
/// rules select for a watched service.
async fn check_guards(router: &Router, name: Option<&str>) -> Reply {
    let guard = router.guard();
    let defs = &guard.config.defs;
    if name.is_some_and(|n| !defs.iter().any(|d| d.name == n)) {
        return refuse(NOT_FOUND, "unknown guard");
    }
    let mut checks = Vec::new();
    for (index, _) in defs.iter().enumerate().filter(|(_, d)| name.is_none_or(|n| d.name == n)) {
        checks.extend(router.guard_check_nodes(index).await.into_iter().map(|node| (index, node)));
    }
    guard.forget_real();
    // Each node is checked over its own connections; a handful at a time.
    for batch in checks.chunks(4) {
        futures_util::future::join_all(batch.iter().map(|(index, node)| async {
            guard.recheck_now(router, *index, node).await;
            if defs[*index].udp && router.udp_capability(node, 443) == "supported" && guard.allows(*index, node) {
                let _ = guard.recheck_datagram(router, *index, node).await;
            }
        }))
        .await;
    }
    ok(router.guard_status_json())
}

fn shutdown() -> Reply {
    // Let the HTTP response leave before the supervisor drops the listeners.
    tokio::spawn(async {
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        if !crate::tunnel_ffi::request_stop() {
            unsafe {
                libc::kill(libc::getpid(), libc::SIGTERM);
            }
        }
    });
    ok("{\"stopping\":true}")
}

async fn refresh_network(router: &Router) -> Reply {
    use crate::sysnet::NetworkVerdict;
    let verdict = tokio::task::spawn_blocking(crate::sysnet::refresh_pinned).await.ok().flatten();
    router.refresh_network_environment().await;
    let name = match verdict {
        None => "not-enhanced",
        Some(NetworkVerdict::Unchanged) => "unchanged",
        Some(NetworkVerdict::Repaired) => "repaired",
        Some(NetworkVerdict::Restart) => "restart",
    };
    ok(format!("{{\"result\":\"{name}\"}}"))
}

fn status(reloader: &Reloader) -> Reply {
    ok(serde_json::json!({
        "pid": crate::privileged::launcher_pid(), "enhanced_mode": reloader.enhanced_mode(), "ready": reloader.ready(),
        "config": reloader.path(), "uid": unsafe { libc::geteuid() },
        "capabilities": crate::capability::snapshot(),
        "self_checks": crate::capability::checks(),
        "fake_ip": crate::fakeip::current().map(|pool| pool.status_json()),
        "connectivity": crate::netstate::status_json(),
        "path": crate::netstate::path_json(),
        "primary_service": crate::policy::primary_service(),
        "version": crate::diag::VERSION,
        "started_ms": crate::diag::started_ms(),
    })
    .to_string())
}

fn rules(router: &Router) -> Result<Reply> {
    let hits = router.rule_hits().into_iter();
    let items: Vec<_> = hits.map(|(index, rule, policy, hits)| serde_json::json!({"index": index, "rule": rule, "policy": policy, "hits": hits})).collect();
    Ok(ok(serde_json::to_string(&items)?))
}

fn rule_sets(router: &Router) -> Result<Reply> {
    let mut items = Vec::new();
    for (sets, rules) in router.rule_set_usage() {
        let set = &sets[0];
        // Every copy loads the same source; the latest result speaks for all.
        let status = sets.iter().map(|s| s.status.lock().clone()).max_by_key(|s| s.updated_at).unwrap_or_default();
        let hits: u64 = sets.iter().map(|s| s.hits.load(std::sync::atomic::Ordering::Relaxed)).sum();
        let rules: Vec<_> = rules.into_iter().map(|(index, rule, policy)| serde_json::json!({"index": index, "rule": rule, "policy": policy})).collect();
        items.push(serde_json::json!({
            "source": set.source, "kind": set.kind.name(), "geosite": set.geosite_tag,
            "remote": set.is_remote(), "entries": status.entries, "skipped": set.data.read().skipped, "updated_at": status.updated_at,
            "from": status.from, "error": status.error.map(|e| e.raw), "hits": hits, "rules": rules,
        }));
    }
    Ok(ok(serde_json::to_string(&items)?))
}

fn enable_script(router: &Router, name: &str, query: &str) -> Reply {
    match query_param(query, "enabled").as_deref() {
        Some(v @ ("true" | "false")) if router.scripts.set_enabled(name, v == "true") => ok("{}"),
        Some("true" | "false") => refuse(NOT_FOUND, "script not found"),
        _ => refuse(BAD_REQUEST, "enabled must be true or false"),
    }
}

async fn run_script(router: &Router, name: &str) -> Result<Reply> {
    use crate::script::ScriptExecutor;
    let scripts = &router.scripts;
    Ok(match scripts.scripts.iter().find(|s| s.name == name && s.kind == "cron") {
        Some(script) if scripts.enabled && scripts.is_enabled(script) => ok(serde_json::to_string(&scripts.execute(script, serde_json::json!({})).await.run)?),
        Some(_) => refuse("409 Conflict", "script disabled"),
        None => refuse(NOT_FOUND, "cron script not found"),
    })
}

fn policies(router: &Router) -> Reply {
    let option = |o: &crate::router::OptionStatus| {
        // Untested: no readings and `latency_ms` null; failed: `latency_ms` -1.
        let fields = readings_fields(o.result.as_ref().and_then(|r| r.readings.as_ref()));
        let fields = match &o.result {
            Some(r) if r.readings.is_none() => fields.replace("\"latency_ms\":null", "\"latency_ms\":-1"),
            None => fields.replace("\"ok\":false", "\"ok\":null"),
            _ => fields,
        };
        format!("{{\"name\":{},{fields},\"error\":{}}}", json_str(&o.name), json_opt(o.result.as_ref().and_then(|r| r.error.as_deref())))
    };
    let group = |g: &crate::router::GroupStatus| {
        format!(
            "{{\"group\":{},\"type\":\"{}\",\"selected\":{},\"url\":{},\"interval\":{},\"tolerance\":{},\"latency_metric\":{},\"parameters\":{},{}\"options\":[{}]}}",
            json_str(&g.name),
            g.kind,
            json_str(&g.selected),
            json_str(&g.url),
            g.interval,
            g.tolerance.map_or("null".into(), |v| v.to_string()),
            json_opt(g.latency_metric.map(|m| m.name())),
            serde_json::to_string(&g.parameters).unwrap(),
            g.note.map_or(String::new(), |note| format!("\"note\":{},", json_str(note))),
            g.options.iter().map(option).collect::<Vec<_>>().join(",")
        )
    };
    ok(format!("[{}]", router.groups().iter().map(group).collect::<Vec<_>>().join(",")))
}

async fn test_group(router: &Arc<Router>, group: &str, query: &str) -> Reply {
    let Some(results) = router.check_group(group, test_source(query)).await else {
        return refuse(NOT_FOUND, &format!("no such group {group:?}"));
    };
    let items: Vec<String> = results.iter().map(|(n, r)| health_result_json(n, r)).collect();
    let selected = router.groups().into_iter().find(|g| g.name == group).map(|g| g.selected).unwrap_or_default();
    ok(format!(
        "{{\"tested\":{},\"selected\":{},\"test_url\":{},\"results\":[{}]}}",
        json_str(group),
        json_str(&selected),
        json_str(router.test_url(group)),
        items.join(",")
    ))
}

async fn test_node(router: &Arc<Router>, node: &str, query: &str) -> Reply {
    let url = query_param(query, "url").unwrap_or_else(|| router.test_url(node).to_string());
    let ms = query_param(query, "timeout").and_then(|t| t.parse().ok()).unwrap_or(crate::router::PROBE_TIMEOUT.as_millis() as u64).clamp(100, 60_000);
    match router.test_node(node, &url, std::time::Duration::from_millis(ms), test_source(query)).await {
        Err(e) if e.to_string().starts_with("no such node") => refuse(NOT_FOUND, &e.to_string()),
        result => ok(node_test_json(router, node, &url, &result)),
    }
}

async fn select(reloader: &Reloader, group: &str, query: &str) -> Reply {
    let Some(option) = query_param(query, "select") else { return refuse(BAD_REQUEST, "missing ?select=") };
    match reloader.select(group, &option).await {
        Ok(()) => ok(format!("{{\"group\":{},\"selected\":{}}}", json_str(group), json_str(&option))),
        Err(e) => refuse(BAD_REQUEST, &e.to_string()),
    }
}

fn dns_cache() -> Reply {
    let entry = |e: &crate::dns::CachedAnswer| {
        let ips: Vec<String> = e.ips.iter().map(|ip| json_str(&ip.to_string())).collect();
        format!("{{\"name\":{},\"type\":{},\"ttl\":{},\"answers\":[{}]}}", json_str(&e.name), json_str(&e.qtype), e.ttl_left, ips.join(","))
    };
    ok(format!("{{\"entries\":[{}]}}", crate::dns::cached_answers().iter().map(entry).collect::<Vec<_>>().join(",")))
}

fn stats(router: &Router) -> Reply {
    use crate::stats::{self, Kind};
    let (up, down, active) = stats::snapshot();
    let history: Vec<String> = stats::history().iter().map(stats::sample_json).collect();
    ok(format!(
        "{{\"up\":{up},\"down\":{down},\"active\":{active},\"policies\":{},\"nodes\":{},\"apps\":{},\"history\":[{}],\"quality\":{},\"quality_total\":{},\"run\":{}}}",
        totals_json(Kind::Policy),
        totals_json(Kind::Node),
        app_totals_json(),
        history.join(","),
        router.connection_quality_json(),
        router.connection_quality_total_json(),
        stats::run_history::json()
    ))
}

async fn switch_profile(reloader: &Arc<Reloader>, path: &str) -> Reply {
    match reloader.switch_profile(path).await {
        Ok(summary) => ok(format!("{{\"path\":{},\"reloaded\":true,\"summary\":{}}}", json_str(&reloader.path()), json_str(&summary))),
        Err(e) => {
            let mut body = error_json(&e);
            body["path"] = reloader.path().into();
            (BAD_REQUEST, body.to_string())
        }
    }
}

/// The output path is not taken from the request: the core may run as root, and any
/// local process can reach the API, so it must not choose where root writes or deletes.
async fn export_diagnostics(reloader: &Reloader) -> Result<Reply> {
    let out = crate::diag::default_export_path();
    let config = reloader.path();
    Ok(match tokio::task::spawn_blocking(move || crate::diag::export(&out, Some(&config))).await? {
        Ok(path) => ok(format!("{{\"path\":{}}}", json_str(&path.to_string_lossy()))),
        Err(e) => refuse(SERVER_ERROR, &format!("{e:#}")),
    })
}

fn target_param(query: &str) -> Option<Target> {
    Target::parse_authority(&query_param(query, "target")?, 443).ok()
}

async fn route(router: &Router, query: &str) -> Reply {
    let Some(target) = target_param(query) else { return refuse(BAD_REQUEST, "missing or bad ?target=") };
    match crate::router::preview_route(router.decide_with(&target, &route_ctx(query))).await {
        Ok(d) => ok(format!(
            "{{\"target\":{},\"rule\":{},\"policy\":{},\"outbound\":{},\"process\":{}}}",
            json_str(&target.to_string()),
            json_str(&d.rule),
            json_str(&d.policy),
            json_str(&d.outbound),
            json_opt(d.process.as_deref())
        )),
        Err(e) => refuse(SERVER_ERROR, &e.to_string()),
    }
}

async fn trace(router: &Router, query: &str) -> Reply {
    let Some(target) = target_param(query) else { return refuse(BAD_REQUEST, "missing or bad ?target=") };
    let mut ctx = route_ctx(query);
    ctx.sniffed_domain = query_param(query, "sniffed").filter(|s| !s.is_empty());
    match router.trace(&target, &ctx, query_param(query, "url").as_deref()).await {
        Ok(trace) => ok(trace.to_string()),
        Err(e) => refuse(SERVER_ERROR, &crate::connection_failure::chain_text(&e)),
    }
}

#[cfg(test)]
mod tests;
