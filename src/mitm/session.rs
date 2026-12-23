//! One client connection's HTTP requests: each is rewritten, scripted, routed on its own and
//! sent upstream, and its response takes the same way back.

mod answered;

use super::*;
use crate::breakpoint::{edited_headers, header_list, shared, Answer, Message, Phase, Place};
use crate::conns::HttpExchange;
use crate::map_local::MapLocal;
use crate::rewrite::Rejection;
use crate::websocket::{Deflate, Messages, Reader};

/// Largest body buffered for a `[Body Rewrite]`; a bigger one passes through unchanged.
const MAX_REWRITE_BODY: usize = 8 * 1024 * 1024;
const RESPONSE_HEADER_TIMEOUT: Duration = Duration::from_secs(30);

pub(super) enum Sender {
    H1(hyper::client::conn::http1::SendRequest<Body>),
    H2(hyper::client::conn::http2::SendRequest<Body>),
}

/// One client connection's state: where its requests default to, and reusable upstreams.
pub(super) struct Session {
    router: Arc<Router>,
    base: ConnInfo,
    scheme: &'static str,
    default: Target,
    pool: Mutex<HashMap<String, Vec<Sender>>>,
}

/// Where a request goes, read from its final URL.
struct Origin {
    uri: Uri,
    https: bool,
    target: Target,
}

impl Origin {
    fn of(url: &str) -> Result<Self> {
        let uri: Uri = url.parse().with_context(|| format!("bad URL {url:?}"))?;
        let https = uri.scheme_str() == Some("https");
        let host = uri.host().ok_or_else(|| anyhow!("no host in {url}"))?.trim_start_matches('[').trim_end_matches(']');
        let target = Target::new(host, uri.port_u16().unwrap_or(if https { 443 } else { 80 }));
        Ok(Origin { uri, https, target })
    }
}

/// One routed request, and what the request inspector keeps of it.
struct Flow {
    rewrites: Arc<Rewrites>,
    origin: Origin,
    ctx: ConnInfo,
    decision: crate::router::Decision,
    upgrade: bool,
    /// The request as a response script sees it.
    script_request: serde_json::Value,
    exchange: HttpExchange,
}

impl Flow {
    fn save(&self) {
        crate::conns::attach_http(self.decision.record, self.exchange.clone());
    }

    fn answered(&mut self, status: StatusCode, headers: &HeaderMap) {
        self.exchange.status = Some(status.as_u16());
        self.exchange.response_headers = crate::conns::header_pairs(headers);
        self.save();
    }

    fn fail(&mut self, error: String) {
        self.exchange.error = Some(error);
        self.save();
    }
}

/// Copies the start of `body` into `capture` as its frames are forwarded. Nothing is
/// buffered or delayed: the inspector sees what has passed so far.
fn observed<B>(body: B, capture: crate::conns::BodyCapture) -> Body
where
    B: hyper::body::Body<Data = Bytes, Error = hyper::Error> + Send + Sync + 'static,
{
    body.map_frame(move |frame| {
        if let Some(data) = frame.data_ref() {
            capture.push(data);
        }
        frame
    })
    .boxed()
}

/// Signal when Hyper has consumed the upload. A slow streaming upload must not
/// spend the response-header budget, and an early response need not wait for EOF.
struct UploadBody {
    inner: Body,
    complete: Option<oneshot::Sender<Instant>>,
}

impl UploadBody {
    fn finish(&mut self) {
        if let Some(complete) = self.complete.take() {
            let _ = complete.send(Instant::now());
        }
    }
}

impl hyper::body::Body for UploadBody {
    type Data = Bytes;
    type Error = hyper::Error;

    fn poll_frame(mut self: Pin<&mut Self>, cx: &mut TaskCx<'_>) -> Poll<Option<Result<hyper::body::Frame<Bytes>, hyper::Error>>> {
        let frame = Pin::new(&mut self.inner).poll_frame(cx);
        if matches!(frame, Poll::Ready(None) | Poll::Ready(Some(Err(_)))) || self.inner.is_end_stream() {
            self.finish();
        }
        frame
    }

    fn is_end_stream(&self) -> bool {
        self.inner.is_end_stream()
    }
    fn size_hint(&self) -> hyper::body::SizeHint {
        self.inner.size_hint()
    }
}

impl Drop for UploadBody {
    fn drop(&mut self) {
        self.finish();
    }
}

fn upload_body(body: Body) -> (Body, oneshot::Receiver<Instant>) {
    let (complete, receiver) = oneshot::channel();
    let mut upload = UploadBody { inner: body, complete: Some(complete) };
    if upload.inner.is_end_stream() {
        upload.finish();
    }
    (upload.boxed(), receiver)
}

