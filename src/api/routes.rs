//! What each endpoint of the control API answers. Reading the request, authorization, request
//! bodies and the streaming endpoints are `handle_stream`'s.

use super::*;
use crate::router::Router;

/// The status line and JSON body for one request. `authorized` matters to `GET /v1/status`
/// alone, the one endpoint open without the token.
pub(super) async fn answer(
    method: &str,
    path: &str,
    query: &str,
    authorized: bool,
    router: Arc<Router>,
    reloader: Arc<Reloader>,
) -> Result<(&'static str, String)> {
    Ok(match (method, path) {
        ("GET", "/v1/ip-info") => {
            let policy = query_param(query, "policy").unwrap_or_else(|| match router.mode() {
                crate::router::Mode::Direct => "DIRECT".to_string(),
                _ => router.global_policy(),
            });
            let family = query_param(query, "family");
            if family.as_deref().is_some_and(|v| v != "4" && v != "6") {
                ("400 Bad Request", "{\"error\":\"IP family must be 4 or 6\"}".to_string())
            } else {
                let family = family.and_then(|v| v.parse().ok());
                let language = query_param(query, "lang").unwrap_or_else(|| "en".into());
                match crate::ip_info::lookup(&router, &policy, family, &language).await {
                    Ok(info) => ("200 OK", info.to_string()),
                    Err(error) => ("502 Bad Gateway", format!("{{\"error\":{}}}", json_str(&format!("{error:#}")))),
                }
            }
        }
        ("GET", "/v1/guard") => ("200 OK", router.guard_status_json()),
        ("POST", "/v1/guard/suspects/dismiss") => match query_param(query, "key") {
            None => ("400 Bad Request", "{\"error\":\"key is required\"}".to_string()),
            Some(key) => {
                router.guard().dismiss_suspect(&key);
                ("200 OK", "{}".to_string())
            }
        },
        ("POST", "/v1/guard/exits") => match query_param(query, "policy") {
            None => ("400 Bad Request", "{\"error\":\"policy is required\"}".to_string()),
            Some(policy) => {
                let nodes: Vec<String> =
                    router.guard_policy_nodes(&policy).into_iter().filter(|n| !matches!(n.as_str(), "DIRECT" | "REJECT") && router.is_proxy(n)).collect();
                // What the guard's own check would see (its probe), and each family alone.
                let probe = query_param(query, "guard")
                    .and_then(|g| router.guard().config.defs.iter().find(|d| d.name == g).map(|d| d.probe.clone()))
                    .unwrap_or_else(|| crate::guard::DUAL_STACK_PROBE.to_string());
                let mut items = Vec::new();
                for batch in nodes.chunks(4) {
                    let results = futures_util::future::join_all(batch.iter().map(|n| router.guard().measure_families(&router, n, &probe))).await;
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
                ("200 OK", format!("{{\"exits\":[{}]}}", items.join(",")))
            }
        },
        ("POST", "/v1/guard/check") => {
            let name = query_param(query, "name");
            let defs = &router.guard().config.defs;
            if name.as_ref().is_some_and(|n| !defs.iter().any(|d| &d.name == n)) {
                ("404 Not Found", "{\"error\":\"unknown guard\"}".to_string())
            } else {
                let mut checks = Vec::new();
                // Fixed exits, explicit policies, or current rule-selected watch nodes.
                for (index, _) in defs.iter().enumerate().filter(|(_, d)| name.as_ref().is_none_or(|n| &d.name == n)) {
                    for node in router.guard_check_nodes(index).await {
                        checks.push((index, node));
                    }
                }
                // Each node is checked over its own connections; a handful at a time.
                let guard = router.guard();
                guard.forget_real();
                let mut pending = checks.iter();
                loop {
                    let batch: Vec<_> = pending.by_ref().take(4).collect();
                    if batch.is_empty() {
                        break;
                    }
                    futures_util::future::join_all(batch.iter().map(|(index, node)| async {
                        guard.recheck_now(&router, *index, node).await;
                        if guard.config.defs[*index].udp && router.udp_capability(node, 443) == "supported" && guard.allows(*index, node) {
                            let _ = guard.recheck_datagram(&router, *index, node).await;
                        }
                    }))
                    .await;
                }
                ("200 OK", router.guard_status_json())
            }
        }
        ("POST", "/v1/shutdown") => {
            // Let the HTTP response leave before the supervisor drops the listeners.
            tokio::spawn(async {
                tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                if !crate::tunnel_ffi::request_stop() {
                    unsafe {
                        libc::kill(libc::getpid(), libc::SIGTERM);
                    }
                }
            });
            ("200 OK", "{\"stopping\":true}".into())
        }
        ("POST", "/v1/network/check") => {
            crate::netstate::recheck();
            ("200 OK", crate::netstate::path_json().to_string())
        }
        ("POST", "/v1/network/exit-check") => {
            crate::netstate::demand_exit();
            ("200 OK", crate::netstate::path_json().to_string())
        }
        ("POST", "/v1/network/refresh") => {
            let verdict = tokio::task::spawn_blocking(crate::sysnet::refresh_pinned).await.ok().flatten();
            router.refresh_network_environment().await;
            let name = match verdict {
                None => "not-enhanced",
                Some(crate::sysnet::NetworkVerdict::Unchanged) => "unchanged",
                Some(crate::sysnet::NetworkVerdict::Repaired) => "repaired",
                Some(crate::sysnet::NetworkVerdict::Restart) => "restart",
            };
            ("200 OK", format!("{{\"result\":\"{name}\"}}"))
        }
        // A local latency-check target (probes send HEAD and want a 2xx).
        ("HEAD", "/v1/status") => ("200 OK", String::new()),
        ("GET", "/v1/status") => (
            "200 OK",
            if authorized {
                serde_json::json!({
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
            } else {
                serde_json::json!({ "pid": crate::privileged::launcher_pid(), "ready": reloader.ready() })
            }
            .to_string(),
        ),
        ("POST", "/v1/subscriptions/update") => match reloader.update_subscriptions(query_param(query, "name").as_deref()).await {
            Ok(summary) => ("200 OK", serde_json::json!({ "ok": true, "summary": summary }).to_string()),
            Err(e) => ("400 Bad Request", error_json(&e).to_string()),
        },
        ("GET", "/v1/problems") => ("200 OK", serde_json::to_string(&crate::problem::list())?),
        ("GET", "/v1/rules") => {
            let items: Vec<serde_json::Value> = router
                .rule_hits()
                .into_iter()
                .map(|(index, rule, policy, hits)| serde_json::json!({"index": index, "rule": rule, "policy": policy, "hits": hits}))
                .collect();
            ("200 OK", serde_json::to_string(&items)?)
        }
        ("GET", "/v1/rulesets") => {
            let items: Vec<serde_json::Value> = router.rule_set_usage().into_iter().map(|(sets, rules)| {
                let set = &sets[0];
                // Every copy loads the same source; the latest result speaks for all.
                let status = sets.iter().map(|s| s.status.lock().clone()).max_by_key(|s| s.updated_at).unwrap_or_default();
                let hits: u64 = sets.iter().map(|s| s.hits.load(std::sync::atomic::Ordering::Relaxed)).sum();
                serde_json::json!({
                    "source": set.source, "kind": set.kind.name(), "geosite": set.geosite_tag,
                    "remote": set.is_remote(), "entries": status.entries, "updated_at": status.updated_at,
                    "from": status.from, "error": status.error.map(|e| e.raw),
                    "hits": hits,
                    "rules": rules.into_iter().map(|(index, rule, policy)| serde_json::json!({"index": index, "rule": rule, "policy": policy})).collect::<Vec<_>>(),
                })
            }).collect();
            ("200 OK", serde_json::to_string(&items)?)
        }
        ("POST", "/v1/rulesets/update") => {
            let (updated, failed) = reloader.update_rule_sets(query_param(query, "source").as_deref()).await;
            ("200 OK", serde_json::json!({ "updated": updated, "failed": failed.iter().map(|e| crate::diag::redact(e)).collect::<Vec<_>>() }).to_string())
        }
        ("POST", path) if path.starts_with("/v1/scripts/") && path.ends_with("/enabled") && path.len() > "/v1/scripts//enabled".len() => {
            let encoded = &path["/v1/scripts/".len()..path.len() - "/enabled".len()];
            let name = query_param(&format!("name={encoded}"), "name").unwrap_or_default();
            match query_param(query, "enabled").as_deref() {
                Some(v @ ("true" | "false")) if router.scripts.set_enabled(&name, v == "true") => ("200 OK", "{}".into()),
                Some("true" | "false") => ("404 Not Found", "{\"error\":\"script not found\"}".into()),
                _ => ("400 Bad Request", "{\"error\":\"enabled must be true or false\"}".into()),
            }
        }
        ("GET", "/v1/scripts/notifications") => ("200 OK", crate::script::notifications().to_string()),
        ("POST", path) if path.starts_with("/v1/scripts/") && path.ends_with("/run") && path.len() > "/v1/scripts//run".len() => {
            let encoded = &path["/v1/scripts/".len()..path.len() - "/run".len()];
            let name = query_param(&format!("name={encoded}"), "name").unwrap_or_default();
            match router.scripts.scripts.iter().find(|s| s.name == name && s.kind == "cron") {
                Some(script) if router.scripts.enabled && router.scripts.is_enabled(script) => {
                    use crate::script::ScriptExecutor;
                    let output = router.scripts.execute(script, serde_json::json!({})).await;
                    ("200 OK", serde_json::to_string(&output.run)?)
                }
                Some(_) => ("409 Conflict", "{\"error\":\"script disabled\"}".into()),
                None => ("404 Not Found", "{\"error\":\"cron script not found\"}".into()),
            }
        }
        ("GET", "/v1/scripts") => ("200 OK", router.scripts.status().to_string()),
        ("GET", "/v1/modules") => ("200 OK", serde_json::to_string(&*reloader.modules.read())?),
        ("GET", "/v1/subscriptions") => {
            let list = reloader.subscriptions.read().clone();
            ("200 OK", serde_json::to_string(&list)?)
        }
        ("GET", "/v1/policies") => {
            let items: Vec<String> = router
                .groups()
                .iter()
                .map(|g| {
                    let opts: Vec<String> = g
                        .options
                        .iter()
                        .map(|o| {
                            // Untested: no readings and `latency_ms` null; failed: `latency_ms` -1 (as before).
                            let readings = o.result.as_ref().and_then(|r| r.readings.as_ref());
                            let fields = readings_fields(readings);
                            let fields = match &o.result {
                                Some(r) if r.readings.is_none() => fields.replace("\"latency_ms\":null", "\"latency_ms\":-1"),
                                None => fields.replace("\"ok\":false", "\"ok\":null"),
                                _ => fields,
                            };
                            format!("{{\"name\":{},{fields},\"error\":{}}}", json_str(&o.name), json_opt(o.result.as_ref().and_then(|r| r.error.as_deref())))
                        })
                        .collect();
                    format!(
                        "{{\"group\":{},\"type\":\"{}\",\"selected\":{},\"url\":{},\"interval\":{},\"tolerance\":{},\"latency_metric\":{},\"parameters\":{},{}\"options\":[{}]}}",
                        json_str(&g.name),
                        g.kind,
                        json_str(&g.selected),
                        json_str(&g.url), g.interval, g.tolerance.map_or("null".into(), |v| v.to_string()),
                        json_opt(g.latency_metric.map(|m| m.name())),
                        serde_json::to_string(&g.parameters).unwrap(),
                        g.note.map_or(String::new(), |note| format!("\"note\":{},", json_str(note))),
                        opts.join(",")
                    )
                })
                .collect();
            ("200 OK", format!("[{}]", items.join(",")))
        }
        ("POST", p) if p.starts_with("/v1/policies/") && p.ends_with("/test") && p.len() >= "/v1/policies//test".len() => {
            let group = percent_decode(&p["/v1/policies/".len()..p.len() - "/test".len()]);
            match router.check_group(&group, test_source(query)).await {
                Some(results) => {
                    let items: Vec<String> = results.iter().map(|(n, r)| health_result_json(n, r)).collect();
                    let selected = router.groups().into_iter().find(|g| g.name == group).map(|g| g.selected).unwrap_or_default();
                    (
                        "200 OK",
                        format!(
                            "{{\"tested\":{},\"selected\":{},\"test_url\":{},\"results\":[{}]}}",
                            json_str(&group),
                            json_str(&selected),
                            json_str(router.test_url(&group)),
                            items.join(",")
                        ),
                    )
                }
                None => ("404 Not Found", format!("{{\"error\":{}}}", json_str(&format!("no such group {group:?}")))),
            }
        }
        ("GET", "/v1/nodes/history") => ("200 OK", node_history_json(&router, query).await?),
        ("POST", p) if p.starts_with("/v1/nodes/") && p.ends_with("/test") && p.len() > "/v1/nodes//test".len() => {
            let node = percent_decode(&p["/v1/nodes/".len()..p.len() - "/test".len()]);
            let url = query_param(query, "url").unwrap_or_else(|| router.test_url(&node).to_string());
            let ms = query_param(query, "timeout").and_then(|t| t.parse().ok()).unwrap_or(crate::router::PROBE_TIMEOUT.as_millis() as u64).clamp(100, 60_000);
            match router.test_node(&node, &url, std::time::Duration::from_millis(ms), test_source(query)).await {
                Err(e) if e.to_string().starts_with("no such node") => ("404 Not Found", format!("{{\"error\":{}}}", json_str(&e.to_string()))),
                result => ("200 OK", node_test_json(&router, &node, &url, &result)),
            }
        }
        ("POST" | "PUT", p) if p.starts_with("/v1/policies/") => {
            let group = percent_decode(&p["/v1/policies/".len()..]);
            match query_param(query, "select") {
                Some(opt) => match reloader.select(&group, &opt).await {
                    Ok(()) => ("200 OK", format!("{{\"group\":{},\"selected\":{}}}", json_str(&group), json_str(&opt))),
                    Err(e) => ("400 Bad Request", format!("{{\"error\":{}}}", json_str(&e.to_string()))),
                },
                None => ("400 Bad Request", "{\"error\":\"missing ?select=\"}".to_string()),
            }
        }
        ("GET", "/v1/global") => (
            "200 OK",
            format!(
                "{{\"selected\":{},\"options\":[{}]}}",
                json_str(&router.global_policy()),
                router.global_options().iter().map(|name| json_str(name)).collect::<Vec<_>>().join(",")
            ),
        ),
        ("POST" | "PUT", "/v1/global") => match query_param(query, "select") {
            Some(name) => match router.select_global(&name) {
                Ok(()) => ("200 OK", format!("{{\"selected\":{}}}", json_str(&name))),
                Err(error) => ("400 Bad Request", format!("{{\"error\":{}}}", json_str(&error.to_string()))),
            },
            None => ("400 Bad Request", "{\"error\":\"missing ?select=\"}".to_string()),
        },
        ("GET", "/v1/mode") => ("200 OK", format!("{{\"mode\":\"{}\"}}", router.mode().name())),
        ("POST" | "PUT", "/v1/mode") => match query_param(query, "set").as_deref().and_then(crate::router::Mode::parse) {
            Some(m) => {
                router.set_mode(m);
                info!("outbound mode: {}", m.name());
                ("200 OK", format!("{{\"mode\":\"{}\"}}", m.name()))
            }
            None => ("400 Bad Request", "{\"error\":\"set= must be rule, direct or global\"}".to_string()),
        },
        ("GET", "/v1/traffic") => {
            let (up, down, active) = crate::stats::snapshot();
            ("200 OK", format!("{{\"up\":{up},\"down\":{down},\"active\":{active}}}"))
        }
        ("GET", "/v1/dns/privacy") => ("200 OK", router.dns().privacy_json().to_string()),
        ("GET", "/v1/dns") => {
            let items: Vec<String> = crate::dns::cached_answers()
                .iter()
                .map(|e| {
                    let ips: Vec<String> = e.ips.iter().map(|ip| json_str(&ip.to_string())).collect();
                    format!("{{\"name\":{},\"type\":{},\"ttl\":{},\"answers\":[{}]}}", json_str(&e.name), json_str(&e.qtype), e.ttl_left, ips.join(","))
                })
                .collect();
            ("200 OK", format!("{{\"entries\":[{}]}}", items.join(",")))
        }
        ("POST", "/v1/dns/flush") => ("200 OK", format!("{{\"flushed\":{}}}", crate::dns::flush_cache())),
        ("POST", "/v1/modules/update") => match query_param(query, "name") {
            Some(name) => match reloader.update_module(&name).await {
                Ok(summary) => ("200 OK", serde_json::json!({ "ok": true, "summary": summary }).to_string()),
                Err(e) => ("400 Bad Request", error_json(&e).to_string()),
            },
            None => ("400 Bad Request", serde_json::json!({ "error": "name is required" }).to_string()),
        },
        ("POST", "/v1/reload") => match reloader.reload("API").await {
            Ok(summary) => ("200 OK", format!("{{\"reloaded\":true,\"summary\":{}}}", json_str(&summary))),
            Err(e) => ("400 Bad Request", error_json(&e).to_string()),
        },
        ("GET", "/v1/connections") => ("200 OK", recent_connections_json()),
        ("GET", "/v1/connections/active") => {
            let items: Vec<String> = crate::live::active().iter().map(|c| crate::live::conn_json(c)).collect();
            ("200 OK", format!("[{}]", items.join(",")))
        }
        ("GET", p) if p.starts_with("/v1/connections/") && p.ends_with("/http") && p.len() > "/v1/connections//http".len() => {
            match p["/v1/connections/".len()..p.len() - "/http".len()].parse::<u64>().ok().and_then(crate::conns::http) {
                Some(exchange) => ("200 OK", http_exchange_json(&exchange)),
                None => ("404 Not Found", "{\"error\":\"no HTTP details for this connection\"}".to_string()),
            }
        }
        ("DELETE", "/v1/connections") => ("200 OK", format!("{{\"closed\":{}}}", crate::live::close_all())),
        ("DELETE", p) if p.starts_with("/v1/connections/") => match p["/v1/connections/".len()..].parse::<u64>() {
            Ok(id) if crate::live::close(id) => ("200 OK", format!("{{\"closed\":1,\"id\":{id}}}")),
            Ok(id) => ("404 Not Found", format!("{{\"error\":\"no open connection {id}\"}}")),
            Err(_) => ("400 Bad Request", "{\"error\":\"bad connection id\"}".to_string()),
        },
        ("GET", "/v1/stats") => {
            let (up, down, active) = crate::stats::snapshot();
            let history: Vec<String> = crate::stats::history().iter().map(crate::stats::sample_json).collect();
            (
                "200 OK",
                format!(
                    "{{\"up\":{up},\"down\":{down},\"active\":{active},\"policies\":{},\"nodes\":{},\"apps\":{},\"history\":[{}],\"quality\":{},\"quality_total\":{},\"run\":{}}}",
                    totals_json(crate::stats::Kind::Policy),
                    totals_json(crate::stats::Kind::Node),
                    app_totals_json(),
                    history.join(","),
                    router.connection_quality_json(),
                    router.connection_quality_total_json(),
                    crate::stats::run_history::json()
                ),
            )
        }
        ("GET", "/v1/profile") => {
            let path = reloader.path();
            let others: Vec<String> = crate::reload::sibling_profiles(&path).iter().map(|p| json_str(p)).collect();
            ("200 OK", format!("{{\"path\":{},\"profiles\":[{}]}}", json_str(&path), others.join(",")))
        }
        ("POST" | "PUT", "/v1/profile") => match query_param(query, "path") {
            Some(p) => match reloader.switch_profile(&p).await {
                Ok(summary) => ("200 OK", format!("{{\"path\":{},\"reloaded\":true,\"summary\":{}}}", json_str(&reloader.path()), json_str(&summary))),
                Err(e) => ("400 Bad Request", {
                    let mut body = error_json(&e);
                    body["path"] = reloader.path().into();
                    body.to_string()
                }),
            },
            None => ("400 Bad Request", "{\"error\":\"missing ?path=\"}".to_string()),
        },
        // The output path is not taken from the request: the core may run as root, and any
        // local process can reach the API, so it must not choose where root writes or deletes.
        ("POST", "/v1/diag") => {
            let out = crate::diag::default_export_path();
            let config = reloader.path().to_string();
            match tokio::task::spawn_blocking(move || crate::diag::export(&out, Some(&config))).await? {
                Ok(p) => ("200 OK", format!("{{\"path\":{}}}", json_str(&p.to_string_lossy()))),
                Err(e) => ("500 Internal Server Error", format!("{{\"error\":{}}}", json_str(&format!("{e:#}")))),
            }
        }
        ("GET", "/v1/route") => match query_param(query, "target").map(|t| Target::parse_authority(&t, 443)) {
            Some(Ok(t)) => match crate::router::preview_route(router.decide_with(&t, &route_ctx(query))).await {
                Ok(d) => (
                    "200 OK",
                    format!(
                        "{{\"target\":{},\"rule\":{},\"policy\":{},\"outbound\":{},\"process\":{}}}",
                        json_str(&t.to_string()),
                        json_str(&d.rule),
                        json_str(&d.policy),
                        json_str(&d.outbound),
                        json_opt(d.process.as_deref())
                    ),
                ),
                Err(e) => ("500 Internal Server Error", format!("{{\"error\":{}}}", json_str(&e.to_string()))),
            },
            _ => ("400 Bad Request", "{\"error\":\"missing or bad ?target=\"}".to_string()),
        },
        ("GET", "/v1/trace") => match query_param(query, "target").map(|t| Target::parse_authority(&t, 443)) {
            Some(Ok(t)) => {
                let mut ctx = route_ctx(query);
                ctx.sniffed_domain = query_param(query, "sniffed").filter(|s| !s.is_empty());
                match router.trace(&t, &ctx, query_param(query, "url").as_deref()).await {
                    Ok(trace) => ("200 OK", trace.to_string()),
                    Err(e) => ("500 Internal Server Error", serde_json::json!({ "error": crate::connection_failure::chain_text(&e) }).to_string()),
                }
            }
            _ => ("400 Bad Request", "{\"error\":\"missing or bad ?target=\"}".to_string()),
        },
        _ => ("404 Not Found", "{\"error\":\"not found\"}".to_string()),
    })
}
