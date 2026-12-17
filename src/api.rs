//! Minimal control API.
//!
//!   GET  /v1/subscriptions                  subscription usage, expiry, fetch status and last node change (full URLs need the token)
//!   POST /v1/subscriptions/update[?name=<n>] download every subscription (or the one named) now and reload
//!   GET  /v1/scripts                        global switch, script sources/hashes, latest execution (`last`) and the latest 20 (`history`, newest first)
//!   GET  /v1/scripts/notifications          most recent 50 buffered script notifications
//!   POST /v1/scripts/<name>/run             run one enabled cron script
//!   POST /v1/scripts/<name>/enabled?enabled=true|false  toggle a script for this core lifetime
//!   GET  /v1/modules                        each `[Module]` line: title, arguments, lines added, error or why skipped
//!   GET  /v1/rules                          every rule in order: index, rule, policy and the connections it decided (`hits`)
//!   GET  /v1/rulesets                       rule sets in use: source, kind, entries, last update and error, hits, using rules
//!   POST /v1/rulesets/update[?source=<s>]   download every remote rule set (or the one with that source) now; each keeps its copy when this fails
//!   POST /v1/modules/update?name=<n>        download one remote module now, whatever its interval, and reload
//!   GET  /v1/policies                       groups, current selection and options
//!   POST /v1/policies/<group>?select=<opt>  switch a select group
//!   POST /v1/policies/<group>/test          run an automatic group's health check now
//!   POST /v1/services/check               bounded HTTPS checks: {services:[{name?,target?}]} or {target}; a check the
//!                                           egress guard refuses (`skipped: guard_refused`, `evidence.guard_reason`) or
//!                                           whose decided node is the failed exit (`skipped: exit_failed`) is not sent
//!   GET  /v1/route?target=<host[:port]>     explain which rule and outbound a target hits
//!   POST /v1/network/check                  check the network path again (web login, internet if unproven, and
//!                                           the fallback node for two minutes while it has no connections); returns `path`
//!                                           as it stands: the new results come with `connectivity` events
//!   POST /v1/network/exit-check             the exit check alone (the activity page is open): the fallback node for
//!                                           two minutes while it has no connections, never the web login or internet
//!                                           probes; returns `path` as /v1/network/check does. A new path, so an older
//!                                           core answers 404 instead of running every check (it ignores queries)
//!   POST /v1/network/refresh                after a network change: `unchanged`, `repaired` (enhanced mode's scoped
//!                                           route moved to the new gateway in place) or `restart` (another interface)
//!   GET  /v1/trace?target=<host[:port]>[&url=<url>&process=<name>&src=<ip:port>&sniffed=<name>]
//!                                           everything that decides one request: mode, rule and its place,
//!                                           group chain, node and its server, guard, decryption, URL rewrite and scripts
//!   GET  /v1/status                         pid, uid, actual enhanced mode, startup readiness, `connectivity` and `path`, `version` and `started_ms`
//!                                           (`netstate`: link, captive, internet and exit layers and one verdict;
//!                                           names in `resources/network-path.txt`); `connectivity.ready` is the
//!                                           background gate (also closed by a login page or an outage)
//!   GET  /v1/problems                       current problems (`problem::Problem`); `/v1/events` sends `problems` when they change.
//!                                           Errors from updates, reloads and profile switches carry `problem` beside `error`
//!   POST /v1/shutdown                       stop and restore system network state
//!   POST /v1/reload                         reload the config file (and subscriptions)
//!   GET  /v1/mode                           outbound mode: rule, direct or global
//!   POST /v1/mode?set=<mode>                switch the outbound mode
//!   GET  /v1/global                         selected global outbound and available nodes
//!   POST /v1/global?select=<node>           select global outbound independently of rule groups
//!   GET  /v1/traffic                        total bytes up/down and open connections
//!   GET  /v1/dns/privacy                    observed DNS resolution paths and local causes
//!   GET  /v1/dns                            cached DNS answers with their remaining TTL
//!   POST /v1/dns/flush                      empty the DNS cache
//!   GET  /v1/ip-info[?policy=&family=4|6&lang=]  the exit address through one policy (default: the global
//!                                           policy, DIRECT in direct mode), with place and provider (ipwho.is)
//!   GET  /v1/connections                    recent routing decisions, newest last (`rate_up`/`rate_down`
//!                                           in bytes per second while open, `null` once ended; `failure` and
//!                                           `failure_stage` always present, `null` without a failure)
//!   GET  /v1/connections/active             open TCP connections and UDP flows, oldest first
//!   GET  /v1/connections/<id>/http          method, URL, headers and the first 32 KiB of each body of a decrypted
//!                                           or plain HTTP request (needs the API token: they carry cookies and tokens)
//!   DELETE /v1/connections/<id>             close one open connection
//!   DELETE /v1/connections                  close every open connection
//!   GET  /v1/stats                          per-policy/per-node totals and the last 10 min of rates
//!   POST /v1/nodes/<name>/test              latency of one node (or group) right now
//!   GET  /v1/nodes/history                  every node test the core ran or recorded (`since=`, `node=`)
//!   GET  /v1/events                         Server-Sent Events: traffic, conn_open, conn_close, log, problems,
//!                                           policies (selections, latencies, mode or global exit changed; read them again)
//!                                           connectivity ({state: unknown|offline|connected|online, generation, path}; `netstate`,
//!                                           sent when the generation, the verdict or any layer changes)
//!   GET  /v1/profile                        active config file and the other .conf files beside it
//!   POST /v1/profile?path=<file>            validate and switch to another config file
//!   GET  /v1/guard                          egress guards and the checked exit of each node
//!   POST /v1/guard/check?name=<guard>       check fixed exits or rule-selected watch nodes (all guards without name)
//!   POST /v1/guard/exits?policy=<name>[&guard=<name>]  the exits of every node a group (or one node) leads to: `ip` as the
//!                                           guard's probe sees it (the node picks the family), `v4` and `v6` each family alone
//!   POST /v1/guard/suspects/dismiss?key=<k> stop guarding a suspected app as the service's (`suspects` in `/v1/guard`)
//!   POST /v1/guard/flows                    the app's view of this Mac's sockets, swept like the core's own when the
//!                                           core cannot see other programs (inside the system extension)
//!
//! `/v1/guard` is `{"strict","recheck","real":[this machine's public addresses],"guards":[{name,
//! mode,exit_family,apps,domains,policy,expect,probe,udp,blocked,recent:[{time_ms,target,node,ips,reason,process,
//! process_path,pid,network,request_id}],nodes:[{node,state,allowed,dual_stack,checking,ips,checked_ms,error}]}],suspects:[{key,guard,app,
//! process,path,bundle,team,script,since_ms}]}`; a suspect is a program that reached a guard's domains without
//! being one of its apps, guarded as that service's until confirmed or dismissed;
//! `monitor:{audited,carried,violation_total,violations:[{guard,kind,why,target,process,path,outbound,time_ms}],sweeps,sees_all,leaks:[{guard,process,path,pid,remote,network,first_ms,last_ms,count}],others:[…]}` is the
//! audit of every carried connection (`violations` were closed) and the sweep of every socket on this Mac: `leaks` reached the internet without Sluice for a guard, `others` for no guard;
//! `request_id` is the refused request's `/v1/requests` id (null until it is logged);
//! `state` is `verified`, `mismatch`, `unstable`, `leak`, `failed` or null (not checked yet) and
//! `allowed` is whether guarded traffic may use the node now. `/v1/events` also sends `guard`
//! (`guard`, `node`, `state`) whenever a node's result changes.
//!
//! `/v1/connections` also includes `up`/`down`, retained after a TCP stream closes, `end_ms`
//! (null while open), the client's `pid`, `process_path`, `internal` (Sluice's own
//! request) and `hidden_owner` (a client on this Mac whose process a core running as the
//! user cannot see: another user's, usually a system service), and `remote` (the node's
//! server, or the target for DIRECT) with its `country` and `asn` when that is an address.
//! `/v1/connections/active` has `pid`, `process_path`, `internal` and `hidden_owner` too. Both carry `peak_up`/`peak_down` (highest one-second
//! rates, bytes/s); recent ones also `rule_ms`, `connect_ms` and `notes` (`kind` = `rule`,
//! `connected`, `failed`, `timeout`, `retry` or `rejected`, with `node`, `ms`, `detail`).
//! `/v1/connections/active` items: `id`, `start_ms` (Unix ms), `network`, `target`, `src`,
//! `rule`, `policy`, `chain` (the rule's policy through each group's selection down to the
//! node, node last), `outbound`, `process`, `up`/`down` (bytes so far) and `rate_up`/
//! `rate_down` (bytes/s over the last second). Routed UDP flows are listed too.
//!
//! `/v1/stats` is `{"up","down","active","policies":[{name,up,down}],"nodes":[{name,up,down}],
//! "apps":[{process,outbound,policy,up,down}] (per client process, exit and policy; process null
//! when unknown),
//! "history":[{time_ms,up,down,policies:[{policy,up,down}]}]}`: totals in bytes since start,
//! history one sample per second (bytes/s, oldest first, at most 600), with only the policies
//! that moved data in that second.
//! `quality` is an additive map keyed by outbound or currently selected policy group:
//! `{outbound,total,success,node_failures,success_rate,connect_ms,verdict?}` over five minutes.
//! Target failures are in total but excluded from success_rate's denominator; REJECT is
//! excluded entirely. connect_ms is the median successful opening time (null if unknown).
//! verdict is omitted below ten eligible samples, or when normal cannot be established
//! without timing. Group aliases follow the current leaf; load-balance has no single leaf.
//!
//! Node tests (`Router::test_node`) give three readings, in ms, the same for every entry point:
//! `connect_ms` until the node takes the request (DNS, TCP, the handshake with the node; never the
//! target's TLS; whether the node's own connection to the target is in it depends on the protocol,
//! so it is shown but never used to choose), `first_response_ms` until the first response's status
//! line (with the target's TLS and one request), and `rtt_ms`, a second request on the same
//! connection from sending to its status line. `rtt_ms` is null with `rtt_unavailable` (why)
//! when the connection could not be reused: the server closed it or said `Connection: close`,
//! answered HTTP/1.0 without keep-alive, sent more than a HEAD response, refused the second
//! request, or the rest of the first response and the second one took longer than twice the
//! first response (at least 500 ms, within the test's timeout). `ok` is false and all three null
//! when the test failed or timed out; that rests on the first request alone, as before. `latency_ms` is the former
//! name of `first_response_ms`, unchanged in meaning (-1 for a failure in `/v1/policies`), kept
//! until the app and scripts read the new fields; new clients use the three readings.
//!
//! `/v1/policies/<group>/test` answers `{"tested","selected","test_url","results":[{name,ok,
//! connect_ms,first_response_ms,rtt_ms,rtt_unavailable,latency_ms,error}]}`; `error` contains the
//! full error chain for a failed option and is null on success. `/v1/policies` options carry the
//! same fields for the last result (`ok` null and readings null when never tested) and each group
//! its `latency_metric` (url-test: `rtt` or `first-response`, the reading it compares and its
//! `tolerance` is in; null for other types).
//! `?stream=1` returns NDJSON: `kind=result` frames in completion order, each with `done` and
//! `total` (options finished so far, of the options this test probes; 1/1 for a relay group), followed
//! by one `kind=complete` frame with the ordered results and final selection.
//! Manual streamed checks use at most 16 workers; regular health checks use four.
//! `/v1/nodes/<name>/test` takes `url=` (http:// or https://, default the group default test
//! URL) and `timeout=` (ms, default 10000; both requests fit in it) and answers
//! `{"node","outbound","test_url","ok","connect_ms","first_response_ms","rtt_ms","rtt_unavailable",
//! "latency_ms","status","error"}`. Both test endpoints take `source=manual` when a person asked
//! (the app's test buttons) and `source=background` for the app's periodic tests; otherwise the
//! test is recorded as `api`.
//!
//! `/v1/nodes/history` is `{"retention_ms","detail_ms","per_node_limit","total_limit","records":[{time_ms,
//! node,identity,source,test_url,outbound,ok,connect_ms,first_response_ms,rtt_ms,rtt_unavailable,error}],
//! "hours":[{hour_ms,node,tests,failures,rtt_count,rtt_total_ms}]}`, each oldest first: one record per
//! test over the last day (`detail_ms`), failures and equal readings included, `source` one of
//! `manual`, `background`, `script`, `api`, `cli`; before that, one hour per node and hour with its
//! tests, failures and round trips (count and sum), back to 14 days. `since=` (Unix ms) and
//! repeated `node=` narrow both. `identity` (protocol|server|port, null for groups and built-ins)
//! tells apart different nodes of one name in different profiles; `test_url` is the site actually
//! tested. At most 2048 records per node and 200000 in all are kept test by test; past that the
//! oldest fold into hours early. Kept in `node-tests.jsonl` beside the profiles, so the CLI's tests
//! and those before a restart are there too (`stats::node_tests`). The app's own history from before
//! this (`node-quality.json`, recorded only when a displayed value changed, the old reading) is not
//! merged into it: the app that reads this renames that file `node-quality.legacy.json`, shows
//! nothing from it, and the release after deletes it.
//!
//! `/v1/events` sends `event: <kind>` / `data: <json>` frames: `traffic` once a second (a
//! history sample plus `total_up`, `total_down`, `active`), `conn_open`/`conn_close` with a
//! connection item as above, and `log` (`time_ms`, `level`, `message`). `?types=traffic,log`
//! limits the kinds; a comment line every 15 s keeps idle streams open.
//!
//! `POST /v1/profile` parses the file and builds its router first; on any error it answers
//! 400 and the current profile stays active. Listen and enhanced-mode changes are rejected and need
//! a restart.
//!   POST /v1/diag                           write a redacted diagnostics bundle under ~/Library/Logs/Sluice
//!
//! `/v1/route` also takes `process=`, `src=<ip:port>` and `proto=` to test the
//! PROCESS-NAME, SRC-IP and PROTOCOL rules.