async fn response_headers<T>(
    response: impl std::future::Future<Output = Result<T, hyper::Error>>,
    uploaded: oneshot::Receiver<Instant>,
    timeout: Duration,
) -> Result<T> {
    tokio::pin!(response);
    tokio::select! {
        // An origin can respond before the upload ends (e.g. a 413 or an upgrade).
        biased;
        result = &mut response => Ok(result?),
        completed = uploaded => {
            let deadline = completed.unwrap_or_else(|_| Instant::now()) + timeout;
            Ok(tokio::time::timeout_at(deadline, response).await.context("MITM response headers timed out")??)
        }
    }
}

pub(super) fn simple(status: StatusCode, location: Option<&str>) -> Response<Body> {
    let mut r = Response::new(Empty::new().map_err(|n| match n {}).boxed());
    *r.status_mut() = status;
    if let Some(l) = location.and_then(|l| HeaderValue::from_str(l).ok()) {
        r.headers_mut().insert(header::LOCATION, l);
    }
    r
}

/// The answer a `reject` rewrite gives; `HEAD` gets its headers alone.
pub(super) fn rejected(rejection: Rejection, head: bool) -> Result<Response<Body>> {
    let (status, kind, body) = rejection.response();
    let mut response = Response::new(full(if head { Vec::new() } else { body.to_vec() }));
    *response.status_mut() = StatusCode::from_u16(status)?;
    if let Some(kind) = kind {
        response.headers_mut().insert(header::CONTENT_TYPE, HeaderValue::from_static(kind));
    }
    response.headers_mut().insert(header::CONTENT_LENGTH, body.len().into());
    Ok(response)
}

/// A `[Map Local]` answer.
pub(super) fn local_file(map: &MapLocal, rewrites: &Rewrites, url: &str, head: bool) -> Response<Body> {
    let empty = map.status == StatusCode::NO_CONTENT || map.status == StatusCode::NOT_MODIFIED;
    let mut response = Response::new(whole(if head || empty { Bytes::new() } else { map.body.clone() }));
    *response.status_mut() = map.status;
    *response.headers_mut() = map.headers.clone();
    rewrites.rewrite_headers(true, url, response.headers_mut());
    response.headers_mut().remove(header::TRANSFER_ENCODING);
    response.headers_mut().remove(header::CONTENT_LENGTH);
    if !empty {
        response.headers_mut().insert(header::CONTENT_LENGTH, map.body.len().into());
    }
    response
}

/// Passes on a `101` and relays the two upgraded connections from then on.
/// Relays an upgraded connection; `heard` reads what each side sends (client, then origin).
fn switch_protocols(client: Option<hyper::upgrade::OnUpgrade>, mut response: Response<Incoming>, heard: Option<[Reader; 2]>) -> Response<Body> {
    if let Some(client) = client {
        let origin = hyper::upgrade::on(&mut response);
        tokio::spawn(async move {
            if let (Ok(client), Ok(origin)) = (client.await, origin.await) {
                let (mut client, mut origin) = (TokioIo::new(client), TokioIo::new(origin));
                let _ = match heard {
                    Some([from_client, from_origin]) => crate::util::relay(&mut Heard(client, from_client), &mut Heard(origin, from_origin)).await,
                    None => crate::util::relay(&mut client, &mut origin).await,
                };
            }
        });
    }
    response.map(|_| Empty::new().map_err(|n| match n {}).boxed())
}

/// A stream whose incoming bytes a WebSocket reader sees too.
struct Heard<T>(T, Reader);

impl<T: AsyncRead + Unpin> AsyncRead for Heard<T> {
    fn poll_read(self: Pin<&mut Self>, cx: &mut TaskCx<'_>, buf: &mut tokio::io::ReadBuf<'_>) -> Poll<std::io::Result<()>> {
        let Heard(stream, reader) = self.get_mut();
        let before = buf.filled().len();
        let result = Pin::new(stream).poll_read(cx, buf);
        if let Poll::Ready(Ok(())) = result {
            reader.push(&buf.filled()[before..]);
        }
        result
    }
}

impl<T: AsyncWrite + Unpin> AsyncWrite for Heard<T> {
    fn poll_write(self: Pin<&mut Self>, cx: &mut TaskCx<'_>, buf: &[u8]) -> Poll<std::io::Result<usize>> {
        Pin::new(&mut self.get_mut().0).poll_write(cx, buf)
    }
    fn poll_flush(self: Pin<&mut Self>, cx: &mut TaskCx<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.get_mut().0).poll_flush(cx)
    }
    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut TaskCx<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.get_mut().0).poll_shutdown(cx)
    }
}

