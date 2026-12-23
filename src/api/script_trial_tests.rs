use super::*;

fn core() -> Arc<Reloader> {
    let cfg = crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
    Reloader::start(crate::router::Router::new(&cfg).unwrap(), &cfg, "/tmp/sluice-script-trial-unused.conf")
}

async fn post(core: Arc<Reloader>, head: &str, body: &str) -> String {
    let (mut client, server) = tokio::io::duplex(64 * 1024);
    let serving = tokio::spawn(handle_stream(server, core, Arc::new("fixture-token".into()), 6170));
    client.write_all(format!("POST /v1/scripts/trial HTTP/1.1\r\nHost: localhost:6170\r\n{head}\r\n{body}").as_bytes()).await.unwrap();
    let mut response = String::new();
    client.read_to_string(&mut response).await.unwrap();
    serving.await.unwrap().unwrap();
    response
}

const AUTH: &str = "Authorization: Bearer fixture-token\r\n";

#[tokio::test]
async fn a_trial_runs_a_script_that_is_not_in_the_profile() {
    let core = core();
    // Longer than the first read, so the body arrives in parts.
    let source = format!("/*{}*/$done({{matched:true}});", "x".repeat(200_000));
    let body = serde_json::json!({"script": "new = type=rule,script-path=new.js", "source": source, "sample": {"host": "a.example"}}).to_string();
    let length = format!("Content-Length: {}\r\n", body.len());
    let answer = post(core.clone(), &format!("{AUTH}{length}"), &body).await;
    assert!(answer.starts_with("HTTP/1.1 200") && answer.contains("\"effect\":\"matched\""), "{answer}");
    assert!(post(core.clone(), "Content-Length: 2\r\n", "{}").await.starts_with("HTTP/1.1 401"));
    let wrong = serde_json::json!({"script": "new = type=rule", "source": ""}).to_string();
    let answer = post(core, &format!("{AUTH}Content-Length: {}\r\n", wrong.len()), &wrong).await;
    assert!(answer.starts_with("HTTP/1.1 400") && answer.contains("script-path is required"), "{answer}");
}

#[tokio::test]
async fn a_trials_body_is_bounded() {
    let core = core();
    let over = crate::script::trial::MAX_REQUEST + 1;
    assert!(post(core.clone(), &format!("{AUTH}Content-Length: {over}\r\n"), "").await.starts_with("HTTP/1.1 413"));
    assert!(post(core.clone(), AUTH, "").await.starts_with("HTTP/1.1 400"));
    assert!(post(core, &format!("{AUTH}Transfer-Encoding: chunked\r\nContent-Length: 2\r\n"), "{}").await.starts_with("HTTP/1.1 400"));
}

/// Closing the connection stops the run: the next trial does not wait for its time limit.
#[tokio::test]
async fn a_client_that_leaves_stops_its_trial() {
    let core = core();
    let body = serde_json::json!({"script": "new = type=rule,script-path=new.js,timeout=60", "source": "while(true){}"}).to_string();
    let (mut client, server) = tokio::io::duplex(64 * 1024);
    let serving = tokio::spawn(handle_stream(server, core.clone(), Arc::new("fixture-token".into()), 6170));
    let head = format!("POST /v1/scripts/trial HTTP/1.1\r\nHost: localhost:6170\r\n{AUTH}Content-Length: {}\r\n\r\n", body.len());
    client.write_all((head + &body).as_bytes()).await.unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    drop(client);
    tokio::time::timeout(std::time::Duration::from_secs(5), serving).await.expect("the run was cancelled").unwrap().unwrap();
    let next = serde_json::json!({"script": "new = type=rule,script-path=new.js", "source": "$done({matched:true});"}).to_string();
    let answer = tokio::time::timeout(std::time::Duration::from_secs(5), post(core, &format!("{AUTH}Content-Length: {}\r\n", next.len()), &next)).await;
    assert!(answer.expect("a worker is free").contains("matched"));
}
