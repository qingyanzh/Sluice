use super::trial::{check, Request};
use super::*;

fn request(options: &str, source: &str, sample: Value) -> Request {
    serde_json::from_value(json!({"script": format!("try = {options}"), "source": source, "sample": sample})).unwrap()
}
async fn trial(options: &str, source: &str, sample: Value) -> Value {
    let host = ScriptHost::new(&crate::config::Config::default());
    host.trial(&request(options, source, sample), std::path::Path::new("/tmp")).await.unwrap()
}
fn body(message: &Value) -> String {
    use base64::Engine;
    String::from_utf8(base64::engine::general_purpose::STANDARD.decode(message["body"].as_str().unwrap()).unwrap()).unwrap()
}
const REQUEST: &str = "type=http-request,script-path=try.js,pattern=^https://example,requires-body=true";

/// The result is what traffic would get: the same checks decide it (`mitm::scripts`).
#[tokio::test]
async fn a_request_script_shows_the_request_it_leaves() {
    let sample = json!({"url": "https://example.com/a", "method": "post", "headers": [["X-Old", "1"], ["Content-Length", "5"]], "body": "aGVsbG8="});
    let out = trial(REQUEST, "console.warn('got', $request.method); $done({url: $request.url + '?b', body: $request.body + '!'});", sample.clone()).await;
    assert_eq!((out["effect"].as_str(), out["matches"].as_bool()), (Some("message"), Some(true)), "{out}");
    assert_eq!(out["after"]["url"], "https://example.com/a?b");
    assert_eq!((body(&out["before"]), body(&out["after"])), ("hello".into(), "hello!".into()));
    assert_eq!(out["after"]["headers"], json!([["x-old", "1"]]), "a changed body drops its old length");
    assert_eq!(out["run"]["console"], json!([{"level": "warn", "text": "got POST"}]));
    assert_eq!(out["run"]["trigger"], "https://example.com/a");

    let mock = trial(REQUEST, "$done({response: {status: 404, body: 'none'}});", sample.clone()).await;
    assert_eq!((mock["effect"].as_str(), mock["after"]["status"].as_u64()), (Some("mock"), Some(404)));
    assert_eq!(trial(REQUEST, "$done({abort: true});", sample.clone()).await["effect"], "abort");

    let refused = trial(REQUEST, "$done({url: 'file:///etc/passwd'});", sample.clone()).await;
    assert_eq!((refused["effect"].as_str(), refused["run"]["outcome"].as_str()), (Some("failed"), Some("error")), "{refused}");
    let large = trial(&format!("{REQUEST},max-size=2"), "$done({});", sample).await;
    assert_eq!((large["effect"].as_str(), large["run"]["outcome"].as_str()), (Some("failed"), Some("skipped")), "{large}");
}

#[tokio::test]
async fn each_kind_of_script_is_given_its_sample() {
    let response = json!({"url": "https://example.com/", "status": 201, "response_headers": [["X-A", "1"]], "response_body": "aGk="});
    let out = trial(
        "type=http-response,script-path=try.js,pattern=.",
        "$done({status: 500, body: 'ignored', headers: {seen: String($response.body) + $response.status}});",
        response.clone(),
    )
    .await;
    assert_eq!(out["after"]["status"], 500);
    assert_eq!(out["after"]["headers"], json!([["seen", "undefined201"]]), "no body without requires-body");
    assert_eq!(body(&out["after"]), "hi");
    let rule = trial(
        "type=rule,script-path=try.js",
        "$done({matched: $request.hostname === 'a.example' && $request.destPort === 8443});",
        json!({"host": "a.example", "port": 8443}),
    )
    .await;
    assert_eq!((rule["effect"].as_str(), rule["run"]["trigger"].as_str()), (Some("matched"), Some("a.example:8443")));
    let dns = trial("type=dns,script-path=try.js", "$done({address: $domain === 'a.example' ? '192.0.2.1' : 'x'});", json!({"host": "a.example"})).await;
    assert_eq!(dns["effect"], "addresses");
    let wrong = trial("type=dns,script-path=try.js", "$done({address: 'x'});", json!({"host": "a.example"})).await;
    assert_eq!((wrong["effect"].as_str(), wrong["run"]["outcome"].as_str()), (Some("failed"), Some("error")));
    let event =
        trial("type=event,event-name=network-changed,script-path=try.js", "$done({got: [$event.name, $event.data.ssid]});", json!({"data": {"ssid": "home"}}))
            .await;
    assert_eq!(event["value"]["got"], json!(["network-changed", "home"]));
}