use std::sync::Arc;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::PathBuf;

use anyhow::{bail, Context, Result};
use log::{debug, info, warn};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use rand::RngCore;

use crate::reload::Reloader;

/// An error answer: the text, and the classified problem the app names it by.
fn error_json(error: &anyhow::Error) -> serde_json::Value {
    let failure = crate::problem::Failure::of(error);
    serde_json::json!({ "error": failure.raw, "problem": failure })
}
use crate::rule::{ConnInfo, Proto};
use crate::util::Target;

use crate::live::json_str;

/// Form decoding (`application/x-www-form-urlencoded`): `%XX` and `+` as a space.
pub fn percent_decode(s: &str) -> String { decode_percent(s, true) }

/// URI component decoding: `%XX` only. A literal `+` in userinfo (a password) stays `+`.
pub fn uri_decode(s: &str) -> String { decode_percent(s, false) }

fn decode_percent(s: &str, plus_is_space: bool) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' && i + 3 <= b.len() {
            if let Some(v) = std::str::from_utf8(&b[i + 1..i + 3]).ok().and_then(|h| u8::from_str_radix(h, 16).ok()) {
                out.push(v);
                i += 3;
                continue;
            }
        }
        out.push(if plus_is_space && b[i] == b'+' { b' ' } else { b[i] });
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn json_opt(s: Option<&str>) -> String {
    s.map_or("null".to_string(), json_str)
}

/// Client facts for `/v1/route`; with no `process=`, PROCESS-NAME rules see no process.
fn route_ctx(query: &str) -> ConnInfo {
    let proto = query_param(query, "proto").and_then(|p| Proto::parse(&p).ok()).unwrap_or_default();
    let src = query_param(query, "src").and_then(|s| s.parse().ok());
    let ctx = ConnInfo::new(proto, src, None, 0);
    match query_param(query, "process") {
        Some(p) => ctx.with_process(&p),
        None => ctx,
    }
}

fn query_param(query: &str, key: &str) -> Option<String> {
    query.split('&').find_map(|kv| {
        let (k, v) = kv.split_once('=')?;
        (k == key).then(|| percent_decode(v))
    })
}

fn totals_json(kind: crate::stats::Kind) -> String {
    let items: Vec<String> = crate::stats::totals(kind)
        .iter()
        .map(|(n, u, d)| format!("{{\"name\":{},\"up\":{u},\"down\":{d}}}", json_str(n)))
        .collect();
    format!("[{}]", items.join(","))
}

/// `[{process, outbound, policy, up, down}]`: bytes per client process, exit and policy since the
/// core started; `process` is null when the client was never identified.
fn app_totals_json() -> String {
    let items: Vec<String> = crate::stats::app_totals()
        .iter()
        .map(|(process, outbound, policy, u, d)| {
            let process = if process.is_empty() { "null".to_string() } else { json_str(process) };
            format!("{{\"process\":{process},\"outbound\":{},\"policy\":{},\"up\":{u},\"down\":{d}}}", json_str(outbound), json_str(policy))
        })
        .collect();
    format!("[{}]", items.join(","))
}

/// The readings of a test as JSON fields, all null for a failed test. `latency_ms` is the old
/// name of `first_response_ms`, kept for clients written before the three readings.
fn readings_fields(readings: Option<&crate::router::Readings>) -> String {
    let ms = |v: Option<u64>| v.map_or("null".to_string(), |ms| ms.to_string());
    format!("\"ok\":{},\"connect_ms\":{},\"first_response_ms\":{},\"rtt_ms\":{},\"rtt_unavailable\":{},\"latency_ms\":{}",
        readings.is_some(), ms(readings.map(|r| r.connect_ms)), ms(readings.map(|r| r.first_response_ms)),
        ms(readings.and_then(|r| r.rtt_ms)), json_opt(readings.and_then(|r| r.rtt_unavailable.as_deref())),
        ms(readings.map(|r| r.first_response_ms)))
}

pub fn health_result_json(name: &str, result: &crate::router::HealthCheck) -> String {
    format!("{{\"name\":{},{},\"error\":{}}}", json_str(name), readings_fields(result.readings.as_ref()), json_opt(result.error.as_deref()))
}

/// One node test as `/v1/nodes/<name>/test` and `sluice probe` give it.
pub fn node_test_json(router: &crate::router::Router, node: &str, url: &str, result: &Result<crate::router::NodeTest>) -> String {
    match result {
        Ok(t) => format!("{{\"node\":{},\"outbound\":{},\"test_url\":{},{},\"status\":{},\"error\":null}}",
            json_str(node), json_str(&t.outbound), json_str(url), readings_fields(Some(&t.readings)), t.status),
        Err(e) => format!("{{\"node\":{},\"outbound\":{},\"test_url\":{},{},\"status\":null,\"error\":{}}}",
            json_str(node), json_opt(router.resolve(node).ok().as_deref()), json_str(url), readings_fields(None), json_str(&format!("{e:#}"))),
    }
}

/// Who asked for a test, from `source=` (`manual` when a person asked in the app; anything else is `api`).
fn test_source(query: &str) -> crate::stats::node_tests::Source {
    crate::stats::node_tests::Source::parse_api(query_param(query, "source").as_deref())
}