/// The readers of a WebSocket's two directions, their messages listed with the request.
fn hear(flow: &mut Flow, response: &HeaderMap) -> Option<[Reader; 2]> {
    let text = |name| response.get(name).and_then(|value: &HeaderValue| value.to_str().ok()).unwrap_or_default();
    if !text(header::UPGRADE).eq_ignore_ascii_case("websocket") {
        return None;
    }
    let [client, origin] = Deflate::agreed(text(header::SEC_WEBSOCKET_EXTENSIONS));
    let messages = flow.exchange.messages.insert(Messages::default()).clone();
    flow.save();
    Some([
        Reader::new(true, messages.clone(), flow.exchange.request_body.clone(), client),
        Reader::new(false, messages, flow.exchange.response_body.clone(), origin),
    ])
}

/// A body at the speed the panel's network conditions leave it: each part of a frame waits its turn.
struct Paced {
    inner: Body,
    down: bool,
    /// What is left of the last frame.
    rest: Bytes,
    /// The part whose turn is next.
    waiting: Option<(Bytes, crate::conditions::Wait, Pin<Box<tokio::time::Sleep>>)>,
}

impl hyper::body::Body for Paced {
    type Data = Bytes;
    type Error = hyper::Error;
    fn poll_frame(mut self: Pin<&mut Self>, cx: &mut TaskCx<'_>) -> Poll<Option<Result<hyper::body::Frame<Bytes>, hyper::Error>>> {
        let shaper = crate::conditions::shared();
        loop {
            if let Some((_, wait, sleep)) = &mut self.waiting {
                if let Some(left) = shaper.left(*wait) {
                    std::task::ready!(std::future::Future::poll(sleep.as_mut(), cx));
                    sleep.as_mut().reset(tokio::time::Instant::now() + left);
                    continue;
                }
                return Poll::Ready(self.waiting.take().map(|(part, ..)| Ok(hyper::body::Frame::data(part))));
            }
            if !self.rest.is_empty() {
                let Some((bytes, wait)) = shaper.turn(self.down, self.rest.len()) else {
                    return Poll::Ready(Some(Ok(hyper::body::Frame::data(std::mem::take(&mut self.rest)))));
                };
                let part = self.rest.split_to(bytes);
                self.waiting = Some((part, wait, Box::pin(tokio::time::sleep(Duration::ZERO))));
                continue;
            }
            match std::task::ready!(Pin::new(&mut self.inner).poll_frame(cx)) {
                Some(Ok(frame)) => match frame.into_data() {
                    Ok(data) => self.rest = data,
                    Err(trailers) => return Poll::Ready(Some(Ok(trailers))),
                },
                end => return Poll::Ready(end),
            }
        }
    }
    fn is_end_stream(&self) -> bool {
        self.waiting.is_none() && self.rest.is_empty() && self.inner.is_end_stream()
    }
    fn size_hint(&self) -> hyper::body::SizeHint {
        if self.waiting.is_some() || !self.rest.is_empty() {
            hyper::body::SizeHint::default()
        } else {
            self.inner.size_hint()
        }
    }
}

fn paced(inner: Body, down: bool) -> Body {
    Paced { inner, down, rest: Bytes::new(), waiting: None }.boxed()
}

/// A request the panel's network conditions let fail: its connection closes, as a lost one's.
#[derive(Debug)]
struct Lost;

impl std::fmt::Display for Lost {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("failed by the panel's network conditions")
    }
}

impl std::error::Error for Lost {}

pub(super) fn full(b: Vec<u8>) -> Body {
    whole(b.into())
}

fn whole(b: Bytes) -> Body {
    Full::new(b).map_err(|n| match n {}).boxed()
}

const HOP: [&str; 7] = ["connection", "keep-alive", "proxy-connection", "proxy-authorization", "te", "transfer-encoding", "upgrade"];

fn strip_hop(h: &mut HeaderMap, upgrade: bool) {
    for n in HOP {
        if !(upgrade && matches!(n, "connection" | "upgrade")) {
            h.remove(n);
        }
    }
}

fn is_upgrade(h: &HeaderMap) -> bool {
    h.contains_key(header::UPGRADE)
}

/// Reads a body of up to `max` bytes. The body comes back whole either way: replayed, or, when
/// it is larger (`None`), what was read followed by the rest.
pub(super) async fn bounded(body: Body, max: usize) -> Result<(Option<Vec<u8>>, Body)> {
    bounded_until(body, max, std::future::pending()).await
}