/// Nothing outlives a trial, and the script cannot tell: it reads back what it wrote.
#[tokio::test]
async fn a_trial_leaves_no_trace() {
    let line = "job = type=cron,script-path=/tmp/sluice-trial-fixture.js,cronexp=\"0 0 * * *\"";
    let mut cfg = crate::config::Config::parse(&format!("[Script]\n{line}\n[Proxy Group]\nG = select, DIRECT, REJECT\n[Rule]\nFINAL,G\n")).unwrap();
    cfg.scripts[0].source = Some("$persistentStore.write('real','k');$done();".into());
    let router = Arc::new(Router::new(&cfg).unwrap());
    router.scripts.bind(&router);
    let host = &router.scripts;
    assert!(host.execute(&host.scripts[0], json!({})).await.run.error.is_none());
    let source = "const before = $persistentStore.read('k'); $persistentStore.write('tried','k'); $notification.post('trial-title','','');\
        const picked = $sluice.select('G','REJECT'), wrong = $sluice.select('G','nothing'); $sluice.setMode('direct');\
        $httpClient.get('https://example.com/x', (error) => $done({before, after: $persistentStore.read('k'), picked, wrong, error}));";
    let request: Request = serde_json::from_value(json!({"script": line, "source": source})).unwrap();
    let out = host.trial(&request, std::path::Path::new("/")).await.unwrap();
    assert_eq!(
        out["value"],
        json!({"before": "real", "after": "tried", "picked": true, "wrong": false, "error": "network access is off in this trial run"}),
        "{out}"
    );
    assert_eq!(out["writes"], json!([{"key": "k", "value": "tried"}]));
    assert_eq!(out["requests"], json!([{"method": "GET", "url": "https://example.com/x", "sent": false, "error": "network access is off in this trial run"}]));
    assert_eq!(out["changes"].as_array().unwrap().len(), 2);
    assert_eq!(out["notifications"][0]["title"], "trial-title");
    let check: Request = serde_json::from_value(json!({"script": line, "source": "$done({k: $persistentStore.read('k')});"})).unwrap();
    assert_eq!(host.trial(&check, std::path::Path::new("/")).await.unwrap()["value"]["k"], "real");
    assert_eq!(router.groups().iter().find(|g| g.name == "G").unwrap().selected, "DIRECT");
    assert_eq!(router.mode().name(), "rule");
    assert!(!events::notifications().as_array().unwrap().iter().any(|n| n["title"] == "trial-title"));
    assert_eq!(host.runs("job").unwrap().as_array().unwrap().len(), 1, "only the real run is on record");
}

/// With the network allowed, a request the kernel refuses did not go out.
#[tokio::test]
async fn a_refused_request_is_not_called_sent() {
    let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap()).unwrap());
    router.scripts.bind(&router);
    let request: Request = serde_json::from_value(json!({
        "script": "job = type=dns,script-path=try.js",
        "source": "$httpClient.get('http://127.0.0.1:9/x', (error) => $done({address: '192.0.2.1'}));",
        "sample": {"host": "a.example"}, "network": true,
    }))
    .unwrap();
    let out = router.scripts.trial(&request, std::path::Path::new("/")).await.unwrap();
    assert_eq!(
        out["requests"],
        json!([{"method": "GET", "url": "http://127.0.0.1:9/x", "sent": false, "error": "script target is loopback, link-local or reserved"}]),
        "{out}"
    );
}

#[tokio::test]
async fn a_trial_keeps_the_scripts_own_limit() {
    let started = Instant::now();
    let out = trial("type=dns,script-path=try.js,timeout=0.1", "\n\nwhile (true) {}", json!({})).await;
    assert_eq!(out["run"]["error"], "script timed out");
    assert!(started.elapsed() < Duration::from_secs(3));
}

/// Errors point at the line of the source as written.
#[tokio::test]
async fn errors_name_their_line() {
    for (source, message, line) in [
        ("const a = 1;\nconst b = ;\n", "SyntaxError", 2),
        ("const a = 1;\n\nmissing();\n", "ReferenceError: missing is not defined", 3),
        ("function f() {\n  throw new TypeError('no');\n}\nf();\n", "TypeError: no", 2),
        ("setTimeout(() => {\n  missing();\n}, 1);\n", "ReferenceError", 2),
        ("(async () => {\n  await 0;\n  missing();\n})();\n", "unhandled promise rejection: ReferenceError", 3),
    ] {
        let run = &trial("type=dns,script-path=try.js,timeout=1", source, json!({})).await["run"];
        assert!(run["error"].as_str().is_some_and(|e| e.contains(message)), "{source}: {run}");
        assert_eq!(run["line"], line, "{source}: {run}");
    }
    let text = &trial("type=dns,script-path=try.js", "throw 'plain words';", json!({})).await["run"];
    assert_eq!(text["error"], "plain words");
}

#[test]
fn a_check_names_the_option_and_the_line() {
    let of = |line: &str, source: &str| check(&serde_json::from_value(json!({"script": line, "source": source})).unwrap());
    let good = of("a = type=cron,script-path=a.js,cronexp=\"0 0 * * *\"", "await 0;\n$done();");
    assert!(good.error.is_none() && good.syntax.is_none() && good.next_ms.is_some());
    for (options, option) in [
        ("type=http-request,script-path=a.js,pattern=(", "pattern"),
        ("type=http-request,script-path=a.js", "pattern"),
        ("type=cron,script-path=a.js,cronexp=never", "cronexp"),
        ("type=event,script-path=a.js", "event-name"),
        ("type=dns,script-path=a.js,timeout=0", "timeout"),
        ("type=dns,script-path=a.js,max-size=big", "max-size"),
        ("type=dns", "script-path"),
        ("type=generic,script-path=a.js", "type"),
    ] {
        assert_eq!(of(&format!("a = {options}"), "").option.as_deref(), Some(option), "{options}");
    }
    let broken = of("a = type=dns,script-path=a.js", "let a;\nlet b = (;\n").syntax.unwrap();
    assert_eq!(broken.line, Some(2), "{}", broken.error);
}
