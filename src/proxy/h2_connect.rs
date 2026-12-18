//! RFC 9113 CONNECT: the request URI contains only the destination authority.
use crate::util::{BoxStream, Target};
use anyhow::Result;
use base64::Engine;
use bytes::Bytes;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

pub async fn connect(
    wire: BoxStream,
    target: &Target,
    auth: Option<(&str, &str)>,
) -> Result<BoxStream> {
    tunnel(wire, &target.to_string(), auth, None).await
}

pub async fn tunnel(
    wire: BoxStream,
    authority: &str,
    auth: Option<(&str, &str)>,
    user_agent: Option<&str>,
) -> Result<BoxStream> {
    let mut request = http::Request::builder().method("CONNECT").uri(authority);
    if let Some(agent) = user_agent {
        request = request.header("user-agent", agent);
    }
    if let Some((user, pass)) = auth {
        request = request.header(
            "proxy-authorization",
            format!(
                "Basic {}",
                base64::engine::general_purpose::STANDARD.encode(format!("{user}:{pass}"))
            ),
        );
    }
    request_tunnel(wire, request.body(())?).await
}

pub async fn request_tunnel(wire: BoxStream, request: http::Request<()>) -> Result<BoxStream> {
    let (client, connection) = h2::client::handshake(wire).await?;
    let mut tasks = tokio::task::JoinSet::new();
    let driver = tasks.spawn(async move {
        let _ = connection.await;
    });
    let result = async {
        let (response, send) = client.ready().await?.send_request(request, false)?;
        let response = response.await?;
        if !response.status().is_success() {
            return Err(crate::connection_failure::Failure::http_status(response.status().as_u16()).error(format!("HTTP/2 CONNECT rejected (status {})", response.status())));
        }
        Ok((send, response.into_body()))
    }
    .await;
    let (mut send, mut recv) = match result {
        Ok(pair) => pair,
        Err(e) => {
            driver.abort();
            return Err(e);
        }
    };
    let (app, bridge) = tokio::io::duplex(64 * 1024);
    let (mut input, mut output) = tokio::io::split(bridge);
    tasks.spawn(async move {
        let upload = async {
            let mut buf = [0u8; 16384];
            loop {
                let count = input.read(&mut buf).await?;
                if count == 0 {
                    send.send_data(Bytes::new(), true)?;
                    break;
                }
                let mut data = Bytes::copy_from_slice(&buf[..count]);
                while !data.is_empty() {
                    send.reserve_capacity(data.len());
                    let capacity = std::future::poll_fn(|cx| send.poll_capacity(cx))
                        .await
                        .ok_or_else(|| anyhow::anyhow!("HTTP/2 stream closed"))??;
                    if capacity > 0 {
                        let chunk = data.split_to(capacity.min(data.len()));
                        send.send_data(chunk, false)?;
                    }
                }
            }
            Ok::<_, anyhow::Error>(())
        };
        let download = async {
            while let Some(data) = recv.data().await {
                let data = data?;
                output.write_all(&data).await?;
                recv.flow_control().release_capacity(data.len())?;
            }
            output.shutdown().await?;
            Ok::<_, anyhow::Error>(())
        };
        // Preserve half closes, but cancel both directions on protocol/I/O failure.
        if tokio::try_join!(upload, download).is_err() {
            driver.abort();
        }
        // On success the last DATA/END_STREAM is only queued. Once these
        // stream handles drop, h2 drives the remaining frames and closes itself.
        // The returned stream still owns the driver for explicit cancellation.
    });
    Ok(crate::util::keep_stream(Box::new(app), tasks))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn graceful_completion_drains_queued_upload_after_response_eof() {
        use std::{pin::Pin, sync::{Arc, atomic::{AtomicBool, Ordering}}, task::{Context, Poll}};
        use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
        struct Gate {
            wire: tokio::io::DuplexStream,
            blocked: Arc<AtomicBool>,
            wake: Arc<parking_lot::Mutex<Option<std::task::Waker>>>,
        }
        impl AsyncRead for Gate {
            fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<std::io::Result<()>> {
                Pin::new(&mut self.wire).poll_read(cx, buf)
            }
        }
        impl AsyncWrite for Gate {
            fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<std::io::Result<usize>> {
                *self.wake.lock() = Some(cx.waker().clone());
                if self.blocked.load(Ordering::SeqCst) { return Poll::Pending; }
                Pin::new(&mut self.wire).poll_write(cx, buf)
            }
            fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> { Pin::new(&mut self.wire).poll_flush(cx) }
            fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> { Pin::new(&mut self.wire).poll_shutdown(cx) }
        }
        let blocked = Arc::new(AtomicBool::new(false));
        let wake = Arc::new(parking_lot::Mutex::new(None));
        let (wire, peer) = tokio::io::duplex(1024);
        let server = tokio::spawn(async move {
            let mut connection = h2::server::handshake(peer).await.unwrap();
            let (request, mut response) = connection.accept().await.unwrap().unwrap();
            response.send_response(http::Response::new(()), true).unwrap();
            let driver = tokio::spawn(async move { while connection.accept().await.is_some() {} });
            let mut body = request.into_body();
            let mut data = Vec::new();
            while let Some(chunk) = body.data().await {
                let chunk = chunk.unwrap();
                data.extend_from_slice(&chunk);
                body.flow_control().release_capacity(chunk.len()).unwrap();
            }
            assert_eq!(data, vec![42; 32000]);
            driver.abort();
        });
        let gate = Gate { wire, blocked: blocked.clone(), wake: wake.clone() };
        let mut app = connect(Box::new(gate), &Target::new("example.test", 443), None).await.unwrap();
        // Observe the response half close before blocking all transport writes.
        assert_eq!(app.read(&mut [0]).await.unwrap(), 0);
        blocked.store(true, Ordering::SeqCst);
        app.write_all(&vec![42; 32000]).await.unwrap();
        app.shutdown().await.unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(30)).await;
        assert!(!server.is_finished(), "the blocked upload has not drained yet");
        blocked.store(false, Ordering::SeqCst);
        if let Some(waker) = wake.lock().take() { waker.wake(); }
        tokio::time::timeout(std::time::Duration::from_secs(1), server).await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn canceled_handshakes_and_dropped_tunnels_release_silent_peers() {
        for answer in [false, true] {
            let (wire, peer) = tokio::io::duplex(8192);
            let (closed, released) = tokio::sync::oneshot::channel::<()>();
            let wire = crate::util::keep_stream(Box::new(wire), closed);
            let (ready, waiting) = tokio::sync::oneshot::channel();
            let server = tokio::spawn(async move {
                let mut connection = h2::server::handshake(peer).await.unwrap();
                let (request, mut response) = connection.accept().await.unwrap().unwrap();
                let _send = answer.then(|| response.send_response(http::Response::new(()), false).unwrap());
                ready.send(()).unwrap();
                let _request = request;
                let _response = response;
                while connection.accept().await.is_some() {}
            });
            let connection = tokio::spawn(async move { connect(wire, &Target::new("example.test", 443), None).await });
            waiting.await.unwrap();
            if answer {
                drop(connection.await.unwrap().unwrap());
            } else {
                connection.abort();
                let _ = connection.await;
            }
            tokio::time::timeout(std::time::Duration::from_secs(1), released).await
                .expect("the HTTP/2 driver must not outlive its caller or tunnel").unwrap_err();
            server.abort();
        }
    }

    #[tokio::test]
    async fn authority_authentication_flow_control_and_half_close() {
        let (wire, server) = tokio::io::duplex(8192);
        let server = tokio::spawn(async move {
            let mut connection = h2::server::handshake(server).await.unwrap();
            let (request, mut response) = connection.accept().await.unwrap().unwrap();
            assert_eq!(request.method(), "CONNECT");
            assert_eq!(
                request.uri().authority().unwrap().as_str(),
                "[2001:db8::1]:443"
            );
            assert!(request.uri().scheme().is_none());
            assert!(request.uri().path_and_query().is_none());
            assert_eq!(
                request.headers()["proxy-authorization"],
                "Basic dXNlcjpwYXNz"
            );
            let mut send = response
                .send_response(http::Response::new(()), false)
                .unwrap();
            let driver = tokio::spawn(async move { while connection.accept().await.is_some() {} });
            let mut receive = request.into_body();
            let mut data = Vec::new();
            while let Some(chunk) = receive.data().await {
                let chunk = chunk.unwrap();
                data.extend_from_slice(&chunk);
                receive
                    .flow_control()
                    .release_capacity(chunk.len())
                    .unwrap();
            }
            assert_eq!(data, vec![42; 200_000]);
            send.send_data(Bytes::from_static(b"complete"), true)
                .unwrap();
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
            driver.abort();
        });
        let mut connection = connect(
            Box::new(wire),
            &Target::new("2001:db8::1", 443),
            Some(("user", "pass")),
        )
        .await
        .unwrap();
        connection.write_all(&vec![42; 200_000]).await.unwrap();
        connection.shutdown().await.unwrap();
        let mut reply = Vec::new();
        tokio::time::timeout(
            std::time::Duration::from_secs(3),
            connection.read_to_end(&mut reply),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(reply, b"complete");
        server.await.unwrap();
    }
    #[tokio::test]
    async fn non_success_response_never_opens_a_tunnel() {
        let (wire, server) = tokio::io::duplex(8192);
        let task = tokio::spawn(async move {
            let mut connection = h2::server::handshake(server).await.unwrap();
            let (_, mut response) = connection.accept().await.unwrap().unwrap();
            response
                .send_response(
                    http::Response::builder().status(407).body(()).unwrap(),
                    true,
                )
                .unwrap();
            let _ = connection.accept().await;
        });
        assert!(
            connect(Box::new(wire), &Target::new("example.com", 443), None)
                .await
                .err()
                .unwrap()
                .to_string()
                .contains("407")
        );
        task.abort();
    }
}
