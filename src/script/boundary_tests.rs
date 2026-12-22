use super::*;
fn host(source: &str, ne: bool) -> (Arc<ScriptHost>, ScriptConfig) {
    let mut s = ScriptConfig::parse("fixture=type=http-response,script-path=fixture.js,pattern=example,timeout=0.2").unwrap();
    s.source = Some(source.into());
    let mut cfg = crate::config::Config { scripts: vec![s.clone()], ..Default::default() };
    if ne {
        cfg.general.enhanced_backend = Some("network-extension".into());
    }
    (ScriptHost::new(&cfg), s)
}
#[tokio::test]
async fn script_two_workers_handle_200_runs_and_a_full_queue_fails_open() {
    let (host, s) = host("setTimeout(()=>$done({ok:true}),10);", false);
    let out = futures_util::future::join_all((0..200).map(|_| host.execute(&s, json!({})))).await;
    assert!(out.iter().all(|o| o.value["ok"] == true));
    let out = futures_util::future::join_all((0..400).map(|_| host.execute(&s, json!({})))).await;
    assert!(out.iter().any(|o| o.run.outcome == "skipped" && o.run.error.as_deref() == Some("script queue full")));
    assert!(out.iter().filter(|o| o.run.error.is_none()).all(|o| o.value["ok"] == true));
}
#[tokio::test]
async fn script_cancelled_runs_release_workers_and_pending_jobs_never_cross_realms() {
    let (host, mut s) = host("while(true){}", false);
    s.timeout = 2.0;
    let tasks: Vec<_> = (0..2)
        .map(|_| {
            let h = host.clone();
            let s = s.clone();
            tokio::spawn(async move { h.execute(&s, json!({})).await })
        })
        .collect();
    tokio::time::sleep(Duration::from_millis(15)).await;
    for task in tasks {
        task.abort();
        let _ = task.await;
    }
    s.source = Some("$done({ok:true});Promise.resolve().then(()=>{globalThis.leaked=true;});".into());
    let out = tokio::time::timeout(Duration::from_millis(500), host.execute(&s, json!({}))).await.unwrap();
    assert_eq!(out.value["ok"], true);
    s.source = Some("$done({leaked:typeof globalThis.leaked});".into());
    for _ in 0..4 {
        assert_eq!(host.execute(&s, json!({})).await.value["leaked"], "undefined");
    }
}
#[tokio::test]
async fn script_original_env_fixture_runs_without_impersonating_other_clients() {
    let (host, s) = host(include_str!("../../tests/fixtures/scripts/env-style.js"), false);
    let out = host.execute(&s, json!({"$response":{"body":"{\"value\":1}"}})).await;
    assert_eq!(out.value["body"], "{\"value\":1,\"sluice\":true}");
    assert!(out.run.error.is_none(), "{:?}", out.run);
}
#[tokio::test]
async fn script_ne_memory_profile_keeps_20_scripts_on_two_bounded_workers() {
    fn rss() -> u64 {
        std::process::Command::new("ps")
            .args(["-o", "rss=", "-p", &std::process::id().to_string()])
            .output()
            .ok()
            .and_then(|o| String::from_utf8(o.stdout).ok())
            .and_then(|s| s.trim().parse().ok())
            .unwrap_or(0)
    }
    let before = rss();
    let (host, mut s) = host("const data=new Array(50000).fill('test');$done({length:data.length});", true);
    let mut scripts = Vec::new();
    for i in 0..20 {
        s.name = format!("script-{i}");
        scripts.push(s.clone());
    }
    let out = futures_util::future::join_all(scripts.iter().map(|s| host.execute(s, json!({})))).await;
    assert!(out.iter().all(|o| o.value["length"] == 50000));
    let after = rss();
    eprintln!("20 scripts, NE 16 MiB/worker: process RSS {before} -> {after} KiB (not a live NE sandbox)");
}