/// As `bounded`; a body that is not here in full when `end` comes is `None` too.
async fn bounded_until(mut body: Body, max: usize, end: impl std::future::Future<Output = ()>) -> Result<(Option<Vec<u8>>, Body)> {
    tokio::pin!(end);
    let mut frames = Vec::new();
    let mut bytes = Vec::new();
    loop {
        let (frame, ended) = tokio::select! {
            biased;
            frame = body.frame() => match frame {
                Some(frame) => (Some(frame?), false),
                None => break,
            },
            () = &mut end => (None, true),
        };
        if let Some(data) = frame.as_ref().and_then(|frame| frame.data_ref()) {
            bytes.extend_from_slice(data);
        }
        frames.extend(frame.map(Ok::<_, hyper::Error>));
        if ended || bytes.len() > max {
            let stream = futures_util::StreamExt::chain(futures_util::stream::iter(frames), http_body_util::BodyStream::new(body));
            return Ok((None, http_body_util::StreamBody::new(stream).boxed()));
        }
    }
    // The original frames are replayed, trailers included (a gRPC response's `grpc-status`):
    // a script that leaves the body alone must not change what the client receives.
    Ok((Some(bytes), http_body_util::StreamBody::new(futures_util::stream::iter(frames)).boxed()))
}

/// The body with its rewrites applied, or as it came when it is too large to hold.
async fn rewrite_body(router: &Router, rewrites: &Rewrites, response: bool, url: &str, headers: &mut HeaderMap, body: Body) -> Result<Body> {
    let (bytes, body) = bounded(body, MAX_REWRITE_BODY).await.context("body")?;
    let Some(bytes) = bytes else {
        debug!("a body over {MAX_REWRITE_BODY} bytes is not rewritten");
        return Ok(body);
    };
    headers.remove(header::CONTENT_LENGTH);
    Ok(full(rewrites.rewrite_body(&router.scripts, response, url, bytes).await))
}

/// Says how long the body is: hyper leaves the body out of a GET that does not.
fn sized(headers: &mut HeaderMap, length: usize) {
    headers.remove(header::TRANSFER_ENCODING);
    headers.insert(header::CONTENT_LENGTH, HeaderValue::from(length));
}

pub(super) fn with_body(request: Request<()>, body: Vec<u8>) -> Request<Body> {
    let (mut parts, ()) = request.into_parts();
    if body.is_empty() {
        parts.headers.remove(header::CONTENT_LENGTH);
    } else {
        sized(&mut parts.headers, body.len());
    }
    Request::from_parts(parts, full(body))
}

/// The body to go on with: the one that came, or the one a person wrote in its place.
fn replaced(before: Option<Vec<u8>>, after: Option<Vec<u8>>, headers: &mut HeaderMap, body: Body) -> Body {
    match after {
        Some(after) if before.as_ref() != Some(&after) => {
            sized(headers, after.len());
            full(after)
        }
        _ => body,
    }
}

/// The body of a message about to be held, as `bounded` reads it. An event stream has no end to
/// wait for, and any other body is waited for only so long.
async fn body_to_hold(place: &Place<'_>, headers: &HeaderMap, body: Body) -> Result<(Option<Vec<u8>>, Body)> {
    let kind = headers.get(header::CONTENT_TYPE).and_then(|value| value.to_str().ok()).unwrap_or_default();
    if kind.split(';').next().unwrap_or_default().trim().eq_ignore_ascii_case("text/event-stream") {
        return Ok((None, body));
    }
    bounded_until(body, crate::breakpoint::MAX_BODY, place.body_given_up()).await.context("body")
}

const STOPPED: &str = "stopped at a breakpoint";

/// A request that was at a breakpoint.
enum Paused {
    GoesOn(Request<Body>),
    /// What the inspector is to show of a request that goes no further.
    Stopped(HttpExchange),
}

/// The request as a person left it at a breakpoint, with the address they gave it in `url`.
async fn hold_request(place: Place<'_>, req: Request<Body>, url: &mut String) -> Result<Paused> {
    let (mut parts, body) = req.into_parts();
    let (bytes, body) = body_to_hold(&place, &parts.headers, body).await?;
    let message = Message { method: parts.method.to_string(), url: url.clone(), status: None, headers: header_list(&parts.headers), body: bytes };
    Ok(match place.hold(message.clone()).await {
        Answer::Unchanged => Paused::GoesOn(Request::from_parts(parts, body)),
        Answer::Abort => {
            let exchange = HttpExchange {
                method: message.method,
                url: message.url,
                request_headers: crate::conns::header_pairs(&parts.headers),
                status: Some(StatusCode::FORBIDDEN.as_u16()),
                error: Some(STOPPED.into()),
                ..Default::default()
            };
            match message.body {
                Some(bytes) => exchange.request_body.push(&bytes),
                None => exchange.request_body.cut(body.size_hint().exact()),
            }
            Paused::Stopped(exchange)
        }
        Answer::Changed(changed) => {
            parts.method = http::Method::from_bytes(changed.method.as_bytes())?;
            *url = changed.url;
            if changed.headers != message.headers {
                parts.headers = edited_headers(&parts.headers, &changed.headers)?;
            }
            let body = replaced(message.body, changed.body, &mut parts.headers, body);
            Paused::GoesOn(Request::from_parts(parts, body))
        }
    })
}

