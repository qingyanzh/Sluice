use super::*;
fn config(source: &str) -> (crate::config::Config, ScriptConfig) {
    let mut script = ScriptConfig::parse("test = type=http-request, script-path=test.js, pattern=^https://, timeout=0.15, debug=true").unwrap();
    script.source = Some(source.into());
    let cfg = crate::config::Config { scripts: vec![script.clone()], ..Default::default() };
    (cfg, script)
}
#[tokio::test]
async fn script_done_values_first_call_and_failures() {
    for (source, expected, error) in [
        ("$done();", json!({}), false),
        ("$done({});", json!({}), false),
        ("$done({url:'https://example.org',headers:{X:'a'},body:'b'});", json!({"url":"https://example.org","headers":{"X":"a"},"body":"b"}), false),
        ("$done({response:{status:201,body:'yes'}});", json!({"response":{"status":201,"body":"yes"}}), false),
        ("$done({abort:true});", json!({"abort":true}), false),
        ("$done({matched:true});$done({matched:false});", json!({"matched":true}), false),
        ("throw Error('no');", json!({}), true),
        ("Promise.reject(Error('no'));$done({bad:true});", json!({}), true),
        ("Promise.resolve().then(()=>{$done({bad:true});throw Error('no');});", json!({}), true),
        ("Promise.reject(Error('handled')).catch(()=>{});$done({ok:true});", json!({"ok":true}), false),
        ("$done({body:'changed'}); throw Error('no');", json!({}), true),
        ("while(true) {}", json!({}), true),
        ("let x=1;", json!({}), true),
    ] {
        let (cfg, s) = config(source);
        let host = ScriptHost::new(&cfg);
        let out = host.execute(&s, json!({})).await;
        assert_eq!(out.value, expected, "{source}: {:?}", out.run.error);
        assert_eq!(out.run.error.is_some(), error, "{source}");
    }
}
#[tokio::test]
async fn script_realms_timers_binary_helpers_and_storage_are_isolated() {
    let (cfg,mut s)=config("globalThis.count=(globalThis.count||0)+1; $persistentStore.write('yes','key'); setTimeout(()=>Promise.resolve().then(()=>$done({count,stored:$persistentStore.read('key'),body:new TextEncoder().encode('中文'),base:atob(btoa('hello'))})),2);");
    let host = ScriptHost::new(&cfg);
    for _ in 0..3 {
        let out = host.execute(&s, json!({})).await;
        assert!(out.run.error.is_none(), "{:?}", out.run);
        assert_eq!(out.value, json!({"count":1,"stored":"yes","body":[228,184,173,230,150,135],"base":"hello"}));
    }
    s.path = "other.js".into();
    s.source = Some("$done({stored:$persistentStore.read('key')});".into());
    assert_eq!(host.execute(&s, json!({})).await.value, json!({"stored":null}));
}
#[tokio::test]
async fn script_memory_bomb_and_timeout_do_not_poison_worker() {
    let (cfg, mut s) = config("const a=[]; while(true) a.push(new Array(100000).fill('x'));");
    let host = ScriptHost::new(&cfg);
    for _ in 0..4 {
        assert!(host.execute(&s, json!({})).await.run.error.is_some());
    }
    s.source = Some("$done({ok:true});".into());
    for _ in 0..4 {
        assert_eq!(host.execute(&s, json!({})).await.value, json!({"ok":true}));
    }
}
/// Promise jobs that queue each other without end are drained in one call: only the interrupt
/// handler can end it, at the script's own limit, and the worker runs the next script.
#[tokio::test]
async fn script_jobs_that_never_end_stop_at_the_limit() {
    for source in [
        "const f=()=>Promise.resolve().then(f);f();",
        "(async()=>{for(;;) await 0;})();",
        "const t={then(done){done(t);}};Promise.resolve(t);",
        "const f=()=>{Promise.resolve().then(f);throw Error('no');};Promise.resolve().then(f);",
    ] {
        let (cfg, mut s) = config(source);
        let host = ScriptHost::new(&cfg);
        let started = Instant::now();
        let out = tokio::time::timeout(Duration::from_secs(10), host.execute(&s, json!({}))).await.unwrap_or_else(|_| panic!("never ended: {source}"));
        assert!(out.run.error.is_some(), "{source}");
        assert!(started.elapsed() < Duration::from_secs(3), "{source}: {:?}", started.elapsed());
        s.source = Some("$done({ok:true});".into());
        assert_eq!(host.execute(&s, json!({})).await.value, json!({"ok":true}), "after {source}");
    }
}
#[test]
fn script_config_defaults_and_strict_errors() {
    let s = ScriptConfig::parse("a = type=http-response, script-path=a.js, pattern=^https://, argument=\"a=b,c=d\"").unwrap();
    assert!(s.enabled);
    assert_eq!(s.max_size, 1024 * 1024);
    assert_eq!(s.timeout, 5.0);
    assert_eq!(s.argument, "a=b,c=d");
    for options in [
        "type=generic,script-path=a.js",
        "type=dns,script-path=a.js,unknown=true",
        "type=dns,script-path=a.js,engine=webview",
        "type=dns,script-path=a.js,max-size=16777217",
        "type=dns,script-path=a.js,timeout=NaN",
        "type=http-request,script-path=a.js",
        "type=dns,script-path=a.js,enabled=yes",
        "type=dns,script-path=a.js,timeout=1,timeout=2",
    ] {
        assert!(ScriptConfig::parse(&format!("a={options}")).is_err(), "{options}");
    }
}
#[test]
fn script_store_persists_scopes_deletes_and_limits() {
    let path = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-script-store-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&path).unwrap();
    let file = path.join("store.json");
    let uid = unsafe { libc::geteuid() };
    let store = store::Store::open(Some(file.clone()), uid);
    store.write("a", "key", Some("value".into())).unwrap();
    store.flush().unwrap();
    drop(store);
    let store = store::Store::open(Some(file), uid);
    assert_eq!(store.read("a", "key").as_deref(), Some("value"));
    assert_eq!(store.read("b", "key"), None);
    assert!(store.write("a", "large", Some("x".repeat(1024 * 1024 + 1))).is_err());
    store.write("a", "key", None).unwrap();
    assert_eq!(store.read("a", "key"), None);
    for n in 0..15 {
        store.write("limit", &n.to_string(), Some("x".repeat(1024 * 1024))).unwrap();
    }
    assert!(store.write("limit", "16", Some("x".repeat(1024 * 1024))).is_err());
    store.write("limit", "0", Some("small".into())).unwrap();
}
#[test]
fn script_http_refuses_local_targets_including_mapped_addresses() {
    for ip in ["127.0.0.1", "169.254.1.1", "::1", "fe80::1", "::ffff:127.0.0.1", "0.0.0.0"] {
        assert!(!http_client::allowed_ip(ip.parse().unwrap()), "{ip}");
    }
    for ip in ["192.168.1.2", "1.1.1.1", "2606:4700:4700::1111"] {
        assert!(http_client::allowed_ip(ip.parse().unwrap()));
    }
}
