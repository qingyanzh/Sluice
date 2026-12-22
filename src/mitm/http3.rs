//! HTTP/3 MITM over an addressed datagram pipe. TLS authentication and request
//! routing/rewriting share the TCP MITM engine; upstream HTTP/1.1 or HTTP/2 is
//! negotiated independently of the client's HTTP/3 transport.
use super::*;
use bytes::Buf;
use std::{net::SocketAddr, task::Poll};
use tokio::sync::mpsc;

struct RequestBody(mpsc::Receiver<hyper::body::Frame<Bytes>>);
impl hyper::body::Body for RequestBody {
    type Data = Bytes;
    type Error = hyper::Error;
    fn poll_frame(mut self: Pin<&mut Self>, cx: &mut TaskCx<'_>) -> Poll<Option<std::result::Result<hyper::body::Frame<Bytes>, hyper::Error>>> {
        self.0.poll_recv(cx).map(|frame| frame.map(Ok))
    }
}

/// One incoming QUIC flow from a matched MITM hostname. `peer` is the original
/// client's address; no host UDP socket or routing changes are needed.
pub async fn serve(pipe: crate::udp::UdpPipe, peer: SocketAddr, router: Arc<Router>, target: Target, base: ConnInfo) -> Result<()> {
    let mitm = router.mitm().ok_or_else(|| anyhow!("MITM is off"))?;
    let config = mitm.quic_server_config(&target.host_str())?;
    let socket = crate::quic_pipe::DatagramSocket::new(pipe, peer, peer.into());
    let endpoint = quinn::Endpoint::new_with_abstract_socket(quinn::EndpointConfig::default(), Some(config), socket, Arc::new(quinn::TokioRuntime))?;
    let incoming = tokio::time::timeout(std::time::Duration::from_secs(10), endpoint.accept()).await?.ok_or_else(|| anyhow!("MITM QUIC endpoint closed"))?;
    let connection = tokio::time::timeout(std::time::Duration::from_secs(10), incoming).await??;
    let session = Arc::new(Session::new(router, base, "https", target));
    let mut h3 = h3::server::Connection::<_, Bytes>::new(h3_quinn::Connection::new(connection)).await?;
    while let Some(resolver) = h3.accept().await? {
        let session = session.clone();
        tokio::spawn(async move {
            let result = async {
                let (request, stream) = resolver.resolve_request().await?;
                let (mut send, mut receive) = stream.split();
                let (tx, rx) = mpsc::channel(16);
                let request = request.map(|()| RequestBody(rx).boxed());
                let upload = async {
                    loop {
                        // URL rewrites, rules and Map Local may respond without
                        // reading a POST body. Closing that body is normal and
                        // must not cancel a response stalled by QUIC flow control.
                        let data = tokio::select! {
                            _ = tx.closed() => {
                                return Ok::<_, anyhow::Error>(());
                            },
                            data = receive.recv_data() => data?,
                        };
                        let Some(mut data) = data else { break };
                        // Limit individual frames as well as queue length.
                        while data.has_remaining() {
                            let size = data.remaining().min(16384);
                            if tx.send(hyper::body::Frame::data(data.copy_to_bytes(size))).await.is_err() {
                                return Ok(());
                            }
                        }
                    }
                    if let Some(trailers) = receive.recv_trailers().await? {
                        let _ = tx.send(hyper::body::Frame::trailers(trailers)).await;
                    }
                    drop(tx);
                    Ok::<_, anyhow::Error>(())
                };
                let download = async {
                    let response = match session.handle(request).await {
                        Ok(response) => response,
                        Err(error) => {
                            send.stop_stream(h3::error::Code::H3_REQUEST_CANCELLED);
                            return Err(error);
                        }
                    };
                    let (mut parts, mut body) = response.into_parts();
                    parts.version = Version::HTTP_3;
                    send.send_response(Response::from_parts(parts, ())).await?;
                    while let Some(frame) = body.frame().await {
                        let frame = frame?;
                        if let Some(data) = frame.data_ref() {
                            send.send_data(data.clone()).await?;
                        }
                        if let Some(trailers) = frame.trailers_ref() {
                            send.send_trailers(trailers.clone()).await?;
                        }
                    }
                    send.finish().await?;
                    Ok::<_, anyhow::Error>(())
                };
                tokio::try_join!(upload, download)?;
                Ok::<_, anyhow::Error>(())
            }
            .await;
            if let Err(error) = result {
                debug!("MITM HTTP/3 request: {error:#}");
            }
        });
    }
    Ok(())
}