/// The response as a person left it at a breakpoint; `None` when they stopped it.
async fn hold_response(flow: &Flow, place: Place<'_>, mut parts: http::response::Parts, body: Body) -> Result<Option<Response<Body>>> {
    let (bytes, body) = body_to_hold(&place, &parts.headers, body).await?;
    let message = Message {
        method: flow.exchange.method.clone(),
        url: flow.exchange.url.clone(),
        status: Some(parts.status.as_u16()),
        headers: header_list(&parts.headers),
        body: bytes,
    };
    Ok(match place.hold(message.clone()).await {
        Answer::Unchanged => Some(Response::from_parts(parts, body)),
        Answer::Abort => None,
        Answer::Changed(changed) => {
            parts.status = StatusCode::from_u16(changed.status.unwrap_or(200))?;
            if changed.headers != message.headers {
                parts.headers = edited_headers(&parts.headers, &changed.headers)?;
            }
            let body = replaced(message.body, changed.body, &mut parts.headers, body);
            Some(Response::from_parts(parts, body))
        }
    })
}

impl Session {
    pub(super) fn new(router: Arc<Router>, base: ConnInfo, scheme: &'static str, default: Target) -> Self {
        router.scripts.bind(&router);
        Session { router, base, scheme, default, pool: Mutex::new(HashMap::new()) }
    }

    /// Sends one request as a client's would be sent: rewritten, scripted, routed and listed.
    /// Returns what came back; redirects are answers, not followed.
    pub(super) async fn send_once(&self, req: Request<Body>, max: usize) -> HttpExchange {
        let started = std::time::Instant::now();
        let mut exchange = HttpExchange {
            method: req.method().to_string(),
            url: self.url_of(&req),
            request_headers: crate::conns::header_pairs(req.headers()),
            ..Default::default()
        };
        match self.forward(req).await {
            Ok(response) => {
                exchange.status = Some(response.status().as_u16());
                exchange.response_headers = crate::conns::header_pairs(response.headers());
                exchange.duration_ms = Some(started.elapsed().as_millis() as u64);
                let mut body = observed(response.into_body(), exchange.response_body.clone());
                // An endless stream is read for as long as a person would wait.
                let read = tokio::time::timeout(std::time::Duration::from_secs(60), async {
                    let mut size = 0;
                    while let Some(frame) = body.frame().await {
                        size += frame?.data_ref().map_or(0, Bytes::len);
                        if size > max {
                            break;
                        }
                    }
                    Ok::<_, hyper::Error>(())
                });
                if let Ok(Err(error)) = read.await {
                    exchange.error = Some(error.to_string());
                }
            }
            Err(error) => exchange.error = Some(crate::connection_failure::chain_text(&error)),
        }
        exchange
    }

    pub(super) async fn handle(&self, req: Request<Body>) -> Result<Response<Body>> {
        match self.forward(req).await {
            Ok(r) => Ok(r),
            Err(e) if e.is::<scripts::ScriptAbort>() || e.is::<Lost>() => Err(e),
            Err(e) => {
                debug!("MITM {}: {e:#}", self.default);
                Ok(simple(StatusCode::BAD_GATEWAY, None))
            }
        }
    }

    /// The full URL a request names: absolute-form, `:authority`, `Host`, or the flow's target.
    fn url_of(&self, req: &Request<Body>) -> String {
        let authority = req
            .uri()
            .authority()
            .map(|a| a.to_string())
            .or_else(|| req.headers().get(header::HOST).and_then(|h| h.to_str().ok()).map(String::from))
            .unwrap_or_else(|| self.default.to_string());
        let scheme = req.uri().scheme_str().unwrap_or(self.scheme);
        let default_port = if scheme == "https" { ":443" } else { ":80" };
        let authority = authority.strip_suffix(default_port).unwrap_or(&authority);
        let path = req.uri().path_and_query().map_or("/", |p| p.as_str());
        format!("{scheme}://{authority}{path}")
    }

