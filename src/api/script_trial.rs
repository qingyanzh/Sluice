//! `POST /v1/scripts/trial`: the request's body, and a run that ends with the connection.

use super::*;
use crate::script::trial::{Request, MAX_REQUEST};

pub(super) async fn answer<S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin>(
    mut sock: S,
    head: &str,
    received: &[u8],
    router: &crate::router::Router,
    reloader: &Reloader,
) -> Result<()> {
    let body = match read_body(&mut sock, head, received).await {
        Ok(body) => body,
        Err((status, error)) => return respond(&mut sock, status, &refusal(error)).await,
    };
    let request: Request = match serde_json::from_slice(&body) {
        Ok(request) => request,
        Err(e) => return respond(&mut sock, "400 Bad Request", &refusal(&e.to_string())).await,
    };
    let path = reloader.path();
    let mut byte = [0u8; 1];
    let result = tokio::select! {
        result = router.scripts.trial(&request, crate::reload::config_dir(&path)) => result,
        // The client went away (the editor's stop button closes the connection): dropping the
        // run cancels it, so it does not hold a worker until its time limit.
        _ = sock.read(&mut byte) => return Ok(()),
    };
    match result {
        Ok(value) => respond(&mut sock, "200 OK", &value.to_string()).await,
        Err(e) => respond(&mut sock, "400 Bad Request", &refusal(&format!("{e:#}"))).await,
    }
}

fn refusal(error: &str) -> String {
    serde_json::json!({ "error": error }).to_string()
}

async fn read_body<S: tokio::io::AsyncRead + Unpin>(sock: &mut S, head: &str, received: &[u8]) -> Result<Vec<u8>, (&'static str, &'static str)> {
    let bad = |error| ("400 Bad Request", error);
    let fields: Vec<_> = head.lines().filter_map(|line| line.split_once(':')).collect();
    let mut lengths = fields.iter().filter(|(name, _)| name.eq_ignore_ascii_case("content-length")).map(|(_, value)| value.trim().parse::<usize>());
    let chunked = fields.iter().any(|(name, _)| name.eq_ignore_ascii_case("transfer-encoding"));
    let (Some(Ok(length)), None, false) = (lengths.next(), lengths.next(), chunked) else {
        return Err(bad("one Content-Length is required; Transfer-Encoding is unsupported"));
    };
    if length > MAX_REQUEST {
        return Err(("413 Payload Too Large", "a trial's source and sample exceed 8 MB"));
    }
    if received.len() > length {
        return Err(bad("body is longer than its Content-Length"));
    }
    let mut body = vec![0; length];
    body[..received.len()].copy_from_slice(received);
    let rest = tokio::time::timeout(std::time::Duration::from_secs(10), sock.read_exact(&mut body[received.len()..])).await;
    match rest {
        Ok(Ok(_)) => Ok(body),
        _ => Err(bad("incomplete body")),
    }
}
