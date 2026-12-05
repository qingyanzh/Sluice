use super::*;

async fn request(body: &str, auth: bool) -> (String, serde_json::Value) {
    let cfg = crate::config::Config::parse("[Rule]\nFINAL,REJECT\n").unwrap();
    let core = Reloader::start(
        crate::router::Router::new(&cfg).unwrap(),
        &cfg,
        "/tmp/k3-unused.conf",
    );
    let (mut client, server) = tokio::io::duplex(65536);
    let serving = tokio::spawn(crate::netstate::with_network_down(handle_stream(
        server,
        core,
        Arc::new("token".into()),
        6170,
    )));
    let auth = if auth {
        "Authorization: Bearer token\r\n"
    } else {
        ""
    };
    client.write_all(format!("POST /v1/services/check HTTP/1.1\r\nHost: localhost:6170\r\n{auth}Content-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
    let mut response = String::new();
    client.read_to_string(&mut response).await.unwrap();
    serving.await.unwrap().unwrap();
    let (headers, body) = response.split_once("\r\n\r\n").unwrap();
    (
        headers.lines().next().unwrap().into(),
        serde_json::from_str(body).unwrap(),
    )
}

#[tokio::test]
async fn k3_api_validates_batch_before_any_probe() {
    for body in [
        r#"{"services":[]}"#,
        r#"{"services":[{"target":"http://127.0.0.1/"}]}"#,
        r#"{"services":[{"target":"https://user:pass@127.0.0.1/"}]}"#,
    ] {
        let (status, _) = request(body, true).await;
        assert!(status.contains("400"), "{status}");
    }
}

#[tokio::test]
async fn k3_api_requires_authentication() {
    assert!(request(r#"{"services":[{"target":"127.0.0.1"}]}"#, false)
        .await
        .0
        .contains("401"));
}

#[tokio::test]
async fn k3_api_offline_batch_and_temporary_host_return_structured_skips() {
    for body in [
        r#"{"services":[{"name":"custom","target":"127.0.0.1"},"Gemini"]}"#,
        r#"{"target":"127.0.0.1"}"#,
    ] {
        let (status, value) = request(body, true).await;
        assert!(status.contains("200"), "{status}: {value}");
        for result in value["results"].as_array().unwrap() {
            assert_eq!(result["skipped"], "network_not_ready");
            assert!(result["checked_at"].is_null());
            assert!(result["evidence"]["failure_code"].is_null());
            assert!(result["route"].is_null());
        }
    }
}
