//! K2 contract, using an in-memory HTTP connection.
use super::*;

#[tokio::test]
async fn k2_privacy_api_reports_no_observations_instead_of_guessing_from_direct_config() {
    let cfg = crate::config::Config::parse("[General]\ndns-server=127.0.0.1:9\n[Rule]\nFINAL,DIRECT\n").unwrap();
    let core = Reloader::start(crate::router::Router::new(&cfg).unwrap(), &cfg, "/tmp/k2-unused.conf");
    let (mut client, server) = tokio::io::duplex(65536);
    let serving = tokio::spawn(handle_stream(server, core, Arc::new("token".into()), 6170));
    client.write_all(b"GET /v1/dns/privacy HTTP/1.1\r\nHost: localhost:6170\r\nAuthorization: Bearer token\r\n\r\n").await.unwrap();
    let mut response = String::new();
    client.read_to_string(&mut response).await.unwrap();
    serving.await.unwrap().unwrap();
    assert!(response.starts_with("HTTP/1.1 200"), "{response}");
    let body: serde_json::Value = serde_json::from_str(response.split_once("\r\n\r\n").unwrap().1).unwrap();
    assert_eq!(body["verdict"], "proxied");
    assert_eq!(body["facts"]["observed"], false);
    assert_eq!(body["facts"]["local_queries"], 0);
    assert_eq!(body["local_causes"], serde_json::json!([]));
}

#[tokio::test]
async fn k2_privacy_api_requires_the_control_token() {
    let cfg = crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap();
    let core = Reloader::start(crate::router::Router::new(&cfg).unwrap(), &cfg, "/tmp/k2-auth-unused.conf");
    let (mut client, server) = tokio::io::duplex(4096);
    let serving = tokio::spawn(handle_stream(server, core, Arc::new("token".into()), 6170));
    client.write_all(b"GET /v1/dns/privacy HTTP/1.1\r\nHost: localhost:6170\r\n\r\n").await.unwrap();
    let mut response = String::new();
    client.read_to_string(&mut response).await.unwrap();
    serving.await.unwrap().unwrap();
    assert!(response.starts_with("HTTP/1.1 401"), "{response}");
    assert!(!response.contains("local_causes"));
}