    async fn forward(&self, req: Request<Body>) -> Result<Response<Body>> {
        let rewrites = self.router.rewrites().clone();
        let mut url = self.url_of(&req);
        let head = req.method() == http::Method::HEAD;
        let mut asked = answered::asked(&req, &url);
        let rule = rewrites.url_matches(&url).next();
        if let Some(rule) = rule {
            asked.rewrites.push(answered::by("URL Rewrite", &rule.entry));
            match rule.outcome(&url) {
                UrlOutcome::Redirect(code, to) => return self.answered(asked, req, simple(StatusCode::from_u16(code)?, Some(&to))).await,
                UrlOutcome::Reject(rejection) => return self.answered(asked, req, rejected(rejection, head)?).await,
                UrlOutcome::Rewritten(to) => url = to,
                UrlOutcome::Pass => {}
            }
        }
        let map = rewrites.local_matches(&url).next();
        if let Some(map) = map {
            asked.rewrites.push(answered::by("Map Local", &map.entry));
            return self.answered(HttpExchange { url: url.clone(), ..asked }, req, local_file(map, &rewrites, &url, head)).await;
        }
        let (mut req, mock, scripts) = match scripts::request(&self.router, req, &mut url, self.internal()).await {
            Ok(result) => result,
            Err(error) => {
                self.record_abort(&error, HttpExchange { url, ..asked }).await;
                return Err(error);
            }
        };
        let place = if self.internal() || is_upgrade(req.headers()) { None } else { shared().place(&url, Phase::Request) };
        if let Some(place) = place {
            req = match hold_request(place, req, &mut url).await? {
                Paused::GoesOn(req) => req,
                Paused::Stopped(exchange) => {
                    self.record_unsent(HttpExchange { rewrites: asked.rewrites, scripts, ..exchange }).await;
                    return Ok(simple(StatusCode::FORBIDDEN, None));
                }
            };
        }
        let origin = Origin::of(&url)?;
        let upgraded = is_upgrade(req.headers()).then(|| hyper::upgrade::on(&mut req));
        let (parts, body) = self.upstream_request(&rewrites, &url, req, upgraded.is_some()).await?;
        let mut ctx = self.base.child(if origin.https { Proto::Https } else { Proto::Http }).with_url(url.clone());
        ctx.mitm = origin.https;
        let decision = self.router.decide_logged(&origin.target, &ctx).await?;
        let mut flow = Flow {
            rewrites,
            origin,
            ctx,
            decision,
            upgrade: upgraded.is_some(),
            script_request: serde_json::json!({"url":url,"method":parts.method.as_str(),"headers":crate::script::http::headers_value(&parts.headers,false)}),
            exchange: HttpExchange {
                rewrites: asked.rewrites,
                scripts,
                method: parts.method.as_str().to_string(),
                url,
                request_headers: crate::conns::header_pairs(&parts.headers),
                ..Default::default()
            },
        };
        if let Some(response) = mock {
            return self.deliver_mock(flow, response).await;
        }
        flow.save();
        // As sent upstream, after any body rewrite.
        let mut body = observed(body, flow.exchange.request_body.clone());
        let conditions = if self.internal() { None } else { crate::conditions::shared().for_url(&flow.exchange.url) };
        if let Some(conditions) = &conditions {
            let shaper = crate::conditions::shared();
            shaper.sleep(shaper.delay(Duration::from_millis(conditions.latency_ms))).await;
            if rand::random::<u32>() % 100 < u32::from(conditions.fail_percent) {
                flow.decision.traffic.end();
                flow.fail(Lost.to_string());
                return Err(Lost.into());
            }
            body = paced(body, false);
        }
        let Some(response) = self.send(&mut flow, parts, body).await? else { return Ok(simple(StatusCode::FORBIDDEN, None)) };
        if response.status() == StatusCode::SWITCHING_PROTOCOLS {
            let heard = hear(&mut flow, response.headers());
            return Ok(switch_protocols(upgraded, response, heard));
        }
        let response = self.deliver(flow, response).await?;
        Ok(if conditions.is_some() { response.map(|body| paced(body, true)) } else { response })
    }

    /// Requests a script makes itself are not scripted again.
    fn internal(&self) -> bool {
        self.base.internal || crate::script::internal()
    }

    /// Keeps a request a script or a person stopped, which no upstream connection will record.
    async fn record_unsent(&self, exchange: HttpExchange) {
        let ctx = self.base.child(Proto::Http).with_url(exchange.url.clone());
        if let Ok(decision) = self.router.decide_logged(&self.default, &ctx).await {
            decision.traffic.end();
            crate::conns::attach_http(decision.record, exchange);
        }
    }

    /// Keeps a request its script stopped; any other error is not one.
    async fn record_abort(&self, error: &anyhow::Error, exchange: HttpExchange) {
        let Some(abort) = error.downcast_ref::<scripts::ScriptAbort>() else { return };
        self.record_unsent(HttpExchange { scripts: vec![abort.run.clone()], error: Some(error.to_string()), ..exchange }).await;
    }

    /// The request with its rewrites applied and without what concerns only this connection.
    async fn upstream_request(&self, rewrites: &Rewrites, url: &str, req: Request<Body>, upgrade: bool) -> Result<(http::request::Parts, Body)> {
        let (mut parts, mut body) = req.into_parts();
        rewrites.rewrite_headers(false, url, &mut parts.headers);
        strip_hop(&mut parts.headers, upgrade);
        if rewrites.has_body(true, url) || scripts::needs_response_body(&self.router, url) || shared().wants(url, Phase::Response) {
            // So the response arrives uncompressed and can be rewritten.
            parts.headers.remove(header::ACCEPT_ENCODING);
        }
        if rewrites.has_body(false, url) {
            body = rewrite_body(&self.router, rewrites, false, url, &mut parts.headers, body).await?;
        }
        Ok((parts, body))
    }