/// `/v1/nodes/history`: every recorded test since `since=` (Unix ms), of each `node=` given or of
/// all nodes. Reading the file blocks, so it runs off the async workers.
async fn node_history_json(router: &crate::router::Router, query: &str) -> Result<String> {
    use crate::stats::node_tests::{DETAIL_MS, PER_NODE_LIMIT, RETENTION_MS, TOTAL_LIMIT};
    let nodes: Vec<String> = query.split('&').filter_map(|kv| kv.split_once('=')).filter(|(k, _)| *k == "node").map(|(_, v)| percent_decode(v)).collect();
    let since = query_param(query, "since").and_then(|v| v.parse().ok()).unwrap_or(0);
    let history = router.test_history();
    let span = tokio::task::spawn_blocking(move || history.query(&nodes, since)).await?;
    Ok(serde_json::json!({"retention_ms": RETENTION_MS, "detail_ms": DETAIL_MS, "per_node_limit": PER_NODE_LIMIT, "total_limit": TOTAL_LIMIT,
        "records": span.records, "hours": span.hours}).to_string())
}

/// One `kind=result` frame: the option's result and how many of the group's options are done.
pub fn group_progress_json(name: &str, result: &crate::router::HealthCheck, progress: crate::router::GroupProgress, url: &str) -> String {
    format!("{{\"kind\":\"result\",\"done\":{},\"total\":{},\"test_url\":{},{}", progress.done, progress.total, json_str(url), &health_result_json(name, result)[1..])
}

pub fn group_complete_json(router: &crate::router::Router, group: &str, results: &[(String, crate::router::HealthCheck)]) -> String {
    let selected = router.groups().into_iter().find(|g| g.name == group).map(|g| g.selected).unwrap_or_default();
    let results = results.iter().map(|(name, result)| health_result_json(name, result)).collect::<Vec<_>>().join(",");
    format!("{{\"kind\":\"complete\",\"tested\":{},\"selected\":{},\"test_url\":{},\"results\":[{}]}}",
            json_str(group), json_str(&selected), json_str(router.test_url(group)), results)
}

/// NDJSON is flushed as options finish; disconnecting drops the probe worker pool.
async fn group_test_stream<S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin>(mut sock: S, router: Arc<crate::router::Router>, group: &str, source: crate::stats::node_tests::Source) -> Result<()> {
    if !router.groups().iter().any(|g| g.name == group) {
        sock.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
        return Ok(());
    }
    sock.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n").await?;
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
    let check = router.check_group_progress(group, 16, source, move |name, result, progress| { let _ = tx.send((name.to_string(), result.clone(), progress)); });
    tokio::pin!(check);
    let results = loop {
        tokio::select! {
            result = &mut check => break result.unwrap_or_default(),
            Some((name, result, progress)) = rx.recv() => {
                sock.write_all(format!("{}\n", group_progress_json(&name, &result, progress, router.test_url(group))).as_bytes()).await?;
            }
        }
    };
    while let Ok((name, result, progress)) = rx.try_recv() {
        sock.write_all(format!("{}\n", group_progress_json(&name, &result, progress, router.test_url(group))).as_bytes()).await?;
    }
    sock.write_all(format!("{}\n", group_complete_json(&router, group, &results)).as_bytes()).await?;
    Ok(())
}

/// Streams events until the client goes away.
async fn events<S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin>(mut sock: S, query: &str) -> Result<()> {
    let types: Option<Vec<String>> = query_param(query, "types").map(|t| t.split(',').map(str::to_string).collect());
    let mut rx = crate::live::subscribe();
    sock.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n: sluice events\n\n").await?;
    let mut keepalive = tokio::time::interval(std::time::Duration::from_secs(15));
    loop {
        tokio::select! {
            e = rx.recv() => match e {
                Ok(e) if types.as_ref().is_none_or(|t| t.iter().any(|k| k == e.kind)) => {
                    sock.write_all(format!("event: {}\ndata: {}\n\n", e.kind, e.data).as_bytes()).await?;
                }
                Ok(_) => {}
                Err(tokio::sync::broadcast::error::RecvError::Lagged(n)) => {
                    sock.write_all(format!(": dropped {n} events\n\n").as_bytes()).await?;
                }
                Err(_) => return Ok(()),
            },
            _ = keepalive.tick() => sock.write_all(b": keepalive\n\n").await?,
        }
    }
}

fn token_path(reloader: &Reloader, port: u16) -> Result<(PathBuf, u32)> {
    let uid = std::fs::metadata(reloader.path())?.uid();
    let dir = if let Some(dir) = std::env::var_os("SLUICE_API_TOKEN_DIR") {
        PathBuf::from(dir)
    } else {
        crate::resource_cache::home(uid).map_err(|_| anyhow::anyhow!("config owner has no home directory"))?
            .join("Library/Application Support/Sluice")
    };
    Ok((dir.join(format!("api-token-{port}")), uid))
}

/// The token file of a running API. Removed when the API stops (shutdown, reload, a test
/// ending), unless another core has since written its own token for the same port.
struct TokenFile {
    path: PathBuf,
    token: String,
}

impl Drop for TokenFile {
    fn drop(&mut self) {
        if std::fs::read_to_string(&self.path).is_ok_and(|t| t == self.token) {
            let _ = std::fs::remove_file(&self.path);
        }
    }
}

/// Removes tokens left by cores that died without cleaning up: nothing listens on their
/// port any more. Interrupted temporary files older than a minute go too.
fn prune_stale_tokens(dir: &std::path::Path, own_port: u16) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if let Some(port) = name.strip_prefix("api-token-").and_then(|p| p.parse::<u16>().ok()) {
            if port == own_port { continue; }
            let live = ["127.0.0.1", "[::1]"].iter().any(|host| {
                format!("{host}:{port}").parse().is_ok_and(|addr| std::net::TcpStream::connect_timeout(&addr, std::time::Duration::from_millis(200)).is_ok())
            });
            if !live { let _ = std::fs::remove_file(entry.path()); }
        } else if name.starts_with(".api-token-") {
            let old = entry.metadata().and_then(|m| m.modified()).ok()
                .and_then(|t| t.elapsed().ok()).is_some_and(|age| age > std::time::Duration::from_secs(60));
            if old { let _ = std::fs::remove_file(entry.path()); }
        }
    }
}

fn create_token(reloader: &Reloader, port: u16) -> Result<TokenFile> {
    let (path, uid) = token_path(reloader, port)?;
    let dir = path.parent().context("API token directory missing")?;
    let dir_was_missing = !dir.exists();
    std::fs::create_dir_all(dir)?;
    if dir_was_missing && unsafe { libc::geteuid() } == 0 {
        // Through a descriptor opened without following links: a symlink planted in place of
        // the new directory must not hand some other directory to the user.
        use std::os::unix::io::AsRawFd;
        let handle = std::fs::OpenOptions::new().read(true).custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW).open(dir)?;
        if unsafe { libc::fchown(handle.as_raw_fd(), uid, !0) } != 0 { return Err(std::io::Error::last_os_error().into()); }
    }
    let mut bytes = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut bytes);
    let token = hex::encode(bytes);
    let tmp = dir.join(format!(".api-token-{port}-{}", std::process::id()));
    let write = || -> Result<()> {
        use std::os::unix::io::AsRawFd;
        let mut file = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).custom_flags(libc::O_NOFOLLOW).open(&tmp)?;
        use std::io::Write;
        file.write_all(token.as_bytes())?;
        file.sync_all()?;
        // Owner and mode on the open file, not its path: the directory belongs to the user,
        // who could swap the name for a link to another file before a path-based chown.
        if unsafe { libc::geteuid() } == 0 && unsafe { libc::fchown(file.as_raw_fd(), uid, !0) } != 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        file.set_permissions(std::fs::Permissions::from_mode(0o600))?;
        std::fs::rename(&tmp, &path)?;
        Ok(())
    };
    let result = write();
    if result.is_err() { let _ = std::fs::remove_file(&tmp); }
    result?;
    prune_stale_tokens(dir, port);
    Ok(TokenFile { path, token })
}

fn authorized(req: &str, token: &str) -> bool {
    let expected = format!("Bearer {token}");
    req.lines().filter_map(|line| line.split_once(':')).any(|(key, value)| {
        if !key.eq_ignore_ascii_case("authorization") { return false; }
        let value = value.trim().as_bytes();
        let expected = expected.as_bytes();
        value.len() == expected.len() && value.iter().zip(expected).fold(0u8, |acc, (a, b)| acc | (a ^ b)) == 0
    })
}

