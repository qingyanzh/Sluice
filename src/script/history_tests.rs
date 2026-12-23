use super::*;
/// A script keeps its latest `HISTORY` runs, newest first, and they survive a reload while
/// its name stays (the scripts page's run history).
#[test]
fn scripts_keep_their_latest_runs_across_a_reload() {
    let script = ScriptConfig::parse("tick = type=cron, cronexp=\"* * * * *\", script-path=tick.js").unwrap();
    let cfg = crate::config::Config { scripts: vec![script.clone()], ..Default::default() };
    let host = ScriptHost::new(&cfg);
    for i in 0..25u64 {
        host.record(&ScriptRun {
            name: "tick".into(),
            kind: script.kind.clone(),
            time_ms: 1000 + i,
            ms: i,
            outcome: if i % 2 == 0 { "ok".into() } else { "error".into() },
            ..Default::default()
        });
    }
    let status = host.status();
    let runs = status["scripts"][0]["history"].as_array().unwrap();
    assert_eq!(runs.len(), HISTORY);
    assert_eq!(runs[0]["time_ms"], 1024, "newest first");
    assert_eq!(runs[HISTORY - 1]["time_ms"], 1005, "the oldest kept");
    assert_eq!(status["scripts"][0]["last"]["time_ms"], 1024);
    let reloaded = ScriptHost::new(&cfg);
    reloaded.inherit_overrides(&host);
    assert_eq!(reloaded.status()["scripts"][0]["history"].as_array().unwrap().len(), HISTORY);
    let renamed = ScriptHost::new(&crate::config::Config {
        scripts: vec![ScriptConfig::parse("other = type=cron, cronexp=\"* * * * *\", script-path=tick.js").unwrap()],
        ..Default::default()
    });
    renamed.inherit_overrides(&host);
    assert!(renamed.status()["scripts"][0]["history"].as_array().unwrap().is_empty());
}

/// A script that logs without end leaves a bounded record.
#[tokio::test]
async fn a_record_keeps_a_bounded_console() {
    let mut script = ScriptConfig::parse("loud = type=dns, script-path=loud.js").unwrap();
    script.source = Some("for (let i = 0; i < 300; i++) console.log(i); console.error('x'.repeat(5000)); $done();".into());
    let cfg = crate::config::Config { scripts: vec![script.clone()], ..Default::default() };
    let host = ScriptHost::new(&cfg);
    host.execute(&script, json!({"$domain": "a.example"})).await;
    let run = &host.runs("loud").unwrap()[0];
    assert_eq!((run["console"].as_array().unwrap().len(), run["console_dropped"].as_u64()), (CONSOLE_LINES, Some(101)));
    assert_eq!(run["trigger"], "a.example");
    assert!(host.runs("missing").is_none());
}