    /// Sends the request over a pooled or new connection and waits for the response's headers.
    /// `None` when the policy rejects it.
    async fn send(&self, flow: &mut Flow, mut parts: http::request::Parts, body: Body) -> Result<Option<Response<Incoming>>> {
        let started = std::time::Instant::now();
        let Origin { uri, target, https } = &flow.origin;
        // The guard's exit family is part of the key: a pooled connection opened for one
        // family must not carry a request that the guard restricts to the other.
        let family = self.router.exit_family(&flow.decision).name();
        let key = format!("{}|{}|{target}|{family}", flow.decision.outbound, uri.scheme_str().unwrap_or("http"));
        let mut sender = match (!flow.upgrade).then(|| self.take(&key)).flatten() {
            Some(sender) => sender,
            None => match self.connect(&flow.decision, target, &flow.ctx, *https, flow.upgrade).await {
                Ok(Some(sender)) => sender,
                Ok(None) => {
                    flow.exchange.status = Some(StatusCode::FORBIDDEN.as_u16());
                    flow.fail("rejected by policy".into());
                    return Ok(None);
                }
                Err(error) => {
                    flow.fail(crate::connection_failure::chain_text(&error));
                    return Err(error);
                }
            },
        };
        let (body, uploaded) = upload_body(body);
        match &sender {
            Sender::H1(_) => {
                let authority = uri.authority().map_or_else(|| target.host_str(), |a| a.as_str().to_string());
                parts.headers.insert(header::HOST, HeaderValue::from_str(&authority)?);
                parts.version = Version::HTTP_11;
                parts.uri = uri.path_and_query().map_or("/", |p| p.as_str()).parse()?;
            }
            Sender::H2(_) => {
                parts.headers.remove(header::HOST);
                parts.version = Version::HTTP_2;
                parts.uri = uri.clone();
            }
        }
        let request = Request::from_parts(parts, body);
        let sending = async {
            match &mut sender {
                Sender::H1(s) => s.send_request(request).await,
                Sender::H2(s) => s.send_request(request).await,
            }
        };
        let response = match response_headers(sending, uploaded, RESPONSE_HEADER_TIMEOUT).await {
            Ok(response) => response,
            Err(error) => {
                flow.decision.traffic.fail(&error, crate::connection_failure::Code::Failed);
                flow.fail(error.to_string());
                return Err(error);
            }
        };
        flow.exchange.duration_ms = Some(started.elapsed().as_millis() as u64);
        flow.answered(response.status(), response.headers());
        if !flow.upgrade {
            self.pool.lock().entry(key).or_default().push(sender);
        }
        Ok(Some(response))
    }

    /// The origin's response as the client gets it: scripted, rewritten, and copied for the
    /// inspector while it streams.
    async fn deliver(&self, mut flow: Flow, response: Response<Incoming>) -> Result<Response<Body>> {
        let (mut parts, mut body) = self.script_response(&mut flow, response.map(|body| body.boxed())).await?.into_parts();
        let (rewrites, url) = (flow.rewrites.clone(), flow.exchange.url.clone());
        rewrites.rewrite_headers(true, &url, &mut parts.headers);
        flow.answered(parts.status, &parts.headers);
        strip_hop(&mut parts.headers, false);
        parts.version = Version::HTTP_11;
        let encoded = parts.headers.get(header::CONTENT_ENCODING).is_some_and(|e| e != "identity");
        if rewrites.has_body(true, &url) && !encoded {
            body = rewrite_body(&self.router, &rewrites, true, &url, &mut parts.headers, body).await?;
        }
        let place = if self.internal() { None } else { shared().place(&url, Phase::Response) };
        if let Some(place) = place {
            let Some(response) = hold_response(&flow, place, parts, body).await? else {
                flow.fail(STOPPED.into());
                return Ok(simple(StatusCode::BAD_GATEWAY, None));
            };
            (parts, body) = response.into_parts();
            flow.answered(parts.status, &parts.headers);
        }
        Ok(Response::from_parts(parts, observed(body, flow.exchange.response_body)))
    }

    /// As `deliver`, for the response a request script gave instead of asking the origin.
    async fn deliver_mock(&self, mut flow: Flow, response: Response<Body>) -> Result<Response<Body>> {
        let (mut parts, mut body) = self.script_response(&mut flow, response).await?.into_parts();
        let (rewrites, url) = (flow.rewrites.clone(), flow.exchange.url.clone());
        if rewrites.has_body(true, &url) {
            body = rewrite_body(&self.router, &rewrites, true, &url, &mut parts.headers, body).await?;
        }
        rewrites.rewrite_headers(true, &url, &mut parts.headers);
        flow.answered(parts.status, &parts.headers);
        Ok(Response::from_parts(parts, observed(body, flow.exchange.response_body)))
    }