async fn handle(sock: TcpStream, reloader: Arc<Reloader>, token: Arc<String>) -> Result<()> {
    let port=sock.local_addr()?.port();handle_stream(sock,reloader,token,port).await
}
async fn handle_stream<S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin>(mut sock: S, reloader: Arc<Reloader>, token: Arc<String>, port: u16) -> Result<()> {
    let mut buf = vec![0u8; 8192];
    let mut n = 0;
    while n < buf.len() {
        let read = tokio::time::timeout(std::time::Duration::from_secs(5), sock.read(&mut buf[n..])).await??;
        if read == 0 { return Ok(()); }
        n += read;
        if buf[..n].windows(4).any(|w| w == b"\r\n\r\n") { break; }
    }
    if !buf[..n].windows(4).any(|w| w == b"\r\n\r\n") { return Ok(()); }
    // The router current once the request has arrived: a connection opened before a reload
    // or profile switch must not act on the router that was replaced meanwhile.
    let router = reloader.handle.current();
    let req = String::from_utf8_lossy(&buf[..n]);
    let mut parts = req.lines().next().unwrap_or_default().split_whitespace();
    let (method, uri) = (parts.next().unwrap_or_default(), parts.next().unwrap_or_default());
    let (path, query) = uri.split_once('?').unwrap_or((uri, ""));
    let host_ok = req.lines().filter_map(|line| line.split_once(':'))
        .filter(|(key, _)| key.eq_ignore_ascii_case("host"))
        .all(|(_, value)| {
            let host = value.trim();
            ["localhost", "127.0.0.1", "[::1]"].iter().any(|name| host == *name || host == format!("{name}:{port}"))
        });
    if !host_ok || req.lines().any(|line| line.to_ascii_lowercase().starts_with("origin:")) {
        sock.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
        return Ok(());
    }
    // Every endpoint needs the API token (a file only the profile owner can read): recent
    // requests, DNS answers and the event stream are a browsing history, and other processes
    // and other users of this Mac must not read them. `GET /v1/status` stays open for
    // readiness checks and then says only that this core is up.
    let caller_authorized = authorized(&req, &token);
    let public = matches!(method, "GET" | "HEAD") && path == "/v1/status";
    if !public && !caller_authorized {
        sock.write_all(b"HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: 24\r\nConnection: close\r\n\r\n{\"error\":\"unauthorized\"}").await?;
        return Ok(());
    }
    if (method, path) == ("POST", "/v1/services/check") {
        let head_end = buf[..n].windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4;
        let headers = &req[..head_end];
        let lengths: Vec<_> = headers.lines().filter_map(|l| l.split_once(':'))
            .filter(|(k,_)| k.eq_ignore_ascii_case("content-length")).map(|(_,v)| v.trim().parse::<usize>()).collect();
        let length = if headers.lines().filter_map(|l| l.split_once(':')).any(|(k,_)| k.eq_ignore_ascii_case("transfer-encoding")) || lengths.len() != 1 {
            None
        } else { lengths.into_iter().next().and_then(Result::ok) };
        let (status, body) = match length {
            None => ("400 Bad Request", serde_json::json!({"error":"one Content-Length is required; Transfer-Encoding is unsupported"}).to_string()),
            Some(length) if length > 65536 => ("413 Payload Too Large", serde_json::json!({"error":"body exceeds 64 KiB"}).to_string()),
            Some(length) => {
                let mut data = buf[head_end..n].to_vec();
                // One deadline for the entire body, not one timeout per byte.
                let received = tokio::time::timeout(std::time::Duration::from_secs(5), async {
                    while data.len() < length {
                        let mut more = vec![0; (length-data.len()).min(8192)];
                        let read = sock.read(&mut more).await?;
                        if read == 0 { break; }
                        data.extend_from_slice(&more[..read]);
                    }
                    Ok::<_,std::io::Error>(())
                }).await;
                if !matches!(received, Ok(Ok(()))) || data.len() != length {
                    ("400 Bad Request", serde_json::json!({"error":"incomplete body"}).to_string())
                } else {
                    match std::str::from_utf8(&data).map_err(anyhow::Error::from).and_then(crate::services::parse_request) {
                        Ok(probes) => ("200 OK", serde_json::json!({"results": reloader.services.batch(&router,probes).await}).to_string()),
                        Err(error) => ("400 Bad Request", serde_json::json!({"error":error.to_string()}).to_string()),
                    }
                }
            }
        };
        let reply = format!("HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len());
        sock.write_all(reply.as_bytes()).await?;
        return Ok(());
    }
    if (method, path) == ("POST", "/v1/guard/flows") {
        let head_end = buf[..n].windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4;
        let length: usize = req.lines().filter_map(|l| l.split_once(':'))
            .find(|(k, _)| k.eq_ignore_ascii_case("content-length")).and_then(|(_, v)| v.trim().parse().ok()).unwrap_or(0);
        let (status, body) = if length > 4 << 20 {
            ("413 Payload Too Large", "{\"error\":\"too many flows\"}".to_string())
        } else {
            let mut data = buf[head_end..n].to_vec();
            while data.len() < length {
                let mut more = vec![0u8; (length - data.len()).min(65536)];
                let read = tokio::time::timeout(std::time::Duration::from_secs(5), sock.read(&mut more)).await??;
                if read == 0 { break; }
                data.extend_from_slice(&more[..read]);
            }
            match router.guard().sweep_fed(&String::from_utf8_lossy(&data), std::time::Instant::now()) {
                Ok(leaks) => {
                    if !leaks.is_empty() { crate::live::publish("guard", "{\"bypass\":true}"); }
                    ("200 OK", format!("{{\"leaks\":{}}}", leaks.len()))
                }
                Err(e) => ("400 Bad Request", format!("{{\"error\":{}}}", json_str(&e.to_string()))),
            }
        };
        let reply = format!("HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
        sock.write_all(reply.as_bytes()).await?;
        return Ok(());
    }
    if (method, path) == ("GET", "/v1/events") {
        return events(sock, query).await;
    }
    if method == "POST" && path.starts_with("/v1/policies/") && path.ends_with("/test")
        && path.len() >= "/v1/policies//test".len() && query_param(query, "stream").as_deref() == Some("1") {
        let group = percent_decode(&path["/v1/policies/".len()..path.len() - "/test".len()]);
        return group_test_stream(sock, router, &group, test_source(query)).await;
    }

    let (status, body) = match (method, path) {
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
            Some(key) => { router.guard().dismiss_suspect(&key); ("200 OK", "{}".to_string()) }
        },
        ("POST", "/v1/guard/exits") => match query_param(query, "policy") {
            None => ("400 Bad Request", "{\"error\":\"policy is required\"}".to_string()),
            Some(policy) => {
                let nodes: Vec<String> = router.guard_policy_nodes(&policy).into_iter()
                    .filter(|n| !matches!(n.as_str(), "DIRECT" | "REJECT") && router.is_proxy(n)).collect();
                // What the guard's own check would see (its probe), and each family alone.
                let probe = query_param(query, "guard").and_then(|g| router.guard().config.defs.iter().find(|d| d.name == g).map(|d| d.probe.clone()))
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
                        items.push(format!("{{\"node\":{},\"ip\":{ip},\"error\":{error},\"v4\":{v4},\"v4_error\":{v4_error},\"v6\":{v6},\"v6_error\":{v6_error}}}", json_str(node)));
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
                    for node in router.guard_check_nodes(index).await { checks.push((index, node)); }
                }
                // Each node is checked over its own connections; a handful at a time.
                let guard = router.guard();
                guard.forget_real();
                let mut pending = checks.iter();
                loop {
                    let batch: Vec<_> = pending.by_ref().take(4).collect();
                    if batch.is_empty() { break; }
                    futures_util::future::join_all(batch.iter().map(|(index, node)| async {
                        guard.recheck_now(&router, *index, node).await;
                        if guard.config.defs[*index].udp && router.udp_capability(node,443) == "supported" && guard.allows(*index,node) {
                            let _ = guard.recheck_datagram(&router,*index,node).await;
                        }
                    })).await;
                }
                ("200 OK", router.guard_status_json())
            }
        }
        ("POST", "/v1/shutdown") => {
            // Let the HTTP response leave before the supervisor drops the listeners.
            tokio::spawn(async {
                tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                if !crate::tunnel_ffi::request_stop() {
                    unsafe { libc::kill(libc::getpid(), libc::SIGTERM); }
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
                None => "not-enhanced", Some(crate::sysnet::NetworkVerdict::Unchanged) => "unchanged",
                Some(crate::sysnet::NetworkVerdict::Repaired) => "repaired", Some(crate::sysnet::NetworkVerdict::Restart) => "restart",
            };
            ("200 OK", format!("{{\"result\":\"{name}\"}}"))
        }
        // A local latency-check target (probes send HEAD and want a 2xx).
        ("HEAD", "/v1/status") => ("200 OK", String::new()),
        ("GET", "/v1/status") => (
            "200 OK",
            if caller_authorized {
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
            let items: Vec<serde_json::Value> = router.rule_hits().into_iter()
                .map(|(index, rule, policy, hits)| serde_json::json!({"index": index, "rule": rule, "policy": policy, "hits": hits})).collect();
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
            let encoded=&path["/v1/scripts/".len()..path.len()-"/enabled".len()];
            let name=query_param(&format!("name={encoded}"),"name").unwrap_or_default();
            match query_param(query,"enabled").as_deref() {
                Some(v @ ("true"|"false")) if router.scripts.set_enabled(&name,v=="true") => ("200 OK","{}".into()),
                Some("true"|"false") => ("404 Not Found","{\"error\":\"script not found\"}".into()),
                _ => ("400 Bad Request","{\"error\":\"enabled must be true or false\"}".into()),
            }
        }
        ("GET", "/v1/scripts/notifications") => ("200 OK", crate::script::notifications().to_string()),
        ("POST", path) if path.starts_with("/v1/scripts/") && path.ends_with("/run") && path.len() > "/v1/scripts//run".len() => {
            let encoded=&path["/v1/scripts/".len()..path.len()-"/run".len()];
            let name=query_param(&format!("name={encoded}"),"name").unwrap_or_default();
            match router.scripts.scripts.iter().find(|s| s.name==name && s.kind=="cron") {
                Some(script) if router.scripts.enabled && router.scripts.is_enabled(script) => {use crate::script::ScriptExecutor; let output=router.scripts.execute(script,serde_json::json!({})).await;("200 OK",serde_json::to_string(&output.run)?)},
                Some(_) => ("409 Conflict","{\"error\":\"script disabled\"}".into()),
                None => ("404 Not Found","{\"error\":\"cron script not found\"}".into()),
            }
        }
        ("GET", "/v1/scripts") => ("200 OK", router.scripts.status().to_string()),
        ("GET", "/v1/modules") => {
            ("200 OK", serde_json::to_string(&*reloader.modules.read())?)
        }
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
                    let items: Vec<String> = results
                        .iter()
                        .map(|(n, r)| health_result_json(n, r))
                        .collect();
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
                Err(e) if e.to_string().starts_with("no such node") => {
                    ("404 Not Found", format!("{{\"error\":{}}}", json_str(&e.to_string())))
                }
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
        ("GET", "/v1/global") => ("200 OK", format!("{{\"selected\":{},\"options\":[{}]}}",
            json_str(&router.global_policy()), router.global_options().iter().map(|name| json_str(name)).collect::<Vec<_>>().join(","))),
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
                    format!(
                        "{{\"name\":{},\"type\":{},\"ttl\":{},\"answers\":[{}]}}",
                        json_str(&e.name),
                        json_str(&e.qtype),
                        e.ttl_left,
                        ips.join(",")
                    )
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
        ("GET", "/v1/connections") => {
            ("200 OK", recent_connections_json())
        }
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
                    "{{\"up\":{up},\"down\":{down},\"active\":{active},\"policies\":{},\"nodes\":{},\"apps\":{},\"history\":[{}],\"quality\":{}}}",
                    totals_json(crate::stats::Kind::Policy),
                    totals_json(crate::stats::Kind::Node),
                    app_totals_json(),
                    history.join(","),
                    router.connection_quality_json()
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
                Ok(summary) => (
                    "200 OK",
                    format!("{{\"path\":{},\"reloaded\":true,\"summary\":{}}}", json_str(&reloader.path()), json_str(&summary)),
                ),
                Err(e) => (
                    "400 Bad Request",
                    { let mut body = error_json(&e); body["path"] = reloader.path().into(); body.to_string() },
                ),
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
    };
    let resp = format!(
        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    sock.write_all(resp.as_bytes()).await?;
    Ok(())
}

pub async fn serve(addr: String, reloader: Arc<Reloader>) -> Result<()> {
    let socket_addr: std::net::SocketAddr = addr.parse().context("API listen address must be an IP address and port")?;
    if !socket_addr.ip().is_loopback() { bail!("control API must listen on loopback"); }
    let listener = crate::util::listen_tcp(&addr, std::time::Duration::from_secs(2))
        .await
        .map_err(|e| crate::util::listen_error("api", &addr, e))?;
    serve_listener(listener, reloader).await
}

pub async fn serve_listener(listener: tokio::net::TcpListener, reloader: Arc<Reloader>) -> Result<()> {
    let socket_addr = listener.local_addr()?;
    if !socket_addr.ip().is_loopback() { bail!("control API must listen on loopback"); }
    let addr = socket_addr.to_string();
    // Held for as long as the API serves; dropping it removes the token file.
    let token_file = create_token(&reloader, socket_addr.port())?;
    let token = Arc::new(token_file.token.clone());
    info!("control API listening on http://{addr}");
    crate::stats::spawn_sampler();
    // A failed accept (descriptors briefly exhausted, a connection reset while queued) must
    // not end the API task: that would stop the whole core with it. Connections are bounded,
    // so idle event streams cannot use up every descriptor in the first place.
    let slots = Arc::new(tokio::sync::Semaphore::new(MAX_API_CONNECTIONS));
    let mut backoff = std::time::Duration::from_millis(10);
    loop {
        let sock = match listener.accept().await {
            Ok((sock, _)) => { backoff = std::time::Duration::from_millis(10); sock }
            Err(e) => {
                warn!("control API: accept failed ({e}); retrying in {}ms", backoff.as_millis());
                tokio::time::sleep(backoff).await;
                backoff = (backoff * 2).min(std::time::Duration::from_secs(1));
                continue;
            }
        };
        let Ok(slot) = slots.clone().try_acquire_owned() else {
            debug!("control API: {MAX_API_CONNECTIONS} connections open; refusing another");
            continue;
        };
        let reloader = reloader.clone();
        let token = token.clone();
        tokio::spawn(async move {
            let _slot = slot;
            if let Err(e) = handle(sock, reloader, token).await {
                debug!("api: {e:#}");
            }
        });
    }
}

/// Control API connections open at once (the app keeps a few event streams and requests).
const MAX_API_CONNECTIONS: usize = 256;

fn http_exchange_json(e: &crate::conns::HttpExchange) -> String {
    let pairs = |headers: &[(String, String)]| headers.iter()
        .map(|(name, value)| format!("[{},{}]", json_str(name), json_str(value))).collect::<Vec<_>>().join(",");
    format!(
        "{{\"method\":{},\"url\":{},\"request_headers\":[{}],\"status\":{},\"response_headers\":[{}],\"duration_ms\":{},\"error\":{},\"request_body\":{},\"response_body\":{},\"scripts\":{}}}",
        json_str(&e.method), json_str(&e.url), pairs(&e.request_headers),
        e.status.map_or("null".to_string(), |s| s.to_string()), pairs(&e.response_headers),
        e.duration_ms.map_or("null".to_string(), |d| d.to_string()), json_opt(e.error.as_deref()),
        body_preview_json(&e.request_body.snapshot(), &e.request_headers),
        body_preview_json(&e.response_body.snapshot(), &e.response_headers),
        serde_json::to_string(&e.scripts).unwrap(),
    )
}

/// Most a decompressed preview may grow to.
const MAX_DECODED_PREVIEW: usize = 256 * 1024;

/// A body preview for the inspector: `size` bytes passed in total, of which the first
/// part is given in `base64`. gzip and deflate previews are decompressed as far as the
/// captured bytes allow (`decoded` true); other encodings are returned as they were sent,
/// named in `encoding`. `truncated` says the body is longer than what is given.
fn body_preview_json(preview: &crate::conns::BodyPreview, headers: &[(String, String)]) -> String {
    use base64::Engine;
    use std::io::Read;
    let encoding = headers.iter().find(|(name, _)| name.eq_ignore_ascii_case("content-encoding"))
        .map(|(_, value)| value.trim().to_ascii_lowercase()).filter(|value| !value.is_empty() && value != "identity");
    let inflate = |reader: &mut dyn Read| {
        let mut out = Vec::new();
        // A cut-off stream ends in an error; what was decoded before it is still shown. One
        // byte past the limit tells a body that decodes to more than the preview shows.
        let _ = reader.take(MAX_DECODED_PREVIEW as u64 + 1).read_to_end(&mut out);
        out
    };
    let (bytes, decoded) = match encoding.as_deref() {
        Some("gzip" | "x-gzip") => (inflate(&mut flate2::read::MultiGzDecoder::new(&preview.bytes[..])), true),
        Some("deflate") => (inflate(&mut flate2::read::ZlibDecoder::new(&preview.bytes[..])), true),
        _ => (preview.bytes.clone(), false),
    };
    // A compressed preview that yields nothing is more useful shown as it was sent.
    let (mut bytes, decoded) = if decoded && bytes.is_empty() && !preview.bytes.is_empty() { (preview.bytes.clone(), false) } else { (bytes, decoded) };
    let cut = decoded && bytes.len() > MAX_DECODED_PREVIEW;
    if cut { bytes.truncate(MAX_DECODED_PREVIEW); }
    format!("{{\"size\":{},\"truncated\":{},\"encoding\":{},\"decoded\":{},\"base64\":\"{}\"}}",
            preview.total, preview.truncated() || cut, json_opt(encoding.as_deref()), decoded,
            base64::engine::general_purpose::STANDARD.encode(bytes))
}

fn note_json(n: &crate::conns::Note) -> String {
    format!("{{\"kind\":\"{}\",\"node\":{},\"ms\":{},\"detail\":{}}}", n.kind, json_opt(n.node.as_deref()),
            n.ms.map_or("null".to_string(), |v| v.to_string()), json_opt(n.detail.as_deref()))
}

fn recent_connections_json() -> String {
    let items: Vec<String> = crate::conns::recent()
        .iter()
        .map(|c| {
            format!(
                "{{\"id\":{},\"time_ms\":{},\"network\":\"{}\",\"target\":{},\"src\":{},\"rule\":{},\"policy\":{},\"outbound\":{},\"process\":{},\"url\":{},\"mitm\":{},\"http\":{},\"up\":{},\"down\":{},\"end_ms\":{},\"pid\":{},\"process_path\":{},\"internal\":{},\"hidden_owner\":{},\"remote\":{},\"country\":{},\"asn\":{},\"peak_up\":{},\"peak_down\":{},\"rate_up\":{},\"rate_down\":{},\"rule_ms\":{},\"connect_ms\":{},\"notes\":[{}]{}}}",
                c.id,
                c.time_ms,
                c.network,
                json_str(&c.target),
                json_opt(c.src.as_deref()),
                json_str(&c.rule),
                json_str(&c.policy),
                json_str(&c.outbound),
                json_opt(c.process.as_deref()),
                json_opt(c.url.as_deref()),
                c.mitm,
                crate::conns::has_http(c.id),
                c.traffic.up.load(std::sync::atomic::Ordering::Relaxed),
                c.traffic.down.load(std::sync::atomic::Ordering::Relaxed),
                match c.traffic.ended_ms.load(std::sync::atomic::Ordering::Relaxed) { 0 => "null".to_string(), ms => ms.to_string() },
                c.client.pid.map_or("null".to_string(), |p| p.to_string()),
                json_opt(c.client.path.as_deref()),
                c.client.internal,
                c.client.hidden_owner,
                json_opt(c.remote.address.as_deref()),
                json_opt(c.remote.country.as_deref()),
                c.remote.asn.map_or("null".to_string(), |a| a.to_string()),
                c.traffic.peak_up.load(std::sync::atomic::Ordering::Relaxed),
                c.traffic.peak_down.load(std::sync::atomic::Ordering::Relaxed),
                // Only while open: a finished request has no current speed (`null`).
                c.traffic.rates().map_or("null".to_string(), |(up, _)| up.to_string()),
                c.traffic.rates().map_or("null".to_string(), |(_, down)| down.to_string()),
                c.timing.rule_ms.map_or("null".to_string(), |v| v.to_string()),
                c.timing.connect_ms.map_or("null".to_string(), |v| v.to_string()),
                c.notes.iter().map(note_json).collect::<Vec<_>>().join(","),
                // Both keys always, `null` without a failure: their presence says this core
                // classifies failures (K4), so the app never guesses it from the values.
                c.traffic.failure.lock().map_or(",\"failure\":null,\"failure_stage\":null".to_string(),
                    |failure| format!(",\"failure\":\"{}\",\"failure_stage\":\"{}\"", failure.code.name(), failure.stage.name())),
            )
        })
        .collect();
    format!("[{}]", items.join(","))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::net::TcpListener;

    #[tokio::test]
    async fn missing_endpoint_identifiers_return_not_found_without_panicking() {
        let cfg = crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
        let core = Reloader::start(crate::router::Router::new(&cfg).unwrap(), &cfg, "/tmp/sluice-api-missing-id.conf");
        for (method, path) in [("POST", "/v1/scripts/enabled?enabled=true"), ("POST", "/v1/scripts/run"),
                               ("POST", "/v1/scripts//enabled?enabled=true"), ("POST", "/v1/scripts//run"),
                               ("GET", "/v1/connections/http"), ("GET", "/v1/connections//http")] {
            let (mut client, server) = tokio::io::duplex(4096);
            let serving = tokio::spawn(handle_stream(server, core.clone(), Arc::new("token".into()), 6170));
            client.write_all(format!("{method} {path} HTTP/1.1\r\nHost: localhost:6170\r\nAuthorization: Bearer token\r\n\r\n").as_bytes()).await.unwrap();
            let mut response = String::new();
            client.read_to_string(&mut response).await.unwrap();
            serving.await.unwrap().unwrap();
            assert!(response.starts_with("HTTP/1.1 404"), "{path}: {response}");
        }
    }

    #[test]
    fn shared_json_quoting_roundtrips_all_controls_and_unicode() {
        let value: String = (0..32).map(char::from).chain("\"\\雪🦀".chars()).collect();
        let decoded: String = serde_json::from_str(&json_str(&value)).unwrap();
        assert_eq!(decoded, value);
    }

    #[tokio::test]
    async fn recent_and_active_connections_share_byte_counts() {
        let cfg = crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
        let router = crate::router::Router::new(&cfg).unwrap();
        let ctx = ConnInfo::default().with_process("api-byte-test");
        let target = Target::parse_authority("api-byte-test.example:443", 443).unwrap();
        let decision = router.decide_logged(&target, &ctx).await.unwrap();
        let meta = crate::live::ConnMeta { network: "tcp", target: target.to_string(), traffic: decision.traffic, ..Default::default() };
        let (a, mut peer) = tokio::io::duplex(64);
        let mut stream = crate::stats::counted_live(Box::new(a), meta);
        stream.write_all(b"request").await.unwrap();
        peer.write_all(b"response").await.unwrap();
        let mut buf = [0; 8];
        stream.read_exact(&mut buf).await.unwrap();
        let live = crate::live::active().into_iter().find(|c| c.meta.target == target.to_string()).unwrap();
        let active: serde_json::Value = serde_json::from_str(&crate::live::conn_json(&live)).unwrap();
        assert_eq!((active["up"].as_u64(), active["down"].as_u64()), (Some(7), Some(8)));
        let check_recent = || {
            let recent: serde_json::Value = serde_json::from_str(&recent_connections_json()).unwrap();
            let record = recent.as_array().unwrap().iter().find(|c| c["target"] == target.to_string()).unwrap();
            assert_eq!((record["up"].as_u64(), record["down"].as_u64()), (Some(7), Some(8)));
            assert_eq!(record["process"], "api-byte-test");
            assert_eq!(record["policy"], "DIRECT");
            assert!(record.get("time_ms").is_some());
        };
        check_recent();
        // The sampler's rates reach both lists while it is open, and neither once it ended.
        live.meta.traffic.rate_down.store(2_100_000, std::sync::atomic::Ordering::Relaxed);
        live.meta.traffic.rate_up.store(12_000, std::sync::atomic::Ordering::Relaxed);
        let rates = |json: &serde_json::Value| (json["rate_up"].as_u64(), json["rate_down"].as_u64());
        let record = || -> serde_json::Value {
            let recent: serde_json::Value = serde_json::from_str(&recent_connections_json()).unwrap();
            recent.as_array().unwrap().iter().find(|c| c["target"] == target.to_string()).unwrap().clone()
        };
        assert_eq!(rates(&record()), (Some(12_000), Some(2_100_000)));
        let active: serde_json::Value = serde_json::from_str(&crate::live::conn_json(&live)).unwrap();
        assert_eq!(rates(&active), (Some(12_000), Some(2_100_000)));
        drop(stream);
        assert!(!crate::live::active().iter().any(|c| c.id == live.id));
        check_recent();
        assert!(record()["rate_up"].is_null() && record()["rate_down"].is_null(), "an ended request has no speed");
    }

    #[tokio::test]
    async fn policy_test_results_include_errors() {
        let cfg = crate::config::Config::parse("[Proxy Group]\nG = select, REJECT\n[Rule]\nFINAL,G\n").unwrap();
        let router = Arc::new(crate::router::Router::new(&cfg).unwrap());
        let results = router.check_group("G", crate::stats::node_tests::Source::Api).await.unwrap();
        let body: serde_json::Value = serde_json::from_str(&health_result_json(&results[0].0, &results[0].1)).unwrap();
        assert_eq!(body, serde_json::json!({"name":"REJECT", "ok":false, "connect_ms":null, "first_response_ms":null, "rtt_ms":null,
            "rtt_unavailable":null, "latency_ms":null, "error":"rejected"}));
        let readings = crate::router::Readings { connect_ms: 1, first_response_ms: 3, rtt_ms: None, rtt_unavailable: Some("closed".into()) };
        let success = crate::router::HealthCheck { readings: Some(readings), error: None };
        let body: serde_json::Value = serde_json::from_str(&health_result_json("healthy", &success)).unwrap();
        assert_eq!(body, serde_json::json!({"name":"healthy", "ok":true, "connect_ms":1, "first_response_ms":3, "rtt_ms":null,
            "rtt_unavailable":"closed", "latency_ms":3, "error":null}));
        let failure = crate::router::HealthCheck { readings: None, error: Some("TLS: \"bad signature\"\n雪".into()) };
        let body: serde_json::Value = serde_json::from_str(&health_result_json("failed", &failure)).unwrap();
        assert_eq!(body["error"], "TLS: \"bad signature\"\n雪");
    }

    #[tokio::test]
    async fn policy_stream_sends_fast_result_before_the_slow_probe_and_completion() {
        use tokio::io::{AsyncBufReadExt, BufReader};
        let target = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = target.local_addr().unwrap();
        let (release, wait) = tokio::sync::oneshot::channel();
        let responder = tokio::spawn(async move {
            let (mut socket, _) = target.accept().await.unwrap();
            let mut request = [0; 1024]; assert!(socket.read(&mut request).await.unwrap() > 0);
            wait.await.unwrap();
            socket.write_all(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n").await.unwrap();
        });
        let cfg = crate::config::Config::parse(&format!("[Proxy Group]\nG = select, DIRECT, REJECT, url=http://{address}/check\n[Rule]\nFINAL,G\n")).unwrap();
        let reloader = Reloader::start(crate::router::Router::new(&cfg).unwrap(), &cfg, "unused.conf");
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move { let (socket, _) = listener.accept().await.unwrap(); handle(socket, reloader, Arc::new("test-token".into())).await.unwrap(); });
        let mut client = TcpStream::connect(address).await.unwrap();
        client.write_all(b"POST /v1/policies/G/test?stream=1 HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer test-token\r\n\r\n").await.unwrap();
        let mut reader = BufReader::new(client);
        loop {
            let mut line = String::new();
            tokio::time::timeout(std::time::Duration::from_secs(2), reader.read_line(&mut line)).await.unwrap().unwrap();
            if line == "\r\n" { break; }
        }
        let mut line = String::new();
        tokio::time::timeout(std::time::Duration::from_secs(2), reader.read_line(&mut line)).await.unwrap().unwrap();
        let first: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert_eq!(first["kind"], "result"); assert_eq!(first["name"], "REJECT");
        assert_eq!((first["done"].as_u64(), first["total"].as_u64()), (Some(1), Some(2)), "Each frame says how far the group is");
        assert_eq!(first["error"], "rejected");
        assert!(!server.is_finished(), "The response must stream before the group is complete");
        release.send(()).unwrap();
        let mut remaining = String::new(); reader.read_to_string(&mut remaining).await.unwrap();
        let frames = remaining.lines().map(|line| serde_json::from_str::<serde_json::Value>(line).unwrap()).collect::<Vec<_>>();
        assert_eq!(frames[0]["name"], "DIRECT");
        assert_eq!((frames[0]["done"].as_u64(), frames[0]["total"].as_u64()), (Some(2), Some(2)));
        assert_eq!(frames[1]["kind"], "complete"); assert_eq!(frames[1]["results"].as_array().unwrap().len(), 2);
        responder.await.unwrap(); server.await.unwrap();
    }

    #[tokio::test]
    async fn node_history_lists_every_test_with_who_asked() {
        let cfg = crate::config::Config::parse("[Proxy Group]\nG = select, REJECT\n[Rule]\nFINAL,G\n").unwrap();
        let reloader = Reloader::start(crate::router::Router::new(&cfg).unwrap(), &cfg, "unused.conf");
        let ask = |request: &'static str| {
            let reloader = reloader.clone();
            async move {
                let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let address = listener.local_addr().unwrap();
                let server = tokio::spawn(async move { let (socket, _) = listener.accept().await.unwrap(); handle(socket, reloader, Arc::new("t".into())).await.unwrap(); });
                let mut client = TcpStream::connect(address).await.unwrap();
                client.write_all(format!("{request} HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer t\r\n\r\n").as_bytes()).await.unwrap();
                let mut response = String::new();
                client.read_to_string(&mut response).await.unwrap();
                server.await.unwrap();
                serde_json::from_str::<serde_json::Value>(response.split_once("\r\n\r\n").unwrap().1).unwrap()
            }
        };
        let test = ask("POST /v1/nodes/REJECT/test?source=manual").await;
        assert_eq!((test["ok"].clone(), test["rtt_ms"].clone(), test["first_response_ms"].clone()), (false.into(), serde_json::Value::Null, serde_json::Value::Null));
        ask("POST /v1/policies/G/test").await;
        let policies = ask("GET /v1/policies").await;
        assert_eq!(policies[0]["options"][0]["latency_ms"], -1, "a failure keeps its old -1");
        assert_eq!(policies[0]["latency_metric"], serde_json::Value::Null);
        let history = ask("GET /v1/nodes/history?node=REJECT").await;
        let records = history["records"].as_array().unwrap();
        assert_eq!(records.iter().map(|r| r["source"].as_str().unwrap()).collect::<Vec<_>>(), ["manual", "api"]);
        assert!(records.iter().all(|r| r["ok"] == false && r["error"].as_str().is_some_and(|e| e.contains("rejected"))));
        assert_eq!(history["retention_ms"], crate::stats::node_tests::RETENTION_MS);
        assert!(ask("GET /v1/nodes/history?node=other").await["records"].as_array().unwrap().is_empty());
    }

    #[tokio::test]
    async fn subscriptions_endpoint_exposes_metadata_additively() {
        let cfg = crate::config::Config {
            subscriptions: vec![crate::subscription::SubscriptionInfo {
                skipped: Vec::new(),
                group: "Airport".into(), url: "http://127.0.0.1/sub".into(),
                metadata: crate::ruleset::FetchMetadata { upload: Some(10), download: Some(20), total: Some(100), expire: Some(1800000000), update_interval_hours: Some(6), last_fetch: Some(1700000000) },
                last_error: Some(crate::problem::Failure::new(crate::problem::Code::FetchDenied, "HTTP 403: 禁止访问")), node_count: 2, notices: vec![], nodes: vec![], groups: vec![], rules: None, change: None, template: None,
            }], ..crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap()
        };
        let reloader = Reloader::start(crate::router::Router::new(&cfg).unwrap(), &cfg, "unused.conf");
        for path in ["/v1/subscriptions", "/v1/policies"] {
            let (mut client, socket) = tokio::io::duplex(64 * 1024);
            let reloader = reloader.clone();
            let server = tokio::spawn(async move {
                handle_stream(socket, reloader, Arc::new("test-token".into()), 6170).await.unwrap();
            });
            client.write_all(format!("GET {path} HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer test-token\r\n\r\n").as_bytes()).await.unwrap();
            let mut raw = String::new();
            client.read_to_string(&mut raw).await.unwrap();
            server.await.unwrap();
            assert!(raw.starts_with("HTTP/1.1 200 OK"));
            let body: serde_json::Value = serde_json::from_str(raw.split_once("\r\n\r\n").unwrap().1).unwrap();
            if path == "/v1/subscriptions" {
                assert_eq!(body, serde_json::json!([{"group":"Airport", "url":"http://127.0.0.1/sub", "upload":10, "download":20, "total":100, "expire":1800000000, "update_interval_hours":6, "last_fetch":1700000000, "last_error":"HTTP 403: 禁止访问", "node_count":2, "notices":[], "change":null}]));
            } else { assert_eq!(body, serde_json::json!([])); }
        }
        // Without the token nothing is read.
        let (mut client, socket) = tokio::io::duplex(64 * 1024);
        let server = tokio::spawn(async move { handle_stream(socket, reloader, Arc::new("test-token".into()), 6170).await.unwrap(); });
        client.write_all(b"GET /v1/subscriptions HTTP/1.1\r\nHost: localhost\r\n\r\n").await.unwrap();
        let mut raw = String::new();
        client.read_to_string(&mut raw).await.unwrap();
        server.await.unwrap();
        assert!(raw.starts_with("HTTP/1.1 401") && !raw.contains("/sub"), "{raw}");
    }

    #[test]
    fn decode() {
        assert_eq!(percent_decode("%E9%A6%99%E6%B8%AF+SS"), "香港 SS");
        assert_eq!(percent_decode("a%2"), "a%2");
        assert_eq!(query_param("x=1&select=JP%20Node", "select").as_deref(), Some("JP Node"));
        assert!(!authorized("POST /v1/shutdown HTTP/1.1\r\n\r\n", "secret"));
        assert!(!authorized("POST /v1/shutdown HTTP/1.1\r\nAuthorization: Bearer wrong\r\n\r\n", "secret"));
        assert!(authorized("POST /v1/shutdown HTTP/1.1\r\naUtHoRiZaTiOn: Bearer secret\r\n\r\n", "secret"));
    }

    #[tokio::test]
    async fn global_endpoint_validates_and_selects_without_changing_rule_groups() {
        let cfg = crate::config::Config::parse("[Proxy]\nHK Node = ss, 127.0.0.1, 9, encrypt-method=aes-256-gcm, password=fixture\n[Proxy Group]\nProxy = select, HK Node, DIRECT\n[Rule]\nFINAL,Proxy\n").unwrap();
        let reloader = Reloader::start(crate::router::Router::new(&cfg).unwrap(), &cfg, "unused.conf");
        for (method, path, expected_status, expected_selected) in [
            ("GET", "/v1/global", "200 OK", Some("Proxy")),
            ("POST", "/v1/global?select=HK%20Node", "200 OK", Some("HK Node")),
            ("POST", "/v1/global?select=DIRECT", "200 OK", Some("DIRECT")),
            ("POST", "/v1/global?select=Missing", "400 Bad Request", None),
            ("POST", "/v1/global", "400 Bad Request", None),
            ("GET", "/v1/global", "200 OK", Some("DIRECT")),
        ] {
            let (mut client, socket) = tokio::io::duplex(64 * 1024);
            let owner = reloader.clone();
            let server = tokio::spawn(async move {
                handle_stream(socket, owner, Arc::new("test-token".into()), 6170).await.unwrap();
            });
            client.write_all(format!("{method} {path} HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer test-token\r\n\r\n").as_bytes()).await.unwrap();
            let mut raw = String::new();
            client.read_to_string(&mut raw).await.unwrap();
            server.await.unwrap();
            assert!(raw.starts_with(&format!("HTTP/1.1 {expected_status}")), "{raw}");
            let body: serde_json::Value = serde_json::from_str(raw.split_once("\r\n\r\n").unwrap().1).unwrap();
            if let Some(selected) = expected_selected { assert_eq!(body["selected"], selected); }
            else { assert!(body["error"].is_string()); }
        }
        assert_eq!(reloader.handle.current().groups()[0].selected, "HK Node");
    }

    #[test]
    fn body_previews_are_decompressed_when_possible_and_say_what_they_are() {
        use base64::Engine;
        use std::io::Write;
        let text = |json: &str| {
            let value: serde_json::Value = serde_json::from_str(json).unwrap();
            let bytes = base64::engine::general_purpose::STANDARD.decode(value["base64"].as_str().unwrap()).unwrap();
            (value.clone(), bytes)
        };
        let plain = crate::conns::BodyPreview { bytes: b"{\"ok\":true}".to_vec(), total: 11 };
        let (value, bytes) = text(&body_preview_json(&plain, &[("content-type".into(), "application/json".into())]));
        assert_eq!(bytes, b"{\"ok\":true}");
        assert_eq!((value["size"].as_u64(), value["truncated"].as_bool(), value["decoded"].as_bool()), (Some(11), Some(false), Some(false)));
        assert!(value["encoding"].is_null());

        let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
        // Varied enough that half of the compressed stream still holds whole blocks.
        let original = (0..6000).map(|i| format!("你好 {}", i * 7919 % 10007)).collect::<Vec<_>>().join(",");
        encoder.write_all(original.as_bytes()).unwrap();
        let gz = encoder.finish().unwrap();
        let headers = [("Content-Encoding".to_string(), "gzip".to_string())];
        let whole = crate::conns::BodyPreview { total: gz.len() as u64, bytes: gz.clone() };
        let (value, bytes) = text(&body_preview_json(&whole, &headers));
        assert_eq!(String::from_utf8(bytes).unwrap(), original);
        assert_eq!((value["decoded"].as_bool(), value["encoding"].as_str()), (Some(true), Some("gzip")));
        // Cut off mid-stream: what decodes is shown and the preview is marked as partial.
        let cut = crate::conns::BodyPreview { total: gz.len() as u64, bytes: gz[..gz.len() / 2].to_vec() };
        let (value, bytes) = text(&body_preview_json(&cut, &headers));
        assert!(!bytes.is_empty() && bytes.len() < original.len() && original.as_bytes().starts_with(&bytes));
        assert_eq!(value["truncated"].as_bool(), Some(true));
        // Fully captured, but decoding to more than the preview limit: also partial.
        let mut big = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
        big.write_all(&vec![b'a'; 300 * 1024]).unwrap();
        let big = big.finish().unwrap();
        let (value, bytes) = text(&body_preview_json(&crate::conns::BodyPreview { total: big.len() as u64, bytes: big }, &headers));
        assert_eq!((bytes.len(), value["truncated"].as_bool()), (MAX_DECODED_PREVIEW, Some(true)));
        // An encoding the core does not decode is passed through and named.
        let br = crate::conns::BodyPreview { bytes: vec![0x1b, 0x02, 0x00], total: 3 };
        let (value, bytes) = text(&body_preview_json(&br, &[("content-encoding".into(), "br".into())]));
        assert_eq!((bytes, value["decoded"].as_bool(), value["encoding"].as_str()), (vec![0x1b, 0x02, 0x00], Some(false), Some("br")));
    }

    /// Decrypted headers hold cookies and tokens, so this one GET needs the API token.
    #[tokio::test]
    async fn http_details_need_the_token_and_report_headers_in_order() {
        let cfg = crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
        let reloader = Reloader::start(crate::router::Router::new(&cfg).unwrap(), &cfg, "unused.conf");
        let id = 8_000_000_123u64;
        crate::conns::attach_http(id, crate::conns::HttpExchange {
            method: "POST".into(), url: "https://api.example.com/v1/items?x=1".into(),
            request_headers: vec![("authorization".into(), "Bearer \"quoted\"".into()), ("accept".into(), "*/*".into())],
            status: Some(201), response_headers: vec![("content-type".into(), "application/json".into())],
            duration_ms: Some(42), error: None, ..Default::default()
        });
        for (path, token, expected) in [
            (format!("/v1/connections/{id}/http"), None, "401 Unauthorized"),
            (format!("/v1/connections/{id}/http"), Some("wrong"), "401 Unauthorized"),
            (format!("/v1/connections/{id}/http"), Some("test-token"), "200 OK"),
            // An id the process-wide counter never issues: id 1 may be another test's MITM
            // connection with an exchange recorded (this failed at random in full runs).
            (format!("/v1/connections/{}/http", u64::MAX - 7), Some("test-token"), "404 Not Found"),
            ("/v1/connections/abc/http".to_string(), Some("test-token"), "404 Not Found"),
        ] {
            let (mut client, socket) = tokio::io::duplex(64 * 1024);
            let owner = reloader.clone();
            let server = tokio::spawn(async move {
                handle_stream(socket, owner, Arc::new("test-token".into()), 6170).await.unwrap();
            });
            let auth = token.map_or(String::new(), |t| format!("Authorization: Bearer {t}\r\n"));
            client.write_all(format!("GET {path} HTTP/1.1\r\nHost: localhost\r\n{auth}\r\n").as_bytes()).await.unwrap();
            let mut raw = String::new();
            client.read_to_string(&mut raw).await.unwrap();
            server.await.unwrap();
            assert!(raw.starts_with(&format!("HTTP/1.1 {expected}")), "{path}: {raw}");
            if expected == "200 OK" {
                let body: serde_json::Value = serde_json::from_str(raw.split_once("\r\n\r\n").unwrap().1).unwrap();
                assert_eq!(body["method"], "POST");
                assert_eq!(body["status"], 201);
                assert_eq!(body["duration_ms"], 42);
                assert_eq!(body["request_headers"][0][0], "authorization");
                assert_eq!(body["request_headers"][0][1], "Bearer \"quoted\"");
                assert_eq!(body["response_headers"][0][1], "application/json");
                assert!(body["error"].is_null());
            }
        }
    }
}

#[cfg(test)]
mod token_file_tests {
    use super::*;

    #[test]
    fn stale_tokens_are_pruned_and_own_tokens_removed_on_drop() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-token-test-{}", std::process::id())));
        std::fs::create_dir_all(&dir).unwrap();
        let live = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let live_port = live.local_addr().unwrap().port();
        let dead_port = { let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap(); l.local_addr().unwrap().port() };
        for name in [format!("api-token-{live_port}"), format!("api-token-{dead_port}"), "api-token-1".into(), ".api-token-9-1".into(), "unrelated.conf".into()] {
            std::fs::write(dir.join(name), "x").unwrap();
        }
        // An interrupted temporary file only goes once it is older than a minute.
        let old = std::fs::File::options().write(true).open(dir.join(".api-token-9-1")).unwrap();
        old.set_modified(std::time::SystemTime::now() - std::time::Duration::from_secs(120)).unwrap();
        std::fs::write(dir.join(".api-token-9-2"), "x").unwrap();
        prune_stale_tokens(&dir, 1);
        let left: std::collections::BTreeSet<String> = std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
        let want: std::collections::BTreeSet<String> = [format!("api-token-{live_port}"), "api-token-1".into(), ".api-token-9-2".into(), "unrelated.conf".into()].into_iter().collect();
        assert_eq!(left, want, "own port, a live port, a fresh temp file and other files stay");

        let path = dir.join("api-token-1");
        std::fs::write(&path, "mine").unwrap();
        drop(TokenFile { path: path.clone(), token: "mine".into() });
        assert!(!path.exists(), "own token removed");
        std::fs::write(&path, "newer core").unwrap();
        drop(TokenFile { path: path.clone(), token: "mine".into() });
        assert!(path.exists(), "a newer core's token is kept");
        drop(live);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}

#[cfg(test)]
mod script_tests {
    use super::*;
    #[tokio::test]
    async fn script_api_lists_runs_and_disables_cron_over_a_duplex_stream() {
        let mut cfg=crate::config::Config::parse("[Script]\njob=type=cron,script-path=job.js,cronexp=\"0 * * * *\",timeout=0.1\n[Rule]\nFINAL,DIRECT\n").unwrap();
        cfg.scripts[0].source=Some("$notification.post('api-fixture','','complete');$done();".into());
        let core=Reloader::start(crate::router::Router::new(&cfg).unwrap(),&cfg,"/tmp/sluice-script-api-unused.conf");
        async fn call(core:Arc<Reloader>,method:&str,path:&str,authorized:bool)->String {
            let (mut client,server)=tokio::io::duplex(64*1024);
            let token=Arc::new("fixture-token".into());
            let serving=tokio::spawn(handle_stream(server,core,token,6170));
            let auth=if authorized {"Authorization: Bearer fixture-token\r\n"} else {""};
            client.write_all(format!("{method} {path} HTTP/1.1\r\nHost: localhost:6170\r\n{auth}\r\n").as_bytes()).await.unwrap();
            let mut response=String::new();client.read_to_string(&mut response).await.unwrap();serving.await.unwrap().unwrap();response
        }
        assert!(call(core.clone(),"GET","/v1/scripts",false).await.starts_with("HTTP/1.1 401"));
        assert!(call(core.clone(),"GET","/v1/scripts",true).await.contains("\"type\":\"cron\""));
        assert!(call(core.clone(),"POST","/v1/scripts/job/run",false).await.starts_with("HTTP/1.1 401"));
        assert!(call(core.clone(),"POST","/v1/scripts/job/run",true).await.contains("\"outcome\":\"done\""));
        assert!(call(core.clone(),"GET","/v1/scripts/notifications",true).await.contains("api-fixture"));
        assert!(call(core.clone(),"POST","/v1/scripts/job/enabled?enabled=false",true).await.starts_with("HTTP/1.1 200"));
        assert!(call(core.clone(),"POST","/v1/scripts/job/run",true).await.starts_with("HTTP/1.1 409"));
        assert!(call(core,"POST","/v1/scripts/missing/run",true).await.starts_with("HTTP/1.1 404"));
    }

    /// Only readiness is open: a caller without the token learns that the core is up, and
    /// nothing of what it carried (requests, DNS answers, events, profile path, capabilities).
    #[tokio::test]
    async fn without_the_token_only_readiness_is_answered() {
        let cfg=crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
        let core=Reloader::start(crate::router::Router::new(&cfg).unwrap(),&cfg,"/tmp/sluice-api-token-unused.conf");
        async fn get(core:Arc<Reloader>,path:&str,authorized:bool)->String {
            let (mut client,server)=tokio::io::duplex(64*1024);
            let serving=tokio::spawn(handle_stream(server,core,Arc::new("fixture-token".into()),6170));
            let auth=if authorized {"Authorization: Bearer fixture-token\r\n"} else {""};
            client.write_all(format!("GET {path} HTTP/1.1\r\nHost: localhost:6170\r\n{auth}\r\n").as_bytes()).await.unwrap();
            let mut response=String::new();client.read_to_string(&mut response).await.unwrap();serving.await.unwrap().unwrap();response
        }
        let (mut client,server)=tokio::io::duplex(64*1024);
        let serving=tokio::spawn(handle_stream(server,core.clone(),Arc::new("fixture-token".into()),6170));
        client.write_all(b"HEAD /v1/status HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n").await.unwrap();
        let mut head=String::new();client.read_to_string(&mut head).await.unwrap();serving.await.unwrap().unwrap();
        assert!(head.starts_with("HTTP/1.1 200"),"{head}");
        let open=get(core.clone(),"/v1/status",false).await;
        assert!(open.starts_with("HTTP/1.1 200") && open.contains("\"ready\"") && !open.contains("config") && !open.contains("capabilities"), "{open}");
        let full=get(core.clone(),"/v1/status",true).await;
        assert!(full.contains("\"config\"") && full.contains("\"capabilities\""), "{full}");
        for path in ["/v1/connections","/v1/connections/active","/v1/dns","/v1/dns/privacy","/v1/events","/v1/stats","/v1/profile","/v1/guard","/v1/policies","/v1/route?target=example.com"] {
            assert!(get(core.clone(),path,false).await.starts_with("HTTP/1.1 401"),"{path}");
        }
    }
}

#[cfg(test)]
#[path = "api/connection_failure_tests.rs"]
mod connection_failure_tests;

#[cfg(test)]
mod quality_tests;

#[cfg(test)]
mod dns_privacy_tests;

#[cfg(test)]
mod services_tests;