    async fn script_response(&self, flow: &mut Flow, response: Response<Body>) -> Result<Response<Body>> {
        match scripts::response(&self.router, response, &flow.exchange.url, flow.script_request.clone(), self.internal()).await {
            Ok((response, run)) => {
                flow.exchange.scripts.extend(run);
                Ok(response)
            }
            // Recorded, so that an aborted request still shows its HTTP details and its error.
            Err(error) => {
                if let Some(abort) = error.downcast_ref::<scripts::ScriptAbort>() {
                    flow.exchange.scripts.push(abort.run.clone());
                }
                flow.fail(crate::connection_failure::chain_text(&error));
                Err(error)
            }
        }
    }

    /// A pooled upstream for `key` that can take a request now.
    fn take(&self, key: &str) -> Option<Sender> {
        let mut pool = self.pool.lock();
        let list = pool.get_mut(key)?;
        list.retain(|s| match s {
            Sender::H1(s) => !s.is_closed(),
            Sender::H2(s) => !s.is_closed(),
        });
        let i = list.iter().position(|s| match s {
            Sender::H1(s) => s.is_ready(),
            Sender::H2(s) => s.is_ready(),
        })?;
        Some(list.swap_remove(i))
    }

    async fn connect(&self, d: &crate::router::Decision, target: &Target, ctx: &crate::rule::ConnInfo, https: bool, upgrade: bool) -> Result<Option<Sender>> {
        let result = self.setup_upstream(self.router.connect_decided(d, target, ctx), target, https, upgrade, crate::router::OPEN_TIMEOUT).await;
        if let Err(error) = &result {
            d.traffic.fail(error, crate::connection_failure::Code::Handshake);
        }
        result
    }

    async fn setup_upstream(
        &self,
        opening: impl std::future::Future<Output = Result<Option<BoxStream>>>,
        target: &Target,
        https: bool,
        upgrade: bool,
        timeout: Duration,
    ) -> Result<Option<Sender>> {
        // One absolute budget covers the proxy's own handshake, destination TLS,
        // and the HTTP handshake; no stage gets to restart the clock.
        let stage = std::sync::atomic::AtomicBool::new(false);
        let opening = async {
            let result = opening.await;
            if matches!(result, Ok(Some(_))) {
                stage.store(true, std::sync::atomic::Ordering::Relaxed);
            }
            result
        };
        tokio::time::timeout(timeout, self.connect_upstream(opening, target, https, upgrade)).await.map_err(|elapsed| {
            let error = anyhow::Error::new(elapsed).context("MITM upstream setup timed out");
            if stage.load(std::sync::atomic::Ordering::Relaxed) {
                crate::connection_failure::Failure::new(crate::connection_failure::Code::Timeout, crate::connection_failure::Stage::Target).wrap(error)
            } else {
                error
            }
        })?
    }

    async fn connect_upstream(
        &self,
        opening: impl std::future::Future<Output = Result<Option<BoxStream>>>,
        target: &Target,
        https: bool,
        upgrade: bool,
    ) -> Result<Option<Sender>> {
        let Some(stream) = opening.await? else { return Ok(None) };
        let (stream, h2): (BoxStream, bool) = if https {
            let skip = self.router.mitm().is_some_and(|m| m.skip_verify);
            // Upgrades (WebSocket) need HTTP/1.1 end to end.
            let alpn: &[&[u8]] = if upgrade { &[b"http/1.1"] } else { &[b"h2", b"http/1.1"] };
            let sni = match &target.host {
                Host::Domain(d) => Some(d.clone()),
                Host::Ip(_) => None,
            };
            let tls_failure = crate::connection_failure::Failure::new(crate::connection_failure::Code::Tls, crate::connection_failure::Stage::Target);
            let (conn, name) = crate::proxy::trojan::tls_client_alpn(&target.host_str(), sni, skip, alpn).map_err(|e| tls_failure.wrap(e))?;
            let tls = conn.connect(name, stream).await.map_err(|e| tls_failure.wrap(e)).with_context(|| format!("TLS to {target}"))?;
            let h2 = tls.get_ref().1.alpn_protocol() == Some(b"h2");
            (Box::new(tls), h2)
        } else {
            (stream, false)
        };
        let io = TokioIo::new(stream);
        Ok(Some(if h2 {
            let (s, conn) = hyper::client::conn::http2::handshake(TokioExecutor::new(), io).await?;
            tokio::spawn(conn);
            Sender::H2(s)
        } else {
            let (s, conn) = hyper::client::conn::http1::handshake(io).await?;
            tokio::spawn(conn.with_upgrades());
            Sender::H1(s)
        }))
    }
}

#[cfg(test)]
mod tests;
